# Pre-booted lazy Rails that forks per command, so `flash rails '<ruby>'` answers in well under a second.
# Listens on a unix socket only reachable by root/webapp. Client sends code, half-closes, reads output.
require 'socket'
SOCK = '/opt/flash/run/runner.sock'.freeze
STAMP = '/opt/flash/reload.stamp'.freeze

require '/var/app/current/config/application'
require '/opt/flash/flash_railtie'
require '/var/app/current/config/environment'
booted_stamp = (File.mtime(STAMP).to_f rescue 0)
ActiveRecord::Base.connection_pool.disconnect! if defined?(ActiveRecord::Base)

File.delete(SOCK) if File.exist?(SOCK)
server = UNIXServer.new(SOCK)
File.chmod(0o660, SOCK)
trap('CHLD') { begin; loop { Process.wait(-1, Process::WNOHANG) || break }; rescue Errno::ECHILD; end }
$stdout.puts "runner ready (pid #{Process.pid})"
$stdout.flush

IDLE = Integer(ENV.fetch('FLASH_RUNNER_IDLE', 900))
loop do
  # Free the memory when nobody has used it for a while; control.rb starts it again on demand.
  exit(0) unless IO.select([server], nil, nil, IDLE)
  client = server.accept
  code = client.read
  # Code switched since the last command: unload stale constants once here, so every fork starts current.
  now = (File.mtime(STAMP).to_f rescue 0)
  if now > booted_stamp
    Rails.application.reloader.reload!
    ActiveRecord::Base.connection_pool.disconnect! if defined?(ActiveRecord::Base)
    booted_stamp = now
  end
  fork do
    server.close
    $stdout.reopen(client)
    $stderr.reopen(client)
    $stdout.sync = true
    ActiveRecord::Base.establish_connection if defined?(ActiveRecord::Base)
    begin
      result = TOPLEVEL_BINDING.eval(code, 'flash-rails')
      puts "=> #{result.inspect}"
    rescue Exception => e # rubocop:disable Lint/RescueException -- report everything back to the caller
      puts "#{e.class}: #{e.message}", e.backtrace.first(15)
    end
    exit!(0)
  end
  client.close
end
