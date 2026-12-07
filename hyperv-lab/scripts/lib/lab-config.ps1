# scripts/lib/lab-config.ps1  -  dot-sourced by scripts/New-LabVMs.ps1, not run directly.
# Reads the same config files as the WSL scripts (see config/lab.env.example for the format).
# Precedence (highest first): environment variable > config/lab.local.env > config/lab.env

function Read-LabConfig {
    param([Parameter(Mandatory = $true)][string]$RepoDir)
    $cfg = @{}
    $configDir = Join-Path $RepoDir 'config'
    if (-not (Test-Path (Join-Path $configDir 'lab.env'))) { throw 'config\lab.env missing: copy config\lab.env.example to config\lab.env and edit it' }
    foreach ($name in @('lab.local.env', 'lab.env')) {
        $path = Join-Path $configDir $name
        if (-not (Test-Path $path)) { continue }
        foreach ($line in (Get-Content -Path $path)) {
            if ($line -notmatch '^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$') { continue }
            $key = $Matches[1]
            $val = $Matches[2].Trim()
            if ($val.Length -ge 2) {
                $q = $val.Substring(0, 1)
                if (($q -eq '"' -or $q -eq "'") -and $val.EndsWith($q)) {
                    $val = $val.Substring(1, $val.Length - 2)
                }
            }
            if ($cfg.ContainsKey($key)) { continue }
            $envVal = [Environment]::GetEnvironmentVariable($key)
            if (-not [string]::IsNullOrEmpty($envVal)) { $val = $envVal }
            $cfg[$key] = $val
        }
    }
    return $cfg
}

function Assert-LabConfig {
    param([Parameter(Mandatory = $true)][hashtable]$Config)
    $required = @(
        'LAB_SWITCH', 'LAB_NAT_NAME', 'LAB_SUBNET', 'LAB_SUBNET_PREFIX', 'LAB_GATEWAY', 'LAB_DNS', 'LAB_NIC_NAME',
        'LAB_VM_DIR', 'LAB_SEEDS_DIR', 'LAB_IMAGE_PATH', 'LAB_IMAGE_SHA256', 'LAB_BOOT_TIMEOUT_SEC',
        'VM_CPU', 'VM_MEM_GB', 'VM_SECUREBOOT', 'VM_SECUREBOOT_TEMPLATE', 'VM_USER', 'SSH_PASSWORD_AUTH', 'SSH_PUBKEY_FILE'
    )
    $missing = @($required | Where-Object { [string]::IsNullOrEmpty($Config[$_]) })
    if ($missing.Count -gt 0) {
        throw ("Config value(s) missing or empty in config/lab.env: " + ($missing -join ', '))
    }
}

function Read-Topology {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][hashtable]$Config
    )
    if (-not (Test-Path $Path)) { throw "Topology file not found: $Path" }
    $nodes = @()
    foreach ($line in (Get-Content -Path $Path)) {
        $t = $line.Trim()
        if ($t -eq '' -or $t.StartsWith('#')) { continue }
        $p = @($t -split '\s+')
        if ($p.Count -lt 3) { throw "Bad topology line (need: name role ip [cpu] [mem_gb]): $line" }
        if ($p[0] -cnotmatch '^[a-z0-9]([a-z0-9-]*[a-z0-9])?$') { throw "Bad node name '$($p[0])' (lowercase letters, digits, dash)" }
        if ($p[1] -cne 'master' -and $p[1] -cne 'worker') { throw "Bad role '$($p[1])' for $($p[0]) (master or worker)" }
        if ($p[2] -notmatch '^(\d{1,3}\.){3}\d{1,3}$') { throw "Bad IP '$($p[2])' for $($p[0])" }
        $cpu = [int]$Config['VM_CPU']
        if ($p.Count -ge 4) { $cpu = [int]$p[3] }
        $mem = [double]$Config['VM_MEM_GB']
        if ($p.Count -ge 5) { $mem = [double]$p[4] }
        $nodes += [pscustomobject]@{ Name = $p[0]; Role = $p[1]; Ip = $p[2]; Cpu = $cpu; MemGB = $mem }
    }
    if ($nodes.Count -eq 0) { throw "No nodes in $Path" }
    $dup = @($nodes | Group-Object Name | Where-Object { $_.Count -gt 1 })
    if ($dup.Count -gt 0) { throw "Duplicate node name in ${Path}: $($dup[0].Name)" }
    $dupIp = @($nodes | Group-Object Ip | Where-Object { $_.Count -gt 1 })
    if ($dupIp.Count -gt 0) { throw "Duplicate IP in ${Path}: $($dupIp[0].Name)" }
    return $nodes
}

# \\wsl.localhost\<distro>\home\<user>\kubespray-k8s-ha-cluster-automation\hyperv-lab  ->  Distro + Linux path
function Get-WslLocation {
    param([Parameter(Mandatory = $true)][string]$WinPath)
    if ($WinPath -match '^\\\\wsl(?:\.localhost|\$)\\([^\\]+)\\(.*)$') {
        return @{ Distro = $Matches[1]; Path = '/' + ($Matches[2] -replace '\\', '/') }
    }
    throw "Run this script from the repo inside WSL (path like \\wsl.localhost\<distro>\home\...), or pass -WslDistro and -WslRepoPath. Current path: $WinPath"
}
