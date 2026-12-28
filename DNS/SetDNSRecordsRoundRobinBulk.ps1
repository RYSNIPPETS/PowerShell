<#
.SYNOPSIS
  Bulk create/maintain DNS round-robin records on a Windows DNS Server from a CSV or JSON plan.

.DESCRIPTION
  For each record spec in the input plan, the script:
   - Validates zone existence on the target DNS server
   - (Optionally) health-probes backends (TCP/HTTP) before adding
   - Adds missing A/AAAA records, and (optionally) removes extras in -ReplaceExisting mode
   - Sets TTL when adding records
  Rows for the same zone and record are combined. Conflicting settings stop the entire
  import before any changes. Use fully specified IPv4 addresses.
  Uses DnsServer module (no dnscmd). Works on Windows PowerShell 5.1 and PowerShell 7+.

.INPUT FORMAT
  CSV columns (case-insensitive):
    ZoneName, RecordName, IPv4 (semicolon-separated), IPv6 (semicolon-separated),
    TTL, ReplaceExisting (true/false), HealthProbe (true/false),
    ProbeType (TCP|HTTP), ProbePort, ProbePath

  JSON structure:
    [
      {
        "ZoneName": "contoso.com",
        "RecordName": "app",
        "IPv4": ["10.0.1.10","10.0.1.11"],
        "IPv6": ["2001:db8::10"],
        "TTL": 60,
        "ReplaceExisting": true,
        "HealthProbe": true,
        "ProbeType": "HTTP",
        "ProbePort": 443,
        "ProbePath": "/healthz"
      }
    ]

.EXAMPLE
  # From CSV on local DNS server
  .\SetDNSRecordsRoundRobinBulk.ps1 -Csv .\records.csv

  # From CSV, force replace and enable health checks (overrides per-record flags)
  .\SetDNSRecordsRoundRobinBulk.ps1 -Csv .\records.csv -ReplaceExisting -HealthProbe -ProbeType TCP -ProbePort 443

.EXAMPLE
ZoneName,RecordName,IPv4,IPv6,TTL,ReplaceExisting,HealthProbe,ProbeType,ProbePort,ProbePath
contoso.com,app,10.0.1.10;10.0.1.11,,60,TRUE,FALSE,,,
contoso.com,api,10.0.2.10;10.0.2.11,2001:db8::10,45,TRUE,TRUE,HTTP,443,/healthz
contoso.com,web,10.0.3.10;10.0.3.11,,30,FALSE,TRUE,TCP,443,

.NOTES
  - Round-robin is achieved by maintaining multiple A/AAAA records with the same name.
  - Small TTLs (30-60s) improve re-query behavior for better distribution.
  - Health probes here are *pre-creation checks*; ongoing health-based rotation needs a real LB or DNS policies.
#>

#Requires -Modules DnsServer

[CmdletBinding()]
param(
    [switch]$AllowUpdateAny,

    [Parameter(ParameterSetName = 'CSV', Mandatory)] [string] $Csv,
    [Parameter(ParameterSetName = 'JSON', Mandatory)] [string] $Json,

    [string] $DnsServer = $env:COMPUTERNAME,

    # Global overrides (optional). If supplied, these supersede values in the plan.
    [ValidateRange(1, 86400)] [Nullable[int]] $TTL,
    [switch] $ReplaceExisting,
    [switch] $HealthProbe,
    [ValidateSet('TCP', 'HTTP')] [string] $ProbeType,
    [ValidateRange(1, 65535)] [Nullable[int]] $ProbePort,
    [string] $ProbePath,

    # Stop processing after the first error
    [switch] $StopOnError,

    [Parameter(DontShow)]
    [switch]$Confirm
)

begin {
    $ConfirmPreference = 'None'
    if ($Confirm) { Write-Verbose 'Confirmation is disabled for unattended execution.' }

    $ErrorActionPreference = 'Stop'
    function Convert-PlanAddress {
        param([string[]]$Addresses, [string]$Family)
        $expectedFamily = if ($Family -eq 'IPv4') { 'InterNetwork' } else { 'InterNetworkV6' }
        foreach ($value in $Addresses -split ';') {
            if ([string]::IsNullOrWhiteSpace($value)) { continue }
            $text = $value.Trim()
            $parsed = $null
            if (-not [ipaddress]::TryParse($text, [ref]$parsed) -or $parsed.AddressFamily -ne $expectedFamily -or
                $text -match '[%\[\]]' -or ($Family -eq 'IPv4' -and $text -ne $parsed.IPAddressToString)) {
                throw "Expected a complete $Family address, received '$value'."
            }
            $parsed.IPAddressToString
        }
    }

    function Convert-Plan {
        param(
            [hashtable]$Overrides,
            [string]$InputFormat,
            [string]$CsvPath,
            [string]$JsonPath
        )
        $rows = if ($InputFormat -eq 'CSV') { Import-Csv -LiteralPath $CsvPath }
        else { Get-Content -LiteralPath $JsonPath -Raw | ConvertFrom-Json }

        # Validate all rows and merge each name once before any records can be removed.
        $byName = [ordered]@{}
        foreach ($r in $rows) {
            $zone = "$($r.ZoneName)".Trim().TrimEnd('.')
            $name = "$($r.RecordName)".Trim().TrimEnd('.')
            if (-not $zone -or -not $name -or "$name.$zone" -match '\s|^\.|\.\.') {
                throw 'Each row needs a valid ZoneName and RecordName.'
            }
            $v4 = @(Convert-PlanAddress -Addresses $r.IPv4 -Family IPv4)
            $v6 = @(Convert-PlanAddress -Addresses $r.IPv6 -Family IPv6)
            if (-not $v4 -and -not $v6) { throw "No backend addresses supplied for '$name.$zone'." }
            $record = [pscustomobject]@{
                ZoneName        = $zone
                RecordName      = $name
                IPv4            = $v4
                IPv6            = $v6
                TTL             = if ($Overrides.TTL) { $Overrides.TTL } elseif ("$($r.TTL)") { [int]::Parse("$($r.TTL)") } else { 60 }
                ReplaceExisting = $Overrides.ReplaceExisting -or ("$($r.ReplaceExisting)" -and [bool]::Parse("$($r.ReplaceExisting)"))
                HealthProbe     = $Overrides.HealthProbe -or ("$($r.HealthProbe)" -and [bool]::Parse("$($r.HealthProbe)"))
                ProbeType       = if ($Overrides.ProbeType) { $Overrides.ProbeType } elseif ($r.ProbeType) { "$($r.ProbeType)".ToUpperInvariant() } else { 'TCP' }
                ProbePort       = if ($Overrides.ProbePort) { $Overrides.ProbePort } elseif ("$($r.ProbePort)") { [int]::Parse("$($r.ProbePort)") }
                ProbePath       = if ($Overrides.ProbePath) { $Overrides.ProbePath } elseif ($r.ProbePath) { $r.ProbePath } else { '/' }
            }
            if ($record.TTL -lt 1 -or $record.TTL -gt 86400) { throw "Invalid TTL for '$name.$zone'." }
            if ($record.ProbeType -notin 'TCP', 'HTTP') { throw "Invalid ProbeType for '$name.$zone'." }
            if ($null -ne $record.ProbePort -and ($record.ProbePort -lt 1 -or $record.ProbePort -gt 65535)) { throw "Invalid ProbePort for '$name.$zone'." }
            if ($record.HealthProbe -and -not $record.ProbePort) {
                if ($record.ProbeType -eq 'TCP') { throw "A TCP probe needs a ProbePort for '$name.$zone'." }
                $record.ProbePort = 80
            }
            $key = "$zone`0$name"
            if ($byName.Contains($key)) {
                $saved = $byName[$key]
                foreach ($setting in 'TTL', 'ReplaceExisting', 'HealthProbe', 'ProbeType', 'ProbePort', 'ProbePath') {
                    if ($saved.$setting -cne $record.$setting) { throw "Conflicting $setting settings for '$name.$zone'." }
                }
                $saved.IPv4 += $v4
                $saved.IPv6 += $v6
            }
            else { $byName[$key] = $record }
        }
        $byName.Values
    }

    function Test-Tcp {
        param([string]$Address, [int]$Port, [int]$TimeoutMs = 1500)
        try {
            $client = [System.Net.Sockets.TcpClient]::new()
            $iar = $client.BeginConnect($Address, $Port, $null, $null)
            if (-not $iar.AsyncWaitHandle.WaitOne($TimeoutMs)) { $client.Close(); return $false }
            $client.EndConnect($iar); $client.Close(); return $true
        }
        catch { return $false }
    }

    function Test-Http {
        param([string]$Address, [int]$Port, [string]$Path = '/', [int]$TimeoutMs = 1500)
        $authority = [UriBuilder]::new('http', $Address, $Port).Uri.GetLeftPart([UriPartial]::Authority)
        $normalizedPath = if ($Path.StartsWith('/')) { $Path } else { "/$Path" }
        $uri = [uri]::new($authority + $normalizedPath)
        try {
            $h = [System.Net.Http.HttpClient]::new()
            $h.Timeout = [TimeSpan]::FromMilliseconds($TimeoutMs)
            $resp = $h.GetAsync($uri).GetAwaiter().GetResult()
            $ok = ($resp.IsSuccessStatusCode -or ([int]$resp.StatusCode -ge 200 -and [int]$resp.StatusCode -lt 400))
            $h.Dispose()
            return $ok
        }
        catch { return $false }
    }

    function Test-Healthy {
        param(
            [string[]]$Addresses,
            [bool]$Enabled,
            [ValidateSet('TCP', 'HTTP')][string]$ProbeType,
            [Nullable[int]]$ProbePort,
            [string]$ProbePath
        )
        $Addresses = @($Addresses | Sort-Object -Unique)
        if (-not $Enabled -or -not $Addresses -or $Addresses.Count -eq 0) {
            $Addresses | Where-Object { $_ }
            return
        }
        if ($ProbePort -and ($ProbePort -lt 1 -or $ProbePort -gt 65535)) { throw "Invalid probe port '$ProbePort'." }
        $port = if ($ProbeType -eq 'HTTP') { if ($ProbePort) { $ProbePort } else { 80 } }
        else { if ($ProbePort) { $ProbePort } else { throw "-ProbePort required for TCP health probe." } }
        $okList = New-Object System.Collections.Generic.List[string]
        foreach ($ip in $Addresses) {
            $ok = if ($ProbeType -eq 'TCP') { Test-Tcp -Address $ip -Port $port }
            else { Test-Http -Address $ip -Port $port -Path $ProbePath }
            if ($ok) { $okList.Add($ip) } else { Write-Warning "Probe failed: $ip (${ProbeType}:${port} ${ProbePath})" }
        }
        if ($okList.Count -eq 0) { throw 'No supplied backends passed their health check.' }
        $okList.ToArray()
    }

    function Get-Current {
        param([string]$Zone, [string]$Name, [string]$Type)
        try { Get-DnsServerResourceRecord -ComputerName $DnsServer -ZoneName $Zone -Name $Name -RRType $Type -ErrorAction Stop }
        catch {
            if ($_.CategoryInfo.Category -ne 'ObjectNotFound' -and $_.FullyQualifiedErrorId -notmatch 'WIN32 (9701|9714)\b') { throw }
            @()
        }
    }

    # Compose overrides
    $ovr = @{
        TTL             = $TTL
        ReplaceExisting = $ReplaceExisting.IsPresent
        HealthProbe     = $HealthProbe.IsPresent
        ProbeType       = $ProbeType
        ProbePort       = $ProbePort
        ProbePath       = $ProbePath
    }

    # Load and normalize the plan
    $plan = @(Convert-Plan -Overrides $ovr -InputFormat $PSCmdlet.ParameterSetName -CsvPath $Csv -JsonPath $Json)
    if (-not $plan -or $plan.Count -eq 0) { throw "No records found in input." }

    # Validate zones exist up front
    $zones = $plan | Select-Object -ExpandProperty ZoneName -Unique
    foreach ($z in $zones) {
        try { Get-DnsServerZone -ComputerName $DnsServer -Name $z -ErrorAction Stop | Out-Null }
        catch { throw "Zone '$z' not found on DNS server '$DnsServer'." }
    }

    $results = New-Object System.Collections.Generic.List[object]
}

process {
    foreach ($rec in $plan) {
        try {
            $zone = $rec.ZoneName.Trim('.')
            $name = $rec.RecordName.Trim('.')
            $fqdn = "$name.$zone"
            $ttlSec = if ($rec.TTL) { [int]$rec.TTL } else { 60 }

            # Filter healthy addresses if requested
            $ipv4 = @(Test-Healthy -Addresses $rec.IPv4 -Enabled $rec.HealthProbe -ProbeType $rec.ProbeType -ProbePort $rec.ProbePort -ProbePath $rec.ProbePath)
            $ipv6 = @(Test-Healthy -Addresses $rec.IPv6 -Enabled $rec.HealthProbe -ProbeType $rec.ProbeType -ProbePort $rec.ProbePort -ProbePath $rec.ProbePath)

            if (-not $ipv4 -and -not $ipv6) { throw "No backend addresses supplied for '$fqdn'." }

            # Current records
            $currA = @(Get-Current -Zone $zone -Name $name -Type 'A')
            $currAAAA = @(Get-Current -Zone $zone -Name $name -Type 'AAAA')

            $curr4 = @($currA    | ForEach-Object { $_.RecordData.IPv4Address.IPAddressToString })
            $curr6 = @($currAAAA | ForEach-Object { $_.RecordData.IPv6Address.IPAddressToString })

            $add4 = @($ipv4 | Where-Object { $_ -and ($_ -notin $curr4) })
            $keep4 = @($ipv4 | Where-Object { $_ -in $curr4 })
            $drop4 = if ($rec.ReplaceExisting) { @($curr4 | Where-Object { $_ -notin $ipv4 }) } else { @() }

            $add6 = @($ipv6 | Where-Object { $_ -and ($_ -notin $curr6) })
            $keep6 = @($ipv6 | Where-Object { $_ -in $curr6 })
            $drop6 = if ($rec.ReplaceExisting) { @($curr6 | Where-Object { $_ -notin $ipv6 }) } else { @() }

            Write-Host "[$DnsServer] $fqdn (TTL=$ttlSec) - add A:[$($add4 -join ', ')] AAAA:[$($add6 -join ', ')]" -ForegroundColor Cyan

            foreach ($ip in $add4) {
                Add-DnsServerResourceRecordA -ComputerName $DnsServer -ZoneName $zone -Name $name `
                    -IPv4Address $ip -TimeToLive ([TimeSpan]::FromSeconds($ttlSec)) -AllowUpdateAny:$AllowUpdateAny -CreatePtr:$false | Out-Null
            }
            foreach ($ip in $add6) {
                Add-DnsServerResourceRecordAAAA -ComputerName $DnsServer -ZoneName $zone -Name $name `
                    -IPv6Address $ip -TimeToLive ([TimeSpan]::FromSeconds($ttlSec)) -AllowUpdateAny:$AllowUpdateAny | Out-Null
            }
            foreach ($ip in $drop4) {
                Remove-DnsServerResourceRecord -ComputerName $DnsServer -ZoneName $zone -Name $name -RRType A -RecordData $ip -Force | Out-Null
            }
            foreach ($ip in $drop6) {
                Remove-DnsServerResourceRecord -ComputerName $DnsServer -ZoneName $zone -Name $name -RRType AAAA -RecordData $ip -Force | Out-Null
            }

            # Final state
            $finalA = @((Get-Current -Zone $zone -Name $name -Type 'A')    | ForEach-Object { $_.RecordData.IPv4Address.IPAddressToString })
            $finalAAAA = @((Get-Current -Zone $zone -Name $name -Type 'AAAA') | ForEach-Object { $_.RecordData.IPv6Address.IPAddressToString })

            $results.Add([pscustomobject]@{
                    ZoneName        = $zone
                    RecordName      = $name
                    FQDN            = $fqdn
                    TTL             = $ttlSec
                    AddedIPv4       = ($add4 -join ', ')
                    KeptIPv4        = ($keep4 -join ', ')
                    RemovedIPv4     = ($drop4 -join ', ')
                    FinalIPv4       = ($finalA -join ', ')
                    AddedIPv6       = ($add6 -join ', ')
                    KeptIPv6        = ($keep6 -join ', ')
                    RemovedIPv6     = ($drop6 -join ', ')
                    FinalIPv6       = ($finalAAAA -join ', ')
                    HealthProbe     = [bool]$rec.HealthProbe
                    ProbeType       = $rec.ProbeType
                    ProbePort       = $rec.ProbePort
                    ProbePath       = $rec.ProbePath
                    ReplaceExisting = [bool]$rec.ReplaceExisting
                })
        }
        catch {
            Write-Warning "Failed: $($_.Exception.Message)"
            if ($StopOnError) { throw }
        }
    }
}

end {
    if ($results.Count) {
        Write-Verbose 'DNS reconciliation summary'
        $results | Sort-Object ZoneName, RecordName | Format-Table ZoneName, RecordName, TTL, FinalIPv4, FinalIPv6, ReplaceExisting -Auto
    }
}
