#Requires -Version 7.4

<#
.SYNOPSIS
    Lists Azure RBAC Owner assignments within and inherited by the current subscription.
.DESCRIPTION
    Requires Az.Accounts and Az.Resources. Includes child resource scopes and
    inherited assignments. Custom roles, group expansion and other privileged
    roles are outside this report. Directory permissions affect name resolution.
.EXAMPLE
    ./GetOwnerAssignments.ps1 -OutputFormat Table
#>
[CmdletBinding()]
param(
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

$context = Get-AzureScriptContext -Modules 'Az.Resources'
# Omitting -Scope includes inherited assignments and resources below the subscription.
$rows = @(
    Get-AzRoleAssignment -RoleDefinitionName Owner -DefaultProfile $context | ForEach-Object {
        [pscustomobject]@{
            Principal     = if ($_.SignInName) { $_.SignInName } else { $_.DisplayName }
            PrincipalType = $_.ObjectType
            PrincipalId   = $_.ObjectId
            Role          = $_.RoleDefinitionName
            Scope         = $_.Scope
            Condition     = $_.Condition
        }
    }
)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
