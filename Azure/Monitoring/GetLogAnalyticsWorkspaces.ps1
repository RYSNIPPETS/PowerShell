#Requires -Version 7.4

<#
.SYNOPSIS
    Lists Log Analytics workspaces in the active Azure subscription.
.DESCRIPTION
    Uses Az.Accounts and Az.OperationalInsights to report the SKU, retention,
    daily ingestion quota, public network access and provisioning state.
.PARAMETER ResourceGroup
    Limit the report to this resource group. Omit to include the whole subscription.
.PARAMETER OutputFormat
    Return PowerShell objects by default, or select Table, Json or Tsv.
.EXAMPLE
    ./GetLogAnalyticsWorkspaces.ps1 -OutputFormat Table
#>
[CmdletBinding()]
param(
    [Alias('ResourceGroupName')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$ResourceGroup,

    [Alias('Output')]
    [ValidateSet('Object', 'Table', 'Json', 'Tsv')]
    [string]$OutputFormat = 'Object'
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../Shared/Azure.ps1"
$context = Get-AzureScriptContext -Modules 'Az.OperationalInsights'

$query = @{ DefaultProfile = $context }
if ($ResourceGroup) { $query.ResourceGroupName = $ResourceGroup }

$rows = @(
    foreach ($workspace in Get-AzOperationalInsightsWorkspace @query) {
        [pscustomobject]@{
            Name            = $workspace.Name
            ResourceGroup   = $workspace.ResourceGroupName
            Location        = $workspace.Location
            SKU             = $workspace.Sku
            RetentionDays   = $workspace.RetentionInDays
            DailyQuotaGiB   = $workspace.WorkspaceCapping.DailyQuotaGb
            PublicIngestion = $workspace.PublicNetworkAccessForIngestion
            PublicQuery     = $workspace.PublicNetworkAccessForQuery
            Provisioning    = $workspace.ProvisioningState
        }
    }
)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
