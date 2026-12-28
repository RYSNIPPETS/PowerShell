<#
.SYNOPSIS
    Finds Windows services and scheduled tasks that an ordinary user could hijack.
.DESCRIPTION
    Checks every service, and every scheduled task that runs with high privileges. Issues are:
      WritableFile        Ordinary users can replace or change the program.
      WritableFolder      Ordinary users can add files next to the program, or replace it.
      WritableServiceKey  Ordinary users can change the service's registry key.
      WritableService     Ordinary users can change the service configuration.
      UnquotedPath        The path has spaces but no quotes, so Windows may start a different program. Severity is
                          High if ordinary users can create that program, otherwise Low.

    Ordinary users means Everyone, Anonymous, Authenticated Users, Interactive, Users, Guests and Domain Users.
    Rights given to other groups are not reported. Run it elevated, or some permissions cannot be read. Remote
    computers are queried through PowerShell remoting. This script changes nothing.
.EXAMPLE
    ./AuditServiceAndTaskPermissions.ps1
.EXAMPLE
    ./AuditServiceAndTaskPermissions.ps1 -ComputerName server01, server02 | Where-Object Severity -EQ 'High'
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
            $results | Select-Object @{ Name = 'ComputerName'; Expression = { $label } }, Type, Name, RunsAs, Issue, Severity, Identity, Path, Command
        }
        catch { Write-Error "$label could not be checked: $($_.Exception.Message)" }
    }
}
