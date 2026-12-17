#!/usr/bin/env bash
# Live end-to-end check against a staging box, from outside like a QA agent: edit a view and a frontend file,
# flash sync, and time until both show on the public URL. Reverts and syncs back at the end.
# usage: FLASH_STAGING=3 test/e2e.sh <mit-checkout>   (needs ~/.cache/flash-qa/auth: curl config with `user = "name:pass"`)
set -uo pipefail
CO=${1:?mit checkout}; KIT=$(cd "$(dirname "$0")/.." && pwd); F="$KIT/bin/flash"
AUTH=${FLASH_QA_AUTH:-$HOME/.cache/flash-qa/auth}
URL=https://${FLASH_STAGING:?}.staging.sclr.ac
VIEW=app/views/master/products/scaler/pages/index/index.html.erb
JS=frontend/src/apps/scaler_landing/pages/index_page/index.js
cd "$CO" || exit 1
[ -z "$(git status --porcelain -- "$VIEW" "$JS")" ] || { echo "test files already modified in $CO"; exit 1; }
get() { curl -s -K "$AUTH" "$URL$1"; }
has() { local body; body=$(get "$1"); grep -q "$2" <<<"$body"; } # no pipe: grep -q + pipefail would fail on a match
now() { python3 -c 'import time;print(time.time())'; }
fail=0
M="e2e$(date +%s)"
printf '\n<!-- flash %s RAILS -->\n' "$M" >> "$VIEW"
printf '\nconsole.log("flash %s JS");\n' "$M" >> "$JS"
trap 'git checkout -q -- "$VIEW" "$JS"' EXIT

t0=$(now); "$F" sync e2e >/dev/null || { echo "FAIL sync"; exit 1; }; t1=$(now)
printf 'sync          %.1fs\n' "$(echo "$t1 - $t0" | bc)"
ok=; for _ in $(seq 1 60); do html=$(get /); grep -q "flash $M RAILS" <<<"$html" && { ok=1; break; }; sleep 0.5; done
[ -n "$ok" ] && printf 'rails public  %.1fs after sync\n' "$(echo "$(now) - $t1" | bc)" || { echo "FAIL rails change not public"; fail=1; }
src=$(grep -o 'src="[^"]*index_page[^"]*\.js"' <<<"$html" | head -1 | sed 's/^src="//;s/"$//')
ok=; for _ in $(seq 1 60); do has "$src" "flash $M JS" && { ok=1; break; }; sleep 0.5; get / >/dev/null; done
[ -n "$ok" ] && printf 'js public     %.1fs after sync\n' "$(echo "$(now) - $t1" | bc)" || { echo "FAIL js change not in $src"; fail=1; }
for i in 1 2 3; do printf 'page / warm   %s\n' "$(curl -s -K "$AUTH" -o /dev/null -w '%{http_code} %{time_total}s' "$URL/")"; done

git checkout -q -- "$VIEW" "$JS"; trap - EXIT
"$F" sync e2e-revert >/dev/null && ! has / "flash $M" && echo "reverted" || { echo "FAIL revert"; fail=1; }
exit $fail
