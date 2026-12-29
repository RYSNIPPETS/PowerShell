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
. "$PSScriptRoot/../Shared/Azure.ps1"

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
