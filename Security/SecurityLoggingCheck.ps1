<#
.SYNOPSIS
    Checks whether Windows records enough to investigate a break-in.
.DESCRIPTION
    Checks PowerShell logging, the audit policy, command lines in process events, and the size and reach of the
    main event logs. Status is Pass, Fail, Info or Unknown.

    The recommended audit settings are a practical minimum based on Microsoft's security baselines, not a full
    baseline. DaysCovered shows how far back each log goes, which matters more than its size.

    Reading the audit policy requires elevation. It uses a temporary file, which is deleted, because that is the
    only output of auditpol that is the same in every display language. This script changes no settings.
.EXAMPLE
    ./SecurityLoggingCheck.ps1 | Where-Object Status -NE 'Pass'
.EXAMPLE
    ./SecurityLoggingCheck.ps1 -ComputerName server01, server02 | Export-Csv ./logging.csv
.LINK
    https://learn.microsoft.com/windows-server/identity/ad-ds/plan/security-best-practices/audit-policy-recommendations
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
}

process {
    foreach ($computer in $ComputerName) {
        $isLocal = $computer -in '.', 'localhost', $env:COMPUTERNAME
        $label = if ($isLocal) { $env:COMPUTERNAME } else { $computer }
        try {
            $results = if ($isLocal) { & $checkScript }
            else {
                $parameters = @{ ComputerName = $computer; ScriptBlock = $checkScript; ErrorAction = 'Stop' }
                if ($Credential) { $parameters.Credential = $Credential }
                Invoke-Command @parameters
            }
            $results | Select-Object @{ Name = 'ComputerName'; Expression = { $label } }, Area, Check, Status, Current, Recommended
        }
        catch { Write-Error "$label could not be checked: $($_.Exception.Message)" }
    }
}
