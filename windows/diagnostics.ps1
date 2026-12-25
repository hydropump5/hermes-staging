<#
.SYNOPSIS
    Read-only diagnostics for remote access on a Windows machine (SSH, OpenVPN, network).

.DESCRIPTION
    Staged by Hermes in github.com/hydropump5/hermes-staging.

    Prints hostname, OS, network adapters/addresses, network profile, sshd state and
    config, firewall rules for TCP 22, local accounts near the Hermes account,
    authorized_keys presence, OpenVPN state and relevant listeners. Changes nothing.

    Run from a normal PowerShell window; run elevated if you also want the
    'Get-WindowsCapability' / sshd_config values to be readable.

.EXAMPLE
    iwr -useb https://raw.githubusercontent.com/hydropump5/hermes-staging/main/windows/diagnostics.ps1 -OutFile "$env:TEMP\diagnostics.ps1"
    powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\diagnostics.ps1"
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$HermesUser = 'hermes'
)

$ErrorActionPreference = 'Continue'

function Write-Section([string]$Title) {
    Write-Host ''
    Write-Host ("=== {0} ===" -f $Title) -ForegroundColor Cyan
}

if ($env:OS -ne 'Windows_NT') { throw 'This script is for Windows only.' }

$identity  = [System.Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object System.Security.Principal.WindowsPrincipal($identity)
$isAdmin   = $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)

Write-Section 'Identity'
Write-Host ("Computer name : {0}" -f $env:COMPUTERNAME)
Write-Host ("User          : {0}" -f $identity.Name)
Write-Host ("Elevated      : {0}" -f $isAdmin)
$os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
if ($os) { Write-Host ("OS            : {0} (build {1})" -f $os.Caption, $os.BuildNumber) }
Write-Host ("PowerShell    : {0}" -f $PSVersionTable.PSVersion.ToString())

Write-Section 'IPv4 addresses and adapters'
Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object { $_.IPAddress -notlike '127.*' } |
    Sort-Object InterfaceIndex |
    ForEach-Object {
        $adapter = Get-NetAdapter -InterfaceIndex $_.InterfaceIndex -ErrorAction SilentlyContinue
        Write-Host ("{0,-28} {1,-15} MAC {2}  [{3}]" -f $_.InterfaceAlias, $_.IPAddress, $adapter.MacAddress, $adapter.Status)
    }

Write-Section 'Network profile'
Get-NetConnectionProfile -ErrorAction SilentlyContinue |
    ForEach-Object { Write-Host ("{0} -> {1}" -f $_.Name, $_.NetworkCategory) }

Write-Section 'OpenSSH Server'
$cap = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' -ErrorAction SilentlyContinue | Select-Object -First 1
if ($cap) { Write-Host ("Capability    : {0} = {1}" -f $cap.Name, $cap.State) } else { Write-Host 'Capability    : not found (or not readable without elevation)' }
$sshd = Get-Service -Name sshd -ErrorAction SilentlyContinue
if ($sshd) { Write-Host ("sshd service  : {0}, StartType {1}" -f $sshd.Status, $sshd.StartType) } else { Write-Host 'sshd service  : not installed' }
Get-Service -Name 'ssh*' -ErrorAction SilentlyContinue | ForEach-Object { Write-Host ("service       : {0} = {1} ({2})" -f $_.Name, $_.Status, $_.StartType) }
$sshdExe = Join-Path $env:SystemRoot 'System32\OpenSSH\sshd.exe'
Write-Host ("sshd.exe      : {0} ({1})" -f (Test-Path -LiteralPath $sshdExe), $sshdExe)
if (Test-Path -LiteralPath (Join-Path $env:SystemRoot 'System32\OpenSSH')) {
    Get-ChildItem -LiteralPath (Join-Path $env:SystemRoot 'System32\OpenSSH') -ErrorAction SilentlyContinue |
        ForEach-Object { Write-Host ("  OpenSSH dir : {0} ({1} bytes)" -f $_.Name, $_.Length) }
}
$rebootPending = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or
                 (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
Write-Host ("reboot pending: {0}" -f $rebootPending)

$sshdConfig = Join-Path $env:ProgramData 'ssh\sshd_config'
if (Test-Path -LiteralPath $sshdConfig) {
    $lines = Get-Content -LiteralPath $sshdConfig -ErrorAction SilentlyContinue
    $settings = $lines | Where-Object { $_ -match '^\s*(Port|PubkeyAuthentication|PasswordAuthentication|AllowUsers|AllowGroups|AuthorizedKeysFile)\b' }
    if ($settings) { $settings | ForEach-Object { Write-Host ("sshd_config   : {0}" -f $_.Trim()) } } else { Write-Host 'sshd_config   : no relevant explicit settings (defaults apply)' }
}

Write-Section 'Firewall rules for SSH / OpenVPN'
$rules = Get-NetFirewallRule -Direction Inbound -Action Allow -Enabled True -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -match 'ssh|openvpn' -or $_.Name -match 'ssh|openvpn' }
if ($rules) {
    foreach ($rule in $rules) {
        $pf = $rule | Get-NetFirewallPortFilter -ErrorAction SilentlyContinue
        $af = $rule | Get-NetFirewallAddressFilter -ErrorAction SilentlyContinue
        Write-Host ("{0} | {1} | {2} {3} | remote: {4} | profiles: {5}" -f $rule.Name, $rule.DisplayName, $pf.Protocol, ($pf.LocalPort -join ','), ($af.RemoteAddress -join ','), $rule.Profile)
    }
} else {
    Write-Host 'No matching enabled inbound allow rules.'
}

Write-Section ("Local accounts (Hermes user: {0})" -f $HermesUser)
Get-LocalUser -ErrorAction SilentlyContinue | Sort-Object Name |
    ForEach-Object { Write-Host ("{0,-20} Enabled={1,-5} Description={2}" -f $_.Name, $_.Enabled, $_.Description) }
$hermes = Get-LocalUser -Name $HermesUser -ErrorAction SilentlyContinue
if ($hermes) {
    try {
        $admins = Get-LocalGroupMember -Group (Get-LocalGroup -SID (New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544'))) -ErrorAction Stop
        $isAdminAccount = @($admins | Where-Object { $_.SID.Value -eq $hermes.SID.Value }).Count -gt 0
        Write-Host ("{0} is administrator: {1}" -f $HermesUser, $isAdminAccount)
    } catch {
        Write-Host ("Could not read Administrators group: {0}" -f $_.Exception.Message)
    }
    $ak = Join-Path (Join-Path (Join-Path $env:SystemDrive 'Users') $HermesUser) '.ssh\authorized_keys'
    if (Test-Path -LiteralPath $ak) {
        $count = @(Get-Content -LiteralPath $ak -ErrorAction SilentlyContinue).Count
        Write-Host ("{0} authorized_keys: {1} line(s) at {2}" -f $HermesUser, $count, $ak)
    } else {
        Write-Host ("{0} authorized_keys: not found at {1}" -f $HermesUser, $ak)
    }
}

Write-Section 'OpenVPN'
$openvpnExe = Join-Path $env:ProgramFiles 'OpenVPN\bin\openvpn.exe'
Write-Host ("openvpn.exe   : {0}" -f (Test-Path -LiteralPath $openvpnExe))
foreach ($name in @('OpenVPNService', 'OpenVPNServiceInteractive')) {
    $svc = Get-Service -Name $name -ErrorAction SilentlyContinue
    if ($svc) { Write-Host ("{0,-26}: {1}, StartType {2}" -f $name, $svc.Status, $svc.StartType) }
}
$configAuto = Join-Path $env:ProgramFiles 'OpenVPN\config-auto'
if (Test-Path -LiteralPath $configAuto) {
    $files = Get-ChildItem -LiteralPath $configAuto -Filter '*.ovpn' -ErrorAction SilentlyContinue
    Write-Host ("config-auto   : {0} profile(s) [{1}]" -f @($files).Count, (($files | ForEach-Object { $_.Name }) -join ', '))
}

Write-Section 'Relevant listeners'
try {
    $tcp = Get-NetTCPConnection -State Listen -ErrorAction SilentlyContinue | Where-Object { $_.LocalPort -in 22, 443, 3389, 445 } | Sort-Object LocalPort -Unique
    if ($tcp) { $tcp | ForEach-Object { Write-Host ("TCP listen on {0}" -f $_.LocalPort) } } else { Write-Host 'No TCP listeners on 22/443/3389/445.' }
    $udp = Get-NetUDPEndpoint -ErrorAction SilentlyContinue | Where-Object { $_.LocalPort -eq 1194 } | Select-Object -First 1
    if ($udp) { Write-Host 'UDP 1194 is bound (OpenVPN server listening).' } else { Write-Host 'No UDP listener on 1194.' }
} catch {
    Write-Host ("Could not enumerate listeners: {0}" -f $_.Exception.Message)
}

Write-Host ''
Write-Host 'Done (read-only).'
