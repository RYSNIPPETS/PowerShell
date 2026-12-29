#Requires -Version 7.4

<#
.SYNOPSIS
    Finds Azure managed disks in the Unattached state.
.DESCRIPTION
    Uses Az.Accounts and Az.Compute in the active subscription. An unattached disk
    may be a backup or recovery asset. This report does not remove disks.
    DeleteOption is retained for compatibility and is normally empty for
    unattached disks because it describes a VM attachment.
.EXAMPLE
    ./FindUnattachedDisks.ps1 -ResourceGroup lab -OutputFormat Table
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

$context = Get-AzureScriptContext -Modules 'Az.Compute'
$parameters = @{ DefaultProfile = $context }
if ($ResourceGroup) { $parameters.ResourceGroupName = $ResourceGroup }

$rows = @(
    foreach ($disk in Get-AzDisk @parameters) {
        if ($disk.DiskState -ne 'Unattached') { continue }
        [pscustomobject]@{
            Name          = $disk.Name
            ResourceGroup = $disk.ResourceGroupName
            Location      = $disk.Location
            SizeGiB       = $disk.DiskSizeGB
            SKU           = $disk.Sku.Name
            OSType        = $disk.OsType
            Created       = $disk.TimeCreated
            DeleteOption  = $disk.DeleteOption
        }
    }
)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
