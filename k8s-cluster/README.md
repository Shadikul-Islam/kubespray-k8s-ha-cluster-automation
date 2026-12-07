# k8s-ha-cluster

Builds and operates Kubernetes clusters on Oracle Linux 9 with [Kubespray](https://github.com/kubernetes-sigs/kubespray).
It covers single-master clusters and multi-master clusters with an HA API endpoint.
One `Makefile` is the only entrypoint, and every cluster is one Ansible inventory.

| | |
|---|---|
| Kubespray / Kubernetes | v2.32.0 / 1.36.4, pinned per cluster in `group_vars/all/versions.yml` |
| Network plugin | Cilium |
| etcd | stacked on the control-plane nodes, managed by kubeadm |
| API endpoint (multi master) | HAProxy `:8443` → apiserver `:6443` (health check: `/readyz`); keepalived with unicast VRRP holds the VIP |
| Node OS policy | firewalld disabled, SELinux permissive (both tested); `managed` / `enforcing` are opt-in and untested |

## Setup

- [setup-single-master.md](setup-single-master.md): 1 control plane + workers, no load balancer
- [setup-multi-master.md](setup-multi-master.md): 3 control planes behind a VIP, + workers

To run the day-2 commands (`backup`, `upgrade`, `add-node`, `remove-node`, `reset`), see `make help`.
Test VMs on Windows Hyper-V: sibling repo `windows-vm-environment`.

## Layout

```
Makefile                      entrypoint: make help
ansible.cfg                   settings for this repo's playbooks (Kubespray runs with its own ansible.cfg)
inventories/
  single-cluster/             1 control plane + workers
  ha-cluster/                 3 control planes behind the VIP + workers
    hosts.yml                 nodes and groups: kube_control_plane, etcd, kube_node, k8s_cluster, lb
    group_vars/all/           versions, connection, OS policy, load balancer, Ansible VM paths, test settings
    group_vars/k8s_cluster/   Kubespray cluster variables
playbooks/                    bootstrap-sudo, preflight, prepare, loadbalancer, post-install, etcd-backup
roles/                        one job each; inputs documented in meta/argument_specs.yml
scripts/                      bootstrap-ansible-vm.sh (make bootstrap), cluster-test.sh (make test)
tests/restart/                availability probe + workload for upgrade/failover drills
molecule/                     role tests in Oracle Linux 9 containers (CI)
.cache/                       git-ignored: Kubespray checkout, venv and kubectl for each pinned version
logs/                         git-ignored: one Ansible log per make target and run
```

## Design rules

- **The inventory is the single source of truth.**
  The topology (1 control plane = single, 3+ = HA), the versions and every value live in the cluster's inventory.
  Nothing is generated.
- **Pinned and verified toolchain.**
  `make bootstrap` checks out the exact Kubespray tag with its own pinned Python requirements.
  It also installs a sha256-verified kubectl, one per version, so clusters on different versions coexist.
- **Fail before changing anything.**
  `make preflight` is read-only and checks the inventory first:
  - the Kubespray tag supports the chosen `kube_version`
  - odd control-plane/etcd count
  - no CIDR overlaps
  - VIP free and on the right subnet

  It then checks the nodes: OS, resources, clock, registry access, and unique machine-id/product_uuid/MAC.
- **Kubespray stays upstream.**
  Nothing is forked or patched. This repo adds only what Kubespray does not manage: OS policy, the external API load balancer, kubeconfig export, etcd backups and tests.
- **Safe day-2 operations.**
  - `upgrade` gates on version skew, tests the cluster and takes an etcd backup before it upgrades the nodes one at a time.
  - Destructive targets ask you to type the cluster name.
- **Quality gates.**
  `make lint` and CI run yamllint `--strict`, ansible-lint (production profile), shellcheck and a syntax-check of every playbook.
  CI also runs Molecule for the load balancer and OS roles.

## Status

| Verified on the Ansible VM | Not yet run |
|---|---|
| Lint, shellcheck, syntax-check of every playbook: clean | `make cluster` / `upgrade` / `add-node` / `remove-node` on real nodes with this layout |
| Preflight inventory checks: both inventories pass, 11 broken copies fail with the right message | Molecule scenarios (need Docker; run in CI) |
| HAProxy / keepalived configs rendered from `ha-cluster` pass `haproxy -c` / `keepalived -t` | firewalld `managed`, SELinux `enforcing`, outbound proxy |
| `make bootstrap`: Kubespray tag check, kubectl checksum, idempotent re-run | |
