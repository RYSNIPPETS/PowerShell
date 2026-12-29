#Requires -Version 7.4

<#
.SYNOPSIS
    Lists Azure virtual networks, address spaces, subnet counts and peering counts.
.DESCRIPTION
    Uses Az.Accounts and Az.Network in the active subscription. Omit -ResourceGroup
    to include all accessible resource groups.
.EXAMPLE
    ./GetVirtualNetworks.ps1 -ResourceGroup lab -OutputFormat Table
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
    foreach ($network in Get-AzVirtualNetwork @parameters) {
        [pscustomobject]@{
            Name            = $network.Name
            ResourceGroup   = $network.ResourceGroupName
            Location        = $network.Location
            AddressPrefixes = $network.AddressSpace.AddressPrefixes -join ','
            Subnets         = $network.Subnets.Count
            PeeringCount    = $network.VirtualNetworkPeerings.Count
            Provisioning    = $network.ProvisioningState
        }
    }
)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
