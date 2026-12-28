<#
.SYNOPSIS
    Changes one Microsoft Entra user principal name with Microsoft Graph.
.PARAMETER ExpectedAccount
    For an existing Graph connection, supply the signed-in user or app:client-id.
#>

#Requires -Modules Microsoft.Graph.Authentication, Microsoft.Graph.Users

[CmdletBinding()]
param(
    [string]$ClientId,

    [string]$CertificateThumbprint,

    [Parameter(Mandatory)]
    [string]$TenantId,

    [Parameter(Mandatory)]
    [string]$UserId,

    [Parameter(Mandatory)]
    [string]$NewUserPrincipalName,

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

$ownsConnection = $false
if ($ClientId -or $CertificateThumbprint) {
    if (-not ($TenantId -and $ClientId -and $CertificateThumbprint)) { throw 'Supply -TenantId, -ClientId and -CertificateThumbprint together.' }
    Connect-MgGraph -TenantId $TenantId -ClientId $ClientId -CertificateThumbprint $CertificateThumbprint -NoWelcome -ErrorAction Stop | Out-Null
    $ownsConnection = $true
    $ExpectedAccount = "app:$ClientId"
}

try {
    Assert-GraphWriter $TenantId $ExpectedAccount
    Update-MgUser -UserId $UserId -UserPrincipalName $NewUserPrincipalName -ErrorAction Stop
    Get-MgUser -UserId $NewUserPrincipalName -Property Id, DisplayName, UserPrincipalName
}
finally {
    if ($ownsConnection) { Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null }
}
