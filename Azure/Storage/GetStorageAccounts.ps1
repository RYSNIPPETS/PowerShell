#Requires -Version 7.4

<#
.SYNOPSIS
    Lists Azure storage accounts and their transport, network and anonymous access settings.
.DESCRIPTION
    Uses Az.Accounts and Az.Storage with the active subscription. Returns one object
    per account by default. No storage keys or connection strings are returned.
.PARAMETER ResourceGroup
    Limit the inventory to this resource group.
.PARAMETER OutputFormat
    Choose Object, Table, Json or Tsv.
.EXAMPLE
    ./GetStorageAccounts.ps1 -ResourceGroup lab -OutputFormat Table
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
$context = Get-AzureScriptContext -Modules 'Az.Storage'
$parameters = @{ DefaultProfile = $context }
if ($ResourceGroup) { $parameters.ResourceGroupName = $ResourceGroup }

$rows = @(
    foreach ($account in Get-AzStorageAccount @parameters) {
        [pscustomobject]@{
            Name                 = $account.StorageAccountName
            ResourceGroup        = $account.ResourceGroupName
            Location             = $account.PrimaryLocation
            Kind                 = $account.Kind
            SKU                  = $account.Sku.Name
            AccessTier           = $account.AccessTier
            HTTPSOnly            = $account.EnableHttpsTrafficOnly
            MinimumTLS           = $account.MinimumTlsVersion
            PublicNetwork        = $account.PublicNetworkAccess
            BlobPublicAccess     = $account.AllowBlobPublicAccess
            NetworkDefaultAction = $account.NetworkRuleSet.DefaultAction
        }
    }
)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
