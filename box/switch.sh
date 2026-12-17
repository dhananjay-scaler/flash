#!/usr/bin/env bash
# Usage (root, on the box): switch.sh <full-sha> [label]
# The commit's objects were already pushed by the flash CLI (the box never talks to GitHub). Checks it out,
# then reloads or restarts only what changed. Status: public/__flash/status.json and run/switch.log.
set -euo pipefail
REF=${1:?usage: switch.sh <full-sha> [label]}
LABEL=${2:-$REF}
APP=/var/app/current L=/opt/flash
# Same Ruby toolchain the EB services use (SSM shells lack it).
export PATH=/opt/elasticbeanstalk/.rbenv/shims:/opt/elasticbeanstalk/.rbenv/bin:$PATH RBENV_ROOT=/opt/elasticbeanstalk/.rbenv RBENV_VERSION=2.5.9
t0=$(date +%s.%N)
LOG=$L/run/switch.log
lap() { awk -v a="$t0" -v b="$(date +%s.%N)" -v m="$*" 'BEGIN{printf "[%5.1fs] %s\n", b-a, m}' | tee -a "$LOG"; }
g() { sudo -u webapp -H git -C "$APP" "$@"; }
status() { # <state> [sha]
  python3 - "$1" "${2:-}" "$LABEL" "$t0" "$LOG" <<'PY'
import json, os, sys, time
state, sha, label, t0, log = sys.argv[1:]
out = '/var/app/current/public/__flash/status.json'
os.makedirs(os.path.dirname(out), exist_ok=True)
doc = {'state': state, 'sha': sha, 'ref': label, 'seconds': round(time.time() - float(t0), 1),
       'at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()), 'log': open(log).read().splitlines()[-40:]}
json.dump(doc, open(out + '.tmp', 'w'), indent=1)
os.replace(out + '.tmp', out)
PY
}

exec 9>"$L/run/switch.lock"; flock -w 120 9 || { echo "another switch is still running"; exit 1; }
: > "$LOG"
trap 'lap "FAILED (line $LINENO)"; status failed "${new:-}"' ERR

old=$(g rev-parse -q --verify HEAD 2>/dev/null || echo none)
[ "${FORCE:-}" = 1 ] && old=none  # FORCE=1: treat as a full switch (re-run every step)
status switching
[[ $REF =~ ^[0-9a-f]{40}$ ]] && g cat-file -e "$REF^{tree}" 2>/dev/null || { echo "commit $REF not on the box (push it with flash)"; exit 1; }
new=$REF
if [ "$old" = "$new" ] && [ "${FORCE:-}" != 1 ]; then
  lap "already on ${new:0:10}"; status live "$new"; exit 0
fi

if [ "$old" = none ]; then changed=ALL; else changed=$(g diff --name-only --no-renames "$old" "$new"); fi
g checkout -q -f --detach "$new"
# Drop files the previous tree had that this one does not; ignored build output (packs, tmp, log, packs-flash) stays.
g clean -fdq
lap "checked out $LABEL ${new:0:10} ($( [ "$changed" = ALL ] && echo 'full tree' || echo "$(echo "$changed" | grep -c .) changed"))"

# Re-apply what deploy_box_v2.sh does for scaler staging: Ruby 2.5.9 Gemfile swap, robots/favicon/assetlinks.
GEMFILE=${FLASH_GEMFILE:-Gemfile.next259}
sudo -u webapp bash -c "cd $APP && cp --remove-destination $GEMFILE Gemfile && cp --remove-destination $GEMFILE.lock Gemfile.lock"
sudo -u webapp bash -c "cd $APP && cp --remove-destination public/robots-scaler-staging.txt public/robots.txt && cp --remove-destination public/.well-known/scaler/assetlinks.json public/.well-known/assetlinks.json && cp --remove-destination public/scaler-favicon.ico public/favicon.ico && rm -f codebase_should_not_compile_asset.txt && echo true > codebase_should_not_compile_asset.txt" || true
echo "$new $LABEL $(date -u +%FT%TZ)" > "$L/current"

has() { [ "$changed" = ALL ] || echo "$changed" | grep -qE "$1"; }
restart=no
if has '^Gemfile'; then
  if ! (cd "$APP" && sudo -u webapp -H env PATH="$PATH" RBENV_ROOT="$RBENV_ROOT" RBENV_VERSION="$RBENV_VERSION" bundle check >/dev/null 2>&1); then
    lap "gems changed -> bundle install"
    # git-sourced gems use the platform's own deploy credential from the EB env file, as a normal deploy does
    (cd "$APP" && export "$(grep -m1 '^BUNDLE_GITHUB__COM=' /opt/elasticbeanstalk/deployment/env || echo FLASH_NO_GEM_CRED=1)" && bundle install --jobs 2 --quiet)
  fi
  restart=yes
fi
has '^config/(application|boot|environment|puma|sidekiq|database|initializers/|environments/staging)' && restart=yes
has '^app/modules/mit_instrumentation/' && restart=yes  # pinned in flash_railtie.rb (Flash::PERSISTENT)
[ "$changed" = ALL ] && restart=yes
: > "$L/run/changed.files"  # empty = reload everything (restart path, or a manual touch)

if has '^db/migrate/'; then
  lap "migrations in this diff (NOT run; shared staging DB; flash migrate preview|up):"
  [ "$changed" = ALL ] || echo "$changed" | grep '^db/migrate/' | sed 's/^/    /' | tee -a "$LOG"
fi

if [ "$restart" = yes ]; then
  lap "boot-level change -> restarting web (+ sidekiq if it runs on this box)"
  systemctl stop flash-runner 2>/dev/null || true  # restarts lazily on next `flash rails`
  systemctl restart web
  systemctl try-restart sidekiq  # some slots keep sidekiq off on purpose (shared staging DB): never start it
  code=000
  for _ in $(seq 1 240); do
    code=$(curl -s -o /dev/null -w '%{http_code}' --unix-socket /var/run/puma/my_app.sock http://localhost/health_check_v3 || true)
    [ "$code" = 200 ] && break; sleep 0.5
  done
  lap "web up (HTTP $code)"
else
  echo "$changed" > "$L/run/changed.files"
  touch "$L/reload.stamp"
  # Take the reload hit here (unload + routes) so the first real page after "live" is fast.
  curl -s -o /dev/null --max-time 60 --unix-socket /var/run/puma/my_app.sock http://localhost/health_check_v3 || true
  lap "code-only change -> reloaded in place (no restart)"
fi

if has '^(frontend/|package\.json|yarn\.lock|config/webpack/|app/javascript/)'; then
  status building "$new"
  fe_restart=no; has '^(config/webpack/|frontend/config/|frontend/scripts/)' && fe_restart=yes
  FLASH_FE_RESTART=$fe_restart bash "$L/frontend.sh" 2>&1 | tee -a "$LOG"
fi
lap "live"
status live "$new"
