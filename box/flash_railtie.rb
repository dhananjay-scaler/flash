# Staging-only flash mode: reload code when switch.sh touches STAMP, instead of restarting Puma/Sidekiq.
require 'socket'
require 'json'
require 'monitor'
require 'set'
module Flash
  STAMP = '/opt/flash/reload.stamp'.freeze
  CHANGED = '/opt/flash/run/changed.files'.freeze # repo-relative paths from switch.sh; empty = everything
  APP = '/var/app/current/'.freeze

  # Same interface as ActiveSupport::FileUpdateChecker; one stat per request instead of a 10k-file scan.
  # Each watcher (classes, routes, i18n) fires only when the switch touched files it watches.
  class Trigger
    def initialize(files = [], dirs = {}, &block)
      @files = files.map { |f| File.expand_path(f.to_s) }
      @dirs = dirs.map { |d, exts| [File.join(File.expand_path(d.to_s), ''), Array(exts).map(&:to_s)] }
      @block = block
      @stamp = stamp
    end

    def updated?
      return false if stamp == @stamp
      return true if relevant?

      @stamp = stamp # not ours: consume it so later requests skip the check
      false
    end

    def execute
      @stamp = stamp
      @block.call
    end

    def execute_if_updated
      return false unless updated?

      execute
      true
    end

    private

    def relevant?
      changed = File.readlines(CHANGED).map(&:strip).reject(&:empty?)
      return true if changed.empty?

      changed.any? do |rel|
        path = APP + rel
        @files.include?(path) ||
          @dirs.any? { |dir, exts| path.start_with?(dir) && (exts.empty? || exts.include?(File.extname(path).delete('.'))) }
      end
    rescue Errno::ENOENT
      true
    end

    def stamp
      File.mtime(STAMP).to_f
    rescue Errno::ENOENT
      0
    end
  end

  # Template caching stays on (uncached, Rails globs the disk for every partial on every request); a switch
  # touches STAMP, and the next request or job drops the cached lookups so edited views are read again.
  module ViewCache
    @stamp = nil
    def self.check
      s = File.mtime(STAMP).to_f rescue 0
      return if s == @stamp

      @stamp = s
      ActionView::LookupContext::DetailsKey.clear
      [ActionController::Base, (ActionMailer::Base if defined?(ActionMailer))].compact.each { |k| k.view_paths.each { |r| r.clear_cache if r.respond_to?(:clear_cache) } }
    end
  end

  # Rails 5.2 redraws every route on every reload in case routes hold autoloaded constants (mount Foo,
  # constraints: Bar.new); MIT's only mount gem classes, and the redraw was ~1s of each Ruby edit.
  module RoutesWhenChanged
    class << self
      attr_accessor :dirty, :sub_routes
    end

    def execute
      return unless !@flash_drawn || updated? || RoutesWhenChanged.dirty

      RoutesWhenChanged.dirty = false
      @flash_drawn = true
      super
    end
  end

  # Rails 5.2 removes and redefines every *_path/*_url method on each redraw. Those modules are included in every
  # controller and view class, so on Ruby 2.5 each call clears method caches across all of them: after a crawl a
  # redraw took 10s+ (1.4s fresh). Keep the methods; each looks up its route's helper by name at call time, and only
  # names that appear or disappear touch the modules.
  # Namespaces (parents of other loaded names) and names whose parent is not reloaded (a gem's module), in load order.
  def self.rewarm_set(names)
    known = names.to_set
    parents = names.map { |n| n.rpartition('::').first }.to_set
    names.select do |n|
      parent = n.rpartition('::').first
      parents.include?(n) || (!parent.empty? && !known.include?(parent))
    end
  end

  module StableRouteHelpers
    def clear!
      flash_helpers.clear
      @routes.clear
      @path_helpers.clear
      @url_helpers.clear
    end

    def add(name, route)
      path_name = :"#{name}_path"
      url_name = :"#{name}_url"
      routes[name.to_sym] = route
      rs = ActionDispatch::Routing::RouteSet
      flash_helpers[path_name] = rs::NamedRouteCollection::UrlHelper.create(route, route.defaults, name, rs::PATH)
      flash_helpers[url_name] = rs::NamedRouteCollection::UrlHelper.create(route, route.defaults, name, rs::UNKNOWN)
      flash_define(@path_helpers_module, path_name)
      flash_define(@url_helpers_module, url_name)
      @path_helpers << path_name
      @url_helpers << url_name
    end
    alias_method :[]=, :add # Rails' aliases point at its own add/clear!; RouteSet calls these
    alias_method :clear, :clear!

    # After a redraw: helpers whose route is gone stop existing, as with Rails' own clear!.
    def flash_prune
      gone = flash_defined.keys.reject { |n| flash_helpers.key?(n) }
      gone.each { |n| flash_defined.delete(n).send(:remove_method, n) }
    end

    private

    def flash_helpers
      @flash_helpers ||= {}
    end

    def flash_defined
      @flash_defined ||= {}
    end

    def flash_define(mod, name)
      return if flash_defined.key?(name)

      helpers = flash_helpers
      mod.send(:remove_method, name) if (mod.instance_method(name).owner == mod rescue false) # Ruby 2.5: no method_defined?(n, false)
      mod.module_eval do
        define_method(name) do |*args|
          last = args.last
          options = case last
                    when Hash then args.pop
                    when ActionController::Parameters then args.pop.to_h
                    end
          helpers.fetch(name).call self, args, options
        end
      end
      flash_defined[name] = mod
    end
  end

  module PruneRouteHelpers
    def finalize!
      super.tap { named_routes.flash_prune if named_routes.respond_to?(:flash_prune) }
    end
  end

  module SerialAssets
    LOCK = Monitor.new # reentrant: an asset's lookup recurses into its dependencies

    def find_asset(*args, &block)
      LOCK.synchronize { super }
    end
  end

  class Railtie < ::Rails::Railtie
    # Runs right after config/environments/staging.rb, before anything reads these settings.
    initializer 'flash.reload', after: :load_environment_config, before: :load_environment_hook do |app|
      raise 'flash runs on staging only' unless Rails.env.staging?

      app.config.cache_classes = false
      app.config.eager_load = false
      app.config.reload_classes_only_on_change = true
      app.config.file_watcher = Trigger
      app.config.action_view.cache_template_loading = true
      # MIT's routes.rb instance_evals config/routes/**; Rails only watches routes.rb. Firing the reloader re-runs routes.
      sub_routes = Trigger.new([], "#{APP}config/routes" => ['rb']) { RoutesWhenChanged.dirty = true }
      RoutesWhenChanged.sub_routes = sub_routes
      app.reloaders << sub_routes
      app.reloader.to_run { sub_routes.execute_if_updated }
      app.routes_reloader.singleton_class.prepend(RoutesWhenChanged)
      ActionDispatch::Routing::RouteSet::NamedRouteCollection.prepend(StableRouteHelpers)
      ActionDispatch::Routing::RouteSet.prepend(PruneRouteHelpers)
      app.executor.to_run { Flash::ViewCache.check }

      # Flash frontend: /packs-flash/* is built on this box, so serve it here (nginx proxies everything) and keep it relative.
      app.config.public_file_server.enabled = true
      app.config.public_file_server.headers = { 'Cache-Control' => 'no-cache' }
      cdn = app.config.action_controller.asset_host || app.config.asset_host
      host = proc { |source| source.start_with?('/packs-flash/', '/flash-assets/') ? nil : cdn }
      host.define_singleton_method(:to_s) { cdn.to_s } # layouts print asset_host into <link rel="preconnect">
      app.config.action_controller.asset_host = host

      # Sprockets (app/assets): compile live from the code the box runs. nginx serves /assets from disk, where only the
      # deploy's manifest exists, so use /flash-assets (not under the nginx /assets prefix); its (empty) manifest makes the helpers use live digests.
      app.config.assets.compile = true
      app.config.assets.prefix = '/flash-assets'
      app.config.assets.debug = false
      app.config.assets.digest = true
      # Live compiles aren't thread-safe (autoprefixer's ExecJS runtime, Sprockets' caches): one at a time.
      Sprockets::Base.prepend(Flash::SerialAssets) if defined?(Sprockets::Base)
    end

    # Inside ShowExceptions/DebugExceptions so a "still building" signal never becomes a 500 page.
    initializer 'flash.build_gate' do |app|
      app.config.middleware.insert_after ActionDispatch::DebugExceptions, Flash::BuildGate
    end

    # Outermost, so it also sees errors from middleware that runs outside the executor (Raven, OpenTelemetry).
    initializer 'flash.autoload_heal', after: :load_config_initializers, before: :build_middleware_stack do |app|
      app.config.middleware.insert_before 0, Flash::AutoloadHeal
      app.config.middleware.insert_after Flash::AutoloadHeal, Flash::ReloadGate
      app.config.middleware.insert_after ActionDispatch::Reloader, Flash::AutoloadRetry
    end

    config.after_initialize do
      Webpacker::Manifest.prepend(LiveManifest) if defined?(Webpacker::Manifest)
      Flash.pin_persistent
    end
  end

  # Not StandardError on purpose: the app's pack helpers `rescue` everything and would render a page without its JS.
  class Building < Exception; end # rubocop:disable Lint/InheritException
  class BuildFailed < Exception; end # rubocop:disable Lint/InheritException

  # Asks the on-demand builder (flash_builder.js) to build an entry and waits briefly for it.
  module Builder
    SOCK = '/opt/flash/run/builder.sock'.freeze
    WAIT = Float(ENV.fetch('FLASH_BUILD_WAIT', '20')) # CloudFront/ALB cut requests at ~30-60s: answer before that

    def self.ask(line, wait)
      s = UNIXSocket.new(SOCK)
      s.write("#{line}\n")
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + wait
      loop do
        return s.gets.to_s.strip if IO.select([s], nil, nil, 0.25)
        # A queued reload waits for this request's read lock: give up, the 503 page retries on the new code.
        return :timeout if ReloadGate.pending || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
      end
    rescue Errno::ENOENT, Errno::ECONNREFUSED
      :down
    ensure
      s&.close
    end

    # :cdn when this box has no frontend source (fresh EB deploy: the CDN matches the code exactly).
    def self.ensure!(name)
      return :cdn unless File.directory?("#{APP}frontend/src/apps")

      r = ask("ensure #{name}", WAIT)
      return :cdn if r.is_a?(String) && r.start_with?('unknown') # not a frontend entry this branch builds
      raise Building, name unless r.is_a?(String) && r.start_with?('ok') # slow, starting, or restarting: page refreshes

      errors = r.split[2].to_i # "ok <ms> <errors>": surfaced as X-Flash-Build-Errors for agents and curl
      Thread.current[:flash_build_errors] = errors if errors.positive?
      :built
    end

    def self.first_error
      JSON.parse(ask('status', 2).to_s)['last']['errors'].first.to_s
    rescue StandardError
      ''
    end
  end

  # Turns Building into a self-refreshing page and BuildFailed into the webpack error, instead of a broken page.
  # Namespaces used by long-lived objects built in initializers and called outside the executor (MIT's OpenTelemetry
  # span processors run in Rack middleware). Unloading them races with those calls, so they are loaded once and kept;
  # switch.sh restarts web when their files change.
  PERSISTENT = { 'MitInstrumentation' => 'app/modules/mit_instrumentation' }.freeze
  def self.pin_persistent
    PERSISTENT.each do |name, dir|
      next unless File.directory?(APP + dir)

      ActiveSupport::Dependencies.autoload_once_paths << APP + dir
      Dir["#{APP}#{dir}/**/*.rb"].sort.each { |f| require_dependency f }
      ActiveSupport::Dependencies.autoloaded_constants.reject! { |c| c == name || c.start_with?("#{name}::") }
    end
  end

  # If a reload still races with such a call, Rails records a file as loaded while its constant is gone, and every
  # request fails until the next reload. Clear the loader under the unload lock and retry safe requests once.
  class AutoloadHeal
    def initialize(app)
      @app = app
    end

    def call(env)
      @app.call(env)
    rescue LoadError, NameError => e
      raise unless e.message.include?('Unable to autoload constant')

      Rails.logger.warn("flash: healing autoload state after: #{e.message[0, 200]}")
      ActiveSupport::Dependencies.interlock.unloading { ActiveSupport::Dependencies.clear }
      %w[GET HEAD].include?(env['REQUEST_METHOD']) ? @app.call(env) : [503, { 'Retry-After' => '1' }, ["retry\n"]]
    end
  end

  # Reload only while no request runs, so no request (of any method) can trip over constants being unloaded.
  # Requests hold the read lock; the first one that sees a new switch stamp takes the write lock (waiting for the
  # running ones), reloads if a watcher cares about the change, and lets everyone continue on the new code.
  class ReloadGate
    class << self
      attr_accessor :pending
    end

    def initialize(app)
      require 'concurrent' # ships with Rails; required here so the offline test loads this file without it
      @app = app
      @lock = Concurrent::ReentrantReadWriteLock.new
      @seen = stamp
    end

    def call(env)
      # Only the gate reloads in Puma: Rails' own per-request check would reload under a mere read lock.
      @rails_check_off ||= (Rails.application.reloader.check = -> { false }; true)
      reload_if_switched
      @lock.with_read_lock { @app.call(env) }
    end

    private

    def reload_if_switched
      return if stamp == @seen

      ReloadGate.pending = true # pages waiting on a build stop waiting, so their read locks don't hold this up
      asked = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      @lock.with_write_lock do
        ReloadGate.pending = false
        Rails.logger.info(format('flash: waited %.1fs for in-flight requests', Process.clock_gettime(Process::CLOCK_MONOTONIC) - asked))
        now = stamp
        next if now == @seen

        updated = Rails.application.reloaders.select(&:updated?)
        routes = [RoutesWhenChanged.sub_routes, Rails.application.routes_reloader].compact
        if updated.any? && (updated - routes).empty?
          redraw_routes(updated)
        elsif updated.any?
          reload_and_rewarm
        end
        @seen = now
      end
    end

    # Samples this thread's stack every 20ms; logs the hottest frames when the block takes over 2s.
    def profile_slow(what, over = 2)
      me = Thread.current
      hits = Hash.new(0)
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      sampler = Thread.new do
        loop do
          sleep 0.02
          bt = me.backtrace || []
          f = bt.find { |l| l.include?('/gems/') && !l.include?('/flash_railtie') } || bt.first
          hits["#{f.to_s.sub(%r{.*/gems/}, '')[0, 120]} @ #{bt.first.to_s.sub(%r{.*/(gems|current)/}, '')[0, 100]}"] += 1
        end
      end
      yield
    ensure
      sampler&.kill
      took = Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0
      if took > over
        top = hits.sort_by { |_, n| -n }.first(6).map { |f, n| "#{n}x #{f}" }.join(' | ')
        Rails.logger.warn(format('flash: %s slow (%.1fs), hottest: %s', what, took, top))
      end
    end

    def gc_note(before)
      now = GC.stat
      format('(gc: %d major, %d minor; %dk live slots)', now[:major_gc_count] - before[:major_gc_count],
             now[:minor_gc_count] - before[:minor_gc_count], now[:heap_live_slots] / 1000)
    end

    # Only routes files changed: redraw them and keep every loaded class (~1.2s instead of ~2.5s with unload + re-load).
    def redraw_routes(updated)
      gc = GC.stat
      t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      routes = Rails.application.routes_reloader
      (updated - [routes]).each(&:execute) # sub-files first: marks routes dirty
      profile_slow('routes redraw') { routes.execute }
      Flash::ViewCache.check
      Rails.logger.info(format('flash: routes redrawn in %.1fs (classes kept) %s', Process.clock_gettime(Process::CLOCK_MONOTONIC) - t, gc_note(gc)))
    end

    # Load again, by full name and before any request resumes, the namespaces loaded before the reload. A request's
    # own lookup can start from a stale parent module (namespaces spread over app/modules, app/services, ... or nested
    # in a gem's module) and fail with "expected ... to define it"; a full-name lookup always starts fresh. Leaf
    # classes autoload on first use as in plain Rails dev: re-loading all ~1700 took 2.3s in a warm process.
    def reload_and_rewarm
      loaded = ActiveSupport::Dependencies.autoloaded_constants.dup
      names = Flash.rewarm_set(loaded)
      gc = GC.stat
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      me = Thread.current
      watchdog = Thread.new do
        sleep 2
        (Thread.list - [me, Thread.current]).each do |th|
          top = (th.backtrace || []).reject { |l| l.include?('/monitor.rb') }.first(4).join(' <- ')
          Rails.logger.warn("flash: reload slow; thread #{th.name || th.object_id} #{th.status}: #{top}")
        end
      end
      profile_slow('reload!', 1) { Rails.application.reloader.reload! }
      watchdog.kill
      t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      failed = profile_slow('re-load') do
        names.reject do |n|
          n.constantize
        rescue ScriptError, StandardError => e
          Rails.logger.info("flash: re-load #{n} failed: #{e.class}: #{e.message.lines.first&.strip}")
          false
        end
      end
      Rails.logger.info(format('flash: reloaded in %.1fs; re-loaded %d of %d constants in %.1fs (%d failed)', t - t0,
                               names.size, loaded.size, Process.clock_gettime(Process::CLOCK_MONOTONIC) - t, failed.size) + ' ' + gc_note(gc))
    end

    def stamp
      File.mtime(STAMP).to_f
    rescue Errno::ENOENT
      0
    end
  end

  # Rails 5.2 lets a request that is waiting to autoload proceed through another thread's unload; it then checks the
  # constant on the old parent module and fails with "Unable to autoload constant". A second try resolves it fresh.
  class AutoloadRetry
    def initialize(app)
      @app = app
    end

    def call(env)
      @app.call(env)
    rescue LoadError, NameError => e
      raise unless e.message.include?('Unable to autoload constant') && %w[GET HEAD].include?(env['REQUEST_METHOD'])

      Rails.logger.warn("flash: retrying after a reload race: #{e.message[0, 160]}")
      @app.call(env)
    end
  end

  class BuildGate
    def initialize(app)
      @app = app
    end

    def call(env)
      Thread.current[:flash_build_errors] = nil
      status, headers, body = @app.call(env)
      errors = Thread.current[:flash_build_errors]
      headers['X-Flash-Build-Errors'] = errors.to_s if errors
      [status, headers, body]
    rescue Building => e
      page(503, "Building #{e.message} on this flash box…", 'This page refreshes by itself when the build is ready.',
           'Refresh' => '3', 'Retry-After' => '3')
    rescue BuildFailed => e
      Rails.logger.warn("flash: build failed page for #{e.message.lines.first&.strip}")
      page(500, "Frontend build failed for #{e.message.lines.first}", e.message.lines.drop(1).join)
    end

    private

    def page(status, title, detail, headers = {})
      esc = ->(t) { ERB::Util.html_escape(t) }
      body = "<!doctype html><title>#{esc[title]}</title><body style=\"font:15px system-ui;margin:3em\">" \
             "<h2>#{esc[title]}</h2><pre style=\"white-space:pre-wrap\">#{esc[detail]}</pre></body>"
      [status, { 'Content-Type' => 'text/html; charset=utf-8', 'Cache-Control' => 'no-store', 'X-Flash' => 'build' }.merge(headers), [body]]
    end
  end

  # Frontend entries come from public/packs-flash (built on this box on demand), never from the deployed CDN build,
  # so pages run the code the box is on. Other manifest keys (images, etc.) still come from the deploy.
  module LiveManifest
    LIVE = '/var/app/current/public/packs-flash/manifest.json'.freeze

    def lookup_pack_with_chunks!(name, pack_type = {})
      return super unless name.to_s.start_with?('frontend/', 'javascript/') && Builder.ensure!(name.to_s) == :built

      # Only the box-built manifest: never let a concurrently evicted entry fall back to the deployed CDN copy.
      live = data_and_entrypoints.last
      type = { javascript: 'js', stylesheet: 'css' }.fetch(pack_type[:type], pack_type[:type].to_s)
      entry = live[name.to_s] || raise(BuildFailed, "#{name}\n#{Builder.first_error}")
      # JS-only entries have no css: raise what webpacker raises, which the app's helper rescues.
      entry[type] || raise(Webpacker::Manifest::MissingEntryError, "#{name} has no #{type} in #{LIVE}")
    end

    def data
      data_and_entrypoints.first
    end

    private

    # [data, live entrypoints], cached per manifest mtimes as one value: Puma threads share this object, and webpack
    # rewrites the file in place, so a half-written read is not cached (the next lookup reads it again).
    def data_and_entrypoints(tries = 40)
      key = [config.public_manifest_path, LIVE].map { |f| File.mtime(f).to_f rescue 0 }
      cached = @live
      return cached[1] if cached && cached[0] == key

      base = load
      return [base, {}] unless File.exist?(LIVE) && File.directory?("#{APP}frontend/src/apps") # leftovers after an EB deploy

      live = JSON.parse(File.read(LIVE))
      entrypoints = live['entrypoints'] || {}
      value = [base.merge(live).merge('entrypoints' => (base['entrypoints'] || {}).merge(entrypoints)), entrypoints]
      @live = [key, value]
      value
    rescue JSON::ParserError
      raise if (tries -= 1).zero?

      sleep 0.05 # webpack mid-write
      data_and_entrypoints(tries)
    end
  end
end
