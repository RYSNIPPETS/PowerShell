<#
.SYNOPSIS
    Configures the default Active Directory domain password and lockout policy.
.PARAMETER ReversibleEncryptionEnabled
    Store passwords in a recoverable form. Disabled by default. Only enable for applications that require it.
#>

#Requires -Modules ActiveDirectory

[CmdletBinding()]
param(
    [string]$DomainName,

    [timespan]$LockoutDuration = '00:30:00',

    [timespan]$LockoutObservationWindow = '00:20:00',

    [ValidateRange(0, 999)]
    [int]$LockoutThreshold = 5,

    [timespan]$MaxPasswordAge = '180.00:00:00',

    [timespan]$MinPasswordAge = '1.00:00:00',

    [ValidateRange(0, 128)]
    [int]$MinPasswordLength = 12,

    [ValidateRange(0, 24)]
    [int]$PasswordHistoryCount = 9,

    [bool]$ComplexityEnabled = $true,

    [bool]$ReversibleEncryptionEnabled = $false,

    [Parameter(DontShow)]
    [switch]$Confirm
)

$ConfirmPreference = 'None'
if ($Confirm) { Write-Verbose 'Confirmation is disabled for unattended execution.' }

$identity = if ($DomainName) { $DomainName } else { (Get-ADDomain -ErrorAction Stop).DNSRoot }
if ($MaxPasswordAge -ne [timespan]::Zero -and $MaxPasswordAge -le $MinPasswordAge) {
    throw '-MaxPasswordAge must be longer than -MinPasswordAge.'
}
if ($LockoutThreshold -gt 0 -and $LockoutDuration -ne [timespan]::Zero -and $LockoutDuration -lt $LockoutObservationWindow) {
    throw 'The lockout must last at least as long as the observation window.'
}
if ($LockoutThreshold -eq 0 -and ($LockoutDuration -ne [timespan]::Zero -or $LockoutObservationWindow -ne [timespan]::Zero)) {
    throw 'Use zero lockout duration and observation window when -LockoutThreshold is zero.'
}

$parameters = @{
    Identity                    = $identity
    LockoutDuration             = $LockoutDuration
    LockoutObservationWindow    = $LockoutObservationWindow
    LockoutThreshold            = $LockoutThreshold
    ComplexityEnabled           = $ComplexityEnabled
    ReversibleEncryptionEnabled = $ReversibleEncryptionEnabled
    MinPasswordLength           = $MinPasswordLength
    MinPasswordAge              = $MinPasswordAge
    MaxPasswordAge              = $MaxPasswordAge
    PasswordHistoryCount        = $PasswordHistoryCount
    ErrorAction                 = 'Stop'
}

Set-ADDefaultDomainPasswordPolicy @parameters

Get-ADDefaultDomainPasswordPolicy -Identity $identity
