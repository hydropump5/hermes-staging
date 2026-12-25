<#
.SYNOPSIS
    Adds a Windows Defender exclusion for the file(s) Defender recently flagged (e.g. a dev build in Downloads).

.DESCRIPTION
    Staged by Hermes in github.com/hydropump5/hermes-staging.

    Windows Defender exclusions require an elevated PowerShell; this script re-launches itself
    elevated if needed.

    Default mode: reads the last 10 Defender detection records (Get-MpThreatDetection), cleans the
    recorded resource paths (strips file:_ / containerfile:_ prefixes), keeps the ones that still
    exist and are under a Downloads folder, and adds a per-file exclusion (Add-MpPreference
    -ExclusionPath) for each. Nothing wider is excluded.

    Use -Path <file> to exclude one specific file, or -Folder <dir> to exclude a whole folder
    (e.g. a build output directory such as ...\src-tauri\target\release).

    An exclusion does not restore a quarantined file. After this runs, restore it from Windows
    Security > Virus & threat protection > Protection history > Allow on device, or simply
    re-download / rebuild the file.

.PARAMETER Path
    Specific file(s) to exclude.

.PARAMETER Folder
    Specific folder(s) to exclude.

.PARAMETER AllDetections
    Use every recent detection resource, not only ones under Downloads.

.EXAMPLE
    iwr -useb https://cdn.jsdelivr.net/gh/hydropump5/hermes-staging@main/windows/defender-allow-flagged-file.ps1 -OutFile "$env:TEMP\defender-allow-flagged-file.ps1"
    powershell -NoProfile -ExecutionPolicy Bypass -File "$env:TEMP\defender-allow-flagged-file.ps1"
#>
#Requires -Version 5.1
[CmdletBinding()]
param(
    [string[]]$Path = @(),
    [string[]]$Folder = @(),
    [switch]$AllDetections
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

if ($env:OS -ne 'Windows_NT') { throw 'This script is for Windows only.' }

# ---- Ensure elevation -------------------------------------------------------
if (-not (Test-IsAdministrator)) {
    if (-not $PSCommandPath) {
        throw 'Run this script from an elevated PowerShell window (Run as Administrator).'
    }
    Write-Host 'Not elevated. Requesting elevation - accept the UAC prompt...'
    $shell = (Get-Process -Id $PID).Path
    $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', ('"{0}"' -f $PSCommandPath))
    if ($Path.Count -gt 0)   { $argList += @('-Path', ('"{0}"' -f ($Path -join ','))) }
    if ($Folder.Count -gt 0) { $argList += @('-Folder', ('"{0}"' -f ($Folder -join ','))) }
    if ($AllDetections)      { $argList += '-AllDetections' }
    Start-Process -FilePath $shell -ArgumentList $argList -Verb RunAs
    exit 0
}

try {
    Write-Step ("Target: {0}" -f $env:COMPUTERNAME)

    $targets = New-Object System.Collections.Generic.List[string]

    foreach ($p in $Path) {
        if (-not (Test-Path -LiteralPath $p)) { Write-Warn ("Path does not exist: {0}" -f $p); continue }
        $targets.Add((Resolve-Path -LiteralPath $p).Path)
    }
    foreach ($d in $Folder) {
        if (-not (Test-Path -LiteralPath $d)) { Write-Warn ("Folder does not exist: {0}" -f $d); continue }
        $targets.Add((Resolve-Path -LiteralPath $d).Path)
    }

    if ($targets.Count -eq 0) {
        Write-Step 'Recent Defender detections'
        $hits = @(Get-MpThreatDetection -ErrorAction SilentlyContinue | Sort-Object InitialDetectionTime -Descending | Select-Object -First 10)
        if (-not $hits) { Write-Warn 'No Defender detection records found. Re-run with -Path <file> or -Folder <dir>.' }
        $i = 0
        foreach ($h in $hits) {
            $i++
            Write-Note ("[{0}] {1:yyyy-MM-dd HH:mm} ThreatID={2}" -f $i, $h.InitialDetectionTime, $h.ThreatID)
            foreach ($r in @($h.Resources)) { Write-Note ("    {0}" -f $r) }
        }
        $resources = $hits | ForEach-Object { $_.Resources } |
            ForEach-Object { ($_ -replace '^[A-Za-z]+:_', '').Trim() } |
            Where-Object { $_ -and (Test-Path -LiteralPath $_) }
        if (-not $AllDetections) {
            $resources = $resources | Where-Object { $_ -match '(?i)\\Downloads\\' }
        }
        $resources | Sort-Object -Unique | ForEach-Object { $targets.Add($_) }
    }

    $targets = @($targets | Sort-Object -Unique)
    if ($targets.Count -eq 0) {
        Write-Warn 'Nothing to exclude. If Defender flagged a file, re-run with -Path "C:\Users\drewm\Downloads\<file>".'
        exit 1
    }

    Write-Step 'Adding Windows Defender exclusions'
    foreach ($t in $targets) {
        Add-MpPreference -ExclusionPath $t
        Write-Ok ("Excluded: {0}" -f $t)
    }

    Write-Step 'Current Defender exclusion paths'
    $excl = @((Get-MpPreference).ExclusionPath)
    if ($excl.Count -eq 0) { Write-Note '(none reported)' } else { $excl | ForEach-Object { Write-Note ("  {0}" -f $_) } }

    Write-Host ''
    Write-Host 'If Defender quarantined the file, it was not restored by this script:'
    Write-Host '  Windows Security > Virus & threat protection > Protection history > select the item > Allow on device,'
    Write-Host '  or rebuild/re-download the file now that the exclusion exists.'
} catch {
    Write-Host ''
    Write-Host ("FAILED: {0}" -f $_.Exception.Message) -ForegroundColor Red
    exit 1
}
