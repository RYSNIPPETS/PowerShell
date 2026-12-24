<#
.SYNOPSIS
    Renames files in a directory to a sequential pattern.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [ValidateScript({ Test-Path -LiteralPath $_ -PathType Container })]
    [string]$Directory,

    [Parameter(Mandatory)]
    [ValidateNotNullOrEmpty()]
    [string]$Prefix,

    [ValidateRange(0, [int]::MaxValue)]
    [int]$StartNumber = 1,

    [ValidateRange(1, 12)]
    [int]$Padding = 4,

    [string]$Filter = '*',

    [Parameter(DontShow)]
    [switch]$Confirm
)

$ConfirmPreference = 'None'
if ($Confirm) { Write-Verbose 'Confirmation is disabled for unattended execution.' }

$files = @(Get-ChildItem -LiteralPath $Directory -Filter $Filter -File | Sort-Object Name)
$renames = for ($index = 0; $index -lt $files.Count; $index++) {
    $newName = '{0}_{1}{2}' -f $Prefix, ($StartNumber + $index).ToString("D$Padding"), $files[$index].Extension
    [pscustomobject]@{ Source = $files[$index]; NewName = $newName; Target = Join-Path $Directory $newName }
}

$sourceNames = @($files.Name)
foreach ($rename in $renames) {
    if ((Test-Path -LiteralPath $rename.Target) -and $rename.NewName -notin $sourceNames) {
        throw "Target file already exists: '$($rename.Target)'."
    }
}

$pending = @($renames | Where-Object { $_.Source.Name -ne $_.NewName })
$newNames = @($pending.NewName)
# A file whose current name is needed by another file moves to a temporary name first.
$sources = foreach ($rename in $pending) {
    if ($rename.Source.Name -in $newNames) {
        (Rename-Item -LiteralPath $rename.Source.FullName -NewName "$([guid]::NewGuid()).tmp" -PassThru -ErrorAction Stop).FullName
    }
    else { $rename.Source.FullName }
}
$sources = @($sources)
for ($index = 0; $index -lt $pending.Count; $index++) {
    Rename-Item -LiteralPath $sources[$index] -NewName $pending[$index].NewName -ErrorAction Stop
}

$renames | Select-Object @{ Name = 'OldName'; Expression = { $_.Source.Name } }, NewName, Target
