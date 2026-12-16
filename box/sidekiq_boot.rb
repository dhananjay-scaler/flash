# Sidekiq -r entry: same live railtie as Puma, so jobs pick up switched code without a restart.
require '/var/app/current/config/application'
require '/opt/flash/flash_railtie'
require '/var/app/current/config/environment'
