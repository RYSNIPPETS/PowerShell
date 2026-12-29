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
. "$PSScriptRoot/../Shared/Azure.ps1"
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
