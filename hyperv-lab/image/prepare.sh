#!/usr/bin/env bash
# image/prepare.sh - run as root INSIDE the build VM, BEFORE seal.sh.
# Installs cloud-init and the two lab config drop-ins.
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "run as root (use sudo)"; exit 1; }

dnf -y install cloud-init
systemctl enable cloud-init-local cloud-init cloud-config cloud-final

cat > /etc/cloud/cloud.cfg.d/99-lab-datasource.cfg <<'CFG'
datasource_list: [ NoCloud, None ]
CFG

# EL9 NetworkManager does not read ifcfg files (ifcfg-rh plugin is not installed),
# so cloud-init must use the NetworkManager keyfile renderer.
cat > /etc/cloud/cloud.cfg.d/99-lab-network.cfg <<'CFG'
system_info:
  network:
    renderers: [ network-manager ]
CFG

echo "prepared: cloud-init $(rpm -q cloud-init)"
