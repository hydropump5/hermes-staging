<#
.SYNOPSIS
    Installs OpenSSH Server from Microsoft's Win32-OpenSSH MSI - fallback when the
    Windows 'OpenSSH.Server' optional feature is stuck in InstallPending.

.DESCRIPTION
    Staged by Hermes in github.com/hydropump5/hermes-staging.

    Use this when Get-WindowsCapability reports OpenSSH.Server as InstallPending (or
    installed without sshd.exe) and restarts do not fix it. It does not touch the
    optional-feature state; it installs the same Microsoft OpenSSH server as a standalone
    MSI from the official PowerShell/Win32-OpenSSH GitHub release:

      1. Downloads the latest OpenSSH-Win64-v*.msi from the PowerShell/Win32-OpenSSH
         releases (GitHub API, then direct download).
      2. Installs it silently with msiexec (/qn /norestart).
      3. Locates sshd.exe (C:\Program Files\OpenSSH\sshd.exe or System32\OpenSSH\sshd.exe).
      4. Registers the 'sshd' service with sc.exe if the MSI did not, sets it Automatic
         and starts it.
      5. Prints a summary. The firewall rule + hermes user + key are handled by
         windows/bootstrap-ssh-access.ps1 afterwards.

.PARAMETER MsiPath
    Use a local .msi instead of downloading the latest release.

.EXAMPLE
    iwr -useb https://raw.githubusercontent.com/hydropump5/hermes-staging/main/windows/install-openssh-from-msi.ps1 -OutFile "$env:TEMP\install-openssh-from-msi.ps1"
    powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\install-openssh-from-msi.ps1"
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$MsiPath = ''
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
    if ($MsiPath) { $argList += @('-MsiPath', ('"{0}"' -f $MsiPath)) }
    Start-Process -FilePath $shell -ArgumentList $argList -Verb RunAs
    exit 0
}

try {
    Write-Step ("Target: {0}" -f $env:COMPUTERNAME)

    # ---- 1. Download the MSI ------------------------------------------------
    if (-not $MsiPath) {
        Write-Step 'Downloading OpenSSH-Win64 MSI from PowerShell/Win32-OpenSSH'
        $apiHeaders = @{ 'User-Agent' = 'hermes-staging' }
        $release = Invoke-RestMethod -Uri 'https://api.github.com/repos/PowerShell/Win32-OpenSSH/releases/latest' -Headers $apiHeaders -UseBasicParsing
        $asset = $release.assets | Where-Object { $_.name -match '^OpenSSH-Win64-v.*\.msi$' } | Select-Object -First 1
        if (-not $asset) { throw ("No OpenSSH-Win64 MSI asset found in release '{0}'." -f $release.tag_name) }
        Write-Note ("Release {0}: {1}" -f $release.tag_name, $asset.name)
        $MsiPath = Join-Path $env:TEMP $asset.name
        $ProgressPreference = 'SilentlyContinue'
        Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $MsiPath -UseBasicParsing
        Write-Ok ("Downloaded {0} ({1:N0} bytes)" -f $MsiPath, (Get-Item -LiteralPath $MsiPath).Length)
    } else {
        if (-not (Test-Path -LiteralPath $MsiPath)) { throw ("MsiPath not found: {0}" -f $MsiPath) }
        Write-Note ("Using local MSI: {0}" -f $MsiPath)
    }

    # ---- 2. Silent install --------------------------------------------------
    Write-Step 'Installing the MSI (msiexec /qn /norestart)'
    $msi = Start-Process -FilePath 'msiexec.exe' -ArgumentList @('/i', ('"{0}"' -f $MsiPath), '/qn', '/norestart') -Wait -PassThru
    Write-Note ("msiexec exit code: {0}" -f $msi.ExitCode)
    if (@(0, 3010) -notcontains $msi.ExitCode) {
        throw ("msiexec failed with exit code {0}. Inspect %TEMP% logs or rerun the MSI manually with logging: msiexec /i {1} /qn /l*v %TEMP%\openssh-msi.log" -f $msi.ExitCode, $MsiPath)
    }
    if ($msi.ExitCode -eq 3010) { Write-Warn 'msiexec asked for a restart (3010); continuing, restart later if sshd does not start.' }

    # ---- 3. Locate sshd.exe ------------------------------------------------
    Write-Step 'Checking sshd.exe and the sshd service'
    $candidates = @(
        (Join-Path $env:ProgramFiles 'OpenSSH\sshd.exe')
        (Join-Path $env:SystemRoot 'System32\OpenSSH\sshd.exe')
    )
    $sshdExe = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (-not $sshdExe) {
        throw ("sshd.exe not found after the MSI install. Looked in: {0}" -f ($candidates -join ', '))
    }
    Write-Ok ("sshd.exe: {0}" -f $sshdExe)

    $svc = Get-Service -Name sshd -ErrorAction SilentlyContinue
    if (-not $svc) {
        $r = Invoke-Native 'sc.exe' @('create', 'sshd', 'binPath=', ('"{0}"' -f $sshdExe), 'start=', 'auto', 'DisplayName=', '"OpenSSH SSH Server"')
        Write-Note ("sc.exe create: {0}" -f $r.Output)
        if ($r.ExitCode -ne 0 -and $r.Output -notmatch '1073') {
            throw ("Could not register the sshd service: {0}" -f $r.Output)
        }
        $r = Invoke-Native 'sc.exe' @('description', 'sshd', '"OpenSSH SSH Server (Win32-OpenSSH)"')
        Write-Ok 'Registered the sshd service.'
    } else {
        Write-Ok ("sshd service already exists ({0})." -f $svc.Status)
    }

    Set-Service -Name sshd -StartupType Automatic
    $svc = Get-Service -Name sshd
    if ($svc.Status -ne 'Running') { Start-Service -Name sshd; Start-Sleep -Seconds 2 }
    $svc = Get-Service -Name sshd
    if ($svc.Status -ne 'Running') { throw ("sshd did not start (status: {0}). Check the OpenSSH log in Event Viewer > Applications and Services Logs > OpenSSH." -f $svc.Status) }
    Write-Ok 'sshd is running and set to Automatic.'

    # ---- 4. Summary ---------------------------------------------------------
    Write-Host ''
    Write-Host '================ SUMMARY ================' -ForegroundColor Cyan
    Write-Host ("Machine   : {0}" -f $env:COMPUTERNAME)
    Write-Host ("sshd.exe  : {0}" -f $sshdExe)
    Write-Host ("sshd      : {0}, Automatic" -f $svc.Status)
    Write-Host ''
    Write-Host 'Next: run windows/bootstrap-ssh-access.ps1 again (elevated) to create the hermes'
    Write-Host 'user, install the public key and scope the TCP 22 firewall rule to 192.168.0.225.'
    Write-Host 'Note: the MSI keeps its own sshd_config next to sshd.exe; the bootstrap script only'
    Write-Host 'touches C:\ProgramData\ssh\sshd_config when that file exists.'
    Write-Host '=========================================' -ForegroundColor Cyan
} catch {
    Write-Host ''
    Write-Host ("FAILED: {0}" -f $_.Exception.Message) -ForegroundColor Red
    exit 1
}
