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

function Get-AzureScriptContext {
    param([string[]]$Modules = @())

    foreach ($moduleName in (@('Az.Accounts') + $Modules)) {
        if (-not (Get-Module -Name $moduleName -ListAvailable)) {
            throw "Missing $moduleName. Install it with Install-PSResource $moduleName -Scope CurrentUser."
        }
    }

    $context = Get-AzContext -ErrorAction Stop
    if (-not ($context.Account.Id -and $context.Tenant.Id -and $context.Subscription.Id)) {
        throw 'Sign in with Connect-AzAccount and select a subscription with Set-AzContext -SubscriptionId <id>.'
    }
    return $context
}

function Write-AzureReport {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Rows,

        [ValidateSet('Object', 'Table', 'Json', 'Tsv')]
        [string]$OutputFormat = 'Object'
    )

    switch ($OutputFormat) {
        'Object' { $Rows }
        'Table' { $Rows | Format-Table -AutoSize -Wrap }
        'Json' { ConvertTo-Json -InputObject $Rows -Depth 10 -EnumsAsStrings }
        'Tsv' { $Rows | ConvertTo-Csv -Delimiter "`t" -NoTypeInformation -UseQuotes AsNeeded }
    }
}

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
