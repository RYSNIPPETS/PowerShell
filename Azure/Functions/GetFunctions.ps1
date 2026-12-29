#Requires -Version 7.4

<#
.SYNOPSIS
    Lists functions, bindings, disabled state and invocation URL templates for a Function App.
.DESCRIPTION
    Requires Az.Accounts. Reads function metadata without requesting function keys
    or invoking triggers.
.EXAMPLE
    ./GetFunctions.ps1 -App my-function-app -ResourceGroup lab
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateNotNullOrWhiteSpace()]
    [string]$App,

    [Parameter(Mandatory)]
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
$scope = "/subscriptions/$($context.Subscription.Id)/resourceGroups/$([uri]::EscapeDataString($ResourceGroup))"
$path = "$scope/providers/Microsoft.Web/sites/$([uri]::EscapeDataString($App))/functions?api-version=2024-11-01"
$rows = @(
    foreach ($item in Get-AzureResourceList -Context $context -Path $path) {
        $properties = $item.properties
        [pscustomobject]@{
            Function  = $item.name
            Language  = $properties.language ?? $properties.config.language
            Disabled  = $properties.isDisabled ?? $properties.config.disabled
            Bindings  = $properties.config.bindings.Count
            InvokeURL = $properties.invoke_url_template ?? $properties.invokeUrlTemplate
        }
    }
)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
