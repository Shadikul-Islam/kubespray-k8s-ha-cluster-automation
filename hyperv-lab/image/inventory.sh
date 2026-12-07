#!/usr/bin/env bash
# image/inventory.sh - READ-ONLY report of what a VM built from the golden image contains.
# Changes nothing. Run it from WSL against any VM (needs sudo on the VM):
#   ssh -i ~/.ssh/k8s_lab k8sadmin@192.168.50.21 'sudo bash -s' < image/inventory.sh
set -uo pipefail

sec() { printf '\n=== %s ===\n' "$1"; }

sec "OS / kernel"
grep -E '^(PRETTY_NAME|VERSION_ID)=' /etc/os-release
uname -r
cat /proc/cmdline

sec "CPU / memory / disk"
nproc
free -m | sed -n '1,2p'
lsblk -o NAME,SIZE,FSTYPE,MOUNTPOINT
df -h / /boot | sed -n '1,3p'

sec "swap"
swapon --show || true
grep -E '\sswap\s' /etc/fstab || echo "no swap line in /etc/fstab"

sec "SELinux"
getenforce
grep -E '^SELINUX=' /etc/selinux/config

sec "firewall"
systemctl is-enabled firewalld 2>&1 || true
systemctl is-active firewalld 2>&1 || true

sec "time sync"
systemctl is-active chronyd 2>&1 || true
timedatectl | grep -E 'Time zone|synchronized|NTP service' || true

sec "kernel modules / sysctl relevant to container hosts"
lsmod | grep -E '^(overlay|br_netfilter|ip_vs|nf_conntrack)' || echo "none of overlay/br_netfilter/ip_vs/nf_conntrack loaded"
ls /etc/modules-load.d/ 2>/dev/null
sysctl net.ipv4.ip_forward net.bridge.bridge-nf-call-iptables 2>&1

sec "container runtime / k8s packages present?"
for p in containerd containerd.io docker-ce podman cri-o kubelet kubeadm kubectl runc; do
  rpm -q "$p" 2>&1 | head -1
done

sec "tools Kubespray / Ansible rely on"
python3 --version
for p in sudo openssh-server curl tar rsync socat conntrack-tools iptables ipvsadm ethtool ebtables nftables; do
  rpm -q "$p" 2>&1 | head -1
done

sec "Hyper-V guest integration"
rpm -qa | grep -iE 'hyperv|hv_' || echo "no hyperv-daemons package"
systemctl is-active hypervkvpd 2>&1 || true

sec "cloud-init"
rpm -q cloud-init
cloud-init status --long | head -4
ls /etc/cloud/cloud.cfg.d/
grep -H . /etc/cloud/cloud.cfg.d/99-lab-*.cfg

sec "ssh daemon (effective)"
sshd -T | grep -E '^(permitrootlogin|passwordauthentication|pubkeyauthentication|port) '
cat /etc/ssh/sshd_config.d/01-lab-hardening.conf 2>/dev/null

sec "users with uid >= 1000"
getent passwd | awk -F: '$3>=1000 && $3<65000 {print $1}' | while read -r u; do
  printf '%s  ' "$u"; passwd -S "$u" 2>&1 | head -1
done

sec "network"
ip -4 -br a
ip route
cat /etc/resolv.conf | grep -v '^#'
ss -tlnp | head -20

sec "package repositories + installed package count"
dnf -q repolist
rpm -qa | wc -l
