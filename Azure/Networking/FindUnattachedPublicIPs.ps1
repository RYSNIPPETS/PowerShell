#Requires -Version 7.4

<#
.SYNOPSIS
    Finds public IPs without an associated IP configuration or NAT gateway.
.DESCRIPTION
    Uses Az.Accounts to read Azure Resource Manager in the active subscription.
    Review the purpose of each address before considering removal.
.EXAMPLE
    ./FindUnattachedPublicIPs.ps1 -ResourceGroup lab -OutputFormat Table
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
$context = Get-AzureScriptContext

# Read ARM directly because the Az.Network public IP model can omit natGateway.
$scope = "/subscriptions/$($context.Subscription.Id)"
if ($ResourceGroup) { $scope += "/resourceGroups/$([uri]::EscapeDataString($ResourceGroup))" }
$path = "$scope/providers/Microsoft.Network/publicIPAddresses?api-version=2024-05-01"

$rows = @(
    foreach ($address in Get-AzureResourceList -Context $context -Path $path) {
        $properties = $address.properties
        if ($null -ne $properties.ipConfiguration -or $null -ne $properties.natGateway) { continue }
        [pscustomobject]@{
            Name          = $address.name
            ResourceGroup = ($address.id -split '/')[4]
            Location      = $address.location
            IPAddress     = $properties.ipAddress
            SKU           = $address.sku.name
            Allocation    = $properties.publicIPAllocationMethod
            Version       = $properties.publicIPAddressVersion
            Zones         = $address.zones -join ','
        }
    }
)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
