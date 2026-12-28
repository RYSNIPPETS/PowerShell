<#
.SYNOPSIS
    Shows each Entra user’s registered methods and MFA capability, administrators first.
.DESCRIPTION
    Rates each user by the best sign-in method they have registered:
      PhishingResistant  Passkey, security key, Windows Hello for Business or macOS platform credential.
      Strong             Microsoft Authenticator, one-time passcode app or token, or external method.
      Weak               Text message or phone call only.
      None               No multifactor method.

    IsMfaCapable reports whether policy allows a registered MFA method. It does not show enforcement. WeakAlternative is true
    when a user with a better method can still fall back to a phone. Certificate-based authentication is not in
    this data, so users who rely on it can appear as None.

    Microsoft leaves disabled users out of this data and refreshes it about once a day. Requires AuditLog.Read.All
    and Microsoft Entra ID P1 or P2. A signed-in user also needs a role such as Reports Reader.
    Uses the current Microsoft Graph connection, or connects as an application with a certificate.
    This script changes nothing.
.PARAMETER GapsOnly
    Include users without confirmed MFA capability, users rated Weak or None and administrators without a phishing-resistant method.
.EXAMPLE
    Connect-MgGraph -Scopes AuditLog.Read.All
    ./GetEntraMFAReport.ps1 -GapsOnly
.EXAMPLE
    ./GetEntraMFAReport.ps1 | Group-Object IsAdmin, Rating -NoElement
.LINK
    https://learn.microsoft.com/entra/identity/authentication/howto-authentication-methods-activity
#>

#Requires -Modules Microsoft.Graph.Authentication

[CmdletBinding()]
param(
    [switch]$GapsOnly,

    [switch]$ExcludeGuests,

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
        if (-not $context -or ($TenantId -and $context.TenantId -ne $TenantId)) { throw "Connect to the tenant first with Connect-MgGraph -Scopes AuditLog.Read.All, or provide application certificate parameters." }
    }

    $order = 'None', 'Weak', 'Strong', 'PhishingResistant'
    Get-GraphItem -Uri 'https://graph.microsoft.com/v1.0/reports/authenticationMethods/userRegistrationDetails?$top=999' | ForEach-Object {
        $methods = @($_.methodsRegistered | Where-Object { $_ })
        $phone = @($methods -match '^(?:(?:mobile|alternateMobile|office)Phone|mobileSMS|mobileCall|alternateMobileCall|sms)$')
        $rating = if ($methods -match '^(?:fido|passKey|windowsHello|macOsSecureEnclave)') { 'PhishingResistant' }
        elseif ($methods -match '^(?:microsoftAuthenticator|.*OneTimePasscode$|externalAuthMethod$|appNotification$|appCode$)') { 'Strong' }
        elseif ($phone.Count) { 'Weak' }
        else { 'None' }

        [pscustomobject]@{
            UserPrincipalName = $_.userPrincipalName
            DisplayName       = $_.userDisplayName
            IsAdmin           = [bool]$_.isAdmin
            UserType          = $_.userType
            Rating            = $rating
            WeakAlternative   = $phone.Count -gt 0 -and $rating -in 'Strong', 'PhishingResistant'
            Methods           = $methods
            DefaultMethod     = $_.userPreferredMethodForSecondaryAuthentication ?? $_.defaultMfaMethod
            IsMfaCapable      = $_.isMfaCapable
            LastUpdated       = $_.lastUpdatedDateTime
        }
    } | Where-Object {
        (-not $ExcludeGuests -or $_.UserType -ne 'guest') -and
        (-not $GapsOnly -or $_.IsMfaCapable -ne $true -or $_.Rating -in 'None', 'Weak' -or ($_.IsAdmin -and $_.Rating -ne 'PhishingResistant'))
    } | Sort-Object @{ Expression = 'IsAdmin'; Descending = $true }, { $order.IndexOf($_.Rating) }, UserPrincipalName
}
finally {
    if ($ownsConnection) { Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null }
}
