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
| 11 | Test the cluster | `make test` | yes | yes |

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
```

Kubespray tags, and the Kubernetes versions a tag supports:

```bash
git ls-remote --tags --refs https://github.com/kubernetes-sigs/kubespray 'v2.*' | sed 's#.*refs/tags/##' | sort -V | tail -5
curl -fsSL https://raw.githubusercontent.com/kubernetes-sigs/kubespray/v2.32.0/roles/kubespray_defaults/vars/main/checksums.yml \
  | sed -n '/^kubelet_checksums:/,/^[a-z]/{/^  amd64:/,/^  [a-z]/p}' | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | sort -V | tr '\n' ' '
```

## 4. Set up Kubespray on the Ansible VM

Installs any missing OS packages, then checks out the Kubespray tag into `.cache/` with its own Python venv (pinned Ansible).
It also installs kubectl for `kube_version`, verified by sha256.

**Required.** Every later `make` command needs it. Without it they stop with `Kubespray v2.32.0 is not set up`.
Run it again whenever you change `versions.yml`.
It asks for your sudo password once, then takes a few minutes; the last line must be `Ansible VM ready for Kubespray ... / Kubernetes ...`.

```bash
make bootstrap CLUSTER=ha-cluster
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

## 11. Test the cluster

Runs acceptance tests in a temporary namespace: nodes, etcd quorum, HAProxy/keepalived/VIP, Cilium, DNS, pod network, services, certificates and more.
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
