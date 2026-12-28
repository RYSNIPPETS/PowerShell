<#
.SYNOPSIS
    Lists installed Windows hotfixes or searches for specific KB identifiers.
#>

[CmdletBinding()]
param(
    [Alias('KB')]
    [string[]]$Id,

    [string[]]$ComputerName = @($env:COMPUTERNAME),

    [pscredential]$Credential
)

if (-not $IsWindows) {
    throw 'This script requires Windows.'
}

$parameters = @{ ErrorAction = 'Stop' }
if ($Credential) { $parameters.Credential = $Credential }

$results = foreach ($computer in $ComputerName) {
    try { $hotfixes = @(Get-HotFix @parameters -ComputerName $computer) }
    catch {
        Write-Error -Message "Could not read hotfixes from '$computer': $($_.Exception.Message)" -ErrorAction Continue
        continue
    }
    if (-not $Id) { $hotfixes; continue }

    # Get-HotFix -Id stops at the first missing KB, so filter here and report what is missing.
    $hotfixes | Where-Object HotFixID -In $Id
    foreach ($missing in $Id | Where-Object { $_ -notin $hotfixes.HotFixID }) {
        Write-Warning "$missing is not installed on '$computer'."
    }
}
$results | Sort-Object PSComputerName, InstalledOn -Descending
