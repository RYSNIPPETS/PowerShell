#Requires -Version 7.4

<#
.SYNOPSIS
    Lists the databases on an Azure SQL logical server.
.DESCRIPTION
    Uses Az.Accounts and Az.Sql to report database status, service objective,
    capacity, size limit, zone redundancy and read scale.
.PARAMETER Server
    Logical server name without the DNS suffix.
.PARAMETER ResourceGroup
    Resource group containing the logical server.
.PARAMETER OutputFormat
    Return PowerShell objects by default, or select Table, Json or Tsv.
.EXAMPLE
    ./GetSQLDatabases.ps1 -Server example-sql -ResourceGroup example-rg
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [Alias('ServerName')]
    [ValidateNotNullOrWhiteSpace()]
    [string]$Server,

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

$context = Get-AzureScriptContext -Modules 'Az.Sql'

$rows = @(
    foreach ($database in Get-AzSqlDatabase -ServerName $Server -ResourceGroupName $ResourceGroup -DefaultProfile $context) {
        [pscustomobject]@{
            Name             = $database.DatabaseName
            Location         = $database.Location
            Status           = $database.Status
            Edition          = $database.Edition
            ServiceObjective = $database.CurrentServiceObjectiveName
            SKU              = $database.SkuName
            Capacity         = $database.Capacity
            MaxSizeBytes     = $database.MaxSizeBytes
            ZoneRedundant    = $database.ZoneRedundant
            ReadScale        = $database.ReadScale?.ToString()
            CreationDate     = $database.CreationDate
        }
    }
)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
