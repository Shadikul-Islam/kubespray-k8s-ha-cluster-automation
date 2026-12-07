#!/usr/bin/env bash
# tests/restart/probe.sh URL [URL...]
# Probes every URL in parallel, again and again, and prints one line per round:
#   HH:MM:SS.mmm  <code>:<body>  <code>:<body> ...      (code 000 = no answer within the timeout)
# Runs until Ctrl+C. Interval and per-request timeout: TEST_PROBE_INTERVAL_SEC (0.5), TEST_PROBE_TIMEOUT_SEC (1).
# Use it during upgrades, drains and failover tests. Example:
#   tests/restart/probe.sh https://192.168.50.10:8443/readyz http://192.168.50.11:30090 | tee logs/probe-$(date +%Y%m%d-%H%M).log
set -uo pipefail

TEST_PROBE_INTERVAL_SEC=${TEST_PROBE_INTERVAL_SEC:-0.5}
TEST_PROBE_TIMEOUT_SEC=${TEST_PROBE_TIMEOUT_SEC:-1}
[ $# -ge 1 ] || { echo "usage: probe.sh URL [URL...]" >&2; exit 1; }
command -v curl >/dev/null || { echo "install it: sudo apt-get install -y curl" >&2; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

while true; do
  ts="$(date +%T.%3N)"
  i=0
  for u in "$@"; do
    curl -sk -m "$TEST_PROBE_TIMEOUT_SEC" -o "$WORK/$i.body" -w '%{http_code}' "$u" > "$WORK/$i.code" 2>/dev/null &
    i=$((i + 1))
  done
  wait
  line="$ts"
  for ((j = 0; j < i; j++)); do
    code="$(cat "$WORK/$j.code" 2>/dev/null)"
    body=""
    [ -f "$WORK/$j.body" ] && body="$(tr -d '\r\n' < "$WORK/$j.body" | cut -c1-40)"
    line+="  ${code:-000}:${body:--}"
    rm -f "$WORK/$j.code" "$WORK/$j.body"
  done
  echo "$line"
  sleep "$TEST_PROBE_INTERVAL_SEC"
done
