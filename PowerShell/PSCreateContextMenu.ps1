<#
.SYNOPSIS
    Adds a Run with PowerShell 7 (Administrator) context-menu command for .ps1 files.
#>

#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    # The Microsoft Store version installs to a folder that changes with each update, so use its fixed alias.
    [string]$PowerShellPath = $(
        if ($PSHOME -like '*\WindowsApps\*') { Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\pwsh.exe' }
        else { Join-Path $PSHOME 'pwsh.exe' }
    ),

    [Parameter(DontShow)]
    [switch]$Confirm
)

$ConfirmPreference = 'None'
if ($Confirm) { Write-Verbose 'Confirmation is disabled for unattended execution.' }

if (-not (Test-Path -LiteralPath $PowerShellPath -PathType Leaf)) {
    throw "PowerShell executable not found at '$PowerShellPath'."
}

$verbPath = 'Registry::HKEY_CLASSES_ROOT\Microsoft.PowerShellScript.1\Shell\RunWithPowerShell7Admin'
$commandPath = Join-Path $verbPath 'Command'
$escapedPowerShellPath = $PowerShellPath.Replace("'", "''")
$command = '"{0}" -NoProfile -Command "Start-Process -FilePath ''{0}'' -ArgumentList ''-NoProfile -File \"%1\"'' -Verb RunAs"' -f $escapedPowerShellPath

$null = New-Item -Path $commandPath -Force
Set-Item -LiteralPath $verbPath -Value 'Run with PowerShell 7 (Administrator)'
Set-Item -LiteralPath $commandPath -Value $command
