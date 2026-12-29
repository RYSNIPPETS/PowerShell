#Requires -Version 7.4

<#
.SYNOPSIS
    Previews the Microsoft Learn Ubuntu VM and Nginx exercise in an existing resource group.
.DESCRIPTION
    Lab use only. Requires Az.Accounts, Az.Resources, Az.Network and Az.Compute.
    Execution creates billable resources, generates SSH keys and opens port 22 on
    a public IP. Secure the private key written by New-AzVM. The extension sets
    up Nginx locally on the guest. No inbound HTTP rule is added.

    Use a dedicated test resource group. A failure can leave resources running.
.PARAMETER ResourceGroup
    Existing lab resource group. The VM uses this group's location by default.
.PARAMETER Execute
    Request creation after preview and confirmation. Omit for a read-only preview.
.PARAMETER Yes
    Skip the prompt for reviewed automation. Does not imply Execute.
.EXAMPLE
    ./CreateUbuntuVM.ps1 -ResourceGroup lab -Name my-vm
.EXAMPLE
    ./CreateUbuntuVM.ps1 -ResourceGroup lab -Execute -WhatIf
.LINK
    https://learn.microsoft.com/azure/virtual-machines/linux/quick-create-powershell
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [Alias('ResourceGroupName')]
    [ValidateNotNullOrWhiteSpace()]
    [ValidateScript({ -not [WildcardPattern]::ContainsWildcardCharacters($_) })]
    [string]$ResourceGroup,

    [ValidatePattern('^[a-z0-9](?:[a-z0-9-]{0,62}[a-z0-9])?$')]
    [string]$Name = 'my-vm',

    [ValidateNotNullOrWhiteSpace()]
    [string]$Location,

    [ValidateNotNullOrWhiteSpace()]
    [string]$Size = 'Standard_B2s',

    [ValidateNotNullOrWhiteSpace()]
    [string]$AdminUsername = 'azureuser',

    [switch]$Execute,
    [switch]$Yes
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../Shared/Azure.ps1"

$context = Get-AzureScriptContext -Modules 'Az.Compute', 'Az.Network', 'Az.Resources'
$group = Get-AzResourceGroup -Name $ResourceGroup -DefaultProfile $context
if (-not $group) { throw "Resource group '$ResourceGroup' was not found." }
if (-not $Location) { $Location = $group.Location }
if (Get-AzVM -ResourceGroupName $ResourceGroup -DefaultProfile $context | Where-Object Name -EQ $Name) {
    throw "VM '$Name' already exists. Choose a new name for this exercise."
}

$plan = [pscustomobject]@{
    SubscriptionId = $context.Subscription.Id
    ResourceGroup  = $ResourceGroup
    Name           = $Name
    Location       = $Location
    Image          = 'Ubuntu2204'
    Size           = $Size
    AdminUsername  = $AdminUsername
    Network        = 'Public IP with SSH on port 22'
    Setup          = 'Generate SSH keys and install Nginx using the Linux Custom Script extension'
}
if (-not $Execute) {
    $plan
    Write-Warning 'Preview only. Creating this lab VM with -Execute incurs charges.'
    return
}

$plan | Format-List | Out-Host
if (-not $PSBoundParameters.ContainsKey('Confirm')) { $ConfirmPreference = $Yes ? 'None' : 'High' }
$target = "$($context.Subscription.Id)/$ResourceGroup/$Name"
if (-not $PSCmdlet.ShouldProcess($target, 'Create a billable Ubuntu VM, generate SSH keys and install Nginx')) { return }

# The SSH-key parameter set uses only the username from the credential.
$vm = @{
    ResourceGroupName = $ResourceGroup
    Name              = $Name
    Location          = $Location
    Size              = $Size
    Image             = $plan.Image
    Credential        = [pscredential]::new($AdminUsername, [securestring]::new())
    GenerateSshKey    = $true
    SshKeyName        = "$Name-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
    PublicIpSku       = 'Standard'
    OpenPorts         = 22
    IfNoneMatch       = '*'
    DefaultProfile    = $context
}
New-AzVM @vm -Confirm:$false

# Keep the guest setup visible here instead of downloading a mutable remote script.
$install = @'
apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y nginx &&
printf '<h2>Welcome to Azure! My name is %s.</h2>\n' "$(hostname)" > /var/www/html/index.html
'@
$extension = @{
    ResourceGroupName  = $ResourceGroup
    VMName             = $Name
    Location           = $Location
    Name               = 'CustomScript'
    Publisher          = 'Microsoft.Azure.Extensions'
    ExtensionType      = 'CustomScript'
    TypeHandlerVersion = '2.1'
    ProtectedSettings  = @{ commandToExecute = $install.Replace("`r`n", "`n") }
    DefaultProfile     = $context
}
Set-AzVMExtension @extension
