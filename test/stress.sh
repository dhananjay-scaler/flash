#!/usr/bin/env bash
# Live stress run against a staging box: many kinds of MIT changes through flash sync, each checked from the public
# URL. Uses a throwaway /flash-probe endpoint (controller, model, route, locale, initializer) plus small frontend edits,
# and restores the checkout and the box at the end.
# usage: FLASH_STAGING=3 test/stress.sh <mit-checkout> [scenario...]   (default: all; needs ~/.cache/flash-qa/auth)
set -uo pipefail
CO=${1:?mit checkout}; shift; KIT=$(cd "$(dirname "$0")/.." && pwd); F="$KIT/bin/flash"
AUTH=${FLASH_QA_AUTH:-$HOME/.cache/flash-qa/auth}
URL=https://${FLASH_STAGING:?}.staging.sclr.ac
LOG=$(mktemp -d); cd "$CO" || exit 1
[ -z "$(git status --porcelain)" ] || { echo "checkout not clean: $CO"; exit 1; }

CTRL=app/controllers/flash_probe_controller.rb MODEL=app/models/flash_probe.rb ROUTES=config/routes/scaler.rb
LOCALE=config/locales/flash_probe.en.yml INIT=config/initializers/flash_probe.rb
CSS=frontend/src/apps/base/index.scss SHARED=frontend/src/common/lib/caseUtil.js
SPROCKETS_CSS=app/assets/stylesheets/master/products/academy_v2.scss SPROCKETS_JS=app/assets/javascripts/shared/turnstile.js
JOB=app/jobs/flash_probe_job.rb JS=frontend/src/apps/scaler_landing/pages/index_page/index.js WEBPACK=config/webpack/index.js

get() { curl -s -K "$AUTH" "$URL$1"; }
has() { local b; b=$(get "$1"); grep -q -- "$2" <<<"$b"; } # no pipe: grep -q + pipefail fails on a match
status() { curl -s -K "$AUTH" -o /dev/null -w '%{http_code}' "$URL$1"; }
now() { python3 -c 'import time;print(time.time())'; }
since() { python3 -c "import sys;print('%.1fs' % ($(now) - $1))"; }
LIVE=- # box's own "live" time for the last sync; the public-URL time adds this laptop's network
sync() {
  "$F" sync "stress-$1" > "$LOG/sync-$1" 2>&1 || { echo "    sync failed:"; tail -5 "$LOG/sync-$1"; return 1; }
  LIVE=$(sed -nE 's/^\[ *([0-9.]+s)\] live$/\1/p' "$LOG/sync-$1" | tail -1)
}
wait_for() { local path=$1 pat=$2 secs=${3:-30}; for _ in $(seq 1 $((secs * 2))); do has "$path" "$pat" && return 0; sleep 0.5; done; return 1; }
wait_code() { local path=$1 want=$2 secs=${3:-30}; for _ in $(seq 1 $((secs * 2))); do [ "$(status "$path")" = "$want" ] && return 0; sleep 0.5; done; return 1; }
pass=0; fail=0
report() {
  local v=PASS; if [ "$2" = 0 ]; then pass=$((pass + 1)); else fail=$((fail + 1)); v=FAIL; fi
  echo "$v $1 ($3; box live ${LIVE:--})"; LIVE=-
}
mark() { printf 'module FlashProbe\n  MARK = "%s"\nend\n' "$1" > "$MODEL"; }
pack_has() { # every packs-flash js/css the page links, grep all of them
  local page body u; page=$(get "$1")
  for u in $(grep -oE '(src|href)="/(packs-flash|flash-assets)/[^"]+\.(js|css)"' <<<"$page" | sed -E 's/^(src|href)="//;s/"$//' | sort -u); do
    body=$(get "$u"); grep -q -- "$2" <<<"$body" && return 0
  done; return 1
}
restore() {
  git checkout -q -- . && git clean -fdq -- app/controllers/flash_probe_controller.rb app/models/flash_probe.rb "$JOB" "$LOCALE" "$INIT" 2>/dev/null
  "$F" sync stress-restore > "$LOG/sync-restore" 2>&1 && echo "restored checkout and box (logs: $LOG)"
}
trap restore EXIT

s_new_files() { # new controller + model + route in a routes sub-file
  cat > "$CTRL" <<'RB'
class FlashProbeController < ActionController::Base
  protect_from_forgery with: :null_session
  def show
    init = defined?(FLASH_PROBE_INIT) ? FLASH_PROBE_INIT : 'none'
    render plain: "probe=#{FlashProbe::MARK} i18n=#{I18n.t('flash_probe.mark', default: 'none')} init=#{init}"
  end
end
RB
  mark m1; { echo "get '/flash-probe' => 'flash_probe#show'"; echo "post '/flash-probe' => 'flash_probe#show'"; cat "$ROUTES"; } > "$ROUTES.new" && mv "$ROUTES.new" "$ROUTES"
  local t; t=$(now); sync new; wait_for /flash-probe 'probe=m1'; report "new files + route in config/routes/scaler.rb" $? "$(since "$t")"
}
s_edit_model() { local t; mark m2; t=$(now); sync model; wait_for /flash-probe 'probe=m2'; report "edit a model constant" $? "$(since "$t")"; }
s_locale() {
  printf 'en:\n  flash_probe:\n    mark: l1\n' > "$LOCALE"
  local t; t=$(now); sync locale; wait_for /flash-probe 'i18n=l1'; report "new locale file" $? "$(since "$t")"
}
s_ruby_error() {
  printf 'module FlashProbe\n  MARK = "broken\nend\n' > "$MODEL"
  local t c; sync rberr; wait_code /flash-probe 500 20; c=$?; [ "$(status /)" = 200 ] || c=1
  report "ruby syntax error: probe 500, home page still 200" $c "-"
  mark m3; t=$(now); sync rbfix; wait_for /flash-probe 'probe=m3'; report "recover after fixing the syntax error" $? "$(since "$t")"
}
s_route_edit() {
  sed -i '' "s#get '/flash-probe' => #get '/flash-probe-two' => #" "$ROUTES"
  local t c; t=$(now); sync route; wait_for /flash-probe-two 'probe=' ; c=$?; [ "$(status /flash-probe)" = 404 ] || c=1
  report "edit a route in a routes sub-file (new path live, old 404)" $c "$(since "$t")"
  sed -i '' "s#get '/flash-probe-two' => #get '/flash-probe' => #" "$ROUTES"; sync route-back; wait_for /flash-probe 'probe=' >/dev/null
}
s_css() {
  local m="fp-css-$RANDOM" t; printf '\n.%s { color: #123456; }\n' "$m" >> "$CSS"
  t=$(now); sync css; for _ in $(seq 1 40); do pack_has / "$m" && break; sleep 0.5; done; pack_has / "$m"
  report "scss change in frontend/base" $? "$(since "$t")"; git checkout -q -- "$CSS"
}
s_sprockets() { # app/assets (Sprockets): a stylesheet and a script on /academy/
  local m="fp-spr-$RANDOM" t c; printf '\n.%s { color: #654321; }\n' "$m" >> "$SPROCKETS_CSS"; printf '\n// %s\nwindow.%s = 1;\n' "$m" "${m//-/_}" >> "$SPROCKETS_JS"
  t=$(now); sync sprockets; c=1; for _ in $(seq 1 60); do pack_has /academy/ "$m" && pack_has /academy/ "${m//-/_}" && { c=0; break; }; sleep 0.5; done
  report "sprockets stylesheet + script change (app/assets)" $c "$(since "$t")"; git checkout -q -- "$SPROCKETS_CSS" "$SPROCKETS_JS"
}
s_shared_js() {
  local m="fp-shared-$RANDOM" t; printf '\nconsole.log("%s");\n' "$m" >> "$SHARED"
  t=$(now); sync shared; for _ in $(seq 1 40); do pack_has / "$m" && break; sleep 0.5; done; pack_has / "$m"
  report "shared module (@common/lib/caseUtil) change" $? "$(since "$t")"; git checkout -q -- "$SHARED"
}
s_js_error() {
  printf '\nconst = ;\n' >> "$JS"
  local t c h; sync jserr; c=1
  for _ in $(seq 1 40); do h=$(curl -s -K "$AUTH" -o /dev/null -D - "$URL/" | tr -d '\r'); grep -qi '^x-flash-build-errors: [1-9]' <<<"$h" && { c=0; break; }; sleep 0.5; done
  report "js syntax error: page served with X-Flash-Build-Errors" $c "-"
  git checkout -q -- "$JS"; t=$(now); sync jsfix; c=1
  for _ in $(seq 1 40); do h=$(curl -s -K "$AUTH" -o /dev/null -D - -w 'code=%{http_code}' "$URL/" | tr -d '\r'); grep -qi '^x-flash-build-errors' <<<"$h" || { grep -q 'code=200' <<<"$h" && { c=0; break; }; }; sleep 0.5; done
  report "recover after fixing the js error" $c "$(since "$t")"
}
s_rapid() { # 5 syncs back to back while pages are being hit
  local bad="$LOG/rapid-codes" i t; : > "$bad"
  ( while [ ! -f "$LOG/rapid-stop" ]; do echo "$(status /) $(status /flash-probe)" >> "$bad"; done ) & local hp=$!
  t=$(now); for i in 1 2 3 4 5; do mark "r$i"; sync "rapid$i" || break; done
  wait_for /flash-probe 'probe=r5' 20; local c=$?; touch "$LOG/rapid-stop"; wait $hp 2>/dev/null
  local n5; n5=$(grep -cE '(^| )5[0-9][0-9]' "$bad"); [ "$n5" = 0 ] || c=1
  report "5 rapid syncs under load: last one wins, no 5xx ($(wc -l < "$bad" | tr -d ' ') checks, $n5 5xx)" $c "$(since "$t")"
}
s_reload_storm() { # many code reloads while 4 clients hit pages: the autoload race that broke every request once
  local codes="$LOG/storm-codes" i t c; : > "$codes"; rm -f "$LOG/storm-stop"
  hit() { # method path: one line per response; a 5xx keeps its headers and body for diagnosis
    local f; f=$(mktemp "$LOG/resp.XXXX"); local c; c=$(curl -s -K "$AUTH" -X "$1" ${3:+-d "$3"} -D "$f.h" -o "$f.b" -w '%{http_code}' "$URL$2")
    echo "$c $1 $2 $(grep -i '^x-cache' "$f.h" | tr -d '\r')" >> "$codes"; case $c in 5*) cat "$f.h" "$f.b" > "$LOG/5xx-$(date +%s%N)";; esac; rm -f "$f" "$f.h" "$f.b"; }
  for i in 1 2; do ( while [ ! -f "$LOG/storm-stop" ]; do hit GET /; done ) & done
  for i in 1 2; do ( while [ ! -f "$LOG/storm-stop" ]; do hit POST /flash-probe x=1; done ) & done
  t=$(now); for i in $(seq 1 15); do mark "s$i"; sync "storm$i" || break; done
  wait_for /flash-probe 'probe=s15' 30; c=$?; touch "$LOG/storm-stop"; wait 2>/dev/null
  local n n5; n=$(grep -c . "$codes"); n5=$(grep -c '^5' "$codes"); [ "$n5" = 0 ] || { c=1; grep '^5' "$codes" | sort | uniq -c | sed 's/^/    /'; for f in "$LOG"/5xx-*; do [ -f "$f" ] && head -c 400 "$f" | sed 's/^/    | /'; done; }
  [ "$(status /)" = 200 ] || c=1
  report "reload storm: 15 reloads under 2 GET + 2 POST clients ($n requests, $n5 5xx), box healthy after" $c "$(since "$t")"
}
s_webpack_config() {
  printf '\n// flash stress %s\n' "$RANDOM" >> "$WEBPACK"
  local t; t=$(now); sync webpack; sleep 2; wait_code / 200 60; local c=$?; pack_has / 'webpackJsonpFlash' || c=1
  report "webpack config change (builder restarts, pages still build)" $c "$(since "$t")"; git checkout -q -- "$WEBPACK"
}
s_initializer() {
  printf 'FLASH_PROBE_INIT = "i1"\n' > "$INIT"
  local t; t=$(now); sync init; wait_for /flash-probe 'init=i1' 120; report "new initializer (web restart path)" $? "$(since "$t")"
}
s_gemfile() {
  printf '\n# flash stress\n' >> Gemfile
  local t; t=$(now); sync gemfile; wait_code /flash-probe 200 120; local c=$?; grep -q 'restarting web' "$LOG/sync-gemfile" || c=1
  report "Gemfile change (bundle check + web restart)" $c "$(since "$t")"; git checkout -q -- Gemfile
}
s_job() { # a job run through flash rails sees each edit (sidekiq stays off on staging flash)
  local t r ok=1
  printf 'class FlashProbeJob < ApplicationJob\n  def perform\n    "job=j1"\n  end\nend\n' > "$JOB"
  t=$(now); sync job1; r=$("$F" rails 'puts FlashProbeJob.perform_now' 2>&1)
  if grep -q 'job=j1' <<<"$r"; then
    sed -i.bak 's/j1/j2/' "$JOB" && rm -f "$JOB.bak"; sync job2; r=$("$F" rails 'puts FlashProbeJob.perform_now' 2>&1)
    grep -q 'job=j2' <<<"$r" && ok=0
  fi
  [ "$ok" = 0 ] || echo "    got: $(tail -2 <<<"$r")"
  report "new job, then edit it, run via flash rails" "$ok" "$(since "$t")"
}
s_delete() {
  rm -f "$CTRL" "$MODEL" "$LOCALE" "$INIT"; git checkout -q -- "$ROUTES"
  local t; t=$(now); sync delete; wait_code /flash-probe 404 60; report "delete the probe files (route gone)" $? "$(since "$t")"
}

all="new_files edit_model locale ruby_error route_edit css sprockets shared_js js_error rapid reload_storm webpack_config initializer gemfile job delete"
for s in ${*:-$all}; do "s_$s"; done
echo "---- $pass passed, $fail failed"
[ "$fail" = 0 ]
