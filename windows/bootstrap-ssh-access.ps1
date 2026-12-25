<#
.SYNOPSIS
    One-shot, idempotent setup of key-only SSH access for Hermes on this Windows machine.

.DESCRIPTION
    Staged by Hermes in github.com/hydropump5/hermes-staging.

    What this script does:
      1. Installs the OpenSSH Server optional feature and sets sshd to Automatic + Running (TCP 22).
      2. Creates a dedicated, non-administrator local user (default: hermes) with a random
         password that is never displayed or stored. Login is by SSH public key only.
      3. Installs the Hermes public key in C:\Users\<user>\.ssh\authorized_keys with
         OpenSSH-compatible ACLs on the profile folder, .ssh folder and key file.
      4. Configures the inbound firewall rule for TCP 22 to allow only the Hermes server
         (default 192.168.0.225) unless -AllowAllSources is given.
      5. Prints a verification summary.

    Run it from an elevated PowerShell window (Run as Administrator) - the script also
    re-launches itself elevated if started from a normal window.

.PARAMETER HermesUser
    Local account to create for Hermes. Default: hermes.

.PARAMETER PublicKey
    OpenSSH public key line to authorize. Defaults to Hermes' hermes-remote key
    (also stored in keys/hermes-remote.pub in this repo).

.PARAMETER PublicKeyPath
    Optional path to a .pub file to use instead of the embedded key.

.PARAMETER AllowFrom
    One or more IPv4 addresses or subnets allowed to reach TCP 22. Default: 192.168.0.225.

.PARAMETER AllowAllSources
    Allow TCP 22 from any address (overrides -AllowFrom).

.EXAMPLE
    # Download and run (from an elevated PowerShell window)
    iwr -useb https://raw.githubusercontent.com/hydropump5/hermes-staging/main/windows/bootstrap-ssh-access.ps1 -OutFile "$env:TEMP\bootstrap-ssh-access.ps1"
    powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\bootstrap-ssh-access.ps1"

.EXAMPLE
    # Custom account and allowed source
    .\bootstrap-ssh-access.ps1 -HermesUser hermes -AllowFrom 192.168.0.225,192.168.0.0/24
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$HermesUser = 'hermes',
    [string]$PublicKey = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIZSO8NEuswmgaRw4eTKpEFYxsqCikBUKFN4UGK19+bf hermes-remote@NASA-PC',
    [string]$PublicKeyPath = '',
    [string[]]$AllowFrom = @('192.168.0.225'),
    [switch]$AllowAllSources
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

function Invoke-Icacls {
    param([string[]]$Arguments)
    $output = & icacls.exe @Arguments 2>&1
    if ($LASTEXITCODE -ne 0) {
        throw ("icacls {0} failed with exit code {1}: {2}" -f ($Arguments -join ' '), $LASTEXITCODE, (($output | Out-String).Trim()))
    }
}

if ($env:OS -ne 'Windows_NT') { throw 'This script is for Windows only.' }

# ---- Ensure elevation -------------------------------------------------------
if (-not (Test-IsAdministrator)) {
    if (-not $PSCommandPath) {
        throw 'Run this script from an elevated PowerShell window (Run as Administrator).'
    }
    Write-Host 'Not elevated. Requesting elevation - accept the UAC prompt...'
    $shell = (Get-Process -Id $PID).Path
    $argList = @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass',
        '-File', ('"{0}"' -f $PSCommandPath),
        '-HermesUser', ('"{0}"' -f $HermesUser),
        '-PublicKey', ('"{0}"' -f $PublicKey)
    )
    if ($PublicKeyPath) { $argList += @('-PublicKeyPath', ('"{0}"' -f $PublicKeyPath)) }
    if ($AllowFrom -and $AllowFrom.Count -gt 0) { $argList += @('-AllowFrom', ('"{0}"' -f ($AllowFrom -join ','))) }
    if ($AllowAllSources) { $argList += '-AllowAllSources' }
    Start-Process -FilePath $shell -ArgumentList $argList -Verb RunAs
    exit 0
}

try {
    $osInfo = Get-CimInstance Win32_OperatingSystem
    Write-Step ("Target: {0} - {1} (build {2})" -f $env:COMPUTERNAME, $osInfo.Caption, $osInfo.BuildNumber)

    # ---- 1. OpenSSH Server feature -----------------------------------------
    Write-Step 'OpenSSH Server feature'
    $sshd = Get-Service -Name sshd -ErrorAction SilentlyContinue
    $capability = $null
    $restartNeeded = $false
    if ($sshd) {
        Write-Note ("sshd service already present ({0}); skipping the capability install." -f $sshd.Status)
    } else {
        $capability = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
        if (-not $capability) { throw 'OpenSSH.Server capability was not found on this Windows image.' }
        if ($capability.State -ne 'Installed') {
            Write-Note ("Installing {0} (current state: {1}) - this can take a minute..." -f $capability.Name, $capability.State)
            $addResult = Add-WindowsCapability -Online -Name $capability.Name
            $restartNeeded = [bool]$addResult.RestartNeeded
            if ($restartNeeded) { Write-Warn 'Windows reports a restart is required to finish installing OpenSSH Server. Reboot, then re-run this script.' }
            $capability = Get-WindowsCapability -Online -Name 'OpenSSH.Server*' | Select-Object -First 1
            Write-Note ("Capability state is now: {0}" -f $capability.State)
        } else {
            Write-Note ("Already installed ({0})." -f $capability.Name)
        }
    }
    if (-not $sshd) {
        # The service can take a few seconds to appear after the capability install.
        for ($i = 0; $i -lt 10 -and -not $sshd; $i++) {
            Start-Sleep -Seconds 2
            $sshd = Get-Service -Name sshd -ErrorAction SilentlyContinue
        }
    }
    if (-not $sshd) {
        $sshdExe = Join-Path $env:SystemRoot 'System32\OpenSSH\sshd.exe'
        $exeExists = Test-Path -LiteralPath $sshdExe
        $rebootPending = $false
        if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') { $rebootPending = $true }
        if (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired') { $rebootPending = $true }
        $capState = 'n/a'
        if ($capability) { $capState = $capability.State }
        $detail = @(
            ("capability state: {0}" -f $capState)
            ("sshd.exe present at {0}: {1}" -f $sshdExe, $exeExists)
            ("reboot pending: {0}" -f $rebootPending)
            ("restart flagged by installer: {0}" -f $restartNeeded)
        )
        throw ("sshd service is not present after installing OpenSSH.Server ({0}). Reboot if a restart is pending and re-run this script; if sshd.exe is missing too, remove and re-add 'OpenSSH Server' in Settings > System > Optional features, or run Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0 again." -f ($detail -join '; '))
    }
    Set-Service -Name sshd -StartupType Automatic
    if ($sshd.Status -ne 'Running') { Start-Service -Name sshd; Start-Sleep -Seconds 2 }
    $sshd = Get-Service -Name sshd
    if ($sshd.Status -ne 'Running') { throw ("sshd is not running (status: {0})." -f $sshd.Status) }
    Write-Ok 'sshd is running and set to start automatically.'

    # ---- 2. sshd_config sanity check ---------------------------------------
    Write-Step 'sshd_config check'
    $sshdConfigPath = Join-Path $env:ProgramData 'ssh\sshd_config'
    $configChanged = $false
    if (Test-Path -LiteralPath $sshdConfigPath) {
        $configLines = @(Get-Content -LiteralPath $sshdConfigPath)
        $hasPubkeyNo = $false
        $passwordAuth = 'yes (default)'
        foreach ($line in $configLines) {
            if ($line -match '^\s*PubkeyAuthentication\s+no\b') { $hasPubkeyNo = $true }
            if ($line -match '^\s*PasswordAuthentication\s+(\S+)') { $passwordAuth = $Matches[1] }
        }
        if ($hasPubkeyNo) {
            $backup = "{0}.bak.hermes-{1}" -f $sshdConfigPath, (Get-Date -Format 'yyyyMMddHHmmss')
            Copy-Item -LiteralPath $sshdConfigPath -Destination $backup -Force
            $configLines = @($configLines | ForEach-Object {
                if ($_ -match '^\s*PubkeyAuthentication\s+no\b') { 'PubkeyAuthentication yes' } else { $_ }
            })
            Set-Content -LiteralPath $sshdConfigPath -Value $configLines -Encoding ASCII
            $configChanged = $true
            Write-Ok 'Re-enabled PubkeyAuthentication in sshd_config (backup saved beside it).'
        } else {
            Write-Note 'PubkeyAuthentication is not disabled.'
        }
        Write-Note ("PasswordAuthentication = {0}" -f $passwordAuth)

        $allowUsersLine = $configLines | Where-Object { $_ -match '^\s*AllowUsers\b' } | Select-Object -First 1
        if ($allowUsersLine -and ($allowUsersLine -notmatch ("\b{0}\b" -f [regex]::Escape($HermesUser)))) {
            Write-Warn ("sshd_config has '{0}', which does not include {1}. Add {1} to that line or the account cannot log in over SSH." -f $allowUsersLine.Trim(), $HermesUser)
        }
        if ($configChanged) { Restart-Service -Name sshd; Start-Sleep -Seconds 2 }
    } else {
        Write-Warn ("sshd_config not found at {0}; skipping config check." -f $sshdConfigPath)
    }

    # ---- 3. Dedicated local user ------------------------------------------
    Write-Step ("Local user '{0}'" -f $HermesUser)
    $user = Get-LocalUser -Name $HermesUser -ErrorAction SilentlyContinue
    if (-not $user) {
        $bytes = New-Object 'System.Byte[]' 24
        $rng = [System.Security.Cryptography.RandomNumberGenerator]::Create()
        $rng.GetBytes($bytes)
        $rng.Dispose()
        $plain = ([Convert]::ToBase64String($bytes) -replace '[^A-Za-z0-9]', '') + 'aA1!'
        $secure = New-Object System.Security.SecureString
        foreach ($ch in $plain.ToCharArray()) { $secure.AppendChar($ch) }
        $secure.MakeReadOnly()
        $plain = $null
        New-LocalUser -Name $HermesUser -Password $secure -FullName 'Hermes SSH' `
            -Description 'Hermes SSH account (key-only login)' `
            -AccountNeverExpires -PasswordNeverExpires | Out-Null
        Write-Ok 'Created with a random password that was discarded immediately. Key login only.'
    } else {
        Write-Ok 'Already exists.'
        if (-not $user.Enabled) { Enable-LocalUser -Name $HermesUser; Write-Ok 'Account was disabled; enabled it.' }
    }
    $user = Get-LocalUser -Name $HermesUser
    if (-not $user) { throw ("Could not read back the local user '{0}'." -f $HermesUser) }

    # Standard Users membership only; never Administrators.
    try {
        $usersSid  = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
        $adminsSid = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-544')
        $usersGroup  = Get-LocalGroup -SID $usersSid
        $adminsGroup = Get-LocalGroup -SID $adminsSid

        $inUsers = @(Get-LocalGroupMember -Group $usersGroup) | Where-Object { $_.SID.Value -eq $user.SID.Value }
        if (-not $inUsers) { Add-LocalGroupMember -Group $usersGroup -Member $HermesUser; Write-Ok ("Added '{0}' to the local Users group." -f $HermesUser) }

        $inAdmins = @(Get-LocalGroupMember -Group $adminsGroup) | Where-Object { $_.SID.Value -eq $user.SID.Value }
        if ($inAdmins) {
            Remove-LocalGroupMember -Group $adminsGroup -Member $HermesUser
            Write-Warn ("Removed '{0}' from Administrators. The Hermes account is non-admin by design." -f $HermesUser)
        }
    } catch {
        Write-Warn ("Could not verify group membership: {0}" -f $_.Exception.Message)
    }

    # ---- 4. Authorized key --------------------------------------------------
    Write-Step 'SSH public key'
    $keyLine = $PublicKey.Trim()
    if ($PublicKeyPath) {
        if (-not (Test-Path -LiteralPath $PublicKeyPath)) { throw ("PublicKeyPath not found: {0}" -f $PublicKeyPath) }
        $keyLine = (Get-Content -LiteralPath $PublicKeyPath -Raw).Trim()
    }
    if ($keyLine -notmatch '^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521))\s+\S+') {
        throw 'The public key does not look like an OpenSSH public key line.'
    }
    $keyParts = $keyLine -split '\s+'
    $keyType  = $keyParts[0]
    $keyBlob  = $keyParts[1]
    $keyComment = ''
    if ($keyParts.Count -ge 3) { $keyComment = ($keyParts[2..($keyParts.Count - 1)] -join ' ') }

    $homeDir        = Join-Path (Join-Path $env:SystemDrive 'Users') $HermesUser
    $sshDir         = Join-Path $homeDir '.ssh'
    $authorizedKeys = Join-Path $sshDir 'authorized_keys'
    New-Item -ItemType Directory -Force -Path $sshDir | Out-Null

    $existing = @()
    if (Test-Path -LiteralPath $authorizedKeys) { $existing = @(Get-Content -LiteralPath $authorizedKeys) }
    $already = $false
    foreach ($l in $existing) {
        $f = $l.Trim() -split '\s+'
        if ($f.Count -ge 2 -and $f[1] -eq $keyBlob) { $already = $true }
    }
    if (-not $already) {
        $existing = @($existing) + $keyLine
        [System.IO.File]::WriteAllLines($authorizedKeys, [string[]]$existing, (New-Object System.Text.UTF8Encoding($false)))
        Write-Ok ("Added {0} key ({1}) to {2}" -f $keyType, $keyComment, $authorizedKeys)
    } else {
        Write-Ok ("Key already present in {0}" -f $authorizedKeys)
    }

    # ---- 5. ACLs OpenSSH will accept ---------------------------------------
    Write-Step 'File permissions'
    $sid = $user.SID.Value
    try {
        Invoke-Icacls @($homeDir, '/grant', ("*{0}:(OI)(CI)F" -f $sid))
        Invoke-Icacls @($sshDir, '/inheritance:r', '/grant:r', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F', ("*{0}:(OI)(CI)F" -f $sid))
        Invoke-Icacls @($authorizedKeys, '/inheritance:r', '/grant:r', '*S-1-5-18:F', '*S-1-5-32-544:F', ("*{0}:F" -f $sid))
        try {
            Invoke-Icacls @($sshDir, '/setowner', ("*{0}" -f $sid))
            Invoke-Icacls @($authorizedKeys, '/setowner', ("*{0}" -f $sid))
        } catch {
            Write-Warn ("Could not set owner to {0} (not fatal if the owner is Administrators): {1}" -f $HermesUser, $_.Exception.Message)
        }
        Write-Ok 'ACLs restricted to SYSTEM, Administrators and the Hermes account.'
    } catch {
        Write-Warn ("icacls reported a problem: {0}" -f $_.Exception.Message)
    }

    # ---- 6. Firewall --------------------------------------------------------
    Write-Step 'Windows Firewall (TCP 22 inbound)'
    $ruleName = 'OpenSSH-Server-In-TCP'
    if ($AllowAllSources) { $remote = @('Any') } else { $remote = @($AllowFrom) }
    $rule = Get-NetFirewallRule -Name $ruleName -ErrorAction SilentlyContinue
    if ($rule) {
        Set-NetFirewallRule -Name $ruleName -Enabled True -Direction Inbound -Action Allow -Profile Any -RemoteAddress $remote | Out-Null
    } else {
        New-NetFirewallRule -Name $ruleName -DisplayName 'OpenSSH Server (sshd)' -Enabled True -Direction Inbound `
            -Action Allow -Protocol TCP -LocalPort 22 -Profile Any -RemoteAddress $remote | Out-Null
    }
    $portFilter = Get-NetFirewallRule -Name $ruleName | Get-NetFirewallPortFilter
    if ($portFilter.LocalPort -notcontains '22') {
        Write-Warn ("Rule '{0}' filters LocalPort = {1}, not 22. Check the firewall manually." -f $ruleName, ($portFilter.LocalPort -join ','))
    }
    Write-Ok ("Rule '{0}' allows TCP 22 from: {1}" -f $ruleName, ($remote -join ', '))

    # ---- 7. Summary ---------------------------------------------------------
    $netProfile = Get-NetConnectionProfile | Select-Object -First 1
    Write-Host ''
    Write-Host '================ SUMMARY ================' -ForegroundColor Cyan
    Write-Host ("Machine         : {0}" -f $env:COMPUTERNAME)
    Write-Host ("Account         : {0} (local, non-admin unless group check warned)" -f $HermesUser)
    Write-Host ("sshd            : {0}, Automatic" -f $sshd.Status)
    Write-Host ("Firewall        : TCP 22 allowed from {0}" -f ($remote -join ', '))
    Write-Host ("Authorized key  : {0} {1}" -f $keyType, $keyComment)
    if ($netProfile) { Write-Host ("Network profile : {0} ({1})" -f $netProfile.Name, $netProfile.NetworkCategory) }
    Write-Host ("Key file        : {0}" -f $authorizedKeys)
    Write-Host ''
    Write-Host 'Test from the Hermes server:'
    Write-Host ("  ssh -i ~/.ssh/hermes-remote-windows {0}@<this-PC-ip> hostname" -f $HermesUser)
    Write-Host 'Keep using the existing password login until that succeeds.'
    Write-Host '=========================================' -ForegroundColor Cyan
} catch {
    Write-Host ''
    Write-Host ("FAILED: {0}" -f $_.Exception.Message) -ForegroundColor Red
    exit 1
}
