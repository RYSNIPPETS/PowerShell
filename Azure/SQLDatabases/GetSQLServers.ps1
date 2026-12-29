#Requires -Version 7.4

<#
.SYNOPSIS
    Lists Azure SQL logical servers and their network and TLS settings.
.DESCRIPTION
    Uses Az.Accounts to read the active subscription through Azure Resource Manager.
    The server list includes the server state omitted by Get-AzSqlServer.
.PARAMETER ResourceGroup
    Limit the report to this resource group. Omit to include the whole subscription.
.PARAMETER OutputFormat
    Return PowerShell objects by default, or select Table, Json or Tsv.
.EXAMPLE
    ./GetSQLServers.ps1 -ResourceGroup example-rg -OutputFormat Table
#>
[CmdletBinding()]
param(
    [Alias('ResourceGroupName')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$ResourceGroup,

    [Alias('Output')]
    [ValidateSet('Object', 'Table', 'Json', 'Tsv')]
    [string]$OutputFormat = 'Object'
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

function Write-AzureReport {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Rows,

        [ValidateSet('Object', 'Table', 'Json', 'Tsv')]
        [string]$OutputFormat = 'Object'
    )

    switch ($OutputFormat) {
        'Object' { $Rows }
        'Table' { $Rows | Format-Table -AutoSize -Wrap }
        'Json' { ConvertTo-Json -InputObject $Rows -Depth 10 -EnumsAsStrings }
        'Tsv' { $Rows | ConvertTo-Csv -Delimiter "`t" -NoTypeInformation -UseQuotes AsNeeded }
    }
}

function Invoke-AzureResourceRequest {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$Path,
        [string]$Payload
    )

    # A continuation URL may be absolute. Keep authentication on this cloud's ARM endpoint.
    $endpoint = [uri]$Context.Environment.ResourceManagerUrl
    $uri = [uri]::new($endpoint, $Path)
    if ($uri.Scheme -ne 'https' -or $uri.Authority -ne $endpoint.Authority -or $uri.UserInfo) {
        throw 'Unexpected Azure Resource Manager endpoint.'
    }

    $request = @{ Path = $uri.PathAndQuery; Method = 'GET'; DefaultProfile = $Context }
    if ($Payload) {
        $request.Method = 'POST'
        $request.Payload = $Payload
    }
    $response = Invoke-AzRestMethod @request -ErrorAction Stop
    if ($response.StatusCode -eq 204) { return }
    if ($response.StatusCode -ne 200) {
        $detail = ($response.Content | ConvertFrom-Json -ErrorAction SilentlyContinue).error.message
        throw "Azure Resource Manager returned HTTP $($response.StatusCode) for $($uri.AbsolutePath). $detail"
    }
    $response.Content | ConvertFrom-Json -Depth 100
}

function Get-AzureResourceList {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$Path
    )

    while ($Path) {
        $page = Invoke-AzureResourceRequest -Context $Context -Path $Path
        if ($null -eq $page.value) { throw 'Azure returned a list response without a value array.' }
        $page.value
        $Path = $page.nextLink
    }
}

$context = Get-AzureScriptContext

$scope = "/subscriptions/$($context.Subscription.Id)"
if ($ResourceGroup) {
    $scope += "/resourceGroups/$([uri]::EscapeDataString($ResourceGroup))"
}
$path = "$scope/providers/Microsoft.Sql/servers?api-version=2025-01-01"
$rows = @(
    foreach ($server in Get-AzureResourceList -Context $context -Path $path) {
        $properties = $server.properties
        [pscustomobject]@{
            Name               = $server.name
            ResourceGroup      = ($server.id -split '/')[4]
            Location           = $server.location
            FQDN               = $properties.fullyQualifiedDomainName
            Admin              = $properties.administratorLogin
            PublicNetwork      = $properties.publicNetworkAccess
            MinimumTLS         = $properties.minimalTlsVersion
            OutboundRestricted = $properties.restrictOutboundNetworkAccess
            State              = $properties.state
        }
    }
)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
