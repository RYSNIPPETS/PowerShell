#Requires -Version 7.4

<#
.SYNOPSIS
    Lists Azure Monitor metric alert rules and their target scopes.
.DESCRIPTION
    Uses Az.Accounts and Az.Monitor to read non-classic metric alert rules.
    Frequency and window are ISO 8601 durations. Scopes are comma-separated.
.PARAMETER ResourceGroup
    Limit the report to this resource group. Omit to include the whole subscription.
.PARAMETER OutputFormat
    Return PowerShell objects by default, or select Table, Json or Tsv.
.EXAMPLE
    ./GetMetricAlerts.ps1 -ResourceGroup example-rg -OutputFormat Json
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
$context = Get-AzureScriptContext -Modules 'Az.Monitor'

$query = @{ DefaultProfile = $context }
if ($ResourceGroup) { $query.ResourceGroupName = $ResourceGroup }

$rows = @(
    foreach ($rule in Get-AzMetricAlertRuleV2 @query) {
        [pscustomobject]@{
            Name          = $rule.Name
            ResourceGroup = $rule.ResourceGroup
            Enabled       = $rule.Enabled
            Severity      = $rule.Severity
            Frequency     = [System.Xml.XmlConvert]::ToString($rule.EvaluationFrequency)
            Window        = [System.Xml.XmlConvert]::ToString($rule.WindowSize)
            AutoMitigate  = $rule.AutoMitigate
            Scopes        = $rule.Scopes -join ','
        }
    }
)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
