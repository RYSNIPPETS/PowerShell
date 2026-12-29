#Requires -Version 7.4

<#
.SYNOPSIS
    Streams live Function App logs until the connection closes or you press Ctrl+C.
.DESCRIPTION
    Requires Az.Accounts, App Service logging and access to the app's Kudu endpoint.
    Availability depends on the hosting plan. This script does not change logging
    settings. Log lines may contain sensitive operational data.
.PARAMETER Provider
    Optional log folder, for example application, http or kudu/trace.
.EXAMPLE
    ./WatchFunctionAppLogs.ps1 -App my-function-app -ResourceGroup lab -Provider application
.LINK
    https://github.com/projectkudu/kudu/wiki/Diagnostic-Log-Stream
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

    [ValidatePattern('^[a-z0-9_-]+(/[a-z0-9_-]+)*$')]
    [string]$Provider
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../Shared/Azure.ps1"

$context = Get-AzureScriptContext
$scope = "/subscriptions/$($context.Subscription.Id)/resourceGroups/$([uri]::EscapeDataString($ResourceGroup))"
$path = "$scope/providers/Microsoft.Web/sites/$([uri]::EscapeDataString($App))?api-version=2024-11-01"
$site = Invoke-AzureResourceRequest -Context $context -Path $path
if (($site.kind -split ',') -notcontains 'functionapp') { throw "'$App' is not a Function App." }

# Use the platform repository hostname, never a custom domain or a redirect.
$scm = $site.properties.hostNameSslStates | Where-Object hostType -EQ 'Repository' | Select-Object -First 1
if ($scm.name -notmatch '^[a-z0-9-]+\.scm\.[a-z0-9.-]+$' -or
    ($scm.name -replace '\.scm\.', '.') -ne $site.properties.defaultHostName) {
    throw 'The Function App did not report a matching Kudu hostname.'
}
$url = "https://$($scm.name)/api/logstream"
if ($Provider) { $url += "/$Provider" }

$token = Get-AzAccessToken -AsSecureString -DefaultProfile $context
$handler = [System.Net.Http.HttpClientHandler]::new()
$handler.AllowAutoRedirect = $false
$client = [System.Net.Http.HttpClient]::new($handler)
$response = $reader = $null
try {
    $client.DefaultRequestHeaders.Authorization = [System.Net.Http.Headers.AuthenticationHeaderValue]::new(
        'Bearer', [System.Net.NetworkCredential]::new('', $token.Token).Password)
    $response = $client.GetAsync($url, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
    [void]$response.EnsureSuccessStatusCode()
    $reader = [System.IO.StreamReader]::new($response.Content.ReadAsStream())
    while ($true) {
        $line = $reader.ReadLineAsync()
        # Let PowerShell handle Ctrl+C even when the stream is idle.
        while (-not $line.IsCompleted) { Start-Sleep -Milliseconds 100 }
        $text = $line.GetAwaiter().GetResult()
        if ($null -eq $text) { break }
        $text
    }
}
finally {
    if ($reader) { $reader.Dispose() }
    if ($response) { $response.Dispose() }
    $client.Dispose()
}
