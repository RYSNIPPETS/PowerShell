<#
.SYNOPSIS
    Sets the host name and a static IPv4 configuration on Windows, Linux, or macOS. Replaces the current IPv4 addresses and gateway.
#>

#Requires -Version 7.0

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$NewComputerName,

    [Parameter(Mandatory)]
    [ipaddress]$IPAddress,

    [Parameter(Mandatory)]
    [ValidateRange(0, 32)]
    [int]$PrefixLength,

    [Parameter(Mandatory)]
    [ipaddress]$Gateway,

    [Parameter(Mandatory)]
    [ipaddress[]]$DnsServer,

    [Parameter(Mandatory)]
    [string]$InterfaceName,

    [switch]$Restart,

    [Parameter(DontShow)]
    [switch]$Confirm
)

$ConfirmPreference = 'None'
if ($Confirm) { Write-Verbose 'Confirmation is disabled for unattended execution.' }

function Set-WindowsStaticAddress {
    # Swaps the IPv4 addresses, gateway and DNS servers of one adapter, and puts
    # the old addresses and gateway back if a step fails.
    # The networking commands need their own ErrorAction, because they do not see this script's $ErrorActionPreference.
    param([string]$InterfaceAlias, [ipaddress]$IPAddress, [int]$PrefixLength, [ipaddress]$DefaultGateway, [ipaddress[]]$DnsServerAddress)

    foreach ($address in $IPAddress, $DefaultGateway) {
        if ($address.AddressFamily -ne 'InterNetwork') { throw "$address is not an IPv4 address." }
    }
    $adapter = @(Get-NetAdapter -Name $InterfaceAlias -ErrorAction Stop)
    if ($adapter.Count -ne 1) { throw "'$InterfaceAlias' matches $($adapter.Count) adapters. Enter the name of one adapter." }
    $index = $adapter[0].ifIndex
    $usedDhcp = "$((Get-NetIPInterface -InterfaceIndex $index -AddressFamily IPv4 -ErrorAction Stop).Dhcp)" -eq 'Enabled'
    $old = Get-WindowsStaticAddress -InterfaceIndex $index -SkipActive:$usedDhcp

    try {
        # Windows adds an address next to the old one, and refuses a second default gateway, so the old ones go first.
        Remove-WindowsStaticAddress -InterfaceIndex $index -Setting $old
        $null = New-NetIPAddress -InterfaceIndex $index -IPAddress $IPAddress -PrefixLength $PrefixLength -DefaultGateway $DefaultGateway -AddressFamily IPv4 -ErrorAction Stop
        if ($adapter[0].Status -eq 'Up') {
            # Windows first checks that no other device uses the address. It is Tentative until then.
            $clock = [Diagnostics.Stopwatch]::StartNew()
            do {
                Start-Sleep -Milliseconds 250
                $state = "$((Get-NetIPAddress -InterfaceIndex $index -IPAddress $IPAddress -PolicyStore ActiveStore -ErrorAction Stop).AddressState)"
            } while ($state -eq 'Tentative' -and $clock.Elapsed.TotalSeconds -lt 10)
            if ($state -eq 'Duplicate') { throw "Another device already uses $IPAddress." }
            if ($state -eq 'Tentative') { throw "The address $IPAddress is still tentative after 10 seconds." }
            if ($state -ne 'Preferred') { throw "The address $IPAddress is not usable. Windows reported '$state'." }
        }
        Set-DnsClientServerAddress -InterfaceIndex $index -ServerAddresses $DnsServerAddress.IPAddressToString -ErrorAction Stop
    }
    catch {
        $reason = $_.Exception.Message
        $oldText = if ($usedDhcp) { 'automatic (DHCP)' }
        else { "address $(@($old.Addresses | ForEach-Object { "$($_.IPAddress)/$($_.PrefixLength)" }) -join ', '), gateway $($old.Gateways.NextHop -join ', ')" }
        try {
            Remove-WindowsStaticAddress -InterfaceIndex $index -Setting (Get-WindowsStaticAddress -InterfaceIndex $index)
            if ($usedDhcp) {
                Set-NetIPInterface -InterfaceIndex $index -AddressFamily IPv4 -Dhcp Enabled -ErrorAction Stop
                if ($adapter[0].Status -eq 'Up') {
                    # Windows does not always ask for an address by itself after DHCP is turned back on.
                    $null = ipconfig.exe /renew $adapter[0].Name
                    # Look for the address itself, because ipconfig can report success without getting one.
                    $lease = Get-NetIPAddress -InterfaceIndex $index -AddressFamily IPv4 -PolicyStore ActiveStore -ErrorAction SilentlyContinue | Where-Object PrefixOrigin -EQ 'Dhcp'
                    if (-not $lease) { $oldText += ', but no address was received. To try again, run: ipconfig /renew' }
                }
            }
            else {
                foreach ($address in $old.Addresses) {
                    $null = New-NetIPAddress -InterfaceIndex $index -IPAddress $address.IPAddress -PrefixLength $address.PrefixLength -SkipAsSource $address.SkipAsSource -AddressFamily IPv4 -ErrorAction Stop
                }
                foreach ($gateway in $old.Gateways) {
                    $null = New-NetRoute -InterfaceIndex $index -DestinationPrefix '0.0.0.0/0' -NextHop $gateway.NextHop -RouteMetric $gateway.RouteMetric -ErrorAction Stop
                }
            }
        }
        catch { throw "The address could not be changed: $reason The old settings could not be put back either: $($_.Exception.Message) Set them by hand on '$InterfaceAlias'. They were: $oldText." }
        throw "The address could not be changed, so the old settings were put back ($oldText). The computer name was not changed. $reason"
    }
}

function Get-WindowsStaticAddress {
    # Reads the IPv4 addresses and default gateways of one adapter.
    # Windows keeps the settings in use (active) apart from those it loads at startup (persistent). An unplugged adapter
    # can have only the second kind. With DHCP, the active ones belong to DHCP, so SkipActive leaves them out.
    param([int]$InterfaceIndex, [switch]$SkipActive)

    $addresses = [Collections.Generic.List[object]]::new()
    $gateways = [Collections.Generic.List[object]]::new()
    foreach ($store in 'ActiveStore', 'PersistentStore') {
        if ($SkipActive -and $store -eq 'ActiveStore') { continue }
        $target = @{ InterfaceIndex = $InterfaceIndex; AddressFamily = 'IPv4'; PolicyStore = $store; ErrorAction = 'Stop' }
        try { Get-NetIPAddress @target | Where-Object PrefixOrigin -NE 'WellKnown' | ForEach-Object { $addresses.Add($_) } }
        catch { if ($_.CategoryInfo.Category -ne 'ObjectNotFound') { throw } }
        try { Get-NetRoute @target -DestinationPrefix '0.0.0.0/0' | ForEach-Object { $gateways.Add($_) } }
        catch { if ($_.CategoryInfo.Category -ne 'ObjectNotFound') { throw } }
    }
    @{
        Addresses = @($addresses | Group-Object IPAddress | ForEach-Object { $_.Group[0] })
        Gateways  = @($gateways | Group-Object NextHop | ForEach-Object { $_.Group[0] })
    }
}

function Remove-WindowsStaticAddress {
    # Removes what Get-WindowsStaticAddress returned, from the active and the persistent settings.
    param([int]$InterfaceIndex, [hashtable]$Setting)

    foreach ($store in 'ActiveStore', 'PersistentStore') {
        $target = @{ InterfaceIndex = $InterfaceIndex; PolicyStore = $store; Confirm = $false; ErrorAction = 'Stop' }
        foreach ($gateway in $Setting.Gateways) {
            try { Remove-NetRoute @target -DestinationPrefix '0.0.0.0/0' -NextHop $gateway.NextHop }
            catch { if ($_.CategoryInfo.Category -ne 'ObjectNotFound') { throw } }
        }
        foreach ($address in $Setting.Addresses) {
            try { Remove-NetIPAddress @target -IPAddress $address.IPAddress }
            catch { if ($_.CategoryInfo.Category -ne 'ObjectNotFound') { throw } }
        }
    }
}

if ($IPAddress.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork -or
    $Gateway.AddressFamily -ne [Net.Sockets.AddressFamily]::InterNetwork) {
    throw 'IPAddress and Gateway must be IPv4 addresses.'
}

if ($IsWindows) {
    # The address comes first, because a failure there stops the script before the rename.
    Set-WindowsStaticAddress -InterfaceAlias $InterfaceName -IPAddress $IPAddress -PrefixLength $PrefixLength -DefaultGateway $Gateway -DnsServerAddress $DnsServer
    # Rename-Computer reports an error when the name stays the same.
    if ($NewComputerName -ne $env:COMPUTERNAME) { Rename-Computer -NewName $NewComputerName -Force -Restart:$false -ErrorAction Stop }

    if ($Restart) {
        Restart-Computer -Force
    }
}
elseif ($IsLinux) {
    if ([Environment]::UserName -ne 'root') { throw 'Run this script as root on Linux.' }
    foreach ($command in 'hostnamectl', 'nmcli') {
        if (-not (Get-Command $command -CommandType Application -ErrorAction SilentlyContinue)) { throw "'$command' was not found." }
    }

    & hostnamectl set-hostname $NewComputerName
    if ($LASTEXITCODE -ne 0) { throw "hostnamectl failed with exit code $LASTEXITCODE." }

    # Debian maps the computer name to 127.0.1.1. With the old name there, sudo cannot resolve the new one.
    $hostsLines = @(Get-Content -LiteralPath /etc/hosts)
    if ($hostsLines -match '^\s*127\.0\.1\.1\s') {
        $hostsLines -replace '^\s*127\.0\.1\.1\s.*$', "127.0.1.1`t$NewComputerName" | Set-Content -LiteralPath /etc/hosts
    }

    & nmcli connection modify $InterfaceName ipv4.addresses "$IPAddress/$PrefixLength" ipv4.gateway $Gateway.IPAddressToString ipv4.dns ($DnsServer.IPAddressToString -join ',') ipv4.method manual
    if ($LASTEXITCODE -ne 0) { throw "nmcli modify failed with exit code $LASTEXITCODE." }
    & nmcli connection up $InterfaceName
    if ($LASTEXITCODE -ne 0) { throw "nmcli activation failed with exit code $LASTEXITCODE." }

    if ($Restart) {
        & shutdown -r now
    }
}
elseif ($IsMacOS) {
    if ([Environment]::UserName -ne 'root') { throw 'Run this script as root on macOS.' }
    $maskOctets = for ($octet = 0; $octet -lt 4; $octet++) {
        $bits = [Math]::Clamp($PrefixLength - ($octet * 8), 0, 8)
        if ($bits -eq 0) { 0 } else { 256 - [Math]::Pow(2, 8 - $bits) }
    }
    $subnetMask = $maskOctets -join '.'

    foreach ($nameType in 'ComputerName', 'HostName', 'LocalHostName') {
        & /usr/sbin/scutil --set $nameType $NewComputerName
        if ($LASTEXITCODE -ne 0) { throw "scutil failed with exit code $LASTEXITCODE for '$nameType'." }
    }

    & /usr/sbin/networksetup -setmanual $InterfaceName $IPAddress.IPAddressToString $subnetMask $Gateway.IPAddressToString
    if ($LASTEXITCODE -ne 0) { throw "networksetup failed with exit code $LASTEXITCODE." }
    & /usr/sbin/networksetup -setdnsservers $InterfaceName $DnsServer.IPAddressToString
    if ($LASTEXITCODE -ne 0) { throw "networksetup DNS configuration failed with exit code $LASTEXITCODE." }

    if ($Restart) {
        & /sbin/shutdown -r now
    }
}
else {
    throw "Unsupported platform '$($PSVersionTable.Platform)'."
}

[pscustomobject]@{
    ComputerName  = $NewComputerName
    InterfaceName = $InterfaceName
    IPAddress     = $IPAddress
    PrefixLength  = $PrefixLength
    Gateway       = $Gateway
    DnsServer     = $DnsServer
    Restart       = $Restart.IsPresent
}
