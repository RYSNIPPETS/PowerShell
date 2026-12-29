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
