#!/usr/bin/env bash
# Same as EB's /tmp/sidekiq_worker.sh, plus -r so the flash railtie loads.
cd /var/app/current
export PATH=$PATH:/opt/elasticbeanstalk/.rbenv/shims:/opt/elasticbeanstalk/.rbenv/bin:/usr/local/bin:/usr/bin:/usr/local/sbin:/usr/sbin
export RBENV_ROOT=/opt/elasticbeanstalk/.rbenv RBENV_SHELL=bash RBENV_VERSION=2.5.9
export HOME=/var/app/current/tmp
export SIDEKIQ_CONFIG_FILE="config/sidekiq.yml"
source /tmp/paramstore_env.sh
[[ "$DISABLE_SIDEKIQ" == "true" ]] && exit 0
[[ "$SIDEKIQ_CANARY_MODE" == "true" ]] && export SIDEKIQ_CONFIG_FILE="config/sidekiq_canary.yml"
LD_PRELOAD=/usr/lib64/libjemalloc.so exec bundle exec sidekiq -e "$RACK_ENV" -C "$SIDEKIQ_CONFIG_FILE" \
  -r /opt/flash/sidekiq_boot.rb >> /var/app/current/log/sidekiq_worker.log 2>&1
