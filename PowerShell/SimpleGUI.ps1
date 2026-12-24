<#
.SYNOPSIS
    Demonstrates a small, reusable console menu.
#>

[CmdletBinding()]
param(
    [ValidateSet('1', '2', '3', '4', '5', 'Q')]
    [string]$Selection,

    [switch]$Interactive
)

$menuItems = [ordered]@{
    '1' = 'Function One'
    '2' = 'Function Two'
    '3' = 'Function Three'
    '4' = 'Function Four'
    '5' = 'Function Five'
}

if (-not $Selection -and -not $Interactive) { $menuItems.GetEnumerator(); return }
$choice = $Selection
if (-not $choice) {
    Write-Host 'Console Menu' -ForegroundColor Cyan
    foreach ($entry in $menuItems.GetEnumerator()) {
        Write-Host "$($entry.Key): Execute $($entry.Value)"
    }
    Write-Host 'Q: Quit'
    $choice = (Read-Host 'Select an option').ToUpperInvariant()
}

if ($choice -eq 'Q') {
    [pscustomobject]@{ Selection = $choice; Action = 'Quit'; Executed = $false }
}
elseif ($menuItems.Contains($choice)) {
    [pscustomobject]@{ Selection = $choice; Action = $menuItems[$choice]; Executed = $true }
}
else {
    throw "Invalid menu selection '$choice'."
}
