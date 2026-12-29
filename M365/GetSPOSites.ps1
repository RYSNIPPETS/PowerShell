#Requires -Version 7.4

<#
.SYNOPSIS
    Lists SharePoint Online site collections and optional subsites.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$TenantAdminUrl,

    [string]$ClientId,

    [switch]$UseDeviceLogin,

    [string]$Tenant,

    [string]$CertificateThumbprint,

    [switch]$IncludeOneDriveSites,

    [switch]$IncludeSubwebs,

    [switch]$Detailed,

    [string]$Filter,

    [string]$ExportPath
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

function New-SharePointTenant {
    param($Context)

    [Microsoft.Online.SharePoint.TenantAdministration.Tenant]::new($Context)
}

function Get-SharePointSiteRecord {
    param($Context, [switch]$IncludeOneDrive, [switch]$Detailed, [string]$Filter)

    $admin = New-SharePointTenant $Context
    $options = [Microsoft.Online.SharePoint.TenantAdministration.SPOSitePropertiesEnumerableFilter]::new()
    $options.IncludeDetail = $Detailed.IsPresent
    $options.IncludePersonalSite = if ($IncludeOneDrive) { 'Include' } else { 'Exclude' }
    if ($Filter) { $options.Filter = $Filter }
    $seen = [Collections.Generic.HashSet[string]]::new()
    do {
        $page = $admin.GetSitePropertiesFromSharePointByFilters($options)
        $Context.Load($page)
        $Context.ExecuteQuery()
        $options.StartIndex = $page.NextStartIndexFromSharePoint
        if ($options.StartIndex -and -not $seen.Add($options.StartIndex)) { throw 'SharePoint repeated a site page.' }
        foreach ($site in $page) { $site }
    } while ($options.StartIndex)
}

function Get-SharePointSubweb {
    param($Context, $Web)

    $children = $Web.Webs
    $Context.Load($children)
    $Context.ExecuteQuery()
    foreach ($child in $children) {
        $child.Retrieve([string[]]@('Url', 'Title', 'WebTemplate'))
    }
    if ($children.Count) { $Context.ExecuteQuery() }
    foreach ($child in $children) {
        $child
        Get-SharePointSubweb -Context $Context -Web $child
    }
}

if ($UseDeviceLogin) { throw 'Use certificate authentication for SharePoint.' }
if (-not $ClientId) {
    $ClientId = $env:ENTRAID_APP_ID, $env:ENTRAID_CLIENT_ID, $env:AZURE_CLIENT_ID |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1
}
Assert-SharePointAddress $TenantAdminUrl -Admin
$application = New-SharePointApplication $ClientId $Tenant $CertificateThumbprint
$context = New-SharePointContext $application $TenantAdminUrl -Admin
$rows = [Collections.Generic.List[object]]::new()
try {
    $sites = Get-SharePointSiteRecord -Context $context -IncludeOneDrive:$IncludeOneDriveSites -Detailed:$Detailed -Filter $Filter
    foreach ($site in $sites) {
        $rows.Add([pscustomobject]@{
            EntryType = 'SiteCollection'
            SiteCollectionUrl = $site.Url
            WebUrl = $site.Url
            Title = $site.Title
            Template = $site.Template
            LockState = $site.LockState
        })
        if (-not $IncludeSubwebs) { continue }
        try {
            $childContext = New-SharePointContext $application $site.Url
            try {
                foreach ($web in Get-SharePointSubweb $childContext $childContext.Web) {
                    $rows.Add([pscustomobject]@{
                        EntryType = 'Subweb'
                        SiteCollectionUrl = $site.Url
                        WebUrl = $web.Url
                        Title = $web.Title
                        Template = $web.WebTemplate
                        LockState = $site.LockState
                    })
                }
            }
            finally { $childContext.Dispose() }
        }
        catch { Write-Warning "Failed to enumerate subsites of $($site.Url). $($_.Exception.Message)" }
    }
}
finally { $context.Dispose() }

if ($ExportPath) {
    $exportDirectory = Split-Path -Path $ExportPath -Parent
    if ($exportDirectory -and -not (Test-Path -LiteralPath $exportDirectory)) {
        New-Item -ItemType Directory -Path $exportDirectory -Force | Out-Null
    }

    $rows | Export-Csv -LiteralPath $ExportPath -NoTypeInformation -WarningAction SilentlyContinue -Encoding UTF8
}

$rows
