<#
.SYNOPSIS
    Finds where service accounts are used in services, scheduled tasks and IIS.
.DESCRIPTION
    Run this before you change a password, disable an account or move to managed service accounts. It checks
    Windows services, scheduled tasks, and the application pools and virtual directories in the IIS configuration.

    Without -Account, every use of a domain or local account is listed. Built-in accounts such as LocalSystem and
    Network Service are left out. Passwords are never shown.

    Accounts used inside application settings, scripts or stored credentials cannot be found this way. Requires
    elevation. Remote computers are queried through PowerShell remoting. This script changes nothing.
.PARAMETER Account
    Accounts to find, such as CONTOSO\svc-sql, svc-sql@contoso.com or CONTOSO\gmsa01$.
.EXAMPLE
    ./GetServiceAccountUsage.ps1 -ComputerName server01, server02
.EXAMPLE
    ./GetServiceAccountUsage.ps1 -ComputerName (Get-ADComputer -Filter "OperatingSystem -like '*Server*'").Name -Account 'CONTOSO\svc-sql'
#>

[CmdletBinding()]
param(
    [Parameter(ValueFromPipeline, ValueFromPipelineByPropertyName)]
    [Alias('Name')]
    [string[]]$ComputerName = 'localhost',

    [string[]]$Account = @(),

    [pscredential]$Credential
)

begin {
    if (-not $IsWindows) { throw 'This script requires Windows.' }

    # Remote computers run this block in Windows PowerShell 5.1.
    $checkScript = {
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

process {
    foreach ($computer in $ComputerName) {
        $isLocal = $computer -in '.', 'localhost', $env:COMPUTERNAME
        $label = if ($isLocal) { $env:COMPUTERNAME } else { $computer }
        try {
            $results = if ($isLocal) { & $checkScript $Account }
            else {
                $parameters = @{ ComputerName = $computer; ScriptBlock = $checkScript; ArgumentList = (, $Account); ErrorAction = 'Stop' }
                if ($Credential) { $parameters.Credential = $Credential }
                Invoke-Command @parameters
            }
            $results | Select-Object @{ Name = 'ComputerName'; Expression = { $label } }, Type, Name, Account, State, Detail
        }
        catch { Write-Error "$label could not be checked: $($_.Exception.Message)" }
    }
}
