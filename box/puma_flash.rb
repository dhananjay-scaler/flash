# Single process, no preload: boots lazily and reloads code in place.
directory '/var/app/current'
rackup '/opt/flash/config.ru'
threads 5, 5
workers 0
bind 'unix:///var/run/puma/my_app.sock'
pidfile '/var/run/puma/puma.pid'
stdout_redirect '/var/log/puma/puma.log', '/var/log/puma/puma.log', true
