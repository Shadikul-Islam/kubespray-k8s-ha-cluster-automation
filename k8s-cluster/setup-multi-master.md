# Setup: multi master (HA)

Three control-plane nodes (with stacked etcd) plus workers.
Every control-plane node runs HAProxy (`:8443` → apiserver `:6443`, health check `/readyz`).
keepalived (unicast VRRP) keeps a virtual IP on one healthy node. Clients and kubelets use `https://<VIP>:8443`.
Do the steps in order. Each step needs the ones before it.

**You need:**
- **An Ansible VM:** the machine you run `make` and Ansible from. It is not a cluster node. Ubuntu 22.04/24.04 (WSL works) or EL9, with internet access.
- **The cluster nodes:** fresh Oracle Linux 9 machines, reachable over SSH from the Ansible VM.
  - 3 control planes, plus workers.
  - Sizes checked by `make preflight`: control plane 4+ vCPU / 8 GB RAM, worker 2+ vCPU / 4 GB RAM, 20+ GB free for `/var`.
  - Each node also needs a user with sudo (the password is fine for now).
- **One free IP for the VIP** on the control planes' subnet. Nothing may use it. If the network filters VRRP (IP protocol 112) between the control planes, allow it.
- **A free IP range for LoadBalancer Services** (MetalLB) on the nodes' subnet, outside DHCP, not the VIP. Ask the network team; about 20 addresses.

## Steps at a glance

Every `make` command takes `CLUSTER=ha-cluster`. Run the steps top to bottom; do not skip a "required" one.

| Step | What | Command | Real servers | Lab VMs ([../hyperv-lab/](../hyperv-lab/README.md)) |
|---|---|---|---|---|
| 1 | Get the repo, install `git` + `make` | `sudo apt-get install -y git make` | yes | only the install line (repo is there) |
| 2 | Fill in the inventory | edit `inventories/ha-cluster/` | yes | **skip**: done by ../hyperv-lab/README.md 5.2 |
| 3 | Check the versions | `versions.yml` | yes | yes (nothing to change) |
| 4 | Set up Kubespray on the Ansible VM | `make bootstrap` | **yes, required** | **yes, required** |
| 5 | SSH key + passwordless sudo on the nodes | `make bootstrap-sudo` | yes | **skip**: the VMs have both |
| 6 | Preflight (read-only) | `make preflight` | yes | yes |
| 7 | Prepare the OS | `make prepare` | yes | yes |
| 8 | Load balancer for the API | `make lb` | yes | yes |
| 9 | Install Kubernetes | `make kubespray` | yes | yes |
| 10 | Get the kubeconfig | `make kubeconfig` | yes | yes |
| 11 | Verify kube-proxy replacement | `kubectl exec ... cilium-dbg status` | yes | yes |
| 12 | Test the cluster | `make test` | yes | yes |
| 13 | Platform: MetalLB | `make deploy` in `k8s-gitops/` | yes | yes |
| 14 | Platform: APISIX | `make secrets`, `make deploy` in `k8s-gitops/` | yes | yes |

## 1. Get the repository (Ansible VM)

Install `make` first: `make bootstrap` (step 4) installs everything else, but it needs `make` itself.

```bash
sudo apt-get install -y git make        # EL9: sudo dnf install -y git make
git clone https://github.com/Shadikul-Islam/kubespray-k8s-ha-cluster-automation.git ~/kubespray-k8s-ha-cluster-automation
cd ~/kubespray-k8s-ha-cluster-automation/k8s-cluster
```

## 2. Fill in the inventory

Edit `inventories/ha-cluster/`:

| File | Set |
|---|---|
| `hosts.yml` | Node names (they become the hostnames) and IPs. 3 hosts in `kube_control_plane`, the same 3 in `etcd` and `lb` (with `keepalived_priority` 150/100/50). Workers go in `kube_node`. |
| `group_vars/all/loadbalancer.yml` | `lb_vip`, `lb_vip_prefix`, `lb_api_fqdn`; `lb_vrrp_id` must be unused on this network segment |
| `group_vars/all/connection.yml` | `ansible_user` (the sudo user on the nodes) and the SSH key path (default `~/.ssh/k8s_cluster`) |
| `group_vars/all/os.yml` | NTP servers; proxy if the nodes have no direct internet |
| `group_vars/k8s_cluster/k8s-cluster.yml` | Pod and service CIDRs: they must not overlap your node network or the VIP |
| `group_vars/k8s_cluster/k8s-net-cilium.yml` | Nothing to change: `cilium_kube_proxy_replacement: true` + `kube_proxy_remove: true` (Cilium replaces kube-proxy), `cilium_l2announcements: false` (MetalLB announces LoadBalancer IPs), `cilium_enable_hubble: true` (`hubble observe`), `cilium_enable_hubble_ui: false` |
| `group_vars/all/ingress-lb.yml` | `ingress_lb_range` (`first-last`): free IPs for LoadBalancer Services (MetalLB), on the nodes' subnet, outside DHCP, not the VIP. Ask the network team. The shipped `10.0.0.200-10.0.0.220` is a placeholder |
| `group_vars/all/ansible-vm.yml` | Optional: where the kubeconfig and etcd backups go, how many backups to keep, off-host backup copy |
| `group_vars/all/cluster-test.yml` | Optional: test images (set your registry mirror if the nodes have no internet), namespace, timeouts |

Every value lives in these files. A `make` command takes only `CLUSTER=` (plus `NODE=` for add-node and remove-node).

Production: set a VRRP password with Ansible Vault (see the comment in `loadbalancer.yml`).
After that, every `make` command needs the vault password:
`export ANSIBLE_VAULT_PASSWORD_FILE=~/.vault-pass-ha-cluster` (a file with mode 0600, outside the repo).

## 3. Choose the versions

`group_vars/all/versions.yml` pins both versions for this cluster:

```yaml
kubespray_version: v2.32.0    # a Kubespray release tag
kube_version: "1.36.4"        # must be supported by that tag; no leading "v"
helm_client_version: "4.3.3"  # Helm on the Ansible VM only (for the platform repo); no leading "v"
helm_diff_version: "3.15.16"  # helm-diff plugin for that Helm
```

Kubespray tags, and the Kubernetes versions a tag supports:

```bash
git ls-remote --tags --refs https://github.com/kubernetes-sigs/kubespray 'v2.*' | sed 's#.*refs/tags/##' | sort -V | tail -5
curl -fsSL https://raw.githubusercontent.com/kubernetes-sigs/kubespray/v2.32.0/roles/kubespray_defaults/vars/main/checksums.yml \
  | sed -n '/^kubelet_checksums:/,/^[a-z]/{/^  amd64:/,/^  [a-z]/p}' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | sort -V | tr '\n' ' '
```

## 4. Set up Kubespray on the Ansible VM

Installs any missing OS packages, then checks out the Kubespray tag into `.cache/` with its own Python venv (pinned Ansible).
It also installs kubectl for `kube_version`, and Helm `helm_client_version` with the helm-diff plugin `helm_diff_version`, all verified by sha256.
Helm runs only on the Ansible VM (for the platform repo), never on the nodes.

**Required.** Every later `make` command needs it. Without it they stop with `Kubespray v2.32.0 is not set up`.
Run it again whenever you change `versions.yml`.
It asks for your sudo password once, then takes a few minutes; the last line must be `Ansible VM ready for Kubespray ... / Kubernetes ... / Helm ...`.
On the first run the helm-diff install prints `WARNING: Skipping plugin signature verification` and `mkdir: cannot create directory ''`: both are expected (the plugin was checked by sha256 instead).

```bash
make bootstrap CLUSTER=ha-cluster
helm version --short                       # v4.3.3+g...
helm diff version                          # 3.15.16
```

## 5. Give Ansible SSH-key login and passwordless sudo on the nodes

Create the key named in `connection.yml`. The playbook installs its `.pub` and a sudoers entry on every node.
It asks for the SSH password and then the sudo password (the same password, unless your nodes differ).

```bash
ssh-keygen -t ed25519 -f ~/.ssh/k8s_cluster -N ""
make bootstrap-sudo CLUSTER=ha-cluster
make ping CLUSTER=ha-cluster               # every node: SUCCESS
```

**If it fails with `Permission denied (publickey,...)`:** the nodes accept only SSH keys (password login is off), and the key in `connection.yml` is not on them.
`bootstrap-sudo` cannot help, because it logs in with the password. This happens on lab VMs (they trust `~/.ssh/k8s_lab`), or after `ssh-keygen` overwrote `~/.ssh/k8s_cluster`.
Copy the new public key over with a key the nodes already accept, then check:

```bash
OLD_KEY=~/.ssh/k8s_lab          # a key the nodes already accept (lab VMs: k8s_lab)
for ip in $(sed -n 's/^ *ansible_host: *//p' inventories/ha-cluster/hosts.yml); do
  ssh -i "$OLD_KEY" -o IdentitiesOnly=yes k8sadmin@"$ip" \
    'umask 077; mkdir -p ~/.ssh; cat >> ~/.ssh/authorized_keys' < ~/.ssh/k8s_cluster.pub
done
make ping CLUSTER=ha-cluster               # every node: SUCCESS
```

If sudo is already passwordless on the nodes (lab VMs), `make ping` passing is enough: skip `bootstrap-sudo`.
If `make ping` fails only on sudo (`Missing sudo password`), the nodes still need the sudoers entry: run `make bootstrap-sudo CLUSTER=ha-cluster`.

Check the fix at any time (safe to re-run, changes nothing); every node must show `SUCCESS`:

```bash
make ping CLUSTER=ha-cluster
```

Do not run the `ssh-keygen` line of this step again after the fix: it overwrites `~/.ssh/k8s_cluster` and the nodes reject it again.

## 6. Preflight (read-only)

Checks the inventory and every node, and changes nothing.
It also confirms the VIP is on the lb hosts' subnet and that nothing answers on it.
It also checks `ingress_lb_range`: inside the nodes' subnet, and no node IP, the VIP, pod or service address in it.
Fix what it reports, then re-run it until it passes.

```bash
make preflight CLUSTER=ha-cluster
```

## 7. Prepare the OS

Applies the firewalld policy and the journald limits: the OS settings Kubespray does not manage.

```bash
make prepare CLUSTER=ha-cluster
```

## 8. Load balancer for the API

This step must come before Kubespray, because Kubespray joins the nodes through the VIP.
It installs HAProxy and keepalived on the `lb` hosts, one host at a time.
It also maps `lb_api_fqdn` to the VIP in `/etc/hosts` on every node.

```bash
make lb CLUSTER=ha-cluster
vip=$(sed -n 's/^lb_vip: *//p' inventories/ha-cluster/group_vars/all/loadbalancer.yml)
ping -c 3 "$vip"                        # the VIP answers (keepalived holds it on cp01)
```

Until the API is up, HAProxy reports no healthy backend, which is expected. The VIP is already active.

## 9. Install Kubernetes

Runs Kubespray `cluster.yml` (30–60 min).
Keep the terminal window open and the laptop awake until it finishes. The log is in `logs/`.
If the window closes or the run stops, just run the same command again: Kubespray continues safely.

```bash
make kubespray CLUSTER=ha-cluster
```

## 10. Get the kubeconfig

This writes the kubeconfig to `kubeconfig_dest` (default `~/.kube/ha-cluster.conf`; mode 0600, server `https://<VIP>:8443`) and records the versions on the nodes.

```bash
make kubeconfig CLUSTER=ha-cluster
export KUBECONFIG=~/.kube/ha-cluster.conf
kubectl get nodes -o wide
```

Steps 6–10 in one command: `make cluster CLUSTER=ha-cluster`.

## 11. Verify kube-proxy replacement

Cilium handles Services itself, and there is no kube-proxy.

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status | grep KubeProxyReplacement
# KubeProxyReplacement:    True   [eth0 ...]
kubectl -n kube-system get daemonset kube-proxy
# Error from server (NotFound): daemonsets.apps "kube-proxy" not found
kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --last 5
# 5 flow lines (Hubble works)
```

`make test` (step 12) checks the first two on every node, in test 7.

## 12. Test the cluster

Runs acceptance tests in a temporary namespace: nodes, etcd quorum, HAProxy/keepalived/VIP, Cilium and kube-proxy replacement, DNS, pod network, services, certificates and more.
Every test reports PASS, FAIL, WARN or SKIP, and the report goes to `logs/`.

```bash
make test CLUSTER=ha-cluster
make backup CLUSTER=ha-cluster             # first etcd snapshot -> etcd_backup_local_dir (default ~/k8s-backups/ha-cluster/)
```

Optional failover drill: in a second terminal run the probe below, then reboot the node that holds the VIP. The probe should show at most a few seconds of `000`.

```bash
vip=$(sed -n 's/^lb_vip: *//p' inventories/ha-cluster/group_vars/all/loadbalancer.yml)
port=$(sed -n 's/^lb_frontend_port: *//p' inventories/ha-cluster/group_vars/all/loadbalancer.yml)
tests/restart/probe.sh "https://$vip:$port/readyz"
```

The other day-2 commands (upgrade, add-node, remove-node, reset) are listed by `make help`.
For a second cluster of this kind, pick a new name, e.g. `make new-cluster CLUSTER=ha-cluster-dc2 FROM=ha-cluster`, then edit `inventories/ha-cluster-dc2/`.

## 13. Platform: MetalLB

MetalLB gives a `LoadBalancer` Service an IP from `ingress_lb_range` and answers ARP for it from one worker (L2 mode).
The API gateway will use it later. It is installed from the platform folder `k8s-gitops/` next to `k8s-cluster/`, not by Kubespray.
That folder has one Helm chart per component and `make` as its only entrypoint (`make help` there).
`make` uses the Helm and kubectl from step 4 and the kubeconfig from step 10.

### 13.1 Go to the platform folder

It is part of this repository (step 1 cloned it). It finds Helm and kubectl in `../k8s-cluster/.cache/bin`.

```bash
cd ~/kubespray-k8s-ha-cluster-automation/k8s-gitops
export KUBECONFIG=~/.kube/ha-cluster.conf      # for the kubectl checks below (make uses this file anyway)
make help                                          # Clusters: ha-cluster, single-cluster; Components: metallb metallb-config apisix apisix-gateway
grep -h '^ingress' clusters/ha-cluster/metallb-config.yaml \
  ../k8s-cluster/inventories/ha-cluster/group_vars/all/ingress-lb.yml
# ingressLbRange: 10.0.0.200-10.0.0.220
# ingress_lb_range: 10.0.0.200-10.0.0.220   (the same range on both lines; if not, fix the platform file)
```

### 13.2 Deploy the two components in order

Each `make deploy` installs or upgrades one Helm release and waits until it is ready. If that fails, a first install is removed and an upgrade is rolled back.
It is safe to re-run. Every run ends with `STATUS: deployed`.

MetalLB (controller and speakers, on workers only):

```bash
make deploy CLUSTER=ha-cluster COMPONENT=metallb
kubectl -n metallb-system get pods -o wide
# metallb-controller-...   1/1   Running   ...   k8s-wk0x
# metallb-speaker-...      1/1   Running   ...   k8s-wk0x   (3 speakers: one on each of k8s-wk01..03)
```

The address pool and its L2 announcement.
The first run may print `API server does not accept metallb-config yet (try 1/30 ...)` a few times.
This is expected: it waits for MetalLB's webhook, which starts shortly after its pod.

```bash
make deploy CLUSTER=ha-cluster COMPONENT=metallb-config
kubectl -n metallb-system get ipaddresspools
# NAME      AUTO ASSIGN   AVOID BUGGY IPS   ADDRESSES
# ingress   false         false             ["10.0.0.200-10.0.0.220"]
kubectl -n metallb-system get l2advertisements -o wide    # -o wide: the NODE SELECTORS column is hidden without it
# NAME      IPADDRESSPOOLS   IPADDRESSPOOL SELECTORS   INTERFACES   NODE SELECTORS
# ingress   ["ingress"]                                             [{"matchExpressions":[{"key":"node-role.kubernetes.io/control-plane","operator":"DoesNotExist"}]}]
```

`make deploy-all CLUSTER=ha-cluster` deploys every component in `components.txt` order: these two, then APISIX (step 14), which needs `make secrets` first. `make status CLUSTER=ha-cluster` lists the releases and their pods.

### 13.3 Verify

MetalLB pods run only on workers (no control-plane name in the NODE column):

```bash
kubectl get nodes -l node-role.kubernetes.io/control-plane -o name
# node/k8s-cp01
# node/k8s-cp02
# node/k8s-cp03
kubectl -n metallb-system get pods -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName
# every NODE is a worker (k8s-wk01..03), never k8s-cp01..03 (they hold the API VIP)
```

A test web server behind a `LoadBalancer` Service that asks for the `ingress` pool. It is only for this check: 13.4 deletes it.
The pool hands out an address only when a Service asks for it with the annotation below.
The image is the one `make test` uses (`cluster_test_image_web`); use your mirror if the nodes have no internet.

```bash
kubectl create namespace metallb-test
kubectl -n metallb-test create deployment web --image=nginx:alpine --port=80
kubectl -n metallb-test apply -f - <<'EOF'
apiVersion: v1
kind: Service
metadata:
  name: web
  annotations:
    metallb.io/address-pool: ingress
spec:
  type: LoadBalancer
  selector:
    app: web
  ports:
    - port: 80
      targetPort: 80
EOF
kubectl -n metallb-test rollout status deployment/web --timeout=180s
kubectl -n metallb-test get service web
# web   LoadBalancer   10.x.x.x     10.0.0.200       80:3xxxx/TCP   (EXTERNAL-IP from the range, not <pending>)
```

curl from the Ansible VM to that IP:

```bash
ip=$(kubectl -n metallb-test get service web -o jsonpath='{.status.loadBalancer.ingress[0].ip}'); echo "$ip"
curl -s -o /dev/null -w '%{http_code}\n' "http://$ip/"
# 200
```

Which node announces it (answers ARP for the IP); it must be a worker:

```bash
kubectl -n metallb-system get servicel2statuses
# NAME      ALLOCATED NODE   SERVICE NAME   SERVICE NAMESPACE
# l2-...    k8s-wk0x     web            metallb-test
kubectl -n metallb-test get events --field-selector reason=nodeAssigned
# ... announcing from node "k8s-wk0x" with protocol "layer2"
```

### 13.4 Delete the test Service

```bash
kubectl delete namespace metallb-test
# namespace "metallb-test" deleted
kubectl -n metallb-system get servicel2statuses
# No resources found in metallb-system namespace.
```

## 14. Platform: APISIX

APISIX is the API gateway: traffic from outside reaches the apps only through it, on the fixed IP `10.0.0.200` (MetalLB).
It runs without etcd; its ingress controller turns `HTTPRoute`s into APISIX routes. HTTP only for now.
Three APISIX pods (one per worker) and two ingress controllers (one active, one standby).

### 14.1 Create the Secret

The Admin API keys: random, only in the cluster, never in git. Safe to re-run: it never overwrites them.

```bash
cd ~/kubespray-k8s-ha-cluster-automation/k8s-gitops
export KUBECONFIG=~/.kube/ha-cluster.conf
make secrets CLUSTER=ha-cluster
# Secret apisix/apisix-admin-credentials created (keys: admin viewer, random values)   (next runs: ... unchanged)
```

### 14.2 Deploy

```bash
make deploy CLUSTER=ha-cluster COMPONENT=apisix
make deploy CLUSTER=ha-cluster COMPONENT=apisix-gateway
kubectl -n apisix get pods -o wide
# apisix-...                      1/1   Running   ...   k8s-wk01   (one on each of k8s-wk01..03)
# apisix-ingress-controller-...   2/2   Running   ...   k8s-wk0x   (two, on different workers)
```

After a change in `k8s-gitops` (e.g. `git pull`), run the same `make deploy` again: it upgrades the release.

### 14.3 Verify

```bash
kubectl -n apisix get service apisix-gateway apisix-admin
# apisix-gateway   LoadBalancer   ...   10.0.0.200       80:3xxxx/TCP
# apisix-admin     ClusterIP      ...   <none>           9180/TCP      (Admin API: inside the cluster only)
kubectl -n apisix get gateway apisix
# NAME     CLASS    ADDRESS          PROGRAMMED
# apisix   apisix   10.0.0.200       True
kubectl get gatewayclass,ingressclass apisix
# gatewayclass.../apisix   apisix.apache.org/apisix-ingress-controller   True
# ingressclass.../apisix   apisix.apache.org/apisix-ingress-controller   GatewayProxy.apisix.apache.org/apisix-config
kubectl get crd -o name | grep -c gateway.networking.k8s.io
# 10      (Gateway API CRDs, installed by the apisix release; kept if it is uninstalled)
curl -s -o /dev/null -w '%{http_code}\n' http://10.0.0.200/
# 404      (APISIX answers; no route yet)
```

### 14.4 Test app

The app `apps/nginx` (stock nginx, `nginxinc/nginx-unprivileged`; use your mirror if the nodes have no internet) shows
the nginx welcome page at `/api/nginx/v2`. It is also the worked example of k8s-gitops `README.md` "Add an app".
Its Service is ClusterIP (no NodePort): the only way in is APISIX.

```bash
cd ~/kubespray-k8s-ha-cluster-automation/k8s-gitops
make deploy CLUSTER=ha-cluster COMPONENT=nginx
kubectl -n web get pods,svc,httproute
# pod/nginx-...   1/1 Running      service/nginx   ClusterIP      httproute.../nginx
curl -s http://10.0.0.200/api/nginx/v2 | grep title
# <title>Welcome to nginx!</title>
curl -s -o /dev/null -w '%{http_code}\n' http://10.0.0.200/api/nginx/v3
# 404      (APISIX answers; no such route)
```

In a browser on a machine that can reach `10.0.0.0/24`, open `http://10.0.0.200/api/nginx/v2`. F12 → Network → response headers shows `Server: APISIX/3.21.0`.

### 14.5 Failure tests

Check that the apps stay reachable while parts of the cluster fail.
In a **second terminal**, keep a request running every 0.5 s (`200` = OK, `000` = failed):

```bash
cd ~/kubespray-k8s-ha-cluster-automation/k8s-cluster
tests/restart/probe.sh http://10.0.0.200/api/nginx/v2
# 12:00:00.123  200:<!DOCTYPE html>...
```

In the first terminal, run one test at a time; wait until the probe shows `200` again before the next.

```bash
# The worker that holds the IP
node=$(kubectl -n metallb-system get servicel2statuses -o jsonpath='{.items[?(@.status.serviceName=="apisix-gateway")].status.node}'); echo "$node"
# 1. Delete the APISIX pod on that worker
kubectl -n apisix delete pod -l app.kubernetes.io/name=apisix --field-selector spec.nodeName="$node"
# 2. Restart Cilium on every node
kubectl -n kube-system rollout restart ds/cilium
kubectl -n kube-system rollout status ds/cilium --timeout=600s
# 3. Drain that worker, then bring it back
kubectl drain "$node" --ignore-daemonsets --delete-emptydir-data --timeout=300s
kubectl uncordon "$node"
```

| Test | Expected in the probe |
|---|---|
| 1. Delete the APISIX pod | no `000`, or a few seconds while the IP moves to another worker |
| 2. Restart Cilium | no `000` |
| 3. Drain the worker | no `000`, or a few seconds while the IP moves to another worker |

Stop the probe with Ctrl+C.

### 14.6 Remove APISIX

```bash
cd ~/kubespray-k8s-ha-cluster-automation/k8s-gitops
helm uninstall nginx --namespace web --wait --ignore-not-found 2>/dev/null; kubectl delete namespace web --ignore-not-found
helm uninstall apisix-gateway apisix --namespace apisix --wait
kubectl delete namespace apisix          # also deletes the admin Secret
```

Kept: the APISIX and Gateway API CRDs (deleting a CRD deletes all its objects), and MetalLB.
