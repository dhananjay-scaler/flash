#!/usr/bin/env bash
# Called by switch.sh (root) when a switch touches frontend code. Apps build on demand when a page asks for them
# (flash_builder.js); here we only keep shared deps current and wait for the apps already in use to rebuild, so
# "live" means the pages people are on already serve the new JS.
set -euo pipefail
APP=/var/app/current L=/opt/flash
t0=$(date +%s.%N)
lap() { awk -v a="$t0" -v b="$(date +%s.%N)" -v m="$*" 'BEGIN{printf "[fe %5.1fs] %s\n", b-a, m}'; }
ask() { python3 - "$1" <<'PY'
import socket, sys
s = socket.socket(socket.AF_UNIX); s.settimeout(600); s.connect('/opt/flash/run/builder.sock')
s.sendall((sys.argv[1] + '\n').encode()); print(s.makefile().readline().strip())
PY
}

dirs=(. frontend app/javascript)
for d in "$APP"/frontend/src/modules/*/; do d=${d%/}; dirs+=("${d#$APP/}"); done
# Apps already in use: their deps too, so their rebuild below doesn't fail on a new package.
for a in $(python3 -c 'import json; print(" ".join(n.split("/")[1] for n in json.load(open("/opt/flash/run/wanted.json"))))' 2>/dev/null); do
  dirs+=("frontend/src/apps/$a")
done
restart=no
[ -n "$(bash "$L/deps.sh" "${dirs[@]}")" ] && { lap "node_modules updated"; restart=yes; }
[ -f "$APP/frontend/config/apps.development.json" ] || (cd "$APP" && sudo -u webapp -H env PATH="$L/node/bin:/usr/bin:/bin" node frontend/scripts/index.js sync --scaler >/dev/null)
# New/removed apps or webpack config changed: the builder computes its entry list at start.
[ "${FLASH_FE_RESTART:-}" = yes ] && restart=yes
systemctl is-active --quiet flash-webpack || restart=yes

if [ "$restart" = yes ]; then
  rm -f "$L/run/builder.sock"
  systemctl restart flash-webpack
  lap "builder (re)started"
  for _ in $(seq 1 300); do [ -S "$L/run/builder.sock" ] && break; sleep 0.2; done
fi
resp=$(ask settle) || { lap "builder not answering:"; tail -20 "$L/run/webpack.log"; exit 1; }
read -r ok errors first <<< "$resp"
if [ "${errors:-0}" -gt 0 ]; then lap "build has $errors error(s): $first"; else lap "apps in use rebuilt; others build when a page asks"; fi
