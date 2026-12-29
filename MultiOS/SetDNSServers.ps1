<#
.SYNOPSIS
    Sets DNS servers on selected network connections across supported platforms.
#>

#Requires -Version 7.0

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ipaddress[]]$ServerAddress,

    [string[]]$Interface,

    [switch]$FlushCache,

    [Parameter(DontShow)]
    [switch]$Confirm
)

$ConfirmPreference = 'None'
if ($Confirm) { Write-Verbose 'Confirmation is disabled for unattended execution.' }

function Clear-LocalDnsCache {
    if ($IsWindows) {
        Clear-DnsClientCache -ErrorAction Stop
        $method = 'Clear-DnsClientCache'
    }
    elseif ($IsMacOS) {
        if ([Environment]::UserName -ne 'root') { throw 'Run this script as root on macOS.' }
        & /usr/bin/dscacheutil -flushcache
        if ($LASTEXITCODE -ne 0) { throw "dscacheutil failed with exit code $LASTEXITCODE." }
        & /usr/bin/killall -HUP mDNSResponder
        if ($LASTEXITCODE -ne 0) { throw "mDNSResponder reload failed with exit code $LASTEXITCODE." }
        $method = 'dscacheutil and mDNSResponder'
    }
    elseif ($IsLinux) {
        if ([Environment]::UserName -ne 'root') { throw 'Run this script as root on Linux.' }
        # resolvectl can be installed while systemd-resolved is not running.
        $resolvedState = if (Get-Command resolvectl -CommandType Application -ErrorAction SilentlyContinue) { & systemctl is-active systemd-resolved 2>$null }
        if ($resolvedState -eq 'active') {
            & resolvectl flush-caches
            $method = 'resolvectl'
        }
        elseif (Get-Command systemctl -CommandType Application -ErrorAction SilentlyContinue) {
            $resolver = @('systemd-resolved', 'nscd', 'dnsmasq') |
                Where-Object { (& systemctl is-active $_ 2>$null) -eq 'active' } |
                Select-Object -First 1
            if (-not $resolver) {
                # Debian, for example, has no DNS cache by default, so there is nothing to clear.
                Write-Warning 'No supported active DNS caching service was found.'
                return [pscustomobject]@{ ComputerName = [Environment]::MachineName; Method = $null; Cleared = $false }
            }
            & systemctl restart $resolver
            $method = "systemctl restart $resolver"
        }
        else {
            throw 'Neither resolvectl nor systemctl was found.'
        }
        if ($LASTEXITCODE -ne 0) { throw "DNS cache flush failed with exit code $LASTEXITCODE." }
    }
    else {
        throw "Unsupported platform '$($PSVersionTable.Platform)'."
    }

    [pscustomobject]@{ ComputerName = [Environment]::MachineName; Method = $method; Cleared = $true }
}

if ($IsWindows) {
    $adapters = if ($Interface) {
        foreach ($name in $Interface) { Get-NetAdapter -Name $name -ErrorAction Stop }
    }
    else {
        Get-NetAdapter | Where-Object Status -EQ 'Up'
    }
    foreach ($adapter in $adapters) {
        Set-DnsClientServerAddress -InterfaceIndex $adapter.InterfaceIndex -ServerAddresses $ServerAddress.IPAddressToString -ErrorAction Stop
    }
}
elseif ($IsMacOS) {
    if ([Environment]::UserName -ne 'root') { throw 'Run this script as root on macOS.' }
    if (-not $Interface) { throw 'Specify one or more network service names with -Interface on macOS.' }
    foreach ($service in $Interface) {
        & /usr/sbin/networksetup -setdnsservers $service $ServerAddress.IPAddressToString
        if ($LASTEXITCODE -ne 0) { throw "networksetup failed with exit code $LASTEXITCODE for '$service'." }
    }
}
elseif ($IsLinux) {
    if ([Environment]::UserName -ne 'root') { throw 'Run this script as root on Linux.' }
    # resolvectl can be installed while systemd-resolved is not running.
    $resolvedState = if (Get-Command resolvectl -CommandType Application -ErrorAction SilentlyContinue) { & systemctl is-active systemd-resolved 2>$null }
    if ($resolvedState -eq 'active') {
        if (-not $Interface) {
            $Interface = @((& ip route show default | Select-Object -First 1) -replace '^.*\sdev\s+(\S+).*$', '$1')
        }
        foreach ($name in $Interface) {
            & resolvectl dns $name $ServerAddress.IPAddressToString
            if ($LASTEXITCODE -ne 0) { throw "resolvectl failed with exit code $LASTEXITCODE for '$name'." }
        }
    }
    elseif (Get-Command nmcli -CommandType Application -ErrorAction SilentlyContinue) {
        if (-not $Interface) {
            $device = (& ip route show default | Select-Object -First 1) -replace '^.*\sdev\s+(\S+).*$', '$1'
            if ($device) { $Interface = @(& nmcli --get-values GENERAL.CONNECTION device show $device) }
            if (-not $Interface) { throw 'No default connection was found. Specify NetworkManager connection names with -Interface.' }
        }
        foreach ($connection in $Interface) {
            $ipv4 = @($ServerAddress | Where-Object AddressFamily -EQ InterNetwork).IPAddressToString -join ','
            $ipv6 = @($ServerAddress | Where-Object AddressFamily -EQ InterNetworkV6).IPAddressToString -join ','
            if ($ipv4) {
                & nmcli connection modify $connection ipv4.dns $ipv4 ipv4.ignore-auto-dns yes
                if ($LASTEXITCODE -ne 0) { throw "nmcli failed to set ipv4 DNS on '$connection' (exit $LASTEXITCODE)." }
            }
            if ($ipv6) {
                & nmcli connection modify $connection ipv6.dns $ipv6 ipv6.ignore-auto-dns yes
                if ($LASTEXITCODE -ne 0) { throw "nmcli failed to set ipv6 DNS on '$connection' (exit $LASTEXITCODE)." }
            }
            & nmcli connection up $connection
            if ($LASTEXITCODE -ne 0) { throw "nmcli failed with exit code $LASTEXITCODE for '$connection'." }
        }
    }
    else {
        throw 'Neither resolvectl nor nmcli was found.'
    }
}
else {
    throw "Unsupported platform '$($PSVersionTable.Platform)'."
}

if ($FlushCache) {
    Clear-LocalDnsCache
}
