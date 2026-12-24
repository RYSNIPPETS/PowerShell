<#
.SYNOPSIS
    Reports whether Windows computers are waiting for a reboot, and why.
.DESCRIPTION
    Checks Component Based Servicing, Windows Update, pending computer renames and domain joins, and the
    Configuration Manager client when it is installed. Remote computers are queried through PowerShell remoting.

    Pending file renames are always counted, but they do not set RebootPending unless -IncludeFileRename is
    used. Routine application cleanup, such as Microsoft Edge updates, often leaves them behind.
.EXAMPLE
    ./PendingRebootCheck.ps1
.EXAMPLE
    ./PendingRebootCheck.ps1 -ComputerName server01, server02 | Where-Object RebootPending
#>

[CmdletBinding()]
param(
    [Parameter(ValueFromPipeline, ValueFromPipelineByPropertyName)]
    [Alias('Name')]
    [string[]]$ComputerName = 'localhost',

    [pscredential]$Credential,

    [switch]$IncludeFileRename
)

begin {
    if (-not $IsWindows) { throw 'This script requires Windows.' }

    # Remote computers run this block in Windows PowerShell 5.1.
    $checkScript = {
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

process {
    foreach ($computer in $ComputerName) {
        $isLocal = $computer -in '.', 'localhost', $env:COMPUTERNAME
        try {
            $check = if ($isLocal) { & $checkScript $IncludeFileRename.IsPresent }
            else {
                $parameters = @{ ComputerName = $computer; ScriptBlock = $checkScript; ArgumentList = $IncludeFileRename.IsPresent; ErrorAction = 'Stop' }
                if ($Credential) { $parameters.Credential = $Credential }
                Invoke-Command @parameters
            }
        }
        catch {
            # RebootPending stays empty because the state is unknown.
            $check = [pscustomobject]@{ RebootPending = $null; Reason = @(); PendingFileRenames = $null; LastBootTime = $null; Error = $_.Exception.Message }
        }

        [pscustomobject]@{
            ComputerName       = if ($isLocal) { $env:COMPUTERNAME } else { $computer }
            RebootPending      = $check.RebootPending
            Reason             = $check.Reason
            PendingFileRenames = $check.PendingFileRenames
            LastBootTime       = $check.LastBootTime
            Error              = $check.Error
        }
    }
}
