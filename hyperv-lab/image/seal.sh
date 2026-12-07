#!/usr/bin/env bash
# image/seal.sh - golden image seal. Run as root INSIDE the build VM, as the LAST step
# (after image/prepare.sh).  It strips machine identity and powers the VM off.
# Do not run on a real cluster node.
#   usage:  sudo bash seal.sh --yes-seal-this-vm
# The user that ran sudo (the OS-install user of the base image) is the "build user":
# its password gets locked, its SSH leftovers and shell history are removed.
set -euo pipefail

[ "$(id -u)" -eq 0 ] || { echo "run as root (use sudo)"; exit 1; }
[ "${1:-}" = "--yes-seal-this-vm" ] || { echo "usage: seal.sh --yes-seal-this-vm"; exit 1; }
[ ! -d /etc/kubernetes ] || { echo "REFUSING: /etc/kubernetes exists, this looks like a cluster node"; exit 1; }

BUILD_USER="${SUDO_USER:-}"
BUILD_HOME=""
if [ -n "$BUILD_USER" ] && [ "$BUILD_USER" != root ]; then
  BUILD_HOME="$(getent passwd "$BUILD_USER" | cut -d: -f6)"
fi

echo "[1/6] remove static network profile (cloud-init network-config will replace it)"
rm -f /etc/NetworkManager/system-connections/*.nmconnection

echo "[2/6] lock the build user password (real users come from cloud-init user-data)"
if [ -n "$BUILD_HOME" ]; then
  passwd -l "$BUILD_USER" || true
else
  echo "  no sudo user detected, nothing to lock"
fi

echo "[3/6] remove SSH host keys and authorized_keys (regenerated per VM on first boot)"
rm -f /etc/ssh/ssh_host_*
rm -f /root/.ssh/authorized_keys
if [ -n "$BUILD_HOME" ]; then
  rm -f "$BUILD_HOME/.ssh/authorized_keys" "$BUILD_HOME/.ssh/known_hosts"
fi

echo "[4/6] reset hostname and cloud-init state, set machine-id to 'uninitialized'"
echo localhost > /etc/hostname
cloud-init clean --logs --machine-id

echo "[5/6] clean caches, logs, shell history"
dnf clean all
rm -rf /var/cache/dnf/*
journalctl --rotate && journalctl --vacuum-time=1s || true
rm -f /root/.bash_history
if [ -n "$BUILD_HOME" ]; then rm -f "$BUILD_HOME/.bash_history"; fi

echo "[6/6] trim free space and power off"
sync
fstrim -av || true
echo "sealed. powering off in 3s"
sleep 3
systemctl poweroff
