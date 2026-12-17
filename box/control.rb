# Flash control API for this staging box. Listens on 127.0.0.1 only; reached through an SSM port-forward
# (IAM decides who can open it). A request needs X-Flash-Token (box keeps only its hash) AND X-Flash-Identity
# proving the caller is the AWS identity that token is bound to, so a leaked token alone does nothing.
require 'webrick'
require 'digest'
require 'open3'
require 'socket'
require 'json'
require 'net/http'
require 'uri'
require 'cgi'
require 'fileutils'

L = ENV.fetch('FLASH_HOME', '/opt/flash').freeze
TOKENS = "#{L}/secrets/tokens".freeze
AUDIT = "#{L}/run/audit.log".freeze
APP = ENV.fetch('FLASH_APP_DIR', '/var/app/current').freeze
AS_APP = ENV['FLASH_LOCAL_TEST'] ? [] : %w[sudo -u webapp] # local self-test runs as you
SWITCH = ENV.fetch('FLASH_SWITCH', '/opt/flash/switch.sh').freeze
HOST = ENV.fetch('FLASH_HOST') { File.read("#{L}/host").strip rescue 'localhost' }.freeze
LOGS = {
  'switch' => "#{L}/run/switch.log", 'webpack' => "#{L}/run/webpack.log", 'runner' => "#{L}/run/runner.log",
  'audit' => AUDIT, 'web' => '/var/log/puma/puma.log', 'sidekiq' => '/var/app/current/log/sidekiq_worker.log',
  'rails' => '/var/app/current/log/staging.log'
}.freeze

def sh(*cmd, input: nil)
  out, st = Open3.capture2e(*cmd, stdin_data: input.to_s)
  [out, st.success?]
end

def same?(a, b) # constant-time compare
  a.bytesize == b.bytesize && a.bytes.zip(b.bytes).reduce(0) { |acc, (x, y)| acc | (x ^ y) }.zero?
end

STS_HOSTS = %w[sts.us-west-2.amazonaws.com sts.amazonaws.com].freeze
SCOPE = { '/rails' => 'rails', '/sh' => 'sh' }.freeze # every other endpoint needs 'deploy'
PROOFS = {} # sha(proof url) => [arn, valid_until]

# X-Flash-Identity is a presigned STS GetCallerIdentity URL made with the caller's own AWS credentials.
# Running it tells us who the caller is; a leaked one only proves identity, and only for <=15 min.
def caller_arn(url)
  key = Digest::SHA256.hexdigest(url)
  hit = PROOFS[key]
  return hit[0] if hit && hit[1] > Time.now

  u = URI.parse(url)
  q = CGI.parse(u.query.to_s)
  return unless u.scheme == 'https' && STS_HOSTS.include?(u.host) && u.path == '/' && q['Action'] == ['GetCallerIdentity']

  d = q['X-Amz-Date'][0].to_s.match(/\A(\d{4})(\d\d)(\d\d)T(\d\d)(\d\d)(\d\d)Z\z/) or return
  t = Time.utc(*d.captures.map(&:to_i))
  until_t = t + [q['X-Amz-Expires'][0].to_i, 900].min
  return if until_t <= Time.now

  res = Net::HTTP.start(u.host, 443, use_ssl: true, open_timeout: 3, read_timeout: 5) { |h| h.get(u.request_uri) }
  arn = res.is_a?(Net::HTTPOK) && res.body[%r{<Arn>([^<]+)</Arn>}, 1]
  return unless arn

  PROOFS.delete_if { |_, v| v[1] <= Time.now }
  PROOFS[key] = [arn, until_t]
  arn
rescue StandardError
  nil
end

# tokens file: "<sha256> <name> <expires_epoch> <scopes,csv> <arn-or-arn/*>". Re-read per request so revoke is instant.
# Returns [name, nil] when allowed, [name_or_nil, reason] when not.
def check(req)
  given = req['X-Flash-Token'].to_s
  return [nil, 'no token'] if given.empty?

  sha = Digest::SHA256.hexdigest(given)
  row = File.foreach(TOKENS).map(&:split).find { |r| r.size == 5 && same?(r[0], sha) }
  return [nil, 'unknown token'] unless row

  _, name, exp, scopes, pattern = row
  return [name, 'expired'] if Time.now.to_i >= exp.to_i
  return [name, 'scope'] unless scopes.split(',').include?(SCOPE.fetch(req.path, 'deploy'))

  arn = caller_arn(req['X-Flash-Identity'].to_s)
  return [name, 'no identity proof'] unless arn
  return [name, "identity #{arn}"] unless File.fnmatch(pattern, arn)

  [name, nil]
rescue Errno::ENOENT
  [nil, 'no tokens file']
end

# A normal EB deploy replaces the app dir (no .git): start a fresh store, and re-snapshot so undo restores that deploy.
def ensure_repo
  return if File.directory?("#{APP}/.git")

  sh('bash', '-c', 'set -e; snap="$1.pre-flash"; if [ -z "$FLASH_LOCAL_TEST" ]; then rm -rf "$snap"; cp -al "$1" "$snap"; fi', '_', APP)
  sh(*AS_APP, 'bash', '-c', 'set -e; cd "$1"; git init -q; git config gc.auto 0; ' \
     'printf "/public/packs-flash/\\n/public/__flash/\\n" > .git/info/exclude', '_', APP)
end

def builder(line, wait)
  s = UNIXSocket.new("#{L}/run/builder.sock")
  s.write("#{line}\n")
  IO.select([s], nil, nil, wait) ? s.gets.to_s : "timeout after #{wait}s\n"
rescue Errno::ENOENT, Errno::ECONNREFUSED
  "builder not running (starts with the first push that has frontend code)\n"
ensure
  s&.close
end

def runner(code)
  unless File.socket?("#{L}/run/runner.sock") && system('systemctl', 'is-active', '--quiet', 'flash-runner')
    system('systemctl', 'start', 'flash-runner')
    240.times { break if File.socket?("#{L}/run/runner.sock"); sleep 0.5 }
  end
  # A restarted runner leaves its old socket file until it has booted: wait for it to listen.
  s = nil
  240.times do
    s = UNIXSocket.new("#{L}/run/runner.sock")
    break
  rescue Errno::ECONNREFUSED, Errno::ENOENT
    sleep 0.5
  end
  return "runner did not come up (see: flash logs runner)\n" unless s
  s.write(code)
  s.close_write
  s.read
ensure
  s&.close
end

server = WEBrick::HTTPServer.new(BindAddress: '127.0.0.1', Port: ENV.fetch('FLASH_PORT', 7711).to_i, AccessLog: [], Logger: WEBrick::Log.new($stderr, WEBrick::Log::WARN))

server.mount_proc '/' do |req, res|
  res['Content-Type'] = 'text/plain; charset=utf-8'
  who, denied = check(req)
  # the CLI's tunnel probe is an unauthenticated GET /; keep it out of the audit
  unless req.path == '/' && who.nil?
    File.open(AUDIT, 'a') { |f| f.puts "#{Time.now.utc.strftime('%FT%TZ')} #{who || '-'} #{req.request_method} #{req.path}#{denied && " DENIED(#{denied})"}" }
  end
  if denied
    res.status = 401
    res.body = "unauthorized\n"
    next
  end
  q = WEBrick::HTTPUtils.parse_query(req.query_string.to_s) # POST bodies are payloads, params live in the URL
  body, ok =
    case [req.request_method, req.path]
    when %w[GET /whoami]
      ["#{who} on #{HOST}\n", true]
    when %w[GET /status]
      st = File.read('/var/app/current/public/__flash/status.json') rescue '{}'
      svc, = sh('systemctl', 'is-active', 'web', 'sidekiq', 'flash-runner', 'flash-webpack')
      mem, = sh('free', '-m')
      ["#{st}\nservices (web sidekiq runner builder): #{svc.split.join(' ')}\nbuilder: #{builder('status', 2)}#{mem}", true]
    when %w[GET /have]
      ensure_repo
      # commits whose full trees the box holds, newest first: the CLI sends only objects missing from one of them
      sh(*AS_APP, 'git', '-C', APP, 'for-each-ref', '--sort=-creatordate', '--count=50', '--format=%(objectname)', 'refs/flash/got/')
    when %w[GET /blobs]
      ensure_repo
      # First push only: hash the deployed files into the box's git store so the CLI skips everything already here
      # (most of the 550 MB is images/jars the EB deploy already put on disk).
      sh(*AS_APP, 'bash', '-c', 'set -e; cd "$1"; export GIT_INDEX_FILE="$2"; rm -f "$2"; git add -A . >/dev/null 2>&1 || true; ' \
         'git ls-files -s | cut -d" " -f2 | sort -u | xz -1 -T0; rm -f "$2"', '_', APP, "#{L}/run/seed.index")
    when %w[POST /switch]
      ensure_repo
      sha = q['commit'].to_s
      next (res.status = 400; res.body = "commit must be a full sha\n") unless sha =~ /\A\h{40}\z/
      pack = "#{L}/run/incoming.pack"
      File.open(pack, 'wb') { |f| req.body { |chunk| f.write(chunk) } } # streamed: the first push is ~550 MB
      out = ''
      if File.size(pack) > 0
        out, ok = sh(*AS_APP, 'bash', '-c',
                     'set -eo pipefail; cd "$1"; case "$4" in xz) xz -dc < "$2" ;; none) cat "$2" ;; *) exit 9 ;; esac | git index-pack --stdin --fix-thin >/dev/null; grep -qx "$3" .git/shallow 2>/dev/null || echo "$3" >> .git/shallow; ' \
                     'git update-ref "refs/flash/got/$3" "$3"; ' \
                     'git for-each-ref --sort=-creatordate --format="%(refname)" refs/flash/got/ | tail -n +51 | xargs -r -n1 git update-ref -d',
                     '_', APP, pack, sha, q.fetch('enc', 'none'))
        File.delete(pack)
        next (res.status = 500; res.body = "unpack failed\n#{out}") unless ok
      end
      o, ok = sh(SWITCH, sha, q['label'].to_s.empty? ? sha : q['label'])
      [out + o, ok]
    when %w[POST /warm]
      # Prebuild entries (e.g. frontend/mba) so the first page view doesn't wait.
      names = q['names'].to_s.split(',').select { |n| n =~ %r{\A(frontend|javascript)/[\w./-]+\z} }
      names.empty? ? ["names=frontend/<app>[,...] required\n", false] : [builder("ensure #{names.join(' ')}", 600), true]
    when %w[POST /migrate]
      act, ver = q['action'].to_s, q['version'].to_s
      if !%w[status preview up down].include?(act) || (act == 'down' && ver !~ /\A\d{1,14}\z/)
        ["usage: action=status|preview|up|down (down needs version=<digits>)\n", false]
      elsif %w[up down].include?(act) && q['yes'] != '1'
        ["#{act} changes the database: re-run with --yes\n", false]
      else
        out = runner("FLASH_MIGRATE = [#{act.inspect}, #{ver.inspect}]; load '#{L}/migrate.rb'")
        ok = out.sub!("FLASH_MIGRATE_OK\n", '') ? true : false
        out = out.sub(/^=> .*\n\z/, '') # runner's echo of the last value
        # Running Puma has the old columns cached: reload everything, as after a switch.
        (File.write("#{L}/run/changed.files", ''); FileUtils.touch("#{L}/reload.stamp")) if ok && %w[up down].include?(act)
        [out, ok]
      end
    when %w[POST /rails]
      [runner(req.body.to_s), true]
    when %w[GET /logs]
      f = LOGS[q['name'].to_s]
      f ? sh('tail', '-n', q.fetch('n', '80').to_i.to_s, f) : ["logs: #{LOGS.keys.join(', ')}\n", false]
    when %w[POST /sh]
      sh('bash', '-c', req.body.to_s)
    else
      ["endpoints: GET /whoami /status /logs?name=&n=  GET /have /blobs  POST /switch?commit=&label= (body: git pack) /warm?names= /migrate?action=&version=&yes= /rails /sh\n", true]
    end
  res.status = ok ? 200 : 500
  res.body = body
end

trap('TERM') { server.shutdown }
server.start
