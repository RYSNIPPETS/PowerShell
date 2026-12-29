#Requires -Version 7.4

<#
.SYNOPSIS
    Shows the current Az PowerShell identity, cloud, tenant, subscription and default location.
.DESCRIPTION
    Requires Az.Accounts. Uses the PowerShell *:Location default, then the Azure CLI
    location environment variable or [defaults] entry if configured. The CLI
    location is informational and does not change the active PowerShell context.
.EXAMPLE
    ./GetAzureContext.ps1 | Format-List
#>
[CmdletBinding()]
param(
    [Alias('Output')]
    [ValidateSet('Object', 'Table', 'Json', 'Tsv')]
    [string]$OutputFormat = 'Object'
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../Shared/Azure.ps1"

$context = Get-AzureScriptContext
$location = $PSDefaultParameterValues['*:Location']
if ($location -isnot [string] -or -not $location) { $location = $env:AZURE_DEFAULTS_LOCATION }
if (-not $location) {
    $directory = if ($env:AZURE_CONFIG_DIR) { $env:AZURE_CONFIG_DIR } else { Join-Path $HOME '.azure' }
    $config = Join-Path $directory 'config'
    if (Test-Path -LiteralPath $config -PathType Leaf) {
        $inDefaults = $false
        foreach ($line in Get-Content -LiteralPath $config) {
            if ($line -match '^\s*\[([^\]]+)\]') { $inDefaults = $Matches[1] -eq 'defaults' }
            if ($inDefaults -and $line -match '^\s*location\s*=\s*(.+?)\s*$') {
                $location = $Matches[1]
                break
            }
        }
    }
}

$row = [pscustomobject]@{
    SubscriptionId   = $context.Subscription.Id
    SubscriptionName = $context.Subscription.Name
    TenantId         = $context.Tenant.Id
    Principal        = $context.Account.Id
    PrincipalType    = $context.Account.Type
    Cloud            = $context.Environment.Name
    State            = $context.Subscription.State
    DefaultLocation  = if ($location -and $location -ne 'null') { $location }
}
Write-AzureReport -Rows @($row) -OutputFormat $OutputFormat
