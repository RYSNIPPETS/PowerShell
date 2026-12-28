<#
.SYNOPSIS
    Removes Click-to-Run and Windows Installer (MSI) Office products with the Office Deployment Tool.
.DESCRIPTION
    Supply setup.exe from a current Office Deployment Tool package. RemoveMSI is included only when
    an MSI-based Office installation is detected.
#>

#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$SetupPath,

    [string]$WorkDirectory = (Join-Path $env:TEMP 'ODT_RemoveAll'),

    [switch]$Silent,

    [switch]$ForceAppShutdown,

    [Parameter(DontShow)]
    [switch]$Confirm
)

$ConfirmPreference = 'None'
if ($Confirm) { Write-Verbose 'Confirmation is disabled for unattended execution.' }

$installer = Get-Item -LiteralPath $SetupPath -ErrorAction Stop
if ($installer -isnot [IO.FileInfo] -or $installer.Extension -ne '.exe') { throw 'Choose setup.exe from the Office Deployment Tool.' }
$signature = Get-AuthenticodeSignature -LiteralPath $installer.FullName -ErrorAction Stop
if ($signature.Status -ne 'Valid' -or -not $signature.SignerCertificate -or
    $signature.SignerCertificate.GetNameInfo('SimpleName', $false) -ne 'Microsoft Corporation') {
    throw "$SetupPath needs a valid signature from Microsoft Corporation."
}

$uninstallRoots = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
)
$msiOffice = Get-ChildItem -Path $uninstallRoots -ErrorAction SilentlyContinue |
    ForEach-Object { Get-ItemProperty -LiteralPath $_.PSPath } |
    Where-Object { $_.DisplayName -match '^Microsoft (Office|365)' -and $_.WindowsInstaller -eq 1 }

$removeMsiElement = if ($msiOffice) { '  <RemoveMSI />' } else { '' }
$displayLevel = if ($PSBoundParameters.ContainsKey('Silent') -and -not $Silent) { 'Full' } else { 'None' }
$forceShutdown = if ($ForceAppShutdown) { 'TRUE' } else { 'FALSE' }
$configuration = @"
<Configuration>
  <Remove All="TRUE" />
$removeMsiElement
  <Display Level="$displayLevel" AcceptEULA="TRUE" />
  <Property Name="FORCEAPPSHUTDOWN" Value="$forceShutdown" />
</Configuration>
"@

New-Item -ItemType Directory -Path $WorkDirectory -Force -ErrorAction Stop | Out-Null
$configurationPath = Join-Path $WorkDirectory 'RemoveAllOffice.xml'
$configuration | Set-Content -LiteralPath $configurationPath -Encoding utf8NoBOM -ErrorAction Stop

$process = Start-Process -FilePath $installer.FullName -ArgumentList '/configure', "`"$configurationPath`"" -Wait -PassThru -ErrorAction Stop
if ($process.ExitCode -notin 0, 3010) {
    throw "Office Deployment Tool failed with exit code $($process.ExitCode)."
}

[pscustomobject]@{
    ExitCode          = $process.ExitCode
    RestartNeeded     = $process.ExitCode -eq 3010
    MsiOfficeDetected = [bool]$msiOffice
    Configuration     = $configurationPath
}
