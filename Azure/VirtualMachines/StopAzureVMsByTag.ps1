#Requires -Version 7.4

<#
.SYNOPSIS
    Previews running VMs with an exact tag and optionally deallocates them.
.DESCRIPTION
    Uses Az.Accounts, Az.Compute and Az.Network in the active subscription.
    Deallocation interrupts workloads. Storage and networking charges may continue.
    Only previewed VMs that still match when checked again are deallocated.
.PARAMETER Tag
    A case-sensitive KEY=VALUE pair. The value may contain additional equals signs.
.PARAMETER ResourceGroup
    Limits selection to one resource group. Omit to search the current subscription.
.PARAMETER Execute
    Requests deallocation after preview and confirmation. Without this switch the
    script only returns the VM preview.
.PARAMETER Yes
    Skips the confirmation prompt for reviewed automation. Requires -Execute to
    make changes and respects -WhatIf.
.EXAMPLE
    ./StopAzureVMsByTag.ps1 -Tag 'Environment=Lab' -ResourceGroup lab
.EXAMPLE
    ./StopAzureVMsByTag.ps1 -Tag 'Environment=Lab' -ResourceGroup lab -Execute -WhatIf
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [ValidatePattern('^[^=]+=.+$')]
    [string]$Tag,

    [Alias('ResourceGroupName')]
    [ValidateNotNullOrWhiteSpace()]
    [ValidateScript({ -not [WildcardPattern]::ContainsWildcardCharacters($_) })]
    [string]$ResourceGroup,

    [switch]$Execute,
    [switch]$Yes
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

$context = Get-AzureScriptContext -Modules 'Az.Compute', 'Az.Network'
$parameters = @{ DefaultProfile = $context }
if ($ResourceGroup) { $parameters.ResourceGroupName = $ResourceGroup }
$tagKey, $tagValue = $Tag -split '=', 2

function Test-VMTarget {
    param($VM)

    if (-not $VM.Tags) { return $false }
    # Dictionary lookups may ignore case, so compare both strings explicitly.
    foreach ($entry in $VM.Tags.GetEnumerator()) {
        if ([string]::Equals($entry.Key, $tagKey, [StringComparison]::Ordinal) -and
            [string]::Equals($entry.Value, $tagValue, [StringComparison]::Ordinal)) {
            $view = Get-AzVM -ResourceId $VM.Id -Status -DefaultProfile $context
            return $view.Statuses.Code -contains 'PowerState/running'
        }
    }
    return $false
}

$targets = @(
    foreach ($vm in Get-AzVM @parameters) {
        if (-not (Test-VMTarget -VM $vm)) { continue }
        $privateIPs = foreach ($ref in $vm.NetworkProfile.NetworkInterfaces) {
            $nic = Get-AzNetworkInterface -ResourceId $ref.Id -DefaultProfile $context
            $nic.IpConfigurations.PrivateIpAddress
        }
        [pscustomobject]@{
            Name          = $vm.Name
            ResourceGroup = $vm.ResourceGroupName
            Location      = $vm.Location
            Size          = $vm.HardwareProfile.VmSize
            PrivateIPs    = $privateIPs -join ','
            Id            = $vm.Id
            VmId          = $vm.VmId
        }
    }
)
if ($targets.Count -eq 0) {
    Write-Information "No running VMs matched $Tag." -InformationAction Continue
    return
}

$preview = $targets | Select-Object Name, ResourceGroup, Location, Size, PrivateIPs
if (-not $Execute) {
    $preview
    Write-Warning 'Preview only. Use -Execute to request deallocation.'
    return
}

# Send the complete preview to the host before the confirmation prompt.
$preview | Format-Table -AutoSize -Wrap | Out-Host
if (-not $PSBoundParameters.ContainsKey('Confirm')) { $ConfirmPreference = $Yes ? 'None' : 'High' }
$scope = "$($targets.Count) VM(s) in subscription $($context.Subscription.Id) with tag $Tag"
if (-not $PSCmdlet.ShouldProcess($scope, 'Deallocate the listed virtual machines')) { return }

foreach ($target in $targets) {
    $current = Get-AzVM -ResourceId $target.Id -DefaultProfile $context
    if ($current.VmId -ne $target.VmId -or -not (Test-VMTarget -VM $current)) {
        Write-Warning "Skipping $($target.Id) because the VM, tag or power state changed."
        continue
    }
    Stop-AzVM -Id $target.Id -DefaultProfile $context -Force -Confirm:$false
}
