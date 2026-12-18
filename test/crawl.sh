#!/bin/bash
# GET every parameter-free route on the public URL (QA basic auth, logged out), 4 at a time, and count the 500s flash
# itself served ("build failed" page). Separates flash problems from app problems.
# usage: FLASH_STAGING=3 test/crawl.sh [out.tsv]   (needs ~/.cache/flash-qa/auth)
set -uo pipefail
KIT=$(cd "$(dirname "$0")/.." && pwd); F="$KIT/bin/flash"; A="$KIT/bin/flash-admin"
AUTH=${FLASH_QA_AUTH:-$HOME/.cache/flash-qa/auth}
BASE=https://${FLASH_STAGING:?}.staging.sclr.ac
OUT=${1:-$(mktemp -t crawl).tsv}; PATHS=$(mktemp)

# Paths from the routes the box runs: GET, no :params, optional (...) parts dropped; skip hooks, admin, APIs, mounts.
"$F" rails 'Rails.application.routes.routes.each { |r| v = r.verb.to_s; next unless v.empty? || v.include?("GET")
  p = r.path.spec.to_s.gsub(/\([^)]*\)/, ""); next if p.include?(":") || p.include?("*")
  puts "PATH #{p}" }' 2>/dev/null | sed -n 's/^PATH //p' | sort -u |
  grep -vE '^/(api|admin|webhook|hooks|callbacks?|oauth|auth/|sidekiq|flipper|blazer|split|rswag|rails|cable|flash-)' > "$PATHS"
[ -s "$PATHS" ] || { echo "no routes from the box"; exit 1; }

flash500() { local n; n=$("$A" run 'grep -c "flash: build failed page" /var/app/current/log/staging.log' 2>/dev/null | grep -E '^[0-9]+$' | head -1); echo "${n:-0}"; }
before=$(flash500)
one() {
  curl -s -o /dev/null -K "$AUTH" --max-time 120 -D - -w 'CODE %{http_code} %{time_total}\n' "$BASE$1" 2>/dev/null |
  awk -v p="$1" 'tolower($1)=="x-flash-build-errors:"{e=$2} $1=="CODE"{c=$2;t=$3}
    END{gsub(/\r/,"",e); printf "%s\t%s\t%s\t%s\n", c, t, (e==""?"-":e), p}'
}
export -f one; export BASE AUTH
xargs -P 4 -I{} bash -c 'one "$@"' _ {} < "$PATHS" > "$OUT"
after=$(flash500)

echo "paths: $(wc -l < "$PATHS")  results: $OUT"
cut -f1 "$OUT" | sort | uniq -c | sort -rn | tr '\n' ' '; echo
awk -F'\t' '$1 == 200 {print $2}' "$OUT" | sort -n | awk '{t[NR]=$1} END{if (NR) printf "200s: p50 %.2fs p90 %.2fs max %.2fs\n", t[int(NR/2)+1], t[int(NR*.9)+1], t[NR]}'
echo "5xx: $(awk -F'\t' '$1 >= 500 {print $4}' "$OUT" | tr '\n' ' ')"
echo "flash-served 500s during the crawl: $((after - before))"
rm -f "$PATHS"
