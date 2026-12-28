<#
.SYNOPSIS
    Lists privileged Active Directory accounts and the account settings attackers look for first.
.DESCRIPTION
    Checks one domain. Findings are:
      PrivilegedMember         Member of a privileged group, directly or through nested groups.
      StaleAdminCount          Marked as protected, but no longer in a protected group. These accounts keep special
                               permissions and do not inherit new ones.
      Kerberoastable           User account with a service principal name. Any domain user can request a ticket and
                               try to crack the password offline. Use a long password or a managed service account.
      NoPreauthentication      Anyone can request data to crack the password offline, without signing in.
      UnconstrainedDelegation  Can act as any user who connects to it. Domain controllers are left out.

    Privileged shows whether the account is also a member of a privileged group, which makes a finding urgent.
    Enterprise Admins and Schema Admins exist only in the forest root domain. Members from other domains are not
    followed. An account protected through a group in another domain can appear as StaleAdminCount.

    This script changes nothing.
.EXAMPLE
    ./AuditADAccountsPrivileged.ps1 | Sort-Object Privileged -Descending
.EXAMPLE
    ./AuditADAccountsPrivileged.ps1 -Server contoso.com | Where-Object Finding -EQ 'Kerberoastable'
.LINK
    https://learn.microsoft.com/windows-server/identity/ad-ds/plan/security-best-practices/appendix-c--protected-accounts-and-groups-in-active-directory
#>

#Requires -Modules ActiveDirectory

[CmdletBinding()]
param(
    [string]$Server,

    [pscredential]$Credential
)

$connection = @{ ErrorAction = 'Stop' }
if ($Server) { $connection.Server = $Server }
if ($Credential) { $connection.Credential = $Credential }

$properties = 'sAMAccountName', 'userAccountControl', 'pwdLastSet', 'lastLogonTimestamp', 'servicePrincipalName', 'primaryGroupID', 'objectSid'
$domain = Get-ADDomain @connection

function ConvertFrom-FileTime {
    param([long]$Value)
    if ($Value -gt 0) { [datetime]::FromFileTime($Value) }
}

# Groups that Windows protects, by fixed identifier so that renamed or translated groups are found.
$protectedIds = @(512, 516, 518, 519, 521, 526, 527 | ForEach-Object { "$($domain.DomainSID)-$_" }) + @(544, 548, 549, 550, 551, 552 | ForEach-Object { "S-1-5-32-$_" })
$controllerIds = 516, 521 | ForEach-Object { "$($domain.DomainSID)-$_" }
$groups = @(foreach ($id in $protectedIds + "$($domain.DomainSID)-520") { Get-ADObject @connection -LDAPFilter "(objectSid=$id)" -Properties sAMAccountName, objectSid })
$groups += @(Get-ADObject @connection -LDAPFilter '(&(objectClass=group)(sAMAccountName=DnsAdmins))' -Properties sAMAccountName, objectSid)

$protected = [Collections.Generic.HashSet[string]]::new()
$privileged = @{}
$accounts = @{}
foreach ($group in $groups) {
    $groupId = [string]$group.objectSid
    # LDAP filters need these characters escaped in a distinguished name.
    $name = $group.DistinguishedName -replace '\\', '\5c' -replace '\(', '\28' -replace '\)', '\29' -replace '\*', '\2a'
    # The matching rule follows nested groups. Primary group membership is stored separately.
    $filter = "(&(objectClass=user)(|(memberOf:1.2.840.113556.1.4.1941:=$name)(primaryGroupID=$(($groupId -split '-')[-1]))))"
    if ($groupId -like 'S-1-5-32-*') { $filter = "(&(objectClass=user)(memberOf:1.2.840.113556.1.4.1941:=$name))" }
    foreach ($member in Get-ADObject @connection -LDAPFilter $filter -Properties $properties) {
        $key = $member.DistinguishedName
        if ($groupId -in $protectedIds) { $null = $protected.Add($key) }
        if ($groupId -in $controllerIds) { continue }
        $accounts[$key] = $member
        $privileged[$key] = @($privileged[$key]) + $group.sAMAccountName | Where-Object { $_ }
    }
}

function New-Finding {
    param([string]$Finding, $Account, [string]$Detail)
    [pscustomobject]@{
        Finding           = $Finding
        Account           = $Account.sAMAccountName
        Type              = $Account.ObjectClass
        Enabled           = -not ($Account.userAccountControl -band 0x2)
        Privileged        = $privileged.ContainsKey($Account.DistinguishedName)
        Detail            = $Detail
        PasswordLastSet   = ConvertFrom-FileTime -Value $Account.pwdLastSet
        LastLogon         = ConvertFrom-FileTime -Value $Account.lastLogonTimestamp
        DistinguishedName = $Account.DistinguishedName
    }
}

foreach ($key in $privileged.Keys | Sort-Object) { New-Finding -Finding 'PrivilegedMember' -Account $accounts[$key] -Detail ($privileged[$key] -join ', ') }

foreach ($account in Get-ADObject @connection -LDAPFilter '(&(objectCategory=person)(objectClass=user)(adminCount=1)(!(sAMAccountName=krbtgt)))' -Properties $properties) {
    if (-not $protected.Contains($account.DistinguishedName)) { New-Finding -Finding 'StaleAdminCount' -Account $account -Detail 'adminCount is 1' }
}

$enabled = '(!(userAccountControl:1.2.840.113556.1.4.803:=2))'
foreach ($account in Get-ADObject @connection -LDAPFilter "(&(objectCategory=person)(objectClass=user)(servicePrincipalName=*)$enabled)" -Properties $properties) {
    New-Finding -Finding 'Kerberoastable' -Account $account -Detail (@($account.servicePrincipalName) -join ', ')
}
foreach ($account in Get-ADObject @connection -LDAPFilter "(&(objectClass=user)(userAccountControl:1.2.840.113556.1.4.803:=4194304)$enabled)" -Properties $properties) {
    New-Finding -Finding 'NoPreauthentication' -Account $account -Detail 'Kerberos preauthentication is not required'
}
foreach ($account in Get-ADObject @connection -LDAPFilter "(&(objectClass=user)(userAccountControl:1.2.840.113556.1.4.803:=524288)(!(primaryGroupID=516))(!(primaryGroupID=521))$enabled)" -Properties $properties) {
    New-Finding -Finding 'UnconstrainedDelegation' -Account $account -Detail 'Trusted for delegation to any service'
}
