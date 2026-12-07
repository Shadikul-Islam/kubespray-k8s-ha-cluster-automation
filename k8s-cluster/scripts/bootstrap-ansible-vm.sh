#!/usr/bin/env bash
# scripts/bootstrap-ansible-vm.sh KUBESPRAY_VERSION KUBE_VERSION CACHE_DIR
# Prepares the Ansible VM for one cluster's versions (called by `make bootstrap CLUSTER=...`). Idempotent.
#   1. OS packages (apt or dnf; sudo only when something is missing)
#   2. Kubespray at the exact tag  -> CACHE_DIR/kubespray-<tag>   (verified with git describe)
#   3. Python venv with Kubespray's pinned requirements -> CACHE_DIR/venv-<tag>
#   4. kubectl <kube_version>, sha256-verified -> CACHE_DIR/bin/kubectl (+ link in ~/.local/bin)
set -euo pipefail

KUBESPRAY_VERSION=${1:?usage: bootstrap-ansible-vm.sh KUBESPRAY_VERSION KUBE_VERSION CACHE_DIR}
KUBE_VERSION=${2:?usage: bootstrap-ansible-vm.sh KUBESPRAY_VERSION KUBE_VERSION CACHE_DIR}
CACHE=${3:?usage: bootstrap-ansible-vm.sh KUBESPRAY_VERSION KUBE_VERSION CACHE_DIR}
KUBESPRAY_REPO=${KUBESPRAY_REPO:-https://github.com/kubernetes-sigs/kubespray.git}

[[ $KUBESPRAY_VERSION =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "bad kubespray_version: $KUBESPRAY_VERSION (like v2.32.0)" >&2; exit 1; }
[[ $KUBE_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "bad kube_version: $KUBE_VERSION (like 1.36.4, no v)" >&2; exit 1; }

KUBESPRAY_DIR="$CACHE/kubespray-$KUBESPRAY_VERSION"
VENV="$CACHE/venv-$KUBESPRAY_VERSION"
step() { printf '\n==> %s\n' "$*"; }

step "1/4 OS packages"
missing=()
for cmd in git curl ssh sshpass make; do command -v "$cmd" >/dev/null || missing+=("$cmd"); done
python3 -c 'import venv, ensurepip' 2>/dev/null || missing+=(python3-venv)
if [ "${#missing[@]}" -gt 0 ]; then
  if command -v apt-get >/dev/null; then
    pkgs=()
    for m in "${missing[@]}"; do case $m in ssh) pkgs+=(openssh-client) ;; *) pkgs+=("$m") ;; esac; done
    echo "installing: ${pkgs[*]}"
    sudo apt-get update -q && sudo apt-get install -y -q "${pkgs[@]}" python3-pip
  elif command -v dnf >/dev/null; then
    pkgs=()
    for m in "${missing[@]}"; do case $m in ssh) pkgs+=(openssh-clients) ;; python3-venv) pkgs+=(python3 python3-pip) ;; *) pkgs+=("$m") ;; esac; done
    echo "installing: ${pkgs[*]}"
    sudo dnf install -y -q "${pkgs[@]}"
  else
    echo "install these yourself: ${missing[*]}" >&2; exit 1
  fi
else
  echo "all present"
fi

step "2/4 Kubespray $KUBESPRAY_VERSION -> $KUBESPRAY_DIR"
mkdir -p "$CACHE"
if [ ! -d "$KUBESPRAY_DIR/.git" ]; then
  git -c advice.detachedHead=false clone -q --depth 1 --branch "$KUBESPRAY_VERSION" "$KUBESPRAY_REPO" "$KUBESPRAY_DIR"
fi
actual="$(git -C "$KUBESPRAY_DIR" describe --tags --exact-match 2>/dev/null || true)"
[ "$actual" = "$KUBESPRAY_VERSION" ] || { echo "$KUBESPRAY_DIR is at '$actual', expected $KUBESPRAY_VERSION: remove it and re-run" >&2; exit 1; }
[ -z "$(git -C "$KUBESPRAY_DIR" status --porcelain)" ] || { echo "$KUBESPRAY_DIR has local changes: remove it and re-run" >&2; exit 1; }
echo "ok: $actual"

step "3/4 Python venv -> $VENV"
req="$KUBESPRAY_DIR/requirements.txt"
stamp="$VENV/.requirements.sha256"
if [ ! -x "$VENV/bin/ansible-playbook" ] || ! sha256sum --status -c "$stamp" 2>/dev/null; then
  python3 -m venv --clear "$VENV"
  "$VENV/bin/pip" install -q -U pip
  "$VENV/bin/pip" install -q -r "$req"
  sha256sum "$req" > "$stamp"
fi
"$VENV/bin/ansible" --version | sed -n 1p    # not head: head exits early -> SIGPIPE -> exit 141 under pipefail

step "4/4 kubectl v$KUBE_VERSION"
case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported CPU $(uname -m)" >&2; exit 1 ;; esac
bin="$CACHE/bin/kubectl-v$KUBE_VERSION"
if [ ! -x "$bin" ]; then
  mkdir -p "$CACHE/bin"
  tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
  url="https://dl.k8s.io/release/v$KUBE_VERSION/bin/linux/$arch/kubectl"
  curl -fsSL -o "$tmp/kubectl" "$url"
  curl -fsSL -o "$tmp/kubectl.sha256" "$url.sha256"
  echo "$(cat "$tmp/kubectl.sha256")  $tmp/kubectl" | sha256sum --check --quiet
  install -m 0755 "$tmp/kubectl" "$bin"
fi
ln -sfn "kubectl-v$KUBE_VERSION" "$CACHE/bin/kubectl"
mkdir -p "$HOME/.local/bin" && ln -sfn "$CACHE/bin/kubectl" "$HOME/.local/bin/kubectl"
"$CACHE/bin/kubectl" version --client | sed -n 1p
echo "kubectl linked at ~/.local/bin/kubectl (make sure ~/.local/bin is in PATH)"

printf '\nAnsible VM ready for Kubespray %s / Kubernetes %s.\n' "$KUBESPRAY_VERSION" "$KUBE_VERSION"
