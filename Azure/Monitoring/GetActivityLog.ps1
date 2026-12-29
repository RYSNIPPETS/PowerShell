#Requires -Version 7.4

<#
.SYNOPSIS
    Lists recent Azure Activity Log events.
.DESCRIPTION
    Uses Az.Accounts and Az.Monitor to retrieve up to 100 events from the
    past six hours by default. Status and operation labels follow Az.Monitor.
.PARAMETER Hours
    Look back this many hours from the current UTC time.
.PARAMETER MaxEvents
    Maximum number of matching events to return.
.PARAMETER ResourceGroup
    Limit the report to this resource group. Omit to include the whole subscription.
.PARAMETER Status
    Filter by operation status, such as Failed or Succeeded.
.PARAMETER OutputFormat
    Return PowerShell objects by default, or select Table, Json or Tsv.
.EXAMPLE
    ./GetActivityLog.ps1 -Hours 12 -Status Failed -MaxEvents 50
#>
[CmdletBinding()]
param(
    [ValidateRange(1, [int]::MaxValue)]
    [int]$Hours = 6,

    [ValidateRange(1, [int]::MaxValue)]
    [int]$MaxEvents = 100,

    [Alias('ResourceGroupName')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$ResourceGroup,

    [ValidateNotNullOrWhiteSpace()]
    [string]$Status,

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

$end = [datetime]::UtcNow
$query = @{
    DefaultProfile = $context
    StartTime      = $end.AddHours(-$Hours)
    EndTime        = $end
    MaxRecord      = $MaxEvents
    DetailedOutput = $true  # The default field selection omits the event level.
}
if ($ResourceGroup) { $query.ResourceGroupName = $ResourceGroup }
if ($Status) { $query.Status = $Status }

$rows = @(
    foreach ($entry in Get-AzActivityLog @query) {
        [pscustomobject]@{
            Time          = $entry.EventTimestamp
            Level         = [string]$entry.Level
            Status        = $entry.Status
            Operation     = $entry.OperationName
            ResourceGroup = $entry.ResourceGroupName
            ResourceId    = $entry.ResourceId
            Caller        = $entry.Caller
            CorrelationId = $entry.CorrelationId
        }
    }
)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
