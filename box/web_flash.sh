#!/usr/bin/env bash
# Replaces /tmp/puma_server.sh via a systemd drop-in while flash mode is on.
cd /var/app/current
source /tmp/paramstore_env.sh
LD_PRELOAD=/usr/lib64/libjemalloc.so exec bundle exec puma -C /opt/flash/puma_flash.rb
