#Requires -Version 7.4

<#
.SYNOPSIS
    Reports Azure usage costs for the last 14 UTC dates or a specified number of days.
.DESCRIPTION
    Includes today. Cost data can lag and the current day is usually incomplete.
    Requires Az.Accounts and Cost Management query access to the selected subscription.
.EXAMPLE
    ./GetDailyCosts.ps1 -Days 7 -OutputFormat Tsv
#>
[CmdletBinding()]
param(
    [ValidateRange(1, [int]::MaxValue)]
    [int]$Days = 14,

    [Alias('Output')]
    [ValidateSet('Object', 'Table', 'Json', 'Tsv')]
    [string]$OutputFormat = 'Object'
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../Shared/Azure.ps1"

$context = Get-AzureScriptContext
$today = [datetime]::UtcNow.Date
$rows = @(Get-AzureCostRow -Context $context -Start $today.AddDays(1 - $Days) -End $today -Dimension UsageDate)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
