#!/usr/bin/env bash
# scripts/cluster-test.sh INVENTORY_DIR      (normally: make test CLUSTER=<name>)
# Runs the non-disruptive acceptance tests against a built cluster.
# Every test runs even if an earlier one failed. Output goes to the screen and to TEST_LOG_DIR (set by make: logs/).
#   PASS  ok          FAIL  broken (error details printed)
#   WARN  works, but needs a decision            SKIP  not installed, or not automated
# Changes made to the cluster: one temporary namespace (cluster_test_namespace), removed at the end.
# Every value comes from the inventory: cluster facts from hosts.yml/group_vars, kubeconfig from ansible-vm.yml,
# test settings from group_vars/all/cluster-test.yml.
# Exit code: 0 = no FAIL, 1 = at least one FAIL
# shellcheck disable=SC2329  # the t_* functions are called indirectly through run()
set -uo pipefail

INV_DIR=${1:?usage: cluster-test.sh INVENTORY_DIR}
INVENTORY="$INV_DIR/hosts.yml"
TOPOLOGY="$(basename "$INV_DIR")"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export ANSIBLE_CONFIG="${ANSIBLE_CONFIG:-$SCRIPT_DIR/../ansible.cfg}"
TEST_LOG_DIR=${TEST_LOG_DIR:-$SCRIPT_DIR/../logs}

for tool in kubectl ansible curl python3 timeout; do
  command -v "$tool" >/dev/null || { echo "ERROR: command not found: $tool (run: make bootstrap CLUSTER=$TOPOLOGY)" >&2; exit 1; }
done
[ -f "$INVENTORY" ] || { echo "ERROR: inventory missing: $INVENTORY" >&2; exit 1; }

# Render the values with Ansible itself (same templating as the playbooks). debug runs locally: no node is contacted.
facts_vars="$(mktemp)"; facts_json="$(mktemp)"
trap 'rm -f "$facts_vars" "$facts_json"' EXIT
cat > "$facts_vars" <<'VARS'
cluster_test_facts:
  FIRST_MASTER: "{{ groups['kube_control_plane'][0] }}"
  HA: "{{ 'true' if groups.get('lb', []) | length > 0 else 'false' }}"
  EXPECT_VERSION: "v{{ kube_version }}"
  KUBE_NETWORK_PLUGIN: "{{ kube_network_plugin | default('calico') }}"
  CILIUM_KPR: "{{ 'true' if cilium_kube_proxy_replacement | default(false) | bool else 'false' }}"
  API_URL: >-
    {{ 'https://' ~ lb_vip ~ ':' ~ lb_frontend_port if groups.get('lb', []) | length > 0
       else 'https://' ~ ip ~ ':' ~ (kube_apiserver_port | default(6443)) }}
  CLUSTER_KUBECONFIG: "{{ kubeconfig_dest | default('~/.kube/' ~ (inventory_dir | basename) ~ '.conf') | expanduser }}"
  DNS_DOMAIN: "{{ dns_domain | default(cluster_name) | default('cluster.local') }}"
  TEST_NAMESPACE: "{{ cluster_test_namespace | default('cluster-test') }}"
  TEST_IMAGE_WEB: "{{ cluster_test_image_web | default('nginx:alpine') }}"
  TEST_IMAGE_TOOL: "{{ cluster_test_image_tool | default('busybox:1.36') }}"
  TEST_EXTERNAL_NAME: "{{ cluster_test_external_name | default('kubernetes.io') }}"
  TEST_TIMEOUT_SEC: "{{ cluster_test_timeout_sec | default(180) }}"
  TEST_CERT_MIN_DAYS: "{{ cluster_test_cert_min_days | default(30) }}"
VARS
ansible -i "$INVENTORY" 'kube_control_plane[0]' -o -m ansible.builtin.debug -a var=cluster_test_facts -e "@$facts_vars" \
  > "$facts_json" 2>/dev/null || { echo "ERROR: cannot read the inventory $INVENTORY:" >&2; cat "$facts_json" >&2; exit 1; }
facts="$(python3 -I - "$facts_json" <<'PY'
import json, shlex, sys
# one line: "<host> | SUCCESS => {json}"
line = next(l for l in open(sys.argv[1]) if " | SUCCESS => " in l)
for k, v in json.loads(line.split(" => ", 1)[1])["cluster_test_facts"].items():
    print("%s=%s" % (k, shlex.quote(str(v).strip())))
PY
)" || { echo "ERROR: cannot parse the inventory values" >&2; exit 1; }
eval "$facts"

[ -r "$CLUSTER_KUBECONFIG" ] || { echo "ERROR: kubeconfig missing: $CLUSTER_KUBECONFIG (run: make kubeconfig CLUSTER=$TOPOLOGY)" >&2; exit 1; }
export KUBECONFIG="$CLUSTER_KUBECONFIG"

NS="$TEST_NAMESPACE"
ETCD_CERTS=(--cacert=/etc/kubernetes/ssl/etcd/ca.crt --cert=/etc/kubernetes/ssl/etcd/server.crt --key=/etc/kubernetes/ssl/etcd/server.key)
WORK="$(mktemp -d)"

k() { timeout "$((TEST_TIMEOUT_SEC + 30))" kubectl --request-timeout=60s "$@"; }
on_nodes() { local group="$1"; shift; timeout "$TEST_TIMEOUT_SEC" ansible "$group" -i "$INVENTORY" -b -T 20 "$@" </dev/null; }
node_names() { k get nodes -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'; }
node_ips() { k get nodes -o jsonpath='{range .items[*]}{.status.addresses[?(@.type=="InternalIP")].address}{"\n"}{end}'; }
in_tool() { k -n "$NS" exec tool -- "$@"; }
fetch() { in_tool wget -q -T 5 -O /dev/null "$1"; }

PASS=0 FAIL=1 WARN=2 SKIP=3

t_nodes() {
  local out bad count
  out="$(k get nodes --no-headers -o wide)" || { echo "$out"; return "$FAIL"; }
  echo "$out" | awk '{print $1, $2, $5, $6}'
  count="$(echo "$out" | grep -c .)"
  bad="$(echo "$out" | awk -v v="$EXPECT_VERSION" '$2 != "Ready" || $5 != v')"
  [ "$count" -gt 0 ] && [ -z "$bad" ] && return "$PASS"
  echo "expected every node Ready on $EXPECT_VERSION"; return "$FAIL"
}

t_pods() {
  local out bad restarted
  out="$(k get pods -A --no-headers)" || { echo "$out"; return "$FAIL"; }
  [ -n "$out" ] || { echo "no pods returned"; return "$FAIL"; }
  bad="$(echo "$out" | awk '$4 != "Completed" { split($3, r, "/"); if ($4 != "Running" || r[1] != r[2]) print }')"
  restarted="$(echo "$out" | awk '$5 + 0 > 0 { print $1 "/" $2 " restarts=" $5 }')"
  echo "pods: $(echo "$out" | grep -c .)"
  if [ -n "$bad" ]; then
    echo "not Running/Ready:"; echo "$bad"
    echo "recent warning events:"; k get events -A --field-selector=type=Warning --sort-by=.lastTimestamp | tail -15
    return "$FAIL"
  fi
  [ -z "$restarted" ] || { echo "all Ready, but some containers restarted:"; echo "$restarted"; return "$WARN"; }
}

t_readyz() {
  local out
  out="$(k get --raw='/readyz?verbose' 2>&1)" || { echo "$out"; return "$FAIL"; }
  echo "$API_URL: $(echo "$out" | tail -1)"
}

t_etcd() {
  local json masters
  masters="$(k get nodes -l node-role.kubernetes.io/control-plane --no-headers | grep -c .)"
  json="$(k -n kube-system exec "etcd-$FIRST_MASTER" -- etcdctl "${ETCD_CERTS[@]}" endpoint status --cluster -w json 2>"$WORK/etcd.err")" \
    || { cat "$WORK/etcd.err"; echo "$json"; return "$FAIL"; }
  printf '%s' "$json" | python3 -I -c '
import json, sys
want = int(sys.argv[1])
rows = json.load(sys.stdin)
bad, leaders, terms = [], set(), set()
for r in rows:
    s = r["Status"]
    lead = s.get("leader")
    leaders.add(lead); terms.add(s.get("raftTerm"))
    errs, learner = s.get("errors") or [], s.get("isLearner", False)
    print(r["Endpoint"], "leader" if s["header"]["member_id"] == lead else "follower",
          "term=%s index=%s db=%.1fMB" % (s.get("raftTerm"), s.get("raftIndex"), s.get("dbSize", 0) / 1048576))
    if errs or learner:
        bad.append("%s errors=%s learner=%s" % (r["Endpoint"], errs, learner))
if len(rows) != want: bad.append("members=%d, expected %d" % (len(rows), want))
if len(leaders) != 1 or not all(leaders): bad.append("members disagree about the leader")
if len(terms) != 1: bad.append("RAFT TERM differs")
print("\n".join(bad))
sys.exit(1 if bad else 0)
' "$masters" || return "$FAIL"
  k -n kube-system exec "etcd-$FIRST_MASTER" -- etcdctl "${ETCD_CERTS[@]}" endpoint health --cluster 2>&1 || return "$FAIL"
}

t_loadbalancer() {
  [ "$HA" = true ] || { echo "single master: no load balancer"; return "$SKIP"; }
  local out masters ok vips
  masters="$(k get nodes -l node-role.kubernetes.io/control-plane --no-headers | grep -c .)"
  # shellcheck disable=SC2016  # $(...) and {{ }} are expanded on the nodes, not here
  out="$(on_nodes lb -m shell -a 'echo node={{ inventory_hostname }} haproxy=$(systemctl is-active haproxy) keepalived=$(systemctl is-active keepalived) vip=$(ip -4 addr | grep -cw {{ lb_vip }})' 2>&1)"
  echo "$out" | grep -E 'node=|UNREACHABLE|FAILED' || echo "$out"
  ok="$(echo "$out" | grep -c 'haproxy=active keepalived=active')"
  vips="$(echo "$out" | grep -c 'vip=1')"
  [ "$ok" -eq "$masters" ] && [ "$vips" -eq 1 ] && return "$PASS"
  echo "expected both services active on $masters nodes and the VIP on exactly 1 (active=$ok vip=$vips)"; return "$FAIL"
}

t_cilium() {
  [ "$KUBE_NETWORK_PLUGIN" = cilium ] || { echo "network plugin is $KUBE_NETWORK_PLUGIN"; return "$SKIP"; }
  local pods p s rc=$PASS count full
  pods="$(k -n kube-system get pods -l k8s-app=cilium -o name)"
  count="$(node_names | grep -c .)"
  [ -n "$pods" ] || { echo "no cilium agent pods found"; return "$FAIL"; }
  for p in $pods; do
    s="$(k -n kube-system exec "$p" -c cilium-agent -- cilium-dbg status --brief 2>&1)"
    echo "$p $s"; [ "$s" = OK ] || rc=$FAIL
    full="$(k -n kube-system exec "$p" -c cilium-agent -- cilium-dbg status 2>&1)"
    echo "$full" | grep -E '^(Cluster health|Controller Status):' | sed 's/^/    /'
    echo "$full" | grep -Eq "^Cluster health: +$count/$count reachable" || { echo "    expected cluster health $count/$count reachable"; rc=$FAIL; }
  done
  return "$rc"
}

t_kube_proxy_replacement() {
  [ "$KUBE_NETWORK_PLUGIN" = cilium ] && [ "$CILIUM_KPR" = true ] \
    || { echo "inventory: kube_network_plugin=$KUBE_NETWORK_PLUGIN cilium_kube_proxy_replacement=$CILIUM_KPR"; return "$SKIP"; }
  local pods p line ds rc=$PASS
  pods="$(k -n kube-system get pods -l k8s-app=cilium -o name)"
  [ -n "$pods" ] || { echo "no cilium agent pods found"; return "$FAIL"; }
  for p in $pods; do
    line="$(k -n kube-system exec "$p" -c cilium-agent -- cilium-dbg status 2>&1 | grep -E '^KubeProxyReplacement:')"
    echo "$p ${line:-KubeProxyReplacement: not reported}"
    [[ $line =~ ^KubeProxyReplacement:[[:space:]]+True ]] || rc=$FAIL
  done
  # --ignore-not-found: "absent" prints nothing, while an API error still fails the test
  ds="$(k -n kube-system get daemonset kube-proxy --ignore-not-found -o name)" || return "$FAIL"
  if [ -n "$ds" ]; then
    echo "kube-proxy DaemonSet exists: this cluster was built with kube-proxy (rebuild it: make reset, then make cluster)"; rc=$FAIL
  else
    echo "no kube-proxy DaemonSet"
  fi
  return "$rc"
}

t_workload() {
  local n port ip code rc=$PASS
  n="$(node_names | grep -c .)"
  if k get namespace "$NS" >/dev/null 2>&1; then
    echo "namespace $NS already exists; not touching it. Check it, then delete it or change cluster_test_namespace."; return "$FAIL"
  fi
  k create namespace "$NS" || return "$FAIL"
  touch "$WORK/ns-created"
  k -n "$NS" create deployment web --image="$TEST_IMAGE_WEB" --replicas="$n" || return "$FAIL"
  k -n "$NS" expose deployment web --port=80 --type=NodePort || return "$FAIL"
  k -n "$NS" run tool --image="$TEST_IMAGE_TOOL" --labels=role=tool --restart=Never -- sleep 3600 || return "$FAIL"
  if ! { k -n "$NS" rollout status deployment web --timeout="${TEST_TIMEOUT_SEC}s" &&
         k -n "$NS" wait --for=condition=Ready pod/tool --timeout="${TEST_TIMEOUT_SEC}s"; }; then
    k -n "$NS" get pods -o wide; k -n "$NS" get events --sort-by=.lastTimestamp | tail -15; return "$FAIL"
  fi
  touch "$WORK/workload-ready"
  k -n "$NS" get pods -o wide --no-headers | awk '{print $1, $2, $3, $7}'
  port="$(k -n "$NS" get svc web -o jsonpath='{.spec.ports[0].nodePort}')"
  for ip in $(node_ips); do
    code="$(curl -s -m 5 -o /dev/null -w '%{http_code}' "http://$ip:$port")"
    echo "NodePort $ip:$port -> $code"; [ "$code" = 200 ] || rc=$FAIL
  done
  return "$rc"
}

need_workload() { [ -f "$WORK/workload-ready" ] || { echo "test workload is not running (see test 8)"; return 1; }; }

t_pod_network() {
  need_workload || return "$FAIL"
  local ip ips rc=$PASS
  ips="$(k -n "$NS" get pods -l app=web -o jsonpath='{range .items[*]}{.status.podIP}{"\n"}{end}')"
  [ -n "$ips" ] || { echo "no web pod IPs"; return "$FAIL"; }
  for ip in $ips; do
    if fetch "http://$ip"; then echo "tool -> pod $ip ok"; else echo "tool -> pod $ip FAILED"; rc=$FAIL; fi
  done
  if fetch "http://web.$NS"; then echo "tool -> service web ok"; else echo "tool -> service web FAILED"; rc=$FAIL; fi
  return "$rc"
}

t_dns() {
  need_workload || return "$FAIL"
  local name rc=$PASS
  for name in "web.$NS.svc.$DNS_DOMAIN" "$TEST_EXTERNAL_NAME"; do
    echo "nslookup $name"; in_tool nslookup "$name" 2>&1 || rc=$FAIL
  done
  return "$rc"
}

t_netpol() {
  need_workload || return "$FAIL"
  local rc=$PASS
  fetch "http://web.$NS" || { echo "service not reachable before any policy"; return "$FAIL"; }
  k -n "$NS" apply -f - <<EOF || return "$FAIL"
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: deny-web}
spec:
  podSelector: {matchLabels: {app: web}}
  policyTypes: [Ingress]
EOF
  sleep 10
  if fetch "http://web.$NS" 2>/dev/null; then echo "deny policy NOT enforced: traffic still passes"; rc=$FAIL; else echo "deny: traffic blocked"; fi
  k -n "$NS" apply -f - <<EOF || return "$FAIL"
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata: {name: allow-tool}
spec:
  podSelector: {matchLabels: {app: web}}
  policyTypes: [Ingress]
  ingress:
    - from: [{podSelector: {matchLabels: {role: tool}}}]
EOF
  sleep 10
  if fetch "http://web.$NS"; then echo "allow: traffic from tool passes"; else echo "allow policy does not let tool through"; rc=$FAIL; fi
  return "$rc"
}

# lists a cluster resource; SKIP when none exists, WARN when it exists (using it is not tested here)
exists_only() {
  local what="$1" out
  out="$(k get "$what" --no-headers 2>"$WORK/get.err")" || { cat "$WORK/get.err"; return "$FAIL"; }
  [ -n "$out" ] || { echo "no $what in this cluster: not installed"; return "$SKIP"; }
  echo "$out"; echo "$what exists, but a functional test is not automated yet"; return "$WARN"
}
t_storage() { exists_only storageclass; }
t_ingress() { exists_only ingressclass; }

t_metrics() {
  k get apiservice v1beta1.metrics.k8s.io >/dev/null 2>&1 || { echo "metrics API not installed (no metrics-server)"; return "$SKIP"; }
  k top nodes 2>&1 || return "$FAIL"
}

t_certs() {
  local out
  out="$(on_nodes kube_control_plane -m command -a '/usr/local/bin/kubeadm certs check-expiration' 2>&1)" || { echo "$out"; return "$FAIL"; }
  echo "$out" | python3 -I -c '
import re, sys
limit, bad, seen, low = int(sys.argv[1]), [], 0, None
for line in sys.stdin:
    m = re.search(r" UTC\s+(\S+)", line)
    if not m: continue
    seen += 1
    r = re.fullmatch(r"(\d+)([yd])", m.group(1))
    days = int(r.group(1)) * (365 if r.group(2) == "y" else 1) if r else 0
    low = days if low is None else min(low, days)
    if days < limit: bad.append(line.rstrip())
print("certificate lines: %d, shortest remaining: %s days (minimum %d)" % (seen, low, limit))
print("\n".join(bad))
sys.exit(1 if bad or not seen else 0)
' "$TEST_CERT_MIN_DAYS" || { echo "$out"; return "$FAIL"; }
}

t_security() {
  local out
  # shellcheck disable=SC2016  # $(...) and {{ }} are expanded on the nodes, not here
  out="$(on_nodes kube_control_plane -m shell -a 'f=/etc/kubernetes/manifests/kube-apiserver.yaml; test -r $f && echo node={{ inventory_hostname }} encryption=$(grep -c encryption-provider-config $f) audit=$(grep -c audit-log-path $f)' 2>&1)" || { echo "$out"; return "$FAIL"; }
  echo "$out" | grep 'node=' || { echo "$out"; return "$FAIL"; }
  echo "$out" | grep -qE '(encryption|audit)=0' && { echo "0 = not enabled (secrets encryption at rest / API audit log)"; return "$WARN"; }
  return "$PASS"
}

cleanup() {
  if [ -f "$WORK/ns-created" ]; then
    echo; echo "cleanup: deleting namespace $NS (created by this run)"
    k delete namespace "$NS" --timeout="${TEST_TIMEOUT_SEC}s" || echo "cleanup FAILED: delete it by hand: kubectl delete namespace $NS"
  fi
  rm -rf -- "$WORK"
}

SUMMARY=() FAILED=0
run() {  # run NUMBER "title" function
  local num="$1" title="$2" fn="$3" out rc label start=$SECONDS
  echo; echo "=== [$num] $title"
  out="$("$fn" 2>&1)"; rc=$?
  case $rc in
    "$PASS") label=PASS ;;
    "$WARN") label=WARN ;;
    "$SKIP") label=SKIP ;;
    *) label=FAIL; FAILED=$((FAILED + 1)) ;;
  esac
  [ -z "$out" ] || printf '%s\n' "$out" | sed 's/^/    /'
  echo "--> $label ($((SECONDS - start))s)"
  SUMMARY+=("$(printf '%-4s [%2s] %s' "$label" "$num" "$title")")
}

main() {
  trap cleanup EXIT
  trap 'exit 130' INT TERM
  echo "cluster test: topology=$TOPOLOGY api=$API_URL expected=$EXPECT_VERSION date=$(date '+%F %T %z')"
  run 1  "Nodes Ready on the expected version" t_nodes
  run 2  "All pods Running and Ready"          t_pods
  run 3  "API /readyz"                         t_readyz
  run 4  "etcd members, leader, health"        t_etcd
  run 5  "HAProxy, keepalived, VIP"            t_loadbalancer
  run 6  "Cilium agents and node health"       t_cilium
  run 7  "Cilium kube-proxy replacement"       t_kube_proxy_replacement
  run 8  "Deployment and NodePort"             t_workload
  run 9  "Pod-to-pod and Service traffic"      t_pod_network
  run 10 "Cluster DNS and external DNS"        t_dns
  run 11 "NetworkPolicy deny and allow"        t_netpol
  run 12 "StorageClass"                        t_storage
  run 13 "IngressClass"                        t_ingress
  run 14 "Metrics API"                         t_metrics
  run 15 "Certificate expiry"                  t_certs
  run 16 "Secret encryption and audit log"     t_security
  echo; echo "=================== SUMMARY ==================="
  printf '%s\n' "${SUMMARY[@]}"
  echo "failed: $FAILED of ${#SUMMARY[@]}"
  echo "Not covered here (manual, some disruptive): drain, reboot, hard power-off, cold start, quorum loss,"
  echo "etcd snapshot/restore, load test, upgrade, add/remove node, RBAC review, monitoring/alerts, LoadBalancer."
  [ "$FAILED" -eq 0 ]
}

mkdir -p "$TEST_LOG_DIR"
LOG="$TEST_LOG_DIR/test-$TOPOLOGY-$(date +%Y%m%d-%H%M%S).log"
main 2>&1 | tee "$LOG"
rc=${PIPESTATUS[0]}
echo "report saved: $LOG"
exit "$rc"
