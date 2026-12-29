#Requires -Version 7.4

<#
.SYNOPSIS
    Lists Azure virtual machines, their power states and assigned IP addresses.
.DESCRIPTION
    Uses Az.Accounts, Az.Compute and Az.Network in the active subscription.
    The identity must be able to read each VM's instance view, network interfaces
    and associated public IPs, including those in other resource groups.
.EXAMPLE
    ./GetAzureVMs.ps1 -ResourceGroup lab -OutputFormat Table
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

$context = Get-AzureScriptContext -Modules 'Az.Compute', 'Az.Network'
$parameters = @{ DefaultProfile = $context }
if ($ResourceGroup) { $parameters.ResourceGroupName = $ResourceGroup }

$rows = @(
    foreach ($vm in Get-AzVM @parameters) {
        # A bulk Get-AzVM -Status can omit power states in large subscriptions.
        $view = Get-AzVM -ResourceId $vm.Id -Status -DefaultProfile $context
        $power = $view.Statuses | Where-Object Code -Like 'PowerState/*' | Select-Object -First 1
        $configs = @(
            foreach ($ref in $vm.NetworkProfile.NetworkInterfaces) {
                $nic = Get-AzNetworkInterface -ResourceId $ref.Id -DefaultProfile $context
                $nic.IpConfigurations
            }
        )
        $publicIPs = foreach ($config in $configs) {
            if (-not $config.PublicIpAddress.Id) { continue }
            $parts = $config.PublicIpAddress.Id -split '/'
            $address = Get-AzPublicIpAddress -ResourceGroupName $parts[4] -Name $parts[-1] -DefaultProfile $context
            if ($address.IpAddress) { $address.IpAddress }
        }

        [pscustomobject]@{
            Name          = $vm.Name
            ResourceGroup = $vm.ResourceGroupName
            Location      = $vm.Location
            Size          = $vm.HardwareProfile.VmSize
            PowerState    = $power.DisplayStatus
            PrivateIPs    = $configs.PrivateIpAddress -join ','
            PublicIPs     = $publicIPs -join ','
            OSType        = $vm.StorageProfile.OsDisk.OsType
        }
    }
)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
