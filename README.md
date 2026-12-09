# kubespray-k8s-ha-cluster-automation

Production-grade Kubernetes on Oracle Linux 9 with [Kubespray](https://github.com/kubernetes-sigs/kubespray): single-master and HA multi-master clusters, an HA API endpoint (HAProxy + keepalived VIP), Cilium networking, and day-2 operations (upgrade, etcd backup, add/remove node, cluster tests), all driven by one `Makefile` from an Ansible VM. A Hyper-V lab creates Oracle Linux 9 VMs on Windows for rehearsing all of it.

| Folder | What it holds |
|---|---|
| [k8s-cluster/](k8s-cluster/) | Ansible inventories, roles, playbooks and the `Makefile` that build and operate the clusters |
| [k8s-gitops/](k8s-gitops/) | What runs inside the clusters (MetalLB, the APISIX API gateway): one Helm chart per component and a `Makefile`; Argo CD will read it later |
| [hyperv-lab/](hyperv-lab/) | PowerShell and bash scripts that create and destroy the Oracle Linux 9 test VMs on Windows Hyper-V |

## Where to start

- **Real servers:** [k8s-cluster/setup-single-master.md](k8s-cluster/setup-single-master.md) or [k8s-cluster/setup-multi-master.md](k8s-cluster/setup-multi-master.md).
- **Lab VMs:** [hyperv-lab/README.md](hyperv-lab/README.md) first; it creates the VMs and points the `k8s-cluster` inventory at them, then hands over to the setup guides.
