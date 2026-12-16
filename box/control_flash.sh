#!/usr/bin/env bash
# flash-control.service: the 127.0.0.1:7711 API reached through the SSM tunnel.
source /tmp/paramstore_env.sh >/dev/null 2>&1  # basic-auth creds for `flash curl`
exec /opt/rubies/ruby-2.5.9/bin/ruby /opt/flash/control.rb
