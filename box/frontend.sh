#!/usr/bin/env bash
# Builds only the frontend apps this commit changes vs master; every other pack keeps coming from the CDN.
# Called by switch.sh (root). Waits for the build so "live" means the new JS is servable.
set -euo pipefail
APP=/var/app/current L=/opt/flash
t0=$(date +%s.%N)
lap() { awk -v a="$t0" -v b="$(date +%s.%N)" -v m="$*" 'BEGIN{printf "[fe %5.1fs] %s\n", b-a, m}'; }
asapp() { sudo -u webapp -H env PATH="$L/node/bin:/usr/bin:/bin" HOME="$L/run/home" YARN_CACHE_FOLDER="$L/yarn-cache" \
  NPM_CONFIG_USERCONFIG="$L/secrets/npmrc" npm_config_userconfig="$L/secrets/npmrc" CI=1 CYPRESS_INSTALL_BINARY=0 "$@"; }

# Which apps differ from master is worked out by the CLI (it has the repo); the box just builds those.
mapfile -t apps < <({ tr ',' '\n' <<< "${FLASH_APPS:-}"; cat "$L/apps.extra" 2>/dev/null; } | grep -E '^[A-Za-z0-9_-]+$' | sort -u || true)
preset=$(cd "$APP" && python3 - ${apps[@]+"${apps[@]}"} <<'PY'
import json, sys
prod = json.load(open('frontend/config/scaler.production.json'))
want = set(sys.argv[1:])
out = {t: {a: True for a in prod[t] if a in want} for t in ('react', 'vanilla')}
print(json.dumps(out, sort_keys=True))
PY
)
if [ "$preset" = '{"react": {}, "vanilla": {}}' ]; then
  systemctl stop flash-webpack 2>/dev/null || true
  rm -rf "$APP/public/packs-flash" "$L/run/flash.development.json"
  lap "no app changes vs master -> all packs from CDN, webpack stopped"
  exit 0
fi
lap "apps to build: $(echo "$preset" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(" ".join(sorted(list(d["react"])+list(d["vanilla"]))))')"

# Dependencies: reinstall only directories whose lockfile changed (or that never installed).
deps_changed=no
dirs=(. frontend app/javascript)
for d in "$APP"/frontend/src/modules/*/ "${apps[@]/#/$APP/frontend/src/apps/}"; do d=${d%/}; [ -f "$d/package.json" ] && dirs+=("${d#$APP/}"); done
for d in "${dirs[@]}"; do
  lock="$APP/$d/yarn.lock"; [ -f "$lock" ] || lock="$APP/$d/package.json"
  sum=$(md5sum "$lock" | cut -c1-32); mark="$APP/$d/node_modules/.flash-lock"
  [ "$(cat "$APP/$d/node_modules/.flash-failed" 2>/dev/null)" = "$sum" ] && continue  # same lockfile already failed: don't retry every sync
  if [ "$(cat "$mark" 2>/dev/null)" != "$sum" ]; then
    (cd "$APP/$d" && asapp yarn install --pure-lockfile --ignore-engines --ignore-scripts --silent --network-timeout 600000 >/dev/null 2>"$L/run/yarn.err") \
      || { lap "yarn install failed in $d: $(grep -v '^\s*at ' "$L/run/yarn.err" | head -1)"
           # Shared modules are best-effort (some lockfiles point at an internal proxy); webpack flags any real gap.
           case $d in frontend/src/modules/*) sudo -u webapp mkdir -p "$APP/$d/node_modules"; echo "$sum" | sudo -u webapp tee "$APP/$d/node_modules/.flash-failed" >/dev/null; continue ;; *) exit 1 ;; esac; }
    rm -rf "$APP/$d/node_modules/node-sass"  # sass-loader then uses dart-sass; node-sass 4.13 has no Node 14 binary
    sudo -u webapp mkdir -p "$APP/$d/node_modules" && echo "$sum" | sudo -u webapp tee "$mark" >/dev/null
    deps_changed=yes
  fi
done
[ "$deps_changed" = yes ] && lap "node_modules updated"
[ -f "$APP/frontend/config/apps.development.json" ] || (cd "$APP" && asapp node frontend/scripts/index.js sync --scaler >/dev/null)

# A build counts only if it finished after this switch began (watch mode may rebuild before we get here).
since=$(awk -v t="${FLASH_T0:-$t0}" 'BEGIN{printf "%d", t*1000}')
if [ "$preset" != "$(cat "$L/run/flash.development.json" 2>/dev/null)" ] || [ "$deps_changed" = yes ] || ! systemctl is-active --quiet flash-webpack; then
  echo "$preset" | sudo -u webapp tee "$L/run/flash.development.json" >/dev/null
  sudo -u webapp truncate -s 0 "$L/run/webpack.log" 2>/dev/null || true
  systemctl restart flash-webpack
  restarted=yes
  lap "webpack (re)started for this app set"
fi
restarted=${restarted:-no}
for i in $(seq 1 1200); do
  read -r done_at errors first < "$L/run/webpack.done" 2>/dev/null || done_at=0
  [ "${done_at:-0}" -ge "$since" ] && break
  read -r invalid_at < "$L/run/webpack.invalid" 2>/dev/null || invalid_at=0
  # No rebuild started 3s after checkout: the changed files aren't imported by the built apps.
  if [ "$restarted" = no ] && [ "$i" -ge 30 ] && [ "${invalid_at:-0}" -lt "$since" ]; then lap "frontend unaffected (no rebuild needed)"; exit 0; fi
  systemctl is-active --quiet flash-webpack || { lap "webpack died:"; tail -20 "$L/run/webpack.log"; exit 1; }
  sleep 0.1
done
if [ "${done_at:-0}" -lt "$since" ]; then lap "no rebuild seen in 120s (see: flash logs webpack)"
elif [ "${errors:-0}" != 0 ]; then lap "built WITH $errors ERRORS: $first"
else lap "frontend built"; fi
