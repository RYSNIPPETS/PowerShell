#Requires -Version 7.4

<#
.SYNOPSIS
    Lists Azure load balancers and counts their frontends, backend pools and rules.
.DESCRIPTION
    Uses Az.Accounts and Az.Network in the active subscription. Application Gateway,
    Front Door and Traffic Manager are excluded.
.EXAMPLE
    ./GetLoadBalancers.ps1 -ResourceGroup lab -OutputFormat Json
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

$context = Get-AzureScriptContext -Modules 'Az.Network'
$parameters = @{ DefaultProfile = $context }
if ($ResourceGroup) { $parameters.ResourceGroupName = $ResourceGroup }

$rows = @(
    foreach ($balancer in Get-AzLoadBalancer @parameters) {
        [pscustomobject]@{
            Name          = $balancer.Name
            ResourceGroup = $balancer.ResourceGroupName
            Location      = $balancer.Location
            SKU           = $balancer.Sku.Name
            Tier          = $balancer.Sku.Tier
            Frontends     = $balancer.FrontendIpConfigurations.Count
            BackendPools  = $balancer.BackendAddressPools.Count
            Rules         = $balancer.LoadBalancingRules.Count
            Provisioning  = $balancer.ProvisioningState
        }
    }
)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
