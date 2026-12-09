# k8s-cluster

Builds and operates Kubernetes clusters on Oracle Linux 9 with [Kubespray](https://github.com/kubernetes-sigs/kubespray).
It covers single-master clusters and multi-master clusters with an HA API endpoint.
One `Makefile` is the only entrypoint, and every cluster is one Ansible inventory.

| | |
|---|---|
| Kubespray / Kubernetes | v2.32.0 / 1.36.4, pinned per cluster in `group_vars/all/versions.yml` |
| Network plugin | Cilium with kube-proxy replacement (no kube-proxy); Hubble on, UI off |
| etcd | stacked on the control-plane nodes, managed by kubeadm |
| API endpoint (multi master) | HAProxy `:8443` → apiserver `:6443` (health check: `/readyz`); keepalived with unicast VRRP holds the VIP |
| Node OS policy | firewalld disabled, SELinux permissive (both tested); `managed` / `enforcing` are opt-in and untested |

## Setup

- [setup-single-master.md](setup-single-master.md): 1 control plane + workers, no load balancer
- [setup-multi-master.md](setup-multi-master.md): 3 control planes behind a VIP, + workers

To run the day-2 commands (`backup`, `upgrade`, `add-node`, `remove-node`, `reset`), see `make help`.
Test VMs on Windows Hyper-V: [../hyperv-lab/](../hyperv-lab/).

## Layout

```
Makefile                      entrypoint: make help
ansible.cfg                   settings for the playbooks in playbooks/ (Kubespray runs with its own ansible.cfg)
inventories/
  single-cluster/             1 control plane + workers
  ha-cluster/                 3 control planes behind the VIP + workers
    hosts.yml                 nodes and groups: kube_control_plane, etcd, kube_node, k8s_cluster, lb
    group_vars/all/           versions, connection, OS policy, load balancer, MetalLB IP range, Ansible VM paths, test settings
    group_vars/k8s_cluster/   Kubespray cluster and Cilium variables
playbooks/                    bootstrap-sudo, preflight, prepare, loadbalancer, post-install, etcd-backup
roles/                        one job each; inputs documented in meta/argument_specs.yml
scripts/                      bootstrap-ansible-vm.sh (make bootstrap), cluster-test.sh (make test)
tests/restart/                availability probe + workload for upgrade/failover drills
molecule/                     role tests in Oracle Linux 9 containers (CI)
.cache/                       git-ignored: Kubespray checkout, venv, kubectl and helm for each pinned version
logs/                         git-ignored: one Ansible log per make target and run
```

## Design rules

- **The inventory is the single source of truth.**
  The topology (1 control plane = single, 3+ = HA), the versions and every value live in the cluster's inventory.
  Nothing is generated.
- **Pinned and verified toolchain.**
  `make bootstrap` checks out the exact Kubespray tag with its own pinned Python requirements.
  It also installs a sha256-verified kubectl, one per version, so clusters on different versions coexist,
  and a sha256-verified Helm with the helm-diff plugin for the platform repo (Ansible VM only, never on the nodes).
- **Fail before changing anything.**
  `make preflight` is read-only and checks the inventory first:
  - the Kubespray tag supports the chosen `kube_version`
  - odd control-plane/etcd count
  - no CIDR overlaps
  - VIP free and on the right subnet
  - MetalLB range (`ingress_lb_range`) on the nodes' subnet, clear of node IPs, the VIP and the pod/service CIDRs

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
| Preflight `ingress_lb_range` checks: both inventories pass, 9 broken values fail with the right message, unset = skipped | Cilium kube-proxy replacement on the HA topology |
| HAProxy / keepalived configs rendered from `ha-cluster` pass `haproxy -c` / `keepalived -t` | firewalld `managed`, SELinux `enforcing`, outbound proxy |
| `make bootstrap`: Kubespray tag check, kubectl, Helm and helm-diff checksums, idempotent re-run | MetalLB from `../k8s-gitops` (`setup-multi-master.md` "Platform: MetalLB") on `ha-cluster` |
| | APISIX on `ha-cluster` (`setup-multi-master.md` "Platform: APISIX"); its failure tests (14.5) are expectations, not measurements |
| | `scripts/ensure-secrets.sh` against a real API server (tested only with a stand-in kubectl) |
| Kubespray values rendered from both inventories: kube-proxy addon skipped, Cilium `kubeProxyReplacement: true` | |
| Lab `single-cluster` rebuilt with Cilium kube-proxy replacement: preflight (incl. `ingress_lb_range`) passes; no kube-proxy, KubeProxyReplacement True, `hubble observe` works; `make test` 0 FAIL | |
| Platform folder `../k8s-gitops` (MetalLB, APISIX): helm lint/template and kubeconform of every component and of `apps/_template` for both clusters | |
| Lab `single-cluster`, `setup-single-master.md` "Platform: APISIX" 13.1-13.4: `apisix` + `apisix-gateway` deployed (and upgraded), pods on the worker, `apisix-gateway` = `192.168.50.200`, Admin API ClusterIP, Gateway Programmed with ADDRESS `192.168.50.200`, GatewayClass Accepted, IngressClass → GatewayProxy; no route 404; app `apps/nginx` at `/api/nginx/v2` = Welcome to nginx (200) from the Ansible VM and the Windows host, other paths 404 (nginx or APISIX), `Server: APISIX/3.21.0`, app Service ClusterIP only | |
| Lab `single-cluster`, "Platform: APISIX" 13.5 failure tests, probe on an app path (measured with a path-based demo app): delete the APISIX pod = 14 s of `000`; restart Cilium = 0 failed requests (49 of 49 `200`); reboot the only worker = outage of about 5.5 min (`502`/`000`), then `200` again by itself | |
| Lab `single-cluster`, `setup-single-master.md` "Platform: MetalLB": releases deployed (then 3, now 2: the Gateway API CRDs moved into `apisix`), MetalLB pods on the worker only; test Service got `192.168.50.200`, curl from the Ansible VM 200, announced by the worker; `make diff` shows no changes, `make status` works | |
