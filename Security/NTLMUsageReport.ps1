<#
.SYNOPSIS
    Shows which accounts and computers still sign in with NTLM.
.DESCRIPTION
    Reads the Security and NTLM event logs of each computer and groups the results. Sources are:
      Logon          Event 4624. An NTLM sign-in to this computer, with the NTLM version.
      Validation     Event 4776. A domain controller checked an NTLM password. Run the report on every domain
                     controller to cover the domain. The event has no version and no address.
      NTLMv1Audited  Event 4024. NTLMv1-derived credentials were used for single sign-on.
      NTLMv1Blocked  Event 4025. The same, but Windows blocked it, which is the default since the October 2026
                     update for Windows 11 24H2 and later and Windows Server 2025. Expect failed Wi-Fi or VPN sign-ins.

    Anonymous sign-ins are left out because Windows logs them as NTLMv1 whatever was used. The Logon and
    Credential Validation audit policies must be on. A computer without results may simply not log these events:
    SecurityLoggingCheck.ps1 shows the policy. Reading the Security log requires elevation. This script changes
    nothing.
.EXAMPLE
    ./NTLMUsageReport.ps1 -Days 1
.EXAMPLE
    ./NTLMUsageReport.ps1 -ComputerName (Get-ADDomainController -Filter *).HostName | Sort-Object Count -Descending
.LINK
    https://support.microsoft.com/help/5066470
#>

[CmdletBinding()]
param(
    [Parameter(ValueFromPipeline, ValueFromPipelineByPropertyName)]
    [Alias('Name', 'HostName')]
    [string[]]$ComputerName = 'localhost',

    [pscredential]$Credential,

    [ValidateRange(1, 365)]
    [int]$Days = 7,

    # Newest events to read for each source on each computer.
    [ValidateRange(1, 1000000)]
    [int]$MaxEvents = 50000
)

begin {
    if (-not $IsWindows) { throw 'This script requires Windows.' }

    # Remote computers run this block in Windows PowerShell 5.1, so only the grouped rows cross the network.
    $checkScript = {
        param([int]$Days, [int]$MaxEvents)

        $window = "TimeCreated[timediff(@SystemTime) <= $([long]$Days * 86400000)]"
        $queries = @(
            @{ Log = 'Security'; Filter = "*[System[EventID=4624 and $window] and EventData[Data[@Name='AuthenticationPackageName']='NTLM']]" }
            @{ Log = 'Security'; Filter = "*[System[EventID=4776 and $window]]" }
            @{ Log = 'Microsoft-Windows-NTLM/Operational'; Filter = "*[System[(EventID=4024 or EventID=4025) and $window]]" }
        )
        $groups = @{}
        foreach ($query in $queries) {
            $read = 0
            try {
                Get-WinEvent -LogName $query.Log -FilterXPath $query.Filter -MaxEvents $MaxEvents -ErrorAction Stop | ForEach-Object {
                    $read++
                    $values = @($_.Properties | ForEach-Object { [string]$_.Value })
                    $row = switch ($_.Id) {
                        4624 { 'Logon', "$($values[6])\$($values[5])", $values[11], $values[18], $values[14] }
                        4776 { 'Validation', $values[1], $values[2], $null, $null }
                        4024 { 'NTLMv1Audited', "$($values[7])\$($values[6])", $values[0], $null, 'NTLM V1' }
                        4025 { 'NTLMv1Blocked', "$($values[7])\$($values[6])", $values[0], $null, 'NTLM V1' }
                    }
                    if ($_.Id -eq 4624 -and $values[4] -eq 'S-1-5-7') { return }
                    $key = $row -join '|'
                    # Events arrive newest first.
                    if (-not $groups.ContainsKey($key)) { $groups[$key] = [pscustomobject]@{ Values = $row; Count = 0; First = $null; Last = $_.TimeCreated } }
                    $groups[$key].Count++
                    $groups[$key].First = $_.TimeCreated
                }
            }
            catch {
                if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*' -and $_.FullyQualifiedErrorId -notlike 'NoMatchingLogsFound*') { Write-Warning "$env:COMPUTERNAME $($query.Log): $($_.Exception.Message)" }
            }
            if ($read -ge $MaxEvents) { Write-Warning "$env:COMPUTERNAME $($query.Log): stopped after $MaxEvents events. Older events were not read." }
        }
        foreach ($group in $groups.Values) {
            [pscustomobject]@{
                Source = $group.Values[0]; Account = $group.Values[1]; Workstation = $group.Values[2]; IPAddress = $group.Values[3]
                Version = $group.Values[4]; Count = $group.Count; FirstSeen = $group.First; LastSeen = $group.Last
            }
        }
    }
}

process {
    foreach ($computer in $ComputerName) {
        $isLocal = $computer -in '.', 'localhost', $env:COMPUTERNAME
        $label = if ($isLocal) { $env:COMPUTERNAME } else { $computer }
        try {
            $results = if ($isLocal) { & $checkScript $Days $MaxEvents }
            else {
                $parameters = @{ ComputerName = $computer; ScriptBlock = $checkScript; ArgumentList = $Days, $MaxEvents; ErrorAction = 'Stop' }
                if ($Credential) { $parameters.Credential = $Credential }
                Invoke-Command @parameters
            }
            $results | Sort-Object Count -Descending |
                Select-Object @{ Name = 'ComputerName'; Expression = { $label } }, Source, Account, Workstation, IPAddress, Version, Count, FirstSeen, LastSeen
        }
        catch { Write-Error "$label could not be checked: $($_.Exception.Message)" }
    }
}
