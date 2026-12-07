<#
.SYNOPSIS
  Create (default) or destroy the lab VMs listed in a topology file.

.DESCRIPTION
  Run in Windows PowerShell AS ADMINISTRATOR (Hyper-V needs it).
  Reads config/lab.env (+ config/lab.local.env) and topologies/<Topology>.conf from this folder.
  Needs WSL, because the cloud-init seed ISOs are built by seed/make-seed.sh.
  No value is hardcoded here: change config/lab.env or the topology file instead.
  After creating the VMs it prints an Ansible hosts block (name + ansible_host) for the nodes,
  so the IPs only have to be typed once (see -InventoryOut).

.PARAMETER Topology
  Name of a file in topologies/ without .conf (single, ha, ...).
.PARAMETER Destroy
  Stop and delete the VMs of this topology (VM, its folder, its seed ISO). Asks first.
.PARAMETER Yes
  Skip the confirmation question for -Destroy.
.PARAMETER InventoryOut
  Optional file to write the Ansible hosts block to (it is always printed as well).
.PARAMETER WslDistro / WslRepoPath
  Only needed when the script is NOT started from \\wsl.localhost\<distro>\... (rare).

.EXAMPLE
  powershell -ExecutionPolicy Bypass -File \\wsl.localhost\<distro>\home\<user>\kubespray-k8s-ha-cluster-automation\hyperv-lab\scripts\New-LabVMs.ps1 -Topology single
.EXAMPLE
  ... New-LabVMs.ps1 -Topology ha -Destroy
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Topology,
    [switch]$Destroy,
    [switch]$Yes,
    [string]$InventoryOut,
    [string]$WslDistro,
    [string]$WslRepoPath
)
$ErrorActionPreference = 'Stop'
$totalTimer = [Diagnostics.Stopwatch]::StartNew()

. (Join-Path (Join-Path $PSScriptRoot 'lib') 'lab-config.ps1')

# ---- 0. admin check, config, topology -------------------------------------------------
$principal = New-Object Security.Principal.WindowsPrincipal([Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this script in an elevated PowerShell (Run as administrator).'
}
$RepoDir = Split-Path -Parent $PSScriptRoot
$cfg = Read-LabConfig -RepoDir $RepoDir
Assert-LabConfig -Config $cfg
$topoPath = Join-Path (Join-Path $RepoDir 'topologies') ($Topology + '.conf')
$nodes = Read-Topology -Path $topoPath -Config $cfg

Write-Host ("Topology '{0}' ({1} node(s)):" -f $Topology, $nodes.Count)
($nodes | Format-Table Name, Role, Ip, Cpu, MemGB -AutoSize | Out-String -Width 200).TrimEnd() | Write-Host

# ---- Destroy ----------------------------------------------------------------------------
if ($Destroy) {
    Write-Host 'This will DELETE the VMs above together with their disks and seed ISOs.'
    if (-not $Yes) {
        $answer = Read-Host "Type 'yes' to continue"
        if ($answer -ne 'yes') { throw 'Aborted, nothing was deleted.' }
    }
    foreach ($n in $nodes) {
        $vm = Get-VM -Name $n.Name -ErrorAction SilentlyContinue
        if ($vm) {
            if ($vm.State -ne 'Off') { Stop-VM -Name $n.Name -TurnOff -Force }
            Remove-VM -Name $n.Name -Force
        }
        $root = Join-Path $cfg.LAB_VM_DIR $n.Name
        if (Test-Path $root) { Remove-Item -Path $root -Recurse -Force }
        $iso = Join-Path $cfg.LAB_SEEDS_DIR ($n.Name + '.iso')
        if (Test-Path $iso) { Remove-Item -Path $iso -Force }
        Write-Host ("removed {0}" -f $n.Name)
    }
    return
}

# ---- 1. pre-flight (nothing is created until all checks pass) -----------------------------
Write-Host '[1/6] pre-flight checks'
if (-not (Test-Path $cfg.LAB_IMAGE_PATH)) { throw "Golden image not found: $($cfg.LAB_IMAGE_PATH)" }
Write-Host '      verifying image checksum (about 20-30 s)...'
$actual = (Get-FileHash -Path $cfg.LAB_IMAGE_PATH -Algorithm SHA256).Hash
if ($actual -ne $cfg.LAB_IMAGE_SHA256) {
    throw "Image checksum mismatch.`n  expected: $($cfg.LAB_IMAGE_SHA256)`n  actual:   $actual"
}

$clash = @()
foreach ($n in $nodes) {
    if (Get-VM -Name $n.Name -ErrorAction SilentlyContinue) { $clash += "VM '$($n.Name)' already exists" }
    if (Test-Path (Join-Path $cfg.LAB_VM_DIR $n.Name)) { $clash += "folder $(Join-Path $cfg.LAB_VM_DIR $n.Name) already exists" }
}
if ($clash.Count -gt 0) {
    throw ("Already present:`n  " + ($clash -join "`n  ") + "`nRun the same command with -Destroy first.")
}

$needGB = ($nodes | Measure-Object -Property MemGB -Sum).Sum + 0.5
$freeGB = (Get-CimInstance Win32_OperatingSystem).FreePhysicalMemory / 1MB
Write-Host ("      free RAM {0:N1} GB, needed {1:N1} GB (VMs + 0.5 GB headroom)" -f $freeGB, $needGB)
if ($freeGB -lt $needGB) {
    $running = @(Get-VM | Where-Object { $_.State -eq 'Running' } | ForEach-Object { $_.Name })
    throw ("Not enough free RAM. Running VMs: " + ($running -join ', ') + ". Stop them or close other programs.")
}

if ($WslDistro -and $WslRepoPath) {
    $wsl = @{ Distro = $WslDistro; Path = $WslRepoPath }
} else {
    $wsl = Get-WslLocation -WinPath $RepoDir
}
function Invoke-Wsl {
    param([string]$Script, [string[]]$ScriptArgs)
    $all = @('-d', $wsl.Distro, '--cd', $wsl.Path, '-e', 'bash', '-lc', $Script) + $ScriptArgs
    & wsl.exe @all
    if ($LASTEXITCODE -ne 0) { throw "WSL command failed (exit $LASTEXITCODE): $Script $ScriptArgs" }
}

# ---- 2. Hyper-V switch + NAT (created only if missing) ------------------------------------
Write-Host '[2/6] virtual switch and NAT'
if (-not (Get-VMSwitch -Name $cfg.LAB_SWITCH -ErrorAction SilentlyContinue)) {
    New-VMSwitch -Name $cfg.LAB_SWITCH -SwitchType Internal | Out-Null
    Write-Host "      created switch $($cfg.LAB_SWITCH)"
}
$ifAlias = "vEthernet ($($cfg.LAB_SWITCH))"
if (-not (Get-NetIPAddress -InterfaceAlias $ifAlias -IPAddress $cfg.LAB_GATEWAY -ErrorAction SilentlyContinue)) {
    New-NetIPAddress -InterfaceAlias $ifAlias -IPAddress $cfg.LAB_GATEWAY -PrefixLength ([int]$cfg.LAB_SUBNET_PREFIX) | Out-Null
    Write-Host "      set $($cfg.LAB_GATEWAY)/$($cfg.LAB_SUBNET_PREFIX) on $ifAlias"
}
if (-not (Get-NetNat -Name $cfg.LAB_NAT_NAME -ErrorAction SilentlyContinue)) {
    New-NetNat -Name $cfg.LAB_NAT_NAME -InternalIPInterfaceAddressPrefix ("{0}/{1}" -f $cfg.LAB_SUBNET, $cfg.LAB_SUBNET_PREFIX) | Out-Null
    Write-Host "      created NAT $($cfg.LAB_NAT_NAME)"
}

# ---- 3. seed ISOs (built in WSL) ----------------------------------------------------------
Write-Host '[3/6] cloud-init seed ISOs (WSL)'
New-Item -ItemType Directory -Path $cfg.LAB_SEEDS_DIR -Force | Out-Null
foreach ($n in $nodes) {
    Invoke-Wsl -Script 'exec ./seed/make-seed.sh $0 $1' -ScriptArgs @($n.Name, $n.Ip)
    # a rebuilt VM gets a new SSH host key; forget the old one so ssh does not refuse to connect
    Invoke-Wsl -Script 'ssh-keygen -R $0 >/dev/null 2>&1; true' -ScriptArgs @($n.Ip)
}

# ---- 4. create the VMs --------------------------------------------------------------------
Write-Host '[4/6] creating VMs (copying the image takes about 90 s per VM)'
foreach ($n in $nodes) {
    $t = [Diagnostics.Stopwatch]::StartNew()
    $root = Join-Path $cfg.LAB_VM_DIR $n.Name
    $disk = Join-Path $root ($n.Name + '.vhdx')
    $iso = Join-Path $cfg.LAB_SEEDS_DIR ($n.Name + '.iso')
    if (-not (Test-Path $iso)) { throw "seed ISO missing: $iso" }
    New-Item -ItemType Directory -Path $root | Out-Null
    Copy-Item -Path $cfg.LAB_IMAGE_PATH -Destination $disk
    Set-ItemProperty -Path $disk -Name IsReadOnly -Value $false
    New-VM -Name $n.Name -Generation 2 -MemoryStartupBytes ([long]($n.MemGB * 1GB)) -VHDPath $disk -SwitchName $cfg.LAB_SWITCH -Path $root | Out-Null
    Set-VMProcessor -VMName $n.Name -Count $n.Cpu
    Set-VMMemory -VMName $n.Name -DynamicMemoryEnabled $false
    Set-VMFirmware -VMName $n.Name -EnableSecureBoot $cfg.VM_SECUREBOOT -SecureBootTemplate $cfg.VM_SECUREBOOT_TEMPLATE
    Add-VMDvdDrive -VMName $n.Name -Path $iso
    Set-VMFirmware -VMName $n.Name -FirstBootDevice (Get-VMHardDiskDrive -VMName $n.Name)
    Set-VM -Name $n.Name -CheckpointType Disabled
    Write-Host ("      {0,-14} created in {1:N0}s" -f $n.Name, $t.Elapsed.TotalSeconds)
}

# ---- 5. start all, wait for ping ----------------------------------------------------------
Write-Host '[5/6] starting VMs'
$bootTimer = [Diagnostics.Stopwatch]::StartNew()
foreach ($n in $nodes) { Start-VM -Name $n.Name | Out-Null }
$pending = @($nodes)
while ($pending.Count -gt 0) {
    $still = @()
    foreach ($n in $pending) {
        if (Test-Connection -ComputerName $n.Ip -Count 1 -Quiet) {
            Write-Host ("      {0,-14} {1,-15} answers ping after {2:N0}s" -f $n.Name, $n.Ip, $bootTimer.Elapsed.TotalSeconds)
        } else {
            $still += $n
        }
    }
    $pending = @($still)
    if ($pending.Count -gt 0) {
        if ($bootTimer.Elapsed.TotalSeconds -gt [int]$cfg.LAB_BOOT_TIMEOUT_SEC) {
            throw ("No ping within $($cfg.LAB_BOOT_TIMEOUT_SEC)s from: " + (($pending | ForEach-Object { $_.Name }) -join ', ') + ". Open the console: vmconnect localhost <name>")
        }
        Start-Sleep -Seconds 3
    }
}

# ---- 6. summary ---------------------------------------------------------------------------
Write-Host ("[6/6] done in {0:N0}s. Log in from WSL:" -f $totalTimer.Elapsed.TotalSeconds)
$keyHint = $cfg.SSH_PUBKEY_FILE -replace '\.pub$', ''
foreach ($n in $nodes) {
    Write-Host ("      ssh -i {0} {1}@{2}    # {3} ({4})" -f $keyHint, $cfg.VM_USER, $n.Ip, $n.Name, $n.Role)
}

# Ansible hosts block for these VMs (generic Ansible: name + ansible_host). Paste it under all.hosts
# of the inventory that uses them; group membership stays in that inventory.
$hostsBlock = @("# Ansible hosts for lab topology '$Topology' (written by New-LabVMs.ps1)", 'all:', '  hosts:')
foreach ($n in $nodes) { $hostsBlock += @("    $($n.Name):", "      ansible_host: $($n.Ip)") }
Write-Host ''
Write-Host 'Ansible hosts block:'
$hostsBlock | ForEach-Object { Write-Host ('      ' + $_) }
if ($InventoryOut) {
    # LF endings and no BOM, so Ansible on Linux reads it as written
    [IO.File]::WriteAllText($InventoryOut, (($hostsBlock -join "`n") + "`n"), (New-Object Text.UTF8Encoding($false)))
    Write-Host "      written to $InventoryOut"
}
