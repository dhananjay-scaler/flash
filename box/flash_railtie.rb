# Staging-only flash mode: reload code when switch.sh touches STAMP, instead of restarting Puma/Sidekiq.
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

  class Railtie < ::Rails::Railtie
    # Runs right after config/environments/staging.rb, before anything reads these settings.
    initializer 'flash.reload', after: :load_environment_config, before: :load_environment_hook do |app|
      raise 'flash runs on staging only' unless Rails.env.staging?

      app.config.cache_classes = false
      app.config.eager_load = false
      app.config.reload_classes_only_on_change = true
      app.config.file_watcher = Trigger

      # Flash frontend: /packs-flash/* is built on this box, so serve it here (nginx proxies everything) and keep it relative.
      app.config.public_file_server.enabled = true
      app.config.public_file_server.headers = { 'Cache-Control' => 'no-cache' }
      cdn = app.config.action_controller.asset_host || app.config.asset_host
      app.config.action_controller.asset_host = proc { |source| source.start_with?('/packs-flash/') ? nil : cdn }
    end

    config.after_initialize do
      Webpacker::Manifest.prepend(LiveManifest) if defined?(Webpacker::Manifest)
    end
  end

  # Overlays public/packs-flash/manifest.json (changed apps) on the deployed CDN manifest; re-reads only when either file changes.
  module LiveManifest
    LIVE = '/var/app/current/public/packs-flash/manifest.json'.freeze

    def data
      key = [config.public_manifest_path, LIVE].map { |f| File.mtime(f).to_f rescue 0 }
      return @live_data if @live_key == key

      @live_key = key
      @live_data = merge_live(load)
    end

    private

    def merge_live(base)
      return base unless File.exist?(LIVE)

      live = JSON.parse(File.read(LIVE))
      base.merge(live).merge('entrypoints' => (base['entrypoints'] || {}).merge(live['entrypoints'] || {}))
    rescue JSON::ParserError
      base # webpack mid-write; next lookup retries
    end
  end
end
