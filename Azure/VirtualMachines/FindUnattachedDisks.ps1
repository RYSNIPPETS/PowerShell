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
. "$PSScriptRoot/../Shared/Azure.ps1"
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
