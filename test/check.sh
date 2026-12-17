#!/usr/bin/env bash
# Offline self-test: syntax of every script + control API token checks that need no AWS.
# RUBY must have webrick (Ruby <= 2.7, e.g. macOS /usr/bin/ruby or the box's 2.5).
set -euo pipefail
cd "$(dirname "$0")/.."
RUBY=${RUBY:-ruby}
fail=0; ok() { echo "ok   $*"; }; bad() { echo "FAIL $*"; fail=1; }

for f in bin/flash bin/flash-admin box/*.sh; do bash -n "$f" && ok "bash -n $f" || bad "bash -n $f"; done
for f in box/*.rb box/config.ru box/rails; do $RUBY -c "$f" >/dev/null && ok "ruby -c $f" || bad "ruby -c $f"; done
command -v node >/dev/null && for f in box/webpack.flash.js box/flash_builder.js; do node --check "$f" && ok "node --check $f" || bad "node --check $f"; done
command -v node >/dev/null && { node box/flash_builder.js --selftest >/dev/null && ok "builder keeps whole apps (LRU)" || bad "builder keeps whole apps (LRU)"; }
$RUBY test/rails_hook_test.rb | sed 's/^/     rails: /' && ok "rails on-demand hook" || bad "rails on-demand hook"

T=$(mktemp -d); trap 'kill $pid 2>/dev/null; rm -rf "$T"' EXIT
mkdir -p "$T/secrets" "$T/run"
h() { printf %s "$1" | shasum -a 256 | cut -c1-64; }
now=$(date +%s); arn=arn:aws:sts::000000000000:assumed-role/Dev/alice
{ echo "$(h good) alice $((now + 3600)) deploy $arn"
  echo "$(h old) bob $((now - 1)) deploy,sh $arn"
  echo "$(h legacy) legacy"; } > "$T/secrets/tokens"
FLASH_HOME=$T FLASH_PORT=17998 FLASH_LOCAL_TEST=1 $RUBY box/control.rb 2>"$T/err" & pid=$!
for _ in $(seq 1 40); do curl -s -o /dev/null http://127.0.0.1:17998/ && break; sleep 0.1; done
code() { curl -s -o /dev/null -w '%{http_code}' -X "$1" ${3:+-H "X-Flash-Token: $3"} "http://127.0.0.1:17998$2"; }
expect() { local want=$1 why=$2; shift 2; [ "$(code "$@")" = "$want" ] && ok "$why" || bad "$why"; }
expect 401 "no token rejected"                GET /whoami
expect 401 "unknown token rejected"           GET /whoami nope
expect 401 "expired token rejected"           GET /whoami old
expect 401 "old 2-field line rejected"        GET /whoami legacy
expect 401 "deploy-only token cannot /sh"     POST /sh good
expect 401 "valid token without AWS proof"    GET /whoami good
grep -q 'bob GET /whoami DENIED(expired)' "$T/run/audit.log" && ok "audit records reason" || bad "audit records reason"
grep -q 'alice POST /sh DENIED(scope)' "$T/run/audit.log" && ok "audit records scope denial" || bad "audit scope"
grep -q 'alice GET /whoami DENIED(no identity proof)' "$T/run/audit.log" && ok "identity proof required" || bad "identity proof"
exit $fail
