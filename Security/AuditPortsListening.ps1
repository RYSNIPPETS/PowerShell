<#
.SYNOPSIS
    Lists open ports with the program behind each one and whether the firewall lets other computers in.
.DESCRIPTION
    Exposure is one of:
      LocalOnly   The port accepts connections from this computer only.
      Blocked     No enabled firewall rule allows the connection.
      Allowed     At least one rule allows it. See FirewallRule and RemoteAddress.
      NoFirewall  The firewall is off, or allows inbound connections by default, for an active network profile.

    Rules are matched on protocol, port, program, service and network profile. Local address, interface, user
    and IPsec conditions are not evaluated, and rules for Store apps are ignored, so confirm important results
    from another computer. SignatureStatus
    checks the program's digital signature. For ports held by svchost, Service names the services in that process.

    Run it elevated, or some program paths stay empty. Remote computers are queried through PowerShell remoting.
    This script changes nothing.
.EXAMPLE
    ./AuditPortsListening.ps1 | Where-Object Exposure -In 'Allowed', 'NoFirewall'
.EXAMPLE
    ./AuditPortsListening.ps1 -ComputerName server01 -IncludeUdp
#>

[CmdletBinding()]
param(
    [Parameter(ValueFromPipeline, ValueFromPipelineByPropertyName)]
    [Alias('Name')]
    [string[]]$ComputerName = 'localhost',

    [pscredential]$Credential,

    [switch]$IncludeUdp
)

begin {
    if (-not $IsWindows) { throw 'This script requires Windows.' }

    # Remote computers run this block in Windows PowerShell 5.1.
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
}

process {
    foreach ($computer in $ComputerName) {
        $isLocal = $computer -in '.', 'localhost', $env:COMPUTERNAME
        $label = if ($isLocal) { $env:COMPUTERNAME } else { $computer }
        try {
            $results = if ($isLocal) { & $checkScript $IncludeUdp.IsPresent }
            else {
                $parameters = @{ ComputerName = $computer; ScriptBlock = $checkScript; ArgumentList = $IncludeUdp.IsPresent; ErrorAction = 'Stop' }
                if ($Credential) { $parameters.Credential = $Credential }
                Invoke-Command @parameters
            }
            $results | Select-Object @{ Name = 'ComputerName'; Expression = { $label } }, Protocol, LocalAddress, LocalPort, Exposure, Process, ProcessId, Service, Path, SignatureStatus, FirewallRule, RemoteAddress
        }
        catch { Write-Error "$label could not be checked: $($_.Exception.Message)" }
    }
}
