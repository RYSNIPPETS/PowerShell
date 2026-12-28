<#
.SYNOPSIS
    Traces Active Directory account lockouts to the computer that caused them.
.DESCRIPTION
    Reads lockout events (4740) from the PDC emulator, which records every lockout in the domain.
    The caller name can be blank or can name an intermediate server. Use -IncludeFailedLogon to also search
    every domain controller for the bad-password events that preceded each lockout: 4771 (Kerberos, reports
    the client IP address) and 4776 (NTLM, reports the workstation name).

    Requires permission to read the Security log on the domain controllers, remote event log access through
    their firewalls, and auditing of User Account Management. The failed-logon search also needs failure
    auditing of Kerberos Authentication Service and Credential Validation.
.EXAMPLE
    ./TraceADAccountLockout.ps1 -Identity jsmith
.EXAMPLE
    ./TraceADAccountLockout.ps1 -Identity svc-backup -Hours 4 -IncludeFailedLogon |
        Select-Object -ExpandProperty FailedLogon
#>

#Requires -Modules ActiveDirectory

[CmdletBinding()]
param(
    # SamAccountName of one or more users. All lockouts are returned when omitted.
    [string[]]$Identity,

    [ValidateRange(1, 8760)]
    [int]$Hours = 24,

    [string]$Domain,

    [pscredential]$Credential,

    [switch]$IncludeFailedLogon,

    # Minutes before each lockout to search for failed logons.
    [ValidateRange(1, 1440)]
    [int]$WindowMinutes = 30
)

function Get-SecurityEvent {
    param([string]$ComputerName, [hashtable]$Filter)

    $parameters = @{ ComputerName = $ComputerName; FilterHashtable = $Filter; ErrorAction = 'Stop' }
    if ($Credential) { $parameters.Credential = $Credential }
    try { $events = @(Get-WinEvent @parameters) }
    catch {
        if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') { return }
        throw
    }
    foreach ($entry in $events) {
        $data = @{}
        foreach ($node in ([xml]$entry.ToXml()).Event.EventData.Data) { $data[$node.Name] = $node.'#text' }
        [pscustomobject]@{ Id = $entry.Id; TimeCreated = $entry.TimeCreated; Data = $data }
    }
}

$directoryParameters = @{ ErrorAction = 'Stop' }
if ($Domain) { $directoryParameters.Server = $Domain }
if ($Credential) { $directoryParameters.Credential = $Credential }

$pdcEmulator = (Get-ADDomain @directoryParameters).PDCEmulator
$lockouts = @(
    Get-SecurityEvent -ComputerName $pdcEmulator -Filter @{ LogName = 'Security'; Id = 4740; StartTime = (Get-Date).AddHours(-$Hours) } |
        Where-Object { -not $Identity -or $_.Data.TargetUserName -in $Identity }
)
if (-not $lockouts) {
    Write-Warning "No matching lockouts were recorded on '$pdcEmulator' in the last $Hours hour(s)."
    return
}

$controllers = if ($IncludeFailedLogon) { (Get-ADDomainController -Filter * @directoryParameters).HostName }

foreach ($lockout in $lockouts) {
    $userName = $lockout.Data.TargetUserName
    $failures = foreach ($controller in $controllers) {
        $filter = @{
            LogName   = 'Security'
            Id        = 4771, 4776
            StartTime = $lockout.TimeCreated.AddMinutes(-$WindowMinutes)
            EndTime   = $lockout.TimeCreated.AddSeconds(5)
        }
        try { $candidates = @(Get-SecurityEvent -ComputerName $controller -Filter $filter) }
        catch {
            Write-Warning "Could not read the Security log on '$controller': $($_.Exception.Message)"
            continue
        }
        foreach ($candidate in $candidates) {
            # Clients can submit user, user@domain, or DOMAIN\user.
            $submittedName = ($candidate.Data.TargetUserName -replace '^.*\\') -replace '@.*$'
            if ($submittedName -ne $userName) { continue }

            # 0x18 and 0xC000006A are the Kerberos and NTLM codes for a wrong password.
            if ($candidate.Id -eq 4771 -and $candidate.Data.Status -eq '0x18') {
                [pscustomobject]@{ DomainController = $controller; Protocol = 'Kerberos'; Source = $candidate.Data.IpAddress -replace '^::ffff:'; Time = $candidate.TimeCreated }
            }
            elseif ($candidate.Id -eq 4776 -and $candidate.Data.Status -eq '0xC000006A') {
                [pscustomobject]@{ DomainController = $controller; Protocol = 'NTLM'; Source = $candidate.Data.Workstation; Time = $candidate.TimeCreated }
            }
        }
    }

    $result = [ordered]@{
        LockoutTime    = $lockout.TimeCreated
        UserName       = $userName
        CallerComputer = $lockout.Data.TargetDomainName
        ReportedBy     = $pdcEmulator
    }
    if ($IncludeFailedLogon) {
        $result.FailedLogon = @(
            $failures | Group-Object DomainController, Protocol, Source | Sort-Object Count -Descending | ForEach-Object {
                [pscustomobject]@{
                    Source           = $_.Group[0].Source
                    Protocol         = $_.Group[0].Protocol
                    DomainController = $_.Group[0].DomainController
                    Count            = $_.Count
                    LastAttempt      = ($_.Group.Time | Measure-Object -Maximum).Maximum
                }
            }
        )
    }
    [pscustomobject]$result
}
