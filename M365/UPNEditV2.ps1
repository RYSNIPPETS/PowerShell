<#
.SYNOPSIS
    Changes Microsoft Entra user principal names from a CSV file.
.DESCRIPTION
    The CSV must contain UserId and NewUserPrincipalName columns.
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
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Leaf })]
    [string]$Path,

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

$changes = @(Import-Csv -LiteralPath $Path -ErrorAction Stop)
if (-not $changes) { throw "No records were found in '$Path'." }
foreach ($change in $changes) {
    if (-not $change.UserId -or -not $change.NewUserPrincipalName) {
        throw 'Every CSV record must contain UserId and NewUserPrincipalName.'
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
    foreach ($change in $changes) {
        Assert-GraphWriter $TenantId $ExpectedAccount
        Update-MgUser -UserId $change.UserId -UserPrincipalName $change.NewUserPrincipalName -ErrorAction Stop
        [pscustomobject]@{
            UserId               = $change.UserId
            NewUserPrincipalName = $change.NewUserPrincipalName
            Updated              = $true
        }
    }
}
finally {
    if ($ownsConnection) { Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null }
}
