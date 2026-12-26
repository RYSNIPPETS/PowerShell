<#
.SYNOPSIS
    Removes Microsoft 365 Apps Click-to-Run products with the Office Deployment Tool.
.DESCRIPTION
    Supply setup.exe from a current Office Deployment Tool package. The script intentionally does
    not pin a version-specific download URL.
#>

#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$SetupPath,

    [string]$WorkDirectory = (Join-Path $env:TEMP 'ODT_Uninstall'),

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

$displayLevel = if ($PSBoundParameters.ContainsKey('Silent') -and -not $Silent) { 'Full' } else { 'None' }
$forceShutdown = if ($ForceAppShutdown) { 'TRUE' } else { 'FALSE' }
$configuration = @"
<Configuration>
  <Remove All="TRUE" />
  <Display Level="$displayLevel" AcceptEULA="TRUE" />
  <Property Name="FORCEAPPSHUTDOWN" Value="$forceShutdown" />
</Configuration>
"@

New-Item -ItemType Directory -Path $WorkDirectory -Force -ErrorAction Stop | Out-Null
$configurationPath = Join-Path $WorkDirectory 'RemoveMicrosoft365.xml'
$configuration | Set-Content -LiteralPath $configurationPath -Encoding utf8NoBOM -ErrorAction Stop

$process = Start-Process -FilePath $installer.FullName -ArgumentList '/configure', "`"$configurationPath`"" -Wait -PassThru -ErrorAction Stop
if ($process.ExitCode -notin 0, 3010) {
    throw "Office Deployment Tool failed with exit code $($process.ExitCode)."
}

[pscustomobject]@{
    ExitCode      = $process.ExitCode
    RestartNeeded = $process.ExitCode -eq 3010
    Configuration = $configurationPath
}
