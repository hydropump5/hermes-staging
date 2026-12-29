<#
.SYNOPSIS
    Removes the OpenVPN server and GUI installed by install-openvpn-server.ps1.

.DESCRIPTION
    Staged by Hermes in github.com/hydropump5/hermes-staging.

    What this script does:
      1. Stops OpenVPN processes (GUI, server service, service wrapper processes).
      2. Uninstalls the OpenVPN community package (winget, then the MSI uninstall
         entry as a fallback).
      3. Removes leftover OpenVPN services, folders, firewall rule (HermesOpenVPN-In)
         and the OpenVPN GUI startup entries.
      4. Deletes the Hermes OpenVPN work directory C:\ProgramData\hermes-openvpn
         (CA, certificates and client .ovpn profiles) unless -KeepWorkDir is given.
      5. Prints a verification summary.

    What it does NOT do:
      - It does not touch OpenSSH, sshd, the hermes account or the SSH firewall rule.
      - It does not remove OpenVPN Connect (the separate client app) or TAP/TUN drivers
        used by other VPN software. A leftover "TAP-Windows Adapter V9" in Network
        Connections, if any, disappears after a reboot.

    Idempotent: safe to re-run. If OpenVPN is already gone it reports that and exits.

.PARAMETER WorkDir
    Hermes OpenVPN work directory. Default: C:\ProgramData\hermes-openvpn.

.PARAMETER KeepWorkDir
    Keep the work directory (certificates and client profiles) instead of deleting it.

.EXAMPLE
    iwr -useb https://cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/windows/remove-openvpn.ps1 -OutFile "$env:TEMP\remove-openvpn.ps1"
    powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\remove-openvpn.ps1"
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$WorkDir = 'C:\ProgramData\hermes-openvpn',
    [switch]$KeepWorkDir
)

$ErrorActionPreference = 'Stop'

function Write-Step([string]$Message) { Write-Host "==> $Message" -ForegroundColor Cyan }
function Write-Ok([string]$Message)   { Write-Host "    [ok] $Message" -ForegroundColor Green }
function Write-Note([string]$Message) { Write-Host "    $Message" }
function Write-Warn([string]$Message) { Write-Host "    [warn] $Message" -ForegroundColor Yellow }

function Test-IsAdministrator {
    $identity  = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
}

# Run a native exe without letting stderr output abort the script under PS 5.1.
function Invoke-Native {
    param([string]$FilePath, [string[]]$Arguments)
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & $FilePath @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    return [pscustomobject]@{ ExitCode = $code; Output = (($output | Out-String).Trim()) }
}

if ($env:OS -ne 'Windows_NT') { throw 'This script is for Windows only.' }

# ---- Ensure elevation -------------------------------------------------------
if (-not (Test-IsAdministrator)) {
    if (-not $PSCommandPath) {
        throw 'Run this script from an elevated PowerShell window (Run as Administrator).'
    }
    Write-Host 'Not elevated. Requesting elevation - accept the UAC prompt...'
    $shell = (Get-Process -Id $PID).Path
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath))
    if ($WorkDir -ne 'C:\ProgramData\hermes-openvpn') { $argList += @('-WorkDir', ('"{0}"' -f $WorkDir)) }
    if ($KeepWorkDir) { $argList += '-KeepWorkDir' }
    Start-Process -FilePath $shell -ArgumentList $argList -Verb RunAs
    exit 0
}

try {
    Write-Step ("Target: {0}" -f $env:COMPUTERNAME)

    $openvpnDir   = Join-Path $env:ProgramFiles 'OpenVPN'
    $openvpnExe   = Join-Path $openvpnDir 'bin\openvpn.exe'
    $programData  = Join-Path $env:ProgramData 'OpenVPN'
    $fwRuleName   = 'HermesOpenVPN-In'
    $serviceNames = @('OpenVPNService', 'OpenVPNServiceInteractive', 'OpenVPNServiceLegacy')

    # ---- 1. Stop processes -------------------------------------------------
    Write-Step 'OpenVPN processes'
    $stopped = 0
    foreach ($name in @('openvpn-gui', 'openvpn', 'openvpnserv', 'openvpnserv2')) {
        $procs = Get-Process -Name $name -ErrorAction SilentlyContinue
        foreach ($p in $procs) {
            try {
                Stop-Process -Id $p.Id -Force -ErrorAction Stop
                $stopped++
            } catch {
                Write-Warn ("Could not stop {0} (PID {1}): {2}" -f $name, $p.Id, $_.Exception.Message)
            }
        }
    }
    if ($stopped -gt 0) { Write-Ok ("Stopped {0} OpenVPN process(es)." -f $stopped) }
    else { Write-Note 'No OpenVPN processes were running.' }

    # ---- 2. Uninstall OpenVPN ---------------------------------------------
    Write-Step 'Uninstall OpenVPN'
    $uninstallKeys = @(
        'HKLM:\Software\Microsoft\Windows\CurrentVersion\Uninstall\*',
        'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
    )
    $apps = @(Get-ItemProperty $uninstallKeys -ErrorAction SilentlyContinue | Where-Object {
        $_.DisplayName -eq 'OpenVPN' -or ($_.DisplayName -match '^OpenVPN\s+\d' -and $_.Publisher -like '*OpenVPN*')
    })

    $installed = ($apps.Count -gt 0) -or (Test-Path -LiteralPath $openvpnExe)
    if (-not $installed) {
        Write-Note 'OpenVPN is not installed (no uninstall entry, no openvpn.exe).'
    } else {
        $winget = Get-Command winget -ErrorAction SilentlyContinue
        $uninstalled = $false
        if ($winget) {
            $res = Invoke-Native -FilePath $winget.Source -Arguments @(
                'uninstall', '--id', 'OpenVPNTechnologies.OpenVPN', '--exact', '--silent',
                '--accept-source-agreements', '--disable-interactivity'
            )
            Write-Note ("winget exit code: {0}" -f $res.ExitCode)
            if ($res.ExitCode -eq 0) { $uninstalled = $true }
            else { Write-Warn ("winget uninstall failed: {0}" -f $res.Output) }
        }
        if (-not $uninstalled -and $apps.Count -gt 0) {
            $entry = $apps[0]
            if (($entry.UninstallString -match 'msiexec') -and ($entry.PSChildName -match '^\{[0-9A-Fa-f-]+\}$')) {
                Write-Note ("Falling back to msiexec /x {0} ..." -f $entry.PSChildName)
                $res = Invoke-Native -FilePath 'msiexec.exe' -Arguments @('/x', $entry.PSChildName, '/qn', '/norestart')
                Write-Note ("msiexec exit code: {0}" -f $res.ExitCode)
                if ($res.ExitCode -in @(0, 1605, 3010)) { $uninstalled = $true }
                else { Write-Warn ("msiexec uninstall failed: {0}" -f $res.Output) }
            } else {
                Write-Warn ("No MSI product code found; uninstall manually: {0}" -f $entry.UninstallString)
            }
        }
        if ($uninstalled) { Write-Ok 'OpenVPN package uninstalled.' }
    }

    # ---- 3. Leftover services ---------------------------------------------
    Write-Step 'Leftover OpenVPN services'
    $svcLeft = 0
    foreach ($name in $serviceNames) {
        $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
        if ($svc) {
            try {
                if ($svc.Status -ne 'Stopped') { Stop-Service -Name $name -Force -ErrorAction SilentlyContinue }
                $r = Invoke-Native -FilePath 'sc.exe' -Arguments @('delete', $name)
                if ($r.ExitCode -eq 0 -or $r.Output -match '1060') { $svcLeft++ }
                else { Write-Warn ("Could not delete service {0}: {1}" -f $name, $r.Output) }
            } catch {
                Write-Warn ("Could not remove service {0}: {1}" -f $name, $_.Exception.Message)
            }
        }
    }
    if ($svcLeft -gt 0) { Write-Ok ("Removed {0} leftover OpenVPN service(s)." -f $svcLeft) }
    else { Write-Note 'No OpenVPN services left.' }

    # ---- 4. Firewall rule --------------------------------------------------
    Write-Step 'OpenVPN firewall rule'
    if (Get-NetFirewallRule -Name $fwRuleName -ErrorAction SilentlyContinue) {
        Remove-NetFirewallRule -Name $fwRuleName -ErrorAction SilentlyContinue
        Write-Ok ("Removed firewall rule '{0}' (UDP/TCP VPN port)." -f $fwRuleName)
    } else {
        Write-Note ("Firewall rule '{0}' not present." -f $fwRuleName)
    }

    # ---- 5. Folders --------------------------------------------------------
    Write-Step 'Leftover OpenVPN files'
    $dirs = @($openvpnDir, $programData)
    if (-not $KeepWorkDir) { $dirs += $WorkDir }
    foreach ($d in $dirs) {
        if (Test-Path -LiteralPath $d) {
            try {
                Remove-Item -LiteralPath $d -Recurse -Force -ErrorAction Stop
                Write-Ok ("Removed {0}" -f $d)
            } catch {
                Write-Warn ("Could not remove {0}: {1}" -f $d, $_.Exception.Message)
            }
        }
    }
    if ($KeepWorkDir) { Write-Note ("Kept work directory {0} (-KeepWorkDir)." -f $WorkDir) }

    # ---- 6. GUI startup entries -------------------------------------------
    Write-Step 'OpenVPN GUI startup entries'
    $removedStartup = 0
    $runPaths = @(
        'Registry::HKEY_CURRENT_USER\Software\Microsoft\Windows\CurrentVersion\Run',
        'Registry::HKEY_CURRENT_USER\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run',
        'Registry::HKEY_LOCAL_MACHINE\Software\Microsoft\Windows\CurrentVersion\Run',
        'Registry::HKEY_LOCAL_MACHINE\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'
    )
    try {
        foreach ($hive in @(Get-ChildItem 'Registry::HKEY_USERS' -ErrorAction SilentlyContinue)) {
            $runPaths += (Join-Path $hive.PSPath 'Software\Microsoft\Windows\CurrentVersion\Run')
            $runPaths += (Join-Path $hive.PSPath 'Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run')
        }
    } catch {
        Write-Note ("Could not enumerate loaded user hives: {0}" -f $_.Exception.Message)
    }
    foreach ($rp in ($runPaths | Select-Object -Unique)) {
        try {
            if (-not (Test-Path -LiteralPath $rp)) { continue }
            $props = Get-ItemProperty -LiteralPath $rp -ErrorAction SilentlyContinue
            if (-not $props) { continue }
            foreach ($p in $props.PSObject.Properties) {
                if ($p.Name -like 'PS*') { continue }
                if (($p.Name -match 'openvpn') -or (($p.Value -is [string]) -and ($p.Value -match 'openvpn-gui'))) {
                    Remove-ItemProperty -LiteralPath $rp -Name $p.Name -ErrorAction Stop
                    $removedStartup++
                }
            }
        } catch {
            if ($rp -match 'HKEY_USERS') { continue }   # another user's hive: not ours to edit
            Write-Warn ("Could not edit {0}: {1}" -f $rp, $_.Exception.Message)
        }
    }

    $startupDirs = @(
        (Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'),
        (Join-Path $env:ProgramData 'Microsoft\Windows\Start Menu\Programs\Startup')
    )
    foreach ($u in @(Get-ChildItem (Join-Path $env:SystemDrive 'Users') -Directory -ErrorAction SilentlyContinue)) {
        $startupDirs += (Join-Path $u.FullName 'AppData\Roaming\Microsoft\Windows\Start Menu\Programs\Startup')
    }
    foreach ($sd in ($startupDirs | Select-Object -Unique)) {
        try {
            if (-not (Test-Path -LiteralPath $sd)) { continue }
            foreach ($lnk in @(Get-ChildItem -LiteralPath $sd -Filter '*.lnk' -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'openvpn' })) {
                Remove-Item -LiteralPath $lnk.FullName -Force -ErrorAction Stop
                $removedStartup++
            }
        } catch {
            Write-Warn ("Could not clean startup folder {0}: {1}" -f $sd, $_.Exception.Message)
        }
    }
    if ($removedStartup -gt 0) { Write-Ok ("Removed {0} OpenVPN startup entr(y/ies)." -f $removedStartup) }
    else { Write-Note 'No OpenVPN GUI startup entries found.' }

    # ---- 7. Verification ---------------------------------------------------
    Write-Step 'Verification'
    $leftProcs = @(Get-Process -Name 'openvpn-gui', 'openvpn', 'openvpnserv', 'openvpnserv2' -ErrorAction SilentlyContinue)
    $leftSvcs  = @($serviceNames | ForEach-Object { Get-Service -Name $_ -ErrorAction SilentlyContinue } | Where-Object { $_ })
    $checkDirs = @($openvpnDir, $programData)
    if (-not $KeepWorkDir) { $checkDirs += $WorkDir }
    $leftDirs  = @($checkDirs | Where-Object { Test-Path -LiteralPath $_ })
    $leftFw    = [bool](Get-NetFirewallRule -Name $fwRuleName -ErrorAction SilentlyContinue)

    Write-Host ''
    Write-Host '================ SUMMARY ================' -ForegroundColor Cyan
    Write-Host ("Machine            : {0}" -f $env:COMPUTERNAME)
    Write-Host ("OpenVPN processes  : {0}" -f $leftProcs.Count)
    Write-Host ("OpenVPN services   : {0}" -f $leftSvcs.Count)
    Write-Host ("OpenVPN folders    : {0} [{1}]" -f $leftDirs.Count, ($leftDirs -join ', '))
    Write-Host ("Firewall rule      : {0}" -f $(if ($leftFw) { 'still present' } else { 'absent' }))
    Write-Host ''
    if ($leftProcs.Count -eq 0 -and $leftSvcs.Count -eq 0 -and $leftDirs.Count -eq 0 -and -not $leftFw) {
        Write-Host 'OpenVPN is removed. OpenSSH / sshd / the hermes account were not touched.' -ForegroundColor Green
    } else {
        Write-Host 'Some OpenVPN items remain (see above). A reboot may be needed to release files still in use.' -ForegroundColor Yellow
    }
    Write-Host 'If "TAP-Windows Adapter V9" lingers in Network Connections, reboot to clear it.' -ForegroundColor DarkGray
    Write-Host '=========================================' -ForegroundColor Cyan
} catch {
    Write-Host ''
    Write-Host ("FAILED: {0}" -f $_.Exception.Message) -ForegroundColor Red
    exit 1
}
