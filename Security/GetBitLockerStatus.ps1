<#
.SYNOPSIS
    Reports BitLocker protection on each drive and whether a recovery key was backed up.
.DESCRIPTION
    Status is one of:
      Protected     The drive is encrypted and protection is on.
      Suspended     The drive is encrypted, but protection is off, so the key is readable from the disk.
      InProgress    Encryption or decryption has not finished.
      NotEncrypted  The drive is not encrypted.
      Locked        The drive has not been unlocked, so its state cannot be read.
      Unknown       The computer could not be checked. See Error.

    RecoveryKeyId identifies each recovery password. The passwords themselves are never shown.
    EntraBackup is the last time Windows logged a successful backup of this drive's key to Microsoft Entra ID. It
    is empty if that event is no longer in the log. -CheckADBackup looks for every recovery key ID in Active
    Directory. That needs the ActiveDirectory module and an account that can see BitLocker recovery objects.

    Requires elevation. Remote computers are queried through PowerShell remoting. This script changes nothing.
.EXAMPLE
    ./GetBitLockerStatus.ps1
.EXAMPLE
    ./GetBitLockerStatus.ps1 -ComputerName laptop01, laptop02 -CheckADBackup | Where-Object { $_.Status -ne 'Protected' -or -not $_.ADBackup }
.LINK
    https://learn.microsoft.com/windows/security/operating-system-security/data-protection/bitlocker/recovery-overview
#>

[CmdletBinding()]
param(
    [Parameter(ValueFromPipeline, ValueFromPipelineByPropertyName)]
    [Alias('Name')]
    [string[]]$ComputerName = 'localhost',

    [pscredential]$Credential,

    [switch]$CheckADBackup
)

begin {
    if (-not $IsWindows) { throw 'This script requires Windows.' }
    if ($CheckADBackup) { Import-Module -Name ActiveDirectory -ErrorAction Stop }

    # Remote computers run this block in Windows PowerShell 5.1.
    $checkScript = {
        if (-not (Get-Command -Name Get-BitLockerVolume -ErrorAction SilentlyContinue)) { throw 'The BitLocker feature is not installed.' }

        # Event 845 records a successful backup to Microsoft Entra ID.
        $backups = @(Get-WinEvent -FilterHashtable @{ LogName = 'Microsoft-Windows-BitLocker/BitLocker Management'; Id = 845 } -ErrorAction SilentlyContinue)
        foreach ($volume in Get-BitLockerVolume -ErrorAction Stop) {
            $mountPoint = [string]$volume.MountPoint
            $backup = $backups | Where-Object { @($_.Properties | ForEach-Object { ([string]$_.Value).TrimEnd('\') }) -contains $mountPoint.TrimEnd('\') } | Select-Object -First 1
            $state = [string]$volume.VolumeStatus
            $status = if ([string]$volume.LockStatus -eq 'Locked') { 'Locked' }
            elseif ($state -eq 'FullyDecrypted') { 'NotEncrypted' }
            elseif ($state -notlike 'FullyEncrypted*') { 'InProgress' }
            elseif ([string]$volume.ProtectionStatus -eq 'On') { 'Protected' }
            else { 'Suspended' }

            [pscustomobject]@{
                MountPoint       = $mountPoint
                VolumeType       = [string]$volume.VolumeType
                Status           = $status
                EncryptedPercent = $volume.EncryptionPercentage
                Method           = [string]$volume.EncryptionMethod
                Protectors       = @($volume.KeyProtector | ForEach-Object { [string]$_.KeyProtectorType })
                RecoveryKeyId    = @($volume.KeyProtector | Where-Object { [string]$_.KeyProtectorType -eq 'RecoveryPassword' } | ForEach-Object { [string]$_.KeyProtectorId })
                EntraBackup      = $backup.TimeCreated
                DNSHostName      = $env:COMPUTERNAME
            }
        }
    }
}

process {
    foreach ($computer in $ComputerName) {
        $isLocal = $computer -in '.', 'localhost', $env:COMPUTERNAME
        $label = if ($isLocal) { $env:COMPUTERNAME } else { $computer }
        $columns = 'MountPoint', 'VolumeType', 'Status', 'EncryptedPercent', 'Method', 'Protectors', 'RecoveryKeyId', 'EntraBackup'
        try {
            $volumes = @(if ($isLocal) { & $checkScript }
                else {
                    $parameters = @{ ComputerName = $computer; ScriptBlock = $checkScript; ErrorAction = 'Stop' }
                    if ($Credential) { $parameters.Credential = $Credential }
                    Invoke-Command @parameters
                })

            $stored = $null
            $lookupError = $null
            if ($CheckADBackup -and $volumes.Count) {
                try {
                    $directory = @{ ErrorAction = 'Stop' }
                    if ($Credential) { $directory.Credential = $Credential }
                    $account = Get-ADComputer @directory -Identity $volumes[0].DNSHostName
                    # The object name ends with the recovery key ID, so the password is never requested.
                    $stored = @(Get-ADObject @directory -SearchBase $account.DistinguishedName -LDAPFilter '(objectClass=msFVE-RecoveryInformation)').Name -join ' '
                }
                catch { $lookupError = "Active Directory: $($_.Exception.Message)" }
            }

            foreach ($volume in $volumes) {
                $isStored = if ($null -ne $stored -and $volume.RecoveryKeyId.Count) {
                    @($volume.RecoveryKeyId | Where-Object { -not $stored.Contains($_, [StringComparison]::OrdinalIgnoreCase) }).Count -eq 0
                }
                $volume | Select-Object (@(@{ Name = 'ComputerName'; Expression = { $label } }) + $columns + @(
                        @{ Name = 'ADBackup'; Expression = { $isStored } }
                        @{ Name = 'Error'; Expression = { $lookupError } }))
            }
        }
        catch {
            [pscustomobject]@{ ComputerName = $label; Status = 'Unknown'; Error = $_.Exception.Message } |
                Select-Object (@('ComputerName') + $columns + 'ADBackup', 'Error')
        }
    }
}
