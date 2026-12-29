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
