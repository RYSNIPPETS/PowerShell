#Requires -Modules Microsoft.Graph.Authentication, Microsoft.Graph.Users.Actions

<#
.SYNOPSIS
    Sends email through Microsoft Graph using delegated or application authentication.
.PARAMETER ExpectedAccount
    For an existing Graph connection, supply the signed-in user or app:client-id.
#>

[CmdletBinding(DefaultParameterSetName = 'ExistingContext')]
param(
    [Parameter(Mandatory)]
    [string]$TenantId,

    [Parameter(Mandatory, ParameterSetName = 'ClientSecret')]
    [Parameter(Mandatory, ParameterSetName = 'Certificate')]
    [string]$ClientId,

    [Parameter(Mandatory, ParameterSetName = 'ClientSecret')]
    [securestring]$ClientSecret,

    [Parameter(Mandatory, ParameterSetName = 'Certificate')]
    [string]$CertificateThumbprint,

    [Parameter(Mandatory)]
    [string]$SenderUserPrincipalName,

    [Parameter(Mandatory)]
    [mailaddress[]]$To,

    [mailaddress[]]$Cc,

    [Parameter(Mandatory)]
    [string]$Subject,

    [Parameter(Mandatory)]
    [AllowEmptyString()]
    [string]$Body,

    [ValidateSet('Text', 'HTML')]
    [string]$BodyType = 'HTML',

    [string[]]$AttachmentPath,

    [bool]$SaveToSentItems = $true,

    [switch]$UseDeviceCode,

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

$connectParameters = @{ TenantId = $TenantId; NoWelcome = $true }
switch ($PSCmdlet.ParameterSetName) {
    'ClientSecret' {
        $connectParameters.ClientSecretCredential = [pscredential]::new($ClientId, $ClientSecret)
    }
    'Certificate' {
        $connectParameters.ClientId = $ClientId
        $connectParameters.CertificateThumbprint = $CertificateThumbprint
    }
    default {
        if ($UseDeviceCode) { throw 'Use application authentication or an existing Graph context.' }
        Assert-GraphWriter $TenantId $ExpectedAccount
    }
}

$toRecipients = @($To | ForEach-Object { @{ EmailAddress = @{ Address = $_.Address } } })
$ccRecipients = @($Cc | Where-Object { $_ } | ForEach-Object { @{ EmailAddress = @{ Address = $_.Address } } })
$attachments = @($AttachmentPath | Where-Object { $_ } | ForEach-Object {
        $file = Get-Item -LiteralPath $_ -ErrorAction Stop
        $contentType = switch ($file.Extension.ToLowerInvariant()) {
            '.csv' { 'text/csv' }
            '.html' { 'text/html' }
            '.jpg' { 'image/jpeg' }
            '.jpeg' { 'image/jpeg' }
            '.png' { 'image/png' }
            '.pdf' { 'application/pdf' }
            '.txt' { 'text/plain' }
            '.xlsx' { 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' }
            '.zip' { 'application/zip' }
            default { 'application/octet-stream' }
        }
        @{
            '@odata.type' = '#microsoft.graph.fileAttachment'
            Name          = $file.Name
            ContentType   = $contentType
            ContentBytes  = [Convert]::ToBase64String([IO.File]::ReadAllBytes($file.FullName))
        }
    })

if ($PSCmdlet.ParameterSetName -ne 'ExistingContext') {
    Connect-MgGraph @connectParameters -ErrorAction Stop | Out-Null
    $ExpectedAccount = "app:$ClientId"
}
try {
    $message = @{
        Subject      = $Subject
        Body         = @{ ContentType = $BodyType; Content = $Body }
        ToRecipients = $toRecipients
    }
    if ($ccRecipients.Count -gt 0) { $message.CcRecipients = $ccRecipients }
    if ($attachments.Count -gt 0) { $message.Attachments = $attachments }

    Assert-GraphWriter $TenantId $ExpectedAccount
    Send-MgUserMail -UserId $SenderUserPrincipalName -Message $message -SaveToSentItems:$SaveToSentItems -ErrorAction Stop
}
finally {
    if ($PSCmdlet.ParameterSetName -ne 'ExistingContext') { Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null }
}
