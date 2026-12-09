#!/usr/bin/env bash
# scripts/bootstrap-ansible-vm.sh KUBESPRAY_VERSION KUBE_VERSION CACHE_DIR HELM_VERSION HELM_DIFF_VERSION
# Prepares the Ansible VM for one cluster's versions (called by `make bootstrap CLUSTER=...`). Idempotent.
#   1. OS packages (apt or dnf; sudo only when something is missing)
#   2. Kubespray at the exact tag  -> CACHE_DIR/kubespray-<tag>   (verified with git describe)
#   3. Python venv with Kubespray's pinned requirements -> CACHE_DIR/venv-<tag>
#   4. kubectl <kube_version>, sha256-verified -> CACHE_DIR/bin/kubectl (+ link in ~/.local/bin)
#   5. helm <helm_client_version>, sha256-verified -> CACHE_DIR/bin/helm (+ link in ~/.local/bin), and the helm-diff
#      plugin <helm_diff_version>, sha256-verified, in Helm's plugin folder. Helm runs only here, never on the nodes.
set -euo pipefail

KUBESPRAY_VERSION=${1:?usage: bootstrap-ansible-vm.sh KUBESPRAY_VERSION KUBE_VERSION CACHE_DIR HELM_VERSION HELM_DIFF_VERSION}
KUBE_VERSION=${2:?usage: bootstrap-ansible-vm.sh KUBESPRAY_VERSION KUBE_VERSION CACHE_DIR HELM_VERSION HELM_DIFF_VERSION}
CACHE=${3:?usage: bootstrap-ansible-vm.sh KUBESPRAY_VERSION KUBE_VERSION CACHE_DIR HELM_VERSION HELM_DIFF_VERSION}
HELM_VERSION=${4:?usage: bootstrap-ansible-vm.sh KUBESPRAY_VERSION KUBE_VERSION CACHE_DIR HELM_VERSION HELM_DIFF_VERSION (set helm_client_version in versions.yml)}
HELM_DIFF_VERSION=${5:?usage: bootstrap-ansible-vm.sh KUBESPRAY_VERSION KUBE_VERSION CACHE_DIR HELM_VERSION HELM_DIFF_VERSION (set helm_diff_version in versions.yml)}
KUBESPRAY_REPO=${KUBESPRAY_REPO:-https://github.com/kubernetes-sigs/kubespray.git}

[[ $KUBESPRAY_VERSION =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "bad kubespray_version: $KUBESPRAY_VERSION (like v2.32.0)" >&2; exit 1; }
[[ $KUBE_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "bad kube_version: $KUBE_VERSION (like 1.36.4, no v)" >&2; exit 1; }
[[ $HELM_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "bad helm_client_version: $HELM_VERSION (like 4.3.3, no v)" >&2; exit 1; }
[[ $HELM_DIFF_VERSION =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "bad helm_diff_version: $HELM_DIFF_VERSION (like 3.15.16, no v)" >&2; exit 1; }

KUBESPRAY_DIR="$CACHE/kubespray-$KUBESPRAY_VERSION"
VENV="$CACHE/venv-$KUBESPRAY_VERSION"
step() { printf '\n==> %s\n' "$*"; }

step "1/5 OS packages"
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

step "2/5 Kubespray $KUBESPRAY_VERSION -> $KUBESPRAY_DIR"
mkdir -p "$CACHE"
if [ ! -d "$KUBESPRAY_DIR/.git" ]; then
  git -c advice.detachedHead=false clone -q --depth 1 --branch "$KUBESPRAY_VERSION" "$KUBESPRAY_REPO" "$KUBESPRAY_DIR"
fi
actual="$(git -C "$KUBESPRAY_DIR" describe --tags --exact-match 2>/dev/null || true)"
[ "$actual" = "$KUBESPRAY_VERSION" ] || { echo "$KUBESPRAY_DIR is at '$actual', expected $KUBESPRAY_VERSION: remove it and re-run" >&2; exit 1; }
[ -z "$(git -C "$KUBESPRAY_DIR" status --porcelain)" ] || { echo "$KUBESPRAY_DIR has local changes: remove it and re-run" >&2; exit 1; }
echo "ok: $actual"

step "3/5 Python venv -> $VENV"
req="$KUBESPRAY_DIR/requirements.txt"
stamp="$VENV/.requirements.sha256"
if [ ! -x "$VENV/bin/ansible-playbook" ] || ! sha256sum --status -c "$stamp" 2>/dev/null; then
  python3 -m venv --clear "$VENV"
  "$VENV/bin/pip" install -q -U pip
  "$VENV/bin/pip" install -q -r "$req"
  sha256sum "$req" > "$stamp"
fi
"$VENV/bin/ansible" --version | sed -n 1p    # not head: head exits early -> SIGPIPE -> exit 141 under pipefail

step "4/5 kubectl v$KUBE_VERSION"
case "$(uname -m)" in x86_64) arch=amd64 ;; aarch64|arm64) arch=arm64 ;; *) echo "unsupported CPU $(uname -m)" >&2; exit 1 ;; esac
tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
mkdir -p "$CACHE/bin"
bin="$CACHE/bin/kubectl-v$KUBE_VERSION"
if [ ! -x "$bin" ]; then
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

step "5/5 Helm v$HELM_VERSION + helm-diff v$HELM_DIFF_VERSION"
bin="$CACHE/bin/helm-v$HELM_VERSION"
if [ ! -x "$bin" ]; then
  url="https://get.helm.sh/helm-v$HELM_VERSION-linux-$arch.tar.gz"
  curl -fsSL -o "$tmp/helm.tar.gz" "$url"
  curl -fsSL -o "$tmp/helm.tar.gz.sha256sum" "$url.sha256sum"
  echo "$(cut -d' ' -f1 "$tmp/helm.tar.gz.sha256sum")  $tmp/helm.tar.gz" | sha256sum --check --quiet
  tar -xzf "$tmp/helm.tar.gz" -C "$tmp" "linux-$arch/helm"
  install -m 0755 "$tmp/linux-$arch/helm" "$bin"
fi
ln -sfn "helm-v$HELM_VERSION" "$CACHE/bin/helm"
ln -sfn "$CACHE/bin/helm" "$HOME/.local/bin/helm"
"$CACHE/bin/helm" version --short
# Re-runs keep the plugin when it is already at the pinned version (Helm refuses to install over an existing plugin).
if [ "$("$CACHE/bin/helm" diff version 2>/dev/null || true)" != "$HELM_DIFF_VERSION" ]; then
  "$CACHE/bin/helm" plugin uninstall diff >/dev/null 2>&1 || true
  tgz="diff-$HELM_DIFF_VERSION-linux-$arch.tgz"   # keep the release file name: Helm 4 derives the plugin folder from it
  base="https://github.com/databus23/helm-diff/releases/download/v$HELM_DIFF_VERSION"
  curl -fsSL -o "$tmp/$tgz" "$base/$tgz"
  curl -fsSL -o "$tmp/helm-diff.sha256" "$base/helm-diff_${HELM_DIFF_VERSION}_checksums.txt"
  (cd "$tmp" && awk -v f="$tgz" '$2 == f' helm-diff.sha256 | sha256sum --check --quiet --strict)
  # Verified by sha256 like kubectl and helm above; Helm 4's GPG check would need the publisher's key in a keyring.
  # Its install hook prints "mkdir: cannot create directory ''" (it still reads Helm 2's HELM_HOME): harmless.
  "$CACHE/bin/helm" plugin install "$tmp/$tgz" --verify=false
fi
echo "helm-diff $("$CACHE/bin/helm" diff version)"
echo "helm linked at ~/.local/bin/helm"

printf '\nAnsible VM ready for Kubespray %s / Kubernetes %s / Helm %s.\n' "$KUBESPRAY_VERSION" "$KUBE_VERSION" "$HELM_VERSION"
