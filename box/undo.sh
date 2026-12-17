#!/usr/bin/env bash
# Reverses setup.sh on the box (root). Restores the deployed code from the hardlink snapshot.
set -uo pipefail
systemctl disable --now flash-control flash-runner flash-webpack 2>/dev/null
rm -f /etc/systemd/system/flash-*.service
rm -f /etc/systemd/system/web.service.d/flash.conf /etc/systemd/system/sidekiq.service.d/flash.conf
rmdir /etc/systemd/system/web.service.d /etc/systemd/system/sidekiq.service.d 2>/dev/null
systemctl daemon-reload
if [ -d /var/app/current.pre-flash ]; then
  mv /var/app/current /var/app/current.flash-trash && mv /var/app/current.pre-flash /var/app/current && rm -rf /var/app/current.flash-trash
fi
swapoff /swapfile 2>/dev/null; rm -f /swapfile
systemctl restart web
systemctl try-restart sidekiq  # only if this slot runs it
rm -rf /opt/flash
echo "box undo done"
