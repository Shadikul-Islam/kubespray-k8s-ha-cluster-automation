# Setup: single master

One control-plane node (with etcd) and one or more workers. There is no load balancer: the API is `https://<master-ip>:6443`.
Do the steps in order. Each step needs the ones before it.

**You need:**
- **An Ansible VM:** the machine you run `make` and Ansible from. It is not a cluster node. Ubuntu 22.04/24.04 (WSL works) or EL9, with internet access.
- **The cluster nodes:** fresh Oracle Linux 9 machines, reachable over SSH from the Ansible VM.
  - Sizes checked by `make preflight`: control plane 4+ vCPU / 8 GB RAM, worker 2+ vCPU / 4 GB RAM, 20+ GB free for `/var`.
  - Each node also needs a user with sudo (the password is fine for now).

## Steps at a glance

Every `make` command takes `CLUSTER=single-cluster`. Run the steps top to bottom; do not skip a "required" one.

| Step | What | Command | Real servers | Lab VMs ([../hyperv-lab/](../hyperv-lab/README.md)) |
|---|---|---|---|---|
| 1 | Get the repo, install `git` + `make` | `sudo apt-get install -y git make` | yes | only the install line (repo is there) |
| 2 | Fill in the inventory | edit `inventories/single-cluster/` | yes | **skip**: done by ../hyperv-lab/README.md 5.1 |
| 3 | Check the versions | `versions.yml` | yes | yes (nothing to change) |
| 4 | Set up Kubespray on the Ansible VM | `make bootstrap` | **yes, required** | **yes, required** |
| 5 | SSH key + passwordless sudo on the nodes | `make bootstrap-sudo` | yes | **skip**: the VMs have both |
| 6 | Preflight (read-only) | `make preflight` | yes | yes |
| 7 | Prepare the OS | `make prepare` | yes | yes |
| 8 | Install Kubernetes | `make kubespray` | yes | yes |
| 9 | Get the kubeconfig | `make kubeconfig` | yes | yes |
| 10 | Verify kube-proxy replacement | `kubectl exec ... cilium-dbg status` | yes | yes |
| 11 | Test the cluster | `make test` | yes | yes |
| 12 | Platform: MetalLB | `make deploy` in `k8s-gitops/` | yes | yes |
| 13 | Platform: APISIX | `make secrets`, `make deploy` in `k8s-gitops/` | yes | yes |

## 1. Get the repository (Ansible VM)

Install `make` first: `make bootstrap` (step 4) installs everything else, but it needs `make` itself.

```bash
sudo apt-get install -y git make        # EL9: sudo dnf install -y git make
git clone https://github.com/Shadikul-Islam/kubespray-k8s-ha-cluster-automation.git ~/kubespray-k8s-ha-cluster-automation
cd ~/kubespray-k8s-ha-cluster-automation/k8s-cluster
```

## 2. Fill in the inventory

Edit `inventories/single-cluster/`:

| File | Set |
|---|---|
| `hosts.yml` | Node names (they become the hostnames) and IPs: 1 host in `kube_control_plane` and `etcd`, workers in `kube_node`. Leave `lb` empty. |
| `group_vars/all/connection.yml` | `ansible_user` (the sudo user on the nodes) and the SSH key path (default `~/.ssh/k8s_cluster`) |
| `group_vars/all/os.yml` | NTP servers; proxy if the nodes have no direct internet |
| `group_vars/k8s_cluster/k8s-cluster.yml` | Pod and service CIDRs: they must not overlap your node network |
| `group_vars/k8s_cluster/k8s-net-cilium.yml` | Nothing to change: `cilium_kube_proxy_replacement: true` + `kube_proxy_remove: true` (Cilium replaces kube-proxy), `cilium_l2announcements: false` (MetalLB announces LoadBalancer IPs), `cilium_enable_hubble: true` (`hubble observe`), `cilium_enable_hubble_ui: false` |
| `group_vars/all/ingress-lb.yml` | `ingress_lb_range` (`first-last`): free IPs for LoadBalancer Services (MetalLB), on the nodes' subnet, outside DHCP. Ask the network team. Lab: `192.168.50.200-192.168.50.220` |
| `group_vars/all/ansible-vm.yml` | Optional: where the kubeconfig and etcd backups go, how many backups to keep, off-host backup copy |
| `group_vars/all/cluster-test.yml` | Optional: test images (set your registry mirror if the nodes have no internet), namespace, timeouts |

Every value lives in these files. A `make` command takes only `CLUSTER=` (plus `NODE=` for add-node and remove-node).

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
make bootstrap CLUSTER=single-cluster
helm version --short                       # v4.3.3+g...
helm diff version                          # 3.15.16
```

## 5. Give Ansible SSH-key login and passwordless sudo on the nodes

Create the key named in `connection.yml`. The playbook installs its `.pub` and a sudoers entry on every node.
It asks for the SSH password and then the sudo password (the same password, unless your nodes differ).

```bash
ssh-keygen -t ed25519 -f ~/.ssh/k8s_cluster -N ""
make bootstrap-sudo CLUSTER=single-cluster
make ping CLUSTER=single-cluster           # every node: SUCCESS
```

**If it fails with `Permission denied (publickey,...)`:** the nodes accept only SSH keys (password login is off), and the key in `connection.yml` is not on them.
`bootstrap-sudo` cannot help, because it logs in with the password. This happens on lab VMs (they trust `~/.ssh/k8s_lab`), or after `ssh-keygen` overwrote `~/.ssh/k8s_cluster`.
Copy the new public key over with a key the nodes already accept, then check:

```bash
OLD_KEY=~/.ssh/k8s_lab          # a key the nodes already accept (lab VMs: k8s_lab)
for ip in $(sed -n 's/^ *ansible_host: *//p' inventories/single-cluster/hosts.yml); do
  ssh -i "$OLD_KEY" -o IdentitiesOnly=yes k8sadmin@"$ip" \
    'umask 077; mkdir -p ~/.ssh; cat >> ~/.ssh/authorized_keys' < ~/.ssh/k8s_cluster.pub
done
make ping CLUSTER=single-cluster           # every node: SUCCESS
```

If sudo is already passwordless on the nodes (lab VMs), `make ping` passing is enough: skip `bootstrap-sudo`.
If `make ping` fails only on sudo (`Missing sudo password`), the nodes still need the sudoers entry: run `make bootstrap-sudo CLUSTER=single-cluster`.

Check the fix at any time (safe to re-run, changes nothing); every node must show `SUCCESS`:

```bash
make ping CLUSTER=single-cluster
```

Do not run the `ssh-keygen` line of this step again after the fix: it overwrites `~/.ssh/k8s_cluster` and the nodes reject it again.

## 6. Preflight (read-only)

Checks the inventory and every node, and changes nothing. Fix what it reports, then re-run it until it passes.
It also checks `ingress_lb_range`: inside the nodes' subnet, and no node IP, pod or service address in it.

```bash
cd ~/kubespray-k8s-ha-cluster-automation/k8s-cluster
make preflight CLUSTER=single-cluster
```

## 7. Prepare the OS

Applies the firewalld policy and the journald limits: the OS settings Kubespray does not manage.

```bash
make prepare CLUSTER=single-cluster
```

## 8. Install Kubernetes

Runs Kubespray `cluster.yml` (20–40 min).
Keep the terminal window open and the laptop awake until it finishes. The log is in `logs/`.
If the window closes or the run stops, just run the same command again: Kubespray continues safely.

```bash
make kubespray CLUSTER=single-cluster
```

**Cluster already built with kube-proxy?** (built before `k8s-net-cilium.yml` existed: step 10 shows a `kube-proxy` DaemonSet.)
kube-proxy replacement cannot be switched on in place. Rebuild the cluster: this deletes everything in it, so back up what you need first.

```bash
make reset CLUSTER=single-cluster          # asks you to type the cluster name
make cluster CLUSTER=single-cluster        # steps 6-9 again
```

## 9. Get the kubeconfig

This writes the kubeconfig to `kubeconfig_dest` (default `~/.kube/single-cluster.conf`; mode 0600, server `https://<master-ip>:6443`) and records the versions on the nodes.

```bash
make kubeconfig CLUSTER=single-cluster
export KUBECONFIG=~/.kube/single-cluster.conf
kubectl get nodes -o wide
```

Steps 6–9 in one command: `make cluster CLUSTER=single-cluster`.

## 10. Verify kube-proxy replacement

Cilium handles Services itself, and there is no kube-proxy.

```bash
kubectl -n kube-system exec ds/cilium -c cilium-agent -- cilium-dbg status | grep KubeProxyReplacement
# KubeProxyReplacement:    True   [eth0 ...]
kubectl -n kube-system get daemonset kube-proxy
# Error from server (NotFound): daemonsets.apps "kube-proxy" not found
kubectl -n kube-system exec ds/cilium -c cilium-agent -- hubble observe --last 5
# 5 flow lines (Hubble works)
```

`make test` (step 11) checks the first two on every node, in test 7.

## 11. Test the cluster

Runs acceptance tests (nodes, Cilium and kube-proxy replacement, DNS, pod network, services, certificates and more) in a temporary namespace.
Every test reports PASS, FAIL, WARN or SKIP, and the report goes to `logs/`.

```bash
make test CLUSTER=single-cluster
make backup CLUSTER=single-cluster         # first etcd snapshot -> etcd_backup_local_dir (default ~/k8s-backups/single-cluster/)
```

The other day-2 commands (upgrade, add-node, remove-node, reset) are listed by `make help`.
For a second cluster of this kind, pick a new name, e.g. `make new-cluster CLUSTER=single-cluster-dc2 FROM=single-cluster`, then edit `inventories/single-cluster-dc2/`.

## 12. Platform: MetalLB

MetalLB gives a `LoadBalancer` Service an IP from `ingress_lb_range` and answers ARP for it from one worker (L2 mode).
The API gateway will use it later. It is installed from the platform folder `k8s-gitops/` next to `k8s-cluster/`, not by Kubespray.
That folder has one Helm chart per component and `make` as its only entrypoint (`make help` there).
`make` uses the Helm and kubectl from step 4 and the kubeconfig from step 9.

### 12.1 Go to the platform folder

It is part of this repository (step 1 cloned it). It finds Helm and kubectl in `../k8s-cluster/.cache/bin`.

```bash
cd ~/kubespray-k8s-ha-cluster-automation/k8s-gitops
export KUBECONFIG=~/.kube/single-cluster.conf      # for the kubectl checks below (make uses this file anyway)
make help                                          # Clusters: ha-cluster, single-cluster; Components: metallb metallb-config apisix apisix-gateway
grep -h '^ingress' clusters/single-cluster/metallb-config.yaml \
  ../k8s-cluster/inventories/single-cluster/group_vars/all/ingress-lb.yml
# ingressLbRange: 192.168.50.200-192.168.50.220
# ingress_lb_range: 192.168.50.200-192.168.50.220   (the same range on both lines; if not, fix the platform file)
```

### 12.2 Deploy the two components in order

Each `make deploy` installs or upgrades one Helm release and waits until it is ready. If that fails, a first install is removed and an upgrade is rolled back.
It is safe to re-run. Every run ends with `STATUS: deployed`.

MetalLB (controller and speakers, on workers only):

```bash
make deploy CLUSTER=single-cluster COMPONENT=metallb
kubectl -n metallb-system get pods -o wide
# metallb-controller-...   1/1   Running   ...   k8s-lab-wk01
# metallb-speaker-...      1/1   Running   ...   k8s-lab-wk01      (one speaker per worker)
```

The address pool and its L2 announcement.
The first run may print `API server does not accept metallb-config yet (try 1/30 ...)` a few times.
This is expected: it waits for MetalLB's webhook, which starts shortly after its pod.

```bash
make deploy CLUSTER=single-cluster COMPONENT=metallb-config
kubectl -n metallb-system get ipaddresspools
# NAME      AUTO ASSIGN   AVOID BUGGY IPS   ADDRESSES
# ingress   false         false             ["192.168.50.200-192.168.50.220"]
kubectl -n metallb-system get l2advertisements -o wide    # -o wide: the NODE SELECTORS column is hidden without it
# NAME      IPADDRESSPOOLS   IPADDRESSPOOL SELECTORS   INTERFACES   NODE SELECTORS
# ingress   ["ingress"]                                             [{"matchExpressions":[{"key":"node-role.kubernetes.io/control-plane","operator":"DoesNotExist"}]}]
```

`make deploy-all CLUSTER=single-cluster` deploys every component in `components.txt` order: these two, then APISIX (step 13), which needs `make secrets` first. `make status CLUSTER=single-cluster` lists the releases and their pods.

### 12.3 Verify

MetalLB pods run only on workers (no control-plane name in the NODE column):

```bash
kubectl get nodes -l node-role.kubernetes.io/control-plane -o name
# node/k8s-lab-cp01
kubectl -n metallb-system get pods -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName
# every NODE is a worker (k8s-lab-wk01), never k8s-lab-cp01
```

A test web server behind a `LoadBalancer` Service that asks for the `ingress` pool. It is only for this check: 12.4 deletes it.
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
# web   LoadBalancer   10.x.x.x     192.168.50.200   80:3xxxx/TCP   (EXTERNAL-IP from the range, not <pending>)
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
# l2-...    k8s-lab-wk01     web            metallb-test
kubectl -n metallb-test get events --field-selector reason=nodeAssigned
# ... announcing from node "k8s-lab-wk01" with protocol "layer2"
```

### 12.4 Delete the test Service

```bash
kubectl delete namespace metallb-test
# namespace "metallb-test" deleted
kubectl -n metallb-system get servicel2statuses
# No resources found in metallb-system namespace.
```

## 13. Platform: APISIX

APISIX is the API gateway: traffic from outside reaches the apps only through it, on the fixed IP `192.168.50.200` (MetalLB).
It runs without etcd; its ingress controller turns `HTTPRoute`s into APISIX routes. HTTP only for now.
One worker = one APISIX pod: losing that pod or that worker is a short outage (13.5).

### 13.1 Create the Secret

The Admin API keys: random, only in the cluster, never in git. Safe to re-run: it never overwrites them.

```bash
cd ~/kubespray-k8s-ha-cluster-automation/k8s-gitops
export KUBECONFIG=~/.kube/single-cluster.conf
make secrets CLUSTER=single-cluster
# Secret apisix/apisix-admin-credentials created (keys: admin viewer, random values)   (next runs: ... unchanged)
```

### 13.2 Deploy

```bash
make deploy CLUSTER=single-cluster COMPONENT=apisix
make deploy CLUSTER=single-cluster COMPONENT=apisix-gateway
kubectl -n apisix get pods -o wide
# apisix-...                      1/1   Running   ...   k8s-lab-wk01
# apisix-ingress-controller-...   2/2   Running   ...   k8s-lab-wk01
```

After a change in `k8s-gitops` (e.g. `git pull`), run the same `make deploy` again: it upgrades the release.

### 13.3 Verify

```bash
kubectl -n apisix get service apisix-gateway apisix-admin
# apisix-gateway   LoadBalancer   ...   192.168.50.200   80:3xxxx/TCP
# apisix-admin     ClusterIP      ...   <none>           9180/TCP      (Admin API: inside the cluster only)
kubectl -n apisix get gateway apisix
# NAME     CLASS    ADDRESS          PROGRAMMED
# apisix   apisix   192.168.50.200   True
kubectl get gatewayclass,ingressclass apisix
# gatewayclass.../apisix   apisix.apache.org/apisix-ingress-controller   True
# ingressclass.../apisix   apisix.apache.org/apisix-ingress-controller   GatewayProxy.apisix.apache.org/apisix-config
kubectl get crd -o name | grep -c gateway.networking.k8s.io
# 10      (Gateway API CRDs, installed by the apisix release; kept if it is uninstalled)
curl -s -o /dev/null -w '%{http_code}\n' http://192.168.50.200/
# 404      (APISIX answers; no route yet)
```

### 13.4 Test app

The app `apps/nginx` (stock nginx, `nginxinc/nginx-unprivileged`; use your mirror if the nodes have no internet) shows
the nginx welcome page at `/api/nginx/v2`. It is also the worked example of k8s-gitops `README.md` "Add an app".
Its Service is ClusterIP (no NodePort): the only way in is APISIX.

```bash
cd ~/kubespray-k8s-ha-cluster-automation/k8s-gitops
make deploy CLUSTER=single-cluster COMPONENT=nginx
kubectl -n web get pods,svc,httproute
# pod/nginx-...   1/1 Running      service/nginx   ClusterIP      httproute.../nginx
curl -s http://192.168.50.200/api/nginx/v2 | grep title
# <title>Welcome to nginx!</title>
curl -s -o /dev/null -w '%{http_code}\n' http://192.168.50.200/api/nginx/v3
# 404      (APISIX answers; no such route)
```

In a browser on the Windows host of the lab VMs, open `http://192.168.50.200/api/nginx/v2`. F12 → Network → response headers shows `Server: APISIX/3.21.0`.

### 13.5 Failure tests

Check that the apps stay reachable while parts of the cluster fail.
In a **second terminal**, keep a request running every 0.5 s (`200` = OK, `000` = failed):

```bash
cd ~/kubespray-k8s-ha-cluster-automation/k8s-cluster
tests/restart/probe.sh http://192.168.50.200/api/nginx/v2
# 12:00:00.123  200:<!DOCTYPE html>...
```

In the first terminal, run one test at a time; wait until the probe shows `200` again before the next.

```bash
# 1. Delete the APISIX pod
kubectl -n apisix delete pod -l app.kubernetes.io/name=apisix
# 2. Restart Cilium on every node
kubectl -n kube-system rollout restart ds/cilium
kubectl -n kube-system rollout status ds/cilium --timeout=600s
# 3. Reboot the worker (ansible_host in hosts.yml)
ssh -i ~/.ssh/k8s_cluster k8sadmin@192.168.50.21 sudo systemctl reboot
```

| Test | Expected in the probe |
|---|---|
| 1. Delete the APISIX pod | `000` for about 15 s, then `200` (one pod; measured 14 s) |
| 2. Restart Cilium | no `000` |
| 3. Reboot the worker | `000`/`502` for about 5 minutes, then `200` (outage: the only worker; measured 5.5 min) |

Stop the probe with Ctrl+C.

### 13.6 Remove APISIX

```bash
cd ~/kubespray-k8s-ha-cluster-automation/k8s-gitops
helm uninstall nginx --namespace web --wait --ignore-not-found 2>/dev/null; kubectl delete namespace web --ignore-not-found
helm uninstall apisix-gateway apisix --namespace apisix --wait
kubectl delete namespace apisix          # also deletes the admin Secret
```

Kept: the APISIX and Gateway API CRDs (deleting a CRD deletes all its objects), and MetalLB.
