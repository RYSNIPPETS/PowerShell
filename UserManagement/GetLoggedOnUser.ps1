<#
.SYNOPSIS
    Retrieves the console and Remote Desktop user sessions from a Windows computer.
.DESCRIPTION
    Runs quser on the computer. A remote computer needs PowerShell remoting.
#>

[CmdletBinding()]
param(
    [string]$ComputerName = $env:COMPUTERNAME,

    [pscredential]$Credential
)

$queryScript = {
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

if ($ComputerName -in '.', 'localhost', $env:COMPUTERNAME) {
    & $queryScript
}
else {
    $parameters = @{ ComputerName = $ComputerName; ScriptBlock = $queryScript; ErrorAction = 'Stop' }
    if ($Credential) { $parameters.Credential = $Credential }
    Invoke-Command @parameters | Select-Object UserName, SessionName, SessionId, State, IdleTime, LogonTime
}
