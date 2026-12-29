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
. "$PSScriptRoot/../Shared/Azure.ps1"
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
