<#
.SYNOPSIS
    Lists Microsoft Entra application secrets and certificates that have expired or expire soon.
.DESCRIPTION
    Checks the client secrets and certificates of every application registration, with the owners to contact.
    -IncludeSaml also checks the signing certificates of enterprise applications that use SAML single sign-on.
    When one of those expires, users can no longer sign in to that application.

    HasNewer is true when the same application has another credential of that type that is valid for longer, so the
    old one can probably be removed. Secret values cannot be read and are never shown.

    Requires Application.Read.All.
    Uses the current Microsoft Graph connection, or connects as an application with a certificate.
    This script changes nothing.
.EXAMPLE
    Connect-MgGraph -Scopes Application.Read.All
    ./GetEntraAppCredentialExpiry.ps1 -Days 60 -IncludeSaml
.EXAMPLE
    ./GetEntraAppCredentialExpiry.ps1 -All | Where-Object LifetimeDays -GT 730
.LINK
    https://learn.microsoft.com/entra/identity/enterprise-apps/tutorial-manage-certificates-for-federated-single-sign-on
#>

#Requires -Modules Microsoft.Graph.Authentication

[CmdletBinding()]
param(
    [ValidateRange(0, 3650)]
    [int]$Days = 30,

    [switch]$IncludeSaml,

    # Return every credential, not only those that expired or expire soon.
    [switch]$All,

    [ValidateNotNullOrEmpty()]
    [string]$TenantId,

    [ValidateNotNullOrEmpty()]
    [string]$ClientId,

    [ValidatePattern('^[0-9A-Fa-f]{40}$')]
    [string]$CertificateThumbprint
)

function Get-GraphItem {
    param([string]$Uri)
    while ($Uri) {
        $page = Invoke-MgGraphRequest -Method GET -Uri $Uri -OutputType PSObject -ErrorAction Stop
        $page.value
        $Uri = $page.'@odata.nextLink'
    }
}

$ownsConnection = $false
try {
    if ($ClientId -or $CertificateThumbprint) {
        if (-not ($TenantId -and $ClientId -and $CertificateThumbprint)) { throw 'TenantId, ClientId and CertificateThumbprint must be used together.' }
        Connect-MgGraph -TenantId $TenantId -ClientId $ClientId -CertificateThumbprint $CertificateThumbprint -NoWelcome -ErrorAction Stop | Out-Null
        $ownsConnection = $true
    }
    else {
        $context = Get-MgContext
        if (-not $context -or ($TenantId -and $context.TenantId -ne $TenantId)) { throw "Connect to the tenant first with Connect-MgGraph -Scopes Application.Read.All, or provide application certificate parameters." }
    }

    $api = 'https://graph.microsoft.com/v1.0'
    $now = [datetime]::UtcNow
    $soon = $now.AddDays($Days)
    $cutoff = if ($All) { [datetime]::MaxValue } else { $soon }

    function Get-CredentialRow {
        param($Application, [string]$Collection, [string]$Type, [object[]]$Entry)
        $dated = @($Entry | Where-Object { $_.endDateTime } | ForEach-Object {
                [pscustomobject]@{ Name = $_.displayName; Id = $_.keyId; Start = $_.startDateTime ? ([datetime]$_.startDateTime).ToUniversalTime() : $null; End = ([datetime]$_.endDateTime).ToUniversalTime() }
            })
        $selected = @($dated | Where-Object { $_.End -le $cutoff })
        if (-not $selected.Count) { return }

        $latest = ($dated | Measure-Object -Property End -Maximum).Maximum
        $owners = @(Get-GraphItem -Uri "$api/$Collection/$($Application.id)/owners?`$select=id,displayName,userPrincipalName" | ForEach-Object { $_.userPrincipalName ?? $_.displayName })
        foreach ($item in $selected) {
            [pscustomobject]@{
                Application   = $Application.displayName
                Type          = $Type
                Status        = if ($item.End -lt $now) { 'Expired' } elseif ($item.End -le $soon) { 'Expiring' } else { 'Valid' }
                DaysRemaining = [int][Math]::Floor(($item.End - $now).TotalDays)
                Expires       = $item.End.ToLocalTime()
                LifetimeDays  = if ($item.Start) { [int][Math]::Round(($item.End - $item.Start).TotalDays) }
                HasNewer      = $latest -gt $item.End
                Credential    = $item.Name
                Owner         = $owners
                AppId         = $Application.appId
                KeyId         = $item.Id
            }
        }
    }

    $(
        foreach ($application in Get-GraphItem -Uri "$api/applications?`$select=id,appId,displayName,passwordCredentials,keyCredentials&`$top=500") {
            Get-CredentialRow -Application $application -Collection 'applications' -Type 'Secret' -Entry $application.passwordCredentials
            Get-CredentialRow -Application $application -Collection 'applications' -Type 'Certificate' -Entry $application.keyCredentials
        }
        if ($IncludeSaml) {
            foreach ($principal in Get-GraphItem -Uri "$api/servicePrincipals?`$select=id,appId,displayName,preferredSingleSignOnMode,keyCredentials&`$top=100") {
                if ($principal.preferredSingleSignOnMode -ne 'saml') { continue }
                # Each signing certificate is stored twice, once to sign and once to verify.
                Get-CredentialRow -Application $principal -Collection 'servicePrincipals' -Type 'SAML' -Entry @($principal.keyCredentials | Where-Object usage -EQ 'Verify')
            }
        }
    ) | Sort-Object Expires
}
finally {
    if ($ownsConnection) { Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null }
}
