#Requires -Version 7.4

<#
.SYNOPSIS
    Reviews anonymous blob access and public network settings by storage account.
.DESCRIPTION
    Requires Az.Accounts, Az.Storage and an Entra identity that can list accounts
    and containers. Accounts with unreadable container settings report INCOMPLETE_DATA.
    This reports configuration only. Policies, firewalls and private endpoints
    can affect actual access.
.PARAMETER ResourceGroup
    Limit the audit to this resource group.
.PARAMETER OutputFormat
    Choose Object, Table, Json or Tsv. The default is Object.
.EXAMPLE
    ./AuditStoragePublicAccess.ps1 -ResourceGroup lab -OutputFormat Tsv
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
        $allowed = $account.AllowBlobPublicAccess ?? 'UNKNOWN'
        $network = $account.PublicNetworkAccess ?? 'UNKNOWN'
        $defaultAction = $account.NetworkRuleSet.DefaultAction ?? 'UNKNOWN'

        try {
            # Use the account's own endpoint, including accounts with DNS zone endpoints.
            if (-not $account.PrimaryEndpoints.Blob) { throw 'No blob endpoint was returned.' }
            $storage = New-AzStorageContext -UseConnectedAccount -StorageAccountName $account.StorageAccountName -BlobEndpoint $account.PrimaryEndpoints.Blob
            if (-not $storage) { throw 'Could not create an Entra storage context.' }
            $public = foreach ($container in Get-AzStorageContainer -Context $storage -DefaultProfile $context) {
                if ($container.PublicAccess -in 'Blob', 'Container') {
                    "$($container.Name)=$($container.PublicAccess)"
                }
            }
            $publicContainers = if ($public) { $public -join ',' } else { 'NONE_FOUND' }
        }
        catch {
            Write-Verbose "Could not read containers for $($account.StorageAccountName). $($_.Exception.Message)"
            $publicContainers = 'UNKNOWN'
        }

        $assessment = if ($publicContainers -eq 'UNKNOWN') {
            'INCOMPLETE_DATA'
        }
        elseif ($publicContainers -ne 'NONE_FOUND') {
            if ($allowed -eq $false) { 'PUBLIC_CONTAINER_CONFIGURATION_BLOCKED_AT_ACCOUNT' }
            else { 'REVIEW_ANONYMOUS_BLOB_ACCESS' }
        }
        elseif ($allowed -ne $false -or $network -ne 'Disabled' -or $defaultAction -ne 'Deny') {
            'REVIEW_ACCOUNT_EXPOSURE'
        }
        else {
            'NO_PUBLIC_CONTAINERS_FOUND'
        }

        [pscustomobject]@{
            Account           = $account.StorageAccountName
            ResourceGroup     = $account.ResourceGroupName
            BlobPublicAllowed = $allowed
            PublicNetwork     = $network
            NetworkDefault    = $defaultAction
            PublicContainers  = $publicContainers
            Assessment        = $assessment
        }
    }
)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
