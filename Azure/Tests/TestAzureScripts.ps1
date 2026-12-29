#Requires -Version 7.4

<#
.SYNOPSIS
    Checks standalone Azure scripts for missing functions, syntax errors and help offline.
.DESCRIPTION
    Parses the Azure tree without running any Azure script or loading Az modules.
    Checks that each snippet defines the helper functions it calls and does not
    load sibling scripts. Also runs PSScriptAnalyzer when available.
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
$builtins = (Get-Command -Module Microsoft.PowerShell.Core, Microsoft.PowerShell.Management, Microsoft.PowerShell.Utility).Name

foreach ($file in $files) {
    $parseErrors = $null
    $ast = [System.Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$parseErrors)
    foreach ($issue in $parseErrors) {
        $failures.Add("$($file.Name) line $($issue.Extent.StartLineNumber) - $($issue.Message)")
    }
    if ($parseErrors) { continue }
    $help = $ast.GetHelpContent()
    if (-not $help.Synopsis -or -not $help.Examples.Count) {
        $failures.Add("$($file.Name) needs a help synopsis and an example.")
    }
    if ($file.DirectoryName -eq $PSScriptRoot) { continue }

    $functions = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $true)
    $calls = $ast.FindAll({ param($node) $node -is [System.Management.Automation.Language.CommandAst] }, $true)
    foreach ($call in $calls) {
        $name = $call.GetCommandName()
        if ($call.InvocationOperator -eq 'Dot' -or $name -in 'Import-Module', 'Invoke-Expression' -or $name -match '\.psm?1$') {
            $failures.Add("$($file.Name) line $($call.Extent.StartLineNumber) loads external code.")
            continue
        }
        # Az cmdlets are external prerequisites. Custom functions must be local to this file.
        if ($name -in $builtins -or $name -in $functions.Name -or $name -cmatch '^(Get|New|Stop)-Az[A-Z]|^Invoke-AzRestMethod$') { continue }
        $failures.Add("$($file.Name) line $($call.Extent.StartLineNumber) has an unresolved command '$name'.")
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
