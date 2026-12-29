#Requires -Version 7.4

<#
.SYNOPSIS
    Lists Function Apps, host names, runtime settings and App Service plans.
.DESCRIPTION
    Requires Az.Accounts. Reads Microsoft.Web sites in the current subscription
    and filters by the functionapp kind. Runtime shows the configured Linux stack
    when available. Use -ResourceGroup to limit the scope.
.EXAMPLE
    ./GetFunctionApps.ps1 -ResourceGroup lab -OutputFormat Table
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
. "$PSScriptRoot/../Shared/Azure.ps1"

$context = Get-AzureScriptContext
$scope = "/subscriptions/$($context.Subscription.Id)"
if ($ResourceGroup) { $scope += "/resourceGroups/$([uri]::EscapeDataString($ResourceGroup))" }
$path = "$scope/providers/Microsoft.Web/sites?api-version=2024-11-01"
$rows = @(
    foreach ($site in Get-AzureResourceList -Context $context -Path $path) {
        if (($site.kind -split ',') -notcontains 'functionapp') { continue }
        $properties = $site.properties
        [pscustomobject]@{
            Name          = $site.name
            ResourceGroup = ($site.id -split '/')[4]
            Location      = $site.location
            State         = $properties.state
            Kind          = $site.kind
            Runtime       = $properties.siteConfig.linuxFxVersion
            HTTPSOnly     = $properties.httpsOnly
            Host          = $properties.defaultHostName
            Plan          = $properties.serverFarmId
        }
    }
)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
