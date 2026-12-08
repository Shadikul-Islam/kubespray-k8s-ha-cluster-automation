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
| 10 | Test the cluster | `make test` | yes | yes |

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
| `group_vars/all/ansible-vm.yml` | Optional: where the kubeconfig and etcd backups go, how many backups to keep, off-host backup copy |
| `group_vars/all/cluster-test.yml` | Optional: test images (set your registry mirror if the nodes have no internet), namespace, timeouts |

Every value lives in these files. A `make` command takes only `CLUSTER=` (plus `NODE=` for add-node and remove-node).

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
make bootstrap CLUSTER=single-cluster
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

## 9. Get the kubeconfig

This writes the kubeconfig to `kubeconfig_dest` (default `~/.kube/single-cluster.conf`; mode 0600, server `https://<master-ip>:6443`) and records the versions on the nodes.

```bash
make kubeconfig CLUSTER=single-cluster
export KUBECONFIG=~/.kube/single-cluster.conf
kubectl get nodes -o wide
```

Steps 6–9 in one command: `make cluster CLUSTER=single-cluster`.

## 10. Test the cluster

Runs acceptance tests (nodes, DNS, pod network, services, certificates and more) in a temporary namespace.
Every test reports PASS, FAIL, WARN or SKIP, and the report goes to `logs/`.

```bash
make test CLUSTER=single-cluster
make backup CLUSTER=single-cluster         # first etcd snapshot -> etcd_backup_local_dir (default ~/k8s-backups/single-cluster/)
```

The other day-2 commands (upgrade, add-node, remove-node, reset) are listed by `make help`.
For a second cluster of this kind, pick a new name, e.g. `make new-cluster CLUSTER=single-cluster-dc2 FROM=single-cluster`, then edit `inventories/single-cluster-dc2/`.
