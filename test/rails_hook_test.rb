# Offline test of the Rails side of on-demand builds (box/flash_railtie.rb) against a fake builder socket.
# Run: ruby test/rails_hook_test.rb   (any Ruby >= 2.5; no Rails or Webpacker needed)
require 'json'
require 'erb'
require 'socket'
require 'tmpdir'

module Rails
  require 'logger'
  def self.logger
    @logger ||= Logger.new(File::NULL)
  end

  class Railtie
    def self.initializer(*); end

    def self.config
      Struct.new(:x) { def after_initialize; end }.new
    end
  end
end

module ActionDispatch
  class DebugExceptions; end
end

module Webpacker
  class Manifest # just enough of webpacker 4.2's Manifest
    class MissingEntryError < StandardError; end
    Cfg = Struct.new(:public_manifest_path)
    def initialize(path)
      @path = path
    end

    def config
      Cfg.new(@path)
    end

    def load
      JSON.parse(File.read(@path))
    end

    def data
      load
    end

    def lookup_pack_with_chunks(name, t = {})
      data['entrypoints'].dig(name, t[:type] == :stylesheet ? 'css' : 'js')
    end

    def lookup_pack_with_chunks!(name, t = {})
      lookup_pack_with_chunks(name, t) || raise('missing entry')
    end
  end
end

load File.expand_path('../box/flash_railtie.rb', __dir__)

dir = Dir.mktmpdir
app = "#{dir}/app/"
Dir.mkdir(app)
%w[frontend frontend/src frontend/src/apps public public/packs-flash].each { |d| Dir.mkdir(app + d) }
sock = "#{dir}/builder.sock"
{ APP: app }.each { |k, v| Flash.send(:remove_const, k); Flash.const_set(k, v) }
Flash::Builder.send(:remove_const, :SOCK); Flash::Builder.const_set(:SOCK, sock)
Flash::LiveManifest.send(:remove_const, :LIVE); Flash::LiveManifest.const_set(:LIVE, "#{app}public/packs-flash/manifest.json")
File.write("#{dir}/cdn.json", JSON.dump('entrypoints' => { 'frontend/mba' => { 'js' => ['https://cdn/mba-OLD.js'] },
                                                          'other/thing' => { 'js' => ['https://cdn/other.js'] } }))
File.write("#{app}public/packs-flash/manifest.json",
           JSON.dump('entrypoints' => { 'frontend/mba' => { 'js' => ['/packs-flash/js/frontend/mba.js'], 'css' => ['/packs-flash/css/frontend/mba.css'] } }))
Webpacker::Manifest.prepend(Flash::LiveManifest)

# Fake builder: answers per entry name like flash_builder.js does.
replies = { 'frontend/mba' => 'ok 900 0', 'frontend/broken' => 'ok 900 3', 'frontend/gone' => 'unknown frontend/gone',
            'frontend/slow' => nil, 'frontend/missing' => 'ok 10 1' }
server = UNIXServer.new(sock)
Thread.new do
  loop do
    c = server.accept
    line = c.gets.to_s.split
    if line[0] == 'status'
      c.puts JSON.dump('last' => { 'errors' => ["Module not found: Can't resolve 'x'"] })
    elsif (r = replies[line[1]])
      c.puts r
    end # nil = never answers (slow build)
    c.close unless line[1] == 'frontend/slow'
  end
end

fail_count = 0
check = ->(cond, msg) { puts "#{cond ? 'ok  ' : 'FAIL'} #{msg}"; fail_count += 1 unless cond }
m = -> { Webpacker::Manifest.new("#{dir}/cdn.json") }
page = ->(name) { ->(_env) { m.call.lookup_pack_with_chunks!(name, type: :javascript); [200, {}, ['page']] } }

check[m.call.lookup_pack_with_chunks!('frontend/mba', type: :javascript) == ['/packs-flash/js/frontend/mba.js'], 'built entry served from the box, not the CDN']
check[m.call.lookup_pack_with_chunks!('frontend/mba', type: :stylesheet) == ['/packs-flash/css/frontend/mba.css'], 'css from the box too']
check[m.call.lookup_pack_with_chunks!('other/thing', type: :javascript) == ['https://cdn/other.js'], 'non-frontend keys still from the deploy']
live = "#{app}public/packs-flash/manifest.json"
good = File.read(live)
shared = m.call
shared.lookup_pack_with_chunks!('frontend/mba', type: :javascript)
File.write(live, good[0, 20]) # webpack mid-write
Thread.new { sleep 0.2; File.write(live, good); File.utime(Time.now + 5, Time.now + 5, live) }
got = shared.lookup_pack_with_chunks!('frontend/mba', type: :javascript)
check[got == ['/packs-flash/js/frontend/mba.js'], 'half-written manifest: waits for the full file, never caches the partial read']
fell_back = begin; m.call.lookup_pack_with_chunks!('frontend/gone', type: :javascript); false; rescue RuntimeError => e; e.message == 'missing entry'; end
check[fell_back, 'entry the builder does not know: handled by the deploy manifest as before']

st, h, = Flash::BuildGate.new(page['frontend/mba']).call({})
check[st == 200 && h['X-Flash-Build-Errors'].nil?, 'clean build: page passes, no error header']
File.write("#{app}public/packs-flash/manifest.json", JSON.dump('entrypoints' => { 'frontend/broken' => { 'js' => ['/packs-flash/js/b.js'] } }))
st, h, = Flash::BuildGate.new(page['frontend/broken']).call({})
check[st == 200 && h['X-Flash-Build-Errors'] == '3', 'build with errors: page still served, X-Flash-Build-Errors: 3']
# Like the app's sources_from_pack_manifest_entrypoints: bare rescue, so a JS-only entry gets no style tag.
styles = ->(_env) { css = begin; m.call.lookup_pack_with_chunks!('frontend/broken', type: :stylesheet); rescue; nil; end; [200, {}, [css.inspect]] }
st, _, body = Flash::BuildGate.new(styles).call({})
check[st == 200 && body.first == 'nil', 'JS-only entry asked for css: page renders without styles (was a 500 on staging-3)']
st, _, body = Flash::BuildGate.new(page['frontend/missing']).call({})
check[st == 500 && body.first.include?('resolve'), 'entry missing after build: 500 page shows the webpack error']

Flash::Builder.send(:remove_const, :WAIT); Flash::Builder.const_set(:WAIT, 0.5)
st, h, body = Flash::BuildGate.new(page['frontend/slow']).call({})
check[st == 503 && h['Refresh'] == '3' && body.first.include?('Building frontend/slow'), 'slow build: 503 page that refreshes itself']
Flash::Builder.send(:remove_const, :WAIT); Flash::Builder.const_set(:WAIT, 10)
Flash::ReloadGate.pending = true
t0 = Time.now
st, = Flash::BuildGate.new(page['frontend/slow']).call({})
Flash::ReloadGate.pending = false
check[st == 503 && Time.now - t0 < 1, 'reload queued: a page waiting on a build gives up at once (its read lock held reloads up to 20s)']
Flash::Builder.send(:remove_const, :SOCK); Flash::Builder.const_set(:SOCK, "#{dir}/none.sock")
st, = Flash::BuildGate.new(page['frontend/mba']).call({})
check[st == 503, 'builder down/restarting: 503 refresh page, never the wrong JS']

Flash.send(:remove_const, :APP); Flash.const_set(:APP, "#{dir}/eb-deployed/")
check[m.call.lookup_pack_with_chunks!('frontend/mba', type: :javascript) == ['https://cdn/mba-OLD.js'], 'no frontend source (fresh EB deploy): CDN, which matches that deploy']

draws = 0
routes = Class.new { attr_accessor :changed; define_method(:updated?) { changed }; define_method(:execute) { draws += 1 } }.new
routes.singleton_class.prepend(Flash::RoutesWhenChanged)
routes.execute
check[draws == 1, 'routes: first draw always runs']
routes.execute
check[draws == 1, 'routes: no routes change, no redraw (was ~1s per Ruby edit)']
routes.changed = true; routes.execute
check[draws == 2, 'routes: routes.rb changed, redraw']
routes.changed = false; Flash::RoutesWhenChanged.dirty = true; routes.execute; routes.execute
check[draws == 3, 'routes: sub-file changed, redraw once']

warm = Flash.rewarm_set(%w[User EventGroups EventGroups::Constants EventGroups::Show Recaptcha::V3::Constants Admin::Panel])
check[warm == %w[EventGroups Recaptcha::V3::Constants Admin::Panel], "re-warm: namespaces and gem-parented names only, leaf classes autoload (got #{warm.inspect})"]

exit(fail_count.zero? ? 0 : 1)
