<#
.SYNOPSIS
    Retrieves service status information.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory, ValueFromPipeline, ValueFromPipelineByPropertyName)]
    [Alias('ServiceName')]
    [string[]]$Name,

    [string]$ComputerName
)

process {
    # Get-Service has no ComputerName parameter in PowerShell 7, so remote queries use PowerShell remoting.
    $services = if ($ComputerName -and $ComputerName -notin '.', 'localhost', $env:COMPUTERNAME) {
        Invoke-Command -ComputerName $ComputerName -ScriptBlock { Get-Service -Name $using:Name }
    }
    else { Get-Service -Name $Name }
    $services | Select-Object Name, DisplayName, Status, StartType,
    @{ Name = 'MachineName'; Expression = { if ($_.PSComputerName) { $_.PSComputerName } else { [Environment]::MachineName } } }
}
