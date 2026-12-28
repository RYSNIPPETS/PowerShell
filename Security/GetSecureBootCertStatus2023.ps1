<#
.SYNOPSIS
    Reports whether Windows computers have the 2023 Secure Boot certificates.
.DESCRIPTION
    The 2011 Microsoft Secure Boot certificates expired between June and October 2026. Computers without the
    2023 replacements still start, but cannot receive new protections for the early boot process. Windows
    Server does not receive the replacements automatically.

    Status is one of:
      Updated         The certificates and the 2023-signed boot manager are deployed.
      InProgress      Deployment has started. A restart may be needed.
      ActionRequired  Deployment has not started.
      Error           Windows recorded a deployment error. See ErrorCode and LastEventId.
      SecureBootOff   Secure Boot is disabled or unsupported.
      Unknown         The computer could not be queried. See Error.

    LastEventId is the newest related System log event: 1808 updated, 1801 not yet applied, 1800 restart
    required, 1803 no matching KEK update (check for OEM firmware), 1795 firmware error.

    FirmwareDb2023 and FirmwareKek2023 read the firmware directly. They require elevation and stay empty when
    the firmware cannot be read. This script changes nothing.
.EXAMPLE
    ./GetSecureBootCertStatus2023.ps1
.EXAMPLE
    ./GetSecureBootCertStatus2023.ps1 -ComputerName (Get-Content ./servers.txt) | Where-Object Status -NE 'Updated'
.LINK
    https://support.microsoft.com/help/5062710
#>

[CmdletBinding()]
param(
    [Parameter(ValueFromPipeline, ValueFromPipelineByPropertyName)]
    [Alias('Name')]
    [string[]]$ComputerName = 'localhost',

    [pscredential]$Credential
)

begin {
    if (-not $IsWindows) { throw 'This script requires Windows.' }

    # Remote computers run this block in Windows PowerShell 5.1.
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
}

process {
    foreach ($computer in $ComputerName) {
        $isLocal = $computer -in '.', 'localhost', $env:COMPUTERNAME
        $failure = $null
        try {
            $check = if ($isLocal) { & $checkScript }
            else {
                $parameters = @{ ComputerName = $computer; ScriptBlock = $checkScript; ErrorAction = 'Stop' }
                if ($Credential) { $parameters.Credential = $Credential }
                Invoke-Command @parameters
            }
        }
        catch {
            $check = [pscustomobject]@{ Status = 'Unknown' }
            $failure = $_.Exception.Message
        }

        [pscustomobject]@{
            ComputerName    = if ($isLocal) { $env:COMPUTERNAME } else { $computer }
            Status          = $check.Status
            ErrorCode       = $check.ErrorCode
            FirmwareDb2023  = $check.FirmwareDb2023
            FirmwareKek2023 = $check.FirmwareKek2023
            LastEventId     = $check.LastEventId
            LastEventTime   = $check.LastEventTime
            Error           = $failure
        }
    }
}
