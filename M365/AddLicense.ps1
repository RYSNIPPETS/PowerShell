<#
.SYNOPSIS
    Adds or removes a Microsoft 365 license with Microsoft Graph.
.PARAMETER ExpectedAccount
    For an existing Graph connection, supply the signed-in user or app:client-id.
#>

#Requires -Modules Microsoft.Graph.Authentication, Microsoft.Graph.Identity.DirectoryManagement, Microsoft.Graph.Users.Actions

[CmdletBinding()]
param(
    [string]$ClientId,

    [string]$CertificateThumbprint,

    [Parameter(Mandatory)]
    [string]$UserId,

    [Parameter(Mandatory)]
    [ValidateSet('Add', 'Remove')]
    [string]$Action,

    [Parameter(Mandatory)]
    [string]$SkuPartNumber,

    [string]$TenantId,

    [switch]$UseDeviceCode,

    [switch]$PassThru,

    [string]$ExpectedAccount,

    [Parameter(DontShow)]
    [switch]$Confirm
)

$ConfirmPreference = 'None'
if ($Confirm) { Write-Verbose 'Confirmation is disabled for unattended execution.' }

function Assert-GraphWriter {
    param([string]$ExpectedTenant, [string]$ExpectedAccount)

    $context = Get-MgContext -ErrorAction Stop
    $account = if ($context.AuthType -eq 'AppOnly') {
        if ($context.ClientId) { "app:$($context.ClientId)" }
    }
    else { $context.Account }
    if (-not $ExpectedTenant -or -not $ExpectedAccount -or $context.TenantId -ne $ExpectedTenant -or $account -ne $ExpectedAccount) {
        throw 'Supply the current tenant ID and -ExpectedAccount (user sign-in or app:client-id) before changing Microsoft Graph.'
    }
}

if ($PassThru) { Import-Module Microsoft.Graph.Users -ErrorAction Stop }

if ($UseDeviceCode) { throw 'Use a preauthenticated Graph context or an application certificate.' }
$ownsConnection = $false
if ($ClientId -or $CertificateThumbprint) {
    if (-not ($TenantId -and $ClientId -and $CertificateThumbprint)) { throw 'Supply -TenantId, -ClientId and -CertificateThumbprint together.' }
    Connect-MgGraph -TenantId $TenantId -ClientId $ClientId -CertificateThumbprint $CertificateThumbprint -NoWelcome -ErrorAction Stop | Out-Null
    $ownsConnection = $true
    $ExpectedAccount = "app:$ClientId"
}

try {
    Assert-GraphWriter $TenantId $ExpectedAccount
    $skuMatches = @(Get-MgSubscribedSku -All -ErrorAction Stop | Where-Object SkuPartNumber -EQ $SkuPartNumber)
    if ($skuMatches.Count -ne 1) { throw "Expected one subscribed SKU named '$SkuPartNumber'; found $($skuMatches.Count)." }
    $sku = $skuMatches[0]

    Assert-GraphWriter $TenantId $ExpectedAccount
    if ($Action -eq 'Add') {
        Set-MgUserLicense -UserId $UserId -AddLicenses @(@{ SkuId = $sku.SkuId }) -RemoveLicenses @() -ErrorAction Stop | Out-Null
    }
    else {
        Set-MgUserLicense -UserId $UserId -AddLicenses @() -RemoveLicenses @($sku.SkuId) -ErrorAction Stop | Out-Null
    }

    if ($PassThru) {
        Get-MgUserLicenseDetail -UserId $UserId
    }
}
finally {
    if ($ownsConnection) { Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null }
}
