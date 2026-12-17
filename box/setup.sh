#!/usr/bin/env bash
# One-time flash setup on the box (root). Expects this kit unpacked at /opt/flash.
# Every step here is reversed by box/undo.sh.
set -euo pipefail
L=/opt/flash APP=/var/app/current
N=${FLASH_N:?which staging slot} REGION=us-west-2 P=/scaler/staging/scaler-staging-$N
echo "$N.staging.sclr.ac" > $L/host  # public host the control API's curl targets
# Kit files are root-owned; run/, secrets/, yarn-cache/ keep their own owners across re-installs.
find $L -maxdepth 1 -type f -exec chown root:root {} +; chmod 755 $L $L/*.sh $L/rails
install -d -o webapp -g webapp -m 755 $L/run $L/run/home $L/yarn-cache

# Secrets: only the npm token (private @vectord packages). No GitHub access: code arrives from the flash CLI.
rm -f $L/secrets/github-token $L/secrets/git-credentials
install -d -o webapp -g webapp -m 700 $L/secrets
aws ssm get-parameter --region $REGION --with-decryption --name $P/flash-npm-token --query Parameter.Value --output text > $L/secrets/npm-token
printf '//registry.npmjs.org/:_authToken=%s\n' "$(cat $L/secrets/npm-token)" > $L/secrets/npmrc
chown webapp:webapp $L/secrets/*; chmod 600 $L/secrets/*
# Control API tokens: "<sha256> <name>" per line; tokens themselves never transit SSM or touch the box.
touch $L/secrets/tokens; chown root:root $L/secrets/tokens; chmod 600 $L/secrets/tokens
# admin token: bound to the installer's AWS identity, all scopes, 30 days (re-run install or `flash token create` after)
[ -n "${CONTROL_TOKEN_SHA:-}" ] && [ -n "${CONTROL_TOKEN_ARN:-}" ] && { sed -i '/ admin /d' $L/secrets/tokens; echo "$CONTROL_TOKEN_SHA admin $(( $(date +%s) + 30*86400 )) deploy,rails,sh $CONTROL_TOKEN_ARN" >> $L/secrets/tokens; }

# 2 GB swap so web + sidekiq + webpack fit on 3.7 GB without OOM kills. Not in fstab: gone on reboot.
if ! swapon --show | grep -q /swapfile; then
  fallocate -l 2G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
fi

# Instant hardlink snapshot of the deployed tree (git replaces files, so the snapshot keeps the originals).
[ -d /var/app/current.pre-flash ] || cp -al $APP /var/app/current.pre-flash

# Local-only git store in place. Commits are pushed by the CLI as packs; no remote, so no GitHub credentials.
# A partial clone from an older kit would try GitHub for missing blobs: start that one fresh.
[ "$(sudo -u webapp git -C $APP config extensions.partialClone 2>/dev/null)" ] && rm -rf $APP/.git
if [ ! -d $APP/.git ]; then
  sudo -u webapp -H git -C $APP init -q
  sudo -u webapp -H git -C $APP config gc.auto 0  # no surprise repacks mid-switch
fi
# Flash build output and status survive `git clean` on every switch.
printf '/public/packs-flash/\n/public/__flash/\n' | sudo -u webapp tee $APP/.git/info/exclude >/dev/null

# Yarn 1 for the Node 14 already on the box, kept inside the kit dir.
[ -x $L/node/bin/yarn ] || npm install -g --silent --prefix $L/node yarn@1.22.22 >/dev/null

# systemd drop-ins: web and sidekiq start through the live scripts.
install -d /etc/systemd/system/web.service.d /etc/systemd/system/sidekiq.service.d
printf '[Service]\nExecStart=\nExecStart=/bin/sh -c "%s/web_flash.sh"\n' $L > /etc/systemd/system/web.service.d/flash.conf
printf '[Service]\nExecStart=\nExecStart=/bin/sh -c "%s/sidekiq_flash.sh"\n' $L > /etc/systemd/system/sidekiq.service.d/flash.conf
unit() { # name user exec [restart]
  printf '[Unit]\nDescription=flash %s\n[Service]\nUser=%s\nWorkingDirectory=/var/app/current\nEnvironmentFile=/opt/elasticbeanstalk/deployment/env\nExecStart=/bin/bash %s\nRestart=%s\nRestartSec=3\nNice=5\n[Install]\nWantedBy=multi-user.target\n' \
    "$1" "$2" "$3" "${4:-no}" > /etc/systemd/system/flash-$1.service
}
unit control root $L/control_flash.sh always
unit runner webapp $L/runner_flash.sh no      # started on demand by control, exits when idle
unit webpack webapp $L/webpack_flash.sh always  # on-demand builder; first started by the first push
systemctl daemon-reload
systemctl enable --now flash-control >/dev/null 2>&1
systemctl enable flash-webpack >/dev/null 2>&1  # back after a reboot
systemctl restart flash-control
touch $L/reload.stamp; chown webapp:webapp $L/reload.stamp
echo "setup done"
