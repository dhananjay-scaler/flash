# Staging-only flash mode: reload code when switch.sh touches STAMP, instead of restarting Puma/Sidekiq.
require 'socket'
require 'json'
require 'monitor'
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
      attr_accessor :dirty
    end

    def execute
      return unless !@flash_drawn || updated? || RoutesWhenChanged.dirty

      RoutesWhenChanged.dirty = false
      @flash_drawn = true
      super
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
      app.reloaders << sub_routes
      app.reloader.to_run { sub_routes.execute_if_updated }
      app.routes_reloader.singleton_class.prepend(RoutesWhenChanged)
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
      @lock.with_write_lock do
        ReloadGate.pending = false
        now = stamp
        next if now == @seen

        t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        updated = Rails.application.reloaders.map(&:updated?).any?
        Rails.logger.info(format('flash: change check %.1fs', Process.clock_gettime(Process::CLOCK_MONOTONIC) - t))
        reload_and_rewarm if updated
        @seen = now
      end
    end

    # Load again, by full name and before any request resumes, what was loaded before the reload. A request's own
    # lookup can start from a stale parent module (namespaces spread over app/modules, app/services, ... or nested in
    # a gem's module) and fail with "expected ... to define it"; a full-name lookup always starts fresh.
    def reload_and_rewarm
      names = ActiveSupport::Dependencies.autoloaded_constants.dup
      t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Rails.application.reloader.reload!
      t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      failed = names.reject do |n|
        n.constantize
      rescue ScriptError, StandardError => e
        Rails.logger.info("flash: re-load #{n} failed: #{e.class}: #{e.message.lines.first&.strip}")
        false
      end
      Rails.logger.info(format('flash: reloaded in %.1fs; re-loaded %d constants in %.1fs (%d failed)', t - t0,
                               names.size, Process.clock_gettime(Process::CLOCK_MONOTONIC) - t, failed.size))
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
