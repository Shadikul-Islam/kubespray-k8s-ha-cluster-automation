#!/usr/bin/env bash
# seed/make-seed.sh NAME IP
# Builds the cloud-init NoCloud seed ISO (volume label "cidata") for one VM.
# All values come from config/lab.env (see there); nothing is hardcoded here.
# Run in WSL.  Normally called by scripts/New-LabVMs.ps1; can be run by hand too:
#   seed/make-seed.sh k8s-lab-cp01 192.168.50.11
#   VM_USER=k8sadmin VM_PASSWORD='<password>' seed/make-seed.sh k8s-lab-cp01 192.168.50.11
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=SCRIPTDIR/../scripts/lib/load-config.sh
source "$REPO_DIR/scripts/lib/load-config.sh"
load_config "$REPO_DIR"

NAME=${1:?usage: make-seed.sh NAME IP}
IP=${2:?usage: make-seed.sh NAME IP}
need LAB_GATEWAY LAB_SUBNET_PREFIX LAB_DNS LAB_NIC_NAME LAB_SEEDS_DIR SSH_PUBKEY_FILE VM_USER SSH_PASSWORD_AUTH
VM_PASSWORD="${VM_PASSWORD:-}"
# Where the ISO is written, as seen from WSL (derived from LAB_SEEDS_DIR unless overridden)
OUT_DIR="${SEEDS_DIR_WSL:-$(win_to_wsl "$LAB_SEEDS_DIR")}"

[[ $NAME =~ ^[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?$ ]] || { echo "bad VM name: $NAME"; exit 1; }
[[ $VM_USER =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || { echo "bad username: $VM_USER"; exit 1; }
[[ $IP =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { echo "bad IP: $IP"; exit 1; }
case "$SSH_PASSWORD_AUTH" in yes|no) ;; *) echo "SSH_PASSWORD_AUTH must be yes or no"; exit 1;; esac
if [ "$SSH_PASSWORD_AUTH" = yes ] && [ -z "$VM_PASSWORD" ]; then
  echo "SSH_PASSWORD_AUTH=yes needs VM_PASSWORD"; exit 1
fi
command -v genisoimage >/dev/null || { echo "install it: sudo apt-get install -y genisoimage"; exit 1; }
[ -r "$SSH_PUBKEY_FILE" ] || { echo "missing public key: $SSH_PUBKEY_FILE (create it: ssh-keygen -t ed25519 -f ~/.ssh/k8s_lab)"; exit 1; }
PUBKEY="$(cat "$SSH_PUBKEY_FILE")"

if [ -n "$VM_PASSWORD" ]; then
  PW_HASH="$(printf '%s' "$VM_PASSWORD" | openssl passwd -6 -stdin)"
  PW_LINES="    lock_passwd: false
    passwd: '${PW_HASH}'"
else
  PW_LINES="    lock_passwd: true"
fi
if [ "$SSH_PASSWORD_AUTH" = yes ]; then PWA=true; else PWA=false; fi

mkdir -p "$OUT_DIR"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

cat > "$WORK/meta-data" <<MD
instance-id: ${NAME}-$(date +%s)
local-hostname: ${NAME}
MD

cat > "$WORK/user-data" <<UD
#cloud-config
hostname: ${NAME}
preserve_hostname: false
ssh_pwauth: ${PWA}
ssh_deletekeys: false
disable_root: true
users:
  - name: ${VM_USER}
    shell: /bin/bash
${PW_LINES}
    sudo: "ALL=(ALL) NOPASSWD:ALL"
    ssh_authorized_keys:
      - ${PUBKEY}
write_files:
  - path: /etc/ssh/sshd_config.d/01-lab-hardening.conf
    permissions: "0600"
    content: |
      PermitRootLogin no
      PasswordAuthentication ${SSH_PASSWORD_AUTH}
runcmd:
  - [ systemctl, reload, sshd ]
UD

cat > "$WORK/network-config" <<ND
version: 2
ethernets:
  ${LAB_NIC_NAME}:
    addresses: [ ${IP}/${LAB_SUBNET_PREFIX} ]
    routes:
      - to: 0.0.0.0/0
        via: ${LAB_GATEWAY}
    nameservers:
      addresses: [ ${LAB_DNS} ]
ND

genisoimage -quiet -output "$OUT_DIR/${NAME}.iso" -volid cidata -joliet -rock \
  "$WORK/user-data" "$WORK/meta-data" "$WORK/network-config"
echo "seed written: $OUT_DIR/${NAME}.iso  (name=$NAME ip=$IP user=$VM_USER console-password=$([ -n "$VM_PASSWORD" ] && echo yes || echo no) ssh-password-auth=$SSH_PASSWORD_AUTH)"
