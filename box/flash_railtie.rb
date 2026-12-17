# Staging-only flash mode: reload code when switch.sh touches STAMP, instead of restarting Puma/Sidekiq.
require 'socket'
require 'json'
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
      sub_routes = Trigger.new([], "#{APP}config/routes" => ['rb']) {}
      app.reloaders << sub_routes
      app.reloader.to_run { sub_routes.execute_if_updated }
      app.executor.to_run { Flash::ViewCache.check }

      # Flash frontend: /packs-flash/* is built on this box, so serve it here (nginx proxies everything) and keep it relative.
      app.config.public_file_server.enabled = true
      app.config.public_file_server.headers = { 'Cache-Control' => 'no-cache' }
      cdn = app.config.action_controller.asset_host || app.config.asset_host
      app.config.action_controller.asset_host = proc { |source| source.start_with?('/packs-flash/') ? nil : cdn }
    end

    # Inside ShowExceptions/DebugExceptions so a "still building" signal never becomes a 500 page.
    initializer 'flash.build_gate' do |app|
      app.config.middleware.insert_after ActionDispatch::DebugExceptions, Flash::BuildGate
    end

    config.after_initialize do
      Webpacker::Manifest.prepend(LiveManifest) if defined?(Webpacker::Manifest)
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
      IO.select([s], nil, nil, wait) ? s.gets.to_s.strip : :timeout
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
      data
      type = { javascript: 'js', stylesheet: 'css' }.fetch(pack_type[:type], pack_type[:type].to_s)
      entry = (@live_entrypoints || {})[name.to_s] || raise(BuildFailed, "#{name}\n#{Builder.first_error}")
      # JS-only entries have no css: raise what webpacker raises, which the app's helper rescues.
      entry[type] || raise(Webpacker::Manifest::MissingEntryError, "#{name} has no #{type} in #{LIVE}")
    end

    def data
      key = [config.public_manifest_path, LIVE].map { |f| File.mtime(f).to_f rescue 0 }
      return @live_data if @live_key == key

      @live_key = key
      @live_data = merge_live(load)
    end

    private

    def merge_live(base)
      return base unless File.exist?(LIVE) && File.directory?("#{APP}frontend/src/apps") # leftovers after an EB deploy

      live = JSON.parse(File.read(LIVE))
      @live_entrypoints = live['entrypoints'] || {}
      base.merge(live).merge('entrypoints' => (base['entrypoints'] || {}).merge(live['entrypoints'] || {}))
    rescue JSON::ParserError
      base # webpack mid-write; next lookup retries
    end
  end
end
