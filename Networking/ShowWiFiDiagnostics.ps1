<#
.SYNOPSIS
    Shows the Wi-Fi diagnostics that netsh wlan show wlanreport collects, one menu item at a time.
.DESCRIPTION
    Reads the same event logs, commands and certificate stores as the WLAN report and returns the
    results in the PowerShell session. Run it without parameters for the numbered menu, or use
    -Selection to return one item unattended. Event options cover the last -Days days (3 by default,
    like the report).

     1  WLAN Events          Microsoft-Windows-WLAN-AutoConfig operational log
     2  NCSI Events          Microsoft-Windows-NCSI operational log
     3  NDIS Events          Microsoft-Windows-NDIS operational and System events
     4  EAP Events           Microsoft-Windows-EapHost operational log
     5  WCM Events           Microsoft-Windows-Wcmsvc operational log
     6  Kernel Events        System log: Kernel-Power and Kernel-Boot (sleep, wake and boot)
     7  System Events        System log: critical, error and warning events
     8  ipconfig             ipconfig /all
     9  netsh wlan show all  netsh wlan show all
    10  Wireless Profiles    netsh wlan show profiles
    11  Certificates         LocalMachine\My and CurrentUser\My certificate stores
    12  User Info            Current user name, domain and DNS domain
    13  Network Devices      Present network-class devices with adapter status and driver details
     G  Full WLAN report     netsh wlan show wlanreport (the menu also opens it in your browser)

    CurrentUser\My and User Info reflect the account running the script, including when run as a
    different administrator or from a scheduled task. Network Devices includes present hidden
    adapters and excludes disconnected devices that Windows has retained in its inventory.

    On Windows 11 24H2 and later, some Wi-Fi details require location access. Check Settings >
    Privacy & security > Location if netsh reports that access is unavailable.
.PARAMETER Selection
    Menu item to return without showing the menu: 1-13, or G for the full WLAN report.
.PARAMETER Interactive
    Shows the numbered menu. Running the script without -Selection does the same.
.PARAMETER Days
    Number of days of events to show. Also passed to netsh as the report duration. Default: 3.
.EXAMPLE
    .\ShowWiFiDiagnostics.ps1
.EXAMPLE
    .\ShowWiFiDiagnostics.ps1 -Selection 1 -Days 7
.EXAMPLE
    .\ShowWiFiDiagnostics.ps1 -Selection G
#>

#Requires -RunAsAdministrator

[CmdletBinding(DefaultParameterSetName = 'Interactive')]
param(
    [Parameter(Mandatory, ParameterSetName = 'Selection')]
    [ValidateSet('1', '2', '3', '4', '5', '6', '7', '8', '9', '10', '11', '12', '13', 'G')]
    [string]$Selection,

    [Parameter(ParameterSetName = 'Interactive')]
    [switch]$Interactive,

    [ValidateRange(1, 365)]
    [int]$Days = 3
)

$isWindowsPlatform = ($IsWindows -eq $true) -or ($env:OS -eq 'Windows_NT')
if (-not $isWindowsPlatform) {
    throw 'ShowWiFiDiagnostics.ps1 is a Windows-only script.'
}

<# FUNCTIONS #>
function Show-WiFiMenu {
    param(
        [Parameter(Mandatory)]
        [int]$Days
    )

    $dayLabel = if ($Days -eq 1) { 'day' } else { 'days' }
    Clear-Host
    Write-Host "================ WiFi Utility (last $Days $dayLabel) ================"
    Write-Host ' 1: WLAN Events'
    Write-Host ' 2: NCSI Events'
    Write-Host ' 3: NDIS Events'
    Write-Host ' 4: EAP Events'
    Write-Host ' 5: WCM Events'
    Write-Host ' 6: Kernel Events'
    Write-Host ' 7: System Events'
    Write-Host ' 8: ipconfig'
    Write-Host ' 9: netsh wlan show all'
    Write-Host '10: Wireless Profiles'
    Write-Host '11: Certificates'
    Write-Host '12: User Info'
    Write-Host '13: Network Devices'
    Write-Host ' G: Generate the full WLAN report and open it'
    Write-Host ' Q: Quit'
}

function Get-WiFiEvent {
    param(
        [Parameter(Mandatory)]
        [string[]]$LogName,

        [Parameter(Mandatory)]
        [int]$Days,

        [string[]]$SystemProviderName,

        [int[]]$Level
    )

    $readErrors = [System.Collections.Generic.List[string]]::new()
    $logs = [System.Collections.Generic.List[object]]::new()
    foreach ($name in $LogName) {
        $previousCount = $logs.Count
        try {
            Get-WinEvent -ListLog $name -ErrorAction Stop |
                Where-Object { $_.LogType -in 'Administrative', 'Operational' } |
                ForEach-Object { $logs.Add($_) }
        }
        catch {
            if ($_.FullyQualifiedErrorId -notlike 'NoMatchingLogsFound*') {
                $readErrors.Add(('Could not enumerate event logs matching {0}: {1}' -f $name, $_.Exception.Message))
                continue
            }
        }

        if ($logs.Count -eq $previousCount) {
            Write-Warning ('No administrative or operational event log matches {0}.' -f $name)
        }
    }

    $startTime = (Get-Date).AddDays(-$Days)
    $queriedLogs = [System.Collections.Generic.List[string]]::new()
    $records = @(foreach ($log in $logs) {
        if (-not $log.IsEnabled) {
            Write-Warning ('The {0} log is turned off, so Windows is not recording these events. To turn it on, run: wevtutil sl "{0}" /e:true' -f $log.LogName)
            if (-not ($log.RecordCount -gt 0)) {
                continue
            }
        }

        $filter = @{ LogName = $log.LogName; StartTime = $startTime }
        if ($log.LogName -eq 'System' -and $SystemProviderName) {
            $filter.ProviderName = $SystemProviderName
        }
        if ($Level) {
            $filter.Level = $Level
        }

        try {
            $events = Get-WinEvent -FilterHashtable $filter -ErrorAction Stop
            $events
        }
        catch {
            if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') {
                $readErrors.Add(('Could not read events from {0}: {1}' -f $log.LogName, $_.Exception.Message))
                continue
            }
        }
        $queriedLogs.Add($log.LogName)
    })

    if ($readErrors.Count -gt 0) {
        if ($queriedLogs.Count -eq 0) {
            throw ($readErrors -join [Environment]::NewLine)
        }
        foreach ($readError in $readErrors) {
            Write-Warning $readError
        }
    }

    if ($records.Count -eq 0) {
        if ($queriedLogs.Count -gt 0) {
            Write-Host ('No matching events in {0} from the last {1} day(s).' -f ($queriedLogs -join ', '), $Days) -ForegroundColor Yellow
        }
        return
    }

    $records | Sort-Object -Property TimeCreated | ForEach-Object {
        [pscustomobject]@{
            TimeCreated  = $_.TimeCreated
            Id           = $_.Id
            Level        = $_.LevelDisplayName
            ProviderName = $_.ProviderName
            LogName      = $_.LogName
            Message      = $_.Message
        }
    }
}

function Invoke-WiFiNativeCommand {
    param(
        [Parameter(Mandatory)]
        [string]$FileName,

        [Parameter(Mandatory)]
        [string[]]$ArgumentList
    )

    $application = Get-Command -Name $FileName -CommandType Application -ErrorAction Stop | Select-Object -First 1
    # Handle nonzero exits here so the error includes the command's stdout in PowerShell 7.4 and later.
    $PSNativeCommandUseErrorActionPreference = $false
    $output = & $application.Path @ArgumentList
    if (-not $? -or $LASTEXITCODE -ne 0) {
        throw ('{0} {1} failed (exit code {2}).{3}{4}' -f $FileName, ($ArgumentList -join ' '), $LASTEXITCODE, [Environment]::NewLine, ($output -join [Environment]::NewLine))
    }
    $output
}

function Get-WiFiCertificate {
    $stores = 'LocalMachine\My', 'CurrentUser\My'
    $readErrors = [System.Collections.Generic.List[string]]::new()
    $readStores = [System.Collections.Generic.List[string]]::new()
    $certificates = foreach ($store in $stores) {
        try {
            $items = Get-ChildItem -LiteralPath ('Cert:\{0}' -f $store) -ErrorAction Stop
        }
        catch {
            $readErrors.Add(('Could not read certificate store {0}: {1}' -f $store, $_.Exception.Message))
            continue
        }
        $readStores.Add($store)
        foreach ($item in $items) {
            [pscustomobject]@{
                Store      = $store
                Subject    = $item.Subject
                Issuer     = $item.Issuer
                NotAfter   = $item.NotAfter
                Thumbprint = $item.Thumbprint
            }
        }
    }

    if ($readStores.Count -eq 0) {
        throw ($readErrors -join [Environment]::NewLine)
    }
    foreach ($readError in $readErrors) {
        Write-Warning $readError
    }
    if (-not $certificates) {
        Write-Host ('No certificates in {0}.' -f ($readStores -join ' or ')) -ForegroundColor Yellow
        return
    }
    $certificates
}

function Get-WiFiUserInfo {
    $identity = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    [pscustomobject]@{
        UserName      = $identity.Name
        UserDomain    = $env:USERDOMAIN
        UserDnsDomain = $env:USERDNSDOMAIN
    }
}

function Get-WiFiNetworkDevice {
    try {
        $devices = Get-PnpDevice -Class Net -PresentOnly -ErrorAction Stop |
            Sort-Object -Property FriendlyName
    }
    catch {
        if ($_.FullyQualifiedErrorId -notlike 'CmdletizationQuery_NotFound*') {
            throw ('Could not enumerate present network devices: {0}' -f $_.Exception.Message)
        }
        $devices = @()
    }
    if (-not $devices) {
        Write-Host 'No network devices found.' -ForegroundColor Yellow
        return
    }

    $adapters = @{}
    try {
        Get-NetAdapter -IncludeHidden -ErrorAction Stop | ForEach-Object {
            if ($_.PnPDeviceID) {
                $adapters[$_.PnPDeviceID] = $_
            }
        }
    }
    catch {
        Write-Warning ('Could not read all network adapter details (name, status, MAC address): {0}' -f $_.Exception.Message)
    }

    $driverKeys = 'DEVPKEY_Device_DriverVersion', 'DEVPKEY_Device_DriverDate'
    foreach ($device in $devices) {
        $adapter = $adapters[$device.InstanceId]
        $status = if ($adapter) { $adapter.Status } else { $device.Status }
        $driver = @{}
        foreach ($key in $driverKeys) {
            try {
                $property = Get-PnpDeviceProperty -InstanceId $device.InstanceId -KeyName $key -ErrorAction Stop
                $driver[$key] = $property.Data
            }
            catch {
                Write-Warning ('Could not read {0} for {1} ({2}): {3}' -f $key, $device.FriendlyName, $device.InstanceId, $_.Exception.Message)
            }
        }

        [pscustomobject]@{
            Device        = $device.FriendlyName
            Adapter       = $adapter.Name
            Status        = $status
            MacAddress    = $adapter.MacAddress
            DriverVersion = $driver['DEVPKEY_Device_DriverVersion']
            DriverDate    = $driver['DEVPKEY_Device_DriverDate']
        }
    }
}

function Invoke-WiFiReport {
    param(
        [Parameter(Mandatory)]
        [int]$Days,

        [switch]$Open
    )

    $reportPath = Join-Path -Path $env:ProgramData -ChildPath 'Microsoft\Windows\WlanReport\wlan-report-latest.html'
    $previousWriteTime = try {
        (Get-Item -LiteralPath $reportPath -ErrorAction Stop).LastWriteTimeUtc
    }
    catch [System.Management.Automation.ItemNotFoundException] {
        $null
    }

    Write-Host ('Generating the WLAN report for the last {0} day(s). This can take a minute...' -f $Days)
    $output = Invoke-WiFiNativeCommand -FileName 'netsh.exe' -ArgumentList 'wlan', 'show', 'wlanreport', "duration=$Days"
    try {
        $report = Get-Item -LiteralPath $reportPath -ErrorAction Stop
    }
    catch [System.Management.Automation.ItemNotFoundException] {
        throw ('netsh finished without creating a report at {0}.{1}{2}' -f $reportPath, [Environment]::NewLine, ($output -join [Environment]::NewLine))
    }
    if ($report -isnot [System.IO.FileInfo]) {
        throw ('The WLAN report path does not point to a file: {0}' -f $reportPath)
    }
    if ($report.LastWriteTimeUtc -eq $previousWriteTime) {
        throw ('netsh finished without updating the existing report at {0}.{1}{2}' -f $reportPath, [Environment]::NewLine, ($output -join [Environment]::NewLine))
    }

    Write-Host ('Report written to: {0}' -f $report.FullName)
    if ($Open) {
        Invoke-Item -LiteralPath $report.FullName -ErrorAction Stop
    }
    $report
}

function Invoke-WiFiSelection {
    param(
        [Parameter(Mandatory)]
        [string]$Selection,

        [Parameter(Mandatory)]
        [int]$Days,

        [switch]$OpenReport
    )

    switch ($Selection) {
        '1' { Get-WiFiEvent -LogName 'Microsoft-Windows-WLAN-AutoConfig/*' -Days $Days }
        '2' { Get-WiFiEvent -LogName 'Microsoft-Windows-NCSI/*' -Days $Days }
        '3' { Get-WiFiEvent -LogName 'Microsoft-Windows-NDIS/*', 'System' -SystemProviderName 'Microsoft-Windows-NDIS' -Days $Days }
        '4' { Get-WiFiEvent -LogName 'Microsoft-Windows-EapHost/*' -Days $Days }
        '5' { Get-WiFiEvent -LogName 'Microsoft-Windows-Wcmsvc/*' -Days $Days }
        '6' { Get-WiFiEvent -LogName 'System' -SystemProviderName 'Microsoft-Windows-Kernel-Power', 'Microsoft-Windows-Kernel-Boot' -Days $Days }
        '7' { Get-WiFiEvent -LogName 'System' -Level 1, 2, 3 -Days $Days }
        '8' { Invoke-WiFiNativeCommand -FileName 'ipconfig.exe' -ArgumentList '/all' }
        '9' { Invoke-WiFiNativeCommand -FileName 'netsh.exe' -ArgumentList 'wlan', 'show', 'all' }
        '10' { Invoke-WiFiNativeCommand -FileName 'netsh.exe' -ArgumentList 'wlan', 'show', 'profiles' }
        '11' { Get-WiFiCertificate }
        '12' { Get-WiFiUserInfo }
        '13' { Get-WiFiNetworkDevice }
        'G' { Invoke-WiFiReport -Days $Days -Open:$OpenReport }
        default { Write-Host "'$Selection' is not on the menu." -ForegroundColor Yellow }
    }
}

function Show-WiFiResult {
    param(
        [Parameter(Mandatory)]
        [string]$Selection,

        [object[]]$InputObject
    )

    if (-not $InputObject -or $Selection -eq 'G') {
        return
    }

    if ($Selection -in '1', '2', '3', '4', '5', '6', '7') {
        $columns = @(
            @{ Name = 'Time'; Expression = { $_.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss') }; Width = 19 }
            @{ Name = 'Id'; Expression = { $_.Id }; Width = 5 }
            @{ Name = 'Level'; Expression = { $_.Level }; Width = 11 }
        )
        if ($Selection -in '6', '7') {
            $columns += @{ Name = 'Source'; Expression = { $_.ProviderName -replace '^Microsoft-Windows-', '' }; Width = 24 }
        }
        # Event messages span several lines. Joining them keeps one event per row.
        $columns += @{ Name = 'Message'; Expression = { ($_.Message -split '\r?\n' | ForEach-Object { $_.Trim() } | Where-Object { $_ }) -join ' | ' } }
        $InputObject | Format-Table -Property $columns -Wrap | Out-Host
    }
    elseif ($Selection -in '11', '12') {
        $InputObject | Format-List | Out-Host
    }
    elseif ($Selection -eq '13') {
        $columns = @(
            'Device'
            'Adapter'
            'Status'
            'MacAddress'
            'DriverVersion'
            @{ Name = 'DriverDate'; Expression = { if ($_.DriverDate -is [datetime]) { $_.DriverDate.ToString('yyyy-MM-dd') } else { $_.DriverDate } } }
        )
        $InputObject | Format-Table -Property $columns -Wrap | Out-Host
    }
    else {
        $InputObject | Out-Host
    }
}

<# EXECUTE SELECTION #>
# -Selection returns one item. Anything else, including no parameters, opens the menu.
if ($Selection -and -not $Interactive) {
    Invoke-WiFiSelection -Selection $Selection -Days $Days
    return
}

<# EXECUTE INTERACTIVE MENU #>
do {
    Show-WiFiMenu -Days $Days
    try {
        $choice = ([string](Read-Host -Prompt 'Please make a selection')).Trim()
    }
    catch {
        # Read-Host fails under pwsh -NonInteractive. Stop here instead of redrawing the menu forever.
        throw ('The menu needs an interactive session. Use -Selection to return one item without it. {0}' -f $_.Exception.Message)
    }
    if ($choice -and $choice -ne 'q') {
        try {
            $result = Invoke-WiFiSelection -Selection $choice -Days $Days -OpenReport
            Show-WiFiResult -Selection $choice -InputObject $result
        }
        catch {
            Write-Host ('Selection {0} failed: {1}' -f $choice, $_.Exception.Message) -ForegroundColor Red
        }
        $null = Read-Host -Prompt 'Press Enter to continue'
    }
}
until ($choice -eq 'q')
