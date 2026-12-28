<#
.SYNOPSIS
    Runs a selected Repadmin diagnostic or synchronization operation.
.DESCRIPTION
    ShowRepl retries in CSV format if Repadmin returns error 234 (more data).
    Only the final attempt writes output.
#>

#Requires -RunAsAdministrator

[CmdletBinding()]
param(
    [ValidateSet('Kcc', 'Queue', 'ReplSummary', 'ShowBackup', 'ShowRepl', 'ShowUtdVec', 'SyncAll')]
    [string]$Operation = 'ReplSummary',

    [string]$DomainController = '*',

    [pscredential]$Credential,

    [Parameter(DontShow)]
    [switch]$Confirm
)

$ConfirmPreference = 'None'
if ($Confirm) { Write-Verbose 'Confirmation is disabled for unattended execution.' }

$arguments = switch ($Operation) {
    'Kcc' { @('/kcc', $DomainController) }
    'Queue' { @('/queue', $DomainController) }
    'ReplSummary' { @('/replsummary', $DomainController) }
    'ShowBackup' { @('/showbackup', $DomainController) }
    'ShowRepl' { @('/showrepl', $DomainController) }
    'ShowUtdVec' { @('/showutdvec', $DomainController, '*', '/latency') }
    'SyncAll' { @('/syncall', $DomainController, '/A', '/e', '/P') }
}

function Invoke-RepadminCommand {
    param([string[]]$Arguments, [ref]$ExitCode, [pscredential]$Credential)

    # Handle native exit codes here, even when the caller treats them as terminating errors.
    $PSNativeCommandUseErrorActionPreference = $false
    if ($Credential) {
        $startInfo = [Diagnostics.ProcessStartInfo]::new()
        $startInfo.FileName = Join-Path $env:SystemRoot 'System32\repadmin.exe'
        $account = $Credential.GetNetworkCredential()
        $startInfo.UserName = $account.UserName
        if ($account.Domain) { $startInfo.Domain = $account.Domain }
        $startInfo.Password = $Credential.Password
        $startInfo.UseShellExecute = $false
        $startInfo.RedirectStandardOutput = $true
        foreach ($argument in $Arguments) { $startInfo.ArgumentList.Add($argument) }
        $process = [Diagnostics.Process]::Start($startInfo)
        try {
            while ($null -ne ($line = $process.StandardOutput.ReadLine())) { $line }
            $process.WaitForExit()
            $ExitCode.Value = $process.ExitCode
        }
        finally { $process.Dispose() }
    }
    else {
        & "$env:SystemRoot\System32\repadmin.exe" @arguments
        $ExitCode.Value = $LASTEXITCODE
    }
}

$exitCode = 0
if ($Operation -eq 'ShowRepl') {
    # Server 2025 can emit partial text before reporting ERROR_MORE_DATA.
    $lines = Invoke-RepadminCommand -Arguments $arguments -ExitCode ([ref]$exitCode) -Credential $Credential
    if ($exitCode -eq 234) {
        Invoke-RepadminCommand -Arguments ($arguments + '/csv') -ExitCode ([ref]$exitCode) -Credential $Credential
    }
    else { $lines }
}
else {
    Invoke-RepadminCommand -Arguments $arguments -ExitCode ([ref]$exitCode) -Credential $Credential
}
if ($exitCode -ne 0) { throw "repadmin.exe failed with exit code $exitCode." }
