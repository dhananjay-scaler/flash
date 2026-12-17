#!/usr/bin/env bash
# Usage: deps.sh <dir relative to the app>...   Installs node_modules only where the lockfile changed since the last
# install (md5 marker). Exit 0; prints "changed" if anything was installed. Runs as webapp or root.
set -uo pipefail
APP=${FLASH_APP:-/var/app/current} L=${FLASH_HOME:-/opt/flash}
as_app() { if [ "$(id -un)" = webapp ]; then env "$@"; else sudo -u webapp -H env "$@"; fi; }
yarnenv=(PATH="$L/node/bin:/usr/bin:/bin" HOME="$L/run/home" YARN_CACHE_FOLDER="$L/yarn-cache"
  NPM_CONFIG_USERCONFIG="$L/secrets/npmrc" npm_config_userconfig="$L/secrets/npmrc" CI=1 CYPRESS_INSTALL_BINARY=0)
changed=no
for d in "$@"; do
  [ -f "$APP/$d/package.json" ] || continue
  lock="$APP/$d/yarn.lock"; [ -f "$lock" ] || lock="$APP/$d/package.json"
  sum=$(md5sum "$lock" | cut -c1-32); nm="$APP/$d/node_modules"
  # Same lockfile failed recently: skip; retry after 30 min (proxy 502s are usually transient).
  [ "$(cat "$nm/.flash-failed" 2>/dev/null)" = "$sum" ] && [ -z "$(find "$nm/.flash-failed" -mmin +30 2>/dev/null)" ] && continue
  [ "$(cat "$nm/.flash-lock" 2>/dev/null)" = "$sum" ] && continue
  if (cd "$APP/$d" && as_app "${yarnenv[@]}" yarn install --pure-lockfile --ignore-engines --ignore-scripts --silent \
        --network-timeout 600000 >/dev/null 2>"$L/run/yarn.err"); then
    rm -rf "$nm/node-sass"  # sass-loader then uses dart-sass; node-sass 4.13 has no Node 14 binary
    as_app mkdir -p "$nm" && echo "$sum" | as_app tee "$nm/.flash-lock" >/dev/null
    changed=yes
  else
    echo "yarn install failed in $d: $(grep -v '^\s*at ' "$L/run/yarn.err" | head -1)" >&2
    # Shared modules are best-effort (some lockfiles point at an internal proxy); webpack flags any real gap.
    case $d in frontend/src/modules/*) as_app mkdir -p "$nm"; echo "$sum" | as_app tee "$nm/.flash-failed" >/dev/null ;; *) exit 1 ;; esac
  fi
done
[ "$changed" = yes ] && echo changed
exit 0
