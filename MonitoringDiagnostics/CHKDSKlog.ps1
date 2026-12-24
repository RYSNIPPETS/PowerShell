<#
.SYNOPSIS
    Exports CHKDSK results from the Application log to a text file.
.DESCRIPTION
    Includes scans run at startup (Wininit) and scans run while Windows is running (Chkdsk).
#>

[CmdletBinding()]
param(
    [string]$OutputPath = (Join-Path $PWD 'CHKDSKResults.txt'),

    [ValidateRange(1, [int]::MaxValue)]
    [int]$Newest = 20
)

# Wininit is registered for the System log but writes CHKDSK results to Application, so a hashtable filter rejects it.
$filter = "*[System[(Provider[@Name='Microsoft-Windows-Wininit' or @Name='Wininit'] and EventID=1001) or Provider[@Name='Chkdsk']]]"
try {
    $events = @(Get-WinEvent -LogName Application -FilterXPath $filter -MaxEvents $Newest -ErrorAction Stop)
}
catch {
    if ($_.FullyQualifiedErrorId -notlike 'NoMatchingEventsFound*') { throw }
    Write-Warning 'The Application log has no CHKDSK results.'
    return
}

$events |
    Select-Object TimeCreated, Message |
    Format-List |
    Out-File -LiteralPath $OutputPath -Encoding utf8

$events
