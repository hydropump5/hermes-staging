<#
.SYNOPSIS
    Fixes SSH public-key auth for a local account that has never logged in (no Windows profile yet).

.DESCRIPTION
    Staged by Hermes in github.com/hydropump5/hermes-staging.

    Win32-OpenSSH 10.x does not read a pre-staged C:\Users\<user>\.ssh\authorized_keys for a local
    account that has no profile (no ProfileList entry / NTUSER.DAT): the log only shows
    "Failed publickey for <user>" and DEBUG3 has no "trying public key file" line.
    See PowerShell/Win32-OpenSSH issue #2499.

    Workaround implemented here (no password or interactive logon needed):
      1. Restores sshd_config from its .bak.hermes backup if one exists (removes temporary DEBUG3).
      2. Creates C:\ProgramData\ssh\keys\<HermesUser>\authorized_keys with the Hermes public key
         (copied from C:\Users\<user>\.ssh\authorized_keys when present, otherwise the built-in key)
         and ACLs limited to SYSTEM, Administrators and the Hermes account.
      3. Sets the global sshd_config line to
         AuthorizedKeysFile __PROGRAMDATA__/ssh/keys/%u/authorized_keys .ssh/authorized_keys
         (before any Match block, so it applies to hermes).
      4. Restarts sshd and prints a summary.

.PARAMETER HermesUser
    Account to fix. Default: hermes.

.EXAMPLE
    iwr -useb https://cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/windows/fix-ssh-key-location.ps1 -OutFile "$env:TEMP\fix-ssh-key-location.ps1"
    powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\fix-ssh-key-location.ps1"
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$HermesUser = 'hermes',
    [string]$PublicKey = 'ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIZSO8NEuswmgaRw4eTKpEFYxsqCikBUKFN4UGK19+bf hermes-remote@NASA-PC'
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
    $previous = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $output = & icacls.exe @Arguments 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $previous
    }
    if ($code -ne 0) {
        throw ("icacls {0} failed with exit code {1}: {2}" -f ($Arguments -join ' '), $code, (($output | Out-String).Trim()))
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
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath), '-HermesUser', ('"{0}"' -f $HermesUser))
    Start-Process -FilePath $shell -ArgumentList $argList -Verb RunAs
    exit 0
}

try {
    Write-Step ("Target: {0}" -f $env:COMPUTERNAME)
    $user = Get-LocalUser -Name $HermesUser -ErrorAction SilentlyContinue
    if (-not $user) { throw ("Local user '{0}' does not exist. Run bootstrap-ssh-access.ps1 first." -f $HermesUser) }
    $sid = $user.SID.Value

    # ---- 1. Key file under ProgramData -------------------------------------
    Write-Step 'Key file under C:\ProgramData\ssh\keys'
    $keysRoot = Join-Path (Join-Path $env:ProgramData 'ssh') 'keys'
    $userKeyDir = Join-Path $keysRoot $HermesUser
    New-Item -ItemType Directory -Force -Path $userKeyDir | Out-Null
    $newAk = Join-Path $userKeyDir 'authorized_keys'

    $keyLines = @()
    $oldAk = Join-Path (Join-Path (Join-Path $env:SystemDrive 'Users') $HermesUser) '.ssh\authorized_keys'
    if (Test-Path -LiteralPath $oldAk) {
        $keyLines = @(Get-Content -LiteralPath $oldAk -ErrorAction SilentlyContinue | Where-Object { $_.Trim() -ne '' })
    }
    if ($keyLines.Count -eq 0) { $keyLines = @($PublicKey.Trim()) }
    [System.IO.File]::WriteAllLines($newAk, [string[]]$keyLines, (New-Object System.Text.UTF8Encoding($false)))
    Write-Ok ("Wrote {0} line(s) to {1}" -f $keyLines.Count, $newAk)

    Invoke-Icacls @($keysRoot, '/inheritance:r', '/grant:r', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F', ("*{0}:(OI)(CI)F" -f $sid))
    Invoke-Icacls @($userKeyDir, '/inheritance:r', '/grant:r', '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F', ("*{0}:(OI)(CI)F" -f $sid))
    Invoke-Icacls @($newAk, '/inheritance:r', '/grant:r', '*S-1-5-18:F', '*S-1-5-32-544:F', ("*{0}:F" -f $sid))
    Write-Ok 'ACLs restricted to SYSTEM, Administrators and the Hermes account.'

    # ---- 2. sshd_config -----------------------------------------------------
    Write-Step 'sshd_config'
    $cfg = @((Join-Path $env:ProgramData 'ssh\sshd_config'), (Join-Path $env:ProgramFiles 'OpenSSH\sshd_config'), (Join-Path $env:SystemRoot 'System32\OpenSSH\sshd_config')) |
        Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (-not $cfg) { throw 'No sshd_config found.' }
    Write-Note ("Using {0}" -f $cfg)

    $backup = "$cfg.bak.hermes"
    if (Test-Path -LiteralPath $backup) {
        # .bak.hermes is the pre-debug copy written by the DEBUG3 step; start from it.
        $lines = @(Get-Content -LiteralPath $backup)
        Write-Note 'Starting from the .bak.hermes backup (removes temporary LogLevel DEBUG3).'
    } else {
        Copy-Item -LiteralPath $cfg -Destination $backup -Force
        $lines = @(Get-Content -LiteralPath $cfg)
    }

    $newAkLine = 'AuthorizedKeysFile __PROGRAMDATA__/ssh/keys/%u/authorized_keys .ssh/authorized_keys'
    $out = New-Object System.Collections.Generic.List[string]
    $inMatch = $false
    $done = $false
    foreach ($line in $lines) {
        if ($line -match '^\s*Match\b') {
            if (-not $done) { $out.Add($newAkLine); $done = $true }
            $inMatch = $true
        }
        if (-not $inMatch -and -not $done -and $line -match '^\s*AuthorizedKeysFile\b') {
            $out.Add($newAkLine)
            $done = $true
            continue
        }
        $out.Add($line)
    }
    if (-not $done) { $out.Add($newAkLine) }
    Set-Content -LiteralPath $cfg -Value $out -Encoding ASCII
    Write-Ok ("sshd_config now has: {0}" -f $newAkLine)

    Restart-Service -Name sshd
    Start-Sleep -Seconds 2
    $svc = Get-Service -Name sshd
    if ($svc.Status -ne 'Running') { throw ("sshd did not come back up (status: {0}). Restore {1} and restart sshd." -f $svc.Status, $backup) }
    Write-Ok ("sshd running ({0})" -f $svc.Status)

    Write-Host ''
    Write-Host '================ SUMMARY ================' -ForegroundColor Cyan
    Write-Host ("Key file  : {0}" -f $newAk)
    Write-Host ("Config    : {0}" -f $cfg)
    Write-Host ("Backup    : {0}" -f $backup)
    Write-Host 'Tell Hermes it is done so the SSH login can be retried.'
    Write-Host '=========================================' -ForegroundColor Cyan
} catch {
    Write-Host ''
    Write-Host ("FAILED: {0}" -f $_.Exception.Message) -ForegroundColor Red
    exit 1
}
