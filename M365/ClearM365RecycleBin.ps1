<#
.SYNOPSIS
  Empty a SharePoint or OneDrive recycle bin, or permanently delete Entra ID recycled objects.
.DESCRIPTION
    For SharePoint, use PowerShell 7.4 or later and supply -ClientId, -Tenant and -CertificateThumbprint.
    Use the site collection root URL. Review both stages before using -ItemId or -All.
    With -PurgeDeletedUsers supply -Tenant and -ExpectedAccount. Review the returned users,
    then pass -ItemId for a subset or -All for the entire list. Tenant-level site removal also requires -All.
.PARAMETER ExpectedAccount
    For an existing Graph connection, supply the signed-in user or app:client-id.
#>
[CmdletBinding()]
param(
    [string]$SharePointSiteUrl,
    [string]$TenantAdminUrl,
    [switch]$TenantLevel,
    [switch]$All,
    [switch]$PurgeDeletedUsers,
    [switch]$ForceDeviceCode,
    [string]$Tenant,
    [string]$CertificateThumbprint,
    [guid[]]$ItemId,
    [switch]$InteractiveSelection,
    [string]$ClientId,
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

function Confirm-SharePointWeb {
    param($Context, [uri]$Url)

    $Context.Web.Retrieve([string[]]@('Url'))
    $Context.Site.Retrieve([string[]]@('Url'))
    $Context.ExecuteQuery()
    if (-not $Context.Web.Url -or ([uri]$Context.Web.Url).AbsoluteUri.TrimEnd('/') -ne $Url.AbsoluteUri.TrimEnd('/')) {
        throw "The connection resolved to '$($Context.Web.Url)' instead of '$Url'."
    }
    # The recycle bin belongs to the whole site collection, even for a subsite context.
    if (-not $Context.Site.Url -or ([uri]$Context.Site.Url).AbsoluteUri.TrimEnd('/') -ne $Url.AbsoluteUri.TrimEnd('/')) {
        throw 'Use the site collection root URL for recycle bin operations.'
    }
}

function Get-SharePointDeletedSiteRecord {
    param($Context, $Admin)

    $cursor = [NullString]::Value # PowerShell converts ordinary $null to an empty string, which SharePoint rejects.
    $seen = [Collections.Generic.HashSet[string]]::new()
    do {
        $page = $Admin.GetDeletedSitePropertiesFromSharePoint($cursor)
        $Context.Load($page)
        $Context.ExecuteQuery()
        $cursor = $page.NextStartIndexFromSharePoint
        if ($cursor -and -not $seen.Add($cursor)) { throw 'SharePoint repeated a deleted site page.' }
        foreach ($site in $page) { $site }
    } while ($cursor)
}

function Wait-SharePointOperation {
    param($Context, $Operation)

    $timer = [Diagnostics.Stopwatch]::StartNew()
    $Context.Load($Operation)
    $Context.ExecuteQuery()
    while (-not $Operation.IsComplete) {
        if ($Operation.HasTimedout -or $timer.Elapsed.TotalMinutes -ge 5) {
            throw 'SharePoint did not confirm completion. Check the site state before retrying.'
        }
        Start-Sleep -Milliseconds ([math]::Clamp([int]$Operation.PollingInterval, 500, 10000))
        $Operation.RefreshLoad()
        $Context.ExecuteQuery()
    }
    if ($Operation.HasTimedout) { throw 'The SharePoint operation timed out. Check the site state before retrying.' }
}

function Get-SharePointRecycleItem {
    param($Context)

    $ids = [Collections.Generic.HashSet[guid]]::new()
    foreach ($stage in 'FirstStageRecycleBin', 'SecondStageRecycleBin') {
        $cursor = $null
        $seen = [Collections.Generic.HashSet[string]]::new()
        do {
            $page = $Context.Site.GetRecycleBinItems($cursor, 200, $false, 'DeletedDate', $stage)
            $Context.Load($page)
            $Context.ExecuteQuery()
            $cursor = $page.PagingInfo
            if ($cursor -and -not $seen.Add($cursor)) { throw 'SharePoint repeated a recycle bin page.' }
            foreach ($item in $page) {
                if (-not $item.Id -or $item.Id -eq [guid]::Empty) { throw 'A recycle bin item is missing its ID.' }
                if ($ids.Add($item.Id)) { $item }
            }
        } while ($cursor)
    }
}

function Select-RecycleBinItem {
    param(
        [Parameter(Mandatory)]
        [object[]]$Items
    )

    if (Get-Command -Name Out-GridView -ErrorAction SilentlyContinue) {
        $selectedRows = @(
            $Items | Select-Object Id, ItemType, LeafName, DirName, DeletedByName, DeletedDate |
                Out-GridView -PassThru -Title 'Select recycle bin items to clear'
        )
        return @($Items | Where-Object { $_.Id -in $selectedRows.Id })
    }

    $indexedItems = for ($index = 0; $index -lt $Items.Count; $index++) {
        [pscustomobject]@{
            Index       = $index
            ItemType    = $Items[$index].ItemType
            Name        = $Items[$index].LeafName
            Directory   = $Items[$index].DirName
            DeletedBy   = $Items[$index].DeletedByName
            DeletedDate = $Items[$index].DeletedDate
        }
    }

    $indexedItems | Select-Object -First 25 | Format-Table -AutoSize | Out-Host
    Write-Host 'Out-GridView is unavailable, so the first 25 items are shown above.'

    $selection = Read-Host 'Enter comma-separated indexes to clear, or press Enter to cancel'
    if ([string]::IsNullOrWhiteSpace($selection)) {
        return @()
    }

    $indexes = foreach ($part in $selection -split ',') {
        $index = 0
        if (-not [int]::TryParse($part.Trim(), [ref]$index) -or $index -lt 0 -or $index -ge [math]::Min(25, $Items.Count)) {
            throw 'Choose only displayed indexes. Use -ItemId for other entries. Nothing was deleted.'
        }
        $index
    }
    foreach ($index in $indexes | Sort-Object -Unique) { $Items[$index] }
}

if ($All -and ($PSBoundParameters.ContainsKey('ItemId') -or $InteractiveSelection)) { throw 'Choose either -All or selected items.' }
if ($PurgeDeletedUsers) {
    if ($TenantLevel -or $SharePointSiteUrl -or $TenantAdminUrl -or $InteractiveSelection) { throw 'Choose Entra users or SharePoint items separately.' }
    if (-not (Get-Command Connect-MgGraph -ErrorAction SilentlyContinue)) {
        throw 'Microsoft Graph PowerShell is required. Install it before using -PurgeDeletedUsers.'
    }

    if ($ForceDeviceCode) { throw 'Supply a preauthenticated Microsoft Graph context for -PurgeDeletedUsers.' }
    Assert-GraphWriter $Tenant $ExpectedAccount
    $deletedUsers = @(Get-MgDirectoryDeletedItemAsUser -All -ErrorAction Stop)
    if ($ItemId) {
        $deletedUsers = @($deletedUsers | Where-Object { [guid]$_.Id -in $ItemId })
        if ($deletedUsers.Count -ne @($ItemId | Sort-Object -Unique).Count) { throw 'One or more IDs did not match a deleted user. Nothing changed.' }
    }
    elseif (-not $All) { $deletedUsers; return }
    if (-not $deletedUsers) { Write-Output 'No deleted users were found.'; return }

    foreach ($user in $deletedUsers) {
        Assert-GraphWriter $Tenant $ExpectedAccount
        Remove-MgDirectoryDeletedItem -DirectoryObjectId $user.Id -Confirm:$false -ErrorAction Stop
    }
    Write-Output "Permanently deleted $($deletedUsers.Count) users."
    return
}

if ($PSVersionTable.PSVersion -lt [version]'7.4') { throw 'SharePoint operations require PowerShell 7.4 or later.' }
if (-not $ClientId) {
    $ClientId = $env:ENTRAID_APP_ID, $env:ENTRAID_CLIENT_ID, $env:AZURE_CLIENT_ID |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -First 1
}
if ($ForceDeviceCode) { throw 'Use certificate authentication for SharePoint.' }
if ($TenantLevel) {
    if (-not $TenantAdminUrl -or $SharePointSiteUrl -or $ItemId -or $InteractiveSelection) {
        throw 'Supply -TenantAdminUrl alone for deleted sites. Add -All to permanently delete the listed sites.'
    }
    Assert-SharePointAddress $TenantAdminUrl -Admin
    $application = New-SharePointApplication $ClientId $Tenant $CertificateThumbprint
    $context = New-SharePointContext $application $TenantAdminUrl -Admin
    try {
        Confirm-SharePointWeb $context $TenantAdminUrl
        $admin = New-SharePointTenant $context
        $items = @(Get-SharePointDeletedSiteRecord $context $admin)
        if (-not $items) { Write-Output 'Tenant recycle bin is empty.'; return }
        if (-not $All) {
            $items | Select-Object Url, SiteId, DeletionTime, DaysRemaining, StorageMaximumLevel
            return
        }
        foreach ($item in $items) {
            Assert-SharePointAddress $item.Url
            if (-not $item.SiteId -or $item.SiteId -eq [guid]::Empty) { throw 'A deleted site is missing its ID. Nothing was deleted.' }
        }
        foreach ($item in $items) {
            Wait-SharePointOperation $context ($admin.RemoveDeletedSitePreferId($item.Url, $item.SiteId))
        }
        if (Get-SharePointDeletedSiteRecord $context $admin) { throw 'Deleted sites remain in the tenant recycle bin.' }
        Write-Output 'Tenant recycle bin cleared.'
        return
    }
    finally { $context.Dispose() }
}

if (-not $SharePointSiteUrl -or $TenantAdminUrl) { throw 'Provide -SharePointSiteUrl or use -TenantLevel with -TenantAdminUrl.' }
if ($ItemId -and $InteractiveSelection) { throw 'Choose either -ItemId or -InteractiveSelection.' }
Assert-SharePointAddress $SharePointSiteUrl
$application = New-SharePointApplication $ClientId $Tenant $CertificateThumbprint
$context = New-SharePointContext $application $SharePointSiteUrl
try {
    Confirm-SharePointWeb $context $SharePointSiteUrl
    $items = @(Get-SharePointRecycleItem $context)
    if (-not $items) { Write-Output 'Site recycle bin is empty.'; return }
    if ($All) { $selected = $items }
    elseif ($ItemId) {
        $wanted = [Collections.Generic.HashSet[guid]]::new($ItemId)
        $selected = @($items | Where-Object { $wanted.Contains($_.Id) })
        if ($selected.Count -ne $wanted.Count) { throw 'One or more requested IDs were not found in the selected site.' }
    }
    elseif ($InteractiveSelection) { $selected = @(Select-RecycleBinItem -Items $items) }
    else {
        $items | Select-Object Id, ItemType, LeafName, DirName, DeletedByName, DeletedDate, ItemState, Size
        return
    }
    if (-not $selected) { Write-Output 'No recycle bin items were selected.'; return }

    # Delete only the enumerated IDs, including when -All was chosen.
    foreach ($item in $selected) {
        $context.Site.RecycleBin.GetById($item.Id).DeleteObject()
        $context.ExecuteQuery()
    }
    if ($All) {
        if (Get-SharePointRecycleItem $context) { throw 'Items remain in the site recycle bin.' }
        Write-Output 'Site recycle bin cleared.'
    }
    else { Write-Output 'Selected recycle bin items cleared.' }
}
finally { $context.Dispose() }
