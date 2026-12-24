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

function Invoke-OnComputer {
    # Runs a script block on each computer and adds its name to the results. This computer needs no remoting.
    # Remote computers run the block in Windows PowerShell 5.1. A computer that fails does not stop the others.
    param(
        [string[]]$ComputerName = @(''),

        [pscredential]$Credential,

        [Parameter(Mandatory)]
        [scriptblock]$ScriptBlock,

        [object[]]$ArgumentList = @()
    )

    foreach ($computer in $ComputerName) {
        $isLocal = Test-LocalComputerName $computer
        $label = if ($isLocal) { [Environment]::MachineName } else { $computer }
        try {
            $output = if ($isLocal) { & $ScriptBlock @ArgumentList }
            else {
                $remote = @{ ComputerName = $computer; ScriptBlock = $ScriptBlock; ArgumentList = $ArgumentList; ErrorAction = 'Stop' }
                if ($Credential) { $remote.Credential = $Credential }
                Invoke-Command @remote
            }
            foreach ($item in $output) {
                if ($item -isnot [Management.Automation.PSCustomObject]) { $item; continue }
                $row = [ordered]@{ ComputerName = $label }
                foreach ($property in $item.PSObject.Properties) {
                    if ($property.Name -in 'ComputerName', 'PSComputerName', 'PSShowComputerName', 'RunspaceId') { continue }
                    # Remoting turns arrays into lists.
                    $row[$property.Name] = if ($property.Value -is [Collections.ArrayList]) { , $property.Value.ToArray() } else { $property.Value }
                }
                [pscustomobject]$row
            }
        }
        catch { Write-Error "${label}: $($_.Exception.Message)" }
    }
}

function Invoke-UnixTool {
    # Runs a Linux or macOS command and turns a nonzero exit code into an error that includes the command's output.
    param(
        [Parameter(Mandatory)]
        [string]$FileName,

        [string[]]$ArgumentList
    )

    if (-not (Get-Command $FileName -CommandType Application -ErrorAction SilentlyContinue)) { throw "The command $FileName was not found." }
    $PSNativeCommandUseErrorActionPreference = $false
    $output = & $FileName @ArgumentList 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) {
        throw ('{0} {1} failed (exit code {2}). {3}' -f $FileName, ($ArgumentList -join ' '), $LASTEXITCODE, (($output -join ' ').Trim()))
    }
    $output
}

function Resolve-FullPath {
    # Returns the full path of a file or folder, which may not exist yet.
    param([Parameter(Mandatory)][string]$Path)

    $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
}

function New-RandomPassword {
    # Returns a random password with at least one upper-case letter, lower-case letter, digit and symbol.
    # Characters that are easy to confuse, such as l, I, O and 0, are left out.
    param([int]$Length = 20)

    $sets = 'ABCDEFGHJKLMNPQRSTUVWXYZ', 'abcdefghijkmnpqrstuvwxyz', '23456789', '!#%*+-=?@_'
    $all = -join $sets
    $characters = @(foreach ($set in $sets) { $set[[Security.Cryptography.RandomNumberGenerator]::GetInt32($set.Length)] })
    while ($characters.Count -lt $Length) { $characters += $all[[Security.Cryptography.RandomNumberGenerator]::GetInt32($all.Length)] }
    for ($i = $characters.Count - 1; $i -gt 0; $i--) {
        $j = [Security.Cryptography.RandomNumberGenerator]::GetInt32($i + 1)
        $characters[$i], $characters[$j] = $characters[$j], $characters[$i]
    }
    -join $characters
}

function Import-DismModule {
    # PowerShell from the Microsoft Store cannot load the DISM module directly, so it goes through Windows PowerShell.
    if ($PSHOME -like '*\WindowsApps\*') { Import-Module Dism -UseWindowsPowerShell -WarningAction SilentlyContinue -ErrorAction Stop }
    else { Import-Module Dism -ErrorAction Stop }
}

function Get-DirectoryConnection {
    # Returns the parameters that every Active Directory command of a tool shares.
    # SingleController names one writable domain controller, so that later steps see the result of earlier ones.
    param([string]$Server, [pscredential]$Credential, [switch]$SingleController)

    $connection = @{ ErrorAction = 'Stop' }
    if ($Server) { $connection.Server = $Server }
    if ($Credential) { $connection.Credential = $Credential }
    if ($SingleController) {
        $connection.Server = if ($Server) { (Get-ADRootDSE @connection).dnsHostName } else { "$((Get-ADDomainController -Discover -Writable -ErrorAction Stop).HostName)" }
    }
    $connection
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
        Adapter to configure, for example Ethernet. On Linux, the NetworkManager connection. On macOS, the network service, such as Wi-Fi.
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
    if ($IsWindows) {
        $null = Get-NetAdapter -Name $InterfaceAlias
        $null = New-NetIPAddress -InterfaceAlias $InterfaceAlias -IPAddress $IPAddress -PrefixLength $PrefixLength -DefaultGateway $DefaultGateway -AddressFamily IPv4
        Set-DnsClientServerAddress -InterfaceAlias $InterfaceAlias -ServerAddresses $DnsServerAddress
        Rename-Computer -NewName $NewComputerName -Force -Restart:$Restart -WarningAction SilentlyContinue
    }
    elseif ($IsLinux) {
        $null = Invoke-UnixTool nmcli connection, show, $InterfaceAlias
        $null = Invoke-UnixTool nmcli connection, modify, $InterfaceAlias, 'ipv4.addresses', "$IPAddress/$PrefixLength", 'ipv4.gateway', "$DefaultGateway", 'ipv4.dns', ($DnsServerAddress -join ','), 'ipv4.method', manual
        $null = Invoke-UnixTool nmcli connection, up, $InterfaceAlias
        $null = Invoke-UnixTool hostnamectl set-hostname, $NewComputerName
        # Debian maps the computer name to 127.0.1.1. With the old name there, sudo cannot resolve the new one.
        $hosts = @(Get-Content -LiteralPath /etc/hosts)
        if ($hosts -match '^\s*127\.0\.1\.1\s') {
            $hosts -replace '^\s*127\.0\.1\.1\s.*$', "127.0.1.1`t$NewComputerName" | Set-Content -LiteralPath /etc/hosts
        }
        if ($Restart) { Restart-Computer }
    }
    else {
        $mask = @(foreach ($octet in 0..3) { 256 - [math]::Pow(2, 8 - [math]::Clamp($PrefixLength - $octet * 8, 0, 8)) }) -join '.'
        $null = Invoke-UnixTool networksetup '-setmanual', $InterfaceAlias, "$IPAddress", $mask, "$DefaultGateway"
        $null = Invoke-UnixTool networksetup (@('-setdnsservers', $InterfaceAlias) + @($DnsServerAddress.IPAddressToString))
        foreach ($nameType in 'ComputerName', 'HostName', 'LocalHostName') { $null = Invoke-UnixTool scutil '--set', $nameType, $NewComputerName }
        if ($Restart) { Restart-Computer }
    }
    [pscustomobject]@{
        Adapter        = $InterfaceAlias
        IPAddress      = "$IPAddress/$PrefixLength"
        DefaultGateway = "$DefaultGateway"
        DnsServers     = $DnsServerAddress -join ', '
        NewName        = $NewComputerName
        RestartNeeded  = $IsWindows -and -not $Restart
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

function Get-IPAddressList {
    <#
    .SYNOPSIS
        Lists the IP addresses of this computer.
    .PARAMETER AddressFamily
        Which kind of addresses to show.
    .PARAMETER IncludeLoopback
        Include loopback addresses such as 127.0.0.1.
    .PARAMETER IncludeDisconnected
        Include adapters that are not connected.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('IPv4', 'IPv6', 'Both')]
        [string]$AddressFamily = 'Both',

        [switch]$IncludeLoopback,

        [switch]$IncludeDisconnected
    )

    foreach ($adapter in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if (-not $IncludeDisconnected -and $adapter.OperationalStatus -ne 'Up') { continue }
        if (-not $IncludeLoopback -and $adapter.NetworkInterfaceType -eq 'Loopback') { continue }
        foreach ($entry in $adapter.GetIPProperties().UnicastAddresses) {
            $family = if ($entry.Address.AddressFamily -eq 'InterNetwork') { 'IPv4' } else { 'IPv6' }
            if ($AddressFamily -notin 'Both', $family) { continue }
            [pscustomobject]@{
                Adapter      = $adapter.Name
                Type         = [string]$adapter.NetworkInterfaceType
                Status       = [string]$adapter.OperationalStatus
                Family       = $family
                IPAddress    = "$($entry.Address)"
                PrefixLength = $entry.PrefixLength
            }
        }
    }
}

function Get-NetworkSummary {
    <#
    .SYNOPSIS
        Shows this computer's IP address, network, router, DNS servers and, if you want, its public IP address.
    .PARAMETER IncludePublicAddress
        Also look up the public IP address. This asks the website api.ipify.org.
    #>
    [CmdletBinding()]
    param([switch]$IncludePublicAddress)

    $publicAddress = if ($IncludePublicAddress) {
        try { Invoke-RestMethod -Uri 'https://api.ipify.org' -TimeoutSec 5 -ErrorAction Stop }
        catch { Write-Warning "The public address could not be read: $($_.Exception.Message)" }
    }
    foreach ($adapter in [Net.NetworkInformation.NetworkInterface]::GetAllNetworkInterfaces()) {
        if ($adapter.OperationalStatus -ne 'Up' -or $adapter.NetworkInterfaceType -eq 'Loopback') { continue }
        $properties = $adapter.GetIPProperties()
        foreach ($entry in $properties.UnicastAddresses | Where-Object { $_.Address.AddressFamily -eq 'InterNetwork' }) {
            $first = ConvertTo-IPv4Number $entry.Address
            $mask = [uint32]([uint64][uint32]::MaxValue -shl (32 - $entry.PrefixLength) -band [uint32]::MaxValue)
            $row = [ordered]@{
                Adapter        = $adapter.Name
                IPAddress      = "$($entry.Address)"
                Network        = "$(ConvertFrom-IPv4Number ($first -band $mask))/$($entry.PrefixLength)"
                DefaultGateway = @($properties.GatewayAddresses.Address | Where-Object { $_.AddressFamily -eq 'InterNetwork' }) -join ', '
                DnsServers     = @($properties.DnsAddresses) -join ', '
            }
            if ($IncludePublicAddress) { $row.PublicAddress = $publicAddress }
            [pscustomobject]$row
        }
    }
}

function ConvertTo-IPv4Number {
    # Turns an IPv4 address into a number, so that ranges can be calculated. Not in the menu.
    param([Parameter(Mandatory)][ipaddress]$Address)

    $bytes = $Address.GetAddressBytes()
    [uint32]([uint64]$bytes[0] * 16777216 + $bytes[1] * 65536 + $bytes[2] * 256 + $bytes[3])
}

function ConvertFrom-IPv4Number {
    # Turns a number back into an IPv4 address. Not in the menu.
    param([Parameter(Mandatory)][uint32]$Number)

    '{0}.{1}.{2}.{3}' -f ($Number -shr 24), ($Number -shr 16 -band 255), ($Number -shr 8 -band 255), ($Number -band 255)
}

function Find-NetworkHost {
    <#
    .SYNOPSIS
        Scans a network for computers and devices that answer a ping.
    .PARAMETER Cidr
        Network to scan, such as 192.168.1.0/24. Leave blank for the network this computer is on.
    .PARAMETER ResolveName
        Also look up the name of each device.
    .PARAMETER TimeoutMilliseconds
        How long to wait for each answer, in milliseconds.
    .PARAMETER MaxHosts
        Refuse to scan a network with more addresses than this.
    #>
    [CmdletBinding()]
    param(
        [ValidatePattern('^\d{1,3}(\.\d{1,3}){3}/([0-9]|[12][0-9]|3[0-2])$', ErrorMessage = 'Enter a network such as 192.168.1.0/24.')]
        [string]$Cidr,

        [switch]$ResolveName,

        [ValidateRange(1, 10000)]
        [int]$TimeoutMilliseconds = 500,

        [ValidateRange(1, 65536)]
        [int]$MaxHosts = 1024
    )

    # Assigning an empty default would break the validation rule, so the network is worked out in a new variable.
    $network = $Cidr
    if (-not $network) {
        $own = @(Get-NetworkSummary | Sort-Object { -not $_.DefaultGateway } | Select-Object -First 1)
        if (-not $own) { throw 'This computer has no active IPv4 connection. Enter the network to scan.' }
        $network = $own[0].Network
    }
    $address, $prefix = $network -split '/'
    $prefix = [int]$prefix
    $size = [uint64][math]::Pow(2, 32 - $prefix)
    $start = [uint64](ConvertTo-IPv4Number $address)
    $start -= $start % $size
    $end = $start + $size - 1
    # The first and last address of a normal network are not devices.
    if ($prefix -le 30) { $start++; $end-- }
    $count = $end - $start + 1
    if ($count -gt $MaxHosts) { throw "$network has $count addresses, more than the limit of $MaxHosts. Scan a smaller network or raise the limit." }

    $targets = for ($number = $start; $number -le $end; $number++) { ConvertFrom-IPv4Number $number }
    $timeout = $TimeoutMilliseconds
    $lookUpName = [bool]$ResolveName
    $targets | ForEach-Object -ThrottleLimit 64 -Parallel {
        $target = $_
        $ping = [Net.NetworkInformation.Ping]::new()
        try { $reply = $ping.Send($target, $using:timeout) }
        catch { return }
        finally { $ping.Dispose() }
        if ($reply.Status -ne 'Success') { return }
        $row = [ordered]@{ IPAddress = $target }
        if ($using:lookUpName) { $row.Name = try { [Net.Dns]::GetHostEntry($target).HostName } catch { $null } }
        $row.ResponseMs = $reply.RoundtripTime
        [pscustomobject]$row
    } | Sort-Object { [version]$_.IPAddress }
}

function Test-NetworkPort {
    <#
    .SYNOPSIS
        Checks whether TCP ports on a computer can be reached.
    .PARAMETER Target
        Computers or IP addresses to test.
    .PARAMETER Port
        Port numbers to test. Common ones: 22 SSH, 80 and 443 web, 445 file sharing, 3389 Remote Desktop, 5985 PowerShell remoting.
    .PARAMETER TimeoutMilliseconds
        How long to wait for each port, in milliseconds.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$Target,

        [Parameter(Mandatory)]
        [ValidateRange(1, 65535)]
        [int[]]$Port,

        [ValidateRange(100, 60000)]
        [int]$TimeoutMilliseconds = 3000
    )

    foreach ($computer in $Target) {
        foreach ($number in $Port) {
            $client = [Net.Sockets.TcpClient]::new()
            $watch = [Diagnostics.Stopwatch]::StartNew()
            # Wait throws when the connection is refused, which is an answer too.
            $isOpen = try { $client.ConnectAsync($computer, $number).Wait($TimeoutMilliseconds) -and $client.Connected } catch { $false }
            [pscustomobject]@{ Target = $computer; Port = $number; Reachable = $isOpen; ElapsedMs = $watch.ElapsedMilliseconds }
            $client.Dispose()
        }
    }
}

function Test-WebService {
    <#
    .SYNOPSIS
        Checks whether websites or web services answer, and how fast.
    .PARAMETER Url
        Addresses to test, such as https://www.example.com.
    .PARAMETER TimeoutSeconds
        How long to wait for an answer, in seconds.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^https?://', ErrorMessage = 'Start the address with http:// or https://.')]
        [string[]]$Url,

        [ValidateRange(1, 300)]
        [int]$TimeoutSeconds = 30
    )

    foreach ($address in $Url) {
        $row = [ordered]@{ Url = $address; Works = $false; StatusCode = $null; Status = $null; ElapsedMs = 0; Problem = $null }
        $watch = [Diagnostics.Stopwatch]::StartNew()
        try {
            $response = Invoke-WebRequest -Uri $address -Method Head -TimeoutSec $TimeoutSeconds -ErrorAction Stop
            $row.Works = $true
            $row.StatusCode = [int]$response.StatusCode
            $row.Status = $response.StatusDescription
        }
        catch {
            # HTTP errors such as 404 carry a response. Connection failures do not.
            $failure = $_.Exception.Response
            if ($failure) { $row.StatusCode = [int]$failure.StatusCode; $row.Status = $failure.ReasonPhrase }
            $row.Problem = $_.Exception.Message
        }
        $row.ElapsedMs = $watch.ElapsedMilliseconds
        [pscustomobject]$row
    }
}

function Get-DnsServerSetting {
    <#
    .SYNOPSIS
        Shows which DNS servers this computer uses.
    #>
    [CmdletBinding()]
    param()

    if ($IsWindows) {
        foreach ($entry in Get-DnsClientServerAddress -ErrorAction Stop) {
            foreach ($address in $entry.ServerAddresses) { [pscustomobject]@{ Adapter = $entry.InterfaceAlias; DnsServer = $address } }
        }
        return
    }
    if ($IsMacOS) {
        $resolver = $null
        foreach ($line in Invoke-UnixTool scutil '--dns') {
            if ($line -match '^resolver #(\d+)') { $resolver = "resolver $($Matches[1])" }
            elseif ($line -match '^\s*nameserver\[\d+\]\s*:\s*(\S+)') { [pscustomobject]@{ Adapter = $resolver; DnsServer = $Matches[1] } }
        }
        return
    }
    if (Test-SystemdResolved) {
        foreach ($line in Invoke-UnixTool resolvectl dns, '--no-pager') {
            if ($line -notmatch '^(?:(?<Name>Global)|Link\s+\d+\s+\((?<Name>[^)]+)\)):\s*(?<Servers>.*)$') { continue }
            $adapter = $Matches.Name
            foreach ($address in $Matches.Servers -split '\s+' | Where-Object { $_ }) { [pscustomobject]@{ Adapter = $adapter; DnsServer = $address } }
        }
        return
    }
    foreach ($line in Get-Content -LiteralPath /etc/resolv.conf) {
        if ($line -match '^\s*nameserver\s+(\S+)') { [pscustomobject]@{ Adapter = 'resolv.conf'; DnsServer = $Matches[1] } }
    }
}

function Test-SystemdResolved {
    # resolvectl can be installed while its service is not running. Not in the menu.
    $null -ne (Get-Command resolvectl -CommandType Application -ErrorAction SilentlyContinue) -and (& systemctl is-active systemd-resolved 2>$null) -eq 'active'
}

function Set-DnsServerSetting {
    <#
    .SYNOPSIS
        Changes the DNS servers this computer uses.
    .PARAMETER DnsServerAddress
        DNS server addresses, in order of preference.
    .PARAMETER InterfaceAlias
        Adapters to change. Leave blank for all connected adapters on Windows, or the main one on Linux. On macOS, enter the network service, such as Wi-Fi.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ipaddress[]]$DnsServerAddress,

        [string[]]$InterfaceAlias
    )

    $servers = @($DnsServerAddress.IPAddressToString)
    $names = $InterfaceAlias
    if ($IsWindows) {
        if (-not $names) { $names = (Get-NetAdapter | Where-Object Status -EQ 'Up').Name }
        foreach ($name in $names) { Set-DnsClientServerAddress -InterfaceAlias $name -ServerAddresses $servers -ErrorAction Stop }
    }
    elseif ($IsMacOS) {
        if (-not $names) { throw 'Enter the network service to change, such as Wi-Fi. The command "networksetup -listallnetworkservices" lists them.' }
        foreach ($name in $names) { $null = Invoke-UnixTool networksetup (@('-setdnsservers', $name) + $servers) }
    }
    else {
        $device = if (-not $names) { (Invoke-UnixTool ip route, show, default | Select-Object -First 1) -replace '^.*\sdev\s+(\S+).*$', '$1' }
        if (Test-SystemdResolved) {
            if (-not $names) { $names = $device }
            foreach ($name in $names) { $null = Invoke-UnixTool resolvectl (@('dns', $name) + $servers) }
        }
        else {
            if (-not $names) { $names = Invoke-UnixTool nmcli '--get-values', 'GENERAL.CONNECTION', device, show, $device }
            foreach ($name in $names) {
                foreach ($family in 'ipv4', 'ipv6') {
                    $own = @($servers | Where-Object { ($_ -like '*:*') -eq ($family -eq 'ipv6') })
                    if ($own) { $null = Invoke-UnixTool nmcli connection, modify, $name, "$family.dns", ($own -join ','), "$family.ignore-auto-dns", yes }
                }
                $null = Invoke-UnixTool nmcli connection, up, $name
            }
        }
    }
    foreach ($name in $names) { [pscustomobject]@{ Adapter = $name; DnsServers = $servers -join ', ' } }
}

function Clear-DnsCache {
    <#
    .SYNOPSIS
        Clears the remembered DNS answers on this computer.
    #>
    [CmdletBinding()]
    param()

    $method = if ($IsWindows) {
        Clear-DnsClientCache -ErrorAction Stop
        'Windows DNS client'
    }
    elseif ($IsMacOS) {
        $null = Invoke-UnixTool dscacheutil '-flushcache'
        $null = Invoke-UnixTool killall '-HUP', mDNSResponder
        'mDNSResponder'
    }
    elseif (Test-SystemdResolved) {
        $null = Invoke-UnixTool resolvectl flush-caches
        'systemd-resolved'
    }
    else {
        $service = 'nscd', 'dnsmasq' | Where-Object { (& systemctl is-active $_ 2>$null) -eq 'active' } | Select-Object -First 1
        # Debian, for example, has no DNS cache by default, so there is nothing to clear.
        if (-not $service) { return 'This computer has no DNS cache, so there is nothing to clear.' }
        $null = Invoke-UnixTool systemctl restart, $service
        $service
    }
    [pscustomobject]@{ ComputerName = [Environment]::MachineName; Cleared = $true; Method = $method }
}

function Connect-VpnProfile {
    <#
    .SYNOPSIS
        Connects a VPN that is already set up on this computer.
    .PARAMETER ProfileName
        Name of the VPN connection. Its saved user name and password are used.
    .PARAMETER WaitSeconds
        How long to wait for the connection, in seconds.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ProfileName,

        [ValidateRange(1, 120)]
        [int]$WaitSeconds = 15
    )

    $status = if ($IsWindows) {
        # Company-wide connections are stored apart from the user's own.
        $known = @(Get-VpnConnection -ErrorAction SilentlyContinue) + @(Get-VpnConnection -AllUserConnection -ErrorAction SilentlyContinue)
        if ($ProfileName -notin $known.Name) { throw "There is no VPN connection named $ProfileName. Found: $($known.Name -join ', ')" }
        $null = Invoke-NativeTool rasdial.exe $ProfileName
        if (@(Invoke-NativeTool rasdial.exe) -contains $ProfileName) { 'Connected' } else { 'Started' }
    }
    elseif ($IsMacOS) {
        $known = @(Invoke-UnixTool scutil '--nc', list | ForEach-Object { if ($_ -match '"([^"]+)"') { $Matches[1] } })
        if ($ProfileName -notin $known) { throw "There is no VPN connection named $ProfileName. Found: $($known -join ', ')" }
        $null = Invoke-UnixTool scutil '--nc', start, $ProfileName
        $deadline = (Get-Date).AddSeconds($WaitSeconds)
        do {
            Start-Sleep -Seconds 1
            $current = @(Invoke-UnixTool scutil '--nc', status, $ProfileName)[0]
        } until ($current -eq 'Connected' -or (Get-Date) -gt $deadline)
        $current
    }
    else {
        $null = Invoke-UnixTool nmcli '--wait', $WaitSeconds, connection, up, id, $ProfileName
        'Connected'
    }
    [pscustomobject]@{ Name = $ProfileName; Status = $status }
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

function Get-HardwareSummary {
    <#
    .SYNOPSIS
        Shows the processor, memory, disk space and operating system of this computer.
    #>
    [CmdletBinding()]
    param()

    $row = [ordered]@{
        ComputerName    = [Environment]::MachineName
        OperatingSystem = [Runtime.InteropServices.RuntimeInformation]::OSDescription
        Architecture    = [string][Runtime.InteropServices.RuntimeInformation]::OSArchitecture
        Processor       = $null
        Cores           = $null
        LogicalCores    = [Environment]::ProcessorCount
        MemoryGB        = $null
        FreeMemoryGB    = $null
    }
    if ($IsWindows) {
        $processors = @(Get-CimInstance -ClassName Win32_Processor -ErrorAction Stop)
        $system = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
        $row.Processor = ($processors.Name | Select-Object -Unique) -join '; '
        $row.Cores = ($processors | Measure-Object NumberOfCores -Sum).Sum
        $row.MemoryGB = [math]::Round($system.TotalVisibleMemorySize / 1MB, 1)
        $row.FreeMemoryGB = [math]::Round($system.FreePhysicalMemory / 1MB, 1)
        $drives = @([IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady -and $_.DriveType -eq 'Fixed' })
        $total = ($drives | Measure-Object TotalSize -Sum).Sum
        $free = ($drives | Measure-Object AvailableFreeSpace -Sum).Sum
    }
    else {
        if ($IsMacOS) {
            $row.Processor = Invoke-UnixTool sysctl '-n', 'machdep.cpu.brand_string'
            $row.Cores = [int](Invoke-UnixTool sysctl '-n', 'hw.physicalcpu')
            $row.MemoryGB = [math]::Round([double](Invoke-UnixTool sysctl '-n', 'hw.memsize') / 1GB, 1)
            $statistics = (Invoke-UnixTool vm_stat) -join "`n"
            $pageSize = if ($statistics -match 'page size of (\d+) bytes') { [double]$Matches[1] } else { 4096 }
            $pages = ([regex]::Matches($statistics, 'Pages (?:free|inactive|speculative):\s*(\d+)') | ForEach-Object { [double]$_.Groups[1].Value } | Measure-Object -Sum).Sum
            $row.FreeMemoryGB = [math]::Round($pages * $pageSize / 1GB, 1)
        }
        else {
            $cpu = @{}
            foreach ($line in Invoke-UnixTool lscpu) { if ($line -match '^\s*([^:]+):\s*(.+)$' -and -not $cpu[$Matches[1]]) { $cpu[$Matches[1]] = $Matches[2] } }
            # Virtual ARM processors often have no model name.
            $row.Processor = $cpu['Model name', 'Vendor ID', 'Architecture'] | Where-Object { $_ -and $_ -ne '-' } | Select-Object -First 1
            $row.Cores = if ($cpu['Core(s) per socket'] -match '^\d+$' -and $cpu['Socket(s)'] -match '^\d+$') { [int]$cpu['Core(s) per socket'] * [int]$cpu['Socket(s)'] } else { [Environment]::ProcessorCount }
            $memory = @{}
            foreach ($line in Get-Content -LiteralPath /proc/meminfo) { if ($line -match '^(\w+):\s*(\d+)') { $memory[$Matches[1]] = [double]$Matches[2] } }
            $row.MemoryGB = [math]::Round($memory.MemTotal / 1MB, 1)
            $row.FreeMemoryGB = [math]::Round($memory.MemAvailable / 1MB, 1)
        }
        # One device can be mounted many times, and the volumes of one macOS disk share its space.
        $devices = @{}
        foreach ($line in Invoke-UnixTool df '-kP') {
            if ($line -notmatch '^(/dev/\S+)\s+(\d+)\s+\d+\s+(\d+)\s' -or $line -like '/dev/loop*') { continue }
            $device = if ($IsMacOS) { $Matches[1] -replace '(?<=disk\d+)s\d.*$' } else { $Matches[1] }
            $devices[$device] = @{ Total = [double]$Matches[2] * 1KB; Free = [double]$Matches[3] * 1KB }
        }
        $total = ($devices.Values.Total | Measure-Object -Sum).Sum
        $free = ($devices.Values.Free | Measure-Object -Sum).Sum
    }
    $row.DiskGB = [math]::Round($total / 1GB, 1)
    $row.FreeDiskGB = [math]::Round($free / 1GB, 1)
    [pscustomobject]$row
}

function Get-DiskLayout {
    <#
    .SYNOPSIS
        Lists the disks in this computer with their type, size and drive letters or mount points.
    #>
    [CmdletBinding()]
    param()

    if ($IsWindows) {
        foreach ($disk in Get-PhysicalDisk -ErrorAction Stop | Sort-Object { [int]$_.DeviceId }) {
            $letters = @(Get-Partition -DiskNumber $disk.DeviceId -ErrorAction SilentlyContinue | Where-Object DriveLetter | ForEach-Object { "$($_.DriveLetter):" })
            [pscustomobject]@{
                Disk        = $disk.DeviceId
                Model       = "$($disk.FriendlyName)".Trim()
                Type        = if ("$($disk.BusType)" -eq 'NVMe') { 'NVMe' } else { "$($disk.MediaType)" }
                SizeGB      = [math]::Round($disk.Size / 1GB, 1)
                Health      = "$($disk.HealthStatus)"
                AccessPaths = $letters -join ', '
            }
        }
        return
    }
    if ($IsLinux) {
        $data = (Invoke-UnixTool lsblk '-J', '-b', '-o', 'NAME,MODEL,TYPE,SIZE,MOUNTPOINT,ROTA,TRAN') -join "`n" | ConvertFrom-Json
        foreach ($disk in $data.blockdevices | Where-Object type -EQ 'disk') {
            $mounts = [Collections.Generic.List[string]]::new()
            $pending = [Collections.Generic.Stack[object]]::new(@($disk))
            while ($pending.Count) {
                $node = $pending.Pop()
                if ($node.mountpoint) { $mounts.Add($node.mountpoint) }
                foreach ($child in $node.children) { $pending.Push($child) }
            }
            [pscustomobject]@{
                Disk        = $disk.name
                Model       = "$($disk.model)".Trim()
                Type        = if ($disk.tran -eq 'nvme') { 'NVMe' } elseif ("$($disk.rota)" -in '0', 'false') { 'SSD' } else { 'HDD' }
                SizeGB      = [math]::Round([double]$disk.size / 1GB, 1)
                Health      = $null
                AccessPaths = ($mounts | Sort-Object -Unique) -join ', '
            }
        }
        return
    }

    $readPlist = { param([string[]]$Arguments) (Invoke-UnixTool diskutil $Arguments) | & /usr/bin/plutil -convert json -o - - | ConvertFrom-Json }
    $volumes = @(foreach ($line in Invoke-UnixTool df '-kP') { if ($line -match '^/dev/(disk\d+)\S*\s+(?:\d+\s+){3}\d+%\s+(.+)$') { [pscustomobject]@{ Disk = $Matches[1]; Path = $Matches[2] } } })
    foreach ($name in (& $readPlist 'list', '-plist', 'physical').WholeDisks) {
        $disk = & $readPlist 'info', '-plist', $name
        # APFS volumes live on a virtual disk that points back to the physical one.
        $own = foreach ($group in $volumes | Group-Object Disk) {
            $stores = (& $readPlist 'info', '-plist', $group.Name).APFSPhysicalStores.APFSPhysicalStore
            if ($group.Name -eq $name -or @($stores | Where-Object { $_ -match "^${name}s" })) { $group.Group.Path }
        }
        [pscustomobject]@{
            Disk        = $name
            Model       = $disk.MediaName
            Type        = if ($disk.BusProtocol -match 'Apple Fabric|PCI') { 'NVMe' } elseif ($disk.SolidState) { 'SSD' } else { 'Unknown' }
            SizeGB      = [math]::Round($disk.TotalSize / 1GB, 1)
            Health      = $disk.SMARTStatus
            AccessPaths = ($own | Sort-Object) -join ', '
        }
    }
}

function Get-UptimeReport {
    <#
    .SYNOPSIS
        Shows how long computers have been running since the last restart.
    .PARAMETER ComputerName
        Computers to check. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    .PARAMETER ThresholdDays
        Mark computers that have been running longer than this many days.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ComputerName = @(''),

        [pscredential]$Credential,

        [ValidateRange(1, 3650)]
        [int]$ThresholdDays = 30
    )

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList $ThresholdDays -ScriptBlock {
        param($Threshold)
        # Windows computers keep the start time. The others only count the time since then.
        $started = if ($env:OS -eq 'Windows_NT') { (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime }
        else { (Get-Date) - [timespan]::FromMilliseconds([Environment]::TickCount64) }
        $days = ((Get-Date) - $started).TotalDays
        [pscustomobject]@{ LastRestart = $started; UptimeDays = [math]::Round($days, 1); RestartAdvised = $days -gt $Threshold }
    }
}

#endregion

#region 2. Tools: Services and processes

function Get-ServiceStatus {
    <#
    .SYNOPSIS
        Lists services and whether they are running.
    .PARAMETER Name
        Service names to show. Wildcards such as sql* work. Leave blank for all.
    .PARAMETER RunningOnly
        Only show running services.
    .PARAMETER ComputerName
        Windows computers to check. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    #>
    [CmdletBinding()]
    param(
        [string[]]$Name = '*',

        [switch]$RunningOnly,

        [string[]]$ComputerName = @(''),

        [pscredential]$Credential
    )

    if ($IsWindows) {
        Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList $Name, ([bool]$RunningOnly) -ScriptBlock {
            param([string[]]$Name, [bool]$RunningOnly)
            # Some protected services refuse to share their details, which is not a problem here.
            Get-Service -Name $Name -ErrorAction SilentlyContinue | Where-Object { -not $RunningOnly -or $_.Status -eq 'Running' } | ForEach-Object {
                [pscustomobject]@{ Name = $_.Name; DisplayName = $_.DisplayName; Status = [string]$_.Status; StartType = [string]$_.StartType }
            }
        }
        return
    }

    $services = if ($IsLinux) {
        foreach ($line in Invoke-UnixTool systemctl list-units, '--type=service', '--all', '--no-legend', '--no-pager', '--plain') {
            if ($line -match '^\s*(\S+)\.service\s+\S+\s+\S+\s+(\S+)\s*(.*)$') { [pscustomobject]@{ Name = $Matches[1]; DisplayName = $Matches[3]; Status = $Matches[2] } }
        }
    }
    else {
        foreach ($line in Invoke-UnixTool launchctl list | Select-Object -Skip 1) {
            $columns = $line -split '\s+', 3
            [pscustomobject]@{ Name = $columns[2]; DisplayName = $null; Status = if ($columns[0] -match '^\d+$') { 'running' } else { 'stopped' } }
        }
    }
    $services | Where-Object {
        $service = $_
        (-not $RunningOnly -or $service.Status -eq 'running') -and @($Name | Where-Object { $service.Name -like $_ }).Count -gt 0
    } | Sort-Object Name
}

function Start-ServiceAndWait {
    <#
    .SYNOPSIS
        Starts Windows services and waits until they are running.
    .PARAMETER Name
        Exact service names, such as Spooler.
    .PARAMETER TimeoutSeconds
        How long to wait for each service, in seconds.
    .PARAMETER ComputerName
        Computers to start them on. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[^*?\[\]]+$', ErrorMessage = 'Enter exact names, without wildcards.')]
        [string[]]$Name,

        [ValidateRange(1, 3600)]
        [int]$TimeoutSeconds = 60,

        [string[]]$ComputerName = @(''),

        [pscredential]$Credential
    )

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList $Name, $TimeoutSeconds -ScriptBlock {
        param([string[]]$Name, [int]$TimeoutSeconds)
        foreach ($service in Get-Service -Name $Name -ErrorAction Stop) {
            if ($service.Status -ne 'Running') {
                Start-Service -InputObject $service -ErrorAction Stop
                $service.WaitForStatus('Running', [timespan]::FromSeconds($TimeoutSeconds))
                $service.Refresh()
            }
            [pscustomobject]@{ Name = $service.Name; DisplayName = $service.DisplayName; Status = [string]$service.Status }
        }
    }
}

function Stop-ServiceAndWait {
    <#
    .SYNOPSIS
        Stops Windows services and waits until they have stopped. Services that Windows cannot do without are refused.
    .PARAMETER Name
        Exact service names, such as Spooler.
    .PARAMETER IncludeDependent
        Also stop the services that depend on these.
    .PARAMETER TimeoutSeconds
        How long to wait for each service, in seconds.
    .PARAMETER ComputerName
        Computers to stop them on. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[^*?\[\]]+$', ErrorMessage = 'Enter exact names, without wildcards.')]
        [string[]]$Name,

        [switch]$IncludeDependent,

        [ValidateRange(1, 3600)]
        [int]$TimeoutSeconds = 60,

        [string[]]$ComputerName = @(''),

        [pscredential]$Credential
    )

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList $Name, ([bool]$IncludeDependent), $TimeoutSeconds -ScriptBlock {
        param([string[]]$Name, [bool]$IncludeDependent, [int]$TimeoutSeconds)
        $protected = 'RpcSs', 'DcomLaunch', 'RpcEptMapper', 'LSM', 'PlugPlay', 'Power', 'SamSs', 'BrokerInfrastructure'
        $services = @(Get-Service -Name $Name -ErrorAction Stop)

        # Check everything that would stop before stopping anything.
        $pending = New-Object -TypeName Collections.Queue -ArgumentList (, $services)
        $seen = @{}
        while ($pending.Count) {
            $service = $pending.Dequeue()
            if ($seen[$service.Name]) { continue }
            $seen[$service.Name] = $true
            if ($service.Name -in $protected) { throw "Windows needs the service $($service.Name), so nothing was stopped." }
            $running = @($service.DependentServices | Where-Object { $_.Status -ne 'Stopped' })
            if ($running -and -not $IncludeDependent) { throw "$($running.Name -join ', ') depends on $($service.Name). Choose to include dependent services, or stop them first. Nothing was stopped." }
            foreach ($dependent in $running) { $pending.Enqueue($dependent) }
        }
        foreach ($service in $services) {
            if ($service.Status -ne 'Stopped') {
                Stop-Service -InputObject $service -Force:$IncludeDependent -ErrorAction Stop
                $service.WaitForStatus('Stopped', [timespan]::FromSeconds($TimeoutSeconds))
                $service.Refresh()
            }
            [pscustomobject]@{ Name = $service.Name; DisplayName = $service.DisplayName; Status = [string]$service.Status }
        }
    }
}

function Get-ServiceAccountUsage {
    <#
    .SYNOPSIS
        Finds the services, scheduled tasks and IIS application pools that run under a user or service account.
    .PARAMETER ComputerName
        Computers to check. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    .PARAMETER Account
        Accounts to find, such as CONTOSO\svc-sql or svc-sql@contoso.com. Leave blank for every account that is not built in.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ComputerName = @(''),

        [pscredential]$Credential,

        [string[]]$Account
    )

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList (, @($Account | Where-Object { $_ })) -ScriptBlock {
        param([string[]]$Wanted)

        $sids = @{}
        function Resolve-AccountSid {
            param([string]$Name)
            if ($Name -match '^S-1-') { return $Name }
            if (-not $sids.ContainsKey($Name)) {
                $fullName = $Name -replace '^\.\\', "$env:COMPUTERNAME\"
                $sids[$Name] = try { (New-Object -TypeName Security.Principal.NTAccount -ArgumentList $fullName).Translate([Security.Principal.SecurityIdentifier]).Value } catch { $null }
            }
            $sids[$Name]
        }

        $uses = @(
            Get-CimInstance -ClassName Win32_Service -ErrorAction Stop | Where-Object { $_.StartName -and $_.StartName -ne 'LocalSystem' } |
                ForEach-Object { [pscustomobject]@{ Type = 'Service'; Name = $_.Name; Account = $_.StartName; State = $_.State; Detail = $_.PathName } }

            Get-ScheduledTask -ErrorAction SilentlyContinue | Where-Object { $_.Principal.UserId } | ForEach-Object {
                [pscustomobject]@{ Type = 'ScheduledTask'; Name = "$($_.TaskPath)$($_.TaskName)"; Account = $_.Principal.UserId; State = [string]$_.State; Detail = (@($_.Actions | ForEach-Object { "$($_.Execute) $($_.Arguments)".Trim() }) -join '; ') }
            }

            $configuration = "$env:SystemRoot\System32\inetsrv\config\applicationHost.config"
            if (Test-Path -LiteralPath $configuration) {
                $xml = New-Object -TypeName Xml.XmlDocument
                $xml.Load($configuration)
                foreach ($pool in $xml.SelectNodes('/configuration/system.applicationHost/applicationPools/add[processModel/@identityType="SpecificUser"]')) {
                    [pscustomobject]@{ Type = 'IISAppPool'; Name = $pool.GetAttribute('name'); Account = $pool.SelectSingleNode('processModel').GetAttribute('userName'); State = $null; Detail = $null }
                }
                foreach ($directory in $xml.SelectNodes('/configuration/system.applicationHost/sites/site/application/virtualDirectory[@userName!=""]')) {
                    $site = $directory.ParentNode.ParentNode.GetAttribute('name')
                    $path = "$($directory.ParentNode.GetAttribute('path').TrimEnd('/'))$($directory.GetAttribute('path'))"
                    [pscustomobject]@{ Type = 'IISDirectory'; Name = "$site$path"; Account = $directory.GetAttribute('userName'); State = $null; Detail = $directory.GetAttribute('physicalPath') }
                }
            }
        )

        $wantedSids = @($Wanted | ForEach-Object { Resolve-AccountSid -Name $_ } | Where-Object { $_ })
        foreach ($use in $uses) {
            $sid = Resolve-AccountSid -Name $use.Account
            # LocalSystem, Local Service, Network Service, built-in groups, and service, application pool and window accounts.
            if ($sid -match '^S-1-5-(?:4|17|18|19|20|11|(?:32|80|82|83|90|96)-.+)$|^S-1-1-0$' -or $use.Account -like 'NT SERVICE\*') { continue }
            if ($Wanted.Count -and $use.Account -notin $Wanted -and $sid -notin $wantedSids) { continue }
            if ($use.Account -match '^S-1-') {
                try { $use.Account = (New-Object -TypeName Security.Principal.SecurityIdentifier -ArgumentList $use.Account).Translate([Security.Principal.NTAccount]).Value }
                catch { Write-Verbose "No account name for $($use.Account)" }
            }
            $use
        }
    }
}

function Get-ProcessUsage {
    <#
    .SYNOPSIS
        Lists running programs with the processor and memory they use.
    .PARAMETER Name
        Program names to show, without .exe. Wildcards work. Leave blank for all.
    .PARAMETER MinimumMemoryMB
        Only show programs that use at least this much memory, in MB.
    .PARAMETER SampleSeconds
        How long to measure processor use, in seconds.
    .PARAMETER SortBy
        Which column to sort by.
    #>
    [CmdletBinding()]
    param(
        [string[]]$Name = '*',

        [ValidateRange(0, 1048576)]
        [double]$MinimumMemoryMB = 20,

        [ValidateRange(0.1, 60)]
        [double]$SampleSeconds = 1,

        [ValidateSet('Memory', 'Processor', 'Name')]
        [string]$SortBy = 'Memory'
    )

    $before = @{}
    $watch = [Diagnostics.Stopwatch]::StartNew()
    foreach ($process in Get-Process -Name $Name -ErrorAction SilentlyContinue) { $before[$process.Id] = $process.TotalProcessorTime }
    if (-not $before.Count) { throw 'No running program has that name.' }
    Start-Sleep -Milliseconds ($SampleSeconds * 1000)
    $elapsed = $watch.Elapsed.TotalSeconds
    $order = switch ($SortBy) { 'Memory' { @{ Expression = 'MemoryMB'; Descending = $true } } 'Processor' { @{ Expression = 'CpuPercent'; Descending = $true } } 'Name' { 'Name' } }
    Get-Process -Name $Name -ErrorAction SilentlyContinue | Where-Object { $before.ContainsKey($_.Id) -and $_.WorkingSet64 -ge $MinimumMemoryMB * 1MB } | ForEach-Object {
        $start = $before[$_.Id]
        [pscustomobject]@{
            Name       = $_.ProcessName
            Id         = $_.Id
            MemoryMB   = [math]::Round($_.WorkingSet64 / 1MB, 1)
            # Windows hides the processor time of protected processes. 100 percent means every core is busy.
            CpuPercent = if ($null -ne $start -and $null -ne $_.TotalProcessorTime) { [math]::Round([math]::Max(0, ($_.TotalProcessorTime - $start).TotalSeconds) / $elapsed / [Environment]::ProcessorCount * 100, 1) }
            Started    = $_.StartTime
            Path       = $_.Path
        }
    } | Sort-Object $order
}

function Stop-RunningProcess {
    <#
    .SYNOPSIS
        Closes running programs by name or number, on this computer or others.
    .PARAMETER Process
        Exact program names without .exe, or process IDs. Every program with that name is closed.
    .PARAMETER ComputerName
        Windows computers to close them on. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[^*?\[\]]+$', ErrorMessage = 'Enter exact names or numbers, without wildcards.')]
        [string[]]$Process,

        [string[]]$ComputerName = @(''),

        [pscredential]$Credential
    )

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList (, $Process) -ScriptBlock {
        param([string[]]$Wanted)
        $found = foreach ($item in $Wanted) {
            if ($item -match '^\d+$') { Get-Process -Id ([int]$item) -ErrorAction Stop }
            else { Get-Process -Name ($item -replace '\.exe$') -ErrorAction Stop }
        }
        foreach ($match in $found | Sort-Object Id -Unique) {
            if ($match.Id -eq $PID) { Write-Warning 'Skipped the toolbox itself.'; continue }
            # Linux and macOS forget the name once the process has ended.
            $name = $match.ProcessName
            Stop-Process -InputObject $match -Force -ErrorAction Stop
            [pscustomobject]@{ Name = $name; Id = $match.Id; Closed = $match.WaitForExit(5000) }
        }
    }
}

#endregion

#region 2. Tools: Monitoring and event logs

function Get-PendingReboot {
    <#
    .SYNOPSIS
        Shows whether Windows computers are waiting for a restart, and why.
    .PARAMETER ComputerName
        Computers to check. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    .PARAMETER IncludeFileRename
        Also count files that are replaced at the next restart. Routine app updates often leave these behind.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ComputerName = @(''),

        [pscredential]$Credential,

        [switch]$IncludeFileRename
    )

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList ([bool]$IncludeFileRename) -ScriptBlock {
        param([bool]$CountFileRename)

        $reasons = [Collections.Generic.List[string]]::new()
        $problems = [Collections.Generic.List[string]]::new()
        $currentVersion = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion'
        $control = 'HKLM:\SYSTEM\CurrentControlSet\Control'

        if (Test-Path -LiteralPath "$currentVersion\Component Based Servicing\RebootPending") { $reasons.Add('Component servicing') }
        if (Test-Path -LiteralPath "$currentVersion\WindowsUpdate\Auto Update\RebootRequired") { $reasons.Add('Windows Update') }

        $activeName = (Get-ItemProperty -LiteralPath "$control\ComputerName\ActiveComputerName" -ErrorAction SilentlyContinue).ComputerName
        $configuredName = (Get-ItemProperty -LiteralPath "$control\ComputerName\ComputerName" -ErrorAction SilentlyContinue).ComputerName
        if ($activeName -ne $configuredName) { $reasons.Add("Computer rename to $configuredName") }

        $netlogon = Get-Item -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\Netlogon' -ErrorAction SilentlyContinue
        if ($netlogon -and @($netlogon.Property | Where-Object { $_ -in 'JoinDomain', 'AvoidSpnSet' }).Count) { $reasons.Add('Domain join') }

        # The value holds source and destination pairs. An empty destination means the file will be deleted.
        $renames = (Get-ItemProperty -LiteralPath "$control\Session Manager" -ErrorAction SilentlyContinue).PendingFileRenameOperations
        $renameCount = [int][Math]::Ceiling(@($renames).Count / 2)
        if ($null -eq $renames) { $renameCount = 0 }
        if ($CountFileRename -and $renameCount) { $reasons.Add('File rename') }

        if (Get-Service -Name CcmExec -ErrorAction SilentlyContinue) {
            try {
                $client = Invoke-CimMethod -Namespace 'root\ccm\ClientSDK' -ClassName CCM_ClientUtilities -MethodName DetermineIfRebootPending -ErrorAction Stop
                if ($client.RebootPending -or $client.IsHardRebootPending) { $reasons.Add('Configuration Manager') }
            }
            catch { $problems.Add("Configuration Manager check failed: $($_.Exception.Message)") }
        }

        $lastBoot = $null
        try { $lastBoot = (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime }
        catch { $problems.Add("Last boot time unavailable: $($_.Exception.Message)") }

        [pscustomobject]@{
            RebootPending      = $reasons.Count -gt 0
            Reason             = $reasons.ToArray()
            PendingFileRenames = $renameCount
            LastBootTime       = $lastBoot
            Error              = $problems -join '; '
        }
    }
}

function Get-StabilityScore {
    <#
    .SYNOPSIS
        Shows the Windows stability score, from 1 (unstable) to 10 (stable).
    #>
    [CmdletBinding()]
    param()

    $metrics = @(Get-CimInstance -ClassName Win32_ReliabilityStabilityMetrics -ErrorAction Stop | Sort-Object TimeGenerated -Descending)
    if (-not $metrics) { throw 'Windows has no stability data yet. It can be turned off by policy, and on Windows Server it is off by default.' }
    $statistics = $metrics | Measure-Object -Property SystemStabilityIndex -Average -Maximum -Minimum
    [pscustomobject]@{
        Current = [math]::Round($metrics[0].SystemStabilityIndex, 1)
        Average = [math]::Round($statistics.Average, 1)
        Lowest  = [math]::Round($statistics.Minimum, 1)
        Highest = [math]::Round($statistics.Maximum, 1)
        From    = $metrics[-1].TimeGenerated
        To      = $metrics[0].TimeGenerated
    }
}

function Get-DiskCheckResult {
    <#
    .SYNOPSIS
        Shows the results of earlier disk checks (CHKDSK) from the event log.
    .PARAMETER Newest
        How many results to show.
    #>
    [CmdletBinding()]
    param(
        [ValidateRange(1, 1000)]
        [int]$Newest = 5
    )

    # Wininit writes the results of checks at startup, and Chkdsk those of checks while Windows is running.
    # Wininit is registered for the System log but writes these to Application, so a hashtable filter rejects it.
    $filter = "*[System[(Provider[@Name='Microsoft-Windows-Wininit' or @Name='Wininit'] and EventID=1001) or Provider[@Name='Chkdsk']]]"
    try {
        Get-WinEvent -LogName Application -FilterXPath $filter -MaxEvents $Newest -ErrorAction Stop |
            Select-Object @{ Name = 'Time'; Expression = { $_.TimeCreated } }, Message
    }
    catch {
        if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw }
        'The event log has no disk check results.'
    }
}

function Get-EventLogSummary {
    <#
    .SYNOPSIS
        Lists the newest errors and warnings in the event logs, with the most frequent first.
    .PARAMETER LogName
        Event logs to read.
    .PARAMETER Hours
        How far back to look, in hours.
    .PARAMETER ErrorsOnly
        Leave out warnings.
    .PARAMETER ComputerName
        Computers to check. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    #>
    [CmdletBinding()]
    param(
        [string[]]$LogName = @('System', 'Application'),

        [ValidateRange(1, 8760)]
        [int]$Hours = 24,

        [switch]$ErrorsOnly,

        [string[]]$ComputerName = @(''),

        [pscredential]$Credential
    )

    $levels = if ($ErrorsOnly) { 1, 2 } else { 1, 2, 3 }
    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList $LogName, $Hours, $levels -ScriptBlock {
        param([string[]]$LogName, [int]$Hours, [int[]]$Level)
        try { $events = @(Get-WinEvent -FilterHashtable @{ LogName = $LogName; Level = $Level; StartTime = (Get-Date).AddHours(-$Hours) } -ErrorAction Stop) }
        catch { if ($_.FullyQualifiedErrorId -like 'NoMatchingEventsFound*') { return } else { throw } }
        $events | Group-Object LogName, ProviderName, Id | Sort-Object Count -Descending | ForEach-Object {
            $newest = $_.Group[0]
            [pscustomobject]@{
                Count    = $_.Count
                Level    = $newest.LevelDisplayName
                Log      = $newest.LogName
                Source   = $newest.ProviderName
                Id       = $newest.Id
                LastSeen = $newest.TimeCreated
                Message  = ("$($newest.Message)" -split '\r?\n')[0]
            }
        }
    }
}

function Export-EventLogFile {
    <#
    .SYNOPSIS
        Saves Windows event logs as .evtx files, from this computer or others.
    .PARAMETER LogName
        Event logs to save, such as Application, System or Security.
    .PARAMETER DestinationPath
        Folder on this computer for the files. It is created if needed.
    .PARAMETER ComputerName
        Computers to read. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$LogName,

        [Parameter(Mandatory)]
        [string]$DestinationPath,

        [string[]]$ComputerName = @(''),

        [pscredential]$Credential
    )

    Invoke-EventLogArchive -LogName $LogName -DestinationPath $DestinationPath -ComputerName $ComputerName -Credential $Credential
}

function Clear-EventLogArchive {
    <#
    .SYNOPSIS
        Saves Windows event logs as .evtx files, checks the files, and then empties the logs.
    .PARAMETER LogName
        Event logs to save and empty, such as Application, System or Security.
    .PARAMETER DestinationPath
        Folder on this computer for the files. It is created if needed.
    .PARAMETER ComputerName
        Computers to clear. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$LogName,

        [Parameter(Mandatory)]
        [string]$DestinationPath,

        [string[]]$ComputerName = @(''),

        [pscredential]$Credential
    )

    Invoke-EventLogArchive -LogName $LogName -DestinationPath $DestinationPath -ComputerName $ComputerName -Credential $Credential -Clear
}

function Invoke-EventLogArchive {
    # Shared by Export-EventLogFile and Clear-EventLogArchive. Not in the menu.
    param([string[]]$LogName, [string]$DestinationPath, [string[]]$ComputerName, [pscredential]$Credential, [switch]$Clear)

    $folder = (New-Item -ItemType Directory -Path (Resolve-FullPath $DestinationPath) -Force -ErrorAction Stop).FullName
    $save = {
        param([string]$Log, [string]$Path, [bool]$Clear)
        if (-not $Path) { $Path = Join-Path ([IO.Path]::GetTempPath()) "$([guid]::NewGuid()).evtx" }
        # Clearing with a backup is one step, so no event is lost between saving and emptying.
        $arguments = if ($Clear) { 'cl', $Log, "/bu:$Path" } else { 'epl', $Log, $Path }
        $output = & "$env:SystemRoot\System32\wevtutil.exe" @arguments 2>&1
        if ($LASTEXITCODE -ne 0) { throw "The log $Log could not be read. $output" }
        [pscustomobject]@{ Path = $Path; Hash = (Get-FileHash -LiteralPath $Path -Algorithm SHA256 -ErrorAction Stop).Hash }
    }
    foreach ($computer in $ComputerName) {
        $isLocal = Test-LocalComputerName $computer
        $label = if ($isLocal) { [Environment]::MachineName } else { $computer }
        $session = $null
        try {
            if (-not $isLocal) {
                $parameters = @{ ComputerName = $computer; ErrorAction = 'Stop' }
                if ($Credential) { $parameters.Credential = $Credential }
                $session = New-PSSession @parameters
            }
            foreach ($log in $LogName) {
                $file = Join-Path $folder ('{0}_{1}_{2:yyyyMMdd-HHmmss}.evtx' -f $label, ($log -replace '[\\/:*?"<>|]', '_'), (Get-Date))
                if ($isLocal) { $null = & $save $log $file ([bool]$Clear) }
                else {
                    $remote = Invoke-Command -Session $session -ScriptBlock $save -ArgumentList $log, '', ([bool]$Clear) -ErrorAction Stop
                    try {
                        Copy-Item -FromSession $session -LiteralPath $remote.Path -Destination $file -ErrorAction Stop
                        if ((Get-FileHash -LiteralPath $file -Algorithm SHA256).Hash -ne $remote.Hash) { throw 'The copy is damaged.' }
                    }
                    catch { throw "The copy failed, but the file is still on $computer at $($remote.Path). $($_.Exception.Message)" }
                    Invoke-Command -Session $session -ScriptBlock { Remove-Item -LiteralPath $args[0] -Force } -ArgumentList $remote.Path
                }
                [pscustomobject]@{ ComputerName = $label; Log = $log; Emptied = [bool]$Clear; SizeMB = [math]::Round((Get-Item -LiteralPath $file).Length / 1MB, 2); File = $file }
            }
        }
        catch { Write-Error "${label}: $($_.Exception.Message)" }
        finally { if ($session) { Remove-PSSession $session } }
    }
}

function Get-DiskSpaceReport {
    <#
    .SYNOPSIS
        Shows the free space on every fixed drive and marks the ones that are nearly full.
    .PARAMETER ComputerName
        Computers to check. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    .PARAMETER WarningPercent
        Mark drives with less free space than this, in percent.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ComputerName = @(''),

        [pscredential]$Credential,

        [ValidateRange(1, 99)]
        [int]$WarningPercent = 10
    )

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList $WarningPercent -ScriptBlock {
        param([int]$WarningPercent)
        foreach ($disk in Get-CimInstance -ClassName Win32_LogicalDisk -Filter 'DriveType = 3 AND Size > 0' -ErrorAction Stop) {
            $percent = [math]::Round($disk.FreeSpace / $disk.Size * 100, 1)
            [pscustomobject]@{
                Drive = $disk.DeviceID; Label = $disk.VolumeName; SizeGB = [math]::Round($disk.Size / 1GB, 1)
                FreeGB = [math]::Round($disk.FreeSpace / 1GB, 1); FreePercent = $percent; Low = $percent -lt $WarningPercent
            }
        }
    }
}

function Send-DiskSpaceAlert {
    <#
    .SYNOPSIS
        Emails a warning if a drive is nearly full. Nothing is sent when every drive has enough space.
    .PARAMETER MonitorComputer
        Computers to check. Leave blank for this computer.
    .PARAMETER WarningPercent
        Send a warning when a drive has less free space than this, in percent.
    .PARAMETER SmtpServer
        Mail server that sends the message.
    .PARAMETER Port
        Port of the mail server. Usually 587, or 25 inside a company network.
    .PARAMETER From
        Address of the sender.
    .PARAMETER To
        Addresses to warn.
    .PARAMETER UseSsl
        Encrypt the connection to the mail server.
    .PARAMETER Credential
        Account for the mail server, if it needs one.
    #>
    [CmdletBinding()]
    param(
        [string[]]$MonitorComputer = @(''),

        [ValidateRange(1, 99)]
        [int]$WarningPercent = 10,

        [Parameter(Mandatory)]
        [string]$SmtpServer,

        [ValidateRange(1, 65535)]
        [int]$Port = 587,

        [Parameter(Mandatory)]
        [mailaddress]$From,

        [Parameter(Mandatory)]
        [mailaddress[]]$To,

        [switch]$UseSsl,

        [pscredential]$Credential
    )

    $low = @(Get-DiskSpaceReport -ComputerName $MonitorComputer -WarningPercent $WarningPercent | Where-Object Low)
    if (-not $low) { return 'Every drive has enough space, so no email was sent.' }
    $body = @($low | ForEach-Object { '{0} {1} has {2:N1} GB free of {3:N1} GB ({4:N1} percent).' -f $_.ComputerName, $_.Drive, $_.FreeGB, $_.SizeGB, $_.FreePercent }) -join "`r`n"
    Send-SmtpMessage -SmtpServer $SmtpServer -Port $Port -From $From -To $To -Subject "Low disk space on $(($low.ComputerName | Select-Object -Unique) -join ', ')" -Body $body -UseSsl:$UseSsl -Credential $Credential
    $low
}

function Send-SmtpMessage {
    <#
    .SYNOPSIS
        Sends an email through a mail server (SMTP). For Microsoft 365, use the Microsoft 365 tool instead.
    .PARAMETER SmtpServer
        Mail server that sends the message.
    .PARAMETER Port
        Port of the mail server. Usually 587, or 25 inside a company network.
    .PARAMETER From
        Address of the sender.
    .PARAMETER To
        Addresses of the recipients.
    .PARAMETER Cc
        Addresses to send a copy to.
    .PARAMETER Subject
        Subject of the message.
    .PARAMETER Body
        Text of the message.
    .PARAMETER AttachmentPath
        Files to attach.
    .PARAMETER BodyAsHtml
        The text is HTML.
    .PARAMETER UseSsl
        Encrypt the connection to the mail server.
    .PARAMETER Credential
        Account for the mail server, if it needs one.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SmtpServer,

        [ValidateRange(1, 65535)]
        [int]$Port = 587,

        [Parameter(Mandatory)]
        [mailaddress]$From,

        [Parameter(Mandatory)]
        [mailaddress[]]$To,

        [mailaddress[]]$Cc,

        [Parameter(Mandatory)]
        [string]$Subject,

        [Parameter(Mandatory)]
        [string]$Body,

        [string[]]$AttachmentPath,

        [switch]$BodyAsHtml,

        [switch]$UseSsl,

        [pscredential]$Credential
    )

    $message = [Net.Mail.MailMessage]::new()
    $client = [Net.Mail.SmtpClient]::new($SmtpServer, $Port)
    try {
        $message.From = $From
        foreach ($address in $To) { $message.To.Add($address) }
        foreach ($address in $Cc) { $message.CC.Add($address) }
        $message.Subject = $Subject
        $message.Body = $Body
        $message.IsBodyHtml = $BodyAsHtml
        foreach ($file in $AttachmentPath) { $message.Attachments.Add([Net.Mail.Attachment]::new((Get-Item -LiteralPath $file -ErrorAction Stop).FullName)) }
        $client.EnableSsl = $UseSsl
        if ($Credential) { $client.Credentials = $Credential.GetNetworkCredential() }
        $client.Send($message)
    }
    catch [Net.Mail.SmtpException] {
        # The outer message only says that sending failed. The cause is in the inner one.
        throw "$($_.Exception.Message) $($_.Exception.InnerException.Message)".Trim()
    }
    finally {
        $message.Dispose()
        $client.Dispose()
    }
}

#endregion

#region 2. Tools: Files and folders

function Get-FileInventory {
    <#
    .SYNOPSIS
        Lists the files in a folder with their size and dates.
    .PARAMETER Path
        Folder to list.
    .PARAMETER Filter
        Only list files whose name matches, such as *.log.
    .PARAMETER ModifiedAfter
        Only list files changed after this date.
    .PARAMETER Recurse
        Include subfolders.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [string]$Filter = '*',

        [Nullable[datetime]]$ModifiedAfter,

        [switch]$Recurse
    )

    $folder = Get-Item -LiteralPath $Path -ErrorAction Stop
    Get-ChildItem -LiteralPath $folder.FullName -File -Filter $Filter -Recurse:$Recurse |
        Where-Object { $null -eq $ModifiedAfter -or $_.LastWriteTime -gt $ModifiedAfter } |
        Sort-Object FullName |
        Select-Object Name, @{ Name = 'SizeKB'; Expression = { [math]::Round($_.Length / 1KB, 1) } }, @{ Name = 'Modified'; Expression = { $_.LastWriteTime } },
        @{ Name = 'Created'; Expression = { $_.CreationTime } }, @{ Name = 'Path'; Expression = { $_.FullName } }
}

function Find-DuplicateFile {
    <#
    .SYNOPSIS
        Finds files with the same content, whatever their names are.
    .PARAMETER Path
        Folder to search, including subfolders.
    .PARAMETER ReferencePath
        Only find copies of this file. Leave blank to find every set of duplicates.
    .PARAMETER MinimumSizeKB
        Skip files smaller than this, in KB.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [string]$ReferencePath,

        [ValidateRange(0, [long]::MaxValue)]
        [double]$MinimumSizeKB = 1
    )

    $folder = Get-Item -LiteralPath $Path -ErrorAction Stop
    $files = @(Get-ChildItem -LiteralPath $folder.FullName -File -Recurse | Where-Object Length -GE ($MinimumSizeKB * 1KB))
    if ($ReferencePath) {
        $reference = Get-Item -LiteralPath $ReferencePath -ErrorAction Stop
        $files = @($reference) + @($files | Where-Object { $_.Length -eq $reference.Length -and $_.FullName -ne $reference.FullName })
    }
    $set = 0
    # Files of different sizes cannot be equal, so only files that share a size need to be read.
    foreach ($sameSize in $files | Group-Object Length | Where-Object Count -GT 1) {
        foreach ($match in $sameSize.Group | Get-FileHash -Algorithm SHA256 | Group-Object Hash | Where-Object Count -GT 1) {
            if ($reference -and $reference.FullName -notin $match.Group.Path) { continue }
            $set++
            foreach ($copy in $match.Group) { [pscustomobject]@{ Set = $set; SizeKB = [math]::Round($sameSize.Group[0].Length / 1KB, 1); Path = $copy.Path; SHA256 = $copy.Hash } }
        }
    }
}

function Compare-CsvFile {
    <#
    .SYNOPSIS
        Compares two CSV files by one column, for example to find computers that are missing from a list.
    .PARAMETER FirstPath
        CSV file whose rows are shown.
    .PARAMETER SecondPath
        CSV file to look them up in.
    .PARAMETER KeyColumn
        Column that identifies a row. Both files must have it.
    .PARAMETER Show
        Which rows of the first file to show: those that are missing from the second file, or those in both.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$FirstPath,

        [Parameter(Mandatory)]
        [string]$SecondPath,

        [Parameter(Mandatory)]
        [string]$KeyColumn,

        [ValidateSet('Missing', 'InBoth')]
        [string]$Show = 'Missing'
    )

    $first = @(Import-Csv -LiteralPath $FirstPath -ErrorAction Stop)
    $second = @(Import-Csv -LiteralPath $SecondPath -ErrorAction Stop)
    foreach ($file in @{ Rows = $first; Path = $FirstPath }, @{ Rows = $second; Path = $SecondPath }) {
        if ($file.Rows -and $KeyColumn -notin $file.Rows[0].PSObject.Properties.Name) {
            throw "$($file.Path) has no column $KeyColumn. Its columns are: $($file.Rows[0].PSObject.Properties.Name -join ', ')."
        }
    }
    $keys = [Collections.Generic.HashSet[string]]::new([string[]]@($second.$KeyColumn | ForEach-Object { "$_" }), [StringComparer]::OrdinalIgnoreCase)
    $first | Where-Object { $keys.Contains("$($_.$KeyColumn)") -eq ($Show -eq 'InBoth') }
}

function Edit-TextInFile {
    <#
    .SYNOPSIS
        Replaces text in a file and keeps a copy of the original next to it.
    .PARAMETER Path
        File to change.
    .PARAMETER Find
        Text to replace.
    .PARAMETER Replacement
        New text. Leave blank to remove the text.
    .PARAMETER UseRegex
        Treat the text to replace as a regular expression.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Find,

        [string]$Replacement = '',

        [switch]$UseRegex
    )

    $file = Get-Item -LiteralPath $Path -ErrorAction Stop
    # Reading with the detected encoding and writing with the same one keeps the file as it was.
    $reader = [IO.StreamReader]::new($file.FullName, [Text.UTF8Encoding]::new($false), $true)
    try { $content = $reader.ReadToEnd(); $encoding = $reader.CurrentEncoding }
    finally { $reader.Dispose() }
    $pattern = if ($UseRegex) { $Find } else { [regex]::Escape($Find) }
    $count = [regex]::Matches($content, $pattern).Count
    if (-not $count) { throw "The text was not found in $($file.FullName), so nothing was changed." }
    $newText = if ($UseRegex) { $Replacement } else { $Replacement.Replace('$', '$$') }

    $backup = '{0}.{1:yyyyMMdd-HHmmss-fff}.bak' -f $file.FullName, (Get-Date)
    if (Test-Path -LiteralPath $backup) { throw "$backup already exists, so nothing was changed. Try again." }
    Copy-Item -LiteralPath $file.FullName -Destination $backup -ErrorAction Stop
    [IO.File]::WriteAllText($file.FullName, [regex]::Replace($content, $pattern, $newText), $encoding)
    [pscustomobject]@{ File = $file.FullName; Replaced = $count; Backup = $backup }
}

function Rename-FileText {
    <#
    .SYNOPSIS
        Replaces part of the name of every file in a folder, such as spaces with underscores.
    .PARAMETER Path
        Folder with the files.
    .PARAMETER Find
        Text to replace. Leave blank for a space.
    .PARAMETER Replacement
        New text. Leave blank to remove the text.
    .PARAMETER Recurse
        Include subfolders.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [string]$Find = ' ',

        [string]$Replacement = '',

        [switch]$Recurse
    )

    $folder = Get-Item -LiteralPath $Path -ErrorAction Stop
    $files = @(Get-ChildItem -LiteralPath $folder.FullName -File -Recurse:$Recurse | Where-Object { $_.Name.Contains($Find) })
    Rename-FileSet -File $files -NewName @($files | ForEach-Object { $_.Name.Replace($Find, $Replacement) })
}

function Rename-FileExtension {
    <#
    .SYNOPSIS
        Changes the extension of every matching file in a folder. The content is not converted.
    .PARAMETER Path
        Folder with the files.
    .PARAMETER FromExtension
        Current extension, such as txt.
    .PARAMETER ToExtension
        New extension, such as log.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [ValidatePattern('^\.?[^.\\/]+$', ErrorMessage = 'Enter one extension, such as txt.')]
        [string]$FromExtension,

        [Parameter(Mandatory)]
        [ValidatePattern('^\.?[^.\\/]+$', ErrorMessage = 'Enter one extension, such as txt.')]
        [string]$ToExtension
    )

    $folder = Get-Item -LiteralPath $Path -ErrorAction Stop
    $files = @(Get-ChildItem -LiteralPath $folder.FullName -File | Where-Object Extension -EQ ".$($FromExtension.TrimStart('.'))")
    Rename-FileSet -File $files -NewName @($files | ForEach-Object { [IO.Path]::ChangeExtension($_.Name, $ToExtension) })
}

function Rename-FileSequence {
    <#
    .SYNOPSIS
        Renames the files in a folder to a name with a number, such as photo_0001.jpg, in order of their current names.
    .PARAMETER Path
        Folder with the files.
    .PARAMETER Prefix
        First part of the new names.
    .PARAMETER Filter
        Only rename files whose name matches, such as *.jpg.
    .PARAMETER StartNumber
        First number.
    .PARAMETER Digits
        Number of digits.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Prefix,

        [string]$Filter = '*',

        [ValidateRange(0, 1000000000)]
        [int]$StartNumber = 1,

        [ValidateRange(1, 12)]
        [int]$Digits = 4
    )

    $folder = Get-Item -LiteralPath $Path -ErrorAction Stop
    $files = @(Get-ChildItem -LiteralPath $folder.FullName -Filter $Filter -File | Sort-Object Name)
    $number = $StartNumber
    $names = @(foreach ($file in $files) { '{0}_{1}{2}' -f $Prefix, $number.ToString("D$Digits"), $file.Extension; $number++ })
    Rename-FileSet -File $files -NewName $names
}

function Rename-FileSet {
    # Shared by the rename tools. Checks every new name before the first rename. Not in the menu.
    param([object[]]$File, [string[]]$NewName)

    if (-not $File) { return 'No file matches, so nothing was renamed.' }
    $moves = @(for ($i = 0; $i -lt $File.Count; $i++) {
            if ($File[$i].Name -cne $NewName[$i]) { [pscustomobject]@{ Source = $File[$i].FullName; Target = Join-Path $File[$i].DirectoryName $NewName[$i]; OldName = $File[$i].Name; NewName = $NewName[$i] } }
        })
    if (-not $moves) { return 'The files already have these names.' }
    $duplicate = $moves | Group-Object Target | Where-Object Count -GT 1 | Select-Object -First 1
    if ($duplicate) { throw "Several files would get the name $($duplicate.Name). Nothing was renamed." }
    foreach ($move in $moves) {
        if (-not [IO.Path]::GetFileNameWithoutExtension($move.NewName) -or $move.NewName.IndexOfAny([IO.Path]::GetInvalidFileNameChars()) -ge 0) { throw "$($move.NewName) is not a valid file name. Nothing was renamed." }
        if ((Test-Path -LiteralPath $move.Target) -and $move.Target -notin $moves.Source) { throw "$($move.Target) already exists. Nothing was renamed." }
    }
    # A file whose name is needed by another file gets a temporary name first.
    foreach ($move in $moves | Where-Object { $_.Source -in $moves.Target }) {
        $move.Source = (Rename-Item -LiteralPath $move.Source -NewName "$([guid]::NewGuid()).tmp" -PassThru -ErrorAction Stop).FullName
    }
    foreach ($move in $moves) {
        Rename-Item -LiteralPath $move.Source -NewName $move.NewName -ErrorAction Stop
        [pscustomobject]@{ OldName = $move.OldName; NewName = $move.NewName; Folder = Split-Path $move.Target }
    }
}

function Set-AdministratorOwnership {
    <#
    .SYNOPSIS
        Makes the Administrators group the owner of a file or folder and gives it full control.
    .PARAMETER Path
        File or folder to take over.
    .PARAMETER Recurse
        Include everything inside the folder.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [switch]$Recurse
    )

    $target = (Get-Item -LiteralPath $Path -Force -ErrorAction Stop).FullName
    # The group has a different name in each display language, but always this identifier.
    $group = ([Security.Principal.SecurityIdentifier]'S-1-5-32-544').Translate([Security.Principal.NTAccount]).Value
    # takeown and icacls can take over items that the current user may not even open. Set-Acl cannot.
    $owner = @('/F', $target, '/A')
    $grant = @($target, '/grant', "${group}:F", '/C', '/Q')
    if (Test-Path -LiteralPath $target -PathType Container) { $grant[2] = "${group}:(OI)(CI)F" }
    if ($Recurse) {
        # icacls replaces the owner recursively without the translated yes or no answer that takeown /R needs.
        $null = Invoke-NativeTool takeown.exe $owner
        $null = Invoke-NativeTool icacls.exe $grant
        $null = Invoke-NativeTool icacls.exe $target, '/setowner', $group, '/T', '/C', '/L', '/Q'
        $output = Invoke-NativeTool icacls.exe ($grant + '/T')
    }
    else {
        $null = Invoke-NativeTool takeown.exe $owner
        $output = Invoke-NativeTool icacls.exe $grant
    }
    [pscustomobject]@{ Path = $target; Owner = (Get-Acl -LiteralPath $target).Owner; Result = ($output | Where-Object { $_ }) -join ' ' }
}

function Remove-TemporaryFile {
    <#
    .SYNOPSIS
        Deletes old files from the temporary folders of this computer. Files in use are skipped.
    .PARAMETER OlderThanDays
        Only delete files that have not changed for this many days.
    .PARAMETER IncludeUpdateCache
        On Windows, also delete downloaded Windows updates.
    #>
    [CmdletBinding()]
    param(
        [ValidateRange(0, 3650)]
        [int]$OlderThanDays = 7,

        [switch]$IncludeUpdateCache
    )

    $folders = if ($IsWindows) {
        $env:TEMP
        "$env:SystemRoot\Temp"
        if ($IncludeUpdateCache) { "$env:SystemRoot\SoftwareDistribution\Download" }
    }
    else { '/tmp', '/var/tmp' }
    $limit = (Get-Date).AddDays(-$OlderThanDays)
    foreach ($folder in $folders | ForEach-Object { (Get-Item -LiteralPath $_ -Force -ErrorAction SilentlyContinue).ResolvedTarget ?? $_ } | Select-Object -Unique) {
        if (-not (Test-Path -LiteralPath $folder)) { continue }
        $deleted = $bytes = $skipped = 0
        $options = [IO.EnumerationOptions]@{ RecurseSubdirectories = $true; IgnoreInaccessible = $true; AttributesToSkip = 'ReparsePoint' }
        foreach ($file in [IO.DirectoryInfo]::new($folder).EnumerateFiles('*', $options)) {
            # Sockets and pipes belong to running programs.
            if ($file.LastWriteTime -gt $limit -or $file.UnixFileMode -eq 0 -or "$($file.Attributes)" -match 'Device') { continue }
            $size = $file.Length
            try { $file.Delete(); $deleted++; $bytes += $size } catch { $skipped++ }
        }
        # Deepest folders first, so that a folder is empty by the time it is reached.
        foreach ($directory in [IO.DirectoryInfo]::new($folder).EnumerateDirectories('*', $options) | Sort-Object { $_.FullName.Length } -Descending) {
            if ($directory.LastWriteTime -gt $limit) { continue }
            try { $directory.Delete() } catch { Write-Verbose "Kept $($directory.FullName)" }
        }
        [pscustomobject]@{ Folder = $folder; DeletedFiles = $deleted; FreedMB = [math]::Round($bytes / 1MB, 1); InUse = $skipped }
    }
}

#endregion

#region 2. Tools: Users and profiles

function Get-SignedInUser {
    <#
    .SYNOPSIS
        Shows who is signed in to Windows computers, at the screen or through Remote Desktop.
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

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ScriptBlock {
        # quser exits with 1 both when nobody is signed in and when it fails.
        $lines = @(& "$env:SystemRoot\System32\quser.exe" 2>$null)
        foreach ($line in $lines | Select-Object -Skip 1) {
            # The session name is empty for disconnected sessions.
            if ($line -match '^[ >](?<User>\S+)\s+(?:(?<Name>\S+)\s+)?(?<Id>\d+)\s+(?<State>\S+)\s+(?<Idle>\S+)\s+(?<Logon>\S.*?)\s*$') {
                [pscustomobject]@{
                    UserName    = $Matches.User
                    SessionName = $Matches.Name
                    SessionId   = [int]$Matches.Id
                    State       = $Matches.State
                    IdleTime    = $Matches.Idle
                    LogonTime   = $Matches.Logon
                }
            }
        }
    }
}

function Get-LocalAccount {
    <#
    .SYNOPSIS
        Lists the local accounts of Windows computers and shows which ones are administrators.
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

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ScriptBlock {
        $administrators = @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction SilentlyContinue | ForEach-Object { [string]$_.SID })
        foreach ($user in Get-LocalUser -ErrorAction Stop) {
            [pscustomobject]@{
                Name            = $user.Name
                Enabled         = $user.Enabled
                Administrator   = [string]$user.SID -in $administrators
                LastSignIn      = $user.LastLogon
                PasswordChanged = $user.PasswordLastSet
                PasswordExpires = $user.PasswordExpires
                Description     = $user.Description
            }
        }
    }
}

function Enable-LocalAccount {
    <#
    .SYNOPSIS
        Turns on a local Windows account and can give it a new password.
    .PARAMETER Name
        Account to turn on.
    .PARAMETER Password
        New password. Leave blank to keep the current one.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [securestring]$Password
    )

    $user = Get-LocalUser -Name $Name -ErrorAction Stop
    # Set the password first, so the account is never on with an old or empty password.
    if ($Password) { Set-LocalUser -InputObject $user -Password $Password -ErrorAction Stop }
    Enable-LocalUser -InputObject $user -ErrorAction Stop
    Get-LocalUser -Name $Name | Select-Object Name, Enabled, @{ Name = 'PasswordChanged'; Expression = { $_.PasswordLastSet } }
}

function Disable-LocalAccount {
    <#
    .SYNOPSIS
        Turns off a local Windows account. Its files are kept.
    .PARAMETER Name
        Account to turn off.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Name
    )

    $user = Get-LocalUser -Name $Name -ErrorAction Stop
    if ([string]$user.SID -eq [string][Security.Principal.WindowsIdentity]::GetCurrent().User) { throw 'This is the account you are using now.' }
    Disable-LocalUser -InputObject $user -ErrorAction Stop
    Get-LocalUser -Name $Name | Select-Object Name, Enabled
}

function Get-UserProfileList {
    <#
    .SYNOPSIS
        Lists the user profiles on Windows computers with their owner and last use.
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

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ScriptBlock {
        foreach ($item in Get-CimInstance -ClassName Win32_UserProfile -Filter 'Special = FALSE' -ErrorAction Stop) {
            $identity = New-Object -TypeName Security.Principal.SecurityIdentifier -ArgumentList $item.SID
            $owner = try { $identity.Translate([Security.Principal.NTAccount]).Value } catch { 'Deleted account' }
            [pscustomobject]@{
                User     = $owner
                Path     = $item.LocalPath
                LastUsed = $item.LastUseTime
                InUse    = $item.Loaded
                SID      = $item.SID
            }
        }
    }
}

function Remove-UserProfile {
    <#
    .SYNOPSIS
        Deletes a user's profile from a Windows computer: the folder with all files in it, and its registry entry. The account itself stays.
    .PARAMETER ComputerName
        Computer with the profile. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computer.
    .PARAMETER SID
        SID of the profile, from the profile list.
    #>
    [CmdletBinding()]
    param(
        [string]$ComputerName,

        [pscredential]$Credential,

        [Parameter(Mandatory)]
        [ValidatePattern('^S-1-(5-21|12-1)-[\d-]+$', ErrorMessage = 'Enter the full SID from the profile list. It starts with S-1-5-21 or S-1-12-1.')]
        [string]$SID
    )

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList $SID -ScriptBlock {
        param([string]$Sid)
        $item = Get-CimInstance -ClassName Win32_UserProfile -Filter "SID = '$Sid'" -ErrorAction Stop
        if (-not $item) { throw "There is no profile with the SID $Sid." }
        if ($item.Special) { throw 'This is a system profile.' }
        if ($item.Loaded) { throw "The profile $($item.LocalPath) is in use. Sign the user out first." }
        Remove-CimInstance -InputObject $item -ErrorAction Stop
        [pscustomobject]@{ Path = $item.LocalPath; SID = $Sid; Deleted = -not (Test-Path -LiteralPath $item.LocalPath) }
    }
}

function Repair-ShellFolder {
    <#
    .SYNOPSIS
        Points the current user's Desktop, Documents and other personal folders back to one location, and saves the old values first.
    .PARAMETER RootPath
        Folder that holds Desktop, Documents and so on. Leave blank for the user's profile folder.
    .PARAMETER BackupPath
        Folder for a copy of the old registry values.
    #>
    [CmdletBinding()]
    param(
        [string]$RootPath,

        [Parameter(Mandatory)]
        [string]$BackupPath
    )

    $root = if ($RootPath) { $RootPath.TrimEnd('\') } else { '%USERPROFILE%' }
    $folder = (New-Item -ItemType Directory -Path (Resolve-FullPath $BackupPath) -Force -ErrorAction Stop).FullName
    $backup = Join-Path $folder ('ShellFolders_{0:yyyyMMdd-HHmmss}.reg' -f (Get-Date))
    $key = 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\User Shell Folders'
    $null = Invoke-NativeTool reg.exe export, $key, $backup, '/y'
    $roaming = 'AppData\Roaming\Microsoft\Windows'
    $folders = [ordered]@{
        AppData = 'AppData\Roaming'; Desktop = 'Desktop'; Favorites = 'Favorites'; 'My Pictures' = 'Pictures'; 'My Music' = 'Music'; 'My Video' = 'Videos'
        Personal = 'Documents'; '{374DE290-123F-4565-9164-39C4925E467B}' = 'Downloads'; NetHood = "$roaming\Network Shortcuts"; PrintHood = "$roaming\Printer Shortcuts"
        Programs = "$roaming\Start Menu\Programs"; Recent = "$roaming\Recent"; SendTo = "$roaming\SendTo"; 'Start Menu' = "$roaming\Start Menu"
        Startup = "$roaming\Start Menu\Programs\Startup"; Templates = "$roaming\Templates"
    }
    # Windows fills in the older Shell Folders key from this one at sign-in.
    foreach ($name in $folders.Keys) {
        $value = "$root\$($folders[$name])"
        $null = New-ItemProperty -LiteralPath "Registry::$key" -Name $name -Value $value -PropertyType ExpandString -Force -ErrorAction Stop
        [pscustomobject]@{ Folder = $folders[$name] -replace '^.*\\'; Location = $value; Backup = $backup }
    }
}

#endregion

#region 2. Tools: System settings

function Get-RegistryValue {
    <#
    .SYNOPSIS
        Shows the values of a Windows registry key, and can check one of them against an expected value.
    .PARAMETER Path
        Registry key, such as HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion.
    .PARAMETER Name
        Value to show. Leave blank for all.
    .PARAMETER ExpectedValue
        Also show whether the value equals this.
    .PARAMETER ComputerName
        Computers to check. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [string]$Name,

        [string]$ExpectedValue,

        [string[]]$ComputerName = @(''),

        [pscredential]$Credential
    )

    $compare = $PSBoundParameters.ContainsKey('ExpectedValue')
    if ($compare -and -not $Name) { throw 'Enter the name of the value to compare.' }
    $key = "Registry::$($Path -replace '^Registry::' -replace '^(Computer|HKEY_LOCAL_MACHINE):?\\(?=HK)' -replace '^(HK\w+):', '$1')"
    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList $key, $Name, $ExpectedValue, $compare -ScriptBlock {
        param([string]$Key, [string]$Name, [string]$Expected, [bool]$Compare)
        $item = Get-Item -LiteralPath $Key -ErrorAction Stop
        $names = @(if ($Name) { $Name } else { $item.GetValueNames() | Sort-Object })
        foreach ($valueName in $names) {
            $exists = $valueName -in $item.GetValueNames()
            if (-not $exists -and -not $Compare) { throw "The key has no value named $valueName." }
            $value = if ($exists) { $item.GetValue($valueName, $null, 'DoNotExpandEnvironmentNames') }
            $text = if ($value -is [byte[]]) { ($value | ForEach-Object { $_.ToString('X2') }) -join ' ' } else { $value -join '; ' }
            $row = [ordered]@{ Name = if ($valueName) { $valueName } else { '(Default)' }; Value = $text; Type = if ($exists) { [string]$item.GetValueKind($valueName) } else { 'Missing' } }
            if ($Compare) { $row.Expected = $Expected; $row.Matches = $exists -and $text -eq $Expected }
            [pscustomobject]$row
        }
    }
}

function Set-ComputerDescription {
    <#
    .SYNOPSIS
        Sets the description that Windows computers show on the network.
    .PARAMETER Description
        New description. Leave blank to remove it.
    .PARAMETER ComputerName
        Computers to change. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    #>
    [CmdletBinding()]
    param(
        [string]$Description = '',

        [string[]]$ComputerName = @(''),

        [pscredential]$Credential
    )

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList $Description -ScriptBlock {
        param([string]$Text)
        Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop | Set-CimInstance -Property @{ Description = $Text } -ErrorAction Stop
        [pscustomobject]@{ Description = (Get-CimInstance -ClassName Win32_OperatingSystem).Description }
    }
}

function Set-ComputerTimeZone {
    <#
    .SYNOPSIS
        Sets the time zone of Windows computers.
    .PARAMETER TimeZoneId
        Windows name of the time zone, such as W. Europe Standard Time or Eastern Standard Time.
    .PARAMETER ComputerName
        Computers to change. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$TimeZoneId,

        [string[]]$ComputerName = @(''),

        [pscredential]$Credential
    )

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList $TimeZoneId -ScriptBlock {
        param([string]$Id)
        # An unknown name raises an error here, before anything changes.
        $zone = [TimeZoneInfo]::FindSystemTimeZoneById($Id)
        & "$env:SystemRoot\System32\tzutil.exe" /s $zone.Id
        if ($LASTEXITCODE -ne 0) { throw "tzutil.exe failed with exit code $LASTEXITCODE." }
        [TimeZoneInfo]::ClearCachedData()
        [pscustomobject]@{ TimeZone = & "$env:SystemRoot\System32\tzutil.exe" /g; LocalTime = Get-Date }
    }
}

function Get-TimeSource {
    <#
    .SYNOPSIS
        Shows where this Windows computer gets its time from and when it last did.
    #>
    [CmdletBinding()]
    param()

    $settings = Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Services\W32Time\Parameters' -ErrorAction Stop
    $service = Get-Service -Name W32Time -ErrorAction Stop
    $status = if ($service.Status -eq 'Running') { try { Invoke-NativeTool w32tm.exe '/query', '/status' } catch { $null } }
    [pscustomobject]@{
        Service  = "$($service.Status)"
        Mode     = switch ($settings.Type) { 'NTP' { 'Fixed servers' } 'NT5DS' { 'Domain' } 'AllSync' { 'Domain and fixed servers' } 'NoSync' { 'Off' } default { $settings.Type } }
        Servers  = ("$($settings.NtpServer)" -split ' ' | ForEach-Object { ($_ -split ',')[0] } | Where-Object { $_ }) -join ', '
        TimeZone = (Get-TimeZone).Id
        Status   = ($status | Where-Object { $_ }) -join [Environment]::NewLine
    }
}

function Set-TimeSource {
    <#
    .SYNOPSIS
        Makes this Windows computer get its time from the servers you choose.
    .PARAMETER TimeServer
        Time servers, such as time.windows.com or pool.ntp.org.
    .PARAMETER Reliable
        Announce this computer as a reliable time source. Only for the domain controller that leads the domain's time.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9.:\-]+$', ErrorMessage = 'Enter server names or IP addresses.')]
        [string[]]$TimeServer,

        [switch]$Reliable
    )

    # The 0x8 flag makes Windows ask as a client, which public time servers expect.
    $servers = ($TimeServer | ForEach-Object { "$_,0x8" }) -join ' '
    if ((Get-Service -Name W32Time).Status -ne 'Running') { Start-Service -Name W32Time -ErrorAction Stop }
    $null = Invoke-NativeTool w32tm.exe '/config', "/manualpeerlist:$servers", '/syncfromflags:manual', "/reliable:$(if ($Reliable) { 'yes' } else { 'no' })", '/update'
    Restart-Service -Name W32Time -ErrorAction Stop
    try { $null = Invoke-NativeTool w32tm.exe '/resync' }
    catch { Write-Warning "The servers are saved, but the first update did not work yet. $($_.Exception.Message)" }
    Get-TimeSource
}

function Set-HibernationState {
    <#
    .SYNOPSIS
        Turns hibernation on or off. Turning it off also deletes the large file hiberfil.sys.
    .PARAMETER State
        On or Off.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('On', 'Off')]
        [string]$State
    )

    $null = Invoke-NativeTool powercfg.exe '/hibernate', $State.ToLowerInvariant()
    [pscustomobject]@{ Hibernation = $State }
}

function Expand-DiskPartition {
    <#
    .SYNOPSIS
        Makes a Windows drive use the free space directly after it, for example after a virtual disk was enlarged.
    .PARAMETER DriveLetter
        Letter of the drive.
    #>
    [CmdletBinding()]
    param(
        [ValidatePattern('^[A-Za-z]:?$', ErrorMessage = 'Enter one drive letter, such as C.')]
        [string]$DriveLetter = 'C'
    )

    $letter = $DriveLetter.TrimEnd(':')
    $partition = Get-Partition -DriveLetter $letter -ErrorAction Stop
    # Windows only sees the new size of an enlarged disk after it looks again.
    Update-Disk -Number $partition.DiskNumber -ErrorAction Stop
    $maximum = (Get-PartitionSupportedSize -DriveLetter $letter -ErrorAction Stop).SizeMax
    # Windows rounds sizes, so a difference below 1 MB is no usable space.
    if ($maximum - $partition.Size -lt 1MB) { throw "Drive ${letter}: already uses all the space it can. Free space elsewhere on the disk, such as behind a recovery partition, does not count." }
    Resize-Partition -DriveLetter $letter -Size $maximum -ErrorAction Stop
    [pscustomobject]@{ Drive = "${letter}:"; OldSizeGB = [math]::Round($partition.Size / 1GB, 1); NewSizeGB = [math]::Round((Get-Partition -DriveLetter $letter).Size / 1GB, 1) }
}

function Get-StoreApp {
    <#
    .SYNOPSIS
        Lists the Microsoft Store apps installed for any user of this computer.
    .PARAMETER Name
        Apps to show, such as *Xbox*. Leave blank for all.
    #>
    [CmdletBinding()]
    param([string]$Name = '*')

    Get-AppxPackage -AllUsers -Name $Name -ErrorAction Stop | Where-Object { -not $_.IsFramework } | Sort-Object Name |
        Select-Object Name, Version, @{ Name = 'Publisher'; Expression = { $_.Publisher -replace '^CN=([^,]+).*$', '$1' } }, @{ Name = 'Removable'; Expression = { -not $_.NonRemovable } }
}

function Remove-StoreApp {
    <#
    .SYNOPSIS
        Removes a Microsoft Store app for everyone, or only for users who are not administrators.
    .PARAMETER Name
        Exact name of the app from the app list, such as Microsoft.XboxGamingOverlay.
    .PARAMETER RemoveFor
        Who loses the app.
    .PARAMETER IncludeNewUsers
        Also stop Windows from installing the app for new users.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9.\-]+$', ErrorMessage = 'Enter the exact name from the app list, without wildcards.')]
        [string]$Name,

        [ValidateSet('Everyone', 'NonAdministrators')]
        [string]$RemoveFor = 'Everyone',

        [switch]$IncludeNewUsers
    )

    $packages = @(Get-AppxPackage -AllUsers -Name $Name -ErrorAction Stop)
    if (-not $packages -and -not $IncludeNewUsers) { throw "No app is named $Name." }
    if ($RemoveFor -eq 'Everyone') {
        foreach ($package in $packages) {
            Remove-AppxPackage -Package $package.PackageFullName -AllUsers -ErrorAction Stop
            [pscustomobject]@{ App = $package.PackageFullName; RemovedFor = 'Everyone' }
        }
    }
    else {
        $administrators = @(Get-LocalGroupMember -SID 'S-1-5-32-544' -ErrorAction Stop | ForEach-Object { [string]$_.SID })
        foreach ($user in Get-LocalUser | Where-Object { $_.Enabled -and [string]$_.SID -notin $administrators }) {
            foreach ($package in Get-AppxPackage -User $user.SID -Name $Name -ErrorAction SilentlyContinue) {
                Remove-AppxPackage -Package $package.PackageFullName -User $user.SID -ErrorAction Stop
                [pscustomobject]@{ App = $package.PackageFullName; RemovedFor = $user.Name }
            }
        }
    }
    if ($IncludeNewUsers) {
        Import-DismModule
        foreach ($package in Get-AppxProvisionedPackage -Online -ErrorAction Stop | Where-Object DisplayName -EQ $Name) {
            $null = Remove-AppxProvisionedPackage -Online -PackageName $package.PackageName -ErrorAction Stop
            [pscustomobject]@{ App = $package.PackageName; RemovedFor = 'New users' }
        }
    }
}

function Get-WindowsComponent {
    <#
    .SYNOPSIS
        Lists the optional features of Windows, or the roles and features of Windows Server, and whether they are on.
    .PARAMETER Name
        Features to show, such as *Hyper-V*. Leave blank for all.
    .PARAMETER InstalledOnly
        Only show features that are on.
    #>
    [CmdletBinding()]
    param(
        [string]$Name = '*',

        [switch]$InstalledOnly
    )

    $features = if (Get-Module -ListAvailable -Name ServerManager) {
        Get-WindowsFeature -Name $Name -ErrorAction Stop | Select-Object Name, @{ Name = 'State'; Expression = { "$($_.InstallState)" } }, DisplayName
    }
    else {
        Import-DismModule
        Get-WindowsOptionalFeature -Online -ErrorAction Stop | Where-Object FeatureName -Like $Name | Sort-Object FeatureName |
            Select-Object @{ Name = 'Name'; Expression = { $_.FeatureName } }, @{ Name = 'State'; Expression = { "$($_.State)" } }
    }
    $features | Where-Object { -not $InstalledOnly -or $_.State -in 'Installed', 'Enabled' }
}

function Add-WindowsComponent {
    <#
    .SYNOPSIS
        Turns on Windows features, or installs roles and features on Windows Server. Windows is not restarted.
    .PARAMETER Name
        Exact names from the feature list, such as Microsoft-Hyper-V-All on Windows 11 or Hyper-V on Windows Server.
    .PARAMETER IncludeSubFeature
        On Windows Server, also install everything below the feature.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[^*?]+$', ErrorMessage = 'Enter exact names, without wildcards.')]
        [string[]]$Name,

        [switch]$IncludeSubFeature
    )

    if (Get-Module -ListAvailable -Name ServerManager) {
        $result = Install-WindowsFeature -Name $Name -IncludeManagementTools -IncludeAllSubFeature:$IncludeSubFeature -ErrorAction Stop
        return [pscustomobject]@{ Feature = $Name -join ', '; Success = $result.Success; RestartNeeded = "$($result.RestartNeeded)" }
    }
    Import-DismModule
    foreach ($feature in $Name) {
        $result = Enable-WindowsOptionalFeature -Online -FeatureName $feature -All -NoRestart -WarningAction SilentlyContinue -ErrorAction Stop
        [pscustomobject]@{ Feature = $feature; Success = $true; RestartNeeded = "$($result.RestartNeeded)" }
    }
}

function Remove-WindowsComponent {
    <#
    .SYNOPSIS
        Turns off Windows features, or removes roles and features from Windows Server. Windows is not restarted.
    .PARAMETER Name
        Exact names from the feature list.
    .PARAMETER RemoveFiles
        Also delete the installation files, so that turning the feature on again needs a download.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[^*?]+$', ErrorMessage = 'Enter exact names, without wildcards.')]
        [string[]]$Name,

        [switch]$RemoveFiles
    )

    if (Get-Module -ListAvailable -Name ServerManager) {
        $result = Uninstall-WindowsFeature -Name $Name -Remove:$RemoveFiles -ErrorAction Stop
        return [pscustomobject]@{ Feature = $Name -join ', '; Success = $result.Success; RestartNeeded = "$($result.RestartNeeded)" }
    }
    Import-DismModule
    foreach ($feature in $Name) {
        $result = Disable-WindowsOptionalFeature -Online -FeatureName $feature -Remove:$RemoveFiles -NoRestart -WarningAction SilentlyContinue -ErrorAction Stop
        [pscustomobject]@{ Feature = $feature; Success = $true; RestartNeeded = "$($result.RestartNeeded)" }
    }
}

function Add-ServerManagementTool {
    <#
    .SYNOPSIS
        Installs Microsoft's remote server administration tools (RSAT), which the Active Directory, DNS and DHCP tools need.
    .PARAMETER Tool
        Tools to install.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('ActiveDirectory', 'GroupPolicy', 'DNS', 'DHCP', 'Certificates', 'BitLocker', 'FailoverCluster', 'FileServices', 'RemoteDesktop', 'ServerManager', 'WSUS')]
        [string[]]$Tool
    )

    # Windows Server has these as features. Windows 11 has them as capabilities, and newer builds as optional features.
    $names = @{
        ActiveDirectory = 'Rsat.ActiveDirectory.DS-LDS.Tools', 'RSAT-AD-Tools', 'ActiveDirectory-DS-LDS-Tools'
        GroupPolicy     = 'Rsat.GroupPolicy.Management.Tools', 'GPMC', 'GroupPolicy-Management-Tools'
        DNS             = 'Rsat.Dns.Tools', 'RSAT-DNS-Server', 'DNSServer-Tools'
        DHCP            = 'Rsat.DHCP.Tools', 'RSAT-DHCP', 'DHCPServer-Tools'
        Certificates    = 'Rsat.CertificateServices.Tools', 'RSAT-ADCS', 'CertificateServices-Tools'
        BitLocker       = 'Rsat.BitLocker.Recovery.Tools', 'RSAT-Feature-Tools-BitLocker'
        FailoverCluster = 'Rsat.FailoverCluster.Management.Tools', 'RSAT-Clustering'
        FileServices    = 'Rsat.FileServices.Tools', 'RSAT-File-Services'
        RemoteDesktop   = 'Rsat.RemoteDesktop.Services.Tools', 'RSAT-RDS-Tools'
        ServerManager   = 'Rsat.ServerManager.Tools', $null, 'ServerManager-Tools'
        WSUS            = 'Rsat.WSUS.Tools', 'UpdateServices-RSAT'
    }
    if (Get-Module -ListAvailable -Name ServerManager) {
        foreach ($item in $Tool) {
            $feature = $names[$item][1]
            if ($feature) { $null = Install-WindowsFeature -Name $feature -IncludeAllSubFeature -ErrorAction Stop }
            [pscustomobject]@{ Tool = $item; State = 'Installed' }
        }
        return
    }
    Import-DismModule
    $capabilities = @(Get-WindowsCapability -Online -ErrorAction Stop | Where-Object Name -Like 'Rsat.*')
    $features = @(Get-WindowsOptionalFeature -Online -ErrorAction Stop)
    foreach ($item in $Tool) {
        $capability = $capabilities | Where-Object Name -Like "$($names[$item][0])*" | Select-Object -First 1
        $feature = $features | Where-Object { $names[$item][2] -and $_.FeatureName -eq $names[$item][2] }
        if ($capability) {
            if ("$($capability.State)" -ne 'Installed') { $null = Add-WindowsCapability -Online -Name $capability.Name -ErrorAction Stop }
            [pscustomobject]@{ Tool = $item; State = "$((Get-WindowsCapability -Online -Name $capability.Name).State)" }
        }
        elseif ($feature) {
            if ("$($feature.State)" -ne 'Enabled') { $null = Enable-WindowsOptionalFeature -Online -FeatureName $feature.FeatureName -All -NoRestart -ErrorAction Stop }
            [pscustomobject]@{ Tool = $item; State = 'Installed' }
        }
        else { Write-Error "This Windows does not offer the tools for $item. They need Windows Pro, Enterprise or Education." }
    }
}

function Test-WmiRepository {
    <#
    .SYNOPSIS
        Checks the Windows Management Instrumentation (WMI) database, which many management tools depend on.
    #>
    [CmdletBinding()]
    param()

    # A damaged database gives a nonzero exit code, which is a result here and not a failure.
    $output = & "$env:SystemRoot\System32\wbem\winmgmt.exe" /verifyrepository 2>&1
    [pscustomobject]@{ Healthy = $LASTEXITCODE -eq 0; Message = ($output -join ' ').Trim() }
}

function Repair-WmiRepository {
    <#
    .SYNOPSIS
        Repairs a damaged Windows Management Instrumentation (WMI) database.
    .PARAMETER Method
        Salvage keeps the data that can be read. Reset returns it to the state after Windows was installed and is the last resort.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('Salvage', 'Reset')]
        [string]$Method = 'Salvage'
    )

    $null = Invoke-NativeTool wbem\winmgmt.exe "/$($Method.ToLowerInvariant())repository"
    Test-WmiRepository
}

function Restart-ToStartupOption {
    <#
    .SYNOPSIS
        Restarts this computer into the Windows startup options, for safe mode, recovery or the firmware settings.
    .PARAMETER DelaySeconds
        Time before the restart, in seconds.
    #>
    [CmdletBinding()]
    param(
        [ValidateRange(0, 3600)]
        [int]$DelaySeconds = 10
    )

    & "$env:SystemRoot\System32\shutdown.exe" /r /o /t $DelaySeconds
    if ($LASTEXITCODE -eq 87) { throw 'Windows only accepts this from someone signed in at the desktop, not over SSH or PowerShell remoting.' }
    if ($LASTEXITCODE -ne 0) { throw "shutdown.exe failed with exit code $LASTEXITCODE." }
    "This computer restarts in $DelaySeconds seconds. To cancel, run: shutdown /a"
}

function Restart-LongRunningComputer {
    <#
    .SYNOPSIS
        Restarts this computer, but only if it has been running for longer than you allow.
    .PARAMETER ThresholdDays
        Restart if it has been running longer than this many days.
    .PARAMETER DelayMinutes
        Time before the restart, in minutes, so that people can save their work.
    #>
    [CmdletBinding()]
    param(
        [ValidateRange(1, 3650)]
        [int]$ThresholdDays = 30,

        [ValidateRange(1, 1440)]
        [int]$DelayMinutes = 5
    )

    $uptime = Get-UptimeReport -ThresholdDays $ThresholdDays -ErrorAction Stop
    if ($uptime.RestartAdvised) {
        $message = "This computer has been running for more than $ThresholdDays days and restarts in $DelayMinutes minutes."
        if ($IsWindows) { $null = Invoke-NativeTool shutdown.exe '/r', '/t', "$($DelayMinutes * 60)", '/c', $message }
        elseif ($IsLinux) { $null = Invoke-UnixTool shutdown '-r', "+$DelayMinutes", $message }
        else {
            # On macOS, shutdown stays in the foreground until the restart.
            $null = Start-Process -FilePath /sbin/shutdown -ArgumentList '-r', "+$DelayMinutes" -RedirectStandardOutput /dev/null -PassThru
        }
    }
    [pscustomobject]@{ UptimeDays = $uptime.UptimeDays; LastRestart = $uptime.LastRestart; RestartPlanned = if ($uptime.RestartAdvised) { (Get-Date).AddMinutes($DelayMinutes) } else { 'No' } }
}

function Restart-RemoteComputer {
    <#
    .SYNOPSIS
        Restarts Windows computers over the network and can wait until they are back.
    .PARAMETER ComputerName
        Computers to restart. Enter @ and a file name to read them from a list, such as @C:\pcs.txt.
    .PARAMETER Credential
        Account to use on the computers.
    .PARAMETER DelaySeconds
        Warning time for people who are signed in, in seconds.
    .PARAMETER Wait
        Wait until the computers are back.
    .PARAMETER TimeoutMinutes
        Longest time to wait, in minutes.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$ComputerName,

        [pscredential]$Credential,

        [ValidateRange(5, 3600)]
        [int]$DelaySeconds = 60,

        [switch]$Wait,

        [ValidateRange(1, 240)]
        [int]$TimeoutMinutes = 15
    )

    $targets = @($ComputerName | Sort-Object -Unique)
    if ($targets | Where-Object { Test-LocalComputerName $_ }) { throw 'This computer is in the list. Remove it, so that the others can be followed.' }
    $getStart = { [pscustomobject]@{ Started = (Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop).LastBootUpTime.ToUniversalTime() } }
    $rows = foreach ($computer in $targets) {
        $row = [pscustomobject]@{ ComputerName = $computer; Status = 'Restarting'; Started = $null; Error = $null }
        try {
            $row.Started = (Invoke-OnComputer -ComputerName $computer -Credential $Credential -ScriptBlock $getStart -ErrorAction Stop).Started
            Invoke-OnComputer -ComputerName $computer -Credential $Credential -ArgumentList $DelaySeconds -ErrorAction Stop -ScriptBlock {
                param([int]$Delay)
                & "$env:SystemRoot\System32\shutdown.exe" /r /f /t $Delay
                if ($LASTEXITCODE -ne 0) { throw "shutdown.exe failed with exit code $LASTEXITCODE." }
            }
        }
        catch { $row.Status = 'Failed'; $row.Error = $_.Exception.Message }
        $row
    }
    if ($Wait) {
        $deadline = (Get-Date).AddSeconds($DelaySeconds).AddMinutes($TimeoutMinutes)
        while ($waiting = @($rows | Where-Object Status -EQ 'Restarting')) {
            if ((Get-Date) -gt $deadline) { foreach ($row in $waiting) { $row.Status = 'Not back yet' }; break }
            Write-Progress -Activity 'Waiting for computers to restart' -Status ($waiting.ComputerName -join ', ')
            Start-Sleep -Seconds 5
            foreach ($row in $waiting) {
                # Ask only computers that answer, because a connection attempt to one that is off takes long.
                $client = [Net.Sockets.TcpClient]::new()
                try { $answers = $client.ConnectAsync($row.ComputerName, 5985).Wait(1000) } catch { $answers = $false } finally { $client.Dispose() }
                if (-not $answers) { continue }
                $current = Invoke-OnComputer -ComputerName $row.ComputerName -Credential $Credential -ScriptBlock $getStart -ErrorAction SilentlyContinue
                if ($current.Started -gt $row.Started) { $row.Status = 'Back'; $row.Started = $current.Started }
            }
        }
        Write-Progress -Activity 'Waiting for computers to restart' -Completed
    }
    $rows | Select-Object ComputerName, Status, @{ Name = 'LastRestart'; Expression = { if ($_.Status -eq 'Back') { $_.Started.ToLocalTime() } } }, Error
}

#endregion

#region 2. Tools: Windows Update

function Get-InstalledUpdate {
    <#
    .SYNOPSIS
        Lists the Windows updates installed on computers, or checks for specific ones.
    .PARAMETER Id
        Updates to look for, such as KB5034441. Leave blank for all.
    .PARAMETER ComputerName
        Computers to check. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    #>
    [CmdletBinding()]
    param(
        [ValidatePattern('^(KB)?\d{5,8}$', ErrorMessage = 'Enter KB numbers, such as KB5034441.')]
        [string[]]$Id,

        [string[]]$ComputerName = @(''),

        [pscredential]$Credential
    )

    $wanted = @($Id | Where-Object { $_ } | ForEach-Object { "KB$($_ -replace '^KB')" })
    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList (, $wanted) -ScriptBlock {
        param([string[]]$Wanted)
        $updates = @(Get-HotFix -ErrorAction Stop | Sort-Object InstalledOn -Descending)
        foreach ($update in $updates | Where-Object { -not $Wanted -or $_.HotFixID -in $Wanted }) {
            [pscustomobject]@{ Update = $update.HotFixID; Status = 'Installed'; InstalledOn = $update.InstalledOn; Type = $update.Description; InstalledBy = $update.InstalledBy }
        }
        # A later cumulative update replaces the earlier ones, so missing does not always mean unprotected.
        foreach ($missing in $Wanted | Where-Object { $_ -and $_ -notin $updates.HotFixID }) {
            [pscustomobject]@{ Update = $missing; Status = 'Not listed'; InstalledOn = $null; Type = $null; InstalledBy = $null }
        }
    }
}

function New-UpdateSearch {
    # Asks the Windows Update service for updates that are not installed yet. Not in the menu.
    param([switch]$IncludeMicrosoftProduct)

    $session = New-Object -ComObject Microsoft.Update.Session
    $session.ClientApplicationID = 'AdminToolbox'
    $searcher = $session.CreateUpdateSearcher()
    if ($IncludeMicrosoftProduct) {
        # The fixed ID of the Microsoft Update service, which adds Office and other products.
        $service = '7971f918-a847-4430-9279-4a52d1efe18d'
        $null = (New-Object -ComObject Microsoft.Update.ServiceManager).AddService2($service, 7, '')
        $searcher.ServerSelection = 3
        $searcher.ServiceID = $service
    }
    [pscustomobject]@{ Session = $session; Updates = $searcher.Search('IsInstalled=0 and IsHidden=0').Updates }
}

function Get-AvailableUpdate {
    <#
    .SYNOPSIS
        Asks Windows Update which updates this computer still needs.
    .PARAMETER IncludeMicrosoftProduct
        Also look for updates for Office and other Microsoft products. Windows keeps this setting afterwards.
    #>
    [CmdletBinding()]
    param([switch]$IncludeMicrosoftProduct)

    $search = New-UpdateSearch -IncludeMicrosoftProduct:$IncludeMicrosoftProduct
    if (-not $search.Updates.Count) { return 'This computer has every update that Windows Update offers.' }
    foreach ($update in $search.Updates) {
        [pscustomobject]@{
            Title      = $update.Title
            KB         = @($update.KBArticleIDs | ForEach-Object { "KB$_" }) -join ', '
            Severity   = $update.MsrcSeverity
            Downloaded = $update.IsDownloaded
            Optional   = $update.BrowseOnly
        }
    }
}

function Install-AvailableUpdate {
    <#
    .SYNOPSIS
        Downloads and installs the updates that Windows Update offers. Windows is not restarted.
    .PARAMETER KB
        Only install these updates, such as KB5034441. Leave blank for all.
    .PARAMETER IncludeOptional
        Also install optional updates, such as drivers and previews.
    .PARAMETER IncludeMicrosoftProduct
        Also install updates for Office and other Microsoft products. Windows keeps this setting afterwards.
    #>
    [CmdletBinding()]
    param(
        [ValidatePattern('^(KB)?\d{5,8}$', ErrorMessage = 'Enter KB numbers, such as KB5034441.')]
        [string[]]$KB,

        [switch]$IncludeOptional,

        [switch]$IncludeMicrosoftProduct
    )

    $wanted = @($KB | Where-Object { $_ } | ForEach-Object { $_ -replace '^KB' })
    $search = New-UpdateSearch -IncludeMicrosoftProduct:$IncludeMicrosoftProduct
    $selected = New-Object -ComObject Microsoft.Update.UpdateColl
    foreach ($update in $search.Updates) {
        if ($wanted) { if (-not @($update.KBArticleIDs | Where-Object { $_ -in $wanted })) { continue } }
        elseif ($update.BrowseOnly -and -not $IncludeOptional) { continue }
        # Updates that ask questions cannot be installed without a window.
        if ($update.InstallationBehavior.CanRequestUserInput) { Write-Warning "Skipped because it needs answers during installation: $($update.Title)"; continue }
        if (-not $update.EulaAccepted) { $update.AcceptEula() }
        $null = $selected.Add($update)
    }
    if (-not $selected.Count) { return 'There is nothing to install.' }

    try { $downloader = $search.Session.CreateUpdateDownloader() }
    catch {
        if ($_.Exception.GetBaseException().HResult -ne -2147024891) { throw }
        throw 'Windows does not install updates from a remote session, such as SSH or PowerShell remoting. Run this at the computer or over Remote Desktop.'
    }
    $downloader.Updates = $selected
    Write-Progress -Activity 'Windows Update' -Status "Downloading $($selected.Count) updates"
    $null = $downloader.Download()
    $installer = $search.Session.CreateUpdateInstaller()
    $installer.Updates = $selected
    Write-Progress -Activity 'Windows Update' -Status "Installing $($selected.Count) updates"
    $result = $installer.Install()
    Write-Progress -Activity 'Windows Update' -Completed
    for ($i = 0; $i -lt $selected.Count; $i++) {
        $one = $result.GetUpdateResult($i)
        [pscustomobject]@{
            Title         = $selected.Item($i).Title
            Result        = switch ($one.ResultCode) { 2 { 'Installed' } 3 { 'Installed with errors' } 4 { 'Failed' } 5 { 'Canceled' } default { 'Not finished' } }
            ErrorCode     = if ($one.HResult) { '0x{0:X8}' -f $one.HResult }
            RestartNeeded = $one.RebootRequired
        }
    }
}

function Set-AutomaticUpdate {
    <#
    .SYNOPSIS
        Turns automatic Windows updates on or off with the local policy.
    .PARAMETER State
        On or Off.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('On', 'Off')]
        [string]$State
    )

    $subkey = 'SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU'
    $path = "HKLM:\$subkey"
    if ($State -eq 'Off') {
        # CreateSubKey keeps the values of a key that already exists. New-Item -Force would delete them.
        [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey($subkey).Dispose()
        Set-ItemProperty -LiteralPath $path -Name NoAutoUpdate -Value 1 -Type DWord -ErrorAction Stop
    }
    else {
        if (Test-Path -LiteralPath $path) { Remove-ItemProperty -LiteralPath $path -Name NoAutoUpdate -ErrorAction SilentlyContinue }
        foreach ($name in 'wuauserv', 'BITS') {
            if ((Get-Service -Name $name -ErrorAction SilentlyContinue).StartType -eq 'Disabled') { Set-Service -Name $name -StartupType Manual -ErrorAction Stop }
        }
    }
    $current = (Get-ItemProperty -LiteralPath $path -ErrorAction SilentlyContinue).NoAutoUpdate
    [pscustomobject]@{ AutomaticUpdates = if ($current -eq 1) { 'Off' } else { 'On' }; WindowsUpdateService = "$((Get-Service -Name wuauserv).StartType)" }
}

function Reset-WindowsUpdateCache {
    <#
    .SYNOPSIS
        Fixes stuck Windows updates by starting with new update folders. The old folders are kept as a backup.
    .PARAMETER ClearDownloadQueue
        Also cancel all background downloads (BITS), including those of other programs.
    .PARAMETER ResetNetwork
        Also reset the Windows network settings (Winsock) and the system proxy. This needs a restart.
    .PARAMETER ResetWsusIdentity
        Also give this computer a new identity on the company's update server (WSUS), for computers that were cloned.
    #>
    [CmdletBinding()]
    param(
        [switch]$ClearDownloadQueue,

        [switch]$ResetNetwork,

        [switch]$ResetWsusIdentity
    )

    $services = @(Get-Service -Name BITS, wuauserv, cryptSvc -ErrorAction Stop)
    $running = @($services | Where-Object Status -EQ 'Running' | ForEach-Object Name)
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    if ($ClearDownloadQueue) { Get-BitsTransfer -AllUsers -ErrorAction Stop | Remove-BitsTransfer }
    $backups = @()
    try {
        foreach ($folder in "$env:SystemRoot\SoftwareDistribution", "$env:SystemRoot\System32\catroot2") {
            if (-not (Test-Path -LiteralPath $folder)) { continue }
            # Windows starts these services again on demand, so stop them right before each move and retry.
            # Directory.Move renames the folder or fails. Move-Item can leave it half copied.
            for ($attempt = 1; ; $attempt++) {
                try {
                    Stop-Service -Name $services.Name -Force -WarningAction SilentlyContinue -ErrorAction Stop
                    [IO.Directory]::Move($folder, "$folder.$stamp.bak")
                    break
                }
                catch {
                    if ($attempt -ge 10) { throw "$folder could not be replaced, so stop here and try again after a restart. $($_.Exception.Message)" }
                    Start-Sleep -Milliseconds 500
                }
            }
            $backups += "$folder.$stamp.bak"
        }
        if ($ResetWsusIdentity) {
            foreach ($name in 'AccountDomainSid', 'PingID', 'SusClientId', 'SusClientIdValidation') {
                Remove-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate' -Name $name -ErrorAction SilentlyContinue
            }
        }
        if ($ResetNetwork) {
            $null = Invoke-NativeTool netsh.exe 'winsock', 'reset'
            $null = Invoke-NativeTool netsh.exe 'winhttp', 'reset', 'proxy'
        }
    }
    finally { foreach ($name in $running) { Start-Service -Name $name -ErrorAction SilentlyContinue } }
    [pscustomobject]@{ Backups = $backups -join ', '; RestartNeeded = [bool]$ResetNetwork }
}

function Add-UpdateToImage {
    <#
    .SYNOPSIS
        Adds update files (.msu or .cab) to a Windows image or virtual disk that is not running.
    .PARAMETER ImagePath
        Image to update: a .wim, .vhd or .vhdx file.
    .PARAMETER UpdatePath
        Folder with the update files.
    .PARAMETER ImageIndex
        Number of the edition inside a .wim file.
    .PARAMETER RemoveOldVersions
        Make the image smaller by removing replaced files. The updates can then no longer be uninstalled.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('\.(wim|vhdx?)"?$', ErrorMessage = 'Enter a .wim, .vhd or .vhdx file.')]
        [string]$ImagePath,

        [Parameter(Mandatory)]
        [string]$UpdatePath,

        [ValidateRange(1, 1000)]
        [int]$ImageIndex = 1,

        [switch]$RemoveOldVersions
    )

    $image = (Get-Item -LiteralPath $ImagePath -ErrorAction Stop).FullName
    $packages = @(Get-ChildItem -LiteralPath $UpdatePath -Recurse -File -ErrorAction Stop | Where-Object Extension -In '.cab', '.msu' | Sort-Object FullName)
    if (-not $packages) { throw "No .msu or .cab files were found in $UpdatePath." }
    Import-DismModule
    $service = {
        param([string]$Root)
        foreach ($package in $packages) {
            Write-Progress -Activity 'Adding updates' -Status $package.Name
            $null = Add-WindowsPackage -Path $Root -PackagePath $package.FullName -ErrorAction Stop
        }
        if ($RemoveOldVersions) { $null = Invoke-NativeTool dism.exe "/Image:$Root", '/Cleanup-Image', '/StartComponentCleanup', '/ResetBase' }
    }
    if ($image -like '*.wim') {
        $mount = (New-Item -ItemType Directory -Path (Join-Path $env:TEMP "ToolboxImage-$([guid]::NewGuid().ToString('N'))") -ErrorAction Stop).FullName
        $null = Mount-WindowsImage -ImagePath $image -Index $ImageIndex -Path $mount -ErrorAction Stop
        $complete = $false
        try { & $service $mount; $complete = $true }
        finally {
            # An image is only saved when every update was added.
            if ($complete) { $null = Dismount-WindowsImage -Path $mount -Save -ErrorAction Stop } else { $null = Dismount-WindowsImage -Path $mount -Discard -ErrorAction Stop }
            Remove-Item -LiteralPath $mount -Force -ErrorAction SilentlyContinue
        }
    }
    else {
        $disk = Mount-DiskImage -ImagePath $image -PassThru -ErrorAction Stop | Get-Disk
        try {
            $letter = Get-Partition -DiskNumber $disk.Number -ErrorAction Stop | Where-Object { $_.DriveLetter -and (Test-Path -LiteralPath "$($_.DriveLetter):\Windows\System32") } | Select-Object -First 1 -ExpandProperty DriveLetter
            if (-not $letter) { throw 'The virtual disk has no Windows installation with a drive letter.' }
            & $service "${letter}:\"
        }
        finally { $null = Dismount-DiskImage -ImagePath $image -ErrorAction Stop }
    }
    Write-Progress -Activity 'Adding updates' -Completed
    [pscustomobject]@{ Image = $image; AddedUpdates = $packages.Count; OldVersionsRemoved = [bool]$RemoveOldVersions }
}

#endregion

#region 2. Tools: PowerShell modules

function Get-PowerShellInfo {
    <#
    .SYNOPSIS
        Shows the version of PowerShell, where it is installed and how it is set up.
    #>
    [CmdletBinding()]
    param()

    [pscustomobject]@{
        Version         = "$($PSVersionTable.PSVersion)"
        Location        = $PSHOME
        Platform        = $PSVersionTable.OS
        Runtime         = [Runtime.InteropServices.RuntimeInformation]::FrameworkDescription
        ExecutionPolicy = "$(Get-ExecutionPolicy)"
        Profile         = $PROFILE.CurrentUserAllHosts
        ModuleFolders   = ($env:PSModulePath -split [IO.Path]::PathSeparator | Where-Object { $_ }) -join [Environment]::NewLine
    }
}

function Install-LatestPowerShell {
    <#
    .SYNOPSIS
        Installs the newest PowerShell on this Windows computer, or updates it, with WinGet.
    #>
    [CmdletBinding()]
    param()

    $winget = Get-Command winget.exe -ErrorAction SilentlyContinue
    if (-not $winget) { throw 'This needs WinGet. Install App Installer from the Microsoft Store.' }
    $options = '--id', 'Microsoft.PowerShell', '--exact', '--source', 'winget', '--accept-package-agreements', '--accept-source-agreements', '--silent', '--disable-interactivity'
    $PSNativeCommandUseErrorActionPreference = $false
    # Codes for no newer version (0x8A15002B) and for not installed by WinGet (0x8A150014).
    $current = -1978335189
    $output = & $winget.Source upgrade @options
    if ($LASTEXITCODE -notin 0, $current) { $output = & $winget.Source install @options }
    if ($LASTEXITCODE -notin 0, $current) { throw "WinGet failed with exit code $LASTEXITCODE. $($output | Select-Object -Last 1)" }
    if ($LASTEXITCODE -eq $current) { 'The newest PowerShell is already installed.' } else { 'PowerShell was installed. Close this window and open a new one to use it.' }
}

function Get-InstalledModuleList {
    <#
    .SYNOPSIS
        Lists the PowerShell modules that were installed from a gallery, with every installed version.
    .PARAMETER Name
        Modules to show. Wildcards work. Leave blank for all.
    #>
    [CmdletBinding()]
    param([string]$Name = '*')

    Get-InstalledPSResource -Name $Name -ErrorAction SilentlyContinue | Group-Object Name | Sort-Object Name | ForEach-Object {
        $versions = @($_.Group | Sort-Object Version -Descending)
        [pscustomobject]@{
            Name        = $_.Name
            Newest      = "$($versions[0].Version)"
            OldVersions = @($versions | Select-Object -Skip 1 | ForEach-Object { "$($_.Version)" }) -join ', '
            Location    = $versions[0].InstalledLocation
        }
    }
}

function Install-GalleryModule {
    <#
    .SYNOPSIS
        Installs PowerShell modules from the PowerShell Gallery, or updates them.
    .PARAMETER Name
        Modules to install, such as Microsoft.Graph.Authentication, ExchangeOnlineManagement, PnP.PowerShell or SqlServer.
    .PARAMETER Scope
        Install for you only, or for all users of this computer. All users needs an administrator session.
    .PARAMETER UpdateExisting
        Update modules that are already installed.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9_.\-]+$', ErrorMessage = 'Enter exact module names, without wildcards.')]
        [string[]]$Name,

        [ValidateSet('CurrentUser', 'AllUsers')]
        [string]$Scope = 'CurrentUser',

        [switch]$UpdateExisting
    )

    foreach ($module in $Name | Sort-Object -Unique) {
        $before = Get-InstalledPSResource -Name $module -ErrorAction SilentlyContinue | Sort-Object Version -Descending | Select-Object -First 1
        if (-not $before) { Install-PSResource -Name $module -Scope $Scope -Repository PSGallery -TrustRepository -ErrorAction Stop }
        elseif ($UpdateExisting) { Update-PSResource -Name $module -Scope $Scope -Repository PSGallery -TrustRepository -ErrorAction Stop }
        $after = Get-InstalledPSResource -Name $module -ErrorAction Stop | Sort-Object Version -Descending | Select-Object -First 1
        [pscustomobject]@{ Name = $module; Version = "$($after.Version)"; Result = if (-not $before) { 'Installed' } elseif ($after.Version -gt $before.Version) { 'Updated' } else { 'Already installed' } }
    }
}

function Remove-OldModuleVersion {
    <#
    .SYNOPSIS
        Removes old versions of PowerShell modules and keeps the newest one.
    .PARAMETER Name
        Modules to clean up. Wildcards work. Leave blank for all.
    .PARAMETER Scope
        Clean up the modules of the current user or those for all users.
    #>
    [CmdletBinding()]
    param(
        [string]$Name = '*',

        [ValidateSet('CurrentUser', 'AllUsers')]
        [string]$Scope = 'CurrentUser'
    )

    $removed = 0
    foreach ($group in Get-InstalledPSResource -Name $Name -Scope $Scope -ErrorAction SilentlyContinue | Group-Object Name) {
        foreach ($old in $group.Group | Sort-Object Version -Descending | Select-Object -Skip 1) {
            # Preview versions need their label, or the wrong version is meant.
            $version = if ($old.Prerelease) { "$($old.Version)-$($old.Prerelease)" } else { "$($old.Version)" }
            $result = 'Removed'
            try { Uninstall-PSResource -Name $old.Name -Version "[$version]" -Prerelease:([bool]$old.Prerelease) -Scope $Scope -ErrorAction Stop; $removed++ }
            catch { $result = $_.Exception.Message }
            [pscustomobject]@{ Name = $old.Name; Version = $version; Result = $result }
        }
    }
    if (-not $removed) { Write-Warning 'No old version was removed.' }
}

function Add-ModuleFolder {
    <#
    .SYNOPSIS
        Adds a folder to the places where PowerShell on Windows looks for modules.
    .PARAMETER Path
        Folder with modules.
    .PARAMETER Target
        For the current user, or for the whole computer. The whole computer needs an administrator session.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [ValidateSet('User', 'Machine')]
        [string]$Target = 'User'
    )

    $folder = (Get-Item -LiteralPath $Path -ErrorAction Stop).FullName
    $entries = @([Environment]::GetEnvironmentVariable('PSModulePath', $Target) -split ';' | Where-Object { $_ })
    if ($folder -in $entries) { return "$folder is already in the list." }
    # A user value replaces PowerShell's own user folder, so keep that folder in the list.
    if ($Target -eq 'User' -and -not $entries) { $entries = @(Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'PowerShell\Modules') }
    [Environment]::SetEnvironmentVariable('PSModulePath', (($entries + $folder) -join ';'), $Target)
    $env:PSModulePath = "$env:PSModulePath;$folder"
    ($entries + $folder) | ForEach-Object { [pscustomobject]@{ Folder = $_ } }
}

function Set-RepositoryTrust {
    <#
    .SYNOPSIS
        Chooses whether PowerShell asks before it installs modules from a repository.
    .PARAMETER Name
        Name of the repository.
    .PARAMETER Trust
        Trusted installs without asking. Untrusted asks every time.
    #>
    [CmdletBinding()]
    param(
        [string]$Name = 'PSGallery',

        [ValidateSet('Trusted', 'Untrusted')]
        [string]$Trust = 'Trusted'
    )

    Set-PSResourceRepository -Name $Name -Trusted:($Trust -eq 'Trusted') -PassThru -ErrorAction Stop | Select-Object Name, Uri, Trusted
}

function Set-ScriptExecutionPolicy {
    <#
    .SYNOPSIS
        Chooses which scripts PowerShell may run on this Windows computer.
    .PARAMETER Policy
        RemoteSigned allows local scripts and signed downloads. AllSigned allows only signed scripts. Bypass allows everything.
    .PARAMETER Scope
        For the current user, or for the whole computer. The whole computer needs an administrator session.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('RemoteSigned', 'AllSigned', 'Restricted', 'Bypass')]
        [string]$Policy = 'RemoteSigned',

        [ValidateSet('CurrentUser', 'LocalMachine')]
        [string]$Scope = 'CurrentUser'
    )

    if ($Scope -eq 'LocalMachine' -and $PSHOME -like '*\WindowsApps\*') { throw 'PowerShell from the Microsoft Store cannot set this for the whole computer. Choose the current user.' }
    Set-ExecutionPolicy -ExecutionPolicy $Policy -Scope $Scope -Force -ErrorAction Stop
    Get-ExecutionPolicy -List | Select-Object @{ Name = 'Scope'; Expression = { "$($_.Scope)" } }, @{ Name = 'Policy'; Expression = { "$($_.ExecutionPolicy)" } }
}

function Add-PowerShellContextMenu {
    <#
    .SYNOPSIS
        Adds "Run with PowerShell 7 (Administrator)" to the right-click menu of .ps1 files.
    #>
    [CmdletBinding()]
    param()

    # The folder of the Microsoft Store version changes with every update, so use its fixed alias.
    $program = if ($PSHOME -like '*\WindowsApps\*') { Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\pwsh.exe' } else { Join-Path $PSHOME 'pwsh.exe' }
    if (-not (Test-Path -LiteralPath $program)) { throw "PowerShell was not found at $program." }
    $verb = 'Registry::HKEY_CLASSES_ROOT\Microsoft.PowerShellScript.1\Shell\RunWithPowerShell7Admin'
    $command = '"{0}" -NoProfile -Command "Start-Process -FilePath ''{1}'' -ArgumentList ''-NoProfile -File \"%1\"'' -Verb RunAs"' -f $program, $program.Replace("'", "''")
    $null = New-Item -Path "$verb\Command" -Force -ErrorAction Stop
    Set-Item -LiteralPath $verb -Value 'Run with PowerShell 7 (Administrator)' -ErrorAction Stop
    Set-Item -LiteralPath "$verb\Command" -Value $command -ErrorAction Stop
    'The menu item was added. On Windows 11 it is under "Show more options".'
}

#endregion

#region 2. Tools: Remote management

function Get-WinRmListener {
    <#
    .SYNOPSIS
        Shows where Windows computers accept PowerShell remoting: protocol, port and addresses.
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
        $isLocal = Test-LocalComputerName $computer
        $label = if ($isLocal) { [Environment]::MachineName } else { $computer }
        $parameters = @{ ResourceURI = 'winrm/config/listener'; Enumerate = $true; ErrorAction = 'Stop' }
        if (-not $isLocal) {
            $parameters.ComputerName = $computer
            if ($Credential) { $parameters.Credential = $Credential; $parameters.Authentication = 'Default' }
        }
        try {
            if ($isLocal -and (Get-Service -Name WinRM).Status -ne 'Running') { throw 'The WinRM service is not running, so this computer accepts no PowerShell remoting.' }
            Get-WSManInstance @parameters | ForEach-Object {
                [pscustomobject]@{ ComputerName = $label; Protocol = $_.Transport; Port = $_.Port; Enabled = $_.Enabled; Addresses = @($_.ListeningOn) -join ', '; Certificate = $_.CertificateThumbprint }
            }
        }
        catch { Write-Error "${label}: $($_.Exception.Message)" }
    }
}

function Enable-RemoteManagement {
    <#
    .SYNOPSIS
        Turns on PowerShell remoting on this computer, also for connections to PowerShell 7.
    #>
    [CmdletBinding()]
    param()

    # In PowerShell 7 this also adds the endpoints that connect to PowerShell 7 instead of Windows PowerShell.
    $null = Enable-PSRemoting -Force -SkipNetworkProfileCheck -WarningAction SilentlyContinue -ErrorAction Stop
    Get-PSSessionConfiguration -ErrorAction SilentlyContinue | Select-Object Name, PSVersion, @{ Name = 'Allowed'; Expression = { $_.Permission } }
}

function Set-TrustedHostList {
    <#
    .SYNOPSIS
        Sets the computers outside your domain that this computer may connect to with PowerShell remoting.
    .PARAMETER Name
        Computer names, IP addresses or patterns such as *.lab.local. Leave blank to clear the list.
    .PARAMETER KeepExisting
        Add these names to the current list instead of replacing it.
    #>
    [CmdletBinding()]
    param(
        [string[]]$Name,

        [switch]$KeepExisting
    )

    if ((Get-Service -Name WinRM).Status -ne 'Running') { Start-Service -Name WinRM -ErrorAction Stop }
    $path = 'WSMan:\localhost\Client\TrustedHosts'
    $names = @($Name | Where-Object { $_ })
    if ($KeepExisting) { $names = @((Get-Item -Path $path).Value -split ',' | Where-Object { $_ }) + $names }
    Set-Item -Path $path -Value (($names | Select-Object -Unique) -join ',') -Force -ErrorAction Stop
    [pscustomobject]@{ TrustedHosts = (Get-Item -Path $path).Value }
}

function Set-CredentialDelegation {
    <#
    .SYNOPSIS
        Turns CredSSP on or off, which lets a remote computer use your sign-in to reach a further computer.
    .PARAMETER Role
        Client for the computer you work on, Server for the computer you connect to.
    .PARAMETER State
        On or Off.
    .PARAMETER DelegateComputer
        For the client: computers that may receive your sign-in, such as server01.contoso.com.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Client', 'Server')]
        [string]$Role,

        [Parameter(Mandatory)]
        [ValidateSet('On', 'Off')]
        [string]$State,

        [string[]]$DelegateComputer
    )

    if ($State -eq 'Off') { Disable-WSManCredSSP -Role $Role -ErrorAction Stop }
    elseif ($Role -eq 'Server') { $null = Enable-WSManCredSSP -Role Server -Force -ErrorAction Stop }
    else {
        if (-not $DelegateComputer) { throw 'Enter the computers that may receive your sign-in.' }
        $null = Enable-WSManCredSSP -Role Client -DelegateComputer $DelegateComputer -Force -ErrorAction Stop
    }
    Get-WSManCredSSP
}

function Set-RemoteDesktopState {
    # Shared by Enable-RemoteDesktop and Disable-RemoteDesktop. Not in the menu.
    param([string[]]$ComputerName, [pscredential]$Credential, [bool]$Enabled)

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList $Enabled -ScriptBlock {
        param([bool]$Enabled)
        $server = 'HKLM:\SYSTEM\CurrentControlSet\Control\Terminal Server'
        # The group has a different name in each display language, but always this identifier.
        $rules = @(Get-NetFirewallRule -Group '@FirewallAPI.dll,-28752' -ErrorAction Stop)
        $state = if ($Enabled) { 'True' } else { 'False' }
        if ($Enabled) { Set-ItemProperty -LiteralPath $server -Name fDenyTSConnections -Value 0 -Type DWord -ErrorAction Stop }
        $rules | Set-NetFirewallRule -Enabled $state -ErrorAction Stop
        if (-not $Enabled) { Set-ItemProperty -LiteralPath $server -Name fDenyTSConnections -Value 1 -Type DWord -ErrorAction Stop }
        $policy = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services' -ErrorAction SilentlyContinue).fDenyTSConnections
        [pscustomobject]@{
            RemoteDesktop      = if ((Get-ItemProperty -LiteralPath $server).fDenyTSConnections -eq 0) { 'On' } else { 'Off' }
            NetworkLevelSignIn = (Get-ItemProperty -LiteralPath "$server\WinStations\RDP-Tcp").UserAuthentication -eq 1
            Port               = (Get-ItemProperty -LiteralPath "$server\WinStations\RDP-Tcp").PortNumber
            GroupPolicyDecides = $null -ne $policy
        }
    }
}

function Enable-RemoteDesktop {
    <#
    .SYNOPSIS
        Turns on Remote Desktop on Windows computers and opens the firewall for it.
    .PARAMETER ComputerName
        Computers to change. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ComputerName = @(''),

        [pscredential]$Credential
    )

    Set-RemoteDesktopState -ComputerName $ComputerName -Credential $Credential -Enabled $true
}

function Disable-RemoteDesktop {
    <#
    .SYNOPSIS
        Turns off Remote Desktop on Windows computers and closes the firewall for it.
    .PARAMETER ComputerName
        Computers to change. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ComputerName = @(''),

        [pscredential]$Credential
    )

    Set-RemoteDesktopState -ComputerName $ComputerName -Credential $Credential -Enabled $false
}

function Install-OpenSsh {
    <#
    .SYNOPSIS
        Installs the SSH client or server that comes with Windows. The server is also started.
    .PARAMETER Component
        Client to connect to other computers, Server to accept connections.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Client', 'Server')]
        [string]$Component
    )

    # Windows Server 2025 has the server without a capability, so only install it if the service is missing.
    if ($Component -eq 'Client' -or -not (Get-Service -Name sshd -ErrorAction SilentlyContinue)) {
        Import-DismModule
        $capability = Get-WindowsCapability -Online -Name "OpenSSH.$Component*" -ErrorAction Stop | Select-Object -First 1
        if (-not $capability) { throw "This version of Windows does not offer the SSH $($Component.ToLowerInvariant())." }
        if ("$($capability.State)" -ne 'Installed') { $null = Add-WindowsCapability -Online -Name $capability.Name -ErrorAction Stop }
    }
    if ($Component -eq 'Client') { return [pscustomobject]@{ Component = 'SSH client'; Status = 'Installed' } }
    Set-Service -Name sshd -StartupType Automatic -ErrorAction Stop
    Start-Service -Name sshd -ErrorAction Stop
    $rule = Get-NetFirewallRule -Name 'OpenSSH-Server-In-TCP' -ErrorAction SilentlyContinue
    [pscustomobject]@{ Component = 'SSH server'; Status = "$((Get-Service -Name sshd).Status)"; FirewallOpenFor = if ("$($rule.Enabled)" -eq 'True') { "$($rule.Profile)" } else { 'No network' } }
}

function Copy-FileToComputer {
    <#
    .SYNOPSIS
        Copies a file or folder to Windows computers over the network.
    .PARAMETER SourcePath
        File or folder on this computer.
    .PARAMETER ComputerName
        Computers to copy to. Enter @ and a file name to read them from a list, such as @C:\pcs.txt.
    .PARAMETER DestinationFolder
        Folder on the other computers, such as C:\Install. It is created if needed.
    .PARAMETER Credential
        Account to use on the computers.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SourcePath,

        [Parameter(Mandatory)]
        [string[]]$ComputerName,

        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z]:\\', ErrorMessage = 'Enter a full path, such as C:\Install.')]
        [string]$DestinationFolder,

        [pscredential]$Credential
    )

    $source = Get-Item -LiteralPath $SourcePath -ErrorAction Stop
    foreach ($computer in $ComputerName | Sort-Object -Unique) {
        # A drive name of its own lets the copy use another account.
        $drive = "Toolbox$([guid]::NewGuid().ToString('N').Substring(0, 8))"
        $parameters = @{ Name = $drive; PSProvider = 'FileSystem'; Root = "\\$computer\$($DestinationFolder[0])`$"; Scope = 'Local'; ErrorAction = 'Stop' }
        if ($Credential) { $parameters.Credential = $Credential }
        $failure = $null
        try {
            $null = New-PSDrive @parameters
            $target = "${drive}:\$($DestinationFolder.Substring(3))"
            if (-not (Test-Path -LiteralPath $target)) { $null = New-Item -ItemType Directory -Path $target -Force -ErrorAction Stop }
            Copy-Item -LiteralPath $source.FullName -Destination $target -Recurse -Force -ErrorAction Stop
        }
        catch { $failure = $_.Exception.Message }
        finally { Remove-PSDrive -Name $drive -Force -ErrorAction SilentlyContinue }
        [pscustomobject]@{ ComputerName = $computer; Copied = -not $failure; Path = Join-Path $DestinationFolder $source.Name; Error = $failure }
    }
}

function Clear-ComputerCache {
    <#
    .SYNOPSIS
        Frees disk space on Windows computers by deleting temporary files, downloaded updates or the recycle bin.
    .PARAMETER ComputerName
        Computers to clean. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    .PARAMETER Item
        What to delete.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ComputerName = @(''),

        [pscredential]$Credential,

        [ValidateSet('WindowsTemp', 'UpdateDownloads', 'RecycleBin')]
        [string[]]$Item = @('WindowsTemp')
    )

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList (, $Item) -ScriptBlock {
        param([string[]]$Item)
        $drive = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID = '$env:SystemDrive'" -ErrorAction Stop
        $skipped = 0
        $clear = {
            param([string]$Folder)
            foreach ($entry in Get-ChildItem -LiteralPath $Folder -Force -ErrorAction SilentlyContinue) {
                try { Remove-Item -LiteralPath $entry.FullName -Recurse -Force -ErrorAction Stop } catch { $entry.FullName }
            }
        }
        if ($Item -contains 'WindowsTemp') { $skipped += @(& $clear "$env:SystemRoot\Temp").Count }
        if ($Item -contains 'UpdateDownloads') {
            $running = @(Get-Service -Name BITS, wuauserv | Where-Object { $_.Status -eq 'Running' })
            try {
                $running | Stop-Service -Force -WarningAction SilentlyContinue -ErrorAction Stop
                $skipped += @(& $clear "$env:SystemRoot\SoftwareDistribution\Download").Count
            }
            finally { $running | Start-Service -ErrorAction SilentlyContinue }
        }
        if ($Item -contains 'RecycleBin') { $skipped += @(& $clear "$env:SystemDrive\`$Recycle.Bin").Count }
        $after = Get-CimInstance -ClassName Win32_LogicalDisk -Filter "DeviceID = '$env:SystemDrive'"
        [pscustomobject]@{ FreedMB = [math]::Round([math]::Max(0, $after.FreeSpace - $drive.FreeSpace) / 1MB, 1); FreeGB = [math]::Round($after.FreeSpace / 1GB, 1); ItemsInUse = $skipped }
    }
}

#endregion

#region 2. Tools: Security audits

function Get-BitLockerReport {
    <#
    .SYNOPSIS
        Shows whether the drives of Windows computers are encrypted with BitLocker and how they are unlocked.
    .PARAMETER ComputerName
        Computers to check. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    .PARAMETER CheckADBackup
        Also check that Active Directory has the recovery keys. Needs the ActiveDirectory module.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ComputerName = @(''),

        [pscredential]$Credential,

        [switch]$CheckADBackup
    )

    if ($CheckADBackup) { Import-Module -Name ActiveDirectory -ErrorAction Stop }
    $checkScript = {
        if (-not (Get-Command -Name Get-BitLockerVolume -ErrorAction SilentlyContinue)) { throw 'The BitLocker feature is not installed.' }

        # Event 845 records a successful backup to Microsoft Entra ID.
        $backups = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-BitLocker/BitLocker Management'; Id = 845 } -ErrorAction SilentlyContinue)
        foreach ($volume in Get-BitLockerVolume -ErrorAction Stop) {
            $mountPoint = [string]$volume.MountPoint
            $backup = $backups | Where-Object { @($_.Properties | ForEach-Object { ([string]$_.Value).TrimEnd('\') }) -contains $mountPoint.TrimEnd('\') } | Select-Object -First 1
            $state = [string]$volume.VolumeStatus
            $status = if ([string]$volume.LockStatus -eq 'Locked') { 'Locked' }
            elseif ($state -eq 'FullyDecrypted') { 'NotEncrypted' }
            elseif ($state -notlike 'FullyEncrypted*') { 'InProgress' }
            elseif ([string]$volume.ProtectionStatus -eq 'On') { 'Protected' }
            else { 'Suspended' }

            [pscustomobject]@{
                MountPoint       = $mountPoint
                VolumeType       = [string]$volume.VolumeType
                Status           = $status
                EncryptedPercent = $volume.EncryptionPercentage
                Method           = [string]$volume.EncryptionMethod
                Protectors       = @($volume.KeyProtector | ForEach-Object { [string]$_.KeyProtectorType })
                RecoveryKeyId    = @($volume.KeyProtector | Where-Object { [string]$_.KeyProtectorType -eq 'RecoveryPassword' } | ForEach-Object { [string]$_.KeyProtectorId })
                EntraBackup      = $backup.TimeCreated
                DNSHostName      = $env:COMPUTERNAME
            }
        }
    }
    foreach ($group in Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ScriptBlock $checkScript | Group-Object ComputerName) {
        $stored = $null
        $backup = $null
        if ($CheckADBackup) {
            $connection = Get-DirectoryConnection -Credential $Credential
            try {
                $account = Get-ADComputer @connection -Identity $group.Group[0].DNSHostName
                # The object name ends with the recovery key ID, so the password is never requested.
                $stored = @(Get-ADObject @connection -SearchBase $account.DistinguishedName -LDAPFilter '(objectClass=msFVE-RecoveryInformation)').Name -join ' '
            }
            catch { Write-Error "$($group.Name): Active Directory could not be checked. $($_.Exception.Message)" }
        }
        foreach ($volume in $group.Group) {
            if ($null -ne $stored) {
                $backup = if ($volume.RecoveryKeyId.Count) { @($volume.RecoveryKeyId | Where-Object { -not $stored.Contains($_, [StringComparison]::OrdinalIgnoreCase) }).Count -eq 0 }
            }
            $volume | Select-Object ComputerName, MountPoint, VolumeType, Status, EncryptedPercent, Method, Protectors, RecoveryKeyId, EntraBackup, @{ Name = 'ADBackup'; Expression = { $backup } }
        }
    }
}

function Get-SecureBootCertificateStatus {
    <#
    .SYNOPSIS
        Shows whether Windows computers have the new Secure Boot certificates that replace the ones from 2011.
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

    $checkScript = {
        $root = 'HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot'
        $servicing = Get-ItemProperty -LiteralPath "$root\Servicing" -ErrorAction SilentlyContinue
        $enabled = (Get-ItemProperty -LiteralPath "$root\State" -ErrorAction SilentlyContinue).UEFISecureBootEnabled -eq 1

        $firmware = @{}
        foreach ($variable in @{ db = 'Windows UEFI CA 2023'; KEK = 'Microsoft Corporation KEK 2K CA 2023' }.GetEnumerator()) {
            try {
                $bytes = (Get-SecureBootUEFI -Name $variable.Key -ErrorAction Stop).Bytes
                $firmware[$variable.Key] = [Text.Encoding]::ASCII.GetString($bytes).Contains($variable.Value)
            }
            catch { $firmware[$variable.Key] = $null }
        }

        # Other providers reuse these event IDs, so keep only the Secure Boot servicing source.
        $lastEvent = Get-WinEvent -FilterHashtable @{ LogName = 'System'; Id = 1795, 1796, 1800, 1801, 1802, 1803, 1808 } -ErrorAction SilentlyContinue |
            Where-Object ProviderName -Like '*TPM-WMI' |
            Select-Object -First 1

        $status = if (-not $enabled) { 'SecureBootOff' }
        elseif ($servicing.UEFICA2023Status -eq 'Updated') { 'Updated' }
        elseif ($servicing.UEFICA2023Error) { 'Error' }
        elseif ($servicing.UEFICA2023Status -eq 'InProgress') { 'InProgress' }
        else { 'ActionRequired' }

        [pscustomobject]@{
            Status          = $status
            ErrorCode       = $servicing.UEFICA2023Error
            FirmwareDb2023  = $firmware.db
            FirmwareKek2023 = $firmware.KEK
            LastEventId     = $lastEvent.Id
            LastEventTime   = $lastEvent.TimeCreated
        }
    }
    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ScriptBlock $checkScript
}

function Get-ExploitedVulnerability {
    <#
    .SYNOPSIS
        Finds Windows computers that miss a fix for a vulnerability that attackers are known to use.
    .PARAMETER ComputerName
        Computers to check. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    .PARAMETER OSVersion
        Check these Windows versions instead of computers, such as 10.0.26100.4000.
    .PARAMETER WindowsServer
        The versions above are Windows Server.
    .PARAMETER Months
        How many months of Microsoft security releases to read.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ComputerName = @(''),

        [pscredential]$Credential,

        [ValidatePattern('^\d+\.\d+\.\d+\.\d+$', ErrorMessage = 'Enter a full version, such as 10.0.26100.4000.')]
        [string[]]$OSVersion,

        [switch]$WindowsServer,

        [ValidateRange(1, 60)]
        [int]$Months = 12
    )

    if (-not $OSVersion -and -not $IsWindows) { throw 'Enter Windows versions to check. Checking computers only works on Windows.' }
    # The list of vulnerabilities in use comes from CISA, and the fixes come from Microsoft.
    $KevSource = 'https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json'
    $catalog = Invoke-RestMethod -Uri $KevSource -ErrorAction Stop
    $exploited = @{}
    foreach ($entry in $catalog.vulnerabilities) {
        if ($entry.vendorProject -eq 'Microsoft') { $exploited[$entry.cveID] = $entry }
    }
    if (-not $exploited.Count) { throw "No Microsoft entries were found in $KevSource." }

    $api = 'https://api.msrc.microsoft.com/cvrf/v3.0'
    $headers = @{ Accept = 'application/json' }
    $oldest = [datetime]::UtcNow.AddMonths(-$Months)
    $releases = @((Invoke-RestMethod -Uri "$api/updates" -Headers $headers -ErrorAction Stop).value |
            Where-Object { $_.ID -match '^\d{4}-[A-Za-z]{3}$' -and [datetime]$_.InitialReleaseDate -ge $oldest } |
            Sort-Object { [datetime]$_.InitialReleaseDate } -Descending)
    if (-not $releases.Count) { throw 'Microsoft returned no security releases for the requested period.' }

    # Edition and build, such as Server 10.0.26100, then vulnerability, then the lowest fixed revision.
    $fixes = @{}
    # Builds that were fixed in the newest release. The others no longer get updates.
    $supported = [Collections.Generic.HashSet[string]]::new()
    $newest = $null
    $done = 0
    foreach ($release in $releases) {
        Write-Progress -Activity 'Reading Microsoft security releases' -Status $release.ID -PercentComplete (100 * $done++ / $releases.Count)
        $document = Invoke-RestMethod -Uri "$api/cvrf/$($release.ID)" -Headers $headers -ErrorAction Stop
        $products = @{}
        foreach ($product in $document.ProductTree.FullProductName) { $products[[string]$product.ProductID] = [string]$product.Value }
        if (-not $supported.Count) {
            $newest = $release.ID
            foreach ($remediation in $document.Vulnerability.Remediations) {
                foreach ($fixedBuild in $remediation.FixedBuild) {
                    if ($fixedBuild -notmatch '^(\d+\.\d+\.\d{4,5})\.\d+$') { continue }
                    foreach ($product in $remediation.ProductID) {
                        $name = $products[[string]$product]
                        if ($name -like 'Windows*') { $null = $supported.Add("$(if ($name -like 'Windows Server*') { 'Server' } else { 'Client' }) $($Matches[1])") }
                    }
                }
            }
        }
        foreach ($vulnerability in $document.Vulnerability) {
            if (-not $exploited.ContainsKey([string]$vulnerability.CVE)) { continue }
            foreach ($remediation in $vulnerability.Remediations) {
                foreach ($fixedBuild in $remediation.FixedBuild) {
                    if ($fixedBuild -notmatch '^(\d+\.\d+\.\d{4,5})\.(\d+)$') { continue }
                    $build = $Matches[1]
                    $revision = [int]$Matches[2]
                    $names = @($remediation.ProductID | ForEach-Object { $products[[string]$_] } | Where-Object { $_ -like 'Windows*' })
                    foreach ($edition in $names | ForEach-Object { if ($_ -like 'Windows Server*') { 'Server' } else { 'Client' } } | Select-Object -Unique) {
                        $key = "$edition $build"
                        if (-not $fixes.ContainsKey($key)) { $fixes[$key] = @{} }
                        # Hotpatch and standard updates have different revisions. The lower one already contains the fix.
                        $known = $fixes[$key][$vulnerability.CVE]
                        if (-not $known -or $revision -lt $known.Revision) {
                            $fixes[$key][$vulnerability.CVE] = [pscustomobject]@{ Revision = $revision; Update = [string]$remediation.Description.Value }
                        }
                    }
                }
            }
        }
    }
    Write-Progress -Activity 'Reading Microsoft security releases' -Completed

    # Remote computers run this block in Windows PowerShell 5.1.
    $versionScript = {
        $current = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        $prefix = if ($null -ne $current.CurrentMajorVersionNumber) { "$($current.CurrentMajorVersionNumber).$($current.CurrentMinorVersionNumber)" } else { $current.CurrentVersion }
        [pscustomobject]@{ Version = "$prefix.$($current.CurrentBuildNumber).$($current.UBR)"; IsServer = $current.InstallationType -like 'Server*' }
    }

    function Compare-Build {
        param([string]$Computer, [string]$Version, [bool]$IsServer, [string]$Failure)

        $row = [ordered]@{
            ComputerName = $Computer; OSVersion = $Version; Status = 'Unknown'; CVE = $null; Name = $null; FixedBuild = $null
            Update = $null; DateAdded = $null; DueDate = $null; Ransomware = $null; Error = $Failure
        }
        if ($Failure) { return [pscustomobject]$row }
        if ($Version -notmatch '^(\d+\.\d+\.\d+)\.(\d+)$') { $row.Error = 'The Windows version could not be read.'; return [pscustomobject]$row }
        $build = $Matches[1]
        $revision = [int]$Matches[2]
        $key = "$(if ($IsServer) { 'Server' } else { 'Client' }) $build"
        if (-not $fixes.ContainsKey($key)) {
            $row.Error = "Microsoft's data has no matching fixes for $key. It may be out of support."
            return [pscustomobject]$row
        }

        if (-not $supported.Contains($key)) { $row.Error = "This build got no fixes in the $newest release. It may be out of support, so newer gaps are unknown." }

        $gaps = @($fixes[$key].GetEnumerator() | Where-Object { $_.Value.Revision -gt $revision })
        if (-not $gaps.Count) {
            if (-not $row.Error) { $row.Status = 'NoKnownGap' }
            return [pscustomobject]$row
        }
        foreach ($gap in $gaps | Sort-Object { $exploited[$_.Key].dueDate }, Key) {
            $entry = $exploited[$gap.Key]
            $row.Status = 'Exposed'
            $row.CVE = $gap.Key
            $row.Name = $entry.vulnerabilityName
            $row.FixedBuild = "$build.$($gap.Value.Revision)"
            $row.Update = if ($gap.Value.Update -match '^\d+$') { "KB$($gap.Value.Update)" } else { $gap.Value.Update }
            $row.DateAdded = [datetime]$entry.dateAdded
            $row.DueDate = [datetime]$entry.dueDate
            $row.Ransomware = $entry.knownRansomwareCampaignUse -eq 'Known'
            [pscustomobject]$row
        }
    }

    if ($OSVersion) {
        foreach ($version in $OSVersion) { Compare-Build -Version $version -IsServer $WindowsServer }
        return
    }
    foreach ($system in Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ScriptBlock $versionScript) {
        Compare-Build -Computer $system.ComputerName -Version $system.Version -IsServer $system.IsServer
    }
}

function Get-SecurityLoggingStatus {
    <#
    .SYNOPSIS
        Checks whether Windows computers record the events that are needed to investigate an attack.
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

    $checkScript = {
        function New-Check {
            param([string]$Area, [string]$Check, [string]$Status, [string]$Current, [string]$Recommended)
            [pscustomobject]@{ Area = $Area; Check = $Check; Status = $Status; Current = $Current; Recommended = $Recommended }
        }

        $policies = 'HKLM:\SOFTWARE\Policies\Microsoft'
        # Windows PowerShell and PowerShell 7 have separate policies. PowerShell 7 can be told to follow the first one.
        $editions = @{ 'Windows PowerShell' = "$policies\Windows\PowerShell" }
        if (Test-Path -LiteralPath "$env:ProgramFiles\PowerShell\7\pwsh.exe") { $editions['PowerShell 7'] = "$policies\PowerShellCore" }
        $settings = @(
            @{ Key = 'ScriptBlockLogging'; Value = 'EnableScriptBlockLogging'; Label = 'script block logging'; Missing = 'Fail' }
            @{ Key = 'ModuleLogging'; Value = 'EnableModuleLogging'; Label = 'module logging'; Missing = 'Info' }
            @{ Key = 'Transcription'; Value = 'EnableTranscripting'; Label = 'transcription'; Missing = 'Info' }
        )
        foreach ($edition in $editions.GetEnumerator() | Sort-Object Key -Descending) {
            foreach ($setting in $settings) {
                $policy = Get-ItemProperty -LiteralPath "$($edition.Value)\$($setting.Key)" -ErrorAction SilentlyContinue
                if ($edition.Key -eq 'PowerShell 7' -and $policy.UseWindowsPowerShellPolicySetting -eq 1) {
                    $policy = Get-ItemProperty -LiteralPath "$policies\Windows\PowerShell\$($setting.Key)" -ErrorAction SilentlyContinue
                }
                $isOn = $policy.($setting.Value) -eq 1
                New-Check 'PowerShell' "$($edition.Key) $($setting.Label)" $(if ($isOn) { 'Pass' } else { $setting.Missing }) $(if ($isOn) { 'On' } else { 'Off' }) 'On'
            }
        }

        $commandLine = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System\Audit' -ErrorAction SilentlyContinue).ProcessCreationIncludeCmdLine_Enabled -eq 1
        New-Check 'AuditPolicy' 'Command line in process events' $(if ($commandLine) { 'Pass' } else { 'Fail' }) $(if ($commandLine) { 'On' } else { 'Off' }) 'On'

        # Bit 1 is success and bit 2 is failure.
        $subcategories = @(
            @{ Id = '0CCE922B-69AE-11D9-BED3-505054503030'; Name = 'Process Creation'; Need = 1 }
            @{ Id = '0CCE9215-69AE-11D9-BED3-505054503030'; Name = 'Logon'; Need = 3 }
            @{ Id = '0CCE921B-69AE-11D9-BED3-505054503030'; Name = 'Special Logon'; Need = 1 }
            @{ Id = '0CCE9217-69AE-11D9-BED3-505054503030'; Name = 'Account Lockout'; Need = 2 }
            @{ Id = '0CCE923F-69AE-11D9-BED3-505054503030'; Name = 'Credential Validation'; Need = 3 }
            @{ Id = '0CCE9235-69AE-11D9-BED3-505054503030'; Name = 'User Account Management'; Need = 3 }
            @{ Id = '0CCE9237-69AE-11D9-BED3-505054503030'; Name = 'Security Group Management'; Need = 1 }
            @{ Id = '0CCE922F-69AE-11D9-BED3-505054503030'; Name = 'Audit Policy Change'; Need = 1 }
            @{ Id = '0CCE9211-69AE-11D9-BED3-505054503030'; Name = 'Security System Extension'; Need = 1 }
        )
        $isDomainController = (Get-CimInstance -ClassName Win32_ComputerSystem).DomainRole -ge 4
        if ($isDomainController) {
            $subcategories += @{ Id = '0CCE9242-69AE-11D9-BED3-505054503030'; Name = 'Kerberos Authentication Service'; Need = 3 }
            $subcategories += @{ Id = '0CCE9240-69AE-11D9-BED3-505054503030'; Name = 'Kerberos Service Ticket Operations'; Need = 3 }
            $subcategories += @{ Id = '0CCE923C-69AE-11D9-BED3-505054503030'; Name = 'Directory Service Changes'; Need = 1 }
        }
        $labels = 'None', 'Success', 'Failure', 'Success and Failure'
        $file = Join-Path ([IO.Path]::GetTempPath()) "$([guid]::NewGuid()).csv"
        $audit = @{}
        try {
            $null = & "$env:SystemRoot\System32\auditpol.exe" /backup "/file:$file" 2>&1
            if ($LASTEXITCODE -eq 0) {
                # Text can be translated, so columns are read by position: 3 is the GUID and 6 the value.
                # The system policy comes first. Later lines for the same GUID are settings for single users.
                Get-Content -LiteralPath $file | Select-Object -Skip 1 | ForEach-Object {
                    $columns = $_ -split ','
                    if ($columns.Count -ge 7 -and $columns[3] -match '[0-9A-F-]{36}' -and -not $audit.ContainsKey($Matches[0].ToUpperInvariant())) { $audit[$Matches[0].ToUpperInvariant()] = [int]$columns[6] }
                }
            }
        }
        finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
        foreach ($item in $subcategories) {
            if (-not $audit.Count) { New-Check 'AuditPolicy' $item.Name 'Unknown' 'Run elevated to read the audit policy' $labels[$item.Need]; continue }
            $value = [int]$audit[$item.Id] -band 3
            New-Check 'AuditPolicy' $item.Name $(if (($value -band $item.Need) -eq $item.Need) { 'Pass' } else { 'Fail' }) $labels[$value] $labels[$item.Need]
        }

        $logs = [ordered]@{ 'Security' = 192; 'System' = 32; 'Application' = 32; 'Microsoft-Windows-PowerShell/Operational' = 64 }
        foreach ($name in $logs.Keys) {
            try {
                $log = Get-WinEvent -ListLog $name -ErrorAction Stop
                $size = [Math]::Round($log.MaximumSizeInBytes / 1MB)
                $oldest = Get-WinEvent -LogName $name -Oldest -MaxEvents 1 -ErrorAction SilentlyContinue
                $covered = if ($oldest) { '{0:N0} days covered' -f ((Get-Date) - $oldest.TimeCreated).TotalDays } else { 'no readable events' }
                $isGood = $log.IsEnabled -and $size -ge $logs[$name]
                New-Check 'EventLog' "$name log size" $(if ($isGood) { 'Pass' } else { 'Fail' }) $(if ($log.IsEnabled) { "$size MB, $covered" } else { 'Disabled' }) "$($logs[$name]) MB or more"
            }
            catch { New-Check 'EventLog' "$name log size" 'Unknown' $_.Exception.Message "$($logs[$name]) MB or more" }
        }

        $forwarding = Get-Item -LiteralPath "$policies\Windows\EventLog\EventForwarding\SubscriptionManager" -ErrorAction SilentlyContinue
        $isForwarding = [bool]($forwarding -and $forwarding.ValueCount)
        New-Check 'Collection' 'Windows Event Forwarding' 'Info' $(if ($isForwarding) { 'Configured' } else { 'Not configured' }) 'Copy logs to another system'
        $sysmon = @(Get-CimInstance -ClassName Win32_Service -Filter "Name LIKE 'Sysmon%'")
        New-Check 'Collection' 'Sysmon' 'Info' $(if ($sysmon.Count) { [string]$sysmon[0].State } else { 'Not installed' }) 'Optional'
    }
    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ScriptBlock $checkScript
}

function Get-ListeningPort {
    <#
    .SYNOPSIS
        Lists the network ports that programs have open on Windows computers, and who can reach them.
    .PARAMETER ComputerName
        Computers to check. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    .PARAMETER IncludeUdp
        Also list UDP ports.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ComputerName = @(''),

        [pscredential]$Credential,

        [switch]$IncludeUdp
    )

    $checkScript = {
        param([bool]$AddUdp)

        $activeProfiles = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | ForEach-Object { if ([string]$_.NetworkCategory -eq 'DomainAuthenticated') { 'Domain' } else { [string]$_.NetworkCategory } } | Select-Object -Unique)
        # Windows treats an unidentified network as public.
        if (-not $activeProfiles.Count) { $activeProfiles = @('Public') }
        $openProfiles = @(Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop |
                Where-Object { $_.Name -in $activeProfiles -and ([string]$_.Enabled -eq 'False' -or [string]$_.DefaultInboundAction -eq 'Allow') })

        # Reading each filter type once is much faster than querying it for every rule.
        $ports = @{}
        $programs = @{}
        $services = @{}
        $addresses = @{}
        Get-NetFirewallPortFilter -PolicyStore ActiveStore | ForEach-Object { $ports[$_.InstanceID] = $_ }
        Get-NetFirewallApplicationFilter -PolicyStore ActiveStore | ForEach-Object { $programs[$_.InstanceID] = $_ }
        Get-NetFirewallServiceFilter -PolicyStore ActiveStore | ForEach-Object { $services[$_.InstanceID] = $_.Service }
        Get-NetFirewallAddressFilter -PolicyStore ActiveStore | ForEach-Object { $addresses[$_.InstanceID] = $_.RemoteAddress }
        $rules = @(Get-NetFirewallRule -PolicyStore ActiveStore -Direction Inbound -Enabled True | Where-Object {
                $ruleProfiles = [string]$_.Profile -split ',\s*'
                # Rules for a Store app often name no port or program, but apply to that app only.
                [string]$programs[$_.InstanceID].Package -in '', 'Any' -and
                ('Any' -in $ruleProfiles -or @($activeProfiles | Where-Object { $_ -in $ruleProfiles }).Count)
            } | ForEach-Object {
                [pscustomobject]@{
                    Name          = $_.DisplayName
                    Action        = [string]$_.Action
                    Protocol      = [string]$ports[$_.InstanceID].Protocol
                    LocalPort     = @($ports[$_.InstanceID].LocalPort)
                    Program       = [Environment]::ExpandEnvironmentVariables([string]$programs[$_.InstanceID].Program)
                    Service       = [string]$services[$_.InstanceID]
                    RemoteAddress = @($addresses[$_.InstanceID])
                }
            })

        $serviceNames = @{}
        Get-CimInstance -ClassName Win32_Service -Filter 'ProcessId > 0' | ForEach-Object { $serviceNames[[int]$_.ProcessId] = @($serviceNames[[int]$_.ProcessId]) + $_.Name | Where-Object { $_ } }
        $processes = @{}
        Get-CimInstance -ClassName Win32_Process | ForEach-Object { $processes[[int]$_.ProcessId] = $_ }
        $signatures = @{}

        function Test-PortMatch {
            param([string[]]$RulePort, [int]$Port, [int]$OwnerId)
            foreach ($value in $RulePort) {
                if (-not $value -or $value -eq 'Any') { return $true }
                if ($value -match '^\d+$') { if ([int]$value -eq $Port) { return $true } }
                elseif ($value -match '^(\d+)-(\d+)$') { if ($Port -ge [int]$Matches[1] -and $Port -le [int]$Matches[2]) { return $true } }
                elseif ($value -eq 'RPCEPMap') { if ($Port -eq 135) { return $true } }
                elseif ($value -eq 'RPC') { if ($Port -ge 49152 -and $OwnerId -ne 4) { return $true } }
            }
            $false
        }

        $endpoints = @(Get-NetTCPConnection -State Listen -ErrorAction Stop | Select-Object LocalAddress, LocalPort, OwningProcess, @{ Name = 'Protocol'; Expression = { 'TCP' } })
        if ($AddUdp) { $endpoints += Get-NetUDPEndpoint -ErrorAction Stop | Select-Object LocalAddress, LocalPort, OwningProcess, @{ Name = 'Protocol'; Expression = { 'UDP' } } }

        foreach ($endpoint in $endpoints | Sort-Object Protocol, LocalPort, LocalAddress) {
            $ownerId = [int]$endpoint.OwningProcess
            $process = $processes[$ownerId]
            $path = if ($ownerId -eq 4) { 'System' } else { $process.ExecutablePath }
            $owned = @($serviceNames[$ownerId] | Where-Object { $_ })

            $signature = $null
            if ($path -and $path -ne 'System') {
                if (-not $signatures.ContainsKey($path)) { $signatures[$path] = [string](Get-AuthenticodeSignature -LiteralPath $path -ErrorAction SilentlyContinue).Status }
                $signature = $signatures[$path]
            }

            $matching = @($rules | Where-Object {
                    $_.Protocol -in $endpoint.Protocol, 'Any' -and
                    (Test-PortMatch -RulePort $_.LocalPort -Port $endpoint.LocalPort -OwnerId $ownerId) -and
                    ($_.Program -in '', 'Any' -or $_.Program -eq $path) -and
                    ($_.Service -in '', 'Any' -or $_.Service -in $owned -or ($_.Service -eq '*' -and $owned.Count))
                })
            $allowing = @($matching | Where-Object Action -EQ 'Allow')
            # A block rule limited to some addresses does not close the port.
            $blocking = @($matching | Where-Object { $_.Action -eq 'Block' -and 'Any' -in $_.RemoteAddress })

            $exposure = if ($endpoint.LocalAddress -match '^(?:127\.|::1$)') { 'LocalOnly' }
            elseif ($openProfiles.Count -and -not $blocking.Count) { 'NoFirewall' }
            elseif ($blocking.Count -or -not $allowing.Count) { 'Blocked' }
            else { 'Allowed' }

            [pscustomobject]@{
                Protocol        = $endpoint.Protocol
                LocalAddress    = $endpoint.LocalAddress
                LocalPort       = $endpoint.LocalPort
                Exposure        = $exposure
                Process         = $process.Name
                ProcessId       = $ownerId
                Service         = $owned
                Path            = $path
                SignatureStatus = $signature
                FirewallRule    = @(if ($exposure -eq 'Allowed') { $allowing.Name | Select-Object -Unique })
                RemoteAddress   = @(if ($exposure -eq 'Allowed') { $allowing.RemoteAddress | Select-Object -Unique })
            }
        }
    }
    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList ([bool]$IncludeUdp) -ScriptBlock $checkScript
}

function Get-ShareRisk {
    <#
    .SYNOPSIS
        Finds shared folders and file sharing settings that give too many people access.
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

    $checkScript = {
        # Returns the ordinary identities that can read or write, from a list of allowed identities and rights.
        function Get-OpenAccess {
            param([object[]]$Entry)
            $access = @{ Read = @(); Write = @() }
            foreach ($item in $Entry) {
                $sid = [string]$item.Sid
                if ($sid -notin 'S-1-1-0', 'S-1-5-2', 'S-1-5-4', 'S-1-5-7', 'S-1-5-11', 'S-1-5-32-545', 'S-1-5-32-546' -and $sid -notmatch '^S-1-5-21-[\d-]+-(?:513|514)$') { continue }
                $name = try { $item.Sid.Translate([Security.Principal.NTAccount]).Value } catch { $sid }
                # Read data, generic read or generic all.
                if ($item.Rights -band 0x90000001) { $access.Read += $name }
                # Write data, append data, change permissions, take ownership, generic write or generic all.
                if ($item.Rights -band 0x500C0006) { $access.Write += $name }
            }
            $access
        }

        $server = Get-SmbServerConfiguration -ErrorAction Stop
        if ($server.EnableSMB1Protocol) { [pscustomobject]@{ Issue = 'SMB1Enabled'; Severity = 'High'; Share = $null; Path = $null; ShareAccess = @(); FolderAccess = @(); Encrypted = [bool]$server.EncryptData } }
        if (-not $server.RequireSecuritySignature) { [pscustomobject]@{ Issue = 'SigningNotRequired'; Severity = 'Medium'; Share = $null; Path = $null; ShareAccess = @(); FolderAccess = @(); Encrypted = [bool]$server.EncryptData } }

        foreach ($share in Get-SmbShare -ErrorAction Stop | Where-Object { -not $_.Special -and [string]$_.ShareType -eq 'FileSystemDirectory' }) {
            try {
                $descriptor = New-Object -TypeName Security.AccessControl.RawSecurityDescriptor -ArgumentList $share.SecurityDescriptor
                $shareAccess = Get-OpenAccess -Entry @($descriptor.DiscretionaryAcl | Where-Object { $_.AceType -eq 'AccessAllowed' } |
                        ForEach-Object { [pscustomobject]@{ Sid = $_.SecurityIdentifier; Rights = [long]$_.AccessMask -band 0xFFFFFFFFL } })
                $acl = Get-Acl -LiteralPath $share.Path -ErrorAction Stop
                $folderAccess = Get-OpenAccess -Entry @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) |
                        Where-Object { $_.AccessControlType -eq 'Allow' -and [string]$_.PropagationFlags -notmatch 'InheritOnly' } |
                        ForEach-Object { [pscustomobject]@{ Sid = $_.IdentityReference; Rights = [long]$_.FileSystemRights -band 0xFFFFFFFFL } })
            }
            catch { Write-Warning "$env:COMPUTERNAME share $($share.Name): $($_.Exception.Message)"; continue }

            $level = if ($shareAccess.Write.Count -and $folderAccess.Write.Count) { 'Write' } elseif ($shareAccess.Read.Count -and $folderAccess.Read.Count) { 'Read' } else { continue }
            [pscustomobject]@{
                Issue        = "Open$level"
                Severity     = if ($level -eq 'Write') { 'High' } else { 'Low' }
                Share        = $share.Name
                Path         = $share.Path
                ShareAccess  = @($shareAccess[$level] | Select-Object -Unique)
                FolderAccess = @($folderAccess[$level] | Select-Object -Unique)
                Encrypted    = [bool]($share.EncryptData -or $server.EncryptData)
            }
        }
    }
    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ScriptBlock $checkScript
}

function Get-ServicePermissionRisk {
    <#
    .SYNOPSIS
        Finds services and scheduled tasks whose files or settings ordinary users could change to gain control.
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

    $checkScript = {
        $sidType = [Security.Principal.SecurityIdentifier]
        $cache = @{}

        function Test-OrdinaryIdentity {
            param([string]$Sid)
            $Sid -in 'S-1-1-0', 'S-1-5-7', 'S-1-5-11', 'S-1-5-4', 'S-1-5-32-545', 'S-1-5-32-546' -or $Sid -match '^S-1-5-21-[\d-]+-(?:513|514)$'
        }

        # Returns the ordinary identities that hold any of the rights in the mask.
        function Get-OpenIdentity {
            param([string]$LiteralPath, [string]$RightsProperty, [long]$Mask)
            $key = "$Mask|$LiteralPath"
            if ($cache.ContainsKey($key)) { return $cache[$key] }
            $found = @()
            try {
                $acl = Get-Acl -LiteralPath $LiteralPath -ErrorAction Stop
                $found = @(foreach ($rule in $acl.GetAccessRules($true, $true, $sidType)) {
                        if ($rule.AccessControlType -ne 'Allow' -or [string]$rule.PropagationFlags -match 'InheritOnly') { continue }
                        # Generic write and generic all can appear unmapped in inherited entries.
                        if (([long]$rule.$RightsProperty -band ($Mask -bor 0x50000000)) -and (Test-OrdinaryIdentity -Sid $rule.IdentityReference)) {
                            try { $rule.IdentityReference.Translate([Security.Principal.NTAccount]).Value } catch { [string]$rule.IdentityReference }
                        }
                    }) | Select-Object -Unique
            }
            catch { Write-Verbose "Permissions unavailable for ${LiteralPath}: $($_.Exception.Message)" }
            $cache[$key] = @($found)
            $cache[$key]
        }

        # WriteData, AppendData, WriteDacl and WriteOwner on a file.
        $fileMask = 0xC0006
        # CreateFiles, DeleteSubdirectoriesAndFiles, WriteDacl and WriteOwner on a folder.
        $folderMask = 0xC0042
        # SetValue, CreateSubKey, WriteDacl and WriteOwner on a registry key.
        $keyMask = 0xC0006

        function Get-ProgramPath {
            param([string]$CommandLine)
            $text = [Environment]::ExpandEnvironmentVariables($CommandLine).Trim()
            $text = $text -replace '^\\\?\?\\', '' -replace '^\\?SystemRoot(?=\\)', $env:SystemRoot -replace '^system32(?=\\)', "$env:SystemRoot\System32"
            if ($text -match '^"([^"]+)"') { return $Matches[1] }
            if ($text -match '^(.+?\.(?:exe|cmd|bat|com|ps1|vbs|sys))(?=\s|$)') { return $Matches[1] }
            ($text -split '\s')[0]
        }

        function Get-FileIssue {
            param([string]$Program)
            if (-not [IO.Path]::IsPathRooted($Program)) { return }
            if (Test-Path -LiteralPath $Program -PathType Leaf) {
                $open = @(Get-OpenIdentity -LiteralPath $Program -RightsProperty FileSystemRights -Mask $fileMask)
                if ($open.Count) { [pscustomobject]@{ Issue = 'WritableFile'; Severity = 'High'; Identity = $open; Path = $Program } }
            }
            $folder = Split-Path -Path $Program -Parent
            if ($folder -and (Test-Path -LiteralPath $folder -PathType Container)) {
                $open = @(Get-OpenIdentity -LiteralPath $folder -RightsProperty FileSystemRights -Mask $folderMask)
                if ($open.Count) { [pscustomobject]@{ Issue = 'WritableFolder'; Severity = 'High'; Identity = $open; Path = $folder } }
            }
        }

        foreach ($service in Get-CimInstance -ClassName Win32_Service -ErrorAction Stop) {
            if (-not $service.PathName) { continue }
            $program = Get-ProgramPath -CommandLine $service.PathName
            $issues = @(Get-FileIssue -Program $program)

            $command = $service.PathName.Trim()
            if ($command -notmatch '^"' -and $program -match '\s') {
                # Windows tries C:\Program.exe before C:\Program Files\App\app.exe.
                $openFolders = @(
                    for ($index = $program.IndexOf(' '); $index -ge 0; $index = $program.IndexOf(' ', $index + 1)) {
                        $parent = Split-Path -Path $program.Substring(0, $index) -Parent
                        if ($parent -and (Test-Path -LiteralPath $parent -PathType Container) -and @(Get-OpenIdentity -LiteralPath $parent -RightsProperty FileSystemRights -Mask 0xC0002).Count) { $parent }
                    }
                ) | Select-Object -Unique
                $severity = if ($openFolders) { 'High' } else { 'Low' }
                $location = if ($openFolders) { $openFolders -join '; ' } else { $program }
                $issues += [pscustomobject]@{ Issue = 'UnquotedPath'; Severity = $severity; Identity = @(); Path = $location }
            }

            $keyPath = "HKLM:\SYSTEM\CurrentControlSet\Services\$($service.Name)"
            $open = @(Get-OpenIdentity -LiteralPath $keyPath -RightsProperty RegistryRights -Mask $keyMask)
            if ($open.Count) { $issues += [pscustomobject]@{ Issue = 'WritableServiceKey'; Severity = 'High'; Identity = $open; Path = $keyPath } }

            $sddl = (& "$env:SystemRoot\System32\sc.exe" sdshow $service.Name) -join '' -replace '\s'
            if ($sddl -match '^[DO]:') {
                try {
                    $descriptor = New-Object -TypeName Security.AccessControl.RawSecurityDescriptor -ArgumentList $sddl
                    # SERVICE_CHANGE_CONFIG, WriteDacl, WriteOwner, generic write and generic all.
                    $open = @($descriptor.DiscretionaryAcl | Where-Object { $_.AceType -eq 'AccessAllowed' -and ($_.AccessMask -band 0x500C0002) -and (Test-OrdinaryIdentity -Sid $_.SecurityIdentifier) } | ForEach-Object { [string]$_.SecurityIdentifier })
                    if ($open.Count) { $issues += [pscustomobject]@{ Issue = 'WritableService'; Severity = 'High'; Identity = $open; Path = $service.Name } }
                }
                catch { Write-Verbose "Service permissions unavailable for $($service.Name): $($_.Exception.Message)" }
            }

            foreach ($issue in $issues) {
                [pscustomobject]@{ Type = 'Service'; Name = $service.Name; RunsAs = $service.StartName; Issue = $issue.Issue; Severity = $issue.Severity; Identity = $issue.Identity; Path = $issue.Path; Command = $command }
            }
        }

        foreach ($task in Get-ScheduledTask -ErrorAction SilentlyContinue) {
            $principal = $task.Principal
            $isPrivileged = [string]$principal.RunLevel -eq 'Highest' -or $principal.UserId -match '^(?:NT AUTHORITY\\)?(?:SYSTEM|LOCAL SERVICE|NETWORK SERVICE)$|^S-1-5-(?:18|19|20)$'
            if (-not $isPrivileged -or [string]$task.State -eq 'Disabled') { continue }
            foreach ($action in $task.Actions) {
                if (-not $action.Execute) { continue }
                # A quoted script path in the arguments matters as much as the interpreter that runs it.
                $programs = @(Get-ProgramPath -CommandLine $action.Execute)
                $programs += [regex]::Matches([Environment]::ExpandEnvironmentVariables([string]$action.Arguments), '(?i)"([A-Z]:\\[^"]+\.(?:ps1|cmd|bat|vbs|js|exe))"|(?<![\w"])([A-Z]:\\[^\s"]+\.(?:ps1|cmd|bat|vbs|js|exe))') |
                    ForEach-Object { if ($_.Groups[1].Success) { $_.Groups[1].Value } else { $_.Groups[2].Value } }
                foreach ($program in $programs | Select-Object -Unique) {
                    foreach ($issue in Get-FileIssue -Program $program) {
                        $runsAs = if ($principal.UserId) { $principal.UserId } else { $principal.GroupId }
                        [pscustomobject]@{ Type = 'ScheduledTask'; Name = "$($task.TaskPath)$($task.TaskName)"; RunsAs = $runsAs; Issue = $issue.Issue; Severity = $issue.Severity; Identity = $issue.Identity; Path = $issue.Path; Command = "$($action.Execute) $($action.Arguments)".Trim() }
                    }
                }
            }
        }
    }
    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ScriptBlock $checkScript
}

function Get-NtlmUsage {
    <#
    .SYNOPSIS
        Shows which accounts still sign in with the old NTLM protocol, and from where.
    .PARAMETER ComputerName
        Computers to check. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    .PARAMETER Days
        How far back to look, in days.
    .PARAMETER MaxEvents
        Most events to read from each log on each computer.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ComputerName = @(''),

        [pscredential]$Credential,

        [ValidateRange(1, 365)]
        [int]$Days = 7,

        [ValidateRange(1, 1000000)]
        [int]$MaxEvents = 50000
    )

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
    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList $Days, $MaxEvents -ScriptBlock $checkScript
}

function Get-PrivilegedAccountRisk {
    <#
    .SYNOPSIS
        Lists the accounts with high rights in Active Directory and accounts with settings that attackers use.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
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
}

function Get-KerberosRc4Risk {
    <#
    .SYNOPSIS
        Finds Active Directory accounts that still depend on the old RC4 or DES encryption.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    .PARAMETER IncludeEvents
        Also read the event logs of every domain controller for RC4 in use. Needs PowerShell remoting to them.
    .PARAMETER Days
        How far back to read the event logs, in days.
    .PARAMETER MaxEvents
        Most events to read from each log on each domain controller.
    #>
    [CmdletBinding()]
    param(
        [string]$Server,

        [pscredential]$Credential,

        [switch]$IncludeEvents,

        [ValidateRange(1, 365)]
        [int]$Days = 7,

        [ValidateRange(1, 1000000)]
        [int]$MaxEvents = 50000
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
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
}

function Get-LapsCoverage {
    <#
    .SYNOPSIS
        Shows which Windows computers have a local administrator password managed by LAPS.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    .PARAMETER SearchBase
        Only check computers below this organizational unit, such as OU=PCs,DC=contoso,DC=com.
    .PARAMETER IncludeDomainControllers
        Also list domain controllers.
    #>
    [CmdletBinding()]
    param(
        [string]$Server,

        [pscredential]$Credential,

        [string]$SearchBase,

        [switch]$IncludeDomainControllers
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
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
}

function Get-CertificateTemplateRisk {
    <#
    .SYNOPSIS
        Finds certificate templates that would let ordinary users sign in as someone else.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    .PARAMETER All
        Also show templates without a known risk and templates that are not in use.
    #>
    [CmdletBinding()]
    param(
        [string]$Server,

        [pscredential]$Credential,

        [switch]$All
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $services = "CN=Public Key Services,CN=Services,$((Get-ADRootDSE @connection).configurationNamingContext)"
    $publishedBy = @{}
    foreach ($authority in Get-ADObject @connection -SearchBase "CN=Enrollment Services,$services" -LDAPFilter '(objectClass=pKIEnrollmentService)' -Properties certificateTemplates) {
        foreach ($name in $authority.certificateTemplates) { $publishedBy[$name] = @($publishedBy[$name]) + $authority.Name | Where-Object { $_ } }
    }

    $enrollRight = [guid]'0e10c968-78fb-11d2-90d4-00c04f79dc55'
    $autoEnrollRight = [guid]'a05b8cc2-17bc-4802-a710-e7c15ab866a2'
    $signInUsages = '1.3.6.1.5.5.7.3.2', '1.3.6.1.4.1.311.20.2.2', '1.3.6.1.5.2.3.4'
    $anyPurpose = '2.5.29.37.0'
    $enrollmentAgent = '1.3.6.1.4.1.311.20.2.1'

    function Test-OrdinaryIdentity {
        param([string]$Sid)
        $Sid -in 'S-1-1-0', 'S-1-5-7', 'S-1-5-11', 'S-1-5-32-545', 'S-1-5-32-546' -or $Sid -match '^S-1-5-21-[\d-]+-(?:513|514|515)$'
    }

    function Resolve-Identity {
        param($Sid)
        try { $Sid.Translate([Security.Principal.NTAccount]).Value }
        catch { [string]$Sid }
    }

    $properties = 'displayName', 'nTSecurityDescriptor', 'pKIExtendedKeyUsage', 'msPKI-Certificate-Application-Policy', 'msPKI-Certificate-Name-Flag',
    'msPKI-Enrollment-Flag', 'msPKI-RA-Signature', 'msPKI-Template-Schema-Version'

    foreach ($template in Get-ADObject @connection -SearchBase "CN=Certificate Templates,$services" -LDAPFilter '(objectClass=pKICertificateTemplate)' -Properties $properties | Sort-Object Name) {
        $security = $template.nTSecurityDescriptor
        $enrollers = [Collections.Generic.List[object]]::new()
        $editors = [Collections.Generic.List[object]]::new()
        $denied = [Collections.Generic.HashSet[string]]::new()

        $accessRules = @($security.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
        foreach ($rule in $accessRules) {
            $isEnroll = ([int]$rule.ActiveDirectoryRights -band 0x100) -and $rule.ObjectType -in $enrollRight, [guid]::Empty
            if ($rule.AccessControlType -eq 'Deny' -and $isEnroll) { $null = $denied.Add([string]$rule.IdentityReference) }
        }
        foreach ($rule in $accessRules) {
            if ($rule.AccessControlType -ne 'Allow' -or [string]$rule.PropagationFlags -match 'InheritOnly') { continue }
            $rights = [int]$rule.ActiveDirectoryRights
            # Extended right (0x100) with the Enroll or AutoEnroll identifier, or with none, which means all of them.
            if (($rights -band 0x100) -and $rule.ObjectType -in $enrollRight, $autoEnrollRight, [guid]::Empty -and -not $denied.Contains([string]$rule.IdentityReference)) { $enrollers.Add($rule.IdentityReference) }
            # WriteDacl, WriteOwner, or WriteProperty on every property.
            if (($rights -band 0xC0000) -or (($rights -band 0x20) -and $rule.ObjectType -eq [guid]::Empty)) { $editors.Add($rule.IdentityReference) }
        }
        $editors.Add($security.GetOwner([Security.Principal.SecurityIdentifier]))

        $nameFlags = [int]$template.'msPKI-Certificate-Name-Flag'
        $enrollmentFlags = [int]$template.'msPKI-Enrollment-Flag'
        $schemaVersion = [int]$template.'msPKI-Template-Schema-Version'
        $usages = @($template.pKIExtendedKeyUsage) + @($template.'msPKI-Certificate-Application-Policy') | Where-Object { $_ } | Select-Object -Unique
        $suppliesSubject = [bool]($nameFlags -band 0x10001)
        $needsApproval = [bool]($enrollmentFlags -band 0x2)
        $needsSignature = [int]$template.'msPKI-RA-Signature' -gt 0
        $isAnyPurpose = -not $usages -or $anyPurpose -in $usages
        $allowsSignIn = $isAnyPurpose -or @($usages | Where-Object { $_ -in $signInUsages }).Count -gt 0
        $openEnrollers = @($enrollers | Where-Object { Test-OrdinaryIdentity -Sid $_ } | Select-Object -Unique)
        $openEditors = @($editors | Where-Object { Test-OrdinaryIdentity -Sid $_ } | Select-Object -Unique)
        $isOpen = $openEnrollers.Count -and -not $needsApproval -and -not $needsSignature

        $risks = @(
            if ($isOpen -and $suppliesSubject -and $allowsSignIn) { 'ESC1' }
            if ($isOpen -and $isAnyPurpose) { 'ESC2' }
            if ($isOpen -and $enrollmentAgent -in $usages) { 'ESC3' }
            if ($openEditors.Count) { 'ESC4' }
            if ($isOpen -and $allowsSignIn -and ($enrollmentFlags -band 0x80000)) { 'ESC9' }
            if ($isOpen -and $suppliesSubject -and $schemaVersion -eq 1) { 'ESC15' }
        )
        $published = @($publishedBy[$template.Name])
        $isPublished = $null -ne $publishedBy[$template.Name]
        if (-not $All -and -not ($risks.Count -and $isPublished)) { continue }

        [pscustomobject]@{
            Template          = $template.Name
            DisplayName       = $template.displayName
            Risk              = $risks
            PublishedBy       = if ($isPublished) { $published } else { @() }
            OpenEnrollment    = @($openEnrollers | ForEach-Object { Resolve-Identity -Sid $_ })
            OpenEditing       = @($openEditors | ForEach-Object { Resolve-Identity -Sid $_ })
            EnrollmentRights  = @($enrollers | Select-Object -Unique | ForEach-Object { Resolve-Identity -Sid $_ })
            SuppliesSubject   = $suppliesSubject
            AllowsSignIn      = $allowsSignIn
            ManagerApproval   = $needsApproval
            SignatureRequired = $needsSignature
            SchemaVersion     = $schemaVersion
        }
    }
}

function Find-RiskyPowerShellCode {
    <#
    .SYNOPSIS
        Finds PowerShell code that could run injected commands or weakens security. The scripts are not run.
    .PARAMETER Path
        Folder to check, including subfolders.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $downloadNames = 'Invoke-WebRequest', 'Invoke-RestMethod', 'iwr', 'irm', 'curl', 'wget', 'Start-BitsTransfer'
    $expressionNames = 'Invoke-Expression', 'iex'

    # Literal text, including constant strings joined by commas or parentheses, cannot carry injected input.
    function Test-Dynamic {
        param($Ast)
        $null -ne $Ast.Find({
                param($node)
                ($node -is [Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -notin 'true', 'false', 'null') -or
                $node -is [Management.Automation.Language.CommandAst] -or
                $node -is [Management.Automation.Language.InvokeMemberExpressionAst]
            }, $true)
    }

    function Get-ParameterArgument {
        param($Command, [string]$Name, [int]$MinimumLength = 1)
        $elements = $Command.CommandElements
        for ($index = 1; $index -lt $elements.Count; $index++) {
            $element = $elements[$index]
            if ($element -isnot [Management.Automation.Language.CommandParameterAst]) { continue }
            if ($element.ParameterName.Length -lt $MinimumLength -or -not $Name.StartsWith($element.ParameterName, 'OrdinalIgnoreCase')) { continue }
            if ($element.Argument) { return $element.Argument }
            if ($index + 1 -lt $elements.Count -and $elements[$index + 1] -isnot [Management.Automation.Language.CommandParameterAst]) { return $elements[$index + 1] }
            return $element
        }
    }

    function Find-RiskyCode {
        param([Management.Automation.Language.ScriptBlockAst]$Ast)

        $emit = {
            param($Rule, $Severity, $Node)
            $text = ($Node.Extent.Text -split '\r?\n')[0].Trim()
            if ($Rule -eq 'HardcodedPassword') { $text = $text -replace '(["'']).*?\1', '$1***$1' }
            if ($text.Length -gt 160) { $text = $text.Substring(0, 157) + '...' }
            [pscustomobject]@{ Rule = $Rule; Severity = $Severity; File = $Node.Extent.File; Line = $Node.Extent.StartLineNumber; Code = $text }
        }

        foreach ($node in $Ast.FindAll({ $true }, $true)) {
            if ($node -is [Management.Automation.Language.CommandAst]) {
                $name = $node.GetCommandName()
                $arguments = @($node.CommandElements | Select-Object -Skip 1)

                if ($name -in $expressionNames) {
                    $pipeline = $node.Parent
                    $position = if ($pipeline -is [Management.Automation.Language.PipelineAst]) { $pipeline.PipelineElements.IndexOf($node) } else { 0 }
                    $sources = @($arguments) + @(if ($position -gt 0) { $pipeline.PipelineElements[0..($position - 1)] })
                    $text = $sources.Extent.Text -join ' '
                    if ($text -match "\b(?:$($downloadNames -join '|'))\b|DownloadString|GetStringAsync") { & $emit DownloadAndRun High $node.Parent }
                    elseif ($sources.Where({ Test-Dynamic -Ast $_ }, 'First').Count) { & $emit DynamicExecution High $node }
                }
                elseif ($name -eq 'ConvertTo-SecureString') {
                    $isPlain = Get-ParameterArgument $node 'AsPlainText' 2
                    if ($isPlain) {
                        $value = Get-ParameterArgument $node 'String' 2
                        if (-not $value) { $value = $arguments.Where({ $_ -is [Management.Automation.Language.StringConstantExpressionAst] }, 'First')[0] }
                        $piped = if ($node.Parent -is [Management.Automation.Language.PipelineAst] -and $node.Parent.PipelineElements[0] -ne $node) { $node.Parent.PipelineElements[0].Expression }
                        if (-not $value) { $value = $piped }
                        if ($value -is [Management.Automation.Language.StringConstantExpressionAst]) { & $emit HardcodedPassword High $node.Parent }
                    }
                }
                elseif ($name -in 'cmd', 'cmd.exe', 'bash', 'sh', 'powershell', 'powershell.exe', 'pwsh') {
                    if ($node.Extent.Text -match '\s(?:/c|/k|-c|-Command)\s' -and $arguments.Where({ $_ -isnot [Management.Automation.Language.CommandParameterAst] -and $_ -isnot [Management.Automation.Language.ScriptBlockExpressionAst] -and (Test-Dynamic -Ast $_) }, 'First').Count) {
                        & $emit CommandInjection Medium $node
                    }
                }
                elseif ($name -in 'Invoke-Sqlcmd', 'Invoke-SqliteQuery', 'Invoke-DbaQuery') {
                    $query = Get-ParameterArgument $node 'Query'
                    if ($query -is [Management.Automation.Language.ExpandableStringExpressionAst]) { & $emit SqlInjection High $node }
                }
                elseif ($name -eq 'Add-Type') {
                    $definition = Get-ParameterArgument $node 'TypeDefinition'
                    if ($definition -is [Management.Automation.Language.ExpandableStringExpressionAst]) { & $emit DynamicExecution Medium $node }
                }
                elseif ($name -eq 'Get-FileHash') {
                    $algorithm = Get-ParameterArgument $node 'Algorithm'
                    if ($algorithm.Extent.Text -match '^["'']?(?:MD5|SHA1)["'']?$') { & $emit WeakHash Low $node }
                }

                if ($name -in $downloadNames -and $node.Extent.Text -match '["''\s]http://(?!localhost\b|127\.0\.0\.1\b)') { & $emit UnencryptedAccess Medium $node }
                foreach ($parameter in $arguments.Where({ $_ -is [Management.Automation.Language.CommandParameterAst] })) {
                    $isDisabled = $parameter.Argument.Extent.Text -eq '$false'
                    if ($parameter.ParameterName -in 'SkipCertificateCheck', 'SkipCACheck', 'SkipCNCheck', 'TrustServerCertificate' -and -not $isDisabled) { & $emit CertificateBypass High $node }
                    elseif ($parameter.ParameterName -eq 'AllowUnencryptedAuthentication' -and -not $isDisabled) { & $emit UnencryptedAccess Medium $node }
                }
                if ($node.Extent.Text -match '-(?:EncodedCommand|enc|ec)\s' -and $name -match '^(?:powershell|pwsh)(?:\.exe)?$|^Start-Process$|^saps$') { & $emit PolicyBypass Medium $node }
                if ($node.Extent.Text -match '-(?:ExecutionPolicy|ep|ex)\s+["'']?(?:Bypass|Unrestricted)\b' -or ($name -eq 'Set-ExecutionPolicy' -and $node.Extent.Text -match '\b(?:Bypass|Unrestricted)\b')) { & $emit PolicyBypass Low $node }
            }
            elseif ($node -is [Management.Automation.Language.InvokeMemberExpressionAst]) {
                $type = if ($node.Expression -is [Management.Automation.Language.TypeExpressionAst]) { $node.Expression.TypeName.FullName }
                if ($type -match '^(?:System\.Management\.Automation\.)?ScriptBlock$' -and $node.Member.Value -eq 'Create' -and $node.Arguments.Where({ Test-Dynamic -Ast $_ }).Count) { & $emit DynamicExecution Medium $node }
                elseif ($node.Member.Value -in 'InvokeScript', 'AddScript', 'ExpandString' -and $node.Arguments.Where({ Test-Dynamic -Ast $_ }).Count) { & $emit DynamicExecution Medium $node }
                elseif ($type -match '(?:MD5|SHA1)(?:CryptoServiceProvider|Managed|Cng)?$') { & $emit WeakHash Low $node }
            }
            elseif ($node -is [Management.Automation.Language.AssignmentStatementAst]) {
                $target = $node.Left.Extent.Text
                if ($target -match 'ServerCertificateValidationCallback|ServerCertificateCustomValidationCallback' -and $node.Right.Extent.Text -notmatch '^\$null$') { & $emit CertificateBypass High $node }
                elseif ($target -match '\.CommandText$' -and $node.Right.Expression -is [Management.Automation.Language.ExpandableStringExpressionAst]) { & $emit SqlInjection High $node }
                elseif ($target -match '^\$\w*(?:password|passwd|pwd)$' -and $node.Right.Expression -is [Management.Automation.Language.StringConstantExpressionAst] -and $node.Right.Expression.Value.Length -ge 4) { & $emit HardcodedPassword High $node }
            }
            elseif ($node -is [Management.Automation.Language.StringConstantExpressionAst] -or $node -is [Management.Automation.Language.TypeExpressionAst]) {
                if ($node.Extent.Text -match '^[\["'']?(?:System\.)?(?:Runtime\.Serialization\.Formatters\.Binary\.BinaryFormatter|Runtime\.Serialization\.NetDataContractSerializer|Web\.UI\.LosFormatter)[\]"'']?$') { & $emit UnsafeDeserialization High $node }
            }
        }
    }

    foreach ($file in Get-ChildItem -LiteralPath $Path -Recurse -File -ErrorAction Stop | Where-Object Extension -In '.ps1', '.psm1', '.psd1') {
        $tokens = $parseErrors = $null
        $ast = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$parseErrors)
        if ($parseErrors.Count) { Write-Warning "$($file.FullName) has $($parseErrors.Count) syntax errors, so results may be incomplete." }
        Find-RiskyCode -Ast $ast
    }
}

function Find-WorkflowRisk {
    <#
    .SYNOPSIS
        Finds risky settings in the GitHub Actions workflows of a repository on this computer.
    .PARAMETER Path
        Folder of the repository.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $untrusted = '\$\{\{[^}]*(?:github\.head_ref|github\.event\.(?:issue|pull_request|discussion|review|comment|review_comment|workflow_run|pages|commits|head_commit)\b[^}]*\.(?:title|body|message|email|name|ref|label|head_branch|display_title|page_name|default_branch)\b)[^}]*\}\}'

    function New-Finding {
        param([string]$Rule, [string]$Severity, [int]$Line, [string]$Detail)
        [pscustomobject]@{ Rule = $Rule; Severity = $Severity; Line = $Line; Detail = $Detail }
    }

    function Test-WorkflowFile {
        param([string]$File)

        $isAction = [IO.Path]::GetFileNameWithoutExtension($File) -eq 'action'
        $lines = [IO.File]::ReadAllLines($File)

        # Collect the trigger block, top-level permissions and the first line of each job.
        $section = $null
        $triggers = ''
        $triggerLine = 1
        $hasPermissions = $false
        $jobIndent = $propertyIndent = -1
        $jobs = [Collections.Generic.List[object]]::new()
        for ($index = 0; $index -lt $lines.Count; $index++) {
            $line = $lines[$index] -replace '(^|\s)#.*$'
            if (-not $line.Trim()) { continue }
            $indent = $line.Length - $line.TrimStart().Length
            if ($indent -eq 0 -and $line -match '^["'']?([\w-]+)["'']?\s*:\s*(.*)$') {
                $section = $Matches[1]
                if ($section -eq 'on') { $triggers = $Matches[2]; $triggerLine = $index + 1 }
                if ($section -eq 'permissions') { $hasPermissions = $true }
            }
            elseif ($section -eq 'on') { $triggers += "`n$line" }
            elseif ($section -eq 'jobs') {
                if ($jobIndent -lt 0) { $jobIndent = $indent }
                if ($indent -eq $jobIndent -and $line -match '^\s*["'']?([\w-]+)["'']?\s*:') {
                    $jobs.Add([pscustomobject]@{ Name = $Matches[1]; Line = $index + 1; HasPermissions = $false })
                    $propertyIndent = -1
                }
                elseif ($jobs.Count) {
                    if ($propertyIndent -lt 0) { $propertyIndent = $indent }
                    if ($indent -eq $propertyIndent -and $line -match '^\s*permissions\s*:') { $jobs[-1].HasPermissions = $true }
                }
            }
        }

        $privileged = [regex]::Matches($triggers, '\b(?:pull_request_target|workflow_run|issue_comment)\b').Value | Select-Object -Unique
        $fromPullRequest = $triggers -match '\bpull_request(?:_target)?\b'
        if ($privileged) {
            New-Finding PrivilegedTrigger Medium $triggerLine "Runs on $($privileged -join ', ') with access to secrets. Do not run code from the pull request."
        }
        if (-not $isAction -and -not $hasPermissions) {
            $unlimited = @($jobs | Where-Object { -not $_.HasPermissions })
            if ($unlimited.Count) {
                New-Finding DefaultPermissions Medium $unlimited[0].Line "No permissions set for: $($unlimited.Name -join ', ')."
            }
        }

        $scriptIndent = -1
        for ($index = 0; $index -lt $lines.Count; $index++) {
            $raw = $lines[$index]
            $number = $index + 1
            if (-not $raw.Trim()) { continue }
            $indent = $raw.Length - $raw.TrimStart().Length

            $code = $null
            if ($scriptIndent -ge 0 -and $indent -gt $scriptIndent) { $code = $raw }
            else {
                $scriptIndent = -1
                if ($raw -match '^(\s*(?:-\s+)?)(?:run|script)\s*:\s*(.*)$') {
                    $value = $Matches[2]
                    # Lines indented further than the key continue the script.
                    $scriptIndent = $Matches[1].Length
                    if ($value -notmatch '^[|>][-+\d]*\s*(?:#.*)?$') { $code = $value }
                }
            }

            if ($null -ne $code) {
                foreach ($match in [regex]::Matches($code, $untrusted)) {
                    New-Finding ScriptInjection High $number "Pass $($match.Value) through an environment variable."
                }
                if ($code -match '\b(?:curl|wget)\b[^|;&]*\|\s*(?:sudo\s+)?(?:ba|z|da)?sh\b|\b(?:iwr|irm|Invoke-WebRequest|Invoke-RestMethod)\b[^|;]*\|\s*(?:iex|Invoke-Expression)\b') {
                    New-Finding RemoteScript Medium $number $code.Trim()
                }
                if ($privileged -and $code -match '\bgh\s+pr\s+checkout\b|\brefs/pull/|\bpull/\$') {
                    New-Finding UntrustedCheckout High $number $code.Trim()
                }
                continue
            }

            $line = $raw -replace '(^|\s)#.*$'
            if ($line -match '^\s*(?:-\s+)?uses\s*:\s*["'']?([^"''\s]+)') {
                $action = $Matches[1]
                $isPinned = $action -match '^\.{1,2}/' -or $action -match '@(?:[0-9a-f]{40}|[0-9a-f]{64}|sha256:[0-9a-f]{64})$'
                if (-not $isPinned) {
                    $severity = if ($action -match '^(?:actions|github)/') { 'Low' } else { 'Medium' }
                    New-Finding UnpinnedAction $severity $number "$action is not pinned to a full commit."
                }
            }
            elseif ($line -match '^\s*permissions\s*:\s*["'']?write-all') {
                New-Finding BroadPermissions High $number 'permissions: write-all'
            }
            elseif ($line -match '^\s*secrets\s*:\s*["'']?inherit') {
                New-Finding InheritedSecrets Low $number 'Pass only the secrets that the reusable workflow needs.'
            }
            elseif ($line -match '\bself-hosted\b' -and $fromPullRequest) {
                New-Finding SelfHostedRunner Medium $number 'In a public repository, a pull request can run its code on this machine.'
            }
            elseif ($line -match '^\s*allow-unsafe-pr-checkout\s*:\s*["'']?true') {
                New-Finding UntrustedCheckout High $number 'The checkout protection for pull requests is turned off.'
            }
            elseif ($privileged -and $line -match '^\s*(?:ref|repository)\s*:.*(?:github\.head_ref|pull_request\.head|workflow_run\.head_|refs/pull/)') {
                New-Finding UntrustedCheckout High $number $line.Trim()
            }
        }
    }

    $root = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath
    $workflows = Join-Path $root '.github/workflows'
    $files = @(
        if (Test-Path -LiteralPath $workflows) { Get-ChildItem -LiteralPath $workflows -File | Where-Object Extension -In '.yml', '.yaml' }
        Get-ChildItem -LiteralPath $root -Recurse -Force -File -Include action.yml, action.yaml -ErrorAction SilentlyContinue |
            Where-Object FullName -NotMatch '[\\/](?:node_modules|\.git)[\\/]'
    )
    if (-not $files.Count) { throw "There are no workflow files in $root." }
    foreach ($file in $files) {
        Test-WorkflowFile -File $file.FullName |
            Select-Object Rule, Severity, @{ Name = 'File'; Expression = { [IO.Path]::GetRelativePath($root, $file.FullName) } }, Line, Detail
    }
}

function Find-ExposedSecret {
    <#
    .SYNOPSIS
        Finds passwords, keys and tokens in files. The results show only the first characters.
    .PARAMETER Path
        Folder to check, including subfolders.
    .PARAMETER IncludeHistory
        Also search the Git history of the folder, where deleted secrets are still readable. Needs git.
    .PARAMETER ExcludeDirectory
        Names of subfolders to skip.
    .PARAMETER MaxFileSizeMB
        Skip files larger than this, in MB.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [switch]$IncludeHistory,

        [string[]]$ExcludeDirectory = @('.git', 'node_modules', 'bin', 'obj', '.venv', 'vendor', 'dist'),

        [ValidateRange(1, 1024)]
        [int]$MaxFileSizeMB = 5
    )

    $root = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath

    # The named group "value" is the part to mask. Without it, the whole match is masked.
    $definitions = @(
        , @('AWS access key', 'High', '\b(?:AKIA|ASIA)[0-9A-Z]{16}\b')
        , @('GitHub token', 'High', '\b(?:gh[pousr]_[A-Za-z0-9]{36,255}|github_pat_[A-Za-z0-9_]{82})\b')
        , @('GitLab token', 'High', '\bglpat-[A-Za-z0-9_-]{20,}')
        , @('Slack token', 'High', '\bxox[abeoprs]-[A-Za-z0-9-]{10,}')
        , @('Slack webhook', 'High', 'hooks\.slack\.com/services/(?<value>T[A-Za-z0-9]+/B[A-Za-z0-9]+/[A-Za-z0-9]+)')
        , @('Google API key', 'High', '\bAIza[0-9A-Za-z_-]{35}')
        , @('Stripe key', 'High', '\b[rs]k_live_[0-9A-Za-z]{16,}')
        , @('npm token', 'High', '\bnpm_[A-Za-z0-9]{36}\b')
        , @('Anthropic API key', 'High', '\bsk-ant-[A-Za-z0-9_-]{20,}')
        , @('OpenAI API key', 'High', '\bsk-[A-Za-z0-9_-]*T3BlbkFJ[A-Za-z0-9_-]{10,}')
        , @('Entra client secret', 'High', '(?<![A-Za-z0-9_~.-])[A-Za-z0-9_~.-]{3}\dQ~[A-Za-z0-9_~.-]{31,34}(?![A-Za-z0-9_~.-])')
        , @('Azure storage key', 'High', 'AccountKey=(?<value>[A-Za-z0-9+/]{86}==)')
        , @('Azure SAS signature', 'High', '[?&]sig=(?<value>[A-Za-z0-9%+/]{43,}(?:%3D|=))')
        , @('Private key', 'High', '-----BEGIN (?:RSA |EC |DSA |OPENSSH |ENCRYPTED |PGP )?PRIVATE KEY')
        , @('JSON web token', 'Medium', '\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}')
        , @('Password in URL', 'Medium', '\b[A-Za-z][A-Za-z0-9+.-]*://[^\s:/@''"]+:(?<value>[^\s:/@''"]{3,})@')
        , @('Connection string password', 'Medium', ';\s*(?:Password|Pwd)\s*=\s*(?<value>[^;''"\s]{4,})')
        , @('Assigned secret', 'Medium', '(?:password|passwd|pwd|secret|api[_-]?key|access[_-]?key|(?:access|auth|bearer)[_-]?token)["'']?\s*(?:=>|[:=])\s*["''](?<value>[^"''\s]{8,})["'']')
        , @('Environment file secret', 'Medium', '^\s*(?:export\s+)?[A-Z0-9_]*(?:PASSWORD|SECRET|TOKEN|API_?KEY)[A-Z0-9_]*=(?<value>[^\s''"]{8,})\s*$')
    )
    $options = [Text.RegularExpressions.RegexOptions]'Compiled, CultureInvariant'
    $ignoreCase = 'Connection string password', 'Assigned secret'
    $rules = foreach ($definition in $definitions) {
        $ruleOptions = if ($definition[0] -in $ignoreCase) { $options -bor [Text.RegularExpressions.RegexOptions]::IgnoreCase } else { $options }
        [pscustomobject]@{ Name = $definition[0]; Severity = $definition[1]; Regex = [regex]::new($definition[2], $ruleOptions) }
    }
    $placeholder = [regex]::new('^[$%{<(\[]|example|sample|changeme|change_me|placeholder|your[_-]|dummy|redacted|\*{3}|x{4}|\.{3}|^(.)\1+$', 'IgnoreCase, Compiled')

    function Find-Secret {
        param([string]$Text)
        if ($Text.Length -gt 20000) { $Text = $Text.Substring(0, 20000) }
        $claimed = [Collections.Generic.List[string]]::new()
        foreach ($rule in $rules) {
            foreach ($match in $rule.Regex.Matches($Text)) {
                $value = if ($match.Groups['value'].Success) { $match.Groups['value'].Value } else { $match.Value }
                if ($rule.Severity -eq 'Medium') {
                    if ($placeholder.IsMatch($value)) { continue }
                    # A specific format was already reported for this value.
                    if ($claimed.Where({ $value.Contains($_) -or $_.Contains($value) }, 'First').Count) { continue }
                }
                $claimed.Add($value)
                $masked = if ($rule.Name -eq 'Private key') { $value } else { '{0}*** ({1} characters)' -f $value.Substring(0, [Math]::Min(4, [Math]::Floor($value.Length / 4))), $value.Length }
                [pscustomobject]@{ Rule = $rule.Name; Severity = $rule.Severity; Value = $value; Masked = $masked }
            }
        }
    }

    function Get-CandidateFile {
        param([string]$Directory, [string[]]$Exclude, [long]$MaximumLength)
        $pending = [Collections.Generic.Stack[string]]::new()
        $pending.Push($Directory)
        while ($pending.Count) {
            $current = $pending.Pop()
            try { $entries = [IO.DirectoryInfo]::new($current).GetFileSystemInfos() }
            catch { Write-Warning "Skipped ${current}: $($_.Exception.Message)"; continue }
            foreach ($entry in $entries) {
                if ($entry.LinkTarget) { continue }
                if ($entry -is [IO.DirectoryInfo]) {
                    if ($entry.Name -notin $Exclude) { $pending.Push($entry.FullName) }
                }
                elseif ($entry.Length -gt 0 -and $entry.Length -le $MaximumLength) { $entry }
            }
        }
    }

    function Test-BinaryFile {
        param([string]$File)
        $stream = [IO.File]::OpenRead($File)
        try {
            $buffer = [byte[]]::new(8000)
            $count = $stream.Read($buffer, 0, $buffer.Length)
            # UTF-16 text contains null bytes but starts with a byte order mark.
            if ($count -ge 2 -and (($buffer[0] -eq 0xFF -and $buffer[1] -eq 0xFE) -or ($buffer[0] -eq 0xFE -and $buffer[1] -eq 0xFF))) { return $false }
            $count -gt 0 -and [Array]::IndexOf($buffer, [byte]0, 0, $count) -ge 0
        }
        finally { $stream.Dispose() }
    }

    if (Test-Path -LiteralPath $root -PathType Leaf) {
        $files = @(Get-Item -LiteralPath $root -Force)
        $root = Split-Path $root
    }
    else { $files = Get-CandidateFile -Directory $root -Exclude $ExcludeDirectory -MaximumLength ($MaxFileSizeMB * 1MB) }

    foreach ($file in $files) {
        try {
            if (Test-BinaryFile -File $file.FullName) { continue }
            $lineNumber = 0
            foreach ($line in [IO.File]::ReadLines($file.FullName)) {
                $lineNumber++
                foreach ($hit in Find-Secret -Text $line) {
                    [pscustomobject]@{
                        Rule     = $hit.Rule
                        Severity = $hit.Severity
                        File     = [IO.Path]::GetRelativePath($root, $file.FullName)
                        Line     = $lineNumber
                        Match    = $hit.Masked
                        Commit   = $null
                        Date     = $null
                    }
                }
            }
        }
        catch { Write-Warning "Skipped $($file.FullName): $($_.Exception.Message)" }
    }

    if (-not $IncludeHistory) { return }
    if (-not (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) { throw 'Searching the history needs git.' }
    $null = & git -C $root rev-parse --git-dir 2>&1
    if ($LASTEXITCODE) { throw "'$root' is not in a Git repository." }

    $seen = [Collections.Generic.HashSet[string]]::new()
    $commit = $date = $currentFile = $null
    $removed = $added = $lineNumber = 0
    $arguments = '-C', $root, '--no-pager', 'log', '--all', '--reverse', '-p', '--unified=0', '--no-color', '--no-ext-diff', '--no-textconv', '--no-show-signature', '--no-renames', '--src-prefix=a/', '--dst-prefix=b/', '--format=commit %H %cI', '--', '.'
    & git @arguments | ForEach-Object {
        $line = $_
        # Hunk sizes separate file content from headers, because content can look like a header.
        if ($removed -gt 0 -and $line.StartsWith('-')) { $removed--; return }
        if ($added -gt 0 -and $line.StartsWith('+')) {
            foreach ($hit in Find-Secret -Text $line.Substring(1)) {
                if ($seen.Add("$($hit.Rule)|$currentFile|$($hit.Value)")) {
                    [pscustomobject]@{
                        Rule     = $hit.Rule
                        Severity = $hit.Severity
                        File     = $currentFile
                        Line     = $lineNumber
                        Match    = $hit.Masked
                        Commit   = $commit
                        Date     = $date
                    }
                }
            }
            $added--
            $lineNumber++
            return
        }
        if ($line -cmatch '^@@ -\d+(?:,(\d+))? \+(\d+)(?:,(\d+))? @@') {
            $removed = if ($Matches.ContainsKey(1)) { [int]$Matches[1] } else { 1 }
            $added = if ($Matches.ContainsKey(3)) { [int]$Matches[3] } else { 1 }
            $lineNumber = [int]$Matches[2]
        }
        elseif ($line -cmatch '^\+\+\+ "?b/(.+?)"?\t?$') { $currentFile = $Matches[1] }
        elseif ($line -cmatch '^commit ([0-9a-f]{40,64}) (\S+)$') {
            $commit = $Matches[1]
            $date = [datetimeoffset]::Parse($Matches[2], [cultureinfo]::InvariantCulture)
        }
    }
    if ($LASTEXITCODE) { Write-Error "git log failed with exit code $LASTEXITCODE. History results are incomplete." }
}

#endregion

#region 2. Tools: Security settings

function Get-SecurityBaseline {
    <#
    .SYNOPSIS
        Shows the main protections of this Windows computer: firewall, antivirus, User Account Control and more.
    #>
    [CmdletBinding()]
    param()

    $row = { param($Name, $State, $Good) [pscustomobject]@{ Protection = $Name; State = $State; OK = $Good } }
    foreach ($item in Get-NetFirewallProfile -PolicyStore ActiveStore -ErrorAction Stop) {
        $on = "$($item.Enabled)" -eq 'True'
        & $row "Firewall: $($item.Name) network" $(if ($on) { 'On' } else { 'Off' }) $on
    }
    try {
        $defender = Get-MpComputerStatus -ErrorAction Stop
        & $row 'Microsoft Defender: real-time protection' $(if ($defender.RealTimeProtectionEnabled) { 'On' } else { "Off ($($defender.AMRunningMode))" }) $defender.RealTimeProtectionEnabled
        & $row 'Microsoft Defender: age of the virus definitions' "$($defender.AntivirusSignatureAge) days" ($defender.AntivirusSignatureAge -le 7)
    }
    catch { & $row 'Microsoft Defender' 'Not available' $null }
    $system = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -ErrorAction Stop
    & $row 'User Account Control' $(if ($system.EnableLUA -eq 0) { 'Off' } else { 'On' }) ($system.EnableLUA -ne 0)
    & $row 'User Account Control: asks administrators' $(if ($system.ConsentPromptBehaviorAdmin -eq 0) { 'No' } else { 'Yes' }) ($system.ConsentPromptBehaviorAdmin -ne 0)
    $oracle = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System\CredSSP\Parameters' -ErrorAction SilentlyContinue).AllowEncryptionOracle
    & $row 'CredSSP: refuses vulnerable connections' $(if ($oracle -eq 2) { 'No' } else { 'Yes' }) ($oracle -ne 2)
    $lsa = (Get-ItemProperty -LiteralPath 'HKLM:\SYSTEM\CurrentControlSet\Control\Lsa').RunAsPPL
    & $row 'LSA protection' $(if ($lsa -in 1, 2) { 'On' } else { 'Not set' }) ($lsa -in 1, 2)
}

function Enable-FirewallProfile {
    <#
    .SYNOPSIS
        Turns on the Windows firewall.
    .PARAMETER NetworkType
        Types of network to protect.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('Domain', 'Private', 'Public')]
        [string[]]$NetworkType = @('Domain', 'Private', 'Public')
    )

    Set-NetFirewallProfile -Profile $NetworkType -Enabled True -ErrorAction Stop
    Get-NetFirewallProfile | Select-Object @{ Name = 'Network'; Expression = { $_.Name } }, @{ Name = 'Firewall'; Expression = { if ("$($_.Enabled)" -eq 'True') { 'On' } else { 'Off' } } }
}

function Disable-FirewallProfile {
    <#
    .SYNOPSIS
        Turns off the Windows firewall, for example for a short test.
    .PARAMETER NetworkType
        Types of network to stop protecting.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidateSet('Domain', 'Private', 'Public')]
        [string[]]$NetworkType
    )

    Set-NetFirewallProfile -Profile $NetworkType -Enabled False -ErrorAction Stop
    Get-NetFirewallProfile | Select-Object @{ Name = 'Network'; Expression = { $_.Name } }, @{ Name = 'Firewall'; Expression = { if ("$($_.Enabled)" -eq 'True') { 'On' } else { 'Off' } } }
}

function Set-UacPrompt {
    <#
    .SYNOPSIS
        Turns on User Account Control and sets when it asks for permission.
    .PARAMETER Administrator
        What administrators see. Default asks only for programs that are not part of Windows.
    .PARAMETER StandardUser
        What other users see. Deny refuses without asking.
    .PARAMETER NormalDesktop
        Ask on the normal desktop instead of the protected one, for example so that remote support tools can see it.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('Default', 'AlwaysAskYesNo', 'AlwaysAskPassword', 'NeverAsk')]
        [string]$Administrator = 'Default',

        [ValidateSet('AskPassword', 'Deny')]
        [string]$StandardUser = 'AskPassword',

        [switch]$NormalDesktop
    )

    $path = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System'
    # Values 1 and 2 use the protected desktop whatever the other setting says. Values 3 and 4 do not.
    $prompt = switch ($Administrator) {
        'Default' { 5 }
        'AlwaysAskYesNo' { if ($NormalDesktop) { 4 } else { 2 } }
        'AlwaysAskPassword' { if ($NormalDesktop) { 3 } else { 1 } }
        'NeverAsk' { 0 }
    }
    $needsRestart = (Get-ItemProperty -LiteralPath $path).EnableLUA -eq 0
    $values = @{ EnableLUA = 1; ConsentPromptBehaviorAdmin = $prompt; ConsentPromptBehaviorUser = if ($StandardUser -eq 'Deny') { 0 } else { 3 }; PromptOnSecureDesktop = [int](-not $NormalDesktop) }
    foreach ($name in $values.Keys) { Set-ItemProperty -LiteralPath $path -Name $name -Value $values[$name] -Type DWord -ErrorAction Stop }
    [pscustomobject]@{ Administrator = $Administrator; StandardUser = $StandardUser; ProtectedDesktop = -not $NormalDesktop; RestartNeeded = $needsRestart }
}

function Disable-Uac {
    <#
    .SYNOPSIS
        Turns off User Account Control completely after the next restart.
    #>
    [CmdletBinding()]
    param()

    Set-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System' -Name EnableLUA -Value 0 -Type DWord -ErrorAction Stop
    'User Account Control is off after the next restart. To turn it on again, use the tool "Set User Account Control prompts".'
}

function Disable-DriveEncryption {
    <#
    .SYNOPSIS
        Turns off BitLocker for a drive and starts to decrypt it. Windows continues in the background.
    .PARAMETER DriveLetter
        Letter of the drive.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z]:?$', ErrorMessage = 'Enter one drive letter, such as C.')]
        [string]$DriveLetter
    )

    $drive = "$($DriveLetter.TrimEnd(':')):"
    if ("$((Get-BitLockerVolume -MountPoint $drive -ErrorAction Stop).VolumeStatus)" -eq 'FullyDecrypted') { throw "Drive $drive is not encrypted." }
    $null = Disable-BitLocker -MountPoint $drive -ErrorAction Stop
    Get-BitLockerVolume -MountPoint $drive | Select-Object MountPoint, @{ Name = 'Status'; Expression = { "$($_.VolumeStatus)" } }, EncryptionPercentage
}

function Set-CredSspProtection {
    <#
    .SYNOPSIS
        Sets how Remote Desktop and PowerShell treat computers that miss the CredSSP security fix from 2018.
    .PARAMETER Level
        Strict refuses them in both directions. Mitigated only refuses to connect to them. Vulnerable allows everything.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('Strict', 'Mitigated', 'Vulnerable')]
        [string]$Level = 'Strict'
    )

    $value = [array]::IndexOf(@('Strict', 'Mitigated', 'Vulnerable'), $Level)
    $subkey = 'SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System\CredSSP\Parameters'
    [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey($subkey).Dispose()
    Set-ItemProperty -LiteralPath "HKLM:\$subkey" -Name AllowEncryptionOracle -Value $value -Type DWord -ErrorAction Stop
    if ($Level -eq 'Vulnerable') { Write-Warning 'Install the updates on the other computer, and then set this back to Strict.' }
    [pscustomobject]@{ Level = $Level; RegistryValue = $value }
}

function Set-RemoteDesktopIdleLimit {
    <#
    .SYNOPSIS
        Disconnects Remote Desktop sessions that nobody uses for a while.
    .PARAMETER Minutes
        Time without activity before a session is disconnected, in minutes.
    #>
    [CmdletBinding()]
    param(
        [ValidateRange(1, 1440)]
        [int]$Minutes = 20
    )

    $subkey = 'SOFTWARE\Policies\Microsoft\Windows NT\Terminal Services'
    [Microsoft.Win32.Registry]::LocalMachine.CreateSubKey($subkey).Dispose()
    Set-ItemProperty -LiteralPath "HKLM:\$subkey" -Name MaxIdleTime -Value ($Minutes * 60000) -Type DWord -ErrorAction Stop
    [pscustomobject]@{ IdleLimitMinutes = (Get-ItemProperty -LiteralPath "HKLM:\$subkey").MaxIdleTime / 60000 }
}

function Add-PermissionAudit {
    <#
    .SYNOPSIS
        Records in the Security log when someone changes the permissions or the owner of important files or folders.
    .PARAMETER Path
        Files or folders to watch.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$Path
    )

    foreach ($itemPath in $Path) {
        $item = Get-Item -LiteralPath $itemPath -Force -ErrorAction Stop
        $inheritance = if ($item.PSIsContainer) { 'ContainerInherit, ObjectInherit' } else { 'None' }
        $rule = [Security.AccessControl.FileSystemAuditRule]::new([Security.Principal.SecurityIdentifier]'S-1-1-0', 'TakeOwnership, ChangePermissions', $inheritance, 'None', 'Success')
        $acl = Get-Acl -LiteralPath $item.FullName -Audit -ErrorAction Stop
        $acl.AddAuditRule($rule)
        Set-Acl -LiteralPath $item.FullName -AclObject $acl -ErrorAction Stop
        [pscustomobject]@{ Path = $item.FullName; AuditRules = (Get-Acl -LiteralPath $item.FullName -Audit).Audit.Count }
    }
    # Windows only writes these events when auditing of the file system is on. The identifier works in every language.
    $null = Invoke-NativeTool auditpol.exe '/set', '/subcategory:{0CCE921D-69AE-11D9-BED3-505054503030}', '/success:enable'
}

#endregion

#region 2. Tools: AD users and groups

function ConvertTo-LdapText {
    # Not in the menu. Escapes characters that have a meaning in an LDAP filter.
    param([string]$Text)
    $Text.Replace('\', '\5c').Replace('*', '\2a').Replace('(', '\28').Replace(')', '\29').Replace([string][char]0, '\00')
}

function Find-DirectoryUser {
    <#
    .SYNOPSIS
        Shows the main details of Active Directory users, found by part of a name, sign-in name or email address.
    .PARAMETER Name
        Start of the name, sign-in name or email address.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $properties = 'DisplayName', 'mail', 'Department', 'Title', 'LockedOut', 'PasswordExpired', 'PasswordLastSet', 'PasswordNeverExpires', 'AccountExpirationDate', 'LastLogonDate', 'MemberOf'
    $users = @(Get-ADUser @connection -LDAPFilter "(anr=$(ConvertTo-LdapText $Name))" -Properties $properties)
    if (-not $users.Count) { throw "No user matches $Name." }
    $users | Sort-Object SamAccountName | Select-Object SamAccountName, DisplayName, mail, Title, Department, Enabled, LockedOut, PasswordExpired, PasswordLastSet, PasswordNeverExpires, AccountExpirationDate, LastLogonDate,
    @{ Name = 'Groups'; Expression = { ($_.MemberOf -replace '^CN=(.*?)(?<!\\),.*$', '$1' | Sort-Object) -join ', ' } }, DistinguishedName
}

function Get-DirectoryUserReport {
    <#
    .SYNOPSIS
        Lists Active Directory users, or only those with a certain state such as locked or expired.
    .PARAMETER Status
        Which users to list.
    .PARAMETER Days
        For Inactive, days without a sign-in. For Expiring, days until the account expires.
    .PARAMETER SearchBase
        Only look below this organizational unit, such as OU=Staff,DC=contoso,DC=com.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('All', 'Disabled', 'Locked', 'Expired', 'Expiring', 'ExpiredPassword', 'PasswordNeverExpires', 'Inactive')]
        [string]$Status = 'All',

        [ValidateRange(1, 3650)]
        [int]$Days = 90,

        [string]$SearchBase,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    if ($SearchBase) { $connection.SearchBase = $SearchBase }
    $properties = 'DisplayName', 'LockedOut', 'PasswordExpired', 'PasswordLastSet', 'PasswordNeverExpires', 'AccountExpirationDate', 'LastLogonDate', 'WhenCreated'
    $users = if ($Status -eq 'All') { Get-ADUser @connection -Filter * -Properties $properties }
    else {
        $search = switch ($Status) {
            'Disabled' { @{ AccountDisabled = $true } }
            'Locked' { @{ LockedOut = $true } }
            'Expired' { @{ AccountExpired = $true } }
            'Expiring' { @{ AccountExpiring = $true; TimeSpan = [timespan]::FromDays($Days) } }
            'ExpiredPassword' { @{ PasswordExpired = $true } }
            'PasswordNeverExpires' { @{ PasswordNeverExpires = $true } }
            'Inactive' { @{ AccountInactive = $true; TimeSpan = [timespan]::FromDays($Days) } }
        }
        $found = @(Search-ADAccount @connection @search -UsersOnly)
        $connection.Remove('SearchBase')
        foreach ($user in $found) { Get-ADUser @connection -Identity $user.DistinguishedName -Properties $properties }
    }
    $users | Sort-Object SamAccountName | Select-Object SamAccountName, DisplayName, Enabled, LockedOut, PasswordExpired, PasswordLastSet, PasswordNeverExpires, AccountExpirationDate, LastLogonDate, WhenCreated, DistinguishedName
}

function Unlock-DirectoryUser {
    <#
    .SYNOPSIS
        Unlocks Active Directory users who entered a wrong password too often.
    .PARAMETER Identity
        Sign-in names. Leave blank to unlock everyone who is locked out.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [string[]]$Identity,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $users = if ($Identity) { foreach ($name in $Identity) { Get-ADUser @connection -Identity $name -Properties LockedOut } }
    else { Search-ADAccount @connection -LockedOut -UsersOnly }
    if (-not $users) { return 'No user is locked out.' }
    foreach ($user in $users) {
        if ($user.LockedOut) { Unlock-ADAccount @connection -Identity $user.DistinguishedName -Confirm:$false }
        [pscustomobject]@{ User = $user.SamAccountName; Result = if ($user.LockedOut) { 'Unlocked' } else { 'Was not locked' } }
    }
}

function Get-LockoutSource {
    <#
    .SYNOPSIS
        Shows which computer caused an Active Directory account to be locked out.
    .PARAMETER Identity
        Sign-in names. Leave blank for every lockout.
    .PARAMETER Hours
        How many hours to look back.
    .PARAMETER IncludeFailedLogon
        Also search every domain controller for the wrong passwords before each lockout. This is slower but often more exact.
    .PARAMETER WindowMinutes
        Minutes before each lockout to search for wrong passwords.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [string[]]$Identity,

        [ValidateRange(1, 8760)]
        [int]$Hours = 24,

        [switch]$IncludeFailedLogon,

        [ValidateRange(1, 1440)]
        [int]$WindowMinutes = 30,

        [string]$Server,

        [pscredential]$Credential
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

    $directoryParameters = Get-DirectoryConnection -Server $Server -Credential $Credential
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
}

function Reset-DirectoryPassword {
    <#
    .SYNOPSIS
        Sets a new password for an Active Directory user.
    .PARAMETER Identity
        Sign-in name of the user.
    .PARAMETER NewPassword
        New password. Leave blank to create a random one, which is shown once.
    .PARAMETER KeepPassword
        Do not ask the user to choose a new password at the next sign-in.
    .PARAMETER Unlock
        Also unlock the account.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Identity,

        [securestring]$NewPassword,

        [switch]$KeepPassword,

        [switch]$Unlock,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential -SingleController
    $user = Get-ADUser @connection -Identity $Identity
    $generated = if (-not $NewPassword) { New-RandomPassword -Length 20 }
    if ($generated) { $NewPassword = [Net.NetworkCredential]::new('', $generated).SecurePassword }
    Set-ADAccountPassword @connection -Identity $user.DistinguishedName -NewPassword $NewPassword -Reset -Confirm:$false
    # The password is already changed here, so a problem with the next steps must not hide it.
    $problems = @(
        if (-not $KeepPassword) { try { Set-ADUser @connection -Identity $user.DistinguishedName -ChangePasswordAtLogon $true -Confirm:$false } catch { "Change at next sign-in was not set: $($_.Exception.Message)" } }
        if ($Unlock) { try { Unlock-ADAccount @connection -Identity $user.DistinguishedName -Confirm:$false } catch { "The account was not unlocked: $($_.Exception.Message)" } }
    )
    [pscustomobject]@{ User = $user.SamAccountName; NewPassword = $generated ?? 'As entered'; Enabled = $user.Enabled; Problems = $problems -join ' ' }
}

function Reset-PasswordExpiry {
    <#
    .SYNOPSIS
        Makes the passwords of Active Directory users expire again.
    .PARAMETER Identity
        Sign-in names of the users.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$Identity,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    foreach ($name in $Identity) {
        $user = Get-ADUser @connection -Identity $name -Properties PasswordNeverExpires
        if ($user.PasswordNeverExpires) { Set-ADUser @connection -Identity $user.DistinguishedName -PasswordNeverExpires $false -Confirm:$false }
        [pscustomobject]@{ User = $user.SamAccountName; Changed = $user.PasswordNeverExpires }
    }
}

function Get-StaleDirectoryUser {
    # Not in the menu. Each user is returned once, under the first state that applies: Disabled, Expired, Inactive.
    param([hashtable]$Connection, [string]$SearchBase, [string[]]$Status, [int]$InactiveDays)

    $seen = @{}
    foreach ($state in 'Disabled', 'Expired', 'Inactive') {
        if ($state -notin $Status) { continue }
        $search = switch ($state) {
            'Disabled' { @{ AccountDisabled = $true } }
            'Expired' { @{ AccountExpired = $true } }
            'Inactive' { @{ AccountInactive = $true; TimeSpan = [timespan]::FromDays($InactiveDays) } }
        }
        foreach ($user in Search-ADAccount @Connection @search -SearchBase $SearchBase -UsersOnly) {
            if ($seen.ContainsKey($user.DistinguishedName)) { continue }
            $seen[$user.DistinguishedName] = $true
            [pscustomobject]@{ User = $user.SamAccountName; State = $state; LastLogonDate = $user.LastLogonDate; DistinguishedName = $user.DistinguishedName }
        }
    }
}

function Move-StaleDirectoryUser {
    <#
    .SYNOPSIS
        Moves disabled, expired or inactive users to another organizational unit.
    .PARAMETER SearchBase
        Organizational unit to look in, such as OU=Staff,DC=contoso,DC=com.
    .PARAMETER Status
        Which users to include.
    .PARAMETER InactiveDays
        Days without a sign-in before a user counts as inactive.
    .PARAMETER TargetPath
        Organizational unit to move them to.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SearchBase,

        [ValidateSet('Disabled', 'Expired', 'Inactive')]
        [string[]]$Status = @('Disabled', 'Expired', 'Inactive'),

        [ValidateRange(1, 3650)]
        [int]$InactiveDays = 90,

        [Parameter(Mandatory)]
        [string]$TargetPath,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $null = Get-ADObject @connection -Identity $TargetPath
    foreach ($user in Get-StaleDirectoryUser -Connection $connection -SearchBase $SearchBase -Status $Status -InactiveDays $InactiveDays) {
        if ($user.DistinguishedName.EndsWith(",$TargetPath", [StringComparison]::OrdinalIgnoreCase)) { continue }
        $result = try { Move-ADObject @connection -Identity $user.DistinguishedName -TargetPath $TargetPath -Confirm:$false; 'Moved' } catch { $_.Exception.Message }
        $user | Select-Object User, State, LastLogonDate, @{ Name = 'Result'; Expression = { $result } }, DistinguishedName
    }
}

function Remove-StaleDirectoryUser {
    <#
    .SYNOPSIS
        Deletes disabled, expired or inactive users from Active Directory.
    .PARAMETER SearchBase
        Organizational unit to look in, such as OU=Staff,DC=contoso,DC=com.
    .PARAMETER Status
        Which users to delete.
    .PARAMETER InactiveDays
        Days without a sign-in before a user counts as inactive.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SearchBase,

        [Parameter(Mandatory)]
        [ValidateSet('Disabled', 'Expired', 'Inactive')]
        [string[]]$Status,

        [ValidateRange(1, 3650)]
        [int]$InactiveDays = 90,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    foreach ($user in Get-StaleDirectoryUser -Connection $connection -SearchBase $SearchBase -Status $Status -InactiveDays $InactiveDays) {
        $result = try { Remove-ADUser @connection -Identity $user.DistinguishedName -Confirm:$false; 'Deleted' } catch { $_.Exception.Message }
        $user | Select-Object User, State, LastLogonDate, @{ Name = 'Result'; Expression = { $result } }, DistinguishedName
    }
}

function Remove-DepartedUser {
    <#
    .SYNOPSIS
        Removes the home folders, Exchange Server mailbox and account of a user who left.
    .PARAMETER Identity
        Sign-in name of the user.
    .PARAMETER UserDataRoot
        Folders that hold one subfolder per user, such as \\server\home. The user's subfolder is deleted.
    .PARAMETER DisableMailbox
        Disconnect the mailbox. Run the toolbox in the Exchange Management Shell for this.
    .PARAMETER RemoveAccount
        Delete the account. Without this, it is only disabled.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Identity,

        [string[]]$UserDataRoot,

        [switch]$DisableMailbox,

        [switch]$RemoveAccount,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $user = Get-ADUser @connection -Identity $Identity
    if (-not $user.SamAccountName.Trim('. ')) { throw 'The sign-in name of this user cannot be used as a folder name.' }
    # Check everything before the first change.
    $folders = foreach ($root in $UserDataRoot) {
        $item = Get-Item -LiteralPath $root -ErrorAction Stop
        if ($item -isnot [IO.DirectoryInfo]) { throw "$root is not a folder." }
        $folder = Join-Path $item.FullName $user.SamAccountName
        if (Test-Path -LiteralPath $folder) { $folder }
    }
    if ($DisableMailbox) {
        if (-not (Get-Command Disable-Mailbox -ErrorAction SilentlyContinue)) { throw 'The Exchange commands are missing. Run the toolbox in the Exchange Management Shell.' }
        $null = Get-Mailbox -Identity $user.DistinguishedName -ErrorAction Stop
    }

    $done = [Collections.Generic.List[string]]::new()
    try {
        Disable-ADAccount @connection -Identity $user.DistinguishedName -Confirm:$false
        $done.Add('Disabled the account')
        if ($DisableMailbox) { Disable-Mailbox -Identity $user.DistinguishedName -Confirm:$false -ErrorAction Stop; $done.Add('Disconnected the mailbox') }
        foreach ($folder in $folders) { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction Stop; $done.Add("Deleted $folder") }
        if ($RemoveAccount) { Remove-ADUser @connection -Identity $user.DistinguishedName -Confirm:$false; $done.Add('Deleted the account') }
    }
    catch { throw "$($_.Exception.Message) Finished before the error: $($done -join ', ')." }
    [pscustomobject]@{ User = $user.SamAccountName; Steps = $done -join [Environment]::NewLine }
}

function Set-HomeFolder {
    <#
    .SYNOPSIS
        Sets the home folder of Active Directory users to a subfolder with their sign-in name.
    .PARAMETER Identity
        Sign-in names of the users.
    .PARAMETER HomeRoot
        Shared folder that holds the home folders, such as \\server\home.
    .PARAMETER HomeDrive
        Drive letter for the home folder.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$Identity,

        [Parameter(Mandatory)]
        [string]$HomeRoot,

        [ValidatePattern('^[A-Za-z]:$', ErrorMessage = 'Enter a drive letter and a colon, such as H:.')]
        [string]$HomeDrive = 'H:',

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    foreach ($name in $Identity) {
        $user = Get-ADUser @connection -Identity $name -Properties HomeDirectory
        $folder = '{0}\{1}' -f $HomeRoot.TrimEnd('\'), $user.SamAccountName
        Set-ADUser @connection -Identity $user.DistinguishedName -HomeDirectory $folder -HomeDrive $HomeDrive -Confirm:$false
        [pscustomobject]@{ User = $user.SamAccountName; Drive = $HomeDrive; HomeFolder = $folder; Before = $user.HomeDirectory }
    }
}

function Find-DuplicateAddress {
    <#
    .SYNOPSIS
        Finds every account, group and contact in the forest that uses an email address or sign-in name.
    .PARAMETER Address
        Address to look for, such as john@contoso.com.
    .PARAMETER Contains
        Also find addresses that only contain this text.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Address,

        [switch]$Contains,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $text = ConvertTo-LdapText $Address
    $value = if ($Contains) { "*$text*" } else { $text }
    $prefixed = if ($Contains) { "*$text*" } else { "*:$text" }
    $names = @{ userPrincipalName = $value; mail = $value; proxyAddresses = $prefixed; targetAddress = $prefixed; 'msRTCSIP-PrimaryUserAddress' = $prefixed }
    # A directory without Exchange or Skype for Business does not know every attribute and would refuse the search.
    $schema = (Get-ADRootDSE @connection).schemaNamingContext
    $known = foreach ($name in $names.Keys) { if (Get-ADObject @connection -SearchBase $schema -LDAPFilter "(lDAPDisplayName=$name)") { $name } }
    $filter = '(&(|(objectClass=user)(objectClass=group)(objectClass=contact))(|{0}))' -f (($known | ForEach-Object { "($_=$($names[$_]))" }) -join '')
    foreach ($domain in (Get-ADForest @connection).Domains) {
        $connection.Server = $domain
        foreach ($item in Get-ADObject @connection -LDAPFilter $filter -Properties (@($known) + 'displayName')) {
            $found = foreach ($name in $known) { foreach ($entry in $item.$name) { if ("$entry".Contains($Address, [StringComparison]::OrdinalIgnoreCase)) { "${name}: $entry" } } }
            [pscustomobject]@{ Domain = $domain; Name = $item.displayName ?? $item.Name; Type = $item.ObjectClass; UsedIn = $found -join '; '; DistinguishedName = $item.DistinguishedName }
        }
    }
}

function Test-DirectoryCredential {
    <#
    .SYNOPSIS
        Checks whether a user name and password are correct, by signing in to a domain controller.
    .PARAMETER DomainController
        Domain controller or domain to ask.
    .PARAMETER TestCredential
        User name and password to check.
    .PARAMETER UseSsl
        Use an encrypted LDAPS connection on port 636.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$DomainController,

        [Parameter(Mandatory)]
        [pscredential]$TestCredential,

        [switch]$UseSsl
    )

    Add-Type -AssemblyName System.DirectoryServices.Protocols
    $port = if ($UseSsl) { 636 } else { 389 }
    $client = [DirectoryServices.Protocols.LdapConnection]::new([DirectoryServices.Protocols.LdapDirectoryIdentifier]::new($DomainController, $port, $false, $false))
    try {
        $client.AuthType = 'Negotiate'
        $client.Credential = $TestCredential.GetNetworkCredential()
        $client.SessionOptions.SecureSocketLayer = [bool]$UseSsl
        $message = try { $client.Bind(); $null } catch { $_.Exception.GetBaseException().Message }
        [pscustomobject]@{ User = $TestCredential.UserName; Server = "${DomainController}:$port"; Correct = -not $message; Error = $message }
    }
    finally { $client.Dispose() }
}

function Get-GroupMemberReport {
    <#
    .SYNOPSIS
        Lists the members of Active Directory groups, including members of groups inside them.
    .PARAMETER Group
        Names of the groups. Leave blank for all groups, which can take long.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [string[]]$Group,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $groups = if ($Group) { foreach ($name in $Group) { Get-ADGroup @connection -Identity $name } } else { Get-ADGroup @connection -Filter * }
    foreach ($item in $groups) {
        try { $members = @(Get-ADGroupMember @connection -Identity $item.DistinguishedName -Recursive) }
        catch { Write-Error "$($item.Name): $($_.Exception.Message)"; continue }
        if (-not $members.Count) { [pscustomobject]@{ Group = $item.Name; Member = '(empty)'; SamAccountName = $null; Type = $null; DistinguishedName = $null } }
        foreach ($member in $members) {
            [pscustomobject]@{ Group = $item.Name; Member = $member.Name; SamAccountName = $member.SamAccountName; Type = $member.ObjectClass; DistinguishedName = $member.DistinguishedName }
        }
    }
}

function Copy-GroupMembership {
    <#
    .SYNOPSIS
        Adds users to every group that another user is a member of.
    .PARAMETER SourceUser
        Sign-in name of the user to copy from.
    .PARAMETER DestinationUser
        Sign-in names of the users to add to the same groups.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SourceUser,

        [Parameter(Mandatory)]
        [string[]]$DestinationUser,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $groups = @(Get-ADPrincipalGroupMembership @connection -Identity $SourceUser)
    foreach ($name in $DestinationUser) {
        $user = Get-ADUser @connection -Identity $name
        $current = @(Get-ADPrincipalGroupMembership @connection -Identity $user.DistinguishedName).DistinguishedName
        foreach ($group in $groups | Where-Object DistinguishedName -NotIn $current) {
            $result = try { Add-ADGroupMember @connection -Identity $group.DistinguishedName -Members $user.DistinguishedName -Confirm:$false; 'Added' } catch { $_.Exception.Message }
            [pscustomobject]@{ User = $user.SamAccountName; Group = $group.Name; Result = $result }
        }
    }
}

function Get-GroupObjectPermission {
    <#
    .SYNOPSIS
        Shows who has rights on Active Directory groups, such as changing their members.
    .PARAMETER Group
        Names of the groups.
    .PARAMETER IncludeInherited
        Also show rights that come from the organizational unit.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$Group,

        [switch]$IncludeInherited,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    foreach ($name in $Group) {
        $item = Get-ADGroup @connection -Identity $name -Properties nTSecurityDescriptor
        foreach ($access in $item.nTSecurityDescriptor.Access) {
            if ($access.IsInherited -and -not $IncludeInherited) { continue }
            [pscustomobject]@{ Group = $item.Name; Identity = "$($access.IdentityReference)"; Rights = "$($access.ActiveDirectoryRights)"; Access = "$($access.AccessControlType)"; Inherited = $access.IsInherited; AppliesTo = $access.ObjectType }
        }
    }
}

function Get-FolderAccessMember {
    <#
    .SYNOPSIS
        Lists the people who have access to a folder, including the members of its Active Directory groups.
    .PARAMETER Path
        Folders or files to check.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$Path,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    foreach ($itemPath in $Path) {
        foreach ($access in (Get-Acl -LiteralPath $itemPath -ErrorAction Stop).Access) {
            $row = [ordered]@{ Path = $itemPath; Access = "$($access.AccessControlType)"; Rights = "$($access.FileSystemRights)"; Through = "$($access.IdentityReference)"; User = $null; Name = $null; Enabled = $null }
            $sid = try { $access.IdentityReference.Translate([Security.Principal.SecurityIdentifier]).Value } catch { $null }
            # Only domain accounts have members to look up. Built-in ones are shown as they are.
            $account = if ($sid -like 'S-1-5-21-*') { Get-ADObject @connection -LDAPFilter "(objectSid=$sid)" -Properties sAMAccountName, displayName, userAccountControl }
            $members = if ($account.ObjectClass -eq 'group') {
                foreach ($member in Get-ADGroupMember @connection -Identity $account.DistinguishedName -Recursive) { Get-ADObject @connection -Identity $member.DistinguishedName -Properties sAMAccountName, displayName, userAccountControl }
            }
            else { $account }
            if (-not $members) { [pscustomobject]$row; continue }
            foreach ($member in $members) {
                $row.User = $member.sAMAccountName
                $row.Name = $member.displayName
                $row.Enabled = if ($null -ne $member.userAccountControl) { -not ($member.userAccountControl -band 2) }
                [pscustomobject]$row
            }
        }
    }
}

#endregion

#region 2. Tools: AD structure

function Get-DeletedObject {
    <#
    .SYNOPSIS
        Lists deleted Active Directory objects that can still be restored.
    .PARAMETER Name
        Only list objects whose name starts with this.
    .PARAMETER Days
        How many days to look back.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [string]$Name,

        [ValidateRange(1, 3650)]
        [int]$Days = 30,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $filter = '(&(isDeleted=TRUE)(!(name=Deleted Objects)){0})' -f $(if ($Name) { "(name=$(ConvertTo-LdapText $Name)*)" })
    Get-ADObject @connection -LDAPFilter $filter -IncludeDeletedObjects -Properties lastKnownParent, whenChanged, sAMAccountName |
        Where-Object whenChanged -GE (Get-Date).AddDays(-$Days) | Sort-Object whenChanged -Descending |
        Select-Object @{ Name = 'Name'; Expression = { ($_.Name -split "`n")[0] } }, sAMAccountName, ObjectClass, @{ Name = 'Deleted'; Expression = { $_.whenChanged } }, lastKnownParent, ObjectGUID
}

function Restore-DeletedObject {
    <#
    .SYNOPSIS
        Restores deleted Active Directory objects to the place where they were.
    .PARAMETER ObjectGuid
        ObjectGUID values from the list of deleted objects.
    .PARAMETER TargetPath
        Organizational unit to restore to. Leave blank for the original place.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [guid[]]$ObjectGuid,

        [string]$TargetPath,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    if ($TargetPath) { $connection.TargetPath = $TargetPath }
    foreach ($id in $ObjectGuid) { Restore-ADObject @connection -Identity $id -Confirm:$false -PassThru | Select-Object Name, ObjectClass, DistinguishedName }
}

function New-OrganizationalUnit {
    <#
    .SYNOPSIS
        Creates an organizational unit in Active Directory.
    .PARAMETER Name
        Name of the new unit.
    .PARAMETER Path
        Where to create it, such as OU=Paris,DC=contoso,DC=com. Leave blank for the top of the domain.
    .PARAMETER Description
        Description of the unit.
    .PARAMETER Unprotected
        Do not protect the unit against accidental deletion.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [string]$Path,

        [string]$Description,

        [switch]$Unprotected,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $options = @{ Name = $Name; ProtectedFromAccidentalDeletion = -not $Unprotected }
    if ($Path) { $options.Path = $Path }
    if ($Description) { $options.Description = $Description }
    New-ADOrganizationalUnit @connection @options -PassThru | Select-Object Name, DistinguishedName
}

function Remove-OrganizationalUnit {
    <#
    .SYNOPSIS
        Deletes an organizational unit, even if it is protected against accidental deletion.
    .PARAMETER Identity
        Full name of the unit, such as OU=Old,DC=contoso,DC=com.
    .PARAMETER IncludeContent
        Also delete everything inside it. Without this, a unit that is not empty is kept.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Identity,

        [switch]$IncludeContent,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential -SingleController
    $unit = Get-ADOrganizationalUnit @connection -Identity $Identity -Properties ProtectedFromAccidentalDeletion
    $count = @(Get-ADObject @connection -Filter * -SearchBase $unit.DistinguishedName).Count - 1
    if ($count -gt 0 -and -not $IncludeContent) { throw "$Identity contains $count objects. Choose to include the content, or move them first." }
    $deleted = $false
    try {
        if ($unit.ProtectedFromAccidentalDeletion) { Set-ADOrganizationalUnit @connection -Identity $unit.ObjectGUID -ProtectedFromAccidentalDeletion $false -Confirm:$false }
        Remove-ADOrganizationalUnit @connection -Identity $unit.ObjectGUID -Recursive:$IncludeContent -Confirm:$false
        $deleted = $true
    }
    finally {
        if ($unit.ProtectedFromAccidentalDeletion -and -not $deleted) {
            try { Set-ADOrganizationalUnit @connection -Identity $unit.ObjectGUID -ProtectedFromAccidentalDeletion $true -Confirm:$false }
            catch { Write-Warning "The unit was not deleted, but its protection could not be turned on again: $($_.Exception.Message)" }
        }
    }
    [pscustomobject]@{ Deleted = $unit.DistinguishedName; ObjectsInside = $count }
}

function Move-DirectoryObject {
    <#
    .SYNOPSIS
        Moves users, computers or groups to another organizational unit.
    .PARAMETER Name
        Sign-in names, computer names or full names of the objects.
    .PARAMETER TargetPath
        Organizational unit to move them to, such as OU=Paris,DC=contoso,DC=com.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$Name,

        [Parameter(Mandatory)]
        [string]$TargetPath,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    foreach ($item in $Name) {
        $text = ConvertTo-LdapText $item
        $found = @(if ($item -match '^(CN|OU)=') { Get-ADObject @connection -Identity $item } else { Get-ADObject @connection -LDAPFilter "(|(sAMAccountName=$text)(sAMAccountName=$text$))" })
        if ($found.Count -ne 1) { Write-Error "$item matches $($found.Count) objects, so nothing was moved."; continue }
        Move-ADObject @connection -Identity $found[0].ObjectGUID -TargetPath $TargetPath -Confirm:$false -PassThru | Select-Object Name, ObjectClass, @{ Name = 'Before'; Expression = { $found[0].DistinguishedName } }, @{ Name = 'Now'; Expression = { $_.DistinguishedName } }
    }
}

function Get-DirectorySite {
    <#
    .SYNOPSIS
        Lists the Active Directory sites with their subnets and domain controllers.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $subnets = @(Get-ADReplicationSubnet @connection -Filter * -Properties Site)
    $servers = @(Get-ADDomainController @connection -Filter *)
    foreach ($site in Get-ADReplicationSite @connection -Filter * -Properties Description, Location) {
        [pscustomobject]@{
            Site = $site.Name; Description = $site.Description; Location = $site.Location
            Subnets = @($subnets | Where-Object Site -EQ $site.DistinguishedName).Name -join ', '; DomainControllers = @($servers | Where-Object Site -EQ $site.Name).Name -join ', '
        }
    }
}

function New-DirectorySite {
    <#
    .SYNOPSIS
        Creates an Active Directory site.
    .PARAMETER Name
        Name of the new site.
    .PARAMETER Description
        Description of the site.
    .PARAMETER SiteLink
        Site link that connects it to the other sites.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [string]$Description,

        [string]$SiteLink = 'DEFAULTIPSITELINK',

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $options = @{ Name = $Name }
    if ($Description) { $options.Description = $Description }
    $link = Get-ADReplicationSiteLink @connection -Identity $SiteLink
    $site = New-ADReplicationSite @connection @options -PassThru
    Set-ADReplicationSiteLink @connection -Identity $link.DistinguishedName -SitesIncluded @{ Add = $site.DistinguishedName } -Confirm:$false
    [pscustomobject]@{ Site = $site.Name; SiteLink = $link.Name; DistinguishedName = $site.DistinguishedName }
}

function Set-DirectorySite {
    <#
    .SYNOPSIS
        Renames an Active Directory site or changes its description or location.
    .PARAMETER Name
        Current name of the site.
    .PARAMETER NewName
        New name of the site.
    .PARAMETER Description
        New description.
    .PARAMETER Location
        New location, such as France/Paris.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [string]$NewName,

        [string]$Description,

        [string]$Location,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential -SingleController
    $site = Get-ADReplicationSite @connection -Identity $Name
    if ($NewName -and @(Get-ADReplicationSite @connection -Filter *).Name -contains $NewName) { throw "There is already a site named $NewName." }
    $replace = @{}
    if ($Description) { $replace.description = $Description }
    if ($Location) { $replace.location = $Location }
    if (-not $replace.Count -and -not $NewName) { throw 'Enter a new name, description or location.' }
    if ($replace.Count) { Set-ADObject @connection -Identity $site.ObjectGUID -Replace $replace -Confirm:$false }
    if ($NewName) { Rename-ADObject @connection -Identity $site.ObjectGUID -NewName $NewName -Confirm:$false }
    Get-ADObject @connection -Identity $site.ObjectGUID -Properties description, location | Select-Object Name, description, location
}

function Get-SiteLink {
    <#
    .SYNOPSIS
        Lists the links between Active Directory sites with their cost and replication interval.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    Get-ADReplicationSiteLink @connection -Filter * -Properties Cost, ReplicationFrequencyInMinutes, SitesIncluded, ReplicationSchedule |
        Select-Object Name, Cost, @{ Name = 'IntervalMinutes'; Expression = { $_.ReplicationFrequencyInMinutes } }, @{ Name = 'Sites'; Expression = { ($_.SitesIncluded -replace '^CN=(.*?),.*$', '$1') -join ', ' } }, @{ Name = 'LimitedHours'; Expression = { [bool]$_.ReplicationSchedule } }
}

function Set-SiteLink {
    <#
    .SYNOPSIS
        Sets the cost, interval or hours of replication between Active Directory sites.
    .PARAMETER Name
        Name of the site link.
    .PARAMETER Cost
        Cost of the link. Windows prefers the lowest total.
    .PARAMETER IntervalMinutes
        Minutes between replications.
    .PARAMETER StartHour
        Hour of the day when replication may start. Enter an end hour too.
    .PARAMETER EndHour
        Hour of the day when replication must stop.
    .PARAMETER AllDay
        Remove the limit on the hours.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [string]$Name = 'DEFAULTIPSITELINK',

        [ValidateRange(1, 99999)]
        [Nullable[int]]$Cost,

        [ValidateRange(15, 10080)]
        [Nullable[int]]$IntervalMinutes,

        [ValidateRange(0, 23)]
        [Nullable[int]]$StartHour,

        [ValidateRange(0, 23)]
        [Nullable[int]]$EndHour,

        [switch]$AllDay,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $options = @{}
    if ($null -ne $Cost) { $options.Cost = $Cost }
    if ($null -ne $IntervalMinutes) { $options.ReplicationFrequencyInMinutes = $IntervalMinutes }
    if (($null -eq $StartHour) -ne ($null -eq $EndHour)) { throw 'Enter both a start hour and an end hour.' }
    if ($AllDay) { $options.Clear = 'schedule' }
    elseif ($null -ne $StartHour) {
        if ($EndHour -le $StartHour) { throw 'The end hour must be later than the start hour.' }
        $options.ReplicationSchedule = [DirectoryServices.ActiveDirectory.ActiveDirectorySchedule]::new()
        $options.ReplicationSchedule.SetDailySchedule($StartHour, 'Zero', $EndHour, 'Zero')
    }
    if (-not $options.Count) { throw 'Enter at least one value to change.' }
    Set-ADReplicationSiteLink @connection -Identity $Name @options -Confirm:$false
    Get-SiteLink -Server $Server -Credential $Credential | Where-Object Name -EQ $Name
}

function New-DirectorySubnet {
    <#
    .SYNOPSIS
        Adds a network to an Active Directory site.
    .PARAMETER Subnet
        Network with its prefix length, such as 10.1.0.0/16.
    .PARAMETER Site
        Name of the site.
    .PARAMETER Description
        Description of the subnet.
    .PARAMETER Location
        Location, such as France/Paris.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[0-9a-fA-F:.]+/\d{1,3}$', ErrorMessage = 'Enter a subnet, such as 10.1.0.0/16.')]
        [string]$Subnet,

        [Parameter(Mandatory)]
        [string]$Site,

        [string]$Description,

        [string]$Location,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $options = @{ Name = $Subnet; Site = $Site }
    if ($Description) { $options.Description = $Description }
    if ($Location) { $options.Location = $Location }
    New-ADReplicationSubnet @connection @options -PassThru | Select-Object Name, Site, Location
}

function Set-DirectorySubnet {
    <#
    .SYNOPSIS
        Moves an Active Directory subnet to another site or changes its description or location.
    .PARAMETER Subnet
        Network with its prefix length, such as 10.1.0.0/16.
    .PARAMETER Site
        New site.
    .PARAMETER Description
        New description.
    .PARAMETER Location
        New location.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[0-9a-fA-F:.]+/\d{1,3}$', ErrorMessage = 'Enter a subnet, such as 10.1.0.0/16.')]
        [string]$Subnet,

        [string]$Site,

        [string]$Description,

        [string]$Location,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $options = @{}
    if ($Site) { $options.Site = $Site }
    if ($Description) { $options.Description = $Description }
    if ($Location) { $options.Location = $Location }
    if (-not $options.Count) { throw 'Enter at least one value to change.' }
    Set-ADReplicationSubnet @connection -Identity $Subnet @options -Confirm:$false -PassThru | Select-Object Name, Site, Location
}

function Remove-DirectorySubnet {
    <#
    .SYNOPSIS
        Deletes a subnet from Active Directory.
    .PARAMETER Subnet
        Network with its prefix length, such as 10.1.0.0/16.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[0-9a-fA-F:.]+/\d{1,3}$', ErrorMessage = 'Enter a subnet, such as 10.1.0.0/16.')]
        [string]$Subnet,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    Remove-ADReplicationSubnet @connection -Identity $Subnet -Confirm:$false
    "$Subnet was deleted."
}

#endregion

#region 2. Tools: AD computers

function Invoke-WindowsPowerShell {
    # Not in the menu. Runs commands that only exist in Windows PowerShell 5.1.
    param([scriptblock]$ScriptBlock, [object[]]$ArgumentList)

    $session = New-PSSession -UseWindowsPowerShell -ErrorAction Stop
    try { Invoke-Command -Session $session -ScriptBlock $ScriptBlock -ArgumentList $ArgumentList -ErrorAction Stop }
    finally { Remove-PSSession -Session $session }
}

function Join-ComputerToDomain {
    <#
    .SYNOPSIS
        Joins a Windows computer to an Active Directory domain, or moves it from one domain to another.
    .PARAMETER DomainName
        Domain to join.
    .PARAMETER Credential
        Account that may join computers to the domain.
    .PARAMETER CurrentDomainCredential
        Account of the current domain, if the computer is moving from another one.
    .PARAMETER OUPath
        Organizational unit for the computer, such as OU=PCs,DC=contoso,DC=com.
    .PARAMETER DomainController
        Domain controller to use, such as DC1.contoso.com.
    .PARAMETER ComputerName
        Computer to change. Leave blank for this computer.
    .PARAMETER LocalCredential
        Administrator account of the remote computer, if it is not your own.
    .PARAMETER Restart
        Restart the computer now to finish.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$DomainName,

        [Parameter(Mandatory)]
        [pscredential]$Credential,

        [pscredential]$CurrentDomainCredential,

        [string]$OUPath,

        [string]$DomainController,

        [string]$ComputerName,

        [pscredential]$LocalCredential,

        [switch]$Restart
    )

    $options = @{ DomainName = $DomainName; Credential = $Credential }
    if ($CurrentDomainCredential) { $options.UnjoinDomainCredential = $CurrentDomainCredential }
    if ($OUPath) { $options.OUPath = $OUPath }
    if ($DomainController) { $options.Server = $DomainController }
    if ($LocalCredential) { $options.LocalCredential = $LocalCredential }
    # An unreadable result would hide a failed join, so ask for the result object.
    $options.PassThru = $true
    $options.Force = $true
    $options.Restart = [bool]$Restart
    if ($ComputerName) { $options.ComputerName = $ComputerName }
    foreach ($result in Invoke-WindowsPowerShell -ArgumentList $options -ScriptBlock { param($Options) Add-Computer @Options -ErrorAction Stop }) {
        [pscustomobject]@{ ComputerName = $result.ComputerName; Succeeded = $result.HasSucceeded; RestartNeeded = -not $Restart }
    }
}

function Join-ComputerToWorkgroup {
    <#
    .SYNOPSIS
        Removes a Windows computer from its domain and puts it in a workgroup.
    .PARAMETER WorkgroupName
        Name of the workgroup.
    .PARAMETER Credential
        Account of the domain that may remove computers.
    .PARAMETER ComputerName
        Computer to change. Leave blank for this computer.
    .PARAMETER LocalCredential
        Administrator account of the remote computer, if it is not your own.
    .PARAMETER Restart
        Restart the computer now to finish.
    #>
    [CmdletBinding()]
    param(
        [string]$WorkgroupName = 'WORKGROUP',

        [pscredential]$Credential,

        [string]$ComputerName,

        [pscredential]$LocalCredential,

        [switch]$Restart
    )

    $options = @{ WorkgroupName = $WorkgroupName }
    if ($Credential) { $options.Credential = $Credential }
    if ($LocalCredential) { $options.LocalCredential = $LocalCredential }
    # An unreadable result would hide a failed join, so ask for the result object.
    $options.PassThru = $true
    $options.Force = $true
    $options.Restart = [bool]$Restart
    if ($ComputerName) { $options.ComputerName = $ComputerName }
    foreach ($result in Invoke-WindowsPowerShell -ArgumentList $options -ScriptBlock { param($Options) Add-Computer @Options -ErrorAction Stop }) {
        [pscustomobject]@{ ComputerName = $result.ComputerName; Succeeded = $result.HasSucceeded; RestartNeeded = -not $Restart }
    }
}

function Test-DomainTrust {
    <#
    .SYNOPSIS
        Checks whether this computer can still prove its identity to its domain.
    .PARAMETER DomainController
        Domain controller to use. Leave blank to let Windows choose.
    #>
    [CmdletBinding()]
    param(
        [string]$DomainController
    )

    if (-not (Get-CimInstance -ClassName Win32_ComputerSystem).PartOfDomain) { throw 'This computer is not in a domain.' }
    $options = @{}
    if ($DomainController) { $options.Server = $DomainController }
    $trusted = Invoke-WindowsPowerShell -ArgumentList $options -ScriptBlock { param($Options) Test-ComputerSecureChannel @Options -ErrorAction Stop }
    [pscustomobject]@{ ComputerName = $env:COMPUTERNAME; TrustWorks = $trusted; Advice = if (-not $trusted) { 'Use the tool "Repair the trust with the domain".' } }
}

function Repair-DomainTrust {
    <#
    .SYNOPSIS
        Repairs the error "The trust relationship between this workstation and the primary domain failed".
    .PARAMETER DomainController
        Domain controller to use. Leave blank to let Windows choose.
    .PARAMETER Credential
        Account that may reset the computer account.
    #>
    [CmdletBinding()]
    param(
        [string]$DomainController,

        [pscredential]$Credential
    )

    if (-not (Get-CimInstance -ClassName Win32_ComputerSystem).PartOfDomain) { throw 'This computer is not in a domain.' }
    $options = @{ Repair = $true }
    if ($DomainController) { $options.Server = $DomainController }
    if ($Credential) { $options.Credential = $Credential }
    [pscustomobject]@{ ComputerName = $env:COMPUTERNAME; TrustWorks = Invoke-WindowsPowerShell -ArgumentList $options -ScriptBlock { param($Options) Test-ComputerSecureChannel @Options -ErrorAction Stop } }
}

function Test-RemoteSignIn {
    <#
    .SYNOPSIS
        Checks whether an account can sign in to computers over PowerShell remoting.
    .PARAMETER ComputerName
        Computers to check.
    .PARAMETER Credential
        Account to check.
    .PARAMETER UseSsl
        Connect over HTTPS.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$ComputerName,

        [Parameter(Mandatory)]
        [pscredential]$Credential,

        [switch]$UseSsl
    )

    foreach ($computer in $ComputerName) {
        $row = [ordered]@{ ComputerName = $computer; SignedIn = $false; RemoteName = $null; PowerShell = $null; Error = $null }
        try {
            $remote = Invoke-Command -ComputerName $computer -Credential $Credential -UseSSL:$UseSsl -ErrorAction Stop -ScriptBlock { [Environment]::MachineName; "$($PSVersionTable.PSVersion)" }
            $row.SignedIn = $true
            $row.RemoteName, $row.PowerShell = $remote
        }
        catch { $row.Error = $_.Exception.Message }
        [pscustomobject]$row
    }
}

#endregion

#region 2. Tools: AD domain controllers

function Get-DomainControllerList {
    <#
    .SYNOPSIS
        Lists the domain controllers of a domain.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    Get-ADDomainController @connection -Filter * | Sort-Object HostName | Select-Object HostName, Site, IPv4Address, OperatingSystem, IsGlobalCatalog, IsReadOnly, @{ Name = 'Roles'; Expression = { $_.OperationMasterRoles -join ', ' } }
}

function Get-FsmoRole {
    <#
    .SYNOPSIS
        Shows which domain controllers hold the five special roles of the forest and the domain.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $forest = Get-ADForest @connection
    $domain = Get-ADDomain @connection
    [pscustomobject]@{ SchemaMaster = $forest.SchemaMaster; DomainNamingMaster = $forest.DomainNamingMaster; PDCEmulator = $domain.PDCEmulator; RIDMaster = $domain.RIDMaster; InfrastructureMaster = $domain.InfrastructureMaster }
}

function Move-FsmoRole {
    <#
    .SYNOPSIS
        Moves special roles to another domain controller. Both domain controllers must be running.
    .PARAMETER DomainController
        Domain controller that gets the roles.
    .PARAMETER Role
        Roles to move.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$DomainController,

        [Parameter(Mandatory)]
        [ValidateSet('SchemaMaster', 'DomainNamingMaster', 'PDCEmulator', 'RIDMaster', 'InfrastructureMaster')]
        [string[]]$Role,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $target = Get-ADDomainController @connection -Identity $DomainController
    Move-ADDirectoryServerOperationMasterRole @connection -Identity $target.Name -OperationMasterRole $Role -Confirm:$false
    Get-ADDomainController @connection -Identity $target.HostName | Select-Object HostName, @{ Name = 'Roles'; Expression = { $_.OperationMasterRoles -join ', ' } }
}

function Invoke-FsmoSeizure {
    <#
    .SYNOPSIS
        Takes special roles from a domain controller that is lost for good.
    .PARAMETER DomainController
        Domain controller that gets the roles.
    .PARAMETER Role
        Roles to move.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$DomainController,

        [Parameter(Mandatory)]
        [ValidateSet('SchemaMaster', 'DomainNamingMaster', 'PDCEmulator', 'RIDMaster', 'InfrastructureMaster')]
        [string[]]$Role,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $target = Get-ADDomainController @connection -Identity $DomainController
    Move-ADDirectoryServerOperationMasterRole @connection -Identity $target.Name -OperationMasterRole $Role -Force -Confirm:$false
    Get-ADDomainController @connection -Identity $target.HostName | Select-Object HostName, @{ Name = 'Roles'; Expression = { $_.OperationMasterRoles -join ', ' } }
}

function Get-ReplicationStatus {
    <#
    .SYNOPSIS
        Shows when each domain controller last received changes from its partners.
    .PARAMETER OnlyProblems
        Only show partners with a failed replication.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [switch]$OnlyProblems,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $domain = (Get-ADDomain @connection).DNSRoot
    # This command names its server parameter differently from the others.
    $options = @{ Target = $domain; Scope = 'Domain' }
    if ($connection.Server) { $options.EnumerationServer = $connection.Server }
    if ($connection.Credential) { $options.Credential = $connection.Credential }
    Get-ADReplicationPartnerMetadata @options | Where-Object { -not $OnlyProblems -or $_.LastReplicationResult -ne 0 } |
        Select-Object @{ Name = 'Receives'; Expression = { ($_.Server -split '\.')[0] } }, @{ Name = 'From'; Expression = { $_.Partner -replace '^CN=NTDS Settings,CN=(.*?),.*$', '$1' } }, Partition, LastReplicationAttempt, LastReplicationSuccess,
        @{ Name = 'Result'; Expression = { if ($_.LastReplicationResult -eq 0) { 'OK' } else { [ComponentModel.Win32Exception]::new([int]$_.LastReplicationResult).Message } } }, ConsecutiveReplicationFailures
}

function Get-ReplicationDetail {
    <#
    .SYNOPSIS
        Runs one of the reports of repadmin, the replication tool of Windows Server.
    .PARAMETER Report
        Report to run.
    .PARAMETER DomainController
        Domain controller to ask. The default is all of them.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('Summary', 'Partners', 'Queue', 'LastBackup', 'Latency')]
        [string]$Report = 'Summary',

        [string]$DomainController = '*'
    )

    if (-not (Test-Path -LiteralPath "$env:SystemRoot\System32\repadmin.exe")) { throw 'Repadmin is missing. Add the Active Directory management tool, or use a domain controller.' }
    $arguments = switch ($Report) {
        'Summary' { '/replsummary', $DomainController }
        'Partners' { '/showrepl', $DomainController }
        'Queue' { '/queue', $DomainController }
        'LastBackup' { '/showbackup', $DomainController }
        'Latency' { '/showutdvec', $DomainController, '*', '/latency' }
    }
    Invoke-NativeTool repadmin.exe $arguments
}

function Start-Replication {
    <#
    .SYNOPSIS
        Makes domain controllers exchange their changes now instead of at the next planned time.
    .PARAMETER DomainController
        Domain controller to start from.
    .PARAMETER RecalculateTopology
        First let the domain controller work out its replication partners again.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$DomainController,

        [switch]$RecalculateTopology
    )

    if (-not (Test-Path -LiteralPath "$env:SystemRoot\System32\repadmin.exe")) { throw 'Repadmin is missing. Add the Active Directory management tool, or use a domain controller.' }
    if ($RecalculateTopology) { Invoke-NativeTool repadmin.exe '/kcc', $DomainController }
    Invoke-NativeTool repadmin.exe '/syncall', $DomainController, '/A', '/e', '/P'
}

function Test-DomainControllerPort {
    <#
    .SYNOPSIS
        Checks whether the network ports of Active Directory can be reached.
    .PARAMETER DomainController
        Domain controllers to test.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$DomainController
    )

    $services = [ordered]@{ 53 = 'DNS'; 88 = 'Kerberos'; 135 = 'RPC'; 389 = 'LDAP'; 445 = 'File sharing'; 464 = 'Password change'; 636 = 'LDAPS'; 3268 = 'Global catalog'; 3269 = 'Global catalog (encrypted)' }
    foreach ($result in Test-NetworkPort -Target $DomainController -Port @($services.Keys)) {
        $result | Select-Object Target, Port, @{ Name = 'Service'; Expression = { $services[[object]$result.Port] } }, Reachable, ElapsedMs
    }
}

function Get-DomainPasswordPolicy {
    <#
    .SYNOPSIS
        Shows the password and lockout rules of the domain, including special rules for some groups.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $rules = @(Get-ADDefaultDomainPasswordPolicy @connection) + @(Get-ADFineGrainedPasswordPolicy @connection -Filter *)
    foreach ($rule in $rules) {
        [pscustomobject]@{
            Policy = $rule.Name ?? 'Default for the domain'; AppliesTo = if ($rule.Name) { ($rule.AppliesTo -replace '^CN=(.*?),.*$', '$1') -join ', ' } else { 'Everyone else' }
            MinimumLength = $rule.MinPasswordLength; Complexity = $rule.ComplexityEnabled; MaximumAgeDays = $rule.MaxPasswordAge.TotalDays; MinimumAgeDays = $rule.MinPasswordAge.TotalDays
            RememberedPasswords = $rule.PasswordHistoryCount; LockoutAfter = $rule.LockoutThreshold; LockoutMinutes = $rule.LockoutDuration.TotalMinutes; CountedMinutes = $rule.LockoutObservationWindow.TotalMinutes
        }
    }
}

function Set-DomainPasswordPolicy {
    <#
    .SYNOPSIS
        Sets the password and lockout rules of the domain.
    .PARAMETER MinimumLength
        Shortest allowed password.
    .PARAMETER MaximumAgeDays
        Days until a password expires. 0 means never.
    .PARAMETER MinimumAgeDays
        Days before a password can be changed again.
    .PARAMETER RememberedPasswords
        How many old passwords cannot be used again.
    .PARAMETER LockoutAfter
        Wrong passwords before an account is locked. 0 means never.
    .PARAMETER LockoutMinutes
        How long an account stays locked. 0 means until an administrator unlocks it.
    .PARAMETER CountedMinutes
        Minutes after which the count of wrong passwords starts again.
    .PARAMETER NoComplexity
        Do not require different kinds of characters.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [ValidateRange(0, 128)]
        [int]$MinimumLength = 12,

        [ValidateRange(0, 998)]
        [int]$MaximumAgeDays = 42,

        [ValidateRange(0, 997)]
        [int]$MinimumAgeDays = 1,

        [ValidateRange(0, 24)]
        [int]$RememberedPasswords = 24,

        [ValidateRange(0, 999)]
        [int]$LockoutAfter = 5,

        [ValidateRange(0, 99999)]
        [int]$LockoutMinutes = 40,

        [ValidateRange(1, 99999)]
        [int]$CountedMinutes = 20,

        [switch]$NoComplexity,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    if ($MaximumAgeDays -gt 0 -and $MaximumAgeDays -le $MinimumAgeDays) { throw 'The maximum age must be longer than the minimum age.' }
    if ($LockoutAfter -gt 0 -and $LockoutMinutes -gt 0 -and $LockoutMinutes -lt $CountedMinutes) { throw 'The lockout must last at least as long as the counted minutes.' }
    $options = @{
        Identity = (Get-ADDomain @connection).DistinguishedName; ComplexityEnabled = -not $NoComplexity; ReversibleEncryptionEnabled = $false; MinPasswordLength = $MinimumLength; PasswordHistoryCount = $RememberedPasswords
        MaxPasswordAge = [timespan]::FromDays($MaximumAgeDays); MinPasswordAge = [timespan]::FromDays($MinimumAgeDays); LockoutThreshold = $LockoutAfter
        LockoutDuration = [timespan]::FromMinutes($LockoutMinutes); LockoutObservationWindow = [timespan]::FromMinutes($CountedMinutes)
    }
    Set-ADDefaultDomainPasswordPolicy @connection @options -Confirm:$false
    Get-DomainPasswordPolicy -Server $Server -Credential $Credential | Where-Object AppliesTo -EQ 'Everyone else'
}

function Reset-KerberosKey {
    <#
    .SYNOPSIS
        Resets the password that protects all Kerberos tickets of the domain, for example after an attack.
    .PARAMETER SkipWait
        Allow a second reset within 10 hours of the last one. Only use this during an attack.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [switch]$SkipWait,

        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential -SingleController
    $account = Get-ADUser @connection -Identity krbtgt -Properties PasswordLastSet
    # Tickets last 10 hours by default. A second reset within that time makes all of them invalid at once.
    if ($account.PasswordLastSet -gt (Get-Date).AddHours(-10) -and -not $SkipWait) { throw "The last reset was at $($account.PasswordLastSet). Wait at least 10 hours, or tickets that are in use stop working." }
    Set-ADAccountPassword @connection -Identity $account.DistinguishedName -Reset -NewPassword ([Net.NetworkCredential]::new('', (New-RandomPassword -Length 64)).SecurePassword) -Confirm:$false
    [pscustomobject]@{ Account = 'krbtgt'; DomainController = $connection.Server; LastReset = $account.PasswordLastSet; Reset = Get-Date; NextStep = 'Check that replication works. Then reset once more, at least 10 hours from now.' }
}

function Enable-DirectoryRecycleBin {
    <#
    .SYNOPSIS
        Turns on the Active Directory Recycle Bin, so that deleted objects can be fully restored.
    .PARAMETER Server
        Domain controller or domain to ask. Leave blank for your own domain.
    .PARAMETER Credential
        Account to use for Active Directory.
    #>
    [CmdletBinding()]
    param(
        [string]$Server,

        [pscredential]$Credential
    )

    $connection = Get-DirectoryConnection -Server $Server -Credential $Credential
    $forest = Get-ADForest @connection
    $feature = Get-ADOptionalFeature @connection -Identity 'Recycle Bin Feature'
    if ($feature.EnabledScopes.Count) { return 'The AD Recycle Bin is already on.' }
    Enable-ADOptionalFeature @connection -Identity $feature.DistinguishedName -Scope ForestOrConfigurationSet -Target $forest.Name -Confirm:$false
    "The AD Recycle Bin is on for $($forest.Name)."
}

function Install-DomainController {
    <#
    .SYNOPSIS
        Installs Active Directory on this server and adds it to an existing domain as a domain controller.
    .PARAMETER DomainName
        Domain to join, such as contoso.com.
    .PARAMETER Credential
        Domain administrator account.
    .PARAMETER RecoveryPassword
        New password for Directory Services Restore Mode. Keep it in a safe place.
    .PARAMETER SiteName
        Site of the domain controller. Leave blank to use the subnet.
    .PARAMETER MediaPath
        Folder with installation media (IFM), to copy less over the network.
    .PARAMETER DatabasePath
        Folder for the database and its logs.
    .PARAMETER SysvolPath
        Folder for SYSVOL.
    .PARAMETER NoRestart
        Do not restart at the end.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$DomainName,

        [Parameter(Mandatory)]
        [pscredential]$Credential,

        [Parameter(Mandatory)]
        [securestring]$RecoveryPassword,

        [string]$SiteName,

        [string]$MediaPath,

        [string]$DatabasePath = 'C:\Windows\NTDS',

        [string]$SysvolPath = 'C:\Windows\SYSVOL',

        [switch]$NoRestart
    )

    if ($MediaPath -and -not (Test-Path -LiteralPath $MediaPath -PathType Container)) { throw "The folder $MediaPath was not found." }
    $feature = Install-WindowsFeature -Name AD-Domain-Services -IncludeManagementTools -ErrorAction Stop
    if (-not $feature.Success) { throw 'The Active Directory role could not be installed.' }
    Import-Module ADDSDeployment -ErrorAction Stop
    $options = @{
        DomainName = $DomainName; Credential = $Credential; SafeModeAdministratorPassword = $RecoveryPassword; InstallDns = $true; NoGlobalCatalog = $false
        DatabasePath = $DatabasePath; LogPath = $DatabasePath; SysvolPath = $SysvolPath; NoRebootOnCompletion = [bool]$NoRestart; Force = $true
    }
    if ($SiteName) { $options.SiteName = $SiteName }
    if ($MediaPath) { $options.InstallationMediaPath = $MediaPath }
    Install-ADDSDomainController @options -ErrorAction Stop
}

function Update-DirectorySchema {
    <#
    .SYNOPSIS
        Updates the schema of Active Directory with adprep, before the first domain controller with a newer Windows Server.
    .PARAMETER AdprepPath
        Path of adprep.exe on the Windows Server disc, such as D:\support\adprep\adprep.exe.
    .PARAMETER Stage
        Parts to prepare. GroupPolicy is only needed once per domain.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$AdprepPath,

        [ValidateSet('Forest', 'Domain', 'GroupPolicy')]
        [string[]]$Stage = @('Forest', 'Domain')
    )

    if (-not (Test-Path -LiteralPath $AdprepPath -PathType Leaf)) { throw "$AdprepPath was not found." }
    foreach ($item in 'Forest', 'Domain', 'GroupPolicy') {
        if ($item -notin $Stage) { continue }
        $arguments = switch ($item) { 'Forest' { , '/forestprep' } 'Domain' { , '/domainprep' } 'GroupPolicy' { '/domainprep', '/gpprep' } }
        # Adprep asks to type C before it changes the schema of the forest.
        'C' | & $AdprepPath @arguments
        if ($LASTEXITCODE -ne 0) { throw "Adprep $($arguments -join ' ') failed (exit code $LASTEXITCODE)." }
    }
}

function Test-DirectoryDatabase {
    <#
    .SYNOPSIS
        Checks the database of this domain controller for errors, and can repair them.
    .PARAMETER Fix
        Also repair the errors.
    #>
    [CmdletBinding()]
    param(
        [switch]$Fix
    )

    $service = Get-Service -Name NTDS -ErrorAction SilentlyContinue
    if (-not $service) { throw 'This computer is not a domain controller.' }
    # Remember every running service that depends on the database, so that all of them start again.
    $running = [Collections.Generic.List[string]]::new()
    $pending = [Collections.Generic.Queue[object]]::new()
    $pending.Enqueue($service)
    while ($pending.Count) {
        $current = $pending.Dequeue()
        if ($current.Status -ne 'Running' -or $running.Contains($current.Name)) { continue }
        $running.Add($current.Name)
        foreach ($dependent in $current.DependentServices) { $pending.Enqueue($dependent) }
    }
    try {
        if ($running.Count) { Stop-Service -Name NTDS -Force -ErrorAction Stop }
        Invoke-NativeTool ntdsutil.exe 'activate instance ntds', 'semantic database analysis', 'verbose on', $(if ($Fix) { 'go fixup' } else { 'go' }), 'quit', 'quit'
    }
    finally {
        foreach ($name in $running) {
            try { Start-Service -Name $name -ErrorAction Stop }
            catch { Write-Error "The service $name did not start again: $($_.Exception.Message)" }
        }
    }
}

function Export-GroupPolicyReport {
    <#
    .SYNOPSIS
        Saves the settings of one or all Group Policy Objects as a web page.
    .PARAMETER Name
        Name of the Group Policy Object. Leave blank for all.
    .PARAMETER DestinationPath
        File to create, such as C:\Reports\gpo.html.
    .PARAMETER Domain
        Domain to read. Leave blank for your own domain.
    .PARAMETER Server
        Domain controller to ask.
    #>
    [CmdletBinding()]
    param(
        [string]$Name,

        [Parameter(Mandatory)]
        [string]$DestinationPath,

        [string]$Domain,

        [string]$Server
    )

    $file = Resolve-FullPath $DestinationPath
    $options = @{ ReportType = 'Html'; Path = $file }
    if ($Name) { $options.Name = $Name } else { $options.All = $true }
    if ($Domain) { $options.Domain = $Domain }
    if ($Server) { $options.Server = $Server }
    Get-GPOReport @options -ErrorAction Stop
    Get-Item -LiteralPath $file | Select-Object @{ Name = 'File'; Expression = { $_.FullName } }, @{ Name = 'SizeKB'; Expression = { [math]::Round($_.Length / 1KB, 1) } }
}

function Reset-GroupPolicyCache {
    <#
    .SYNOPSIS
        Deletes the Group Policy settings stored on this computer and downloads them again. This can fix folder redirection.
    .PARAMETER BackupFolder
        Folder for a copy of the old settings.
    #>
    [CmdletBinding()]
    param(
        [string]$BackupFolder = 'C:\PolicyRegistryBackup'
    )

    $keys = [ordered]@{
        'HKLM_Policies' = 'HKLM\Software\Policies\Microsoft'; 'HKCU_Policies' = 'HKCU\Software\Policies\Microsoft'
        'HKCU_GroupPolicyObjects' = 'HKCU\Software\Microsoft\Windows\CurrentVersion\Group Policy Objects'; 'HKCU_CurrentVersion_Policies' = 'HKCU\Software\Microsoft\Windows\CurrentVersion\Policies'
    }
    $folder = Join-Path $BackupFolder (Get-Date -Format 'yyyyMMdd-HHmmss')
    $null = New-Item -ItemType Directory -Path $folder -Force -ErrorAction Stop
    $present = @($keys.Keys | Where-Object { Test-Path -LiteralPath "Registry::$($keys[$_])" })
    # Every copy must exist before the first key is deleted.
    foreach ($name in $present) { $null = Invoke-NativeTool reg.exe 'export', $keys[$name], (Join-Path $folder "$name.reg"), '/y' }
    foreach ($name in $present) { Remove-Item -LiteralPath "Registry::$($keys[$name])" -Recurse -Force -ErrorAction Stop }
    $null = Invoke-NativeTool gpupdate.exe '/force'
    [pscustomobject]@{ KeysReset = $present.Count; Backup = $folder }
}

#endregion

#region 2. Tools: DNS and DHCP servers

function Get-ServerSplat {
    # Not in the menu. Without a name, the command uses this computer.
    param([string]$Name)
    $server = @{ ErrorAction = 'Stop' }
    if ($Name) { $server.ComputerName = $Name }
    $server
}

function Get-DnsRecordText {
    # Not in the menu. Returns the content of a DNS record as text.
    param($Record)
    $data = @($Record.RecordData.CimInstanceProperties | Where-Object { $null -ne $_.Value })
    if ($data.Count -eq 1) { return "$($data[0].Value)" }
    @($data | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join '; '
}

function Test-DnsBackend {
    # Not in the menu. Checks whether a server answers before its address is added to DNS.
    param([string]$Address, [string]$Check, [int]$Port, [string]$Path)

    if ($Check -eq 'Port') { return (Test-NetworkPort -Target $Address -Port $Port).Reachable }
    $name = if ($Address.Contains(':')) { "[$Address]" } else { $Address }
    $scheme = if ($Port -eq 443) { 'https' } else { 'http' }
    # The certificate belongs to the shared name, not to the address that is checked here.
    try { $null = Invoke-WebRequest -Uri "${scheme}://${name}:$Port/$($Path.TrimStart('/'))" -TimeoutSec 5 -SkipCertificateCheck -ErrorAction Stop; $true }
    catch { $false }
}

function Sync-DnsAddress {
    # Not in the menu. Adds missing addresses to one name and, with Replace, removes the others afterwards.
    param([hashtable]$Server, [string]$ZoneName, [string]$RecordName, [string[]]$Address, [int]$TimeToLive, [switch]$Replace, [string]$Check, [int]$Port, [string]$Path)

    $wanted = @(foreach ($text in $Address) { if ("$text".Trim()) { [ipaddress]::Parse($text.Trim()).IPAddressToString } }) | Select-Object -Unique
    if (-not $wanted) { throw "There is no address for $RecordName." }
    $failed = @(if ($Check -in 'Port', 'Web') { $wanted | Where-Object { -not (Test-DnsBackend -Address $_ -Check $Check -Port $Port -Path $Path) } })
    $wanted = @($wanted | Where-Object { $_ -notin $failed })
    if (-not $wanted) { throw "No address of $RecordName passed the check, so nothing was changed." }

    $null = Get-DnsServerZone @Server -Name $ZoneName
    $current = @(Get-DnsServerResourceRecord @Server -ZoneName $ZoneName | Where-Object { $_.HostName -eq $RecordName -and $_.RecordType -in 'A', 'AAAA' } | ForEach-Object {
            [pscustomobject]@{ Record = $_; IP = "$($_.RecordData.IPv4Address ?? $_.RecordData.IPv6Address)" }
        })
    $added = @($wanted | Where-Object { $_ -notin $current.IP })
    foreach ($item in $added) {
        $options = @{ ZoneName = $ZoneName; Name = $RecordName; TimeToLive = [timespan]::FromSeconds($TimeToLive) }
        if ($item.Contains(':')) { Add-DnsServerResourceRecordAAAA @Server @options -IPv6Address $item } else { Add-DnsServerResourceRecordA @Server @options -IPv4Address $item }
    }
    $extra = @(if ($Replace) { $current | Where-Object IP -NotIn $wanted })
    foreach ($item in $extra) { Remove-DnsServerResourceRecord @Server -ZoneName $ZoneName -InputObject $item.Record -Force }
    [pscustomobject]@{
        Name = "$RecordName.$ZoneName"; Added = $added -join ', '; Removed = $extra.IP -join ', '; FailedCheck = $failed -join ', '
        Addresses = @(@($current | Where-Object IP -NotIn $extra.IP | ForEach-Object IP) + $added) -join ', '
    }
}

function Get-DnsZoneRecord {
    <#
    .SYNOPSIS
        Lists the records of the zones on a DNS server.
    .PARAMETER ZoneName
        Zones to list. Leave blank for all zones.
    .PARAMETER RecordType
        Only list this type, such as A, CNAME or MX.
    .PARAMETER DnsServer
        DNS server to use. Leave blank for this computer.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ZoneName,

        [string]$RecordType,

        [string]$DnsServer
    )

    $server = Get-ServerSplat $DnsServer
    $zones = if ($ZoneName) { $ZoneName } else { (Get-DnsServerZone @server | Where-Object ZoneName -NE 'TrustAnchors').ZoneName }
    foreach ($zone in $zones) {
        $filter = @{}
        if ($RecordType) { $filter.RRType = $RecordType }
        try { $records = Get-DnsServerResourceRecord @server -ZoneName $zone @filter }
        catch { Write-Error "${zone}: $($_.Exception.Message)"; continue }
        foreach ($record in $records) { [pscustomobject]@{ Zone = $zone; Name = $record.HostName; Type = $record.RecordType; Data = Get-DnsRecordText $record; TimeToLive = "$($record.TimeToLive)"; Registered = $record.Timestamp } }
    }
}

function Set-DnsRoundRobin {
    <#
    .SYNOPSIS
        Gives one DNS name several addresses, so that clients are spread over the servers.
    .PARAMETER ZoneName
        DNS zone, such as contoso.com.
    .PARAMETER RecordName
        Name without the zone, such as app.
    .PARAMETER Address
        IPv4 or IPv6 addresses of the servers.
    .PARAMETER TimeToLive
        How long clients remember an address, in seconds.
    .PARAMETER Replace
        Remove all other addresses of this name.
    .PARAMETER Check
        Only add servers that answer on a port, or that return a web page.
    .PARAMETER CheckPort
        Port for the check.
    .PARAMETER CheckPath
        Page for the web check, such as /healthz.
    .PARAMETER DnsServer
        DNS server to use. Leave blank for this computer.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ZoneName,

        [Parameter(Mandatory)]
        [string]$RecordName,

        [Parameter(Mandatory)]
        [string[]]$Address,

        [ValidateRange(1, 86400)]
        [int]$TimeToLive = 60,

        [switch]$Replace,

        [ValidateSet('None', 'Port', 'Web')]
        [string]$Check = 'None',

        [ValidateRange(1, 65535)]
        [int]$CheckPort = 443,

        [string]$CheckPath = '/',

        [string]$DnsServer
    )

    Sync-DnsAddress -Server (Get-ServerSplat $DnsServer) -ZoneName $ZoneName.Trim('.') -RecordName $RecordName.Trim('.') -Address $Address -TimeToLive $TimeToLive -Replace:$Replace -Check $Check -Port $CheckPort -Path $CheckPath
}

function Import-DnsRoundRobin {
    <#
    .SYNOPSIS
        Sets the addresses of many DNS names from a CSV or JSON file.
    .PARAMETER Path
        File with the columns ZoneName, RecordName, IPv4 and IPv6. Separate addresses with a semicolon. TTL, ReplaceExisting, HealthProbe, ProbeType, ProbePort and ProbePath are optional.
    .PARAMETER Replace
        Remove all other addresses of every name in the file.
    .PARAMETER DnsServer
        DNS server to use. Leave blank for this computer.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [switch]$Replace,

        [string]$DnsServer
    )

    $file = Get-Item -LiteralPath $Path -ErrorAction Stop
    $rows = @(if ($file.Extension -eq '.json') { Get-Content -LiteralPath $file.FullName -Raw | ConvertFrom-Json } else { Import-Csv -LiteralPath $file.FullName })
    foreach ($row in $rows) {
        if (-not $row.ZoneName -or -not $row.RecordName) { Write-Error 'A row has no ZoneName or RecordName, so it was skipped.'; continue }
        $check = if ("$($row.HealthProbe)" -ne 'true') { 'None' } elseif ($row.ProbeType -eq 'HTTP') { 'Web' } else { 'Port' }
        $port = if ($row.ProbePort) { [int]$row.ProbePort } elseif ($check -eq 'Web') { 80 } else { 0 }
        try {
            if ($check -eq 'Port' -and -not $port) { throw 'A port check needs a ProbePort.' }
            $options = @{ Address = @(@($row.IPv4) + @($row.IPv6) | ForEach-Object { "$_" -split ';' }); TimeToLive = if ($row.TTL) { [int]$row.TTL } else { 60 }; Replace = $Replace -or "$($row.ReplaceExisting)" -eq 'true' }
            Sync-DnsAddress -Server (Get-ServerSplat $DnsServer) -ZoneName $row.ZoneName.Trim('.') -RecordName $row.RecordName.Trim('.') @options -Check $check -Port $port -Path "$($row.ProbePath)"
        }
        catch { Write-Error "$($row.RecordName).$($row.ZoneName): $($_.Exception.Message)" }
    }
}

function Remove-StaleDnsRecord {
    <#
    .SYNOPSIS
        Deletes records that computers registered themselves and have not renewed for a while.
    .PARAMETER ZoneName
        DNS zone, such as contoso.com.
    .PARAMETER RecordType
        Type of record.
    .PARAMETER OlderThanDays
        Days since the last renewal. Windows renews every day, or after half of a DHCP lease.
    .PARAMETER ListOnly
        Only show the records.
    .PARAMETER DnsServer
        DNS server to use. Leave blank for this computer.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ZoneName,

        [ValidateSet('A', 'AAAA', 'CNAME', 'PTR')]
        [string]$RecordType = 'A',

        [ValidateRange(1, 3650)]
        [int]$OlderThanDays = 30,

        [switch]$ListOnly,

        [string]$DnsServer
    )

    $server = Get-ServerSplat $DnsServer
    $limit = (Get-Date).AddDays(-$OlderThanDays)
    # Records that were created by hand have no time and are never touched.
    foreach ($record in Get-DnsServerResourceRecord @server -ZoneName $ZoneName -RRType $RecordType | Where-Object { $_.Timestamp -and $_.Timestamp -le $limit }) {
        $result = if ($ListOnly) { 'Found' } else { try { Remove-DnsServerResourceRecord @server -ZoneName $ZoneName -InputObject $record -Force; 'Deleted' } catch { $_.Exception.Message } }
        [pscustomobject]@{ Name = $record.HostName; Type = $RecordType; Data = Get-DnsRecordText $record; Registered = $record.Timestamp; Result = $result }
    }
}

function Remove-DomainControllerDnsRecord {
    <#
    .SYNOPSIS
        Deletes the DNS records that point to a domain controller that no longer exists.
    .PARAMETER ZoneName
        DNS zone, such as contoso.com.
    .PARAMETER DomainController
        Full name of the old domain controller, such as dc1.contoso.com.
    .PARAMETER IPAddress
        Address of the old domain controller, to delete its address records too.
    .PARAMETER ListOnly
        Only show the records.
    .PARAMETER DnsServer
        DNS server to use. Leave blank for this computer.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ZoneName,

        [Parameter(Mandatory)]
        [string]$DomainController,

        [ipaddress]$IPAddress,

        [switch]$ListOnly,

        [string]$DnsServer
    )

    $server = Get-ServerSplat $DnsServer
    $name = $DomainController.TrimEnd('.')
    if (-not $name.Contains('.')) { throw 'Enter the full name, such as dc1.contoso.com.' }
    foreach ($record in Get-DnsServerResourceRecord @server -ZoneName $ZoneName) {
        $values = @($record.RecordData.CimInstanceProperties | ForEach-Object { "$($_.Value)".TrimEnd('.') })
        if ($values -notcontains $name -and -not ($IPAddress -and $values -contains "$IPAddress")) { continue }
        $result = if ($ListOnly) { 'Found' } else { try { Remove-DnsServerResourceRecord @server -ZoneName $ZoneName -InputObject $record -Force; 'Deleted' } catch { $_.Exception.Message } }
        [pscustomobject]@{ Name = $record.HostName; Type = $record.RecordType; Data = Get-DnsRecordText $record; Result = $result }
    }
}

function Register-DnsName {
    <#
    .SYNOPSIS
        Clears the DNS cache of this computer and registers its name and addresses at its DNS server again.
    #>
    [CmdletBinding()]
    param()

    Clear-DnsClientCache -ErrorAction Stop
    Register-DnsClient -ErrorAction Stop
    'The registration was started. It can take a few minutes. Problems are written to the System event log.'
}

function Set-AzureCaaRecord {
    <#
    .SYNOPSIS
        Sets which certificate authorities may issue certificates for a name in Azure DNS (CAA record).
    .PARAMETER ZoneName
        DNS zone, such as contoso.com.
    .PARAMETER ResourceGroup
        Azure resource group of the zone.
    .PARAMETER RecordName
        Name without the zone. @ is the zone itself.
    .PARAMETER CertificateAuthority
        Authorities that are allowed, such as letsencrypt.org.
    .PARAMETER ReportTo
        Address that gets reports about refused requests.
    .PARAMETER TimeToLive
        How long resolvers remember the record, in seconds.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$ZoneName,

        [Parameter(Mandatory)]
        [string]$ResourceGroup,

        [string]$RecordName = '@',

        [Parameter(Mandatory)]
        [string[]]$CertificateAuthority,

        [mailaddress]$ReportTo,

        [ValidateRange(1, 2147483647)]
        [int]$TimeToLive = 3600
    )

    if (-not (Get-AzContext -ErrorAction SilentlyContinue)) { $null = Connect-AzAccount -ErrorAction Stop }
    $records = @(foreach ($name in $CertificateAuthority) { New-AzDnsRecordConfig -CaaFlags 0 -CaaTag issue -CaaValue $name })
    if ($ReportTo) { $records += New-AzDnsRecordConfig -CaaFlags 0 -CaaTag iodef -CaaValue "mailto:$($ReportTo.Address)" }
    $set = New-AzDnsRecordSet -Name $RecordName -RecordType CAA -ZoneName $ZoneName -ResourceGroupName $ResourceGroup -Ttl $TimeToLive -DnsRecords $records -Overwrite -Confirm:$false -ErrorAction Stop
    [pscustomobject]@{ Name = $set.Name; Zone = $set.ZoneName; Records = @($set.Records | ForEach-Object { "$($_.Tag) $($_.Value)" }) -join '; ' }
}

function Get-DhcpScopeReport {
    <#
    .SYNOPSIS
        Lists the address ranges of a DHCP server and how full they are.
    .PARAMETER DhcpServer
        DHCP server to use. Leave blank for this computer.
    #>
    [CmdletBinding()]
    param(
        [string]$DhcpServer
    )

    $server = Get-ServerSplat $DhcpServer
    $usage = @(Get-DhcpServerv4ScopeStatistics @server)
    foreach ($scope in Get-DhcpServerv4Scope @server) {
        $numbers = $usage | Where-Object { "$($_.ScopeId)" -eq "$($scope.ScopeId)" }
        [pscustomobject]@{ Scope = "$($scope.ScopeId)"; Name = $scope.Name; State = $scope.State; From = "$($scope.StartRange)"; To = "$($scope.EndRange)"; InUse = $numbers.InUse; Free = $numbers.Free; PercentUsed = [math]::Round($numbers.PercentageInUse, 1) }
    }
}

function Get-DhcpLeaseReport {
    <#
    .SYNOPSIS
        Lists the computers that got an address from a DHCP server.
    .PARAMETER ScopeId
        Scopes to list, such as 10.0.0.0. Leave blank for all.
    .PARAMETER DhcpServer
        DHCP server to use. Leave blank for this computer.
    #>
    [CmdletBinding()]
    param(
        [ipaddress[]]$ScopeId,

        [string]$DhcpServer
    )

    $server = Get-ServerSplat $DhcpServer
    $scopes = if ($ScopeId) { $ScopeId } else { (Get-DhcpServerv4Scope @server).ScopeId }
    foreach ($scope in $scopes) {
        Get-DhcpServerv4Lease @server -ScopeId $scope -AllLeases | Select-Object @{ Name = 'Scope'; Expression = { "$scope" } }, @{ Name = 'IPAddress'; Expression = { "$($_.IPAddress)" } }, HostName, ClientId, AddressState, LeaseExpiryTime
    }
}

function Export-DhcpConfiguration {
    <#
    .SYNOPSIS
        Saves the settings and leases of a DHCP server to an XML file.
    .PARAMETER DestinationPath
        File to create, such as C:\Backup\dhcp.xml.
    .PARAMETER ScopeId
        Only save these scopes.
    .PARAMETER DhcpServer
        DHCP server to use. Leave blank for this computer.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$DestinationPath,

        [ipaddress[]]$ScopeId,

        [string]$DhcpServer
    )

    $server = Get-ServerSplat $DhcpServer
    $file = Resolve-FullPath $DestinationPath
    if (Test-Path -LiteralPath $file) { throw "$file already exists." }
    $options = @{ File = $file; Leases = $true }
    if ($ScopeId) { $options.ScopeId = $ScopeId }
    Export-DhcpServer @server @options
    Get-Item -LiteralPath $file | Select-Object @{ Name = 'File'; Expression = { $_.FullName } }, @{ Name = 'SizeKB'; Expression = { [math]::Round($_.Length / 1KB, 1) } }
}

function New-DhcpScope {
    <#
    .SYNOPSIS
        Creates a range of addresses on a DHCP server, with the router and DNS servers for the clients.
    .PARAMETER Name
        Name of the scope.
    .PARAMETER StartAddress
        First address to give out.
    .PARAMETER EndAddress
        Last address to give out.
    .PARAMETER PrefixLength
        Prefix length of the network. 24 means 255.255.255.0.
    .PARAMETER Router
        Default gateway for the clients.
    .PARAMETER ClientDnsServer
        DNS servers for the clients.
    .PARAMETER DnsDomain
        DNS domain for the clients.
    .PARAMETER ExcludeFrom
        First address to leave out of the range.
    .PARAMETER ExcludeTo
        Last address to leave out of the range.
    .PARAMETER DhcpServer
        DHCP server to use. Leave blank for this computer.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Name,

        [Parameter(Mandatory)]
        [ValidatePattern('^\d{1,3}(\.\d{1,3}){3}$', ErrorMessage = 'Enter an IPv4 address, such as 10.0.0.1.')]
        [string]$StartAddress,

        [Parameter(Mandatory)]
        [ValidatePattern('^\d{1,3}(\.\d{1,3}){3}$', ErrorMessage = 'Enter an IPv4 address, such as 10.0.0.1.')]
        [string]$EndAddress,

        [ValidateRange(8, 30)]
        [int]$PrefixLength = 24,

        [Parameter(Mandatory)]
        [ValidatePattern('^\d{1,3}(\.\d{1,3}){3}$', ErrorMessage = 'Enter an IPv4 address, such as 10.0.0.1.')]
        [string]$Router,

        [Parameter(Mandatory)]
        [ipaddress[]]$ClientDnsServer,

        [Parameter(Mandatory)]
        [string]$DnsDomain,

        [string]$ExcludeFrom,

        [string]$ExcludeTo,

        [string]$DhcpServer
    )

    $toNumber = {
        param([string]$Text)
        $bytes = [ipaddress]::Parse($Text).GetAddressBytes()
        if ($bytes.Count -ne 4) { throw "$Text is not an IPv4 address." }
        [array]::Reverse($bytes)
        [long][BitConverter]::ToUInt32($bytes, 0)
    }
    $size = [long][math]::Pow(2, 32 - $PrefixLength)
    $start = & $toNumber $StartAddress
    $end = & $toNumber $EndAddress
    $network = $start - $start % $size
    $broadcast = $network + $size - 1
    $gateway = & $toNumber $Router
    if ($start -gt $end) { throw 'The first address is higher than the last one.' }
    if ($start -eq $network -or $end -ge $broadcast) { throw 'The range must lie inside one network, without its first and last address.' }
    if ($gateway -le $network -or $gateway -ge $broadcast) { throw 'The router is not in the same network as the range.' }
    if ([bool]$ExcludeFrom -ne [bool]$ExcludeTo) { throw 'Enter both the first and the last address to leave out.' }
    if ($ExcludeFrom) {
        $first = & $toNumber $ExcludeFrom
        $last = & $toNumber $ExcludeTo
        if ($first -lt $start -or $last -gt $end -or $first -gt $last) { throw 'The addresses to leave out must lie inside the range.' }
    }

    $server = Get-ServerSplat $DhcpServer
    foreach ($existing in Get-DhcpServerv4Scope @server) {
        $mask = & $toNumber "$($existing.SubnetMask)"
        $other = & $toNumber "$($existing.ScopeId)"
        if ($network -le $other + (4294967295 - $mask) -and $broadcast -ge $other) { throw "The network overlaps the scope $($existing.Name) ($($existing.ScopeId))." }
    }
    $maskText = ([ipaddress][byte[]]@(24, 16, 8, 0 | ForEach-Object { ((4294967296 - $size) -shr $_) -band 255 })).IPAddressToString
    # The scope starts inactive, so no client gets an address before the options are set.
    $scope = Add-DhcpServerv4Scope @server -Name $Name -StartRange $StartAddress -EndRange $EndAddress -SubnetMask $maskText -State InActive -PassThru
    try {
        if ($ExcludeFrom) { Add-DhcpServerv4ExclusionRange @server -ScopeId $scope.ScopeId -StartRange $ExcludeFrom -EndRange $ExcludeTo }
        Set-DhcpServerv4OptionValue @server -ScopeId $scope.ScopeId -Router $Router -DnsServer $ClientDnsServer -DnsDomain $DnsDomain
        Set-DhcpServerv4Scope @server -ScopeId $scope.ScopeId -State Active
    }
    catch { throw "The scope $($scope.ScopeId) was created but is not active: $($_.Exception.Message)" }
    Get-DhcpServerv4Scope @server -ScopeId $scope.ScopeId | Select-Object @{ Name = 'Scope'; Expression = { "$($_.ScopeId)" } }, Name, State, @{ Name = 'From'; Expression = { "$($_.StartRange)" } }, @{ Name = 'To'; Expression = { "$($_.EndRange)" } }, @{ Name = 'SubnetMask'; Expression = { "$($_.SubnetMask)" } }
}

function Install-DhcpRole {
    <#
    .SYNOPSIS
        Installs the DHCP role on this server and authorizes it in Active Directory.
    .PARAMETER DnsName
        Full name of this server, such as dhcp1.contoso.com.
    .PARAMETER IPAddress
        Fixed address of this server.
    .PARAMETER DnsUpdateCredential
        Account that the server uses to register clients in DNS.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$DnsName,

        [Parameter(Mandatory)]
        [ipaddress]$IPAddress,

        [pscredential]$DnsUpdateCredential
    )

    $role = Install-WindowsFeature -Name DHCP -IncludeManagementTools -ErrorAction Stop
    if (-not $role.Success) { throw "The DHCP role could not be installed ($($role.ExitCode))." }
    $servers = @(Get-DhcpServerInDC -ErrorAction Stop | Where-Object { $_.DnsName -eq $DnsName -or "$($_.IPAddress)" -eq "$IPAddress" })
    if ($servers | Where-Object { $_.DnsName -ne $DnsName -or "$($_.IPAddress)" -ne "$IPAddress" }) { throw "Another DHCP server is already authorized with the name $DnsName or the address $IPAddress." }
    if (-not $servers) { Add-DhcpServerInDC -DnsName $DnsName -IPAddress $IPAddress -ErrorAction Stop }
    Set-DhcpServerv4DnsSetting -DynamicUpdates Always -DeleteDnsRRonLeaseExpiry $true -ErrorAction Stop
    if ($DnsUpdateCredential) { Set-DhcpServerDnsCredential -Credential $DnsUpdateCredential -ErrorAction Stop }
    [pscustomobject]@{ Server = $DnsName; Authorized = $true; RestartNeeded = "$($role.RestartNeeded)"; NextStep = 'Create a DHCP scope.' }
}

#endregion

#region 2. Tools: Certificates

function Get-CertificateItem {
    # Not in the menu. Reads certificates from stores (Windows), keychains (macOS) or files (Linux).
    # Alone is false for a file that holds more than one certificate, or a key as well.
    param([string[]]$Path)

    $pemPattern = '(?s)-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----'
    $result = {
        param($Certificate, $Location, $ItemPath, $Alone)
        [pscustomobject]@{
            Location = $Location; Subject = $Certificate.Subject; Issuer = $Certificate.Issuer; Expires = $Certificate.NotAfter; DaysLeft = [int][math]::Floor(($Certificate.NotAfter - (Get-Date)).TotalDays)
            HasPrivateKey = $Certificate.HasPrivateKey; Thumbprint = $Certificate.Thumbprint; ItemPath = $ItemPath; Alone = $Alone
        }
    }
    if ($IsWindows) {
        if (-not $Path) { $Path = 'Cert:\LocalMachine', 'Cert:\CurrentUser' }
        foreach ($store in $Path) {
            if (-not (Test-Path -LiteralPath $store)) { Write-Error "The store $store was not found."; continue }
            foreach ($item in Get-ChildItem -LiteralPath $store -Recurse -ErrorAction SilentlyContinue) {
                if ($item -is [Security.Cryptography.X509Certificates.X509Certificate2]) { & $result $item ($item.PSParentPath -replace '^.*::') $item.PSPath $true }
            }
        }
        return
    }
    if ($IsMacOS) {
        if (-not $Path) { $Path = (Join-Path $HOME 'Library/Keychains/login.keychain-db'), '/Library/Keychains/System.keychain' }
        foreach ($keychain in $Path) {
            if (-not (Test-Path -LiteralPath $keychain)) { Write-Error "The keychain $keychain was not found."; continue }
            $text = @(Invoke-UnixTool security 'find-certificate', '-a', '-p', $keychain) -join "`n"
            foreach ($match in [regex]::Matches($text, $pemPattern)) { & $result ([Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem($match.Value)) $keychain $keychain $true }
        }
        return
    }
    if (-not $Path) { $Path = '/etc/ssl/certs', '/etc/pki/tls/certs', '/usr/local/share/ca-certificates' | Where-Object { Test-Path -LiteralPath $_ } }
    $seen = @{}
    foreach ($file in $Path | ForEach-Object { Get-ChildItem -LiteralPath $_ -Recurse -File -ErrorAction Stop } | Where-Object Extension -In '.pem', '.crt', '.cer') {
        # Folders with links list the same file more than once.
        $target = $file.ResolveLinkTarget($true)?.FullName ?? $file.FullName
        if ($seen[$target]) { continue }
        $seen[$target] = $true
        try {
            $bytes = [IO.File]::ReadAllBytes($target)
            if ($bytes.Count -and $bytes[0] -eq 0x30) { & $result ([Security.Cryptography.X509Certificates.X509Certificate2]::new($bytes)) $target $target $true; continue }
            $text = [Text.Encoding]::ASCII.GetString($bytes)
            $found = [regex]::Matches($text, $pemPattern)
            $alone = $found.Count -eq 1 -and -not $text.Replace($found[0].Value, '').Trim()
            foreach ($match in $found) { & $result ([Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem($match.Value)) $target $target $alone }
        }
        catch { Write-Error "${target}: $($_.Exception.Message)" }
    }
}

function Get-CertificateReport {
    <#
    .SYNOPSIS
        Lists the certificates on this computer, or only those that have expired or expire soon.
    .PARAMETER Status
        Which certificates to list.
    .PARAMETER WithinDays
        For Expiring, how many days to look ahead.
    .PARAMETER Path
        Where to look. On Windows a store such as Cert:\LocalMachine\My, on Linux a folder, on macOS a keychain file. Leave blank for the usual places.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('All', 'Expired', 'Expiring')]
        [string]$Status = 'All',

        [ValidateRange(1, 3650)]
        [int]$WithinDays = 90,

        [string[]]$Path
    )

    Get-CertificateItem -Path $Path | Where-Object {
        $Status -eq 'All' -or ($Status -eq 'Expired' -and $_.DaysLeft -lt 0) -or ($Status -eq 'Expiring' -and $_.DaysLeft -ge 0 -and $_.DaysLeft -le $WithinDays)
    } | Sort-Object Expires | Select-Object Location, Subject, Issuer, Expires, DaysLeft, HasPrivateKey, Thumbprint
}

function Test-EndpointCertificate {
    <#
    .SYNOPSIS
        Checks the certificates that servers show to clients, such as those of web sites, and warns before they expire.
    .PARAMETER Endpoint
        Server names, with a port if it is not 443, such as www.contoso.com or ldap.contoso.com:636.
    .PARAMETER WarningDays
        Days before the end from which a certificate counts as expiring.
    .PARAMETER TimeoutSeconds
        How long to wait for each server, in seconds.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$Endpoint,

        [ValidateRange(0, 3650)]
        [int]$WarningDays = 30,

        [ValidateRange(1, 300)]
        [int]$TimeoutSeconds = 10
    )

    $Port = 443
    foreach ($item in $Endpoint) {
        $target = $item.Trim() -replace '^https://' -replace '/.*$'
        $name = $target
        $targetPort = $Port
        if ($target -match '^\[([^\]]+)\](?::(\d+))?$' -or $target -match '^([^:]+):(\d+)$') {
            $name = $Matches[1]
            if ($Matches[2]) { $targetPort = [int]$Matches[2] }
        }

        $row = [ordered]@{
            Endpoint = "$($name -match ':' ? "[$name]" : $name):$targetPort"; Status = 'Unreachable'; DaysRemaining = $null; Expires = $null; Subject = $null; DnsName = @()
            Issuer = $null; LifetimeDays = $null; Protocol = $null; Thumbprint = $null; Problems = @()
        }
        $client = [Net.Sockets.TcpClient]::new()
        $stream = $null
        try {
            if (-not $client.ConnectAsync($name, $targetPort).Wait($TimeoutSeconds * 1000)) { throw "No connection within $TimeoutSeconds seconds." }
            $client.ReceiveTimeout = $client.SendTimeout = $TimeoutSeconds * 1000

            # The certificate is only read here. No data is sent, so accepting an untrusted one is safe.
            $seen = @{ Policy = $null; Certificate = $null; Chain = @() }
            $callback = {
                param($origin, $certificate, $chain, $policyErrors)
                $null = $origin
                $seen.Policy = [string]$policyErrors
                if ($certificate) { $seen.Certificate = [Security.Cryptography.X509Certificates.X509Certificate2]::new($certificate) }
                if ($chain) { $seen.Chain = @($chain.ChainStatus | ForEach-Object { [string]$_.Status }) }
                $true
            }.GetNewClosure()
            $stream = [Net.Security.SslStream]::new($client.GetStream(), $false, $callback)
            $stream.AuthenticateAsClient($name)

            $certificate = $seen.Certificate
            $now = Get-Date
            $row.DaysRemaining = [int][Math]::Floor(($certificate.NotAfter - $now).TotalDays)
            $row.Expires = $certificate.NotAfter
            $row.Subject = $certificate.Subject
            $row.DnsName = @($certificate.Extensions | Where-Object { $_ -is [Security.Cryptography.X509Certificates.X509SubjectAlternativeNameExtension] } | ForEach-Object { $_.EnumerateDnsNames() })
            $row.Issuer = $certificate.Issuer
            $row.LifetimeDays = [int][Math]::Round(($certificate.NotAfter - $certificate.NotBefore).TotalDays)
            $row.Protocol = [string]$stream.SslProtocol
            $row.Thumbprint = $certificate.Thumbprint
            $row.Problems = @(
                if ($seen.Policy -match 'NameMismatch') { 'NameMismatch' }
                $seen.Chain | Select-Object -Unique
            )
            $row.Status = if ($certificate.NotAfter -lt $now -or $certificate.NotBefore -gt $now) { 'Expired' }
            elseif ($seen.Policy -match 'NameMismatch') { 'WrongName' }
            elseif ($seen.Policy -match 'ChainErrors') { 'NotTrusted' }
            elseif ($row.DaysRemaining -le $WarningDays) { 'Expiring' }
            else { 'Valid' }
        }
        catch { $row.Problems = @($_.Exception.GetBaseException().Message) }
        finally {
            if ($stream) { $stream.Dispose() }
            $client.Dispose()
        }
        [pscustomobject]$row
    }
}

function Remove-ExpiredCertificate {
    <#
    .SYNOPSIS
        Deletes certificates that have expired from this computer.
    .PARAMETER Path
        Where to delete. On Windows a store such as Cert:\LocalMachine\My, on Linux a folder, on macOS a keychain file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$Path
    )

    foreach ($item in Get-CertificateItem -Path $Path | Where-Object DaysLeft -LT 0) {
        $result = if (-not $item.Alone) { 'Kept, because the file contains more than this certificate' }
        else {
            try {
                if ($IsMacOS) { $null = Invoke-UnixTool security 'delete-certificate', '-Z', $item.Thumbprint, $item.ItemPath }
                else { Remove-Item -LiteralPath $item.ItemPath -Force -ErrorAction Stop }
                'Deleted'
            }
            catch { $_.Exception.Message }
        }
        $item | Select-Object Subject, Expires, @{ Name = 'Result'; Expression = { $result } }, Location, Thumbprint
    }
}

function Import-CertificateFile {
    <#
    .SYNOPSIS
        Adds a certificate from a file to a Windows certificate store.
    .PARAMETER Path
        File with the certificate: .cer, .crt, .p7b or .pfx.
    .PARAMETER Store
        Certificate store. My holds certificates of this computer, Root holds trusted authorities.
    .PARAMETER Password
        Password of a .pfx file.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [ValidatePattern('^Cert:\\(LocalMachine|CurrentUser)\\\w+$', ErrorMessage = 'Enter a store, such as Cert:\LocalMachine\My.')]
        [string]$Store = 'Cert:\LocalMachine\My',

        [securestring]$Password
    )

    $file = Get-Item -LiteralPath $Path -ErrorAction Stop
    $options = @{ FilePath = $file.FullName; CertStoreLocation = $Store; ErrorAction = 'Stop' }
    $added = if ($file.Extension -in '.pfx', '.p12') {
        if ($Password) { $options.Password = $Password }
        Import-PfxCertificate @options
    }
    else { Import-Certificate @options }
    $added | Select-Object Subject, NotAfter, HasPrivateKey, Thumbprint
}

function Export-CertificateFile {
    <#
    .SYNOPSIS
        Saves a certificate with its private key to a password-protected .pfx file.
    .PARAMETER Thumbprint
        Thumbprint from the list of certificates.
    .PARAMETER DestinationPath
        File to create, such as C:\Backup\web.pfx.
    .PARAMETER Password
        Password for the file.
    .PARAMETER IncludeChain
        Also include the certificates of the issuers.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Thumbprint,

        [Parameter(Mandatory)]
        [string]$DestinationPath,

        [Parameter(Mandatory)]
        [securestring]$Password,

        [switch]$IncludeChain
    )

    $id = $Thumbprint -replace '[^0-9A-Fa-f]'
    $certificate = Get-ChildItem -LiteralPath 'Cert:\LocalMachine\My', 'Cert:\CurrentUser\My' | Where-Object Thumbprint -EQ $id | Select-Object -First 1
    if (-not $certificate) { throw "No certificate in the personal stores has the thumbprint $id." }
    if (-not $certificate.HasPrivateKey) { throw 'This certificate has no private key.' }
    $file = Resolve-FullPath $DestinationPath
    if (Test-Path -LiteralPath $file) { throw "$file already exists." }
    $null = Export-PfxCertificate -Cert $certificate -FilePath $file -Password $Password -ChainOption $(if ($IncludeChain) { 'BuildChain' } else { 'EndEntityCertOnly' }) -ErrorAction Stop
    [pscustomobject]@{ File = $file; Subject = $certificate.Subject; Expires = $certificate.NotAfter }
}

function New-TestCertificate {
    <#
    .SYNOPSIS
        Creates a certificate for tests that is not issued by an authority.
    .PARAMETER DnsName
        Names that the certificate is for.
    .PARAMETER ValidMonths
        How long it is valid, in months.
    .PARAMETER FriendlyName
        Name that is shown in the certificate list.
    .PARAMETER Store
        Certificate store. My holds certificates of this computer, Root holds trusted authorities.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$DnsName,

        [ValidateRange(1, 120)]
        [int]$ValidMonths = 12,

        [string]$FriendlyName = 'Test certificate',

        [ValidatePattern('^Cert:\\(LocalMachine|CurrentUser)\\\w+$', ErrorMessage = 'Enter a store, such as Cert:\LocalMachine\My.')]
        [string]$Store = 'Cert:\LocalMachine\My'
    )

    New-SelfSignedCertificate -DnsName $DnsName -Subject "CN=$($DnsName[0])" -FriendlyName $FriendlyName -NotAfter (Get-Date).AddMonths($ValidMonths) -CertStoreLocation $Store -ErrorAction Stop |
        Select-Object Subject, NotAfter, Thumbprint
}

function Request-DomainCertificate {
    <#
    .SYNOPSIS
        Requests a certificate from the certificate authority of your domain.
    .PARAMETER Template
        Name of the certificate template, such as WebServer.
    .PARAMETER DnsName
        Names that the certificate is for.
    .PARAMETER Url
        Address of the enrollment service. Leave blank to find it in Active Directory.
    .PARAMETER Credential
        Account for the enrollment service.
    .PARAMETER Store
        Certificate store. My holds certificates of this computer, Root holds trusted authorities.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Template,

        [Parameter(Mandatory)]
        [string[]]$DnsName,

        [uri]$Url,

        [pscredential]$Credential,

        [ValidatePattern('^Cert:\\(LocalMachine|CurrentUser)\\\w+$', ErrorMessage = 'Enter a store, such as Cert:\LocalMachine\My.')]
        [string]$Store = 'Cert:\LocalMachine\My'
    )

    $options = @{ Template = $Template; DnsName = $DnsName; SubjectName = "CN=$($DnsName[0])"; CertStoreLocation = $Store; ErrorAction = 'Stop' }
    if ($Url) { $options.Url = $Url }
    if ($Credential) { $options.Credential = $Credential }
    $answer = Get-Certificate @options
    [pscustomobject]@{ Status = "$($answer.Status)"; Subject = $answer.Certificate.Subject; Expires = $answer.Certificate.NotAfter; Thumbprint = $answer.Certificate.Thumbprint }
}

function Set-RemoteDesktopCertificate {
    <#
    .SYNOPSIS
        Creates a self-signed certificate on Windows computers and uses it for Remote Desktop.
    .PARAMETER ComputerName
        Computers to change. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    .PARAMETER KeyLength
        Length of the key, in bits.
    .PARAMETER ValidMonths
        How long it is valid, in months.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ComputerName = @(''),

        [pscredential]$Credential,

        [ValidateSet(2048, 4096)]
        [int]$KeyLength = 2048,

        [ValidateRange(1, 60)]
        [int]$ValidMonths = 12
    )

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList $KeyLength, $ValidMonths -ScriptBlock {
        param($KeyLength, $ValidMonths)
        # Remote Desktop rejects keys of the old SChannel provider, so the default provider is used.
        $name = [Net.Dns]::GetHostEntry('').HostName
        $certificate = New-SelfSignedCertificate -Type SSLServerAuthentication -Subject "CN=$name" -DnsName $name, $env:COMPUTERNAME -FriendlyName 'Remote Desktop' -KeyAlgorithm RSA -KeyLength $KeyLength -KeyExportPolicy NonExportable -HashAlgorithm SHA256 -NotAfter (Get-Date).AddMonths($ValidMonths) -CertStoreLocation Cert:\LocalMachine\My -ErrorAction Stop
        $setting = Get-CimInstance -Namespace root\cimv2\TerminalServices -ClassName Win32_TSGeneralSetting -Filter 'TerminalName = "RDP-Tcp"' -ErrorAction Stop
        $before = $setting.SSLCertificateSHA1Hash
        try { Set-CimInstance -InputObject $setting -Property @{ SSLCertificateSHA1Hash = $certificate.Thumbprint } -ErrorAction Stop }
        catch { Remove-Item -LiteralPath $certificate.PSPath -Force; throw }
        [pscustomobject]@{ Subject = $certificate.Subject; Expires = $certificate.NotAfter; Thumbprint = $certificate.Thumbprint; Before = $before }
    }
}

#endregion

#region 2. Tools: Hyper-V

function Get-VirtualMachineReport {
    <#
    .SYNOPSIS
        Lists the virtual machines of a Hyper-V server.
    .PARAMETER HyperVHost
        Hyper-V server to use. Leave blank for this computer.
    #>
    [CmdletBinding()]
    param(
        [string]$HyperVHost
    )

    $server = Get-ServerSplat $HyperVHost
    foreach ($machine in Get-VM @server) {
        [pscustomobject]@{
            Name = $machine.Name; State = $machine.State; Processors = $machine.ProcessorCount; MemoryGB = [math]::Round($machine.MemoryAssigned / 1GB, 1); Uptime = $machine.Uptime.ToString('d\.hh\:mm'); Generation = $machine.Generation
            Checkpoints = @(Get-VMSnapshot -VM $machine).Count; Addresses = @($machine.NetworkAdapters.IPAddresses) -join ', '; Disks = @($machine.HardDrives.Path) -join '; '
        }
    }
}

function New-VirtualMachine {
    <#
    .SYNOPSIS
        Creates a virtual machine for Windows with a new virtual disk, on this Hyper-V server.
    .PARAMETER VMName
        Name of the virtual machine.
    .PARAMETER VhdFolder
        Folder for the virtual disk.
    .PARAMETER DiskSizeGB
        Largest size of the disk, in GB. The file grows as needed.
    .PARAMETER MemoryGB
        Memory at the start, in GB.
    .PARAMETER Processors
        Number of virtual processors.
    .PARAMETER SwitchName
        Virtual switch for the network. Leave blank for no network.
    .PARAMETER IsoPath
        ISO file to install from.
    .PARAMETER EnableTpm
        Add a virtual TPM, which Windows 11 needs.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$VMName,

        [Parameter(Mandatory)]
        [string]$VhdFolder,

        [ValidateRange(20, 65536)]
        [int]$DiskSizeGB = 80,

        [ValidateRange(1, 1024)]
        [int]$MemoryGB = 4,

        [ValidateRange(1, 2048)]
        [int]$Processors = 2,

        [string]$SwitchName,

        [string]$IsoPath,

        [switch]$EnableTpm
    )

    if (Get-VM | Where-Object Name -EQ $VMName) { throw "There is already a virtual machine named $VMName." }
    if ($SwitchName) { $null = Get-VMSwitch -Name $SwitchName -ErrorAction Stop }
    if ($IsoPath -and -not (Test-Path -LiteralPath $IsoPath -PathType Leaf)) { throw "$IsoPath was not found." }
    $disk = Join-Path (Resolve-FullPath $VhdFolder) "$VMName.vhdx"
    if (Test-Path -LiteralPath $disk) { throw "$disk already exists." }

    $null = New-Item -ItemType Directory -Path (Split-Path $disk) -Force -ErrorAction Stop
    $null = New-VHD -Path $disk -SizeBytes ($DiskSizeGB * 1GB) -Dynamic -ErrorAction Stop
    $machine = $null
    try {
        $options = @{ Name = $VMName; Generation = 2; MemoryStartupBytes = $MemoryGB * 1GB; VHDPath = $disk }
        if ($SwitchName) { $options.SwitchName = $SwitchName }
        $machine = New-VM @options -ErrorAction Stop
        Set-VM -VM $machine -ProcessorCount $Processors -DynamicMemory -MemoryMinimumBytes 1GB -MemoryMaximumBytes ([math]::Max($MemoryGB, 8) * 1GB) -AutomaticCheckpointsEnabled $false -ErrorAction Stop
        if ($IsoPath) { Set-VMFirmware -VM $machine -FirstBootDevice (Add-VMDvdDrive -VM $machine -Path (Resolve-FullPath $IsoPath) -Passthru -ErrorAction Stop) -ErrorAction Stop }
        if ($EnableTpm) {
            Set-VMKeyProtector -VM $machine -NewLocalKeyProtector -ErrorAction Stop
            Enable-VMTPM -VM $machine -ErrorAction Stop
        }
    }
    catch {
        # Both were created above, so a second try starts clean.
        if ($machine) { Remove-VM -VM $machine -Force }
        Remove-Item -LiteralPath $disk -Force
        throw
    }
    [pscustomobject]@{ Name = $VMName; Disk = $disk; MemoryGB = $MemoryGB; Processors = $Processors; Switch = $SwitchName; Iso = $IsoPath; Tpm = [bool]$EnableTpm }
}

function Add-VirtualNetworkAdapter {
    <#
    .SYNOPSIS
        Adds a network adapter to a virtual machine.
    .PARAMETER VMName
        Name of the virtual machine.
    .PARAMETER SwitchName
        Virtual switch to connect to.
    .PARAMETER AdapterName
        Name of the new adapter.
    .PARAMETER HyperVHost
        Hyper-V server to use. Leave blank for this computer.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$VMName,

        [Parameter(Mandatory)]
        [string]$SwitchName,

        [string]$AdapterName = 'Network Adapter',

        [string]$HyperVHost
    )

    $server = Get-ServerSplat $HyperVHost
    Add-VMNetworkAdapter @server -VMName $VMName -SwitchName $SwitchName -Name $AdapterName
    Get-VMNetworkAdapter @server -VMName $VMName | Select-Object VMName, Name, SwitchName, MacAddress
}

function New-VirtualCheckpoint {
    <#
    .SYNOPSIS
        Saves the current state of a virtual machine, so that you can go back to it.
    .PARAMETER VMName
        Name of the virtual machine.
    .PARAMETER CheckpointName
        Name of the checkpoint. Leave blank to use the date and time.
    .PARAMETER HyperVHost
        Hyper-V server to use. Leave blank for this computer.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$VMName,

        [string]$CheckpointName,

        [string]$HyperVHost
    )

    $server = Get-ServerSplat $HyperVHost
    $name = if ($CheckpointName) { $CheckpointName } else { 'Manual checkpoint {0:yyyy-MM-dd HHmmss}' -f (Get-Date) }
    Checkpoint-VM @server -Name $VMName -SnapshotName $name
    Get-VMSnapshot @server -VMName $VMName | Select-Object VMName, Name, CreationTime, ParentSnapshotName
}

#endregion

#region 2. Tools: SQL Server

function Get-SqlDatabaseItem {
    # Not in the menu. Returns the databases of SQL Servers, with the name of the instance.
    param([string[]]$ServerInstance, [pscredential]$Credential, [switch]$TrustServerCertificate, [switch]$IncludeSystem)

    Import-Module -Name SqlServer -ErrorAction Stop
    $options = @{ ErrorAction = 'Stop' }
    if ($Credential) { $options.Credential = $Credential }
    if ($TrustServerCertificate) { $options.TrustServerCertificate = $true }
    foreach ($instance in $ServerInstance) {
        try { foreach ($database in Get-SqlDatabase @options -ServerInstance $instance) { if ($IncludeSystem -or -not $database.IsSystemObject) { [pscustomobject]@{ Instance = $instance; Database = $database } } } }
        catch { Write-Error "${instance}: $($_.Exception.Message)" }
    }
}

function Get-SqlDatabaseReport {
    <#
    .SYNOPSIS
        Lists the databases of SQL Servers with their size and state.
    .PARAMETER ServerInstance
        SQL Servers, such as SQL1 or SQL1\SALES.
    .PARAMETER Credential
        SQL Server sign-in. Leave blank to use your Windows account.
    .PARAMETER TrustServerCertificate
        Accept a server certificate that this computer does not trust.
    .PARAMETER IncludeSystem
        Also list system databases such as master.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$ServerInstance,

        [pscredential]$Credential,

        [switch]$TrustServerCertificate,

        [switch]$IncludeSystem
    )

    foreach ($item in Get-SqlDatabaseItem -ServerInstance $ServerInstance -Credential $Credential -TrustServerCertificate:$TrustServerCertificate -IncludeSystem:$IncludeSystem) {
        $database = $item.Database
        [pscustomobject]@{ Server = $item.Instance; Database = $database.Name; Status = "$($database.Status)"; SizeMB = [math]::Round($database.Size, 1); RecoveryModel = "$($database.RecoveryModel)"; Owner = $database.Owner; Created = $database.CreateDate }
    }
}

function Get-SqlBackupReport {
    <#
    .SYNOPSIS
        Shows when the databases of SQL Servers were last backed up.
    .PARAMETER ServerInstance
        SQL Servers, such as SQL1 or SQL1\SALES.
    .PARAMETER Credential
        SQL Server sign-in. Leave blank to use your Windows account.
    .PARAMETER TrustServerCertificate
        Accept a server certificate that this computer does not trust.
    .PARAMETER IncludeSystem
        Also list system databases such as master.
    .PARAMETER MaximumAgeHours
        Hours after which a backup counts as too old.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$ServerInstance,

        [pscredential]$Credential,

        [switch]$TrustServerCertificate,

        [switch]$IncludeSystem,

        [ValidateRange(1, 8760)]
        [int]$MaximumAgeHours = 24
    )

    # SQL Server returns the first day of the calendar when there was never a backup.
    $date = { param([datetime]$Value) if ($Value.Year -gt 1900) { $Value } }
    foreach ($item in Get-SqlDatabaseItem -ServerInstance $ServerInstance -Credential $Credential -TrustServerCertificate:$TrustServerCertificate -IncludeSystem:$IncludeSystem) {
        $database = $item.Database
        $newest = $database.LastBackupDate, $database.LastDifferentialBackupDate, $database.LastLogBackupDate | Sort-Object -Descending | Select-Object -First 1
        [pscustomobject]@{
            Server = $item.Instance; Database = $database.Name; LastFull = & $date $database.LastBackupDate; LastDifferential = & $date $database.LastDifferentialBackupDate; LastLog = & $date $database.LastLogBackupDate
            RecoveryModel = "$($database.RecoveryModel)"; TooOld = $newest -lt (Get-Date).AddHours(-$MaximumAgeHours)
        }
    }
}

function Get-SqlInstance {
    <#
    .SYNOPSIS
        Lists the SQL Server instances that are installed on Windows computers, with edition and patch level.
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

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ScriptBlock {
        $root = 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server'
        $names = Get-Item -LiteralPath "$root\Instance Names\SQL" -ErrorAction SilentlyContinue
        if (-not $names) { return [pscustomobject]@{ Instance = '(none)'; Edition = $null; Version = $null; PatchLevel = $null } }
        foreach ($name in $names.GetValueNames()) {
            $setup = Get-ItemProperty -LiteralPath "$root\$($names.GetValue($name))\Setup"
            [pscustomobject]@{ Instance = $name; Edition = $setup.Edition; Version = $setup.Version; PatchLevel = $setup.PatchLevel }
        }
    }
}

#endregion

#region 2. Tools: Deployment and licensing

function Get-WindowsActivation {
    <#
    .SYNOPSIS
        Shows whether Windows is activated and with which kind of licence.
    .PARAMETER ComputerName
        Computers to use. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    #>
    [CmdletBinding()]
    param(
        [string[]]$ComputerName = @(''),

        [pscredential]$Credential
    )

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ScriptBlock {
        $states = 'Not licensed', 'Activated', 'Grace period', 'Grace period after a hardware change', 'Not genuine', 'Notification', 'Extended grace period'
        $filter = "ApplicationID = '55c92734-d682-4d71-983e-d6ec3f16059f' AND PartialProductKey IS NOT NULL"
        foreach ($product in Get-CimInstance -ClassName SoftwareLicensingProduct -Filter $filter -ErrorAction Stop) {
            [pscustomobject]@{ Product = $product.Name; Channel = $product.ProductKeyChannel; Status = $states[$product.LicenseStatus]; LastKeyCharacters = $product.PartialProductKey; DaysLeft = [math]::Round($product.GracePeriodRemaining / 1440); KmsServer = $product.DiscoveredKeyManagementServiceMachineName }
        }
    }
}

function Install-ProductKey {
    <#
    .SYNOPSIS
        Installs a product key on Windows computers and activates it.
    .PARAMETER ProductKey
        Product key to install.
    .PARAMETER ComputerName
        Computers to use. Leave blank for this computer.
    .PARAMETER Credential
        Account to use on the remote computers.
    .PARAMETER SkipActivation
        Do not activate now.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9]{5}(-[A-Za-z0-9]{5}){4}$', ErrorMessage = 'Enter a product key with five groups of five characters.')]
        [string]$ProductKey,

        [string[]]$ComputerName = @(''),

        [pscredential]$Credential,

        [switch]$SkipActivation
    )

    Invoke-OnComputer -ComputerName $ComputerName -Credential $Credential -ArgumentList $ProductKey, ([bool]$SkipActivation) -ScriptBlock {
        param($ProductKey, $SkipActivation)
        $script = "$env:SystemRoot\System32\slmgr.vbs"
        $steps = @(, @('/ipk', $ProductKey))
        if (-not $SkipActivation) { $steps += , @('/ato') }
        foreach ($step in $steps) {
            $answer = (& "$env:SystemRoot\System32\cscript.exe" //NoLogo $script @step) -join ' '
            # The message can repeat the key, which must not end up in a log or an export.
            $answer = $answer.Replace($ProductKey, '(product key)').Trim()
            if ($LASTEXITCODE -ne 0) { throw "slmgr $($step[0]) failed (exit code $LASTEXITCODE). $answer" }
            [pscustomobject]@{ Step = if ($step[0] -eq '/ipk') { 'Install key' } else { 'Activate' }; Answer = $answer }
        }
    }
}

function Install-KmsClientKey {
    <#
    .SYNOPSIS
        Installs Microsoft's public client key for this edition of Windows, so that it activates with the KMS server of your organization.
    .PARAMETER KmsServer
        KMS server to use, such as kms.contoso.com. Leave blank to find it in DNS.
    #>
    [CmdletBinding()]
    param(
        [string]$KmsServer
    )

    # https://learn.microsoft.com/windows-server/get-started/kms-client-activation-keys
    $keys = @{
        'Professional' = 'W269N-WFGWX-YVC9B-4J6C9-T83GX'; 'Enterprise' = 'NPPR9-FWDCX-D2C8J-H872K-2YT43'; 'Education' = 'NW6C2-QMPVW-D7KKK-3GKT6-VCFB2'
        'ServerStandard 26100' = 'TVRH6-WHNXV-R9WG3-9XRFY-MY832'; 'ServerDatacenter 26100' = 'D764K-2NDRG-47T6Q-P8T8W-YP6DF'
        'ServerStandard 20348' = 'VDYBN-27WPP-V4HQT-9VMD4-VMK7H'; 'ServerDatacenter 20348' = 'WX4NM-KYWYW-QJJR4-XV3QB-6VM33'
        'ServerStandard 17763' = 'N69G4-B89J2-4G8F4-WWYCC-J464C'; 'ServerDatacenter 17763' = 'WMDGN-G9PQG-XVVXX-R3X43-63DFG'
        'ServerStandard 14393' = 'WC2BQ-8NRM3-FDDYY-2BFGV-KHKQY'; 'ServerDatacenter 14393' = 'CB7KF-BWN84-R7R2Y-793K2-8XDDG'
    }
    # The name of the edition is translated in some languages. This identifier is not.
    $current = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    $edition = if ($current.EditionID -like 'Server*') { "$($current.EditionID) $($current.CurrentBuildNumber)" } else { $current.EditionID }
    if (-not $keys[$edition]) { throw "There is no KMS client key for $edition in this tool." }
    $service = Get-CimInstance -ClassName SoftwareLicensingService -ErrorAction Stop
    $null = Invoke-CimMethod -InputObject $service -MethodName InstallProductKey -Arguments @{ ProductKey = $keys[$edition] } -ErrorAction Stop
    if ($KmsServer) { $null = Invoke-CimMethod -InputObject $service -MethodName SetKeyManagementServiceMachine -Arguments @{ MachineName = $KmsServer } -ErrorAction Stop }
    $answer = try {
        $filter = "ApplicationID = '55c92734-d682-4d71-983e-d6ec3f16059f' AND PartialProductKey IS NOT NULL"
        Get-CimInstance -ClassName SoftwareLicensingProduct -Filter $filter | Invoke-CimMethod -MethodName Activate -ErrorAction Stop | Out-Null
        'Activated'
    }
    catch { "The key was installed, but activation failed: $($_.Exception.Message)" }
    [pscustomobject]@{ Edition = $edition; Result = $answer }
}

function Set-ImageProductKey {
    <#
    .SYNOPSIS
        Puts a product key in a Windows image that is mounted in a folder.
    .PARAMETER MountPath
        Folder where the image is mounted.
    .PARAMETER ProductKey
        Product key for the image.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$MountPath,

        [Parameter(Mandatory)]
        [ValidatePattern('^[A-Za-z0-9]{5}(-[A-Za-z0-9]{5}){4}$', ErrorMessage = 'Enter a product key with five groups of five characters.')]
        [string]$ProductKey
    )

    Import-DismModule
    $null = Set-WindowsProductKey -Path $MountPath -ProductKey $ProductKey -ErrorAction Stop
    "The product key was added to the image in $MountPath. Save the image when you unmount it."
}

function New-UnattendedSetup {
    <#
    .SYNOPSIS
        Creates an answer file (Autounattend.xml) for Windows Server, and optionally an ISO file that installs without questions.
    .PARAMETER OutputFolder
        Folder for the files.
    .PARAMETER Edition
        Exact name of the edition on the ISO file.
    .PARAMETER TimeZone
        Windows time zone name, such as Romance Standard Time.
    .PARAMETER Locale
        Language and keyboard.
    .PARAMETER ProductKey
        Product key. Leave blank for evaluation media.
    .PARAMETER EnableWinRM
        Turn on PowerShell remoting at the first sign-in.
    .PARAMETER InstallOpenSSHServer
        Install the SSH server at the first sign-in.
    .PARAMETER SourceIso
        Windows Server ISO file. Enter this to also build an ISO file. Needs an administrator and oscdimg.exe from the Windows ADK.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$OutputFolder,

        [string]$Edition = 'Windows Server 2025 Standard (Desktop Experience)',

        [string]$TimeZone = 'UTC',

        [ValidateSet('en-US', 'en-GB', 'fr-FR', 'de-DE', 'es-ES')]
        [string]$Locale = 'en-US',

        [ValidatePattern('^[A-Za-z0-9]{5}(-[A-Za-z0-9]{5}){4}$', ErrorMessage = 'Enter a product key with five groups of five characters.')]
        [string]$ProductKey,

        [switch]$EnableWinRM,

        [switch]$InstallOpenSSHServer,

        [string]$SourceIso
    )

    if ($SourceIso) {
        if (-not (Test-Path -LiteralPath $SourceIso -PathType Leaf)) { throw "$SourceIso was not found." }
        $oscdimg = Get-Command oscdimg.exe, "${env:ProgramFiles(x86)}\Windows Kits\10\Assessment and Deployment Kit\Deployment Tools\amd64\Oscdimg\oscdimg.exe" -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $oscdimg) { throw 'Oscdimg.exe was not found. Install the Deployment Tools of the Windows ADK.' }
        $SourceIso = Resolve-FullPath $SourceIso
    }
    $folder = (New-Item -ItemType Directory -Path (Resolve-FullPath $OutputFolder) -Force -ErrorAction Stop).FullName
    $escape = { param([string]$Value) [Security.SecurityElement]::Escape($Value) }
    $escapedEdition = & $escape $Edition
    $escapedTimeZone = & $escape $TimeZone
    $escapedLocale = & $escape $Locale

    $productKeyXml = if ($ProductKey) {
        "<ProductKey><Key>$(& $escape $ProductKey)</Key><WillShowUI>OnError</WillShowUI></ProductKey>"
    }
    else {
        ''
    }

    $firstLogonCommands = [Collections.Generic.List[string]]::new()
    $order = 1
    if ($EnableWinRM) {
        $firstLogonCommands.Add(@"
          <SynchronousCommand wcm:action="add">
            <Order>$order</Order>
            <Description>Enable PowerShell remoting</Description>
            <CommandLine>powershell.exe -NoProfile -ExecutionPolicy Bypass -Command &quot;Enable-PSRemoting -SkipNetworkProfileCheck -Force&quot;</CommandLine>
          </SynchronousCommand>
"@)
        $order++
    }
    if ($InstallOpenSSHServer) {
        $firstLogonCommands.Add(@"
          <SynchronousCommand wcm:action="add">
            <Order>$order</Order>
            <Description>Install OpenSSH Server</Description>
            <CommandLine>powershell.exe -NoProfile -ExecutionPolicy Bypass -Command &quot;Add-WindowsCapability -Online -Name OpenSSH.Server~~~~0.0.1.0; Set-Service sshd -StartupType Automatic; Start-Service sshd&quot;</CommandLine>
          </SynchronousCommand>
"@)
    }
    $firstLogonXml = if ($firstLogonCommands.Count -gt 0) {
        "<FirstLogonCommands>`n$($firstLogonCommands -join "`n")`n        </FirstLogonCommands>"
    }
    else {
        ''
    }

    $unattendXml = @"
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State">
  <settings pass="windowsPE">
    <component name="Microsoft-Windows-International-Core-WinPE" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <SetupUILanguage><UILanguage>$escapedLocale</UILanguage></SetupUILanguage>
      <InputLocale>$escapedLocale</InputLocale>
      <SystemLocale>$escapedLocale</SystemLocale>
      <UILanguage>$escapedLocale</UILanguage>
      <UserLocale>$escapedLocale</UserLocale>
    </component>
    <component name="Microsoft-Windows-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <DiskConfiguration>
        <Disk wcm:action="add">
          <DiskID>0</DiskID>
          <WillWipeDisk>true</WillWipeDisk>
          <CreatePartitions>
            <CreatePartition wcm:action="add"><Order>1</Order><Size>100</Size><Type>EFI</Type></CreatePartition>
            <CreatePartition wcm:action="add"><Order>2</Order><Size>16</Size><Type>MSR</Type></CreatePartition>
            <CreatePartition wcm:action="add"><Order>3</Order><Extend>true</Extend><Type>Primary</Type></CreatePartition>
          </CreatePartitions>
          <ModifyPartitions>
            <ModifyPartition wcm:action="add"><Order>1</Order><PartitionID>1</PartitionID><Format>FAT32</Format><Label>System</Label></ModifyPartition>
            <ModifyPartition wcm:action="add"><Order>2</Order><PartitionID>3</PartitionID><Format>NTFS</Format><Label>Windows</Label><Letter>C</Letter></ModifyPartition>
          </ModifyPartitions>
        </Disk>
      </DiskConfiguration>
      <ImageInstall>
        <OSImage>
          <InstallFrom><MetaData wcm:action="add"><Key>/IMAGE/NAME</Key><Value>$escapedEdition</Value></MetaData></InstallFrom>
          <InstallTo><DiskID>0</DiskID><PartitionID>3</PartitionID></InstallTo>
          <WillShowUI>OnError</WillShowUI>
        </OSImage>
      </ImageInstall>
      <UserData>
        <AcceptEula>true</AcceptEula>
        <FullName>Administrator</FullName>
        <Organization>IT</Organization>
        $productKeyXml
      </UserData>
    </component>
  </settings>
  <settings pass="specialize">
    <component name="Microsoft-Windows-International-Core" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <InputLocale>$escapedLocale</InputLocale><SystemLocale>$escapedLocale</SystemLocale><UILanguage>$escapedLocale</UILanguage><UserLocale>$escapedLocale</UserLocale>
    </component>
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <ComputerName>*</ComputerName><TimeZone>$escapedTimeZone</TimeZone>
    </component>
  </settings>
  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-Shell-Setup" processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS">
      <OOBE><HideEULAPage>true</HideEULAPage><ProtectYourPC>1</ProtectYourPC></OOBE>
      $firstLogonXml
    </component>
  </settings>
</unattend>
"@
    $answerFile = Join-Path $folder 'Autounattend.xml'
    Set-Content -LiteralPath $answerFile -Value $unattendXml -Encoding utf8 -ErrorAction Stop
    [pscustomobject]@{ File = $answerFile; Use = 'Put it in the top folder of the installation disc or a USB drive.' }
    if (-not $SourceIso) { return }

    $work = Join-Path ([IO.Path]::GetTempPath()) "WindowsSetup-$([guid]::NewGuid())"
    $mounted = $false
    try {
        $image = Mount-DiskImage -ImagePath $SourceIso -PassThru -ErrorAction Stop
        $mounted = $true
        $letter = ($image | Get-Volume -ErrorAction Stop).DriveLetter
        # Robocopy uses exit codes up to 7 for success, so Invoke-NativeTool cannot run it.
        $null = & "$env:SystemRoot\System32\robocopy.exe" "${letter}:\" $work /E /R:2 /W:1
        if ($LASTEXITCODE -gt 7) { throw "The files of the ISO could not be copied (robocopy exit code $LASTEXITCODE)." }
        Copy-Item -LiteralPath $answerFile -Destination $work -Force -ErrorAction Stop
        $iso = Join-Path $folder "$($Edition -replace '[^A-Za-z0-9]+', '_')-Unattended.iso"
        $null = & $oscdimg.Source -m -o -u2 -udfver102 "-bootdata:2#p0,e,b$work\boot\etfsboot.com#pEF,e,b$work\efi\microsoft\boot\efisys.bin" $work $iso
        if ($LASTEXITCODE -ne 0) { throw "Oscdimg failed (exit code $LASTEXITCODE)." }
        [pscustomobject]@{ File = $iso; Use = 'Start a computer or virtual machine with it.' }
    }
    finally {
        if ($mounted) { $null = Dismount-DiskImage -ImagePath $SourceIso -ErrorAction SilentlyContinue }
        if (Test-Path -LiteralPath $work) { Remove-Item -LiteralPath $work -Recurse -Force }
    }
}

#endregion

#region 2. Tools: Microsoft 365 and Entra

function Connect-CloudGraph {
    # Not in the menu. Signs in to Microsoft Graph, unless there is already a sign-in with the needed permissions.
    param([string[]]$Scope)

    Import-Module -Name Microsoft.Graph.Authentication -ErrorAction Stop
    $context = Get-MgContext
    if ($context.AuthType -eq 'AppOnly') { return }
    $missing = @($Scope | Where-Object { $_ -notin $context.Scopes })
    if (-not $context -or $missing) { $null = Connect-MgGraph -Scopes $Scope -NoWelcome -ErrorAction Stop }
}

function Get-GraphItem {
    # Not in the menu. Returns all items of a Microsoft Graph list, page by page.
    param([string]$Uri)

    while ($Uri) {
        $page = Invoke-MgGraphRequest -Method GET -Uri $Uri -OutputType PSObject -ErrorAction Stop
        $page.value
        $Uri = $page.'@odata.nextLink'
    }
}

function Connect-CloudExchange {
    # Not in the menu. Signs in to Exchange Online, unless there is already a sign-in.
    Import-Module -Name ExchangeOnlineManagement -ErrorAction Stop
    if (-not (Get-ConnectionInformation | Where-Object { $_.State -eq 'Connected' -and $_.TokenStatus -eq 'Active' -and -not $_.IsEopSession })) { Connect-ExchangeOnline -ShowBanner:$false -ErrorAction Stop }
}

function Set-CloudUserLicense {
    # Not in the menu. Adds or removes one license for several users.
    param([string[]]$User, [string]$License, [switch]$Remove)

    Connect-CloudGraph -Scope 'User.ReadWrite.All', 'Organization.Read.All'
    $sku = @(Get-GraphItem -Uri 'https://graph.microsoft.com/v1.0/subscribedSkus' | Where-Object skuPartNumber -EQ $License)
    if ($sku.Count -ne 1) { throw "Your organization has no license named $License. The tool ""License overview"" lists the names." }
    $body = if ($Remove) { @{ addLicenses = @(); removeLicenses = @($sku[0].skuId) } } else { @{ addLicenses = @(@{ skuId = $sku[0].skuId; disabledPlans = @() }); removeLicenses = @() } }
    foreach ($name in $User) {
        $result = try {
            $null = Invoke-MgGraphRequest -Method POST -Uri "https://graph.microsoft.com/v1.0/users/$([uri]::EscapeDataString($name))/assignLicense" -Body ($body | ConvertTo-Json -Depth 5) -ContentType 'application/json' -ErrorAction Stop
            if ($Remove) { 'Removed' } else { 'Added' }
        }
        catch { $_.ErrorDetails.Message ?? $_.Exception.Message }
        [pscustomobject]@{ User = $name; License = $License; Result = $result }
    }
}

function Get-AppPermissionRisk {
    <#
    .SYNOPSIS
        Finds Entra applications whose permissions would do serious damage if the application were compromised.
    .PARAMETER IncludeMicrosoft
        Also list applications that Microsoft owns.
    #>
    [CmdletBinding()]
    param(
        [switch]$IncludeMicrosoft
    )

    Connect-CloudGraph -Scope 'Application.Read.All', 'Directory.Read.All'
    $critical = @(
        'AppRoleAssignment.ReadWrite.All', 'Application.ReadWrite.All', 'Directory.ReadWrite.All', 'Domain.ReadWrite.All'
        'DeviceManagementConfiguration.ReadWrite.All', 'DeviceManagementManagedDevices.PrivilegedOperations.All', 'DeviceManagementRBAC.ReadWrite.All'
        'DeviceManagementScripts.ReadWrite.All', 'Group.ReadWrite.All', 'GroupMember.ReadWrite.All', 'Organization.ReadWrite.All'
        'Policy.ReadWrite.AuthenticationMethod', 'Policy.ReadWrite.ConditionalAccess', 'Policy.ReadWrite.PermissionGrant'
        'PrivilegedAccess.ReadWrite.AzureADGroup', 'PrivilegedAssignmentSchedule.ReadWrite.AzureADGroup', 'PrivilegedEligibilitySchedule.ReadWrite.AzureADGroup'
        'RoleAssignmentSchedule.ReadWrite.Directory', 'RoleEligibilitySchedule.ReadWrite.Directory', 'RoleManagement.ReadWrite.Directory', 'RoleManagementPolicy.ReadWrite.Directory'
        'User.DeleteRestore.All', 'User.EnableDisableAccount.All', 'User.ReadWrite.All', 'User-PasswordProfile.ReadWrite.All', 'UserAuthenticationMethod.ReadWrite.All'
        'Exchange.ManageAsApp'
    )
    $high = @(
        'Application.ReadWrite.OwnedBy', 'BitlockerKey.Read.All', 'ChannelMessage.Read.All', 'Chat.Read.All', 'Chat.ReadWrite.All', 'DeviceLocalCredential.Read.All'
        'Directory.AccessAsUser.All', 'EWS.AccessAsUser.All', 'Files.Read.All', 'Files.ReadWrite.All', 'full_access_as_app', 'Mail.Read', 'Mail.Read.All', 'Mail.ReadWrite', 'Mail.ReadWrite.All'
        'Mail.Send', 'Mail.Send.All', 'MailboxSettings.ReadWrite', 'Sites.FullControl.All', 'Sites.Manage.All', 'Sites.Read.All', 'Sites.ReadWrite.All'
        'AllSites.FullControl', 'AllSites.Manage', 'AllSites.Write'
    )
    $resources = @{
        '00000003-0000-0000-c000-000000000000' = 'Microsoft Graph'
        '00000002-0000-0ff1-ce00-000000000000' = 'Exchange Online'
        '00000003-0000-0ff1-ce00-000000000000' = 'SharePoint Online'
    }
    # The two tenants that own Microsoft's applications.
    $skippedTenants = if ($IncludeMicrosoft) { @() } else { 'f8cdef31-a31e-4b4a-93e4-5f571e91255a', '72f988bf-86f1-41af-91ab-2d7cd011db47' }
    $api = 'https://graph.microsoft.com/v1.0'
    $principals = @{}
    Get-GraphItem -Uri "$api/servicePrincipals?`$select=id,appId,displayName,accountEnabled,appOwnerOrganizationId,servicePrincipalType,verifiedPublisher&`$top=999" | ForEach-Object { $principals[$_.id] = $_ }

    # One entry for each application, resource and kind of access.
    $found = @{}
    function Add-Permission {
        param([string]$PrincipalId, [string]$Resource, [string]$Access, [string]$Permission, [string]$UserId)
        $principal = $principals[$PrincipalId]
        if (-not $principal -or ($Permission -notin $critical -and $Permission -notin $high)) { return }
        if ($principal.appOwnerOrganizationId -in $skippedTenants) { return }
        $key = "$PrincipalId|$Resource|$Access"
        if (-not $found.ContainsKey($key)) {
            $found[$key] = @{ Principal = $principal; Resource = $Resource; Access = $Access; Permission = [Collections.Generic.SortedSet[string]]::new(); User = [Collections.Generic.HashSet[string]]::new() }
        }
        $null = $found[$key].Permission.Add($Permission)
        if ($UserId) { $null = $found[$key].User.Add($UserId) }
    }

    $resourceNames = @{}
    foreach ($resource in $principals.Values | Where-Object { $resources.ContainsKey([string]$_.appId) }) {
        $resourceNames[$resource.id] = $resources[[string]$resource.appId]
        $roles = @{}
        (Invoke-MgGraphRequest -Method GET -Uri "$api/servicePrincipals/$($resource.id)?`$select=appRoles" -OutputType PSObject -ErrorAction Stop).appRoles | ForEach-Object { $roles[[string]$_.id] = $_.value }
        foreach ($assignment in Get-GraphItem -Uri "$api/servicePrincipals/$($resource.id)/appRoleAssignedTo?`$top=999") {
            Add-Permission -PrincipalId $assignment.principalId -Resource $resourceNames[$resource.id] -Access 'Application' -Permission $roles[[string]$assignment.appRoleId]
        }
    }
    foreach ($grant in Get-GraphItem -Uri "$api/oauth2PermissionGrants?`$top=999") {
        if (-not $resourceNames.ContainsKey($grant.resourceId)) { continue }
        $access = if ($grant.consentType -eq 'AllPrincipals') { 'AllUsers' } else { 'SomeUsers' }
        foreach ($scope in $grant.scope -split '\s+' | Where-Object { $_ }) {
            Add-Permission -PrincipalId $grant.clientId -Resource $resourceNames[$grant.resourceId] -Access $access -Permission $scope -UserId $grant.principalId
        }
    }

    $owners = @{}
    foreach ($entry in $found.Values | Sort-Object { $_.Principal.displayName }, { $_.Resource }, { $_.Access }) {
        $principal = $entry.Principal
        if (-not $owners.ContainsKey($principal.id)) { $owners[$principal.id] = @(Get-GraphItem -Uri "$api/servicePrincipals/$($principal.id)/owners?`$select=id,displayName") }
        [pscustomobject]@{
            Application       = $principal.displayName
            Risk              = if (@($entry.Permission | Where-Object { $_ -in $critical }).Count) { 'Critical' } else { 'High' }
            Access            = $entry.Access
            Resource          = $entry.Resource
            Permission        = @($entry.Permission)
            UserCount         = if ($entry.Access -eq 'SomeUsers') { $entry.User.Count }
            Owner             = @($owners[$principal.id].displayName | Where-Object { $_ })
            VerifiedPublisher = $principal.verifiedPublisher.displayName
            Enabled           = $principal.accountEnabled
            Type              = $principal.servicePrincipalType
            AppId             = $principal.appId
            OwnerTenantId     = $principal.appOwnerOrganizationId
        }
    }
}

function Get-AppSecretExpiry {
    <#
    .SYNOPSIS
        Lists the secrets and certificates of Entra applications that have expired or expire soon.
    .PARAMETER Days
        Days to look ahead.
    .PARAMETER IncludeSaml
        Also check the signing certificates for single sign-on (SAML).
    .PARAMETER All
        List every secret and certificate.
    #>
    [CmdletBinding()]
    param(
        [ValidateRange(0, 3650)]
        [int]$Days = 30,

        [switch]$IncludeSaml,

        [switch]$All
    )

    Connect-CloudGraph -Scope 'Application.Read.All'
    $api = 'https://graph.microsoft.com/v1.0'
    $now = [datetime]::UtcNow
    $soon = $now.AddDays($Days)
    $cutoff = if ($All) { [datetime]::MaxValue } else { $soon }
    function Get-CredentialRow {
        param($Application, [string]$Collection, [string]$Type, [object[]]$Entry)
        $dated = @($Entry | Where-Object { $_.endDateTime } | ForEach-Object {
                [pscustomobject]@{ Name = $_.displayName; Id = $_.keyId; Start = $_.startDateTime ? ([datetime]$_.startDateTime).ToUniversalTime() : $null; End = ([datetime]$_.endDateTime).ToUniversalTime() }
            })
        $selected = @($dated | Where-Object { $_.End -le $cutoff })
        if (-not $selected.Count) { return }

        $latest = ($dated | Measure-Object -Property End -Maximum).Maximum
        $owners = @(Get-GraphItem -Uri "$api/$Collection/$($Application.id)/owners?`$select=id,displayName,userPrincipalName" | ForEach-Object { $_.userPrincipalName ?? $_.displayName })
        foreach ($item in $selected) {
            [pscustomobject]@{
                Application   = $Application.displayName
                Type          = $Type
                Status        = if ($item.End -lt $now) { 'Expired' } elseif ($item.End -le $soon) { 'Expiring' } else { 'Valid' }
                DaysRemaining = [int][Math]::Floor(($item.End - $now).TotalDays)
                Expires       = $item.End.ToLocalTime()
                LifetimeDays  = if ($item.Start) { [int][Math]::Round(($item.End - $item.Start).TotalDays) }
                HasNewer      = $latest -gt $item.End
                Credential    = $item.Name
                Owner         = $owners
                AppId         = $Application.appId
                KeyId         = $item.Id
            }
        }
    }
    $(
        foreach ($application in Get-GraphItem -Uri "$api/applications?`$select=id,appId,displayName,passwordCredentials,keyCredentials&`$top=500") {
            Get-CredentialRow -Application $application -Collection 'applications' -Type 'Secret' -Entry $application.passwordCredentials
            Get-CredentialRow -Application $application -Collection 'applications' -Type 'Certificate' -Entry $application.keyCredentials
        }
        if ($IncludeSaml) {
            foreach ($principal in Get-GraphItem -Uri "$api/servicePrincipals?`$select=id,appId,displayName,preferredSingleSignOnMode,keyCredentials&`$top=500") {
                if ($principal.preferredSingleSignOnMode -ne 'saml') { continue }
                # Each signing certificate is stored twice, once to sign and once to verify.
                Get-CredentialRow -Application $principal -Collection 'servicePrincipals' -Type 'SAML' -Entry @($principal.keyCredentials | Where-Object usage -EQ 'Verify')
            }
        }
    ) | Sort-Object Expires
}

function Get-MfaReport {
    <#
    .SYNOPSIS
        Shows how well each Entra user is protected by multifactor authentication. Needs Entra ID P1 or P2.
    .PARAMETER GapsOnly
        Only list users who need a better sign-in method.
    .PARAMETER ExcludeGuests
        Leave out guests.
    #>
    [CmdletBinding()]
    param(
        [switch]$GapsOnly,

        [switch]$ExcludeGuests
    )

    Connect-CloudGraph -Scope 'AuditLog.Read.All'
    $order = 'None', 'Weak', 'Strong', 'PhishingResistant'
    Get-GraphItem -Uri 'https://graph.microsoft.com/v1.0/reports/authenticationMethods/userRegistrationDetails?$top=999' | ForEach-Object {
        $methods = @($_.methodsRegistered | Where-Object { $_ })
        $phone = @($methods -match '^(?:(?:mobile|alternateMobile|office)Phone|mobileSMS|mobileCall|alternateMobileCall|sms)$')
        $rating = if ($methods -match '^(?:fido|passKey|windowsHello|macOsSecureEnclave)') { 'PhishingResistant' }
        elseif ($methods -match '^(?:microsoftAuthenticator|.*OneTimePasscode$|externalAuthMethod$|appNotification$|appCode$)') { 'Strong' }
        elseif ($phone.Count) { 'Weak' }
        else { 'None' }

        [pscustomobject]@{
            UserPrincipalName = $_.userPrincipalName
            DisplayName       = $_.userDisplayName
            IsAdmin           = [bool]$_.isAdmin
            UserType          = $_.userType
            Rating            = $rating
            WeakAlternative   = $phone.Count -gt 0 -and $rating -in 'Strong', 'PhishingResistant'
            Methods           = $methods
            DefaultMethod     = $_.defaultMfaMethod
            IsMfaCapable      = $_.isMfaCapable
            LastUpdated       = $_.lastUpdatedDateTime
        }
    } | Where-Object {
        (-not $ExcludeGuests -or $_.UserType -ne 'guest') -and
        (-not $GapsOnly -or $_.Rating -in 'None', 'Weak' -or ($_.IsAdmin -and $_.Rating -ne 'PhishingResistant'))
    } | Sort-Object @{ Expression = 'IsAdmin'; Descending = $true }, { $order.IndexOf($_.Rating) }, UserPrincipalName
}

function Get-LicenseReport {
    <#
    .SYNOPSIS
        Lists the Microsoft 365 licenses of your organization and how many are free.
    #>
    [CmdletBinding()]
    param()

    Connect-CloudGraph -Scope 'Organization.Read.All'
    Get-GraphItem -Uri 'https://graph.microsoft.com/v1.0/subscribedSkus' | Sort-Object skuPartNumber | ForEach-Object {
        [pscustomobject]@{ License = $_.skuPartNumber; Status = $_.capabilityStatus; Owned = $_.prepaidUnits.enabled; Used = $_.consumedUnits; Free = $_.prepaidUnits.enabled - $_.consumedUnits }
    }
}

function Add-UserLicense {
    <#
    .SYNOPSIS
        Assigns a Microsoft 365 license to users.
    .PARAMETER User
        Sign-in names of the users, such as ann@contoso.com.
    .PARAMETER License
        Name of the license from the license overview, such as SPE_E3.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$User,

        [Parameter(Mandatory)]
        [string]$License
    )

    Set-CloudUserLicense -User $User -License $License
}

function Remove-UserLicense {
    <#
    .SYNOPSIS
        Removes a Microsoft 365 license from users.
    .PARAMETER User
        Sign-in names of the users, such as ann@contoso.com.
    .PARAMETER License
        Name of the license from the license overview, such as SPE_E3.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string[]]$User,

        [Parameter(Mandatory)]
        [string]$License
    )

    Set-CloudUserLicense -User $User -License $License -Remove
}

function Rename-CloudUser {
    <#
    .SYNOPSIS
        Changes the sign-in name (UPN) of an Entra user.
    .PARAMETER User
        Current sign-in name.
    .PARAMETER NewName
        New sign-in name, such as ann.lee@contoso.com.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$User,

        [Parameter(Mandatory)]
        [mailaddress]$NewName
    )

    Connect-CloudGraph -Scope 'User.ReadWrite.All'
    $null = Invoke-MgGraphRequest -Method PATCH -Uri "https://graph.microsoft.com/v1.0/users/$([uri]::EscapeDataString($User))" -Body (@{ userPrincipalName = $NewName.Address } | ConvertTo-Json) -ContentType 'application/json' -ErrorAction Stop
    [pscustomobject]@{ Before = $User; Now = $NewName.Address }
}

function Import-CloudUserName {
    <#
    .SYNOPSIS
        Changes the sign-in names (UPN) of many Entra users from a CSV file.
    .PARAMETER Path
        CSV file with the columns UserId and NewUserPrincipalName.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Path
    )

    $rows = @(Import-Csv -LiteralPath $Path -ErrorAction Stop)
    if (-not $rows) { throw 'The file has no rows.' }
    foreach ($row in $rows) { if (-not $row.UserId -or "$($row.NewUserPrincipalName)" -notmatch '^[^@\s]+@[^@\s]+$') { throw 'Every row needs a UserId and a valid NewUserPrincipalName. Nothing was changed.' } }
    Connect-CloudGraph -Scope 'User.ReadWrite.All'
    foreach ($row in $rows) {
        $result = try { $null = Rename-CloudUser -User $row.UserId -NewName $row.NewUserPrincipalName; 'Changed' } catch { $_.ErrorDetails.Message ?? $_.Exception.Message }
        [pscustomobject]@{ Before = $row.UserId; New = $row.NewUserPrincipalName; Result = $result }
    }
}

function Get-DeletedCloudUser {
    <#
    .SYNOPSIS
        Lists deleted Entra users that can still be restored.
    #>
    [CmdletBinding()]
    param()

    Connect-CloudGraph -Scope 'User.Read.All'
    Get-GraphItem -Uri 'https://graph.microsoft.com/v1.0/directory/deletedItems/microsoft.graph.user?$select=id,displayName,userPrincipalName,deletedDateTime&$top=100' | ForEach-Object {
        # Entra puts the identifier in front of the name of a deleted user.
        [pscustomobject]@{ Name = $_.displayName; SignInName = $_.userPrincipalName -replace "^$($_.id -replace '-')"; Deleted = $_.deletedDateTime; GoneAfter = ([datetime]$_.deletedDateTime).AddDays(30); Id = $_.id }
    }
}

function Restore-CloudUser {
    <#
    .SYNOPSIS
        Restores deleted Entra users.
    .PARAMETER Id
        Identifiers from the list of deleted users.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [guid[]]$Id
    )

    Connect-CloudGraph -Scope 'User.DeleteRestore.All'
    foreach ($item in $Id) {
        $user = Invoke-MgGraphRequest -Method POST -Uri "https://graph.microsoft.com/v1.0/directory/deletedItems/$item/restore" -OutputType PSObject -ErrorAction Stop
        [pscustomobject]@{ Name = $user.displayName; SignInName = $user.userPrincipalName; Id = $item }
    }
}

function Remove-DeletedCloudUser {
    <#
    .SYNOPSIS
        Permanently deletes Entra users that were deleted before.
    .PARAMETER Id
        Identifiers from the list of deleted users.
    .PARAMETER All
        Delete all of them.
    #>
    [CmdletBinding()]
    param(
        [guid[]]$Id,

        [switch]$All
    )

    if ([bool]$Id -eq [bool]$All) { throw 'Enter either identifiers or choose all.' }
    Connect-CloudGraph -Scope 'User.DeleteRestore.All', 'User.Read.All'
    $users = @(Get-DeletedCloudUser)
    if ($Id) {
        # Other deleted objects, such as groups, have identifiers too.
        foreach ($item in $Id) { if ("$item" -notin $users.Id) { throw "$item is not a deleted user. Nothing was deleted." } }
        $users = @($users | Where-Object { $_.Id -in "$Id".Split(' ') })
    }
    foreach ($user in $users) {
        $result = try { $null = Invoke-MgGraphRequest -Method DELETE -Uri "https://graph.microsoft.com/v1.0/directory/deletedItems/$($user.Id)" -ErrorAction Stop; 'Deleted for good' } catch { $_.ErrorDetails.Message ?? $_.Exception.Message }
        [pscustomobject]@{ Name = $user.Name; SignInName = $user.SignInName; Result = $result }
    }
}

function Send-CloudMail {
    <#
    .SYNOPSIS
        Sends an email from your own Microsoft 365 mailbox.
    .PARAMETER To
        Recipients.
    .PARAMETER Cc
        Recipients of a copy.
    .PARAMETER Subject
        Subject.
    .PARAMETER Body
        Text of the message.
    .PARAMETER Html
        The text is HTML.
    .PARAMETER AttachmentPath
        Files to attach, up to 3 MB in total.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [mailaddress[]]$To,

        [mailaddress[]]$Cc,

        [Parameter(Mandatory)]
        [string]$Subject,

        [Parameter(Mandatory)]
        [string]$Body,

        [switch]$Html,

        [string[]]$AttachmentPath
    )

    $files = @(foreach ($path in $AttachmentPath) { Get-Item -LiteralPath $path -ErrorAction Stop })
    if (($files | Measure-Object -Property Length -Sum).Sum -gt 3MB) { throw 'The attachments are larger than 3 MB.' }
    $message = @{
        subject = $Subject; body = @{ contentType = if ($Html) { 'HTML' } else { 'Text' }; content = $Body }
        toRecipients = @($To | ForEach-Object { @{ emailAddress = @{ address = $_.Address } } }); ccRecipients = @($Cc | Where-Object { $_ } | ForEach-Object { @{ emailAddress = @{ address = $_.Address } } })
        attachments = @($files | ForEach-Object { @{ '@odata.type' = '#microsoft.graph.fileAttachment'; name = $_.Name; contentBytes = [Convert]::ToBase64String([IO.File]::ReadAllBytes($_.FullName)) } })
    }
    Connect-CloudGraph -Scope 'Mail.Send'
    $null = Invoke-MgGraphRequest -Method POST -Uri 'https://graph.microsoft.com/v1.0/me/sendMail' -Body (@{ message = $message; saveToSentItems = $true } | ConvertTo-Json -Depth 8) -ContentType 'application/json' -ErrorAction Stop
    [pscustomobject]@{ To = "$To"; Subject = $Subject; Attachments = $files.Count; Sent = Get-Date }
}

function Get-MailboxAuditStatus {
    <#
    .SYNOPSIS
        Shows whether Exchange Online records who opens and changes mailboxes.
    #>
    [CmdletBinding()]
    param()

    Connect-CloudExchange
    Get-OrganizationConfig | Select-Object Name, @{ Name = 'MailboxAuditing'; Expression = { -not $_.AuditDisabled } }
}

function Enable-MailboxAudit {
    <#
    .SYNOPSIS
        Makes Exchange Online record who opens and changes mailboxes, for the whole organization.
    #>
    [CmdletBinding()]
    param()

    Connect-CloudExchange
    Set-OrganizationConfig -AuditDisabled:$false -ErrorAction Stop
    Get-MailboxAuditStatus
}

function Get-InboxRuleEvent {
    <#
    .SYNOPSIS
        Lists inbox rules that were created or changed. Attackers use these rules to hide or forward mail.
    .PARAMETER Days
        How many days to look back.
    .PARAMETER User
        Only list these users.
    #>
    [CmdletBinding()]
    param(
        [ValidateRange(1, 180)]
        [int]$Days = 1,

        [string[]]$User
    )

    Connect-CloudExchange
    $options = @{ StartDate = [datetime]::UtcNow.AddDays(-$Days); EndDate = [datetime]::UtcNow; Operations = 'New-InboxRule', 'Set-InboxRule', 'UpdateInboxRules'; SessionId = [guid]::NewGuid().ToString(); SessionCommand = 'ReturnLargeSet'; ResultSize = 5000; ErrorAction = 'Stop' }
    if ($User) { $options.UserIds = $User }
    $seen = @{}
    do {
        $page = @(Search-UnifiedAuditLog @options)
        foreach ($entry in $page) {
            # The service can return the same event more than once.
            if ($seen[$entry.Identity]) { continue }
            $seen[$entry.Identity] = $true
            $data = $entry.AuditData | ConvertFrom-Json
            [pscustomobject]@{ Time = $entry.CreationDate.ToLocalTime(); User = $entry.UserIds; Operation = $entry.Operations; ClientIP = $data.ClientIP; Settings = @($data.Parameters | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join '; ' }
        }
    } while ($page.Count -eq 5000)
}

function Get-Microsoft365Endpoint {
    <#
    .SYNOPSIS
        Lists the web addresses, IP ranges and ports that Microsoft 365 needs. No sign-in is needed.
    .PARAMETER Category
        Importance for the network. Optimize has the few addresses that matter most.
    .PARAMETER Service
        Service to list. Skype includes Teams.
    #>
    [CmdletBinding()]
    param(
        [ValidateSet('All', 'Optimize', 'Allow', 'Default')]
        [string]$Category = 'Optimize',

        [ValidateSet('Any', 'Exchange', 'SharePoint', 'Skype', 'Common')]
        [string]$Service = 'Any'
    )

    Invoke-RestMethod -Uri "https://endpoints.office.com/endpoints/worldwide?clientrequestid=$([guid]::NewGuid())" -TimeoutSec 30 -ErrorAction Stop | ForEach-Object { $_ } |
        Where-Object { $Category -in 'All', $_.category -and $Service -in 'Any', $_.serviceArea } | Sort-Object serviceArea, id | ForEach-Object {
            [pscustomobject]@{ Id = $_.id; Service = $_.serviceArea; Category = $_.category; Required = $_.required; TcpPorts = $_.tcpPorts; UdpPorts = $_.udpPorts; Urls = $_.urls -join ', '; IpRanges = $_.ips -join ', ' }
        }
}

function Get-OfficeInstallation {
    # Not in the menu. Lists the Office products that are installed on this computer.
    $roots = 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall', 'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall'
    foreach ($item in Get-ChildItem -LiteralPath $roots -ErrorAction SilentlyContinue) {
        $name = $item.GetValue('DisplayName')
        $clickToRun = "$($item.GetValue('UninstallString'))" -match 'OfficeClickToRun\.exe'
        $msi = $name -match '^Microsoft (Office|365)' -and $item.GetValue('WindowsInstaller') -eq 1
        if ($clickToRun -or $msi) { [pscustomobject]@{ Name = $name; Msi = $msi; Key = $item.PSPath } }
    }
}

function Uninstall-Office {
    <#
    .SYNOPSIS
        Removes all Microsoft 365 Apps and Office products from this computer.
    .PARAMETER SetupPath
        Path of setup.exe from the Office Deployment Tool, a free download from Microsoft.
    .PARAMETER CloseApps
        Close open Office apps. Unsaved work is lost.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$SetupPath,

        [switch]$CloseApps
    )

    $setup = (Get-Item -LiteralPath $SetupPath -ErrorAction Stop).FullName
    if ((Get-AuthenticodeSignature -LiteralPath $setup).SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') { throw "$setup is not signed by Microsoft." }
    $products = @(Get-OfficeInstallation)
    if (-not $products) { return 'No Office products were found.' }
    $removeMsi = if ($products.Msi -contains $true) { '<RemoveMSI />' }
    $file = Join-Path ([IO.Path]::GetTempPath()) "RemoveOffice-$([guid]::NewGuid()).xml"
    "<Configuration><Remove All=""TRUE"" />$removeMsi<Display Level=""None"" AcceptEULA=""TRUE"" /><Property Name=""FORCEAPPSHUTDOWN"" Value=""$("$CloseApps".ToUpper())"" /></Configuration>" | Set-Content -LiteralPath $file -ErrorAction Stop
    try { $process = Start-Process -FilePath $setup -ArgumentList '/configure', "`"$file`"" -Wait -PassThru -ErrorAction Stop }
    finally { Remove-Item -LiteralPath $file -Force }
    if ($process.ExitCode -notin 0, 3010) { throw "The Office Deployment Tool failed (exit code $($process.ExitCode))." }
    [pscustomobject]@{ Removed = $products.Name -join ', '; RestartNeeded = $process.ExitCode -eq 3010 }
}

function Remove-OfficeLeftover {
    <#
    .SYNOPSIS
        Deletes files, services and tasks that stay behind after Office was uninstalled.
    #>
    [CmdletBinding()]
    param()

    $products = @(Get-OfficeInstallation)
    $configuration = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Office\ClickToRun\Configuration' -ErrorAction SilentlyContinue
    if ($products -or $configuration.ProductReleaseIds) { throw 'Office is still installed. Uninstall it first.' }
    foreach ($service in Get-Service -Name ClickToRunSvc, OfficeSvc, sftlist, osppsvc -ErrorAction SilentlyContinue) {
        $result = try { Stop-Service -InputObject $service -Force -ErrorAction Stop; Set-Service -InputObject $service -StartupType Disabled -ErrorAction Stop; 'Turned off' } catch { $_.Exception.Message }
        [pscustomobject]@{ Type = 'Service'; Item = $service.Name; Result = $result }
    }
    foreach ($task in Get-ScheduledTask -TaskPath '\Microsoft\Office\' -ErrorAction SilentlyContinue) {
        $result = try { Unregister-ScheduledTask -InputObject $task -Confirm:$false -ErrorAction Stop; 'Deleted' } catch { $_.Exception.Message }
        [pscustomobject]@{ Type = 'Task'; Item = $task.TaskName; Result = $result }
    }
    $folders = "$env:ProgramFiles\Common Files\microsoft shared\ClickToRun", "$env:ProgramFiles\Microsoft Office", "${env:ProgramFiles(x86)}\Microsoft Office", "$env:LOCALAPPDATA\Microsoft\Office", "$env:ProgramData\Microsoft\Office", "$env:ProgramData\Microsoft\ClickToRun"
    foreach ($folder in $folders | Where-Object { Test-Path -LiteralPath $_ }) {
        $result = try { Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction Stop; 'Deleted' } catch { $_.Exception.Message }
        [pscustomobject]@{ Type = 'Folder'; Item = $folder; Result = $result }
    }
}

function Disconnect-CloudService {
    <#
    .SYNOPSIS
        Signs out of Microsoft Graph, Exchange Online, SharePoint and Azure.
    #>
    [CmdletBinding()]
    param()

    # A command that is not loaded has no sign-in either.
    if (Get-Module -Name Microsoft.Graph.Authentication) { if (Get-MgContext) { $null = Disconnect-MgGraph; 'Signed out of Microsoft Graph.' } }
    if (Get-Module -Name ExchangeOnlineManagement) { if (Get-ConnectionInformation) { Disconnect-ExchangeOnline -Confirm:$false; 'Signed out of Exchange Online.' } }
    if (Get-Module -Name Az.Accounts) { if (Get-AzContext) { $null = Disconnect-AzAccount; 'Signed out of Azure.' } }
    $script:ToolboxSharePoint = @{}
    'All sign-ins are closed.'
}

#endregion

#region 2. Tools: SharePoint

$script:ToolboxSharePoint = @{}

function Connect-SharePointSite {
    # Not in the menu. Signs in to a SharePoint site and remembers the connection.
    param([uri]$Url, [string]$ClientId)

    Import-Module -Name PnP.PowerShell -ErrorAction Stop
    if ($Url.Scheme -ne 'https') { throw 'Enter an address that starts with https://.' }
    $key = "$($Url.AbsoluteUri.TrimEnd('/')) $ClientId"
    if (-not $script:ToolboxSharePoint[$key]) { $script:ToolboxSharePoint[$key] = Connect-PnPOnline -Url $Url.AbsoluteUri -ClientId $ClientId -Interactive -ReturnConnection -ErrorAction Stop }
    $script:ToolboxSharePoint[$key]
}

function Get-SharePointSite {
    <#
    .SYNOPSIS
        Lists the SharePoint sites of your organization.
    .PARAMETER AdminUrl
        Address of the admin center, such as https://contoso-admin.sharepoint.com.
    .PARAMETER ClientId
        Client ID of your own app registration for PnP PowerShell in Entra.
    .PARAMETER LockState
        Only list sites with this lock.
    .PARAMETER IncludeOneDrive
        Also list OneDrive sites.
    .PARAMETER IncludeSubsites
        Also list the subsites. This is slow with many sites.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [uri]$AdminUrl,

        [Parameter(Mandatory)]
        [string]$ClientId,

        [ValidateSet('Any', 'Unlock', 'ReadOnly', 'NoAccess')]
        [string]$LockState = 'Any',

        [switch]$IncludeOneDrive,

        [switch]$IncludeSubsites
    )

    $connection = Connect-SharePointSite -Url $AdminUrl -ClientId $ClientId
    foreach ($site in Get-PnPTenantSite -IncludeOneDriveSites:$IncludeOneDrive -Connection $connection -ErrorAction Stop | Where-Object { $LockState -in 'Any', "$($_.LockState)" }) {
        [pscustomobject]@{ Type = 'Site'; Url = $site.Url; Title = $site.Title; Template = $site.Template; LockState = "$($site.LockState)"; StorageMB = $site.StorageUsageCurrent; Owner = $site.Owner }
        if (-not $IncludeSubsites) { continue }
        try {
            $siteConnection = Connect-SharePointSite -Url $site.Url -ClientId $ClientId
            foreach ($web in Get-PnPSubWeb -Recurse -Connection $siteConnection -ErrorAction Stop) { [pscustomobject]@{ Type = 'Subsite'; Url = $web.Url; Title = $web.Title; Template = $web.WebTemplate; LockState = "$($site.LockState)"; StorageMB = $null; Owner = $null } }
        }
        catch { Write-Error "$($site.Url): $($_.Exception.Message)" }
    }
}

function Set-SharePointSiteLock {
    <#
    .SYNOPSIS
        Makes a SharePoint site read-only, blocks it completely or opens it again.
    .PARAMETER AdminUrl
        Address of the admin center, such as https://contoso-admin.sharepoint.com.
    .PARAMETER SiteUrl
        Address of the site, such as https://contoso.sharepoint.com/sites/sales.
    .PARAMETER ClientId
        Client ID of your own app registration for PnP PowerShell in Entra.
    .PARAMETER LockState
        New state of the site.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [uri]$AdminUrl,

        [Parameter(Mandatory)]
        [uri]$SiteUrl,

        [Parameter(Mandatory)]
        [string]$ClientId,

        [Parameter(Mandatory)]
        [ValidateSet('Unlock', 'ReadOnly', 'NoAccess')]
        [string]$LockState
    )

    $connection = Connect-SharePointSite -Url $AdminUrl -ClientId $ClientId
    Set-PnPTenantSite -Identity $SiteUrl.AbsoluteUri.TrimEnd('/') -LockState $LockState -Connection $connection -ErrorAction Stop
    Get-PnPTenantSite -Identity $SiteUrl.AbsoluteUri.TrimEnd('/') -Connection $connection -ErrorAction Stop | Select-Object Url, Title, @{ Name = 'LockState'; Expression = { "$($_.LockState)" } }
}

function Get-SharePointUser {
    <#
    .SYNOPSIS
        Lists the users that a SharePoint site knows.
    .PARAMETER SiteUrl
        Address of the site, such as https://contoso.sharepoint.com/sites/sales.
    .PARAMETER ClientId
        Client ID of your own app registration for PnP PowerShell in Entra.
    .PARAMETER Search
        Part of a name or email address.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [uri]$SiteUrl,

        [Parameter(Mandatory)]
        [string]$ClientId,

        [string]$Search
    )

    $connection = Connect-SharePointSite -Url $SiteUrl -ClientId $ClientId
    Get-PnPUser -Connection $connection -ErrorAction Stop | Where-Object { -not $Search -or "$($_.Title) $($_.Email) $($_.LoginName)".Contains($Search, [StringComparison]::OrdinalIgnoreCase) } |
        Select-Object Title, Email, @{ Name = 'Type'; Expression = { "$($_.PrincipalType)" } }, IsSiteAdmin, LoginName
}

function Get-SharePointGroupMember {
    <#
    .SYNOPSIS
        Lists the members of the groups of a SharePoint site.
    .PARAMETER SiteUrl
        Address of the site, such as https://contoso.sharepoint.com/sites/sales.
    .PARAMETER ClientId
        Client ID of your own app registration for PnP PowerShell in Entra.
    .PARAMETER GroupName
        Groups to list. Leave blank for all.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [uri]$SiteUrl,

        [Parameter(Mandatory)]
        [string]$ClientId,

        [string[]]$GroupName
    )

    $connection = Connect-SharePointSite -Url $SiteUrl -ClientId $ClientId
    $groups = if ($GroupName) { foreach ($name in $GroupName) { Get-PnPGroup -Identity $name -Connection $connection -ErrorAction Stop } } else { Get-PnPGroup -Connection $connection -ErrorAction Stop }
    foreach ($group in $groups) {
        foreach ($member in Get-PnPGroupMember -Group $group.Title -Connection $connection) { [pscustomobject]@{ Group = $group.Title; Name = $member.Title; Email = $member.Email; Type = "$($member.PrincipalType)"; LoginName = $member.LoginName } }
    }
}

function Get-SharePointDeletedItem {
    <#
    .SYNOPSIS
        Lists the files and folders in the recycle bin of a SharePoint or OneDrive site.
    .PARAMETER SiteUrl
        Address of the site, such as https://contoso.sharepoint.com/sites/sales.
    .PARAMETER ClientId
        Client ID of your own app registration for PnP PowerShell in Entra.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [uri]$SiteUrl,

        [Parameter(Mandatory)]
        [string]$ClientId
    )

    $connection = Connect-SharePointSite -Url $SiteUrl -ClientId $ClientId
    Get-PnPRecycleBinItem -Connection $connection -ErrorAction Stop | Select-Object @{ Name = 'Name'; Expression = { $_.LeafName } }, @{ Name = 'Folder'; Expression = { $_.DirName } }, @{ Name = 'Type'; Expression = { "$($_.ItemType)" } },
    @{ Name = 'DeletedBy'; Expression = { $_.DeletedByName } }, @{ Name = 'Deleted'; Expression = { $_.DeletedDate } }, @{ Name = 'SizeMB'; Expression = { [math]::Round($_.Size / 1MB, 2) } }, Id
}

function Restore-SharePointItem {
    <#
    .SYNOPSIS
        Restores files and folders from the recycle bin of a site.
    .PARAMETER SiteUrl
        Address of the site, such as https://contoso.sharepoint.com/sites/sales.
    .PARAMETER ClientId
        Client ID of your own app registration for PnP PowerShell in Entra.
    .PARAMETER Id
        Identifiers from the list of deleted files.
    .PARAMETER All
        Use everything in the recycle bin.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [uri]$SiteUrl,

        [Parameter(Mandatory)]
        [string]$ClientId,

        [guid[]]$Id,

        [switch]$All
    )

    if ([bool]$Id -eq [bool]$All) { throw 'Enter either identifiers or choose all.' }
    $connection = Connect-SharePointSite -Url $SiteUrl -ClientId $ClientId
    $items = @(Get-PnPRecycleBinItem -Connection $connection -ErrorAction Stop)
    if ($Id) {
        foreach ($item in $Id) { if ("$item" -notin @($items | ForEach-Object { "$($_.Id)" })) { throw "$item is not in the recycle bin. Nothing was changed." } }
        $items = @($items | Where-Object { [guid]$_.Id -in $Id })
    }
    foreach ($item in $items) {
        $result = try { Restore-PnPRecycleBinItem -Identity $item.Id -Force -Connection $connection -ErrorAction Stop; 'Restored' } catch { $_.Exception.Message }
        [pscustomobject]@{ Name = $item.LeafName; Folder = $item.DirName; Result = $result }
    }
}

function Clear-SharePointRecycleBin {
    <#
    .SYNOPSIS
        Permanently deletes files from the recycle bin of a site.
    .PARAMETER SiteUrl
        Address of the site, such as https://contoso.sharepoint.com/sites/sales.
    .PARAMETER ClientId
        Client ID of your own app registration for PnP PowerShell in Entra.
    .PARAMETER Id
        Identifiers from the list of deleted files.
    .PARAMETER All
        Use everything in the recycle bin.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [uri]$SiteUrl,

        [Parameter(Mandatory)]
        [string]$ClientId,

        [guid[]]$Id,

        [switch]$All
    )

    if ([bool]$Id -eq [bool]$All) { throw 'Enter either identifiers or choose all.' }
    $connection = Connect-SharePointSite -Url $SiteUrl -ClientId $ClientId
    $items = @(Get-PnPRecycleBinItem -Connection $connection -ErrorAction Stop)
    if ($Id) {
        foreach ($item in $Id) { if ("$item" -notin @($items | ForEach-Object { "$($_.Id)" })) { throw "$item is not in the recycle bin. Nothing was changed." } }
        $items = @($items | Where-Object { [guid]$_.Id -in $Id })
    }
    foreach ($item in $items) {
        $result = try { Clear-PnPRecycleBinItem -Identity $item.Id -Force -Connection $connection -ErrorAction Stop; 'Deleted for good' } catch { $_.Exception.Message }
        [pscustomobject]@{ Name = $item.LeafName; Folder = $item.DirName; Result = $result }
    }
}

function Get-DeletedSharePointSite {
    <#
    .SYNOPSIS
        Lists deleted SharePoint sites that can still be restored.
    .PARAMETER AdminUrl
        Address of the admin center, such as https://contoso-admin.sharepoint.com.
    .PARAMETER ClientId
        Client ID of your own app registration for PnP PowerShell in Entra.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [uri]$AdminUrl,

        [Parameter(Mandatory)]
        [string]$ClientId
    )

    $connection = Connect-SharePointSite -Url $AdminUrl -ClientId $ClientId
    Get-PnPTenantDeletedSite -Connection $connection -ErrorAction Stop | Select-Object Url, @{ Name = 'Deleted'; Expression = { $_.DeletionTime } }, DaysRemaining, @{ Name = 'StorageQuotaMB'; Expression = { $_.StorageQuota } }
}

function Remove-DeletedSharePointSite {
    <#
    .SYNOPSIS
        Permanently deletes SharePoint sites that were deleted before.
    .PARAMETER AdminUrl
        Address of the admin center, such as https://contoso-admin.sharepoint.com.
    .PARAMETER ClientId
        Client ID of your own app registration for PnP PowerShell in Entra.
    .PARAMETER SiteUrl
        Addresses from the list of deleted sites.
    .PARAMETER All
        Delete all of them.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [uri]$AdminUrl,

        [Parameter(Mandatory)]
        [string]$ClientId,

        [uri[]]$SiteUrl,

        [switch]$All
    )

    if ([bool]$SiteUrl -eq [bool]$All) { throw 'Enter either addresses or choose all.' }
    $connection = Connect-SharePointSite -Url $AdminUrl -ClientId $ClientId
    $deleted = @((Get-PnPTenantDeletedSite -Connection $connection -ErrorAction Stop).Url)
    $targets = if ($All) { $deleted } else { $SiteUrl.AbsoluteUri.TrimEnd('/') }
    foreach ($url in $targets) { if ($url -notin $deleted) { throw "$url is not a deleted site. Nothing was deleted." } }
    foreach ($url in $targets) {
        $result = try { Remove-PnPTenantDeletedSite -Identity $url -Force -Connection $connection -ErrorAction Stop; 'Deleted for good' } catch { $_.Exception.Message }
        [pscustomobject]@{ Url = $url; Result = $result }
    }
}

#endregion

#region 3. Tool catalog

# Menus follow the order of this list.
#   Platform  where the tool works: Windows, Linux, MacOS
#   Admin     needs an administrator or root session
#   Module    PowerShell modules the tool needs
#   MinimumVersion  oldest PowerShell version that works, if later than 7.0
#   Risk      Read: runs straight away. Change: asks yes or no. Disruptive: asks you to type RUN.
#   Warning   what to know before running a Change or Disruptive tool
#   Columns   columns to show when the result has too many for a table. Saved files have them all.
#   Keywords  extra words that find the tool in a search

# How to get the modules that come with Windows. Other modules come from the PowerShell Gallery.
$script:ToolboxModuleSource = @{
    ActiveDirectory = 'Install it with the tool "Add a Windows management tool (RSAT)", or use a domain controller.'
    GroupPolicy     = 'Install it with the tool "Add a Windows management tool (RSAT)", or use a domain controller.'
    DnsServer       = 'Install it with the tool "Add a Windows management tool (RSAT)", or use a DNS server.'
    DhcpServer      = 'Install it with the tool "Add a Windows management tool (RSAT)", or use a DHCP server.'
    'Hyper-V'       = 'Turn on the Hyper-V feature with the tool "Turn on a Windows feature".'
    ServerManager   = 'It comes with Windows Server.'
    BitLocker       = 'Turn on the BitLocker feature with the tool "Turn on a Windows feature".'
}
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
        Platform = 'Windows', 'Linux', 'MacOS'; Admin = $true; Risk = 'Disruptive'; Keywords = 'rename hostname gateway'
        Warning = 'This changes the IP address, DNS servers and name of this computer. A wrong value can cut it off the network, including any remote session you are using.'
    }
    @{ Command = 'Get-NetworkSummary'; Title = 'Network summary'; Category = 'Networking'; Group = 'Adapters and addresses'
        Platform = 'Windows', 'Linux', 'MacOS'; Keywords = 'ip public gateway router subnet cidr'
    }
    @{ Command = 'Get-IPAddressList'; Title = 'IP addresses'; Category = 'Networking'; Group = 'Adapters and addresses'
        Platform = 'Windows', 'Linux', 'MacOS'; Keywords = 'ipv4 ipv6 interface'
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
    @{ Command = 'Test-NetworkPort'; Title = 'Test TCP ports'; Category = 'Networking'; Group = 'Connection tests'
        Platform = 'Windows', 'Linux', 'MacOS'; Keywords = 'telnet firewall open reachable'
    }
    @{ Command = 'Test-WebService'; Title = 'Test websites'; Category = 'Networking'; Group = 'Connection tests'
        Platform = 'Windows', 'Linux', 'MacOS'; Keywords = 'http https url uptime status'
    }
    @{ Command = 'Find-NetworkHost'; Title = 'Scan a network for devices'; Category = 'Networking'; Group = 'Connection tests'
        Platform = 'Windows', 'Linux', 'MacOS'; Keywords = 'ping sweep ip scanner discover subnet'
    }
    @{ Command = 'Connect-VpnProfile'; Title = 'Connect a VPN'; Category = 'Networking'; Group = 'Connection tests'
        Platform = 'Windows', 'Linux', 'MacOS'; Risk = 'Change'; Keywords = 'rasdial tunnel'
        Warning = 'Your network route can change, which can drop a remote session.'
    }
    @{ Command = 'Get-DnsServerSetting'; Title = 'DNS servers in use'; Category = 'Networking'; Group = 'DNS client'
        Platform = 'Windows', 'Linux', 'MacOS'; Keywords = 'resolver nameserver'
    }
    @{ Command = 'Set-DnsServerSetting'; Title = 'Change DNS servers'; Category = 'Networking'; Group = 'DNS client'
        Platform = 'Windows', 'Linux', 'MacOS'; Admin = $true; Risk = 'Change'; Keywords = 'resolver nameserver'
        Warning = 'With a wrong address, this computer can no longer find other computers or websites by name.'
    }
    @{ Command = 'Clear-DnsCache'; Title = 'Clear the DNS cache'; Category = 'Networking'; Group = 'DNS client'
        Platform = 'Windows', 'Linux', 'MacOS'; Admin = $true; Risk = 'Change'; Keywords = 'flush resolver'
        Warning = 'Names are looked up again the next time they are needed.'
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
    @{ Command = 'Get-HardwareSummary'; Title = 'Hardware summary'; Category = 'System inventory'; Group = 'Overview'
        Platform = 'Windows', 'Linux', 'MacOS'; Keywords = 'cpu ram memory disk processor audit'
    }
    @{ Command = 'Get-UptimeReport'; Title = 'Uptime'; Category = 'System inventory'; Group = 'Overview'
        Platform = 'Windows', 'Linux', 'MacOS'; Keywords = 'reboot restart boot'
    }
    @{ Command = 'Get-BiosInfo'; Title = 'BIOS information'; Category = 'System inventory'; Group = 'Hardware'
        Platform = 'Windows'; Keywords = 'firmware serial'
    }
    @{ Command = 'Get-MotherboardInfo'; Title = 'Motherboard and chassis'; Category = 'System inventory'; Group = 'Hardware'
        Platform = 'Windows'; Keywords = 'mobo baseboard serial asset uuid laptop desktop'
    }
    @{ Command = 'Get-DiskLayout'; Title = 'Disks'; Category = 'System inventory'; Group = 'Hardware'
        Platform = 'Windows', 'Linux', 'MacOS'; Keywords = 'drive partition ssd hdd nvme health smart mount'
    }
    @{ Command = 'Get-DriverInventory'; Title = 'Installed drivers'; Category = 'System inventory'; Group = 'Software'
        Platform = 'Windows'; Columns = 'DeviceName', 'Manufacturer', 'DriverVersion', 'DriverDate', 'IsSigned'; Keywords = 'unsigned signature pnp'
    }
    @{ Command = 'Get-InstalledProgram'; Title = 'Installed programs'; Category = 'System inventory'; Group = 'Software'
        Platform = 'Windows'; Columns = 'Name', 'Version', 'Publisher', 'InstallDate'; Keywords = 'software application uninstall'
    }
    @{ Command = 'Get-ServiceStatus'; Title = 'Services'; Category = 'Services and processes'; Group = 'Services'
        Platform = 'Windows', 'Linux', 'MacOS'; Keywords = 'running stopped daemon systemctl launchctl'
    }
    @{ Command = 'Start-ServiceAndWait'; Title = 'Start services'; Category = 'Services and processes'; Group = 'Services'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'run'
        Warning = 'This starts the services above.'
    }
    @{ Command = 'Stop-ServiceAndWait'; Title = 'Stop services'; Category = 'Services and processes'; Group = 'Services'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'end halt'
        Warning = 'Whatever uses these services stops working. Stopping a network or remote access service can cut you off.'
    }
    @{ Command = 'Get-ServiceAccountUsage'; Title = 'Where service accounts are used'; Category = 'Services and processes'; Group = 'Services'
        Platform = 'Windows'; Admin = $true; Columns = 'ComputerName', 'Type', 'Name', 'Account', 'State'; Keywords = 'scheduled task iis password logon gmsa'
    }
    @{ Command = 'Get-ProcessUsage'; Title = 'Running programs'; Category = 'Services and processes'; Group = 'Processes'
        Platform = 'Windows', 'Linux', 'MacOS'; Columns = 'Name', 'Id', 'MemoryMB', 'CpuPercent', 'Started'; Keywords = 'process cpu memory ram task manager'
    }
    @{ Command = 'Stop-RunningProcess'; Title = 'Close programs'; Category = 'Services and processes'; Group = 'Processes'
        Platform = 'Windows', 'Linux', 'MacOS'; Risk = 'Disruptive'; Keywords = 'kill end process task'
        Warning = 'The programs close at once, and anything not saved in them is lost.'
    }
    @{ Command = 'Get-PendingReboot'; Title = 'Pending restarts'; Category = 'Monitoring and event logs'; Group = 'Health'
        Platform = 'Windows'; Keywords = 'reboot required'
    }
    @{ Command = 'Get-DiskSpaceReport'; Title = 'Free disk space'; Category = 'Monitoring and event logs'; Group = 'Health'
        Platform = 'Windows'; Keywords = 'drive volume full storage'
    }
    @{ Command = 'Get-StabilityScore'; Title = 'Stability score'; Category = 'Monitoring and event logs'; Group = 'Health'
        Platform = 'Windows'; Keywords = 'reliability monitor crash'
    }
    @{ Command = 'Get-DiskCheckResult'; Title = 'Disk check results'; Category = 'Monitoring and event logs'; Group = 'Health'
        Platform = 'Windows'; Keywords = 'chkdsk file system errors'
    }
    @{ Command = 'Get-EventLogSummary'; Title = 'Recent errors and warnings'; Category = 'Monitoring and event logs'; Group = 'Event logs'
        Platform = 'Windows'; Columns = 'ComputerName', 'Count', 'Level', 'Source', 'Id', 'LastSeen', 'Message'; Keywords = 'event viewer troubleshoot'
    }
    @{ Command = 'Export-EventLogFile'; Title = 'Save event logs to files'; Category = 'Monitoring and event logs'; Group = 'Event logs'
        Platform = 'Windows'; Admin = $true; Keywords = 'export evtx archive backup'
    }
    @{ Command = 'Clear-EventLogArchive'; Title = 'Save and empty event logs'; Category = 'Monitoring and event logs'; Group = 'Event logs'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'clear evtx archive delete'
        Warning = 'The logs are emptied after they are saved. Monitoring tools that read them can no longer see the older events.'
    }
    @{ Command = 'Send-DiskSpaceAlert'; Title = 'Email a low disk space warning'; Category = 'Monitoring and event logs'; Group = 'Email'
        Platform = 'Windows'; Risk = 'Change'; Keywords = 'smtp alarm notify'
        Warning = 'This sends an email if a drive is nearly full. Without encryption, the mail server password is readable on the network.'
    }
    @{ Command = 'Send-SmtpMessage'; Title = 'Send an email'; Category = 'Monitoring and event logs'; Group = 'Email'
        Platform = 'Windows', 'Linux', 'MacOS'; Risk = 'Change'; Keywords = 'smtp mail test relay'
        Warning = 'This sends the message to every address above. Without encryption, the mail server password is readable on the network.'
    }
    @{ Command = 'Get-FileInventory'; Title = 'List files'; Category = 'Files and folders'; Group = 'Find'
        Platform = 'Windows', 'Linux', 'MacOS'; Columns = 'Name', 'SizeKB', 'Modified', 'Path'; Keywords = 'folder directory modified changed since export'
    }
    @{ Command = 'Find-DuplicateFile'; Title = 'Find duplicate files'; Category = 'Files and folders'; Group = 'Find'
        Platform = 'Windows', 'Linux', 'MacOS'; Columns = 'Set', 'SizeKB', 'Path'; Keywords = 'hash copy same'
    }
    @{ Command = 'Compare-CsvFile'; Title = 'Compare two CSV files'; Category = 'Files and folders'; Group = 'Find'
        Platform = 'Windows', 'Linux', 'MacOS'; Keywords = 'difference missing match lookup'
    }
    @{ Command = 'Edit-TextInFile'; Title = 'Find and replace in a file'; Category = 'Files and folders'; Group = 'Change'
        Platform = 'Windows', 'Linux', 'MacOS'; Risk = 'Change'; Keywords = 'edit text regex'
        Warning = 'This changes the file. A copy of the original is saved next to it.'
    }
    @{ Command = 'Rename-FileText'; Title = 'Replace text in file names'; Category = 'Files and folders'; Group = 'Change'
        Platform = 'Windows', 'Linux', 'MacOS'; Risk = 'Change'; Keywords = 'rename spaces underscore batch'
        Warning = 'Programs and shortcuts that use the old names will not find the files.'
    }
    @{ Command = 'Rename-FileSequence'; Title = 'Rename files to a numbered series'; Category = 'Files and folders'; Group = 'Change'
        Platform = 'Windows', 'Linux', 'MacOS'; Risk = 'Change'; Keywords = 'batch sequence number'
        Warning = 'Programs and shortcuts that use the old names will not find the files. Save the result to keep a list of the old names.'
    }
    @{ Command = 'Rename-FileExtension'; Title = 'Change file extensions'; Category = 'Files and folders'; Group = 'Change'
        Platform = 'Windows', 'Linux', 'MacOS'; Risk = 'Change'; Keywords = 'rename batch'
        Warning = 'The files open with a different program afterwards.'
    }
    @{ Command = 'Set-AdministratorOwnership'; Title = 'Take ownership of a file or folder'; Category = 'Files and folders'; Group = 'Change'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'takeown icacls permissions acl access denied'
        Warning = 'The previous owner is not saved. On system or profile folders, this can stop Windows or a program from working.'
    }
    @{ Command = 'Remove-TemporaryFile'; Title = 'Delete temporary files'; Category = 'Files and folders'; Group = 'Clean up'
        Platform = 'Windows', 'Linux', 'MacOS'; Admin = $true; Risk = 'Disruptive'; Keywords = 'temp cleanup free space cache'
        Warning = 'The files are deleted for good, not moved to the recycle bin.'
    }
    @{ Command = 'Get-SignedInUser'; Title = 'Who is signed in'; Category = 'Users and profiles'; Group = 'Accounts'
        Platform = 'Windows'; Keywords = 'logged on session quser rdp'
    }
    @{ Command = 'Get-LocalAccount'; Title = 'Local accounts'; Category = 'Users and profiles'; Group = 'Accounts'
        Platform = 'Windows'; Keywords = 'user administrator password'
    }
    @{ Command = 'Enable-LocalAccount'; Title = 'Turn on a local account'; Category = 'Users and profiles'; Group = 'Accounts'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'enable administrator password reset'
        Warning = 'The account can sign in afterwards. The built-in Administrator account is a common target for attacks, so give it a strong password.'
    }
    @{ Command = 'Disable-LocalAccount'; Title = 'Turn off a local account'; Category = 'Users and profiles'; Group = 'Accounts'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'disable block'
        Warning = 'The account can no longer sign in. Make sure another administrator account works.'
    }
    @{ Command = 'Get-UserProfileList'; Title = 'User profiles'; Category = 'Users and profiles'; Group = 'Profiles'
        Platform = 'Windows'; Keywords = 'folder sid last used'
    }
    @{ Command = 'Remove-UserProfile'; Title = 'Delete a user profile'; Category = 'Users and profiles'; Group = 'Profiles'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'remove folder sid'
        Warning = 'This deletes the user''s desktop, documents, settings and all other files in the profile. It cannot be undone.'
    }
    @{ Command = 'Repair-ShellFolder'; Title = 'Repair Desktop and Documents locations'; Category = 'Users and profiles'; Group = 'Profiles'
        Platform = 'Windows'; Risk = 'Change'; Keywords = 'folder redirection shell registry'
        Warning = 'Files are not moved. The change takes effect after you sign out and in again. If Group Policy redirects the folders, it sets them back.'
    }
    @{ Command = 'Get-RegistryValue'; Title = 'Registry values'; Category = 'System settings'; Group = 'General'
        Platform = 'Windows'; Keywords = 'regedit key hklm hkcu compare check'
    }
    @{ Command = 'Set-ComputerDescription'; Title = 'Set the computer description'; Category = 'System settings'; Group = 'General'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'comment name'
        Warning = 'This replaces the current description.'
    }
    @{ Command = 'Set-HibernationState'; Title = 'Turn hibernation on or off'; Category = 'System settings'; Group = 'General'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'hiberfil sleep power'
        Warning = 'Without hibernation, a laptop with an empty battery loses unsaved work, and fast startup is off.'
    }
    @{ Command = 'Expand-DiskPartition'; Title = 'Enlarge a drive'; Category = 'System settings'; Group = 'General'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'partition resize extend volume disk'
        Warning = 'This changes the partition table. Make sure there is a backup.'
    }
    @{ Command = 'Get-TimeSource'; Title = 'Time source'; Category = 'System settings'; Group = 'Date and time'
        Platform = 'Windows'; Keywords = 'ntp w32time clock sync'
    }
    @{ Command = 'Set-TimeSource'; Title = 'Set time servers'; Category = 'System settings'; Group = 'Date and time'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'ntp w32time clock sync'
        Warning = 'Computers in a domain normally get their time from the domain. Only change this on the domain controller that leads the time, or on a computer outside a domain.'
    }
    @{ Command = 'Set-ComputerTimeZone'; Title = 'Set the time zone'; Category = 'System settings'; Group = 'Date and time'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'clock remote'
        Warning = 'Scheduled tasks and logs follow the new time zone at once.'
    }
    @{ Command = 'Get-WindowsComponent'; Title = 'Windows features'; Category = 'System settings'; Group = 'Features and apps'
        Platform = 'Windows'; Admin = $true; Keywords = 'role optional server installed'
    }
    @{ Command = 'Add-WindowsComponent'; Title = 'Turn on a Windows feature'; Category = 'System settings'; Group = 'Features and apps'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'role install server optional file services hyper-v'
        Warning = 'Some features only work after a restart.'
    }
    @{ Command = 'Remove-WindowsComponent'; Title = 'Turn off a Windows feature'; Category = 'System settings'; Group = 'Features and apps'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'role uninstall server optional'
        Warning = 'Whatever uses the feature stops working. Some features only disappear after a restart.'
    }
    @{ Command = 'Add-ServerManagementTool'; Title = 'Add a Windows management tool (RSAT)'; Category = 'System settings'; Group = 'Features and apps'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'active directory group policy dns dhcp module install'
        Warning = 'Windows downloads the tools from Microsoft, which can take several minutes.'
    }
    @{ Command = 'Get-StoreApp'; Title = 'Microsoft Store apps'; Category = 'System settings'; Group = 'Features and apps'
        Platform = 'Windows'; Admin = $true; Keywords = 'appx msix package'
    }
    @{ Command = 'Remove-StoreApp'; Title = 'Remove a Microsoft Store app'; Category = 'System settings'; Group = 'Features and apps'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'appx uninstall bloatware'
        Warning = 'The data that users saved in the app is deleted.'
    }
    @{ Command = 'Test-WmiRepository'; Title = 'Check WMI'; Category = 'System settings'; Group = 'Repair'
        Platform = 'Windows'; Admin = $true; Keywords = 'repository cim winmgmt verify'
    }
    @{ Command = 'Repair-WmiRepository'; Title = 'Repair WMI'; Category = 'System settings'; Group = 'Repair'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'repository cim winmgmt salvage reset'
        Warning = 'Only do this if the check found damage. After a reset, programs that added their own data to WMI must be repaired or reinstalled.'
    }
    @{ Command = 'Restart-RemoteComputer'; Title = 'Restart remote computers'; Category = 'System settings'; Group = 'Restart'
        Platform = 'Windows'; Risk = 'Disruptive'; Keywords = 'reboot list bulk shutdown'
        Warning = 'Programs are closed and unsaved work is lost.'
    }
    @{ Command = 'Restart-LongRunningComputer'; Title = 'Restart if running too long'; Category = 'System settings'; Group = 'Restart'
        Platform = 'Windows', 'Linux', 'MacOS'; Admin = $true; Risk = 'Disruptive'; Keywords = 'reboot uptime month'
        Warning = 'This computer restarts, and unsaved work is lost.'
    }
    @{ Command = 'Restart-ToStartupOption'; Title = 'Restart to the startup options'; Category = 'System settings'; Group = 'Restart'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'reboot safe mode recovery bios uefi advanced'
        Warning = 'This computer restarts and then waits for someone at the screen. Do not use it on a computer you can only reach over the network.'
    }
    @{ Command = 'Get-InstalledUpdate'; Title = 'Installed updates'; Category = 'Windows Update'; Group = 'Updates'
        Platform = 'Windows'; Keywords = 'hotfix kb patch history'
    }
    @{ Command = 'Get-AvailableUpdate'; Title = 'Available updates'; Category = 'Windows Update'; Group = 'Updates'
        Platform = 'Windows'; Keywords = 'missing patch scan search'
    }
    @{ Command = 'Install-AvailableUpdate'; Title = 'Install updates'; Category = 'Windows Update'; Group = 'Updates'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'patch download kb'
        Warning = 'This accepts the license terms of the updates. It can take long, and some updates only finish after a restart.'
    }
    @{ Command = 'Set-AutomaticUpdate'; Title = 'Turn automatic updates on or off'; Category = 'Windows Update'; Group = 'Settings and repair'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'disable enable policy'
        Warning = 'With automatic updates off, this computer gets no security fixes until someone installs them.'
    }
    @{ Command = 'Reset-WindowsUpdateCache'; Title = 'Repair Windows Update'; Category = 'Windows Update'; Group = 'Settings and repair'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'reset softwaredistribution catroot2 stuck'
        Warning = 'Windows downloads pending updates again, and the update history in Settings starts empty.'
    }
    @{ Command = 'Add-UpdateToImage'; Title = 'Add updates to an offline image'; Category = 'Windows Update'; Group = 'Settings and repair'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'wim vhd dism patch slipstream'
        Warning = 'This changes the image file. Keep a copy of the original. A virtual machine that uses the disk must be off.'
    }
    @{ Command = 'Get-PowerShellInfo'; Title = 'PowerShell version'; Category = 'PowerShell modules'; Group = 'PowerShell'
        Platform = 'Windows', 'Linux', 'MacOS'; Keywords = 'psversiontable execution policy module path'
    }
    @{ Command = 'Install-LatestPowerShell'; Title = 'Install or update PowerShell'; Category = 'PowerShell modules'; Group = 'PowerShell'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'winget upgrade pwsh'
        Warning = 'This accepts the license terms of PowerShell and WinGet. The installer can close other PowerShell windows.'
    }
    @{ Command = 'Set-ScriptExecutionPolicy'; Title = 'Set the script execution policy'; Category = 'PowerShell modules'; Group = 'PowerShell'
        Platform = 'Windows'; Risk = 'Change'; Keywords = 'remotesigned bypass allow scripts'
        Warning = 'Bypass lets any script run without a warning.'
    }
    @{ Command = 'Add-PowerShellContextMenu'; Title = 'Add PowerShell 7 to the right-click menu'; Category = 'PowerShell modules'; Group = 'PowerShell'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'explorer context run administrator'
        Warning = 'This adds a menu item for every user of this computer.'
    }
    @{ Command = 'Get-InstalledModuleList'; Title = 'Installed modules'; Category = 'PowerShell modules'; Group = 'Modules'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'Microsoft.PowerShell.PSResourceGet'; Keywords = 'gallery version'
    }
    @{ Command = 'Install-GalleryModule'; Title = 'Install a PowerShell module'; Category = 'PowerShell modules'; Group = 'Modules'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'Microsoft.PowerShell.PSResourceGet'; Risk = 'Change'; Keywords = 'gallery update graph exchange pnp sql az'
        Warning = 'Modules run with your permissions, so only install the ones you trust.'
    }
    @{ Command = 'Remove-OldModuleVersion'; Title = 'Remove old module versions'; Category = 'PowerShell modules'; Group = 'Modules'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'Microsoft.PowerShell.PSResourceGet'; Risk = 'Disruptive'; Keywords = 'cleanup uninstall'
        Warning = 'Scripts that ask for an old version stop working.'
    }
    @{ Command = 'Add-ModuleFolder'; Title = 'Add a module folder'; Category = 'PowerShell modules'; Group = 'Modules'
        Platform = 'Windows'; Risk = 'Change'; Keywords = 'psmodulepath path environment'
        Warning = 'PowerShell loads modules from this folder automatically, so only administrators should be able to write to it.'
    }
    @{ Command = 'Set-RepositoryTrust'; Title = 'Trust a module repository'; Category = 'PowerShell modules'; Group = 'Modules'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'Microsoft.PowerShell.PSResourceGet'; Risk = 'Change'; Keywords = 'psgallery'
        Warning = 'A trusted repository installs modules without asking.'
    }
    @{ Command = 'Get-WinRmListener'; Title = 'PowerShell remoting listeners'; Category = 'Remote management'; Group = 'PowerShell remoting'
        Platform = 'Windows'; Admin = $true; Keywords = 'winrm wsman port 5985 5986'
    }
    @{ Command = 'Enable-RemoteManagement'; Title = 'Turn on PowerShell remoting'; Category = 'Remote management'; Group = 'PowerShell remoting'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'winrm enable-psremoting endpoint powershell 7'
        Warning = 'Administrators can then control this computer over the network.'
    }
    @{ Command = 'Set-TrustedHostList'; Title = 'Set trusted hosts'; Category = 'Remote management'; Group = 'PowerShell remoting'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'winrm trustedhosts workgroup'
        Warning = 'PowerShell cannot check the identity of trusted hosts, so do not use * outside a test network.'
    }
    @{ Command = 'Set-CredentialDelegation'; Title = 'Turn CredSSP on or off'; Category = 'Remote management'; Group = 'PowerShell remoting'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'second hop delegate credentials'
        Warning = 'With CredSSP, your password is sent to the remote computer. If that computer is attacked, so is your account.'
    }
    @{ Command = 'Enable-RemoteDesktop'; Title = 'Turn on Remote Desktop'; Category = 'Remote management'; Group = 'Remote Desktop and SSH'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'rdp 3389 enable'
        Warning = 'Remote Desktop is a common target for attacks. Do not make it reachable from the internet.'
    }
    @{ Command = 'Disable-RemoteDesktop'; Title = 'Turn off Remote Desktop'; Category = 'Remote management'; Group = 'Remote Desktop and SSH'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'rdp 3389 disable'
        Warning = 'If you use Remote Desktop to work on the computer, you lose access.'
    }
    @{ Command = 'Install-OpenSsh'; Title = 'Install the SSH client or server'; Category = 'Remote management'; Group = 'Remote Desktop and SSH'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'openssh sshd'
        Warning = 'The server lets every user of this computer sign in over the network with their password.'
    }
    @{ Command = 'Copy-FileToComputer'; Title = 'Copy files to computers'; Category = 'Remote management'; Group = 'Files'
        Platform = 'Windows'; Risk = 'Change'; Keywords = 'deploy distribute share'
        Warning = 'Files with the same name on the other computers are replaced.'
    }
    @{ Command = 'Clear-ComputerCache'; Title = 'Free disk space on computers'; Category = 'Remote management'; Group = 'Files'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'cleanup temp recycle bin update cache'
        Warning = 'The files are deleted for good. The recycle bin option empties the bins of all users.'
    }
    @{ Command = 'Get-ExploitedVulnerability'; Title = 'Missing fixes for attacked vulnerabilities'; Category = 'Security audits'; Group = 'Computers'
        Platform = 'Windows', 'Linux', 'MacOS'; Columns = 'ComputerName', 'OSVersion', 'Status', 'CVE', 'Update', 'DueDate', 'Error'; Keywords = 'kev cisa cve patch'
    }
    @{ Command = 'Get-BitLockerReport'; Title = 'BitLocker encryption'; Category = 'Security audits'; Group = 'Computers'
        Platform = 'Windows'; Admin = $true; Columns = 'ComputerName', 'MountPoint', 'Status', 'EncryptedPercent', 'Protectors', 'EntraBackup', 'ADBackup'; Keywords = 'drive encryption recovery key'
    }
    @{ Command = 'Get-SecureBootCertificateStatus'; Title = 'Secure Boot certificates'; Category = 'Security audits'; Group = 'Computers'
        Platform = 'Windows'; Admin = $true; Keywords = 'uefi 2023 ca expiry 2026'
    }
    @{ Command = 'Get-SecurityLoggingStatus'; Title = 'Security logging'; Category = 'Security audits'; Group = 'Computers'
        Platform = 'Windows'; Admin = $true; Keywords = 'audit policy event log script block'
    }
    @{ Command = 'Get-ListeningPort'; Title = 'Open ports'; Category = 'Security audits'; Group = 'Computers'
        Platform = 'Windows'; Admin = $true; Columns = 'ComputerName', 'Protocol', 'LocalAddress', 'LocalPort', 'Exposure', 'Process', 'Service'; Keywords = 'listening netstat firewall tcp udp'
    }
    @{ Command = 'Get-ShareRisk'; Title = 'Shared folders'; Category = 'Security audits'; Group = 'Computers'
        Platform = 'Windows'; Admin = $true; Columns = 'ComputerName', 'Severity', 'Share', 'Issue', 'ShareAccess', 'FolderAccess'; Keywords = 'smb share permissions everyone'
    }
    @{ Command = 'Get-ServicePermissionRisk'; Title = 'Weak service and task permissions'; Category = 'Security audits'; Group = 'Computers'
        Platform = 'Windows'; Admin = $true; Columns = 'ComputerName', 'Severity', 'Type', 'Name', 'RunsAs', 'Issue', 'Identity'; Keywords = 'privilege escalation unquoted path'
    }
    @{ Command = 'Get-NtlmUsage'; Title = 'Use of NTLM'; Category = 'Security audits'; Group = 'Computers'
        Platform = 'Windows'; Admin = $true; Columns = 'ComputerName', 'Source', 'Account', 'Workstation', 'IPAddress', 'Version', 'Count'; Keywords = 'authentication ntlmv1 sign-in'
    }
    @{ Command = 'Get-PrivilegedAccountRisk'; Title = 'High-rights accounts'; Category = 'Security audits'; Group = 'Active Directory'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Columns = 'Finding', 'Account', 'Type', 'Enabled', 'Privileged', 'Detail'; Keywords = 'domain admins kerberoast delegation admincount'
    }
    @{ Command = 'Get-KerberosRc4Risk'; Title = 'Old Kerberos encryption'; Category = 'Security audits'; Group = 'Active Directory'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Columns = 'Finding', 'Account', 'Type', 'Detail', 'Source', 'Client', 'Count'; Keywords = 'rc4 des aes krbtgt'
    }
    @{ Command = 'Get-LapsCoverage'; Title = 'Computers without LAPS'; Category = 'Security audits'; Group = 'Active Directory'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Columns = 'ComputerName', 'Status', 'Source', 'PasswordExpires', 'OperatingSystem', 'LastLogon'; Keywords = 'local administrator password'
    }
    @{ Command = 'Get-CertificateTemplateRisk'; Title = 'Certificate templates'; Category = 'Security audits'; Group = 'Active Directory'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Columns = 'Template', 'Risk', 'PublishedBy', 'OpenEnrollment', 'OpenEditing'; Keywords = 'adcs esc1 pki enrollment'
    }
    @{ Command = 'Find-ExposedSecret'; Title = 'Passwords and keys in files'; Category = 'Security audits'; Group = 'Files and code'
        Platform = 'Windows', 'Linux', 'MacOS'; Columns = 'Severity', 'Rule', 'File', 'Line', 'Match'; Keywords = 'secret token scan git credential'
    }
    @{ Command = 'Find-RiskyPowerShellCode'; Title = 'Risky PowerShell code'; Category = 'Security audits'; Group = 'Files and code'
        Platform = 'Windows', 'Linux', 'MacOS'; Columns = 'Severity', 'Rule', 'File', 'Line', 'Code'; Keywords = 'injection scan script invoke-expression'
    }
    @{ Command = 'Find-WorkflowRisk'; Title = 'Risky GitHub workflows'; Category = 'Security audits'; Group = 'Files and code'
        Platform = 'Windows', 'Linux', 'MacOS'; Columns = 'Severity', 'Rule', 'File', 'Line', 'Detail'; Keywords = 'actions ci pipeline yaml'
    }
    @{ Command = 'Get-SecurityBaseline'; Title = 'Protection overview'; Category = 'Security settings'; Group = 'Overview'
        Platform = 'Windows'; Keywords = 'firewall defender antivirus uac status'
    }
    @{ Command = 'Enable-FirewallProfile'; Title = 'Turn on the firewall'; Category = 'Security settings'; Group = 'Firewall and encryption'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'enable defender'
        Warning = 'Connections without a firewall rule are blocked. Make sure there is a rule for the way you reach this computer.'
    }
    @{ Command = 'Disable-FirewallProfile'; Title = 'Turn off the firewall'; Category = 'Security settings'; Group = 'Firewall and encryption'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'disable defender'
        Warning = 'Every open port of this computer can be reached from the network. Turn the firewall on again after your test.'
    }
    @{ Command = 'Disable-DriveEncryption'; Title = 'Turn off BitLocker'; Category = 'Security settings'; Group = 'Firewall and encryption'
        Platform = 'Windows'; Admin = $true; Module = 'BitLocker'; Risk = 'Disruptive'; Keywords = 'decrypt drive disable'
        Warning = 'The drive is decrypted, and its recovery key stops working. Anyone who gets the drive can then read it.'
    }
    @{ Command = 'Set-UacPrompt'; Title = 'Set User Account Control prompts'; Category = 'Security settings'; Group = 'Sign-in and permissions'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'uac elevation consent'
        Warning = 'With NeverAsk, programs get administrator rights without a question.'
    }
    @{ Command = 'Disable-Uac'; Title = 'Turn off User Account Control'; Category = 'Security settings'; Group = 'Sign-in and permissions'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'uac disable enablelua'
        Warning = 'Every program that an administrator starts gets full rights, and Microsoft Store apps can stop working.'
    }
    @{ Command = 'Set-CredSspProtection'; Title = 'Set CredSSP protection'; Category = 'Security settings'; Group = 'Sign-in and permissions'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'encryption oracle remediation remote desktop error'
        Warning = 'Vulnerable lets an attacker on the network take over Remote Desktop sign-ins. Use it only for as long as you need to update the other computer.'
    }
    @{ Command = 'Set-RemoteDesktopIdleLimit'; Title = 'Disconnect idle Remote Desktop sessions'; Category = 'Security settings'; Group = 'Sign-in and permissions'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'rdp timeout hardening'
        Warning = 'Programs in a disconnected session keep running. A setting from Group Policy replaces this one.'
    }
    @{ Command = 'Add-PermissionAudit'; Title = 'Watch permission changes'; Category = 'Security settings'; Group = 'Sign-in and permissions'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'audit acl sacl hardening file folder'
        Warning = 'This also turns on file system auditing for the whole computer, which can add many events to the Security log.'
    }
    @{ Command = 'Get-CertificateReport'; Title = 'List certificates'; Category = 'Certificates'; Group = 'Find and check'
        Platform = 'Windows', 'Linux', 'MacOS'; Columns = 'Subject', 'Expires', 'DaysLeft', 'HasPrivateKey', 'Location'; Keywords = 'expired expiring store keychain ssl export csv'
    }
    @{ Command = 'Test-EndpointCertificate'; Title = 'Check the certificate of a server'; Category = 'Certificates'; Group = 'Find and check'
        Platform = 'Windows', 'Linux', 'MacOS'; Columns = 'Endpoint', 'Status', 'DaysRemaining', 'Expires', 'Subject', 'Problems'; Keywords = 'tls ssl https website expiry remote'
    }
    @{ Command = 'Remove-ExpiredCertificate'; Title = 'Delete expired certificates'; Category = 'Certificates'; Group = 'Add and remove'
        Platform = 'Windows', 'Linux', 'MacOS'; Risk = 'Disruptive'; Keywords = 'cleanup remove old'
        Warning = 'List the expired certificates first. Files that were encrypted with a deleted certificate can no longer be opened. Do not use this on the store of trusted root certificates, because old signatures still need them.'
    }
    @{ Command = 'Import-CertificateFile'; Title = 'Import a certificate'; Category = 'Certificates'; Group = 'Add and remove'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'pfx cer install trust root'
        Warning = 'Only add certificates that you trust. A wrong certificate in the Root store lets others imitate any web site.'
    }
    @{ Command = 'Export-CertificateFile'; Title = 'Export a certificate'; Category = 'Certificates'; Group = 'Add and remove'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'pfx backup private key'
        Warning = 'Anyone with this file and its password can use the certificate.'
    }
    @{ Command = 'New-TestCertificate'; Title = 'Create a self-signed certificate'; Category = 'Certificates'; Group = 'Add and remove'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'selfsigned development'
        Warning = 'Other computers do not trust this certificate and show a warning.'
    }
    @{ Command = 'Request-DomainCertificate'; Title = 'Request a certificate'; Category = 'Certificates'; Group = 'Add and remove'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'adcs enroll ca web server'
        Warning = 'With the status Pending, an administrator of the authority must approve the request first.'
    }
    @{ Command = 'Set-RemoteDesktopCertificate'; Title = 'New certificate for Remote Desktop'; Category = 'Certificates'; Group = 'Add and remove'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'rdp tls self-signed'
        Warning = 'Clients show a certificate warning at the next connection, because the certificate is new.'
    }
    @{ Command = 'Find-DirectoryUser'; Title = 'Look up a user'; Category = 'AD users and groups'; Group = 'Users'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Keywords = 'find search account details'
    }
    @{ Command = 'Get-DirectoryUserReport'; Title = 'User report'; Category = 'AD users and groups'; Group = 'Users'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Columns = 'SamAccountName', 'DisplayName', 'Enabled', 'LockedOut', 'PasswordExpired', 'LastLogonDate'; Keywords = 'disabled locked expired inactive stale export list'
    }
    @{ Command = 'Unlock-DirectoryUser'; Title = 'Unlock users'; Category = 'AD users and groups'; Group = 'Users'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Change'; Keywords = 'lockout account'
        Warning = 'An attack that is still going on locks the accounts again. Use "Find the source of a lockout" to see where wrong passwords come from.'
    }
    @{ Command = 'Get-LockoutSource'; Title = 'Find the source of a lockout'; Category = 'AD users and groups'; Group = 'Users'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Keywords = 'locked 4740 bad password caller computer'
    }
    @{ Command = 'Reset-DirectoryPassword'; Title = 'Reset a password'; Category = 'AD users and groups'; Group = 'Users'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Change'; Keywords = 'set change forgot'
        Warning = 'The old password stops working at once. A generated password is shown on the screen.'
    }
    @{ Command = 'Reset-PasswordExpiry'; Title = 'Turn off "Password never expires"'; Category = 'AD users and groups'; Group = 'Users'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Change'; Keywords = 'never expire policy'
        Warning = 'If the password is older than the policy allows, it expires at once. Do not use this for service accounts without a plan.'
    }
    @{ Command = 'Set-HomeFolder'; Title = 'Set home folders'; Category = 'AD users and groups'; Group = 'Users'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Change'; Keywords = 'homedirectory h drive'
        Warning = 'Only the setting changes. The folders are not created, and existing files are not moved.'
    }
    @{ Command = 'Find-DuplicateAddress'; Title = 'Find who uses an address'; Category = 'AD users and groups'; Group = 'Users'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Keywords = 'duplicate email proxyaddresses upn sip mail'
    }
    @{ Command = 'Test-DirectoryCredential'; Title = 'Check a password'; Category = 'AD users and groups'; Group = 'Users'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Keywords = 'credentials test ldap bind login'
    }
    @{ Command = 'Move-StaleDirectoryUser'; Title = 'Move unused accounts'; Category = 'AD users and groups'; Group = 'Clean up'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Change'; Keywords = 'stale inactive disabled ou'
        Warning = 'Group Policy and rights of the new unit apply to the moved users. Run the user report first to see who is affected.'
    }
    @{ Command = 'Remove-StaleDirectoryUser'; Title = 'Delete unused accounts'; Category = 'AD users and groups'; Group = 'Clean up'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Disruptive'; Keywords = 'stale inactive cleanup remove'
        Warning = 'The users are deleted without another question for each one. Run the user report first. Without the AD Recycle Bin they cannot be fully restored.'
    }
    @{ Command = 'Remove-DepartedUser'; Title = 'Remove a user who left'; Category = 'AD users and groups'; Group = 'Clean up'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Disruptive'; Keywords = 'offboarding leaver deprovision mailbox home'
        Warning = 'The user''s folders are deleted for good, and the account is disabled or deleted. Make a backup first if someone may need the files.'
    }
    @{ Command = 'Get-GroupMemberReport'; Title = 'Group members'; Category = 'AD users and groups'; Group = 'Groups'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Columns = 'Group', 'Member', 'SamAccountName', 'Type'; Keywords = 'membership export recursive'
    }
    @{ Command = 'Copy-GroupMembership'; Title = 'Copy group membership'; Category = 'AD users and groups'; Group = 'Groups'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Change'; Keywords = 'clone same groups as'
        Warning = 'This copies every right that the groups give, including administrator groups. Existing memberships stay.'
    }
    @{ Command = 'Get-GroupObjectPermission'; Title = 'Who can change a group'; Category = 'AD users and groups'; Group = 'Groups'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Keywords = 'acl delegation rights security'
    }
    @{ Command = 'Get-FolderAccessMember'; Title = 'Who can open a folder'; Category = 'AD users and groups'; Group = 'Groups'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Keywords = 'acl ntfs permissions effective share'
    }
    @{ Command = 'Join-ComputerToDomain'; Title = 'Join a domain'; Category = 'AD computers'; Group = 'Joining and leaving'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'add domain join migrate'
        Warning = 'Make sure you know the password of a local administrator, in case the join fails halfway. The change takes effect after a restart.'
    }
    @{ Command = 'Join-ComputerToWorkgroup'; Title = 'Leave the domain'; Category = 'AD computers'; Group = 'Joining and leaving'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'unjoin workgroup remove domain'
        Warning = 'Domain users can no longer sign in to this computer. Make sure you know the password of a local administrator.'
    }
    @{ Command = 'Test-DomainTrust'; Title = 'Check the trust with the domain'; Category = 'AD computers'; Group = 'Trust and sign-in'
        Platform = 'Windows'; Admin = $true; Keywords = 'secure channel trust relationship failed'
    }
    @{ Command = 'Repair-DomainTrust'; Title = 'Repair the trust with the domain'; Category = 'AD computers'; Group = 'Trust and sign-in'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'secure channel trust relationship failed fix'
        Warning = 'This resets the password of the computer account in the domain.'
    }
    @{ Command = 'Test-RemoteSignIn'; Title = 'Check an account on computers'; Category = 'AD computers'; Group = 'Trust and sign-in'
        Platform = 'Windows'; Keywords = 'credential winrm test access'
    }
    @{ Command = 'Get-DeletedObject'; Title = 'List deleted objects'; Category = 'AD structure'; Group = 'Deleted objects'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Keywords = 'recycle bin tombstone restore undelete'
    }
    @{ Command = 'Restore-DeletedObject'; Title = 'Restore a deleted object'; Category = 'AD structure'; Group = 'Deleted objects'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Change'; Keywords = 'undelete recycle bin'
        Warning = 'Without the AD Recycle Bin, group memberships and most details do not come back.'
    }
    @{ Command = 'New-OrganizationalUnit'; Title = 'Create an organizational unit'; Category = 'AD structure'; Group = 'Organizational units'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Change'; Keywords = 'ou add new'
        Warning = 'This changes Active Directory for the whole domain.'
    }
    @{ Command = 'Remove-OrganizationalUnit'; Title = 'Delete an organizational unit'; Category = 'AD structure'; Group = 'Organizational units'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Disruptive'; Keywords = 'ou remove protected'
        Warning = 'With the content included, every user, computer and group inside is deleted too.'
    }
    @{ Command = 'Move-DirectoryObject'; Title = 'Move to another organizational unit'; Category = 'AD structure'; Group = 'Organizational units'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Change'; Keywords = 'ou move computer user'
        Warning = 'Group Policy and rights of the new unit apply to the moved objects.'
    }
    @{ Command = 'Get-DirectorySite'; Title = 'List sites and subnets'; Category = 'AD structure'; Group = 'Sites and subnets'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Keywords = 'replication topology location'
    }
    @{ Command = 'New-DirectorySite'; Title = 'Create a site'; Category = 'AD structure'; Group = 'Sites and subnets'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Change'; Keywords = 'replication add'
        Warning = 'This changes the whole forest. Add subnets to the site next, or no computer uses it.'
    }
    @{ Command = 'Set-DirectorySite'; Title = 'Change a site'; Category = 'AD structure'; Group = 'Sites and subnets'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Change'; Keywords = 'rename description location'
        Warning = 'This changes the whole forest. Scripts and Group Policy links that use the old name may need an update.'
    }
    @{ Command = 'Get-SiteLink'; Title = 'List site links'; Category = 'AD structure'; Group = 'Sites and subnets'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Keywords = 'replication cost interval'
    }
    @{ Command = 'Set-SiteLink'; Title = 'Change a site link'; Category = 'AD structure'; Group = 'Sites and subnets'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Change'; Keywords = 'replication cost interval schedule'
        Warning = 'A long interval or few hours delay password changes and other updates between sites.'
    }
    @{ Command = 'New-DirectorySubnet'; Title = 'Create a subnet'; Category = 'AD structure'; Group = 'Sites and subnets'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Change'; Keywords = 'network add'
        Warning = 'Computers in this network start to use the domain controllers of the site.'
    }
    @{ Command = 'Set-DirectorySubnet'; Title = 'Change a subnet'; Category = 'AD structure'; Group = 'Sites and subnets'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Change'; Keywords = 'network site location'
        Warning = 'After a change of site, computers in this network use other domain controllers.'
    }
    @{ Command = 'Remove-DirectorySubnet'; Title = 'Delete a subnet'; Category = 'AD structure'; Group = 'Sites and subnets'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Change'; Keywords = 'network remove'
        Warning = 'Computers in this network may sign in through a domain controller that is far away.'
    }
    @{ Command = 'Get-DomainControllerList'; Title = 'List domain controllers'; Category = 'AD domain controllers'; Group = 'Overview'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Keywords = 'dc pdc global catalog'
    }
    @{ Command = 'Get-FsmoRole'; Title = 'Show the FSMO roles'; Category = 'AD domain controllers'; Group = 'Overview'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Keywords = 'operations master pdc rid schema'
    }
    @{ Command = 'Test-DomainControllerPort'; Title = 'Check domain controller ports'; Category = 'AD domain controllers'; Group = 'Overview'
        Platform = 'Windows'; Keywords = 'firewall ldap kerberos connection'
    }
    @{ Command = 'Move-FsmoRole'; Title = 'Move FSMO roles'; Category = 'AD domain controllers'; Group = 'Roles'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Change'; Keywords = 'transfer operations master'
        Warning = 'Moving the schema role needs a member of Schema Admins, and the naming role a member of Enterprise Admins.'
    }
    @{ Command = 'Invoke-FsmoSeizure'; Title = 'Take over FSMO roles'; Category = 'AD domain controllers'; Group = 'Roles'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Disruptive'; Keywords = 'seize operations master failed dc'
        Warning = 'Only do this when the old domain controller will never run again. If it comes back, it can damage the domain.'
    }
    @{ Command = 'Get-ReplicationStatus'; Title = 'Replication status'; Category = 'AD domain controllers'; Group = 'Replication'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Keywords = 'repadmin sync partner failure'
    }
    @{ Command = 'Get-ReplicationDetail'; Title = 'Repadmin reports'; Category = 'AD domain controllers'; Group = 'Replication'
        Platform = 'Windows'; Keywords = 'replsummary showrepl queue backup'
    }
    @{ Command = 'Start-Replication'; Title = 'Replicate now'; Category = 'AD domain controllers'; Group = 'Replication'
        Platform = 'Windows'; Risk = 'Change'; Keywords = 'syncall repadmin kcc force'
        Warning = 'This includes other sites, so it can fill slow links for a while. Mistakes such as deleted objects spread faster too.'
    }
    @{ Command = 'Get-DomainPasswordPolicy'; Title = 'Show the password policy'; Category = 'AD domain controllers'; Group = 'Policy and accounts'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Keywords = 'complexity length lockout fine-grained'
    }
    @{ Command = 'Set-DomainPasswordPolicy'; Title = 'Set the password policy'; Category = 'AD domain controllers'; Group = 'Policy and accounts'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Disruptive'; Keywords = 'complexity length lockout'
        Warning = 'This applies to every user of the domain. A shorter maximum age can make many passwords expire at once. The Default Domain Policy in Group Policy can change the values back.'
    }
    @{ Command = 'Reset-KerberosKey'; Title = 'Reset the KRBTGT password'; Category = 'AD domain controllers'; Group = 'Policy and accounts'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Disruptive'; Keywords = 'golden ticket kerberos rotate'
        Warning = 'Check the replication status first. If a domain controller does not receive the new password, sign-ins through it fail.'
    }
    @{ Command = 'Enable-DirectoryRecycleBin'; Title = 'Turn on the AD Recycle Bin'; Category = 'AD domain controllers'; Group = 'Policy and accounts'
        Platform = 'Windows'; Module = 'ActiveDirectory'; Risk = 'Disruptive'; Keywords = 'restore deleted feature'
        Warning = 'This cannot be turned off again. Objects that were deleted before can no longer be restored.'
    }
    @{ Command = 'Install-DomainController'; Title = 'Make this server a domain controller'; Category = 'AD domain controllers'; Group = 'Install and repair'
        Platform = 'Windows'; Admin = $true; Module = 'ServerManager'; Risk = 'Disruptive'; Keywords = 'promote dcpromo ifm adds'
        Warning = 'The server restarts at the end, and its local accounts are replaced by those of the domain.'
    }
    @{ Command = 'Update-DirectorySchema'; Title = 'Prepare the forest for a newer Windows Server'; Category = 'AD domain controllers'; Group = 'Install and repair'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'adprep forestprep domainprep schema'
        Warning = 'Schema changes cannot be undone. Make sure replication works, and back up a domain controller first. Needs a member of Schema Admins and Enterprise Admins.'
    }
    @{ Command = 'Test-DirectoryDatabase'; Title = 'Check the Active Directory database'; Category = 'AD domain controllers'; Group = 'Install and repair'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'ntdsutil integrity semantic fixup'
        Warning = 'Active Directory stops on this server during the check. Make sure another domain controller is running.'
    }
    @{ Command = 'Export-GroupPolicyReport'; Title = 'Group Policy report'; Category = 'AD domain controllers'; Group = 'Group Policy'
        Platform = 'Windows'; Module = 'GroupPolicy'; Keywords = 'gpo html export settings'
    }
    @{ Command = 'Reset-GroupPolicyCache'; Title = 'Rebuild Group Policy settings'; Category = 'AD domain controllers'; Group = 'Group Policy'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'gpo folder redirection gpupdate registry'
        Warning = 'Settings in these keys that did not come from Group Policy are not downloaded again. You can bring them back by opening the .reg files in the backup folder.'
    }
    @{ Command = 'Get-DnsZoneRecord'; Title = 'List DNS records'; Category = 'DNS and DHCP servers'; Group = 'DNS'
        Platform = 'Windows'; Module = 'DnsServer'; Keywords = 'export zone a cname mx csv'
    }
    @{ Command = 'Set-DnsRoundRobin'; Title = 'Spread a name over several servers'; Category = 'DNS and DHCP servers'; Group = 'DNS'
        Platform = 'Windows'; Module = 'DnsServer'; Risk = 'Change'; Keywords = 'round robin load balance a aaaa'
        Warning = 'DNS does not notice when a server stops later. The check only runs once, before the address is added.'
    }
    @{ Command = 'Import-DnsRoundRobin'; Title = 'Set many names from a file'; Category = 'DNS and DHCP servers'; Group = 'DNS'
        Platform = 'Windows'; Module = 'DnsServer'; Risk = 'Change'; Keywords = 'bulk csv json round robin'
        Warning = 'Names with ReplaceExisting set to true lose all addresses that are not in the file.'
    }
    @{ Command = 'Remove-StaleDnsRecord'; Title = 'Delete old DNS records'; Category = 'DNS and DHCP servers'; Group = 'DNS'
        Platform = 'Windows'; Module = 'DnsServer'; Risk = 'Disruptive'; Keywords = 'scavenging aging cleanup'
        Warning = 'Computers that were off for a long time cannot be found by name until they register again. Choose "list only" first.'
    }
    @{ Command = 'Remove-DomainControllerDnsRecord'; Title = 'Delete records of an old domain controller'; Category = 'DNS and DHCP servers'; Group = 'DNS'
        Platform = 'Windows'; Module = 'DnsServer'; Risk = 'Disruptive'; Keywords = 'demote cleanup srv ns metadata'
        Warning = 'Make sure the server is gone for good. If you enter an address that is in use again, the records of the new server are deleted too. Run this for the _msdcs zone as well.'
    }
    @{ Command = 'Register-DnsName'; Title = 'Register this computer in DNS'; Category = 'DNS and DHCP servers'; Group = 'DNS'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'ipconfig registerdns flushdns'
        Warning = 'The DNS server replaces the old addresses of this computer.'
    }
    @{ Command = 'Set-AzureCaaRecord'; Title = 'Limit who can issue certificates (Azure DNS)'; Category = 'DNS and DHCP servers'; Group = 'DNS'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'Az.Dns'; Risk = 'Change'; Keywords = 'caa certificate authority cloud'
        Warning = 'This replaces the existing CAA records of the name. Authorities that are not listed can no longer renew certificates for it.'
    }
    @{ Command = 'Get-DhcpScopeReport'; Title = 'DHCP scopes'; Category = 'DNS and DHCP servers'; Group = 'DHCP'
        Platform = 'Windows'; Module = 'DhcpServer'; Keywords = 'range free addresses usage'
    }
    @{ Command = 'Get-DhcpLeaseReport'; Title = 'DHCP leases'; Category = 'DNS and DHCP servers'; Group = 'DHCP'
        Platform = 'Windows'; Module = 'DhcpServer'; Keywords = 'clients addresses mac'
    }
    @{ Command = 'Export-DhcpConfiguration'; Title = 'Back up a DHCP server'; Category = 'DNS and DHCP servers'; Group = 'DHCP'
        Platform = 'Windows'; Module = 'DhcpServer'; Keywords = 'export xml migrate'
    }
    @{ Command = 'New-DhcpScope'; Title = 'Create a DHCP scope'; Category = 'DNS and DHCP servers'; Group = 'DHCP'
        Platform = 'Windows'; Module = 'DhcpServer'; Risk = 'Change'; Keywords = 'range add subnet'
        Warning = 'The server starts to give out addresses at once. Two DHCP servers with the same addresses in one network cause conflicts.'
    }
    @{ Command = 'Install-DhcpRole'; Title = 'Set up a DHCP server'; Category = 'DNS and DHCP servers'; Group = 'DHCP'
        Platform = 'Windows'; Admin = $true; Module = 'ServerManager'; Risk = 'Change'; Keywords = 'install role authorize'
        Warning = 'Authorizing needs a member of Enterprise Admins.'
    }
    @{ Command = 'Get-VirtualMachineReport'; Title = 'List virtual machines'; Category = 'Hyper-V'; Group = 'Virtual machines'
        Platform = 'Windows'; Admin = $true; Module = 'Hyper-V'; Keywords = 'vm state memory snapshot'
    }
    @{ Command = 'New-VirtualMachine'; Title = 'Create a virtual machine'; Category = 'Hyper-V'; Group = 'Virtual machines'
        Platform = 'Windows'; Admin = $true; Module = 'Hyper-V'; Risk = 'Change'; Keywords = 'vm new vhdx server 2025 windows 11'
        Warning = 'The virtual machine is created but not started.'
    }
    @{ Command = 'Add-VirtualNetworkAdapter'; Title = 'Add a network adapter'; Category = 'Hyper-V'; Group = 'Virtual machines'
        Platform = 'Windows'; Admin = $true; Module = 'Hyper-V'; Risk = 'Change'; Keywords = 'nic switch vm'
        Warning = 'A generation 1 virtual machine must be off.'
    }
    @{ Command = 'New-VirtualCheckpoint'; Title = 'Create a checkpoint'; Category = 'Hyper-V'; Group = 'Virtual machines'
        Platform = 'Windows'; Admin = $true; Module = 'Hyper-V'; Risk = 'Change'; Keywords = 'snapshot vm'
        Warning = 'A checkpoint is not a backup. Its files grow until you delete it.'
    }
    @{ Command = 'Get-SqlDatabaseReport'; Title = 'List databases'; Category = 'SQL Server'; Group = 'Databases'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'SqlServer'; Keywords = 'mssql size owner recovery'
    }
    @{ Command = 'Get-SqlBackupReport'; Title = 'Last database backups'; Category = 'SQL Server'; Group = 'Databases'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'SqlServer'; Keywords = 'mssql backup full log differential'
    }
    @{ Command = 'Get-SqlInstance'; Title = 'Installed SQL Server versions'; Category = 'SQL Server'; Group = 'Databases'
        Platform = 'Windows'; Keywords = 'mssql version edition patch cumulative update'
    }
    @{ Command = 'Get-WindowsActivation'; Title = 'Activation status'; Category = 'Deployment and licensing'; Group = 'Licences'
        Platform = 'Windows'; Keywords = 'license kms mak slmgr'
    }
    @{ Command = 'Install-ProductKey'; Title = 'Change the product key'; Category = 'Deployment and licensing'; Group = 'Licences'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'slmgr licence mak activate remote'
        Warning = 'The new key replaces the old one. Write down the old key if you may need it.'
    }
    @{ Command = 'Install-KmsClientKey'; Title = 'Activate with a KMS server'; Category = 'Deployment and licensing'; Group = 'Licences'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'gvlk volume licence activation'
        Warning = 'This replaces the current product key. Only use it if your organization has a KMS server, because Windows is not activated without one.'
    }
    @{ Command = 'Set-ImageProductKey'; Title = 'Set the product key of an image'; Category = 'Deployment and licensing'; Group = 'Installation'
        Platform = 'Windows'; Admin = $true; Risk = 'Change'; Keywords = 'dism wim offline'
        Warning = 'This changes the mounted image, not the Windows on this computer.'
    }
    @{ Command = 'New-UnattendedSetup'; Title = 'Create an unattended installation'; Category = 'Deployment and licensing'; Group = 'Installation'
        Platform = 'Windows'; Risk = 'Change'; Keywords = 'autounattend answer file iso server 2025'
        Warning = 'An installation with this file erases the first disk of the computer without asking.'
    }
    @{ Command = 'Get-AppPermissionRisk'; Title = 'Apps with powerful permissions'; Category = 'Microsoft 365 and Entra'; Group = 'Security reports'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'Microsoft.Graph.Authentication'; Columns = 'Application', 'Risk', 'Access', 'Resource', 'Permission', 'Owner'; Keywords = 'entra azure ad application consent audit'
    }
    @{ Command = 'Get-AppSecretExpiry'; Title = 'App secrets that expire'; Category = 'Microsoft 365 and Entra'; Group = 'Security reports'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'Microsoft.Graph.Authentication'; Columns = 'Application', 'Type', 'Status', 'DaysRemaining', 'Expires', 'Owner'; Keywords = 'entra application certificate credential'
    }
    @{ Command = 'Get-MfaReport'; Title = 'Multifactor sign-in of users'; Category = 'Microsoft 365 and Entra'; Group = 'Security reports'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'Microsoft.Graph.Authentication'; Columns = 'UserPrincipalName', 'IsAdmin', 'Rating', 'WeakAlternative', 'Methods'; Keywords = 'entra mfa authentication methods passkey'
    }
    @{ Command = 'Get-LicenseReport'; Title = 'License overview'; Category = 'Microsoft 365 and Entra'; Group = 'Users and licenses'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'Microsoft.Graph.Authentication'; Keywords = 'sku office 365 seats'
    }
    @{ Command = 'Add-UserLicense'; Title = 'Give users a license'; Category = 'Microsoft 365 and Entra'; Group = 'Users and licenses'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'Microsoft.Graph.Authentication'; Risk = 'Change'; Keywords = 'sku assign office 365'
        Warning = 'Each user takes one license. A user needs a usage location first.'
    }
    @{ Command = 'Remove-UserLicense'; Title = 'Take a license from users'; Category = 'Microsoft 365 and Entra'; Group = 'Users and licenses'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'Microsoft.Graph.Authentication'; Risk = 'Disruptive'; Keywords = 'sku unassign office 365'
        Warning = 'The users lose the services of this license. Microsoft deletes their mailbox and files after a while, usually 30 days.'
    }
    @{ Command = 'Rename-CloudUser'; Title = 'Change a sign-in name'; Category = 'Microsoft 365 and Entra'; Group = 'Users and licenses'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'Microsoft.Graph.Authentication'; Risk = 'Change'; Keywords = 'upn rename entra'
        Warning = 'The user must sign in again with the new name, and links to their OneDrive files change. Change synchronized users in Active Directory instead.'
    }
    @{ Command = 'Import-CloudUserName'; Title = 'Change sign-in names from a file'; Category = 'Microsoft 365 and Entra'; Group = 'Users and licenses'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'Microsoft.Graph.Authentication'; Risk = 'Disruptive'; Keywords = 'upn rename bulk csv entra'
        Warning = 'All users in the file must sign in again with their new name, and links to their OneDrive files change.'
    }
    @{ Command = 'Get-DeletedCloudUser'; Title = 'List deleted users'; Category = 'Microsoft 365 and Entra'; Group = 'Users and licenses'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'Microsoft.Graph.Authentication'; Keywords = 'recycle bin entra'
    }
    @{ Command = 'Restore-CloudUser'; Title = 'Restore a deleted user'; Category = 'Microsoft 365 and Entra'; Group = 'Users and licenses'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'Microsoft.Graph.Authentication'; Risk = 'Change'; Keywords = 'undelete recycle bin entra'
        Warning = 'The user can sign in again at once if the account was not disabled.'
    }
    @{ Command = 'Remove-DeletedCloudUser'; Title = 'Delete users for good'; Category = 'Microsoft 365 and Entra'; Group = 'Users and licenses'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'Microsoft.Graph.Authentication'; Risk = 'Disruptive'; Keywords = 'purge recycle bin entra'
        Warning = 'These users can never be restored, and their mailbox and files are lost.'
    }
    @{ Command = 'Send-CloudMail'; Title = 'Send an email'; Category = 'Microsoft 365 and Entra'; Group = 'Mail'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'Microsoft.Graph.Authentication'; Risk = 'Change'; Keywords = 'graph outlook message'
        Warning = 'The message is sent at once.'
    }
    @{ Command = 'Get-MailboxAuditStatus'; Title = 'Mailbox auditing'; Category = 'Microsoft 365 and Entra'; Group = 'Mail'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'ExchangeOnlineManagement'; Keywords = 'exchange audit log'
    }
    @{ Command = 'Enable-MailboxAudit'; Title = 'Turn on mailbox auditing'; Category = 'Microsoft 365 and Entra'; Group = 'Mail'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'ExchangeOnlineManagement'; Risk = 'Change'; Keywords = 'exchange audit log'
        Warning = 'This applies to all mailboxes. It is on by default.'
    }
    @{ Command = 'Get-InboxRuleEvent'; Title = 'Changes to inbox rules'; Category = 'Microsoft 365 and Entra'; Group = 'Mail'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'ExchangeOnlineManagement'; Columns = 'Time', 'User', 'Operation', 'ClientIP', 'Settings'; Keywords = 'exchange forward phishing audit mailbox'
    }
    @{ Command = 'Get-Microsoft365Endpoint'; Title = 'Addresses for the firewall'; Category = 'Microsoft 365 and Entra'; Group = 'Office and network'
        Platform = 'Windows', 'Linux', 'MacOS'; Keywords = 'url ip proxy firewall office 365'
    }
    @{ Command = 'Uninstall-Office'; Title = 'Uninstall Office'; Category = 'Microsoft 365 and Entra'; Group = 'Office and network'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'remove office 365 odt click-to-run msi'
        Warning = 'This removes every Office product, also Visio and Project. Documents stay.'
    }
    @{ Command = 'Remove-OfficeLeftover'; Title = 'Clean up after Office'; Category = 'Microsoft 365 and Entra'; Group = 'Office and network'
        Platform = 'Windows'; Admin = $true; Risk = 'Disruptive'; Keywords = 'remove office 365 cleanup click-to-run'
        Warning = 'This also deletes Office settings and unsaved recovered files of the current user. Restart the computer afterwards.'
    }
    @{ Command = 'Disconnect-CloudService'; Title = 'Sign out'; Category = 'Microsoft 365 and Entra'; Group = 'Account'
        Platform = 'Windows', 'Linux', 'MacOS'; Keywords = 'logout disconnect account switch'
    }
    @{ Command = 'Get-SharePointSite'; Title = 'List sites'; Category = 'SharePoint'; Group = 'Sites'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'PnP.PowerShell'; MinimumVersion = '7.4'; Columns = 'Type', 'Url', 'Title', 'LockState', 'StorageMB'; Keywords = 'spo onedrive lock state'
    }
    @{ Command = 'Set-SharePointSiteLock'; Title = 'Lock or unlock a site'; Category = 'SharePoint'; Group = 'Sites'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'PnP.PowerShell'; MinimumVersion = '7.4'; Risk = 'Disruptive'; Keywords = 'spo archive block'
        Warning = 'With ReadOnly nobody can save files on the site. With NoAccess nobody can open it.'
    }
    @{ Command = 'Get-SharePointUser'; Title = 'Users of a site'; Category = 'SharePoint'; Group = 'Sites'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'PnP.PowerShell'; MinimumVersion = '7.4'; Keywords = 'spo members'
    }
    @{ Command = 'Get-SharePointGroupMember'; Title = 'Members of site groups'; Category = 'SharePoint'; Group = 'Sites'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'PnP.PowerShell'; MinimumVersion = '7.4'; Keywords = 'spo owners visitors permissions'
    }
    @{ Command = 'Get-SharePointDeletedItem'; Title = 'Deleted files of a site'; Category = 'SharePoint'; Group = 'Recycle bin'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'PnP.PowerShell'; MinimumVersion = '7.4'; Keywords = 'spo recycle bin'
    }
    @{ Command = 'Restore-SharePointItem'; Title = 'Restore deleted files'; Category = 'SharePoint'; Group = 'Recycle bin'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'PnP.PowerShell'; MinimumVersion = '7.4'; Risk = 'Change'; Keywords = 'spo undelete recycle bin'
        Warning = 'The files return to the folder they were in.'
    }
    @{ Command = 'Clear-SharePointRecycleBin'; Title = 'Empty the recycle bin of a site'; Category = 'SharePoint'; Group = 'Recycle bin'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'PnP.PowerShell'; MinimumVersion = '7.4'; Risk = 'Disruptive'; Keywords = 'spo purge recycle bin'
        Warning = 'These files can never be restored.'
    }
    @{ Command = 'Get-DeletedSharePointSite'; Title = 'List deleted sites'; Category = 'SharePoint'; Group = 'Recycle bin'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'PnP.PowerShell'; MinimumVersion = '7.4'; Keywords = 'spo recycle bin tenant'
    }
    @{ Command = 'Remove-DeletedSharePointSite'; Title = 'Delete sites for good'; Category = 'SharePoint'; Group = 'Recycle bin'
        Platform = 'Windows', 'Linux', 'MacOS'; Module = 'PnP.PowerShell'; MinimumVersion = '7.4'; Risk = 'Disruptive'; Keywords = 'spo purge recycle bin tenant'
        Warning = 'These sites and all their files can never be restored.'
    }
)

#endregion

#region 4. Toolbox engine: no prompts or screen output, so another interface can reuse it

function Get-ToolboxTool {
    # Returns the catalog as objects, with the reason a tool cannot run here in Unavailable.
    $platform = if ($IsWindows) { 'Windows' } elseif ($IsLinux) { 'Linux' } else { 'MacOS' }
    $isAdmin = Test-ToolboxAdministrator
    $moduleFolders = @($env:PSModulePath -split [IO.Path]::PathSeparator | Where-Object { $_ -and (Test-Path -LiteralPath $_) })
    $hasModule = @{}
    foreach ($name in $script:ToolboxCatalog.Module | Where-Object { $_ } | Select-Object -Unique) {
        # Looking for the manifest takes milliseconds. Get-Module -ListAvailable takes seconds.
        $manifests = foreach ($folder in $moduleFolders) { "$folder/$name/$name.psd1"; "$folder/$name/*/$name.psd1" }
        $hasModule[$name] = Test-Path -Path $manifests -ErrorAction SilentlyContinue | Where-Object { $_ } | Select-Object -First 1
    }
    if (-not $script:ToolboxDescription) { $script:ToolboxDescription = @{} }
    foreach ($entry in $script:ToolboxCatalog) {
        if (-not $script:ToolboxDescription[$entry.Command]) {
            $script:ToolboxDescription[$entry.Command] = (Get-Command $entry.Command -CommandType Function).ScriptBlock.Ast.GetHelpContent().Synopsis.Trim() -replace '\s*\r?\n\s*', ' '
        }
        $missing = @($entry.Module | Where-Object { $_ -and -not $hasModule[$_] })
        [pscustomobject]@{
            Command     = $entry.Command
            Title       = $entry.Title
            Category    = $entry.Category
            Group       = $entry.Group
            Description = $script:ToolboxDescription[$entry.Command]
            Risk        = $entry.Risk ?? 'Read'
            Warning     = $entry.Warning
            Columns     = $entry.Columns
            Keywords    = $entry.Keywords
            Unavailable = if ($platform -notin $entry.Platform) { 'needs {0}' -f ($entry.Platform -join ' or ') }
            elseif ($entry.MinimumVersion -and $PSVersionTable.PSVersion -lt [version]$entry.MinimumVersion) { "needs PowerShell $($entry.MinimumVersion)" }
            elseif ($missing) { "needs the $($missing[0]) module" }
            elseif ($entry.Admin -and -not $isAdmin) { 'needs an administrator' }
            Fix         = if ($missing -and $platform -in $entry.Platform) { $script:ToolboxModuleSource[$missing[0]] ?? 'Install it with the tool "Install a PowerShell module".' }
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
            elseif ($type.IsArray) { 'List' }
            elseif ($choices) { 'Choice' }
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

    # Paths copied from a file manager often have quotes around them.
    if ($Parameter.Name -like '*Path') { $Text = $Text.Trim('"', "'") }
    $source = $Text
    if ($Parameter.Kind -eq 'List') {
        $items = if ($Text -match '^@(.+)$') {
            $listPath = $Matches[1].Trim('"', "'", ' ')
            if (-not (Test-Path -LiteralPath $listPath -PathType Leaf)) { throw "The list file $listPath was not found." }
            Get-Content -LiteralPath $listPath
        }
        else { $Text -split ',' }
        $source = @($items | ForEach-Object { $_.Trim() } | Where-Object { $_ })
        if (-not $source) { throw 'The list is empty.' }
    }
    if ($Parameter.Choices) {
        # A choice can be typed as its number in the list.
        $choices = $Parameter.Choices
        $source = @($source | ForEach-Object { if ($_ -match '^\d{1,3}$' -and $_ -notin $choices -and [int]$_ -in 1..$choices.Count) { $choices[[int]$_ - 1] } else { $_ } })
        if ($Parameter.Kind -ne 'List') { $source = $source[0] }
    }
    try { $value = [Management.Automation.LanguagePrimitives]::ConvertTo($source, $Parameter.Type, [cultureinfo]::InvariantCulture) }
    catch {
        $elementType = if ($Parameter.Type.IsArray) { $Parameter.Type.GetElementType() } else { $Parameter.Type }
        if ([Nullable]::GetUnderlyingType($elementType)) { $elementType = [Nullable]::GetUnderlyingType($elementType) }
        $expected = switch ($elementType) {
            ([ipaddress]) { 'an IP address, such as 192.168.1.10' }
            ([int]) { 'a whole number' }
            ([long]) { 'a whole number' }
            ([double]) { 'a number' }
            ([mailaddress]) { 'an email address' }
            ([datetime]) { 'a date, such as 2026-12-31 or 2026-12-31 18:00' }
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
                    if ($_ -is [int] -or $_ -is [long] -or $_ -is [double]) { $_.ToString([cultureinfo]::InvariantCulture) }
                    elseif ($_ -is [datetime]) { "'{0:yyyy-MM-dd HH:mm:ss}'" -f $_ }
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
            # If a tool has a computer or server input, an account only matters when that is filled in.
            $targets = @($parameters.Name | Where-Object { $_ -in 'ComputerName', 'Server' })
            $remote = @($targets | ForEach-Object { $argument[$_] } | Where-Object { -not (Test-LocalComputerName $_) })
            if ($targets -and -not $remote -and -not $parameter.Mandatory) { continue }
        }

        Write-Host $parameter.Label -ForegroundColor White -NoNewline
        Write-Host "  $($parameter.Description)" -ForegroundColor Gray
        if ($IsWindows -and $parameter.Name -in 'InterfaceAlias', 'InterfaceName') {
            Write-Host "  Adapters here: $((Get-NetAdapter -ErrorAction SilentlyContinue).Name -join ', ')" -ForegroundColor DarkGray
        }
        if ($parameter.Choices) {
            $number = 0
            Write-Host ('  ' + (@($parameter.Choices | ForEach-Object { $number++; "$number = $_" }) -join '   '))
        }

        $prompt = switch ($parameter.Kind) {
            'Switch' { '  y/n [n]' }
            'Credential' { if ($parameter.Mandatory) { '  Press Enter to type the account' } else { if ($targets) { '  Use a different account? y/n [n]' } else { '  Enter an account? y/n [n]' } } }
            'List' { '  Separate several with commas, or type @file.txt to read a list' + $(if ($parameter.Mandatory) { ' (required)' } else { ' [none]' }) }
            default { if ($parameter.Mandatory) { '  Value (required)' } else { '  Value [{0}]' -f ($parameter.Default ?? 'none') } }
        }

        while ($true) {
            if ($parameter.Kind -eq 'Secret') {
                $secret = Read-Host -Prompt $(if ($parameter.Mandatory) { '  Value (required, blank to cancel)' } else { '  Value [none]' }) -AsSecureString
                if ($null -eq $secret) { throw 'The toolbox needs an interactive terminal.' }
                if ($secret.Length -eq 0) { if ($parameter.Mandatory) { return } else { break } }
                $argument[$parameter.Name] = $secret
                break
            }

            $text = Read-ToolboxLine $prompt
            if ($text -eq 'cancel') { return }
            if ($parameter.Kind -eq 'Credential' -and $parameter.Mandatory) { $text = 'y' }
            if (-not $text) {
                if (-not $parameter.Mandatory) { break }
                Write-Host '  This one is required.' -ForegroundColor Yellow
                continue
            }
            if ($parameter.Kind -in 'Switch', 'Credential') {
                if ($text -in 'n', 'no') { break }
                if ($text -notin 'y', 'yes') { Write-Host '  Type y or n.' -ForegroundColor Yellow; continue }
                $argument[$parameter.Name] = if ($parameter.Kind -eq 'Switch') { $true } else { Get-Credential -Message $parameter.Description }
                break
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
            $heading = if ($InputObject.Count -gt 1) { "$name for $($item.Name ?? $item.ComputerName)" } else { $name }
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
        if ($Tool.Fix) { Write-Host $Tool.Fix }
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
        Write-Host "`n  * changes something   ! can delete data, lock people out or cut a connection" -ForegroundColor DarkGray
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
    while ($true) {
        # Read again each time, because a tool can install a module that others need.
        $tools = @(Get-ToolboxTool)
        $categories = @($tools.Category | Select-Object -Unique)
        Write-ToolboxHeader 'ADMIN TOOLBOX'
        Write-Host
        for ($i = 0; $i -lt $categories.Count; $i++) {
            $own = @($tools | Where-Object Category -EQ $categories[$i])
            $ready = @($own | Where-Object { -not $_.Unavailable }).Count
            Write-Host ('  {0,3}  {1,-32}' -f ($i + 1), $categories[$i]) -NoNewline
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
