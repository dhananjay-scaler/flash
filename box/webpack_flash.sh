#!/usr/bin/env bash
# flash-webpack.service: watch-build only the preset apps into public/packs-flash.
cd /var/app/current
source /tmp/paramstore_env.sh  # same env the deploy build injects (EnvironmentPlugin)
export NODE_ENV=development ENV_ID=scaler PATH=/opt/flash/node/bin:$PATH
export NODE_OPTIONS="--max-old-space-size=${FLASH_WEBPACK_HEAP_MB:-1536}"
# Preset path is resolved from /var/app/current/frontend/config/presets/: six levels up is /.
exec node node_modules/.bin/webpack --config /opt/flash/webpack.flash.js --mode development \
  --preset ../../../../../../opt/flash/run/flash --watch >> /opt/flash/run/webpack.log 2>&1
