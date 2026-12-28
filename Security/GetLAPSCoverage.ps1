<#
.SYNOPSIS
    Shows which Windows computers in Active Directory have a local administrator password managed by LAPS.
.DESCRIPTION
    Reads the password expiration date of Windows LAPS and of the older Microsoft LAPS. Passwords are never read.
    Status is one of:
      Managed     A password is stored and has not expired.
      Expired     The password should have been changed already. The computer may be offline or LAPS may be failing.
      NotManaged  No expiration date is stored.

    Passwords that Windows LAPS stores in Microsoft Entra ID are not visible here, so those computers appear as
    NotManaged. So do all computers if your account cannot read the LAPS attributes. Disabled computers, cluster
    names and, by default, domain controllers are left out. LastLogon can be up to two weeks behind.

    This script changes nothing.
.EXAMPLE
    ./GetLAPSCoverage.ps1 | Group-Object Status -NoElement
.EXAMPLE
    ./GetLAPSCoverage.ps1 -SearchBase 'OU=Servers,DC=contoso,DC=com' | Where-Object Status -NE 'Managed'
.LINK
    https://learn.microsoft.com/windows-server/identity/laps/laps-overview
#>

#Requires -Modules ActiveDirectory

[CmdletBinding()]
param(
    [string]$SearchBase,

    [string]$Server,

    [pscredential]$Credential,

    [switch]$IncludeDomainControllers
)

$connection = @{ ErrorAction = 'Stop' }
if ($Server) { $connection.Server = $Server }
if ($Credential) { $connection.Credential = $Credential }

# Asking for an attribute that is missing from the schema is an error, so find out which ones exist.
$schema = (Get-ADRootDSE @connection).schemaNamingContext
$attributes = @((Get-ADObject @connection -SearchBase $schema -LDAPFilter '(|(lDAPDisplayName=msLAPS-PasswordExpirationTime)(lDAPDisplayName=ms-Mcs-AdmPwdExpirationTime))' -Properties lDAPDisplayName).lDAPDisplayName | Where-Object { $_ })
if (-not $attributes.Count) { Write-Warning 'The Active Directory schema has no LAPS attributes, so no computer stores a LAPS password there.' }

$query = @{ LDAPFilter = '(&(operatingSystem=Windows*)(!(userAccountControl:1.2.840.113556.1.4.803:=2)))' }
if ($SearchBase) { $query.SearchBase = $SearchBase }
$now = Get-Date

foreach ($computer in Get-ADComputer @connection @query -Properties (@('operatingSystem', 'primaryGroupID', 'lastLogonTimestamp', 'servicePrincipalName') + $attributes) | Sort-Object Name) {
    if (-not $IncludeDomainControllers -and $computer.primaryGroupID -in 516, 521) { continue }
    if (@($computer.servicePrincipalName) -like 'MSClusterVirtualServer/*') { continue }

    $source = $null
    $expires = $null
    foreach ($attribute in 'msLAPS-PasswordExpirationTime', 'ms-Mcs-AdmPwdExpirationTime') {
        if ($attribute -in $attributes -and $computer.$attribute -gt 0) {
            $source = if ($attribute -like 'msLAPS*') { 'Windows LAPS' } else { 'Microsoft LAPS (legacy)' }
            $expires = [datetime]::FromFileTime($computer.$attribute)
            break
        }
    }

    [pscustomobject]@{
        ComputerName      = $computer.Name
        Status            = if (-not $expires) { 'NotManaged' } elseif ($expires -lt $now) { 'Expired' } else { 'Managed' }
        Source            = $source
        PasswordExpires   = $expires
        OperatingSystem   = $computer.operatingSystem
        LastLogon         = if ($computer.lastLogonTimestamp -gt 0) { [datetime]::FromFileTime($computer.lastLogonTimestamp) }
        DistinguishedName = $computer.DistinguishedName
    }
}
