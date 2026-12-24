<#
.SYNOPSIS
    Opens a terminal menu of system administration tools that prompts for each tool's inputs.
.DESCRIPTION
    Self-contained: every tool is a function in this file, so the file can be copied to a computer and run on its own.
    Choose a category and a tool by number, or type a word to search. The toolbox explains each input, shows the
    exact command, and asks before it runs anything that changes the computer.

    Tools that cannot run in the current session, for example because they need Windows or an administrator, are
    listed in gray with the reason.

    Dot-source the file to load the tools as functions without opening the menu.

    The file has five parts:
      1. Shared helpers    used by the tools
      2. Tools             one function each, returning objects, with no menu code
      3. Tool catalog      one entry per tool: category, group, platform, risk and warning
      4. Toolbox engine    lists, validates and runs tools, with no prompts or screen output
      5. Terminal menu     the only part that reads from or draws on the screen

    To add a tool, write its function in part 2 with .PARAMETER help and add one entry in part 3.
.EXAMPLE
    ./AdminToolbox.ps1
.EXAMPLE
    . ./AdminToolbox.ps1
    Get-MacAddress -PhysicalOnly
#>

#Requires -Version 7.0

[CmdletBinding()]
param()

#region 1. Shared helpers

function Test-LocalComputerName {
    param([string]$ComputerName)

    -not $ComputerName -or $ComputerName -in '.', 'localhost', $env:COMPUTERNAME, [Environment]::MachineName
}

function Invoke-WithCimSession {
    # Runs a script block with CIM parameters for one computer. The local computer needs no session, so no WinRM.
    param(
        [string]$ComputerName,

        [pscredential]$Credential,

        [Parameter(Mandatory)]
        [scriptblock]$ScriptBlock
    )

    $session = $null
    $cim = @{ ErrorAction = 'Stop' }
    try {
        if (-not (Test-LocalComputerName $ComputerName)) {
            $sessionParameters = @{ ComputerName = $ComputerName; ErrorAction = 'Stop' }
            if ($Credential) { $sessionParameters.Credential = $Credential }
            $session = New-CimSession @sessionParameters
            $cim.CimSession = $session
        }
        & $ScriptBlock $cim
    }
    finally {
        if ($session) { Remove-CimSession -CimSession $session }
    }
}

function Invoke-NativeTool {
    # Runs a Windows command and turns a nonzero exit code into an error that includes the command's output.
    param(
        [Parameter(Mandatory)]
        [string]$FileName,

        [string[]]$ArgumentList
    )

    $path = Join-Path $env:SystemRoot "System32\$FileName"
    $PSNativeCommandUseErrorActionPreference = $false
    $output = & $path @ArgumentList
    if ($LASTEXITCODE -ne 0) {
        throw ('{0} {1} failed (exit code {2}). {3}' -f $FileName, ($ArgumentList -join ' '), $LASTEXITCODE, (($output -join ' ').Trim()))
    }
    $output
}

function Format-DriverDate {
    # Driver and BIOS dates are stored as midnight UTC, so the local time would show the wrong hour or day.
    param([object]$Date)

    if ($Date -is [datetime]) { $Date.ToUniversalTime().ToString('yyyy-MM-dd') }
}

#endregion

#region 2. Tools: Networking

function Get-MacAddress {
    <#
    .SYNOPSIS
        Lists the MAC addresses of network adapters on Windows or Linux.
    .PARAMETER Name
        Adapter names to include. Wildcards such as Eth* work. Leave blank for all.
    .PARAMETER PhysicalOnly
        Leave out virtual adapters.
    .PARAMETER IncludeDisconnected
        Include adapters that are not connected.
    #>
    [CmdletBinding()]
    param(
        [string[]]$Name = '*',

        [switch]$PhysicalOnly,

        [switch]$IncludeDisconnected
    )

    if ($IsWindows) {
        Get-NetAdapter -Name $Name -Physical:$PhysicalOnly -ErrorAction Stop |
            Where-Object { $IncludeDisconnected -or $_.Status -eq 'Up' } |
            Select-Object Name, @{ Name = 'Description'; Expression = { $_.InterfaceDescription } }, MacAddress, Status, LinkSpeed
        return
    }

    foreach ($adapter in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        $isWanted = $adapter.NetworkInterfaceType -ne 'Loopback' -and
        ($IncludeDisconnected -or $adapter.OperationalStatus -eq 'Up') -and
        # Linux links a physical adapter to its hardware through a device entry.
        (-not $PhysicalOnly -or (Test-Path -LiteralPath "/sys/class/net/$($adapter.Name)/device")) -and
        @($Name | Where-Object { $adapter.Name -like $_ }).Count -gt 0
        if ($isWanted) {
            [pscustomobject]@{
                Name        = $adapter.Name
                Description = $adapter.Description
                MacAddress  = $adapter.GetPhysicalAddress().ToString() -replace '(..)(?=.)', '$1:'
                Status      = [string]$adapter.OperationalStatus
                LinkSpeed   = if ($adapter.Speed -gt 0) { '{0:N0} Mbps' -f ($adapter.Speed / 1e6) } else { $null }
            }
        }
    }
}

function Get-NetBandwidth {
    <#
    .SYNOPSIS
        Measures how much traffic each network adapter is sending and receiving, in Mbps.
    .PARAMETER InterfaceName
        Adapter names to measure. Wildcards work. Leave blank for all connected adapters.
    .PARAMETER DurationSeconds
        How long to measure, in seconds.
    .PARAMETER IntervalSeconds
        Time between samples, in seconds.
    .PARAMETER IncludeVirtual
        Include virtual adapters such as Hyper-V and VPN.
    .PARAMETER Timeline
        Also show the speed at every sample.
    #>
    [CmdletBinding()]
    param(
        [string[]]$InterfaceName,

        [ValidateRange(1, 3600)]
        [double]$DurationSeconds = 10,

        [ValidateRange(0.1, 3600)]
        [double]$IntervalSeconds = 1,

        [switch]$IncludeVirtual,

        [switch]$Timeline
    )

    $connected = @(Get-NetAdapter -Physical:(-not $IncludeVirtual) -ErrorAction SilentlyContinue | Where-Object Status -EQ 'Up')
    if (-not $connected -and -not $IncludeVirtual) {
        # A computer whose only connection is virtual still has something to measure.
        $connected = @(Get-NetAdapter -ErrorAction SilentlyContinue | Where-Object Status -EQ 'Up')
    }
    $names = @($connected.Name | Where-Object {
            $adapterName = $_
            -not $InterfaceName -or @($InterfaceName | Where-Object { $adapterName -like $_ }).Count -gt 0
        } | Sort-Object -Unique)
    if (-not $names) { throw 'No connected adapter matches. Check the adapter name, or include virtual adapters.' }

    $sampleCount = [math]::Max(2, [math]::Floor($DurationSeconds / $IntervalSeconds) + 1)
    $samples = @(for ($i = 0; $i -lt $sampleCount; $i++) {
            if ($i -gt 0) { Start-Sleep -Milliseconds ($IntervalSeconds * 1000) }
            Get-NetAdapterStatistics -Name $names -ErrorAction Stop | ForEach-Object {
                [pscustomobject]@{ Name = $_.Name; Received = $_.ReceivedBytes; Sent = $_.SentBytes; Time = Get-Date }
            }
        })

    foreach ($name in $names) {
        $own = @($samples | Where-Object Name -EQ $name)
        $rates = @(for ($i = 1; $i -lt $own.Count; $i++) {
                $seconds = ($own[$i].Time - $own[$i - 1].Time).TotalSeconds
                # The counters restart from zero when an adapter resets, so that interval has no usable rate.
                if ($seconds -le 0 -or $own[$i].Received -lt $own[$i - 1].Received -or $own[$i].Sent -lt $own[$i - 1].Sent) { continue }
                $received = ($own[$i].Received - $own[$i - 1].Received) * 8 / 1e6 / $seconds
                $sent = ($own[$i].Sent - $own[$i - 1].Sent) * 8 / 1e6 / $seconds
                [pscustomobject]@{
                    Time         = $own[$i].Time
                    ReceivedMbps = [math]::Round($received, 3)
                    SentMbps     = [math]::Round($sent, 3)
                    TotalMbps    = [math]::Round($received + $sent, 3)
                }
            })
        if (-not $rates) {
            Write-Warning "No usable samples for $name."
            continue
        }

        $receivedStats = $rates | Measure-Object ReceivedMbps -Average -Maximum
        $sentStats = $rates | Measure-Object SentMbps -Average -Maximum
        $totalStats = $rates | Measure-Object TotalMbps -Average -Maximum
        $row = [ordered]@{
            Name             = $name
            Samples          = $rates.Count
            ReceivedAvgMbps  = [math]::Round($receivedStats.Average, 3)
            SentAvgMbps      = [math]::Round($sentStats.Average, 3)
            TotalAvgMbps     = [math]::Round($totalStats.Average, 3)
            ReceivedPeakMbps = $receivedStats.Maximum
            SentPeakMbps     = $sentStats.Maximum
            TotalPeakMbps    = $totalStats.Maximum
        }
        if ($Timeline) { $row.Timeline = $rates }
        [pscustomobject]$row
    }
}

function Clear-ArpCache {
    <#
    .SYNOPSIS
        Clears remembered neighbor addresses: ARP for IPv4, neighbor discovery for IPv6.
    .PARAMETER ComputerName
        Computers to clear. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    .PARAMETER InterfaceAlias
        Only clear entries on these adapters. Wildcards work. Leave blank for all.
    .PARAMETER IPAddress
        Only clear entries for these IP addresses. Leave blank for all.
    .PARAMETER AddressFamily
        Which kind of addresses to clear.
    .PARAMETER IncludePermanent
        Also remove permanent (static) entries.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ComputerName = @(''),

        [pscredential]$Credential,

        [string[]]$InterfaceAlias,

        [ipaddress[]]$IPAddress,

        [ValidateSet('IPv4', 'IPv6', 'Both')]
        [string]$AddressFamily = 'IPv4',

        [switch]$IncludePermanent
    )

    $families = if ($AddressFamily -eq 'Both') { 'IPv4', 'IPv6' } else { $AddressFamily }
    $adapterPatterns = $InterfaceAlias
    $addresses = $IPAddress.IPAddressToString
    $skipPermanent = -not $IncludePermanent
    foreach ($computer in $ComputerName) {
        Invoke-WithCimSession -ComputerName $computer -Credential $Credential -ScriptBlock {
            param($cim)

            $neighbors = @(foreach ($family in $families) { Get-NetNeighbor @cim -AddressFamily $family }) | Where-Object {
                $entry = $_
                -not ($skipPermanent -and $entry.State -eq 'Permanent') -and
                (-not $adapterPatterns -or @($adapterPatterns | Where-Object { $entry.InterfaceAlias -like $_ }).Count -gt 0) -and
                (-not $addresses -or $entry.IPAddress -in $addresses)
            }

            $cleared = 0
            $failed = 0
            foreach ($neighbor in $neighbors | Sort-Object InterfaceIndex, IPAddress -Unique) {
                try {
                    Remove-NetNeighbor @cim -InterfaceIndex $neighbor.InterfaceIndex -IPAddress $neighbor.IPAddress -Confirm:$false
                    $cleared++
                }
                catch {
                    # Windows can expire an entry between the listing and the removal.
                    if ($_.CategoryInfo.Category -eq 'ObjectNotFound') { continue }
                    $failed++
                    Write-Warning ('{0}: {1}' -f $neighbor.IPAddress, $_.Exception.Message)
                }
            }
            [pscustomobject]@{
                ComputerName = if ($computer) { $computer } else { [Environment]::MachineName }
                Cleared      = $cleared
                Failed       = $failed
            }
        }
    }
}

function Set-ArpRetryCount {
    <#
    .SYNOPSIS
        Sets how many times Windows repeats an ARP request at startup to check for a duplicate IP address.
    .PARAMETER ComputerName
        Computers to change. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    .PARAMETER RetryCount
        Number of retries, 0 to 3. 0 turns the check off.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ComputerName = @(''),

        [pscredential]$Credential,

        [Parameter(Mandatory)]
        [ValidateRange(0, 3)]
        [int]$RetryCount
    )

    $change = {
        param($Value)
        $path = 'HKLM:\SYSTEM\CurrentControlSet\Services\Tcpip\Parameters'
        $before = (Get-ItemProperty -Path $path).ArpRetryCount
        $null = New-ItemProperty -Path $path -Name ArpRetryCount -Value $Value -PropertyType DWord -Force -ErrorAction Stop
        [pscustomobject]@{
            ComputerName = $env:COMPUTERNAME
            Before       = if ($null -eq $before) { 'Not set' } else { $before }
            Now          = (Get-ItemProperty -Path $path).ArpRetryCount
        }
    }
    foreach ($computer in $ComputerName) {
        if (Test-LocalComputerName $computer) {
            & $change $RetryCount
            continue
        }
        $remote = @{ ComputerName = $computer; ScriptBlock = $change; ArgumentList = $RetryCount; ErrorAction = 'Stop' }
        if ($Credential) { $remote.Credential = $Credential }
        Invoke-Command @remote | Select-Object ComputerName, Before, Now
    }
}

function Clear-DhcpLease {
    <#
    .SYNOPSIS
        Releases the IP address this computer got from DHCP.
    .PARAMETER AddressFamily
        Which kind of address to release.
    .PARAMETER InterfaceAlias
        Adapters to release. Leave blank for all.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('IPv4', 'IPv6', 'Both')]
        [string]$AddressFamily = 'IPv4',

        [string[]]$InterfaceAlias
    )

    Invoke-DhcpAction -Action release -AddressFamily $AddressFamily -InterfaceAlias $InterfaceAlias
}

function Update-DhcpLease {
    <#
    .SYNOPSIS
        Renews the IP address this computer gets from DHCP.
    .PARAMETER AddressFamily
        Which kind of address to renew.
    .PARAMETER InterfaceAlias
        Adapters to renew. Leave blank for all.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('IPv4', 'IPv6', 'Both')]
        [string]$AddressFamily = 'IPv4',

        [string[]]$InterfaceAlias
    )

    Invoke-DhcpAction -Action renew -AddressFamily $AddressFamily -InterfaceAlias $InterfaceAlias
}

function Invoke-DhcpAction {
    # Shared by Clear-DhcpLease and Update-DhcpLease. Not in the menu.
    param([string]$Action, [string]$AddressFamily, [string[]]$InterfaceAlias)

    $options = switch ($AddressFamily) {
        'IPv4' { "/$Action" }
        'IPv6' { "/${Action}6" }
        'Both' { "/$Action", "/${Action}6" }
    }
    foreach ($option in $options) {
        if (-not $InterfaceAlias) {
            Invoke-NativeTool ipconfig.exe $option
            continue
        }
        foreach ($alias in $InterfaceAlias) { Invoke-NativeTool ipconfig.exe $option, $alias }
    }
}

function Set-ComputerNetworkIdentity {
    <#
    .SYNOPSIS
        Gives this computer a static IPv4 address, DNS servers and a new name.
    .PARAMETER InterfaceAlias
        Adapter to configure, for example Ethernet.
    .PARAMETER IPAddress
        New static IPv4 address.
    .PARAMETER PrefixLength
        Subnet size as a prefix length. 24 means 255.255.255.0.
    .PARAMETER DefaultGateway
        Address of the router.
    .PARAMETER DnsServerAddress
        DNS server addresses, in order of preference.
    .PARAMETER NewComputerName
        New computer name, up to 15 letters, digits or hyphens.
    .PARAMETER Restart
        Restart now. The new name only takes effect after a restart.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$InterfaceAlias,

        [Parameter(Mandatory)]
        [ipaddress]$IPAddress,

        [ValidateRange(1, 32)]
        [int]$PrefixLength = 24,

        [Parameter(Mandatory)]
        [ipaddress]$DefaultGateway,

        [Parameter(Mandatory)]
        [ipaddress[]]$DnsServerAddress,

        [Parameter(Mandatory)]
        [ValidatePattern('^(?!\d+$)[A-Za-z0-9-]{1,15}$', ErrorMessage = 'Use up to 15 letters, digits or hyphens, and not only digits.')]
        [string]$NewComputerName,

        [switch]$Restart
    )

    # Each step stops on failure so a rejected address is not followed by a rename and a restart.
    $ErrorActionPreference = 'Stop'
    $null = Get-NetAdapter -Name $InterfaceAlias
    $null = New-NetIPAddress -InterfaceAlias $InterfaceAlias -IPAddress $IPAddress -PrefixLength $PrefixLength -DefaultGateway $DefaultGateway -AddressFamily IPv4
    Set-DnsClientServerAddress -InterfaceAlias $InterfaceAlias -ServerAddresses $DnsServerAddress
    Rename-Computer -NewName $NewComputerName -Force -Restart:$Restart -WarningAction SilentlyContinue
    [pscustomobject]@{
        Adapter        = $InterfaceAlias
        IPAddress      = "$IPAddress/$PrefixLength"
        DefaultGateway = "$DefaultGateway"
        DnsServers     = $DnsServerAddress -join ', '
        NewName        = $NewComputerName
        RestartNeeded  = -not $Restart
    }
}

function Get-IPConfiguration {
    <#
    .SYNOPSIS
        Shows the full ipconfig report for every adapter.
    #>
    [CmdletBinding()]
    param()

    Invoke-NativeTool ipconfig.exe /all
}

function Start-TcpListener {
    <#
    .SYNOPSIS
        Listens on a TCP port and shows the text it receives, to test that a connection gets through.
    .PARAMETER Port
        Port to listen on, 1 to 65535.
    .PARAMETER IPAddress
        Address to listen on. 127.0.0.1 accepts only this computer. 0.0.0.0 accepts any computer.
    .PARAMETER DurationSeconds
        Stop after this many seconds. 0 listens until you press Q.
    #>
    [CmdletBinding()]
    param(
        [ValidateRange(1, 65535)]
        [int]$Port = 8989,

        [ipaddress]$IPAddress = '127.0.0.1',

        [ValidateRange(0, 86400)]
        [int]$DurationSeconds = 0
    )

    $canReadKey = -not [Console]::IsInputRedirected
    if (-not $canReadKey -and $DurationSeconds -eq 0) { throw 'Set DurationSeconds, because this session cannot read a key press to stop.' }

    $idleLimit = [timespan]::FromSeconds(30)
    $clients = [Collections.Generic.List[hashtable]]::new()
    $listener = [Net.Sockets.TcpListener]::new($IPAddress, $Port)
    $listener.Start()
    try {
        $stopText = @(if ($canReadKey) { 'Press Q to stop.' }; if ($DurationSeconds) { "Stops after $DurationSeconds seconds." }) -join ' '
        Write-Host "Listening on ${IPAddress}:$Port. $stopText" -ForegroundColor Green
        $clock = [Diagnostics.Stopwatch]::StartNew()
        while ($DurationSeconds -eq 0 -or $clock.Elapsed.TotalSeconds -lt $DurationSeconds) {
            if ($canReadKey -and [Console]::KeyAvailable -and [Console]::ReadKey($true).Key -in 'Q', 'Escape') { break }

            while ($listener.Pending()) {
                $connection = $listener.AcceptTcpClient()
                $reader = [IO.StreamReader]::new($connection.GetStream())
                $clients.Add(@{
                        Connection = $connection
                        Reader     = $reader
                        Address    = [string]$connection.Client.RemoteEndPoint
                        LastActive = $clock.Elapsed
                        Pending    = $reader.ReadLineAsync()
                    })
            }

            foreach ($client in @($clients)) {
                $isOpen = $clock.Elapsed - $client.LastActive -lt $idleLimit
                while ($isOpen -and $client.Pending.IsCompleted) {
                    $line = if ($client.Pending.IsCompletedSuccessfully) { $client.Pending.Result }
                    # No line means the sender closed the connection. A lone end-of-transmission character also ends it.
                    if ($null -eq $line -or $line -eq [string][char]4) { $isOpen = $false; break }
                    # Received text is untrusted, so control characters must not reach the terminal.
                    $text = $line -replace '\p{Cc}', '?'
                    Write-Host "$($client.Address)  $text" -ForegroundColor Cyan
                    [pscustomobject]@{ Time = Get-Date; Client = $client.Address; Message = $text }
                    $client.LastActive = $clock.Elapsed
                    $client.Pending = $client.Reader.ReadLineAsync()
                }
                if (-not $isOpen) {
                    $client.Connection.Dispose()
                    $null = $clients.Remove($client)
                }
            }
            Start-Sleep -Milliseconds 100
        }
    }
    finally {
        $listener.Stop()
        foreach ($client in $clients) { $client.Connection.Dispose() }
        Write-Host 'Listener stopped.' -ForegroundColor Green
    }
}

function Send-TcpMessage {
    <#
    .SYNOPSIS
        Sends a line of text to a TCP port, for example to the TCP listener on another computer.
    .PARAMETER Server
        Computer name or IP address to connect to.
    .PARAMETER Port
        Port to connect to, 1 to 65535.
    .PARAMETER Message
        Text to send.
    #>
    [CmdletBinding()]
    param(
        [string]$Server = 'localhost',

        [ValidateRange(1, 65535)]
        [int]$Port = 8989,

        [string]$Message = 'Test message from the admin toolbox'
    )

    $client = [Net.Sockets.TcpClient]::new()
    try {
        try {
            $isConnected = $client.ConnectAsync($Server, $Port).Wait(5000)
        }
        catch {
            throw "Cannot connect to ${Server}:$Port. $($_.Exception.GetBaseException().Message)"
        }
        if (-not $isConnected) { throw "No answer from ${Server}:$Port after 5 seconds. A firewall may be blocking it." }

        $bytes = [Text.UTF8Encoding]::new($false).GetBytes("$Message`n")
        $client.GetStream().Write($bytes, 0, $bytes.Length)
        [pscustomobject]@{ Server = $Server; Port = $Port; Sent = $Message }
    }
    finally { $client.Dispose() }
}

function Get-GeoLocation {
    <#
    .SYNOPSIS
        Estimates this computer's location with the Google Geolocation API.
    .PARAMETER ApiKey
        Google API key with the Geolocation API turned on. It is hidden as you type.
    .PARAMETER RequestBodyPath
        JSON file with Wi-Fi access points or cell towers. Leave blank to locate by public IP address.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [securestring]$ApiKey,

        [string]$RequestBodyPath
    )

    $body = if ($RequestBodyPath) { Get-Content -LiteralPath $RequestBodyPath -Raw -ErrorAction Stop } else { '{ "considerIp": true }' }
    $key = [uri]::EscapeDataString((ConvertFrom-SecureString -SecureString $ApiKey -AsPlainText))
    $uri = "https://www.googleapis.com/geolocation/v1/geolocate?key=$key"
    $answer = Invoke-RestMethod -Method Post -Uri $uri -Body $body -ContentType 'application/json' -ErrorAction Stop
    [pscustomobject]@{
        Latitude       = [math]::Round([double]$answer.location.lat, 4)
        Longitude      = [math]::Round([double]$answer.location.lng, 4)
        AccuracyMeters = [math]::Round([double]$answer.accuracy, 2)
        AccuracyMiles  = [math]::Round([double]$answer.accuracy / 1609.344, 2)
    }
}

#endregion

#region 2. Tools: Wi-Fi

function Get-WiFiEvent {
    <#
    .SYNOPSIS
        Shows recent Windows events about Wi-Fi, sign-in to networks, sleep and errors.
    .PARAMETER Source
        WLAN: connections. NCSI: internet detection. NDIS: drivers. EAP: network sign-in. WCM: connection manager.
        Kernel: sleep, wake and boot. System: errors and warnings.
    .PARAMETER Days
        How many days back to look.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('WLAN', 'NCSI', 'NDIS', 'EAP', 'WCM', 'Kernel', 'System')]
        [string]$Source = 'WLAN',

        [ValidateRange(1, 365)]
        [int]$Days = 3
    )

    $since = (Get-Date).AddDays(-$Days)
    $logPattern = @{
        WLAN = 'Microsoft-Windows-WLAN-AutoConfig/*'
        NCSI = 'Microsoft-Windows-NCSI/*'
        NDIS = 'Microsoft-Windows-NDIS/*'
        EAP  = 'Microsoft-Windows-EapHost/*'
        WCM  = 'Microsoft-Windows-Wcmsvc/*'
    }[$Source]

    $filters = [Collections.Generic.List[hashtable]]::new()
    if ($logPattern) {
        $logs = @(Get-WinEvent -ListLog $logPattern -ErrorAction SilentlyContinue | Where-Object LogType -In 'Administrative', 'Operational')
        if (-not $logs) { Write-Warning "This computer has no event log that matches $logPattern." }
        foreach ($log in $logs) {
            if (-not $log.IsEnabled) {
                Write-Warning ('The {0} log is turned off. To turn it on, run: wevtutil sl "{0}" /e:true' -f $log.LogName)
            }
            if ($log.IsEnabled -or $log.RecordCount -gt 0) { $filters.Add(@{ LogName = $log.LogName; StartTime = $since }) }
        }
    }
    switch ($Source) {
        'NDIS' {
            $filters.Add(@{ LogName = 'System'; StartTime = $since; ProviderName = 'Microsoft-Windows-NDIS' })
        }
        'Kernel' {
            $providers = 'Microsoft-Windows-Kernel-Power', 'Microsoft-Windows-Kernel-Boot'
            $filters.Add(@{ LogName = 'System'; StartTime = $since; ProviderName = $providers })
        }
        'System' {
            $filters.Add(@{ LogName = 'System'; StartTime = $since; Level = @(1, 2, 3) })
        }
    }

    $events = foreach ($filter in $filters) {
        try { Get-WinEvent -FilterHashtable $filter -ErrorAction Stop }
        catch {
            if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') {
                Write-Error ('Could not read {0}: {1}' -f $filter.LogName, $_.Exception.Message)
            }
        }
    }
    $events | Sort-Object TimeCreated | ForEach-Object {
        [pscustomobject]@{
            Time     = $_.TimeCreated
            Id       = $_.Id
            Level    = $_.LevelDisplayName
            Provider = $_.ProviderName -replace '^Microsoft-Windows-'
            Log      = $_.LogName
            # Event messages span several lines. Joining them keeps one event per row.
            Message  = ($_.Message -split '\r?\n').Trim().Where({ $_ }) -join ' | '
        }
    }
}

function Get-WiFiDetail {
    <#
    .SYNOPSIS
        Shows everything netsh knows about Wi-Fi: adapters, drivers, settings and nearby networks.
    #>
    [CmdletBinding()]
    param()

    Invoke-NativeTool netsh.exe wlan, show, all
}

function Get-WiFiProfile {
    <#
    .SYNOPSIS
        Lists the Wi-Fi networks saved on this computer.
    #>
    [CmdletBinding()]
    param()

    Invoke-NativeTool netsh.exe wlan, show, profiles
}

function New-WiFiReport {
    <#
    .SYNOPSIS
        Creates the full Windows Wi-Fi report as a web page.
    .PARAMETER Days
        How many days the report covers.
    .PARAMETER Open
        Open the report in the browser.
    #>
    [CmdletBinding()]
    param(
        [ValidateRange(1, 365)]
        [int]$Days = 3,

        [switch]$Open
    )

    $path = Join-Path $env:ProgramData 'Microsoft\Windows\WlanReport\wlan-report-latest.html'
    $before = if (Test-Path -LiteralPath $path) { (Get-Item -LiteralPath $path).LastWriteTimeUtc }
    $output = Invoke-NativeTool netsh.exe wlan, show, wlanreport, "duration=$Days"
    # netsh can report success without writing a report, so check the file itself.
    if (-not (Test-Path -LiteralPath $path) -or (Get-Item -LiteralPath $path).LastWriteTimeUtc -eq $before) {
        throw ('Windows did not create a new Wi-Fi report. {0}' -f ($output -join ' ').Trim())
    }
    if ($Open) { Invoke-Item -LiteralPath $path }
    [pscustomobject]@{ Report = $path; Created = (Get-Item -LiteralPath $path).LastWriteTime }
}

function Get-NetworkCertificate {
    <#
    .SYNOPSIS
        Lists the personal certificates that this computer and user can sign in to networks with.
    #>
    [CmdletBinding()]
    param()

    foreach ($store in 'LocalMachine\My', 'CurrentUser\My') {
        Get-ChildItem -LiteralPath "Cert:\$store" | ForEach-Object {
            [pscustomobject]@{
                Store      = $store
                Subject    = $_.Subject
                Issuer     = $_.Issuer
                Expires    = $_.NotAfter
                Thumbprint = $_.Thumbprint
            }
        }
    }
}

function Get-CurrentUserInfo {
    <#
    .SYNOPSIS
        Shows the user name and domain this session runs as.
    #>
    [CmdletBinding()]
    param()

    [pscustomobject]@{
        UserName      = [Security.Principal.WindowsIdentity]::GetCurrent().Name
        UserDomain    = $env:USERDOMAIN
        UserDnsDomain = $env:USERDNSDOMAIN
    }
}

function Get-NetworkDevice {
    <#
    .SYNOPSIS
        Lists network hardware with its status, MAC address and driver version.
    #>
    [CmdletBinding()]
    param()

    $adapters = @{}
    Get-NetAdapter -IncludeHidden | Where-Object PnPDeviceID | ForEach-Object { $adapters[$_.PnPDeviceID] = $_ }

    foreach ($device in Get-PnpDevice -Class Net -PresentOnly -ErrorAction SilentlyContinue | Sort-Object FriendlyName) {
        $adapter = $adapters[$device.InstanceId]
        $driver = @{}
        Get-PnpDeviceProperty -InstanceId $device.InstanceId -KeyName DEVPKEY_Device_DriverVersion, DEVPKEY_Device_DriverDate -ErrorAction SilentlyContinue |
            ForEach-Object { $driver[$_.KeyName] = $_.Data }
        [pscustomobject]@{
            Device        = $device.FriendlyName
            Adapter       = $adapter.Name
            Status        = if ($adapter) { $adapter.Status } else { $device.Status }
            MacAddress    = $adapter.MacAddress
            DriverVersion = $driver.DEVPKEY_Device_DriverVersion
            DriverDate    = Format-DriverDate $driver.DEVPKEY_Device_DriverDate
        }
    }
}

#endregion

#region 2. Tools: System inventory

function Get-ComputerInventory {
    <#
    .SYNOPSIS
        Collects a full inventory of this computer: model, Windows, processor, disks, network and busiest processes.
    .PARAMETER TopProcessCount
        How many of the busiest processes to list.
    .PARAMETER IncludeLicensing
        Include Windows and Office license status. This adds a few seconds.
    #>
    [CmdletBinding()]
    param(
        [ValidateRange(1, 100)]
        [int]$TopProcessCount = 10,

        [switch]$IncludeLicensing
    )

    $system = Get-CimInstance Win32_ComputerSystem
    $windows = Get-CimInstance Win32_OperatingSystem
    $bios = Get-CimInstance Win32_BIOS
    $result = [ordered]@{
        ComputerName     = $system.Name
        LoggedOnUser     = $system.UserName
        Manufacturer     = $system.Manufacturer
        Model            = $system.Model
        MemoryGB         = [math]::Round($system.TotalPhysicalMemory / 1GB, 1)
        OperatingSystem  = $windows.Caption
        OSVersion        = $windows.Version
        LastBootTime     = $windows.LastBootUpTime
        BiosManufacturer = $bios.Manufacturer
        BiosVersion      = $bios.SMBIOSBIOSVersion
        BiosSerialNumber = $bios.SerialNumber
        Processors       = @(Get-CimInstance Win32_Processor | Select-Object Name, MaxClockSpeed, NumberOfCores, NumberOfLogicalProcessors)
        Disks            = @(Get-Disk | Select-Object Number, FriendlyName, PartitionStyle, OperationalStatus, HealthStatus,
            @{ Name = 'SizeGB'; Expression = { [math]::Round($_.Size / 1GB, 1) } })
        Volumes          = @(Get-Volume | Select-Object DriveLetter, FileSystemLabel, FileSystem, HealthStatus,
            @{ Name = 'SizeGB'; Expression = { [math]::Round($_.Size / 1GB, 1) } },
            @{ Name = 'FreeGB'; Expression = { [math]::Round($_.SizeRemaining / 1GB, 1) } })
        NetworkAdapters  = @(Get-NetAdapter | Select-Object Name, InterfaceDescription, Status, LinkSpeed, MacAddress)
        NetworkProfiles  = @(Get-NetConnectionProfile | Select-Object Name, InterfaceAlias, IPv4Connectivity, IPv6Connectivity, NetworkCategory)
        IPAddresses      = @(Get-NetIPAddress | Select-Object InterfaceAlias, AddressFamily, IPAddress, PrefixLength)
        DnsServers       = @(Get-DnsClientServerAddress | Where-Object ServerAddresses |
                Select-Object InterfaceAlias, @{ Name = 'ServerAddresses'; Expression = { $_.ServerAddresses -join ', ' } })
        TopProcesses     = @(Get-Process | Sort-Object CPU -Descending | Select-Object -First $TopProcessCount Name, Id,
            @{ Name = 'CpuSeconds'; Expression = { [math]::Round($_.CPU, 1) } },
            @{ Name = 'MemoryMB'; Expression = { [math]::Round($_.WorkingSet64 / 1MB, 1) } })
    }
    if ($IncludeLicensing) {
        $status = 'Unlicensed', 'Licensed', 'Out-of-box grace', 'Out-of-tolerance grace', 'Non-genuine grace', 'Notification', 'Extended grace'
        $result.Licensing = @(Get-CimInstance SoftwareLicensingProduct -Filter 'PartialProductKey IS NOT NULL' |
                Select-Object Name, @{ Name = 'Status'; Expression = { $status[$_.LicenseStatus] } }, PartialProductKey)
    }
    [pscustomobject]$result
}

function Get-BiosInfo {
    <#
    .SYNOPSIS
        Shows the BIOS maker, version, release date and serial number.
    .PARAMETER ComputerName
        Computers to check. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ComputerName = @(''),

        [pscredential]$Credential
    )

    foreach ($computer in $ComputerName) {
        try {
            Invoke-WithCimSession -ComputerName $computer -Credential $Credential -ScriptBlock {
                param($cim)
                $bios = Get-CimInstance @cim -ClassName Win32_BIOS
                [pscustomobject]@{
                    ComputerName = if ($computer) { $computer } else { [Environment]::MachineName }
                    Manufacturer = $bios.Manufacturer
                    Version      = $bios.SMBIOSBIOSVersion
                    ReleaseDate  = Format-DriverDate $bios.ReleaseDate
                    SerialNumber = $bios.SerialNumber
                }
            }
        }
        catch { Write-Error ('{0}: {1}' -f $computer, $_.Exception.Message) }
    }
}

function Get-MotherboardInfo {
    <#
    .SYNOPSIS
        Shows the motherboard, chassis type, asset tag and BIOS version.
    .PARAMETER ComputerName
        Computers to check. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ComputerName = @(''),

        [pscredential]$Credential
    )

    $chassisNames = @{
        1 = 'Other'; 2 = 'Unknown'; 3 = 'Desktop'; 4 = 'Low Profile Desktop'; 5 = 'Pizza Box'; 6 = 'Mini Tower'; 7 = 'Tower'
        8 = 'Portable'; 9 = 'Laptop'; 10 = 'Notebook'; 11 = 'Handheld'; 12 = 'Docking Station'; 13 = 'All in One'
        14 = 'Sub Notebook'; 15 = 'Space-saving'; 16 = 'Lunch Box'; 17 = 'Main Server Chassis'; 18 = 'Expansion Chassis'
        19 = 'SubChassis'; 20 = 'Bus Expansion Chassis'; 21 = 'Peripheral Chassis'; 22 = 'RAID Chassis'
        23 = 'Rack Mount Chassis'; 24 = 'Sealed-case PC'; 28 = 'Blade'; 29 = 'Blade Enclosure'; 30 = 'Tablet'
        31 = 'Convertible'; 32 = 'Detachable'; 33 = 'IoT Gateway'; 34 = 'Embedded PC'; 35 = 'Mini PC'; 36 = 'Stick PC'
    }
    foreach ($computer in $ComputerName) {
        try {
            Invoke-WithCimSession -ComputerName $computer -Credential $Credential -ScriptBlock {
                param($cim)
                $board = Get-CimInstance @cim -ClassName Win32_BaseBoard
                $bios = Get-CimInstance @cim -ClassName Win32_BIOS
                $product = Get-CimInstance @cim -ClassName Win32_ComputerSystemProduct
                $enclosure = Get-CimInstance @cim -ClassName Win32_SystemEnclosure | Select-Object -First 1
                # Some computers report several types. Prefer the first that is not Unknown (2).
                $type = $enclosure.ChassisTypes | Sort-Object { $_ -eq 2 } -Stable | Select-Object -First 1
                [pscustomobject]@{
                    ComputerName    = if ($computer) { $computer } else { [Environment]::MachineName }
                    BoardVendor     = $board.Manufacturer
                    BoardModel      = $board.Product
                    BoardVersion    = $board.Version
                    BoardSerial     = $board.SerialNumber
                    BiosVendor      = $bios.Manufacturer
                    BiosVersion     = $bios.SMBIOSBIOSVersion
                    BiosReleaseDate = Format-DriverDate $bios.ReleaseDate
                    SystemSku       = $product.SKUNumber
                    SystemUuid      = $product.UUID
                    ChassisType     = if ($null -ne $type) { $chassisNames[[int]$type] ?? $type } else { $null }
                    AssetTag        = $enclosure.SMBIOSAssetTag
                }
            }
        }
        catch { Write-Error ('{0}: {1}' -f $computer, $_.Exception.Message) }
    }
}

function Get-DriverInventory {
    <#
    .SYNOPSIS
        Lists installed device drivers with their version, date and signature.
    .PARAMETER UnsignedOnly
        Only show drivers that are not signed.
    #>
    [CmdletBinding()]
    param([switch]$UnsignedOnly)

    Get-CimInstance Win32_PnPSignedDriver -ErrorAction Stop |
        Where-Object { -not $UnsignedOnly -or $_.IsSigned -eq $false } |
        Sort-Object DeviceName |
        Select-Object DeviceName, Manufacturer, DriverVersion, @{ Name = 'DriverDate'; Expression = { Format-DriverDate $_.DriverDate } }, IsSigned, Signer
}

function Get-InstalledProgram {
    <#
    .SYNOPSIS
        Lists installed programs with their version, publisher and uninstall command.
    .PARAMETER Name
        Only show programs whose name contains this text. Leave blank for all.
    .PARAMETER IncludeCurrentUser
        Include programs installed only for the current user.
    #>
    [CmdletBinding()]
    param(
        [string]$Name,

        [switch]$IncludeCurrentUser
    )

    $paths = @(
        'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
        'HKLM:\SOFTWARE\Wow6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*'
        if ($IncludeCurrentUser) { 'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*' }
    )
    Get-ItemProperty -Path $paths -ErrorAction SilentlyContinue |
        Where-Object { $_.DisplayName -and (-not $Name -or $_.DisplayName.Contains($Name, [StringComparison]::OrdinalIgnoreCase)) } |
        Sort-Object DisplayName, DisplayVersion, Publisher -Unique |
        Select-Object @{ Name = 'Name'; Expression = { $_.DisplayName } },
        @{ Name = 'Version'; Expression = { $_.DisplayVersion } },
        Publisher, InstallDate, InstallLocation, UninstallString
}

#endregion

#region 3. Tool catalog

# Menus follow the order of this list.
#   Platform  where the tool works: Windows, Linux, MacOS
#   Admin     needs an administrator or root session
#   Risk      Read: runs straight away. Change: asks yes or no. Disruptive: asks you to type RUN.
#   Warning   what to know before running a Change or Disruptive tool
#   Columns   columns to show when the result has too many for a table. Saved files have them all.
#   Keywords  extra words that find the tool in a search
$script:ToolboxCatalog = @(
    @{ Command = 'Get-MacAddress'; Title = 'MAC addresses'; Category = 'Networking'; Group = 'Adapters and addresses'
        Platform = 'Windows', 'Linux'; Keywords = 'ethernet physical hardware nic'
    }
    @{ Command = 'Get-IPConfiguration'; Title = 'IP configuration'; Category = 'Networking'; Group = 'Adapters and addresses'
        Platform = 'Windows'; Keywords = 'ipconfig dns gateway dhcp'
    }
    @{ Command = 'Get-NetworkDevice'; Title = 'Network devices and drivers'; Category = 'Networking'; Group = 'Adapters and addresses'
        Platform = 'Windows'; Keywords = 'nic adapter hardware'
    }
    @{ Command = 'Get-NetBandwidth'; Title = 'Measure bandwidth'; Category = 'Networking'; Group = 'Adapters and addresses'
        Platform = 'Windows'; Keywords = 'speed throughput traffic mbps'
    }
    @{ Command = 'Set-ComputerNetworkIdentity'; Title = 'Set static IP, DNS and computer name'; Category = 'Networking'; Group = 'Adapters and addresses'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'rename hostname gateway'
        Warning = 'This changes the IP address, DNS servers and name of this computer. A wrong value can cut it off the network, including any remote session you are using.'
    }
    @{ Command = 'Clear-DhcpLease'; Title = 'Release DHCP address'; Category = 'Networking'; Group = 'DHCP and ARP'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'ipconfig ipv4 ipv6 lease'
        Warning = 'This computer loses its network connection until you renew the address. A remote session will drop.'
    }
    @{ Command = 'Update-DhcpLease'; Title = 'Renew DHCP address'; Category = 'Networking'; Group = 'DHCP and ARP'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'ipconfig ipv4 ipv6 lease'
        Warning = 'The network connection can drop briefly, and the address can change.'
    }
    @{ Command = 'Clear-ArpCache'; Title = 'Clear ARP cache'; Category = 'Networking'; Group = 'DHCP and ARP'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'neighbor neighbour'
        Warning = 'Windows learns the entries again by itself. Permanent entries are not relearned if you choose to include them.'
    }
    @{ Command = 'Set-ArpRetryCount'; Title = 'Set ARP retry count'; Category = 'Networking'; Group = 'DHCP and ARP'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'duplicate gratuitous registry'
        Warning = 'This changes the registry and takes effect after a restart. 0 turns off the duplicate address check.'
    }
    @{ Command = 'Start-TcpListener'; Title = 'Listen on a TCP port'; Category = 'Networking'; Group = 'Connection tests'
        Platform = 'Windows', 'Linux', 'MacOS'; Risk = 'Change'; Keywords = 'server socket firewall'
        Warning = 'This opens a port until you stop it. On 0.0.0.0, any computer that can reach this one can send text to it.'
    }
    @{ Command = 'Send-TcpMessage'; Title = 'Send text to a TCP port'; Category = 'Networking'; Group = 'Connection tests'
        Platform = 'Windows', 'Linux', 'MacOS'; Risk = 'Change'; Keywords = 'client socket firewall connect'
        Warning = 'This sends your text, unencrypted, to the server and port above.'
    }
    @{ Command = 'Get-GeoLocation'; Title = 'Find this computer''s location'; Category = 'Networking'; Group = 'Connection tests'
        Platform = 'Windows', 'Linux', 'MacOS'; Keywords = 'google gps coordinates geolocate'
    }
    @{ Command = 'Get-WiFiEvent'; Title = 'Wi-Fi and network events'; Category = 'Networking'; Group = 'Wi-Fi'
        Platform = 'Windows'; Admin = $true; Columns = 'Time', 'Id', 'Level', 'Provider', 'Message'; Keywords = 'wlan wireless log ncsi ndis eap wcm kernel'
    }
    @{ Command = 'Get-WiFiProfile'; Title = 'Saved Wi-Fi networks'; Category = 'Networking'; Group = 'Wi-Fi'
        Platform = 'Windows'; Keywords = 'wlan wireless ssid netsh'
    }
    @{ Command = 'Get-WiFiDetail'; Title = 'All Wi-Fi details'; Category = 'Networking'; Group = 'Wi-Fi'
        Platform = 'Windows'; Keywords = 'wlan wireless signal netsh'
    }
    @{ Command = 'New-WiFiReport'; Title = 'Create the Windows Wi-Fi report'; Category = 'Networking'; Group = 'Wi-Fi'
        Platform = 'Windows'; Admin = $true; Keywords = 'wlan wireless html'
    }
    @{ Command = 'Get-NetworkCertificate'; Title = 'Sign-in certificates'; Category = 'Networking'; Group = 'Wi-Fi'
        Platform = 'Windows'; Keywords = 'wlan 802.1x eap expiry'
    }
    @{ Command = 'Get-CurrentUserInfo'; Title = 'Current user and domain'; Category = 'Networking'; Group = 'Wi-Fi'
        Platform = 'Windows'; Keywords = 'whoami account'
    }
    @{ Command = 'Get-ComputerInventory'; Title = 'Full computer inventory'; Category = 'System inventory'; Group = 'Overview'
        Platform = 'Windows'; Keywords = 'computer info cpu memory disk volume process license'
    }
    @{ Command = 'Get-BiosInfo'; Title = 'BIOS information'; Category = 'System inventory'; Group = 'Hardware'
        Platform = 'Windows'; Keywords = 'firmware serial'
    }
    @{ Command = 'Get-MotherboardInfo'; Title = 'Motherboard and chassis'; Category = 'System inventory'; Group = 'Hardware'
        Platform = 'Windows'; Keywords = 'mobo baseboard serial asset uuid laptop desktop'
    }
    @{ Command = 'Get-DriverInventory'; Title = 'Installed drivers'; Category = 'System inventory'; Group = 'Software'
        Platform = 'Windows'; Columns = 'DeviceName', 'Manufacturer', 'DriverVersion', 'DriverDate', 'IsSigned'; Keywords = 'unsigned signature pnp'
    }
    @{ Command = 'Get-InstalledProgram'; Title = 'Installed programs'; Category = 'System inventory'; Group = 'Software'
        Platform = 'Windows'; Columns = 'Name', 'Version', 'Publisher', 'InstallDate'; Keywords = 'software application uninstall'
    }
)

#endregion

#region 4. Toolbox engine: no prompts or screen output, so another interface can reuse it

function Get-ToolboxTool {
    # Returns the catalog as objects, with the reason a tool cannot run here in Unavailable.
    $platform = if ($IsWindows) { 'Windows' } elseif ($IsLinux) { 'Linux' } else { 'MacOS' }
    $isAdmin = Test-ToolboxAdministrator
    foreach ($entry in $script:ToolboxCatalog) {
        $help = (Get-Command $entry.Command -CommandType Function).ScriptBlock.Ast.GetHelpContent()
        [pscustomobject]@{
            Command     = $entry.Command
            Title       = $entry.Title
            Category    = $entry.Category
            Group       = $entry.Group
            Description = $help.Synopsis.Trim()
            Risk        = $entry.Risk ?? 'Read'
            Warning     = $entry.Warning
            Columns     = $entry.Columns
            Keywords    = $entry.Keywords
            Unavailable = if ($platform -notin $entry.Platform) { 'needs {0}' -f ($entry.Platform -join ' or ') }
            elseif ($entry.Admin -and -not $isAdmin) { 'needs an administrator' }
        }
    }
}

function Test-ToolboxAdministrator {
    if ($IsWindows) {
        $principal = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
        return $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
    }
    (id -u) -eq '0'
}

function Find-ToolboxTool {
    # Returns the tools that contain every word of the search text.
    param([object[]]$Tool, [string]$Text)

    $words = $Text -split '\s+' | Where-Object { $_ }
    $Tool | Where-Object {
        $haystack = $_.Title, $_.Description, $_.Category, $_.Group, $_.Keywords, $_.Command -join ' '
        @($words | Where-Object { -not $haystack.Contains($_, [StringComparison]::OrdinalIgnoreCase) }).Count -eq 0
    }
}

function Get-ToolboxParameter {
    # Describes each input of a tool: what to ask, what kind of value it takes, and its default.
    param([Parameter(Mandatory)][string]$Command)

    $function = Get-Command $Command -CommandType Function
    $ast = $function.ScriptBlock.Ast
    $help = $ast.GetHelpContent().Parameters
    foreach ($parameterAst in $ast.Body.ParamBlock.Parameters) {
        $name = $parameterAst.Name.VariablePath.UserPath
        $metadata = $function.Parameters[$name]
        $type = $metadata.ParameterType
        $choices = @($metadata.Attributes | Where-Object { $_ -is [ValidateSet] }).ValidValues
        [pscustomobject]@{
            Name        = $name
            Label       = ($name -creplace '(?<=[a-z])(?=[A-Z])', ' ' -creplace '(?<=[A-Z])(?=[A-Z][a-z])', ' ')
            Description = "$($help[$name.ToUpperInvariant()])".Trim() -replace '\s*\r?\n\s*', ' '
            Type        = $type
            Kind        = if ($type -eq [switch]) { 'Switch' }
            elseif ($type -eq [pscredential]) { 'Credential' }
            elseif ($type -eq [securestring]) { 'Secret' }
            elseif ($choices) { 'Choice' }
            elseif ($type.IsArray) { 'List' }
            else { 'Text' }
            Choices     = $choices
            Mandatory   = @($metadata.Attributes | Where-Object { $_ -is [Parameter] -and $_.Mandatory }).Count -gt 0
            # Only literal defaults are shown. A blank or wildcard default is explained in the description.
            Default     = if ($parameterAst.DefaultValue -is [Management.Automation.Language.ConstantExpressionAst] -and $parameterAst.DefaultValue.Value -ne '*') { $parameterAst.DefaultValue.Value }
            Validation  = @($metadata.Attributes | Where-Object { $_ -is [Management.Automation.ValidateArgumentsAttribute] })
        }
    }
}

function ConvertTo-ToolboxValue {
    # Converts typed text to the type a parameter expects and applies its validation. Throws a readable error.
    param(
        [Parameter(Mandatory)][object]$Parameter,
        [Parameter(Mandatory)][string]$Text
    )

    $source = $Text
    if ($Parameter.Kind -eq 'List') { $source = @($Text -split ',' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) }
    try { $value = [Management.Automation.LanguagePrimitives]::ConvertTo($source, $Parameter.Type, [cultureinfo]::InvariantCulture) }
    catch {
        $elementType = if ($Parameter.Type.IsArray) { $Parameter.Type.GetElementType() } else { $Parameter.Type }
        $expected = switch ($elementType) {
            ([ipaddress]) { 'an IP address, such as 192.168.1.10' }
            ([int]) { 'a whole number' }
            ([double]) { 'a number' }
            default { "a $($elementType.Name) value" }
        }
        throw "'$Text' is not $expected."
    }
    # .NET fills in missing parts, so 1.2.3 would silently become 1.2.0.3. Only accept what was typed.
    foreach ($address in $value) {
        if ($address -is [ipaddress] -and $address.AddressFamily -eq 'InterNetwork' -and "$address" -notin $source) {
            throw "'$Text' is not a complete IP address, such as 192.168.1.10."
        }
    }
    foreach ($rule in $Parameter.Validation) {
        try { $null = [psvariable]::new('value', $value, 'None', [Collections.ObjectModel.Collection[Attribute]]@($rule)) }
        catch {
            if ($rule -is [ValidateRange]) { throw "Enter a value from $($rule.MinRange) to $($rule.MaxRange)." }
            if ($rule -is [ValidateSet]) { throw "Choose one of: $($rule.ValidValues -join ', ')." }
            throw ($rule.ErrorMessage ?? $_.Exception.GetBaseException().Message)
        }
    }
    , $value
}

function Get-ToolboxCommandText {
    # Returns the PowerShell command for a tool and its inputs. Passwords and keys are never written out.
    param([string]$Command, [Collections.IDictionary]$Argument)

    $parts = foreach ($name in $Argument.Keys) {
        $value = $Argument[$name]
        if ($value -is [switch] -or $value -is [bool]) { if ($value) { "-$name" }; continue }
        $text = if ($value -is [pscredential]) { '(Get-Credential)' }
        elseif ($value -is [securestring]) { '(Read-Host -AsSecureString)' }
        else {
            @($value | ForEach-Object {
                    if ($_ -is [int] -or $_ -is [double]) { $_.ToString([cultureinfo]::InvariantCulture) }
                    else { "'{0}'" -f [Management.Automation.Language.CodeGeneration]::EscapeSingleQuotedStringContent("$_") }
                }) -join ', '
        }
        "-$name $text"
    }
    (@($Command) + $parts | Where-Object { $_ }) -join ' '
}

function Get-NestedProperty {
    # Returns the names of properties that hold a list of objects, which need a table of their own.
    param([object]$InputObject)

    if ($InputObject -is [string]) { return }
    foreach ($property in $InputObject.PSObject.Properties) {
        if ($property.Value -is [array] -and $property.Value.Count -gt 0 -and $property.Value[0] -is [Management.Automation.PSCustomObject]) { $property.Name }
    }
}

function Export-ToolboxResult {
    # Saves results as CSV, JSON or text, depending on the file extension.
    param([object[]]$InputObject, [string]$Path)

    $folder = Split-Path $Path
    if ($folder -and -not (Test-Path -LiteralPath $folder)) { throw "The folder $folder does not exist." }
    switch ([IO.Path]::GetExtension($Path)) {
        '.csv' {
            if ($InputObject[0] -is [string]) { throw 'This result is plain text. Save it as .txt.' }
            # A CSV cell holds one value, so nested tables are stored as JSON text.
            $columns = foreach ($name in $InputObject[0].PSObject.Properties.Name) {
                @{ Name = $name; Expression = { $value = $_.$name; if ($value -is [array]) { ConvertTo-Json $value -Compress -Depth 5 } else { $value } }.GetNewClosure() }
            }
            $InputObject | Select-Object $columns | Export-Csv -LiteralPath $Path -Encoding utf8BOM -ErrorAction Stop
        }
        '.json' { ConvertTo-Json $InputObject -Depth 6 -EnumsAsStrings | Set-Content -LiteralPath $Path -ErrorAction Stop }
        '.txt' {
            $text = if ($InputObject[0] -is [string]) { $InputObject }
            else {
                foreach ($item in $InputObject) {
                    $nested = @(Get-NestedProperty $item)
                    $item | Select-Object * -ExcludeProperty $nested | Format-List | Out-String -Width 4096
                    foreach ($name in $nested) { "$name`n" + ($item.$name | Format-Table -AutoSize | Out-String -Width 4096) }
                }
            }
            # PowerShell adds color codes to formatted text, which would show up as noise in a file.
            $text -replace '\e\[[\d;]*m' | Set-Content -LiteralPath $Path -ErrorAction Stop
        }
        default { throw 'End the file name with .csv, .json or .txt.' }
    }
}

#endregion

#region 5. Terminal menu

function Read-ToolboxLine {
    param([string]$Prompt)

    $line = Read-Host -Prompt $Prompt
    # Without this check, a closed input stream would redraw the menu forever.
    if ($null -eq $line) { throw 'The toolbox needs an interactive terminal.' }
    $line.Trim()
}

function Write-ToolboxHeader {
    param([string]$Title)

    Clear-Host
    $role = if (Test-ToolboxAdministrator) { 'administrator' } else { 'standard user' }
    Write-Host ('=' * 70) -ForegroundColor DarkCyan
    Write-Host "  $Title" -ForegroundColor Cyan
    Write-Host "  $([Environment]::MachineName), $role" -ForegroundColor DarkGray
    Write-Host ('=' * 70) -ForegroundColor DarkCyan
}

function Read-ToolboxArgument {
    # Asks for each input of a tool. Returns the values the user entered, or nothing if they cancelled.
    param([Parameter(Mandatory)][object]$Tool)

    $argument = [ordered]@{}
    $parameters = @(Get-ToolboxParameter $Tool.Command)
    if ($parameters) { Write-Host "Press Enter to keep the value in [brackets]. Type 'cancel' to go back.`n" -ForegroundColor DarkGray }

    foreach ($parameter in $parameters) {
        if ($parameter.Kind -eq 'Credential') {
            # An account only matters for another computer.
            if (-not @($argument.ComputerName | Where-Object { -not (Test-LocalComputerName $_) })) { continue }
        }

        Write-Host $parameter.Label -ForegroundColor White -NoNewline
        Write-Host "  $($parameter.Description)" -ForegroundColor Gray
        if ($IsWindows -and $parameter.Name -in 'InterfaceAlias', 'InterfaceName') {
            Write-Host "  Adapters here: $((Get-NetAdapter -ErrorAction SilentlyContinue).Name -join ', ')" -ForegroundColor DarkGray
        }
        if ($parameter.Kind -eq 'Choice') {
            $number = 0
            Write-Host ('  ' + (@($parameter.Choices | ForEach-Object { $number++; "$number = $_" }) -join '   '))
        }

        $prompt = switch ($parameter.Kind) {
            'Switch' { '  y/n [n]' }
            'Credential' { '  Use a different account? y/n [n]' }
            'List' { '  Separate several with commas' + $(if ($parameter.Mandatory) { ' (required)' } else { ' [none]' }) }
            default { if ($parameter.Mandatory) { '  Value (required)' } else { '  Value [{0}]' -f ($parameter.Default ?? 'none') } }
        }

        while ($true) {
            if ($parameter.Kind -eq 'Secret') {
                $secret = Read-Host -Prompt '  Value (required)' -AsSecureString
                if ($null -eq $secret) { throw 'The toolbox needs an interactive terminal.' }
                if ($secret.Length -eq 0) { return }
                $argument[$parameter.Name] = $secret
                break
            }

            $text = Read-ToolboxLine $prompt
            if ($text -eq 'cancel') { return }
            if (-not $text) {
                if (-not $parameter.Mandatory) { break }
                Write-Host '  This one is required.' -ForegroundColor Yellow
                continue
            }
            if ($parameter.Kind -in 'Switch', 'Credential') {
                if ($text -in 'n', 'no') { break }
                if ($text -notin 'y', 'yes') { Write-Host '  Type y or n.' -ForegroundColor Yellow; continue }
                $argument[$parameter.Name] = if ($parameter.Kind -eq 'Switch') { $true } else { Get-Credential -Message 'Account for the remote computers' }
                break
            }
            if ($parameter.Kind -eq 'Choice' -and $text -match '^\d+$' -and [int]$text -in 1..$parameter.Choices.Count) {
                $text = $parameter.Choices[[int]$text - 1]
            }
            try {
                $argument[$parameter.Name] = ConvertTo-ToolboxValue -Parameter $parameter -Text $text
                break
            }
            catch { Write-Host "  $($_.Exception.Message)" -ForegroundColor Yellow }
        }
    }
    $argument
}

function Confirm-ToolboxRun {
    param([object]$Tool)

    if ($Tool.Risk -eq 'Read') { return $true }
    $isDisruptive = $Tool.Risk -eq 'Disruptive'
    Write-Host "`nWARNING: $($Tool.Warning)" -ForegroundColor ($isDisruptive ? 'Red' : 'Yellow')
    if ($isDisruptive) { return (Read-ToolboxLine 'Type RUN to go ahead, or press Enter to cancel') -ceq 'RUN' }
    (Read-ToolboxLine 'Go ahead? y/n [n]') -in 'y', 'yes'
}

function Show-ToolboxResult {
    param([object[]]$InputObject, [string[]]$Columns)

    if ($InputObject[0] -is [string]) { $InputObject | Out-Host; return }

    $nested = @(Get-NestedProperty $InputObject[0])
    $flat = $InputObject | Select-Object * -ExcludeProperty $nested
    if ($InputObject.Count -eq 1 -and @($flat.PSObject.Properties).Count -gt 4) { $flat | Format-List | Out-Host }
    else { $flat | Format-Table -Property ($Columns ? $Columns : '*') -AutoSize -Wrap | Out-Host }

    foreach ($item in $InputObject) {
        foreach ($name in $nested) {
            $heading = if ($InputObject.Count -gt 1) { "$name for $($item.Name)" } else { $name }
            Write-Host $heading -ForegroundColor Cyan
            $item.$name | Format-Table -AutoSize -Wrap | Out-Host
        }
    }
}

function Save-ToolboxResult {
    param([object]$Tool, [object[]]$InputObject)

    # An elevated session starts in System32, so suggest the Documents folder instead of the current one.
    $folder = [Environment]::GetFolderPath('MyDocuments')
    if (-not $folder -or -not (Test-Path -LiteralPath $folder)) { $folder = $HOME }
    $extension = if ($InputObject[0] -is [string]) { 'txt' } elseif (Get-NestedProperty $InputObject[0]) { 'json' } else { 'csv' }
    $default = Join-Path $folder ('{0}_{1:yyyyMMdd-HHmmss}.{2}' -f ($Tool.Command -replace '^\w+-'), (Get-Date), $extension)
    Write-Host 'End the name with .csv, .json or .txt to choose the format.' -ForegroundColor DarkGray
    while ($true) {
        $path = Read-ToolboxLine "Save to [$default]"
        if ($path -eq 'cancel') { return }
        $path = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($(if ($path) { $path.Trim('"', "'") } else { $default }))
        if ((Test-Path -LiteralPath $path) -and (Read-ToolboxLine "$path exists. Replace it? y/n [n]") -notin 'y', 'yes') { continue }
        try {
            Export-ToolboxResult -InputObject $InputObject -Path $path
            Write-Host "Saved to $path" -ForegroundColor Green
            return
        }
        catch { Write-Host "$($_.Exception.Message) Type 'cancel' to stop saving." -ForegroundColor Yellow }
    }
}

function Invoke-ToolboxMenuTool {
    # The screen for one tool: explain it, ask for inputs, confirm, run, and offer to save the result.
    param([Parameter(Mandatory)][object]$Tool)

    Write-ToolboxHeader "$($Tool.Category) > $($Tool.Title)"
    Write-Host "$($Tool.Description)`n"
    if ($Tool.Unavailable) {
        Write-Host "You can't run this here: it $($Tool.Unavailable)." -ForegroundColor Yellow
        $null = Read-ToolboxLine 'Press Enter to go back'
        return
    }

    $argument = Read-ToolboxArgument $Tool
    if ($null -eq $argument) { return }

    Write-Host "`nCommand: " -ForegroundColor DarkGray -NoNewline
    Write-Host (Get-ToolboxCommandText -Command $Tool.Command -Argument $argument) -ForegroundColor Green
    if (-not (Confirm-ToolboxRun $Tool)) {
        Write-Host 'Cancelled. Nothing was changed.' -ForegroundColor Yellow
        $null = Read-ToolboxLine 'Press Enter to go back'
        return
    }

    Write-Host 'Running...' -ForegroundColor DarkGray
    $command = $Tool.Command
    $result = @()
    $isFinished = $false
    try {
        $result = @(& $command @argument 2>&1 | ForEach-Object {
                if ($_ -is [Management.Automation.ErrorRecord]) { Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red }
                else { $_ }
            })
        $isFinished = $true
    }
    catch { Write-Host "Failed: $($_.Exception.Message)" -ForegroundColor Red }

    if ($result) {
        Show-ToolboxResult -InputObject $result -Columns $Tool.Columns
        if ($result[0] -isnot [string]) { Write-Host "Results: $($result.Count)" -ForegroundColor DarkGray }
        if ((Read-ToolboxLine 'Press Enter to go back, or type S to save the result') -eq 's') {
            Save-ToolboxResult -Tool $Tool -InputObject $result
            $null = Read-ToolboxLine 'Press Enter to go back'
        }
        return
    }
    if ($isFinished) { Write-Host 'Finished. There is nothing to show.' -ForegroundColor Yellow }
    $null = Read-ToolboxLine 'Press Enter to go back'
}

function Show-ToolboxList {
    # Lists tools and opens the chosen one. Returns 'quit' when the user wants to leave the toolbox.
    param([string]$Title, [object[]]$Tool, [object[]]$AllTool, [switch]$ShowCategory)

    while ($true) {
        Write-ToolboxHeader $Title
        $width = ($Tool.Title | Measure-Object Length -Maximum).Maximum
        $heading = $null
        for ($i = 0; $i -lt $Tool.Count; $i++) {
            $item = $Tool[$i]
            $itemHeading = if ($ShowCategory) { "$($item.Category) > $($item.Group)" } else { $item.Group }
            if ($itemHeading -ne $heading) {
                $heading = $itemHeading
                Write-Host "`n  $heading" -ForegroundColor Cyan
            }
            $mark = switch ($item.Risk) { 'Read' { ' ' } 'Change' { '*' } 'Disruptive' { '!' } }
            $line = '  {0,3} {1} {2}' -f ($i + 1), $mark, $item.Title.PadRight($width)
            if ($item.Unavailable) { Write-Host "$line  ($($item.Unavailable))" -ForegroundColor DarkGray }
            else { Write-Host $line -ForegroundColor ($item.Risk -eq 'Disruptive' ? 'Red' : $item.Risk -eq 'Change' ? 'Yellow' : 'White') }
        }
        if (-not $Tool) { Write-Host "`n  Nothing matches." -ForegroundColor Yellow }
        Write-Host "`n  * changes something   ! can disconnect this computer" -ForegroundColor DarkGray
        $choice = Read-ToolboxLine 'Number, word to search, B for back or Q to quit'
        if ($choice -in 'b', '') { return }
        if ($choice -eq 'q') { return 'quit' }
        if ($choice -match '^\d{1,4}$') {
            if ([int]$choice -in 1..[math]::Max(1, $Tool.Count) -and $Tool) { Invoke-ToolboxMenuTool $Tool[[int]$choice - 1] }
            continue
        }
        $found = @(Find-ToolboxTool -Tool $AllTool -Text $choice)
        return Show-ToolboxList -Title "Search: $choice" -Tool $found -AllTool $AllTool -ShowCategory
    }
}

function Show-Toolbox {
    # The main menu.
    $tools = @(Get-ToolboxTool)
    $categories = @($tools.Category | Select-Object -Unique)
    while ($true) {
        Write-ToolboxHeader 'ADMIN TOOLBOX'
        Write-Host
        for ($i = 0; $i -lt $categories.Count; $i++) {
            $own = @($tools | Where-Object Category -EQ $categories[$i])
            $ready = @($own | Where-Object { -not $_.Unavailable }).Count
            Write-Host ('  {0,3}  {1,-24}' -f ($i + 1), $categories[$i]) -NoNewline
            Write-Host "$ready of $($own.Count) tools work in this session" -ForegroundColor DarkGray
        }
        Write-Host
        $choice = Read-ToolboxLine 'Number, word to search, or Q to quit'
        if ($choice -eq 'q') { return }
        if (-not $choice) { continue }
        $answer = if ($choice -match '^\d{1,4}$') {
            if ([int]$choice -notin 1..$categories.Count) { continue }
            $category = $categories[[int]$choice - 1]
            Show-ToolboxList -Title $category -Tool @($tools | Where-Object Category -EQ $category) -AllTool $tools
        }
        else {
            Show-ToolboxList -Title "Search: $choice" -Tool @(Find-ToolboxTool -Tool $tools -Text $choice) -AllTool $tools -ShowCategory
        }
        if ($answer -eq 'quit') { return }
    }
}

#endregion

# Dot-sourcing loads the functions only. Running the file opens the menu.
if ($MyInvocation.InvocationName -ne '.') { Show-Toolbox }
