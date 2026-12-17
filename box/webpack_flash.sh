#!/usr/bin/env bash
# flash-webpack.service: the on-demand frontend builder (flash_builder.js) writing public/packs-flash.
cd /var/app/current
# Frontend source only exists once flash has pushed code (an EB deploy strips it): idle until then.
[ -d frontend/src/apps ] || { sleep 60; exit 0; }
source /tmp/paramstore_env.sh  # same env the deploy build injects (EnvironmentPlugin)
export NODE_ENV=development ENV_ID=scaler PATH=/opt/flash/node/bin:$PATH
export NODE_OPTIONS="--max-old-space-size=${FLASH_WEBPACK_HEAP_MB:-1536}"
exec node /opt/flash/flash_builder.js >> /opt/flash/run/webpack.log 2>&1
