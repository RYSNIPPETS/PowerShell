#Requires -Version 7.4

<#
.SYNOPSIS
    Checks syntax, script help and optional PSScriptAnalyzer diagnostics offline.
.DESCRIPTION
    Parses the Azure tree without running any Azure script or loading Az modules.
    Checks help on each entry point. Uses the repository analyzer settings when
    PSScriptAnalyzer is available.
.EXAMPLE
    ./Azure/Tests/TestAzureScripts.ps1
#>
[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$settings = Join-Path (Split-Path -Parent $root) 'PSScriptAnalyzerSettings.psd1'
$files = @(Get-ChildItem -LiteralPath $root -Recurse -File -Filter '*.ps1')
$failures = [System.Collections.Generic.List[string]]::new()

if (-not (Test-Path -LiteralPath (Join-Path $root 'Shared/Azure.ps1') -PathType Leaf)) {
    $failures.Add('The shared Azure helper is missing.')
}

foreach ($file in $files) {
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$parseErrors)
    foreach ($issue in $parseErrors) {
        $failures.Add("$($file.Name) line $($issue.Extent.StartLineNumber) - $($issue.Message)")
    }
    if ($file.Directory.Name -eq 'Shared' -or $parseErrors) { continue }
    $help = $ast.GetHelpContent()
    if (-not $help.Synopsis -or -not $help.Examples.Count) {
        $failures.Add("$($file.Name) needs a help synopsis and an example.")
    }
}

if (Get-Module -ListAvailable -Name PSScriptAnalyzer) {
    $options = @{ Path = $root; Recurse = $true; Severity = 'Warning', 'Error' }
    if (Test-Path -LiteralPath $settings) { $options.Settings = $settings }
    foreach ($issue in Invoke-ScriptAnalyzer @options) {
        $failures.Add("$($issue.ScriptName) line $($issue.Line) - $($issue.RuleName) - $($issue.Message)")
    }
}
else {
    Write-Warning 'PSScriptAnalyzer is unavailable. Skipped lint checks.'
}

if ($failures.Count) { throw ($failures -join [Environment]::NewLine) }
"Offline checks passed for $($files.Count) PowerShell files."
