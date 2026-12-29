#Requires -Version 7.4

<#
.SYNOPSIS
    Reports expiry dates for Microsoft Entra application passwords and certificates.
.DESCRIPTION
    Checks all application registrations in the current tenant. The threshold is
    30 days by default, using whole days remaining. Only metadata is reported.
    Requires Az.Accounts, Az.Resources and permission to read Microsoft Graph
    applications, such as Application.Read.All.
.EXAMPLE
    ./AuditAppCredentials.ps1 -Days 60 | Where-Object Assessment -ne 'OK'
#>
[CmdletBinding()]
param(
    [ValidateRange(1, [int]::MaxValue)]
    [int]$Days = 30,

    [Alias('Output')]
    [ValidateSet('Object', 'Table', 'Json', 'Tsv')]
    [string]$OutputFormat = 'Object'
)

$ErrorActionPreference = 'Stop'
. "$PSScriptRoot/../Shared/Azure.ps1"

$context = Get-AzureScriptContext -Modules 'Az.Resources'
$now = [datetimeoffset]::UtcNow
$fields = 'displayName', 'appId', 'passwordCredentials', 'keyCredentials'
$rows = @(
    Get-AzADApplication -Select $fields -DefaultProfile $context | ForEach-Object {
        $app = $_
        foreach ($collection in 'PasswordCredentials', 'KeyCredentials') {
            foreach ($credential in $app.$collection) {
                $expires = $credential.EndDateTime -as [datetimeoffset]
                $remaining = $null
                $assessment = 'UNKNOWN_EXPIRY'
                if ($null -ne $expires) {
                    $expires = $expires.ToUniversalTime()
                    $remaining = [int][math]::Floor(($expires - $now).TotalDays)
                    $assessment = if ($remaining -lt 0) { 'EXPIRED' }
                    elseif ($remaining -le $Days) { 'EXPIRING_SOON' }
                    else { 'OK' }
                }
                [pscustomobject]@{
                    Application    = $app.DisplayName
                    AppId          = $app.AppId
                    CredentialType = if ($collection -eq 'PasswordCredentials') { 'PASSWORD' } else { 'CERTIFICATE' }
                    CredentialId   = $credential.KeyId
                    DisplayName    = $credential.DisplayName ?? '-'
                    Expires        = $expires
                    DaysRemaining  = $remaining
                    Assessment     = $assessment
                }
            }
        }
    } | Sort-Object Expires
)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
