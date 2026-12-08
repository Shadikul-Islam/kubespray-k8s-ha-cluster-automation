# hyperv-lab

Creates and destroys local **Oracle Linux 9 VMs on Windows Hyper-V** from a golden image, with one command.
cloud-init gives each VM:
- its hostname and a static IP
- a login user with passwordless sudo
- your SSH key

This folder is not concerned with what runs on the VMs. For Kubernetes, see [../k8s-cluster/](../k8s-cluster/).

Where each command runs: **[PS-Admin]** = Windows PowerShell as administrator, **[WSL]** = Ubuntu terminal, **[VM]** = inside a lab VM.

| Topology (`topologies/*.conf`) | VMs | RAM needed (2.5 GB each + 0.5 GB) |
|---|---|---|
| `single` | `k8s-lab-cp01` 192.168.50.11, `k8s-lab-wk01` 192.168.50.21 | 5.5 GB |
| `ha` | `k8s-lab-cp01..03` 192.168.50.11-13 | 8.0 GB |

Both topologies use `192.168.50.11`, so never run them at the same time.

## Layout

```
config/       lab.env.example (network, Windows paths, image, VM size, user), lab.local.env.example (secrets);
              your lab.env / lab.local.env are git-ignored
topologies/   single.conf, ha.conf: one "name role ip [cpu] [mem_gb]" line per VM
scripts/      New-LabVMs.ps1 (Windows entrypoint), lib/lab-config.ps1, lib/load-config.sh (WSL)
seed/         make-seed.sh: cloud-init NoCloud seed ISO per VM (WSL; called by New-LabVMs.ps1)
image/        prepare.sh + seal.sh (golden image build), inventory.sh (read-only report), image.sha256
```

## 1. One-time setup (new laptop or new WSL)

**[PS-Admin]** Enable Hyper-V (reboot afterwards):

```powershell
Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V -All
```

**[WSL]** Install the tools for the seed ISOs, and create the SSH key. This folder must be at `~/kubespray-k8s-ha-cluster-automation/hyperv-lab`.

```bash
sudo apt-get update && sudo apt-get install -y genisoimage openssh-client openssl
[ -f ~/.ssh/k8s_lab ] || ssh-keygen -t ed25519 -f ~/.ssh/k8s_lab -N "" -C wsl-lab
```

The golden image must exist at `LAB_IMAGE_PATH`. It is not in git; to build it, see [section 7](#7-golden-image).

### Windows folders

The lab keeps all its Windows files under `%USERPROFILE%\Documents\HyperV\k8s-ha-cluster`.
Keep that folder out of OneDrive sync. The folder name is historical; keep it, so existing images do not have to move.
`config/lab.env` must point to the same folder, with your real user name, in `LAB_VM_DIR`, `LAB_SEEDS_DIR` and `LAB_IMAGE_PATH`.

| Folder | Content | If deleted |
|---|---|---|
| `golden-image\` | the template every new VM is copied from | VMs cannot be created until the image is rebuilt |
| `base-vm-export\` | exported hand-installed OS, the starting point of the golden image (**the only copy**) | the OS must be installed again by hand from the ISO |
| `seed-isos\` | per-VM cloud-init ISO (hostname, IP, user) | recreated by the script |
| `vms\` | disks and files of the lab VMs | the VMs are lost |
| `image-build\` | temporary, only while rebuilding the image | nothing |

## 2. Config

**[WSL]**

```bash
cd ~/kubespray-k8s-ha-cluster-automation/hyperv-lab
[ -f config/lab.env ] || cp config/lab.env.example config/lab.env
# put your Windows profile folder (C:\Users\<you>) into the three Windows paths
win_home="$(powershell.exe -NoProfile -Command '$env:USERPROFILE' | tr -d '\r')"
sed -i "s#C:\\\\Users\\\\YOUR_USER#${win_home//\\/\\\\}#" config/lab.env
grep -E '^LAB_(VM_DIR|SEEDS_DIR|IMAGE_PATH)=' config/lab.env     # check: C:\Users\<you>\Documents\HyperV\...
nano config/lab.env                                   # optional: network, image + checksum, CPU/RAM, user
[ -f config/lab.local.env ] || cp config/lab.local.env.example config/lab.local.env
nano config/lab.local.env                             # optional: VM_PASSWORD (default 123456; git-ignored)
```

## 3. Create the VMs

Run in **[PS-Admin]**: first 3.1, then **either** 3.2 **or** 3.3.

### 3.1 Prepare (both topologies)

Lists the VMs and the free RAM, then allows the script for this window and sets `$lab` (this folder's path as Windows sees it).
Nothing else may use 192.168.50.11-.13 or .21; stop such VMs with `Stop-VM -Name <name>` (stopping deletes nothing).
RAM needed: 5.5 GB for single, 8 GB for multi master.

```powershell
Get-VM | Select-Object Name, State | Format-Table -AutoSize
"{0:N1} GB free" -f ((Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB)
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
$lab = (wsl.exe bash -c "wslpath -w ~/kubespray-k8s-ha-cluster-automation/hyperv-lab")
```

### 3.2 Single-cluster VMs (single master)

Creates 2 VMs: `k8s-lab-cp01` (192.168.50.11) and `k8s-lab-wk01` (192.168.50.21).

```powershell
& "$lab\scripts\New-LabVMs.ps1" -Topology single
```

### 3.3 Multi-cluster VMs (multi master, HA)

Creates 3 VMs: `k8s-lab-cp01`, `k8s-lab-cp02`, `k8s-lab-cp03` (192.168.50.11-13).

```powershell
& "$lab\scripts\New-LabVMs.ps1" -Topology ha
```

The script does the following:
1. Checks the image checksum, the names and the RAM.
2. Creates the switch and NAT if they are missing.
3. Builds one cloud-init seed per VM.
4. Creates and starts the VMs, and waits for ping.
5. Prints the `ssh` command for each VM and an Ansible hosts block.

## 4. Check the VMs

**[WSL]** Run the block for your topology (about 10 s per VM). Every VM must print its own name, a different machine-id, `SUDO_OK`, `status: done` and `NET_OK`.
If not, see [section 8](#8-troubleshooting).

Single master:

```bash
for ip in 192.168.50.11 192.168.50.21; do
  echo "== $ip"
  ssh -i ~/.ssh/k8s_lab -o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=10 "k8sadmin@$ip" \
    'hostnamectl --static; cat /etc/machine-id; sudo -n true && echo SUDO_OK; cloud-init status
     code=$(curl -s -o /dev/null -m 10 -w "%{http_code}" https://yum.oracle.com/repo/OracleLinux/OL9/baseos/latest/x86_64/repodata/repomd.xml)
     [ "$code" = 200 ] && echo NET_OK || echo "NET_FAIL (HTTP $code): no internet/DNS from this VM"'
done
```

Multi master (HA):

```bash
for ip in 192.168.50.11 192.168.50.12 192.168.50.13; do
  echo "== $ip"
  ssh -i ~/.ssh/k8s_lab -o StrictHostKeyChecking=accept-new -o BatchMode=yes -o ConnectTimeout=10 "k8sadmin@$ip" \
    'hostnamectl --static; cat /etc/machine-id; sudo -n true && echo SUDO_OK; cloud-init status
     code=$(curl -s -o /dev/null -m 10 -w "%{http_code}" https://yum.oracle.com/repo/OracleLinux/OL9/baseos/latest/x86_64/repodata/repomd.xml)
     [ "$code" = 200 ] && echo NET_OK || echo "NET_FAIL (HTTP $code): no internet/DNS from this VM"'
done
```

## 5. Hand the VMs over

Point the `../k8s-cluster/` inventory at these VMs. Run in **[WSL]**: **either** 5.1 **or** 5.2, matching the VMs you created.
The block makes these changes in the inventory:
- `hosts.yml`: the VM names and IPs. Use the VM names, otherwise Kubespray renames the hosts.
- `connection.yml`: the lab key `~/.ssh/k8s_lab`. The user `k8sadmin` is already set there.
- `os.yml`: NTP management off. The VMs sync time with Oracle Linux's default chrony pool.
- New `preflight.yml`: lower minimums, because the lab VMs (2 vCPU, 2.5 GB) are below the production sizes.

Then follow the setup guide in `../k8s-cluster/` ([setup-single-master.md](../k8s-cluster/setup-single-master.md) or [setup-multi-master.md](../k8s-cluster/setup-multi-master.md)). Its **Steps at a glance** table has a "Lab VMs" column.
In short: skip steps 2 and 5 (inventory and `bootstrap-sudo`, already done for the lab), and **do not skip step 4 (`make bootstrap`)**.

### 5.1 Single-cluster inventory (VMs from 3.2)

```bash
cd ~/kubespray-k8s-ha-cluster-automation/k8s-cluster/inventories/single-cluster
cat > hosts.yml <<'EOF'
# Single master on the Hyper-V lab VMs (hyperv-lab, topology single). No load balancer.
all:
  hosts:
    k8s-lab-cp01:
      ansible_host: 192.168.50.11
      ip: 192.168.50.11
      access_ip: 192.168.50.11
    k8s-lab-wk01:
      ansible_host: 192.168.50.21
      ip: 192.168.50.21
      access_ip: 192.168.50.21
  children:
    kube_control_plane:
      hosts:
        k8s-lab-cp01:
    etcd:
      hosts:
        k8s-lab-cp01:
    kube_node:
      hosts:
        k8s-lab-wk01:
    k8s_cluster:
      children:
        kube_control_plane:
        kube_node:
    # Empty on purpose: 1 control-plane node = no HAProxy/keepalived/VIP.
    lb:
EOF
sed -i 's#^ansible_ssh_private_key_file: .*#ansible_ssh_private_key_file: ~/.ssh/k8s_lab#' group_vars/all/connection.yml
sed -i 's/^ntp_enabled: .*/ntp_enabled: false/; s/^ntp_manage_config: .*/ntp_manage_config: false/' group_vars/all/os.yml
cat > group_vars/all/preflight.yml <<'EOF'
# Lab VMs (2 vCPU, 2.5 GB RAM, 25 GB disk) are below the production minimums in roles/preflight/defaults.
preflight_min_cpu_control_plane: 2
preflight_min_memory_mb_control_plane: 2000
preflight_min_memory_mb_worker: 2000
preflight_min_var_free_gb: 10
EOF
grep -h "k8s-lab\|key_file\|ntp_enabled\|preflight_min_memory" hosts.yml group_vars/all/*.yml | sort -u
```

### 5.2 Multi-cluster inventory (VMs from 3.3)

The 3 masters also run workloads (there are no workers). The VIP is `192.168.50.10`.

```bash
cd ~/kubespray-k8s-ha-cluster-automation/k8s-cluster/inventories/ha-cluster
cat > hosts.yml <<'EOF'
# Multi master on the Hyper-V lab VMs (hyperv-lab, topology ha): 3 masters behind HAProxy + keepalived.
# No workers: the masters also run workloads (kube_node = the same 3 hosts).
all:
  hosts:
    k8s-lab-cp01:
      ansible_host: 192.168.50.11
      ip: 192.168.50.11
      access_ip: 192.168.50.11
    k8s-lab-cp02:
      ansible_host: 192.168.50.12
      ip: 192.168.50.12
      access_ip: 192.168.50.12
    k8s-lab-cp03:
      ansible_host: 192.168.50.13
      ip: 192.168.50.13
      access_ip: 192.168.50.13
  children:
    kube_control_plane:
      hosts:
        k8s-lab-cp01:
        k8s-lab-cp02:
        k8s-lab-cp03:
    etcd:
      hosts:
        k8s-lab-cp01:
        k8s-lab-cp02:
        k8s-lab-cp03:
    kube_node:
      hosts:
        k8s-lab-cp01:
        k8s-lab-cp02:
        k8s-lab-cp03:
    k8s_cluster:
      children:
        kube_control_plane:
        kube_node:
    # HAProxy + keepalived run on these hosts. Highest keepalived_priority holds the VIP.
    lb:
      hosts:
        k8s-lab-cp01:
          keepalived_priority: 150
        k8s-lab-cp02:
          keepalived_priority: 100
        k8s-lab-cp03:
          keepalived_priority: 50
EOF
sed -i 's#^ansible_ssh_private_key_file: .*#ansible_ssh_private_key_file: ~/.ssh/k8s_lab#' group_vars/all/connection.yml
sed -i 's/^ntp_enabled: .*/ntp_enabled: false/; s/^ntp_manage_config: .*/ntp_manage_config: false/' group_vars/all/os.yml
sed -i 's/^lb_vip: .*/lb_vip: 192.168.50.10/; s/^lb_vip_prefix: .*/lb_vip_prefix: 24/' group_vars/all/loadbalancer.yml
cat > group_vars/all/preflight.yml <<'EOF'
# Lab VMs (2 vCPU, 2.5 GB RAM, 25 GB disk) are below the production minimums in roles/preflight/defaults.
preflight_min_cpu_control_plane: 2
preflight_min_memory_mb_control_plane: 2000
preflight_min_memory_mb_worker: 2000
preflight_min_var_free_gb: 10
EOF
grep -h "k8s-lab-cp01:\|key_file\|ntp_enabled\|^lb_vip:\|preflight_min_memory" hosts.yml group_vars/all/*.yml | sort -u
```

## 6. Destroy the VMs

This **deletes the VMs together with their disks and seed ISOs**. Everything on them is lost.
Other VMs and the golden image are not touched.
**Destroy before you change node names in `topologies/*.conf`:** the script finds the VMs by the names in that file.

Run in **[PS-Admin]**: first 6.1, then **either** 6.2 **or** 6.3, matching the VMs you have.
With the wrong topology, the script deletes only the VMs whose names match and leaves the rest behind.

### 6.1 Prepare (both topologies)

The script reads `config/lab.env` even to destroy, and that file is git-ignored, so it is gone after a fresh clone.
**[WSL]** creates it again if it is missing (same as section 2; an existing file is left as it is), then shows the two folders the destroy deletes from:

```bash
cd ~/kubespray-k8s-ha-cluster-automation/hyperv-lab
[ -f config/lab.env ] || cp config/lab.env.example config/lab.env
win_home="$(powershell.exe -NoProfile -Command '$env:USERPROFILE' | tr -d '\r')"
sed -i "s#C:\\\\Users\\\\YOUR_USER#${win_home//\\/\\\\}#" config/lab.env
grep -E '^LAB_(VM_DIR|SEEDS_DIR)=' config/lab.env     # check: C:\Users\<you>\Documents\HyperV\k8s-ha-cluster\...
```

Then **[PS-Admin]** lists the VMs (`k8s-lab-wk01` = single; `k8s-lab-cp02`/`cp03` = multi master), allows the script and sets `$lab`.

```powershell
Get-VM | Select-Object Name, State | Format-Table -AutoSize
Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
$lab = (wsl.exe bash -c "wslpath -w ~/kubespray-k8s-ha-cluster-automation/hyperv-lab")
```

### 6.2 Destroy the single-cluster VMs

Deletes `k8s-lab-cp01` and `k8s-lab-wk01`. The script lists them: check the names, then type `yes`.

```powershell
& "$lab\scripts\New-LabVMs.ps1" -Topology single -Destroy
Get-VM | Select-Object Name, State | Format-Table -AutoSize
```

### 6.3 Destroy the multi-cluster VMs

Deletes `k8s-lab-cp01`, `k8s-lab-cp02` and `k8s-lab-cp03`. The script lists them: check the names, then type `yes`.

```powershell
& "$lab\scripts\New-LabVMs.ps1" -Topology ha -Destroy
Get-VM | Select-Object Name, State | Format-Table -AutoSize
```

The consumer of the VMs cleans up whatever it kept about them: inventories, kubeconfig, SSH `known_hosts` entries.

## 7. Golden image

This image is for the laptop lab only; production VMs do not use it.
There is **one universal image**: it holds only what *every* node needs, whatever its role.
Anything role-specific is added later by cloud-init or Ansible, never baked in.

### 7.1 Contents (verified 2026-12-02)

| Item | Value |
|---|---|
| OS / kernel | Oracle Linux Server 9.9, `6.12.0-208.112.5.4.el9uek` (UEK 8) |
| Boot | UEFI (Hyper-V Gen 2), Secure Boot **on**, template `MicrosoftUEFICertificateAuthority` |
| Disk | 25 GB dynamic VHDX (~7.85 GB on disk): `sda1` 600 MB EFI, `sda2` 1 GB `/boot` (xfs), `sda3` LVM: `ol-root` 20.9 GB xfs, `ol-swap` 2.5 GB |
| cloud-init | 24.4-8.0.1.el9_8.1; `99-lab-datasource.cfg` (NoCloud only), `99-lab-network.cfg` (NetworkManager renderer) |
| SELinux | Enforcing (consumers may change it; Kubespray sets permissive) |
| Repos | `ol9_baseos_latest`, `ol9_appstream`, `ol9_UEKR8` |
| Users | `master1` (uid 1000, password **locked**, the OS-install user). cloud-init creates all other users. |
| SSH host keys, machine-id, network profile | **Removed on purpose**: each clone creates its own on first boot, and cloud-init writes the static IP |
| Swap | `ol-swap` exists; consumers turn it off if needed (Kubespray does) |

Not verified yet:
- firewalld state and time sync
- the `overlay` / `br_netfilter` modules and `ip_forward`
- base tools
- the Hyper-V guest daemons. Without `hypervkvpd`, Hyper-V's "IP address" column stays empty.
- listening ports

A read-only report prints all of them:

```bash
# [WSL]  against any running lab VM
ssh -i ~/.ssh/k8s_lab k8sadmin@192.168.50.21 'sudo bash -s' < ~/kubespray-k8s-ha-cluster-automation/hyperv-lab/image/inventory.sh
```

### 7.2 What goes into the image

| Need | Put it in |
|---|---|
| Every node, rarely changes (base package, kernel module list, OS setting) | the image: `image/prepare.sh`, then rebuild (7.3) |
| Some roles or one experiment (Docker, an agent, a test tool) | cloud-init or an Ansible play on those VMs only |
| Per node or changes often (hostname, IP, user, keys) | `config/lab.env` and the seed ISO |
| Secrets | only `config/lab.local.env` (git-ignored); never the image, because image files get copied around |

### 7.3 Build a new image version

The current image, `ol9-9-k8s-golden-20261202-v2.vhdx`, was built with this procedure.
The starting point is the hand-installed OL 9.9 VM `master1` at checkpoint `clean-os`, exported to `base-vm-export\`.
**That export is the only copy of the base:** if it is lost, the OS has to be installed again by hand from the ISO.

**1. [PS-Admin]** Import a throwaway build VM from the export.
It uses IP `192.168.50.11`, so no other VM with that IP may be running.

```powershell
$lab = "$env:USERPROFILE\Documents\HyperV\k8s-ha-cluster"
New-Item -ItemType Directory -Path "$lab\image-build" -Force | Out-Null
$vm = Import-VM -Path "$lab\base-vm-export\master1\Virtual Machines\E3A38781-4CC9-4032-AD70-2C55BC50565A.vmcx" -Copy -GenerateNewId -VirtualMachinePath "$lab\image-build" -VhdDestinationPath "$lab\image-build\vhd"
Rename-VM $vm -NewName golden-build
Remove-VMSavedState -VMName golden-build      # the checkpoint holds RAM state; boot fresh instead of resuming
Start-VM golden-build
```

**2. [WSL]** Prepare and seal the VM. It asks for the `master1` password.
`prepare.sh` installs cloud-init and its config.
`seal.sh` removes the identity, locks `master1` and powers the VM off.

```bash
scp ~/kubespray-k8s-ha-cluster-automation/hyperv-lab/image/prepare.sh ~/kubespray-k8s-ha-cluster-automation/hyperv-lab/image/seal.sh master1@192.168.50.11:/tmp/
ssh -t master1@192.168.50.11 'sudo bash /tmp/prepare.sh && sudo bash /tmp/seal.sh --yes-seal-this-vm'
```

**Do not start `golden-build` again after sealing.** That would use up cloud-init's first boot, and the image would come up without a network.

**3. [PS-Admin]** Copy the disk, shrink it, print its checksum and make it read-only.
`Quick` mode only reclaims blocks that `fstrim` already freed.

```powershell
Get-VM golden-build | Select-Object Name, State          # must be Off
$vhd = (Get-VMHardDiskDrive -VMName golden-build).Path
$lab = "$env:USERPROFILE\Documents\HyperV\k8s-ha-cluster"
$img = "$lab\golden-image\ol9-9-k8s-golden-YYYYMMDD-vN.vhdx"   # new name
Copy-Item $vhd $img
Optimize-VHD -Path $img -Mode Quick
(Get-FileHash $img -Algorithm SHA256).Hash
Set-ItemProperty $img -Name IsReadOnly -Value $true
```

**4. [WSL]** Record the new image.
- Put the hash in `image/image.sha256`.
- Update `LAB_IMAGE_PATH` and `LAB_IMAGE_SHA256` in `config/lab.env` and in `config/lab.env.example`.

**5. [PS-Admin]** Delete the build VM. The image copy stays.

```powershell
Remove-VM golden-build -Force
Remove-Item "$env:USERPROFILE\Documents\HyperV\k8s-ha-cluster\image-build" -Recurse -Force
```

Before you delete the old image, create two VMs from the new one and check them (steps 3 and 4).

## 8. Troubleshooting

These are problems actually seen in this lab:

| Symptom | Cause | Fix |
|---|---|---|
| `No route to host` after start | VM never got its IP | `vmconnect localhost <vm>`, then `cloud-init status --long` |
| `Address default is not a valid ip address` | cloud-init route syntax | `to: 0.0.0.0/0` (already in `make-seed.sh`) |
| Hostname set but no IP, `Selected renderer 'sysconfig'` | wrong network renderer | NetworkManager renderer (already in `prepare.sh`) |
| Console login fails for `master1` | locked on purpose | log in with `VM_USER` / `VM_PASSWORD` |
| `Start-VM`: not enough memory | host RAM full | stop other VMs or lower `VM_MEM_GB` |
| Seed ISO rebuild has no effect | ISO locked while the VM runs | stop the VM first |
| New VM cannot write its disk | read-only flag copied from the image | the script clears it |
| `NET_FAIL` | the VM cannot reach the internet (NAT, DNS or proxy) | on the VM: `ip route`, `cat /etc/resolv.conf`, `curl -v https://yum.oracle.com`; on Windows: `Get-NetNat` |
| `config\lab.env missing` (also on `-Destroy`) | `lab.env` is git-ignored, so a fresh clone has none | run the [WSL] block of section 2 or 6.1 |
| SSH warns about a changed host key | rebuilt VM, same IP | the script runs `ssh-keygen -R <ip>`; by hand: the same command |

## Status

The scripts are the ones that created the 3-VM lab on 2026-12-03.
They were then moved into `hyperv-lab/` and given new paths and config file names.
After the move they were checked with `bash -n`, shellcheck, a functional test of `make-seed.sh`, and PSScriptAnalyzer (PowerShell 7 on Linux).
**They have not yet been run on Windows from this folder.**
