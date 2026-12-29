#Requires -Version 7.4

<#
.SYNOPSIS
    Previews a local directory sync to Azure Blob Storage and optionally applies it.
.DESCRIPTION
    Requires Az.Accounts, AzCopy v10 with PSCRED support on PATH and an Azure
    PowerShell sign-in available to child processes. Use an identity with blob
    data access such as Storage Blob Data Contributor. Targets the standard Blob
    endpoint in the current cloud. Every run starts with an AzCopy dry run.
.PARAMETER Source
    Local directory to upload recursively. Specify a literal path.
.PARAMETER Account
    Storage account name.
.PARAMETER Container
    Destination blob container name.
.PARAMETER Destination
    Optional relative folder inside the container. Omit to sync to the container root.
.PARAMETER Delete
    Include deletion of destination blobs missing from the source under the
    selected folder. An empty source could remove everything in that folder.
.PARAMETER Execute
    Apply the sync after a successful preview. Without this switch no blobs change.
.PARAMETER Yes
    Skip confirmation in reviewed automation. Does not imply Execute.
.EXAMPLE
    ./SyncStorageDirectory.ps1 -Source ./reports -Account labstorage -Container uploads -Destination daily
.EXAMPLE
    ./SyncStorageDirectory.ps1 -Source ./reports -Account labstorage -Container uploads -Execute -WhatIf
.LINK
    https://learn.microsoft.com/azure/storage/common/storage-use-azcopy-authorize-azure-active-directory
#>
[CmdletBinding(SupportsShouldProcess, ConfirmImpact = 'High')]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Source,

    [Parameter(Mandatory)]
    [ValidatePattern('\A[a-z0-9]{3,24}\z', Options = 'None')]
    [string]$Account,

    [Parameter(Mandatory)]
    [ValidatePattern('\A(?:[a-z0-9](?!.*--)[a-z0-9-]{1,61}[a-z0-9]|\$[a-z][a-z0-9-]{1,61})\z', Options = 'None')]
    [string]$Container,

    [ValidateNotNullOrWhiteSpace()]
    [string]$Destination,

    [switch]$Delete,
    [switch]$Execute,
    [switch]$Yes
)

$ErrorActionPreference = 'Stop'

function Get-AzureScriptContext {
    param([string[]]$Modules = @())

    foreach ($moduleName in (@('Az.Accounts') + $Modules)) {
        if (-not (Get-Module -Name $moduleName -ListAvailable)) {
            throw "Missing $moduleName. Install it with Install-PSResource $moduleName -Scope CurrentUser."
        }
    }

    $context = Get-AzContext -ErrorAction Stop
    if (-not ($context.Account.Id -and $context.Tenant.Id -and $context.Subscription.Id)) {
        throw 'Sign in with Connect-AzAccount and select a subscription with Set-AzContext -SubscriptionId <id>.'
    }
    return $context
}

$directory = Get-Item -LiteralPath $Source -Force
if ($directory -isnot [System.IO.DirectoryInfo]) {
    throw "Source must be a filesystem directory. Check '$Source'."
}

$targetPath = $Container
if ($Destination) {
    $segments = $Destination.TrimEnd('/') -split '/'
    if (@($segments -match '^\s*$|^\.\.?$|[\\?#\p{Cc}]').Count) {
        throw 'Use a relative destination with forward slashes and no empty, . or .. segments, query or fragment.'
    }
    $targetPath += '/' + (($segments | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/')
}

$azCopy = Get-Command -Name azcopy -CommandType Application -ErrorAction SilentlyContinue
if (-not $azCopy) { throw 'Install AzCopy v10 with PSCRED support and add azcopy to PATH.' }
$context = Get-AzureScriptContext
$suffix = $context.Environment.StorageEndpointSuffix
if (-not $suffix) { throw 'The active Azure cloud has no storage endpoint suffix.' }
$target = "https://$Account.blob.$suffix/$targetPath"
$deleteDestination = $Delete ? 'true' : 'false'

function Invoke-AzCopySync {
    param([switch]$DryRun)

    # Keep authentication settings local to AzCopy and pass paths as literal arguments.
    $startInfo = [System.Diagnostics.ProcessStartInfo]::new($azCopy.Source)
    $startInfo.UseShellExecute = $false
    $startInfo.Environment['AZCOPY_AUTO_LOGIN_TYPE'] = 'PSCRED'
    $startInfo.Environment['AZCOPY_TENANT_ID'] = $context.Tenant.Id
    $startInfo.Environment['AZCOPY_ACTIVE_DIRECTORY_ENDPOINT'] = $context.Environment.ActiveDirectoryAuthority
    foreach ($argument in 'sync', $directory.FullName, $target, '--recursive=true', "--delete-destination=$deleteDestination") {
        $startInfo.ArgumentList.Add($argument)
    }
    if ($DryRun) { $startInfo.ArgumentList.Add('--dry-run') }

    $process = [System.Diagnostics.Process]::Start($startInfo)
    try {
        $process.WaitForExit()
        if ($process.ExitCode -ne 0) { throw "AzCopy sync failed with exit code $($process.ExitCode)." }
    }
    finally {
        $process.Dispose()
    }
}

Write-Host "Previewing sync from '$($directory.FullName)' to '$target' (delete destination extras = $deleteDestination)."
Invoke-AzCopySync -DryRun
if (-not $Execute) {
    Write-Warning 'Preview only. Supply -Execute to apply this sync.'
    return
}

$action = "Sync files from '$($directory.FullName)'"
if ($Delete) { $action += ' and delete destination blobs absent from the source' }
if (-not $PSBoundParameters.ContainsKey('Confirm')) { $ConfirmPreference = $Yes ? 'None' : 'High' }
if ($PSCmdlet.ShouldProcess($target, $action)) { Invoke-AzCopySync }
