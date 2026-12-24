<#
.SYNOPSIS
    Installs or upgrades to the latest stable PowerShell release on Windows using WinGet.
#>

#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    [Parameter(DontShow)]
    [switch]$Confirm
)

$ConfirmPreference = 'None'
if ($Confirm) { Write-Verbose 'Confirmation is disabled for unattended execution.' }

$winget = Get-Command winget.exe -ErrorAction SilentlyContinue
if (-not $winget) {
    throw 'WinGet is required. Install or update App Installer, then run this script again.'
}

& $winget.Source upgrade --id Microsoft.PowerShell --exact --source winget --accept-package-agreements --accept-source-agreements --silent --disable-interactivity
# WinGet returns this code (0x8A15002B) when the newest version is already installed.
$alreadyCurrent = -1978335189
if ($LASTEXITCODE -notin 0, $alreadyCurrent) {
    # WinGet returns a non-success result when no installed package exists, so try install.
    & $winget.Source install --id Microsoft.PowerShell --exact --source winget --accept-package-agreements --accept-source-agreements --silent --disable-interactivity
}
if ($LASTEXITCODE -notin 0, $alreadyCurrent) {
    throw "WinGet failed with exit code $LASTEXITCODE."
}
