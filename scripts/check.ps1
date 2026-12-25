<#
.SYNOPSIS
    Parse-checks every PowerShell script in this repository.

.DESCRIPTION
    Runs the PowerShell language parser over windows/*.ps1, scripts/*.ps1 and any other
    .ps1 in the repo. If PSScriptAnalyzer is installed it also reports Error/Warning
    findings other than the style rules this repo ignores (Write-Host, plural nouns).

.EXAMPLE
    pwsh -NoProfile -File scripts/check.ps1
#>
#Requires -Version 5.1
[CmdletBinding()]
param()

$root = Split-Path -Parent $PSScriptRoot
$failed = $false

$files = Get-ChildItem -Path $root -Recurse -Filter '*.ps1' | Sort-Object FullName
foreach ($file in $files) {
    $tokens = $null
    $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$errors) | Out-Null
    if ($errors -and $errors.Count -gt 0) {
        $failed = $true
        Write-Host ("PARSE FAIL {0}" -f $file.FullName) -ForegroundColor Red
        foreach ($e in $errors) {
            Write-Host ("    line {0} col {1}: {2}" -f $e.Extent.StartLineNumber, $e.Extent.StartColumnNumber, $e.Message)
        }
    } else {
        Write-Host ("PARSE OK   {0}" -f $file.FullName) -ForegroundColor Green
    }
}

if (Get-Module -ListAvailable -Name PSScriptAnalyzer) {
    Import-Module PSScriptAnalyzer
    foreach ($file in $files) {
        $findings = Invoke-ScriptAnalyzer -Path $file.FullName -Severity Error, Warning |
            Where-Object { $_.RuleName -notin @('PSAvoidUsingWriteHost', 'PSUseSingularNouns') }
        foreach ($x in $findings) {
            $failed = $true
            Write-Host ("  {0} {1} {2} L{3}: {4}" -f $x.Severity, $x.RuleName, $file.Name, $x.Line, $x.Message) -ForegroundColor Yellow
        }
    }
} else {
    Write-Host 'PSScriptAnalyzer not installed; skipped analyzer pass.'
}

if ($failed) { exit 1 }
Write-Host 'All checks passed.'
