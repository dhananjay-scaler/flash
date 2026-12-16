#!/usr/bin/env bash
# flash-runner.service: pre-booted lazy Rails for `flash rails`; exits on its own after 15 min idle.
cd /var/app/current
source /tmp/paramstore_env.sh
LD_PRELOAD=/usr/lib64/libjemalloc.so exec bundle exec ruby /opt/flash/runner_server.rb >> /opt/flash/run/runner.log 2>&1
