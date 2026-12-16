# Loads the flash railtie before the app initializes, then runs the branch's own config.ru unchanged.
require '/var/app/current/config/application'
require '/opt/flash/flash_railtie'
instance_eval(File.read('/var/app/current/config.ru'), '/var/app/current/config.ru')
