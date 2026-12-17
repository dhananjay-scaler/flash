#!/usr/bin/env bash
# Usage: deps.sh <dir relative to the app>...   Installs node_modules only where the lockfile changed since the last
# install (md5 marker). Exit 0; prints "changed" if anything was installed. Runs as webapp or root.
set -uo pipefail
APP=${FLASH_APP:-/var/app/current} L=${FLASH_HOME:-/opt/flash}
as_app() { if [ "$(id -un)" = webapp ]; then env "$@"; else sudo -u webapp -H env "$@"; fi; }
yarnenv=(PATH="$L/node/bin:/usr/bin:/bin" HOME="$L/run/home" YARN_CACHE_FOLDER="$L/yarn-cache"
  NPM_CONFIG_USERCONFIG="$L/secrets/npmrc" npm_config_userconfig="$L/secrets/npmrc" CI=1 CYPRESS_INSTALL_BINARY=0)
changed=no
# Per run: the builder (webapp) and switch (root) both call this, so a shared file ends up unwritable for one.
ERR=$(mktemp); trap 'rm -f "$ERR"' EXIT
yarn_in() { (cd "$APP/$1" && as_app "${yarnenv[@]}" yarn install --pure-lockfile --ignore-engines --ignore-scripts --silent \
  --network-timeout 600000 >/dev/null 2>"$ERR"); }
# The internal npm-proxy mirrors the public registry and sometimes 502s on a tarball. Retry once with those URLs on
# the public registry (yarn still checks the lockfile's integrity hashes), then put the lockfile back.
PROXY=${FLASH_NPM_PROXY:-https://repository.ib10x.com/repository/npm-proxy/}
public_retry() {
  local d=$1 lock=$2
  grep -q "$PROXY" "$ERR" 2>/dev/null && [ "${lock##*/}" = yarn.lock ] || return 1
  echo "npm proxy failed in $d, retrying from the public registry" >&2
  as_app cp "$lock" "$lock.flash-orig" && as_app sed -i "s#$PROXY#https://registry.yarnpkg.com/#g" "$lock"
  yarn_in "$d"; local rc=$?
  as_app mv -f "$lock.flash-orig" "$lock"
  return $rc
}
for d in "$@"; do
  [ -f "$APP/$d/package.json" ] || continue
  lock="$APP/$d/yarn.lock"; [ -f "$lock" ] || lock="$APP/$d/package.json"
  sum=$(md5sum "$lock" | cut -c1-32); nm="$APP/$d/node_modules"
  # Same lockfile failed recently: skip; retry after 30 min (proxy 502s are usually transient).
  [ "$(cat "$nm/.flash-failed" 2>/dev/null)" = "$sum" ] && [ -z "$(find "$nm/.flash-failed" -mmin +30 2>/dev/null)" ] && continue
  [ "$(cat "$nm/.flash-lock" 2>/dev/null)" = "$sum" ] && continue
  if yarn_in "$d" || public_retry "$d" "$lock"; then
    rm -rf "$nm/node-sass"  # sass-loader then uses dart-sass; node-sass 4.13 has no Node 14 binary
    as_app mkdir -p "$nm" && echo "$sum" | as_app tee "$nm/.flash-lock" >/dev/null
    changed=yes
  else
    echo "yarn install failed in $d: $(grep -m1 '^error' "$ERR" || tail -1 "$ERR")" >&2
    # Shared modules are best-effort (some lockfiles point at an internal proxy); webpack flags any real gap.
    case $d in frontend/src/modules/*) as_app mkdir -p "$nm"; echo "$sum" | as_app tee "$nm/.flash-failed" >/dev/null ;; *) exit 1 ;; esac
  fi
done
[ "$changed" = yes ] && echo changed
exit 0
