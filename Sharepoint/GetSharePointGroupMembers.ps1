<#
.SYNOPSIS
    Lists members of SharePoint Online site groups.
#>

#Requires -Version 7.4

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [uri]$SiteUrl,

    [Parameter(Mandatory)]
    [string]$ClientId,

    [string]$Tenant,

    [string]$CertificateThumbprint,

    [string[]]$GroupName
)

$ErrorActionPreference = 'Stop'

function Get-SharePointSdkFile {
    # Never search the working directory or download libraries when a tool runs.
    $folder = $env:SHAREPOINT_SDK_PATH
    if (-not $folder) { $folder = Join-Path $HOME '.sharepoint-sdk' }
    if (-not [IO.Path]::IsPathFullyQualified($folder)) { throw 'SHAREPOINT_SDK_PATH must be an absolute directory.' }
    foreach ($name in 'Microsoft.IdentityModel.Abstractions', 'Microsoft.Bcl.Cryptography', 'Microsoft.Identity.Client',
        'Microsoft.SharePoint.Client.Runtime', 'Microsoft.SharePoint.Client', 'Microsoft.Online.SharePoint.Client.Tenant') {
        [IO.Path]::Combine($folder, "$name.dll")
    }
}

function Import-SharePointSdk {
    $files = Get-SharePointSdkFile
    foreach ($file in $files) {
        if (-not [IO.File]::Exists($file)) {
            throw "Missing $file. Follow the SharePoint Online setup in the README to publish the Microsoft SDK libraries."
        }
    }
    foreach ($file in $files) {
        $null = [Reflection.Assembly]::LoadFrom($file)
    }
}

function Assert-SharePointAddress {
    param([uri]$Url, [switch]$Admin)

    if (-not $Url.IsAbsoluteUri -or $Url.Scheme -ne 'https' -or -not $Url.IsDefaultPort -or
        $Url.UserInfo -or $Url.Query -or $Url.Fragment -or $Url.Host -notmatch '^[a-z0-9][a-z0-9-]*\.sharepoint\.com$') {
        throw 'Enter an HTTPS SharePoint Online site URL under sharepoint.com without credentials, query or fragment.'
    }
    if ($Admin -and ($Url.Host -notlike '*-admin.sharepoint.com' -or $Url.AbsolutePath -ne '/')) {
        throw 'Enter the tenant administration URL, such as https://contoso-admin.sharepoint.com.'
    }
}

function New-SharePointApplication {
    param([string]$ClientId, [string]$Tenant, [string]$CertificateThumbprint)

    if (-not $ClientId -or -not $Tenant -or -not $CertificateThumbprint) {
        throw 'Supply -ClientId, -Tenant and -CertificateThumbprint for certificate authentication.'
    }
    if ($Tenant -notmatch '^[a-z0-9][a-z0-9.-]*$' -or $Tenant -in 'common', 'organizations', 'consumers') {
        throw 'Use a specific tenant ID or domain.'
    }
    $appId = ([guid]$ClientId).ToString()
    Import-SharePointSdk
    $store = [Security.Cryptography.X509Certificates.X509Store]::new('My', 'CurrentUser')
    try {
        $store.Open('ReadOnly, OpenExistingOnly')
        $certs = @($store.Certificates.Find('FindByThumbprint', $CertificateThumbprint, $false) |
            Where-Object { $_.HasPrivateKey -and $_.NotBefore -le (Get-Date) -and $_.NotAfter -gt (Get-Date) })
        if ($certs.Count -ne 1) { throw 'Expected one current certificate with a private key in CurrentUser\My.' }
        [Microsoft.Identity.Client.ConfidentialClientApplicationBuilder]::Create($appId).
            WithAuthority("https://login.microsoftonline.com/$Tenant").WithCertificate($certs[0]).Build()
    }
    finally { $store.Dispose() }
}

function New-SharePointContext {
    param($Application, [uri]$Url, [switch]$Admin)

    Assert-SharePointAddress -Url $Url -Admin:$Admin
    $scopes = [string[]]@("https://$($Url.Host)/.default")
    $context = [Microsoft.SharePoint.Client.ClientContext]::new($Url.AbsoluteUri.TrimEnd('/'))
    $client = $Application
    $context.add_ExecutingWebRequest({
        $ErrorActionPreference = 'Stop'
        $request = $args[1].WebRequestExecutor
        if ($request.WebRequest.RequestUri.GetLeftPart('Authority') -ne $Url.GetLeftPart('Authority')) {
            throw 'The SharePoint request destination changed.'
        }
        $token = $client.AcquireTokenForClient($scopes).ExecuteAsync().GetAwaiter().GetResult()
        if (-not $token.AccessToken) { throw 'Microsoft sign-in did not return a SharePoint access token.' }
        $request.WebRequest.AllowAutoRedirect = $false
        $request.RequestHeaders['Authorization'] = 'Bearer ' + $token.AccessToken
    }.GetNewClosure())
    $context
}

Assert-SharePointAddress $SiteUrl
$application = New-SharePointApplication $ClientId $Tenant $CertificateThumbprint
$context = New-SharePointContext $application $SiteUrl

try {
    $groups = $context.Web.SiteGroups
    if ($GroupName) {
        $groups = foreach ($name in $GroupName) { $context.Web.SiteGroups.GetByName($name) }
    }
    else {
        $context.Load($groups)
        $context.ExecuteQuery()
    }
    foreach ($group in $groups) {
        $context.Load($group)
        $context.Load($group.Users)
        $context.ExecuteQuery()
        foreach ($member in $group.Users) {
            [pscustomobject]@{
                SiteUrl       = $SiteUrl.AbsoluteUri
                GroupName     = $group.Title
                DisplayName   = $member.Title
                LoginName     = $member.LoginName
                Email         = $member.Email
                PrincipalType = $member.PrincipalType
            }
        }
    }
}
finally { $context.Dispose() }
