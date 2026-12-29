#Requires -Version 7.4

<#
.SYNOPSIS
    Reviews server-level firewall rules on Azure SQL logical servers.
.DESCRIPTION
    Uses Az.Accounts and Az.Sql to flag the full IPv4 range and the special
    Azure services rule. Other ranges are marked for review. Database rules,
    endpoints, policy and effective connectivity are outside this report.
.PARAMETER ResourceGroup
    Limit the report to this resource group. Omit to include the whole subscription.
.PARAMETER OutputFormat
    Return PowerShell objects by default, or select Table, Json or Tsv.
.EXAMPLE
    ./AuditSQLFirewallRules.ps1 | Where-Object Assessment -eq 'OPEN_TO_INTERNET'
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

$context = Get-AzureScriptContext -Modules 'Az.Sql'

$query = @{ DefaultProfile = $context }
if ($ResourceGroup) { $query.ResourceGroupName = $ResourceGroup }

$rows = @(
    foreach ($server in Get-AzSqlServer @query) {
        $target = @{
            DefaultProfile    = $context
            ResourceGroupName = $server.ResourceGroupName
            ServerName        = $server.ServerName
        }
        foreach ($rule in Get-AzSqlServerFirewallRule @target) {
            $assessment = if ($rule.StartIpAddress -eq '0.0.0.0' -and $rule.EndIpAddress -eq '0.0.0.0') {
                'ALLOW_AZURE_SERVICES'
            }
            elseif ($rule.StartIpAddress -eq '0.0.0.0' -and $rule.EndIpAddress -eq '255.255.255.255') {
                'OPEN_TO_INTERNET'
            }
            else {
                'REVIEW_RANGE'
            }

            [pscustomobject]@{
                Server        = $server.ServerName
                ResourceGroup = $server.ResourceGroupName
                Rule          = $rule.FirewallRuleName
                StartIP       = $rule.StartIpAddress
                EndIP         = $rule.EndIpAddress
                Assessment    = $assessment
            }
        }
    }
)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
