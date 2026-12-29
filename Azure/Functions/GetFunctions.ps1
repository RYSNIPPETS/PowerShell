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
. "$PSScriptRoot/../Shared/Azure.ps1"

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
