<#
.SYNOPSIS
    Finds Active Directory accounts and computers that still depend on RC4 for Kerberos.
.DESCRIPTION
    Microsoft is turning RC4 off by default in Kerberos, so accounts that depend on it can stop working. This
    script checks the encryption settings of enabled accounts. Findings are:
      RC4Only            The account's setting allows RC4 but not AES.
      RC4Allowed         The account's setting allows both. An attacker can ask for the weaker ticket.
      DESAllowed         The account's setting allows DES, which current Windows versions no longer support.
      PasswordBeforeAES  The password may predate AES support in the domain, so the account may have no AES keys.
                         Changing the password creates them.

    PasswordBeforeAES compares the password date with the creation date of the Read-only Domain Controllers group,
    which appears with the first Windows Server 2008 domain controller. It is a good indicator, not proof.

    -IncludeEvents also reads the domain controllers' event logs through PowerShell remoting:
      RC4Ticket   Events 4768 and 4769. A ticket was issued with RC4. Needs Kerberos auditing.
      KDCWarning  System events 201 to 209. The domain controller reported an RC4 dependency.

    This script changes nothing.
.EXAMPLE
    ./AuditKerberosRC4Usage.ps1
.EXAMPLE
    ./AuditKerberosRC4Usage.ps1 -IncludeEvents -Days 14 | Export-Csv ./rc4.csv
.LINK
    https://learn.microsoft.com/windows-server/security/kerberos/detect-remediate-rc4-kerberos
#>

#Requires -Modules ActiveDirectory

[CmdletBinding()]
param(
    [string]$Server,

    [pscredential]$Credential,

    [switch]$IncludeEvents,

    [ValidateRange(1, 365)]
    [int]$Days = 7,

    # Newest events to read for each source on each domain controller.
    [ValidateRange(1, 1000000)]
    [int]$MaxEvents = 50000
)

$connection = @{ ErrorAction = 'Stop' }
if ($Server) { $connection.Server = $Server }
if ($Credential) { $connection.Credential = $Credential }

function New-Finding {
    param([string]$Finding, [string]$Account, [string]$Type, [string]$Detail, [Nullable[datetime]]$PasswordLastSet, [string]$Source, [string]$Client, $Count, $LastSeen)
    [pscustomobject]@{
        Finding = $Finding; Account = $Account; Type = $Type; Detail = $Detail; PasswordLastSet = $PasswordLastSet
        Source = $Source; Client = $Client; Count = $Count; LastSeen = $LastSeen
    }
}

$domain = Get-ADDomain @connection
$aesSince = (Get-ADGroup @connection -Identity "$($domain.DomainSID)-521" -Properties whenCreated).whenCreated

# Enabled users, computers and managed service accounts. krbtgt is disabled, but its keys protect every ticket.
$filter = '(&(objectClass=user)(|(!(userAccountControl:1.2.840.113556.1.4.803:=2))(sAMAccountName=krbtgt)))'
$properties = 'sAMAccountName', 'msDS-SupportedEncryptionTypes', 'pwdLastSet'
foreach ($account in Get-ADObject @connection -LDAPFilter $filter -Properties $properties) {
    $types = [int]$account.'msDS-SupportedEncryptionTypes'
    $passwordDate = if ($account.pwdLastSet -gt 0) { [datetime]::FromFileTime($account.pwdLastSet) }
    $common = @{ Account = $account.sAMAccountName; Type = $account.ObjectClass; PasswordLastSet = $passwordDate; Source = 'Directory' }

    # Bits 0x1 and 0x2 are DES, 0x4 is RC4, and 0x8 and 0x10 are AES.
    $detail = 'msDS-SupportedEncryptionTypes is 0x{0:X}' -f $types
    if ($types -band 0x4) { New-Finding @common -Finding $(if ($types -band 0x18) { 'RC4Allowed' } else { 'RC4Only' }) -Detail $detail }
    if ($types -band 0x3) { New-Finding @common -Finding 'DESAllowed' -Detail $detail }
    if ($passwordDate -and $passwordDate -lt $aesSince) { New-Finding @common -Finding 'PasswordBeforeAES' -Detail "Password is older than $($aesSince.ToString('yyyy-MM-dd'))" }
}
if (-not $IncludeEvents) { return }

# Domain controllers run this block in Windows PowerShell 5.1, so only the grouped rows cross the network.
$eventScript = {
    param([int]$Days, [int]$MaxEvents)

    $window = "TimeCreated[timediff(@SystemTime) <= $([long]$Days * 86400000)]"
    $queries = @(
        @{ Log = 'Security'; Filter = "*[System[(EventID=4768 or EventID=4769) and $window] and EventData[Data[@Name='TicketEncryptionType']='0x17' or Data[@Name='TicketEncryptionType']='0x18']]" }
        @{ Log = 'System'; Filter = "*[System[Provider[@Name='Microsoft-Windows-Kerberos-Key-Distribution-Center' or @Name='KDCSVC' or @Name='Kdcsvc'] and EventID>=201 and EventID<=209 and $window]]" }
    )
    $groups = @{}
    foreach ($query in $queries) {
        $read = 0
        try {
            Get-WinEvent -LogName $query.Log -FilterXPath $query.Filter -MaxEvents $MaxEvents -ErrorAction Stop | ForEach-Object {
                $read++
                $values = @($_.Properties | ForEach-Object { [string]$_.Value })
                $row = switch ($_.Id) {
                    4768 { 'RC4Ticket', $values[0], 'Sign-in ticket', ($values[9] -replace '^::ffff:') }
                    4769 { 'RC4Ticket', $values[2], "Service ticket requested by $($values[0])", ($values[6] -replace '^::ffff:') }
                    default { 'KDCWarning', $null, "Event $($_): $(($values | Where-Object { $_ }) -join ', ')", $null }
                }
                $key = $row -join '|'
                # Events arrive newest first.
                if (-not $groups.ContainsKey($key)) { $groups[$key] = [pscustomobject]@{ Values = $row; Count = 0; Last = $_.TimeCreated } }
                $groups[$key].Count++
            }
        }
        catch {
            if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { Write-Warning "$env:COMPUTERNAME $($query.Log): $($_.Exception.Message)" }
        }
        if ($read -ge $MaxEvents) { Write-Warning "$env:COMPUTERNAME $($query.Log): stopped after $MaxEvents events. Older events were not read." }
    }
    foreach ($group in $groups.Values) {
        [pscustomobject]@{ Finding = $group.Values[0]; Account = $group.Values[1]; Detail = $group.Values[2]; Client = $group.Values[3]; Count = $group.Count; LastSeen = $group.Last }
    }
}

foreach ($controller in (Get-ADDomainController @connection -Filter *).HostName) {
    try {
        $parameters = @{ ComputerName = $controller; ScriptBlock = $eventScript; ArgumentList = $Days, $MaxEvents; ErrorAction = 'Stop' }
        if ($Credential) { $parameters.Credential = $Credential }
        foreach ($row in Invoke-Command @parameters) {
            New-Finding -Finding $row.Finding -Account $row.Account -Detail $row.Detail -Source $controller -Client $row.Client -Count $row.Count -LastSeen $row.LastSeen
        }
    }
    catch { Write-Error "$controller could not be checked: $($_.Exception.Message)" }
}
