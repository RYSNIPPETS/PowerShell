#Requires -Version 7.4

<#
.SYNOPSIS
    Lists month-to-date Azure costs by service, highest amount first.
.DESCRIPTION
    Uses the current UTC month through today. Cost data can lag behind usage.
    Requires Az.Accounts and Cost Management query access to the selected subscription.
.EXAMPLE
    ./GetMonthToDateCosts.ps1 | Select-Object -First 10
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
$today = [datetime]::UtcNow.Date
$start = $today.AddDays(1 - $today.Day)
$rows = @(Get-AzureCostRow -Context $context -Start $start -End $today -Dimension ServiceName |
        Sort-Object Amount -Descending)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
