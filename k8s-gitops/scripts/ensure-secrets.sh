#!/usr/bin/env bash
# scripts/ensure-secrets.sh CLUSTER   (called by make secrets)
# Creates the Secrets that components read by a fixed name (secrets/README.md), with random values, only where the
# Secret does not exist yet. Never overwrites a Secret and never prints a value: an existing Secret is only checked for
# its keys. Later External Secrets Operator creates the same Secrets from OpenBao and this script is no longer run.
set -euo pipefail
CLUSTER=${1:?usage: ensure-secrets.sh CLUSTER}

work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
chmod 700 "$work"

# 32 random bytes as 64 hex characters, without a newline (it would become part of the key).
rand_hex32() { head -c 32 /dev/urandom | od -An -tx1 | tr -d ' \n'; }

# ensure NAMESPACE SECRET KEY...: create the Secret with one random value per key, or check an existing one.
ensure() {
  local ns=$1 name=$2; shift 2
  local key have
  if kubectl -n "$ns" get secret "$name" >/dev/null 2>&1; then
    # Key names only, never the values. ($k is a go-template variable, not a shell one.)
    # shellcheck disable=SC2016
    have="$(kubectl -n "$ns" get secret "$name" -o go-template='{{range $k, $v := .data}}{{$k}} {{end}}')"
    for key in "$@"; do
      [[ " $have " == *" $key "* ]] || { echo "Secret $ns/$name exists but has no key '$key': fix it by hand (this script never changes an existing Secret)" >&2; exit 1; }
    done
    echo "Secret $ns/$name exists (keys: $*): unchanged"
    return
  fi
  kubectl get namespace "$ns" >/dev/null 2>&1 || kubectl create namespace "$ns"
  local args=()
  for key in "$@"; do
    rand_hex32 > "$work/$key"
    args+=(--from-file="$key=$work/$key")
  done
  # create, not apply: fails instead of overwriting if the Secret appeared in the meantime.
  kubectl -n "$ns" create secret generic "$name" "${args[@]}" >/dev/null
  rm -f "$work"/*
  echo "Secret $ns/$name created (keys: $*, random values)"
}

echo "==> Secrets for cluster $CLUSTER"
# APISIX Admin API keys: "admin" is used by the ingress controller (through the GatewayProxy apisix-config), "viewer" is
# read-only. APISIX reads them when a pod starts.
ensure apisix apisix-admin-credentials admin viewer
