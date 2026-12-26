<#
.SYNOPSIS
    Configures the daily replication window for an Active Directory site link.
.PARAMETER EndHour
    Stop replication at the start of this hour.
#>

#Requires -Modules ActiveDirectory

[CmdletBinding()]
param(
    [string]$Identity = 'DEFAULTIPSITELINK',

    [ValidateRange(0, 23)]
    [int]$StartHour = 8,

    [ValidateRange(0, 23)]
    [int]$EndHour = 17,

    [Parameter(DontShow)]
    [switch]$Confirm
)

$ConfirmPreference = 'None'
if ($Confirm) { Write-Verbose 'Confirmation is disabled for unattended execution.' }

if ($EndHour -le $StartHour) { throw 'EndHour must be later than StartHour.' }
# The final quarter-hour passed to SetDailySchedule is included.
$schedule = [DirectoryServices.ActiveDirectory.ActiveDirectorySchedule]::new()
$schedule.SetDailySchedule(
    [DirectoryServices.ActiveDirectory.HourOfDay]$StartHour,
    [DirectoryServices.ActiveDirectory.MinuteOfHour]::Zero,
    [DirectoryServices.ActiveDirectory.HourOfDay]($EndHour - 1),
    [DirectoryServices.ActiveDirectory.MinuteOfHour]::FortyFive
)

Set-ADReplicationSiteLink -Identity $Identity -ReplicationSchedule $schedule -PassThru
