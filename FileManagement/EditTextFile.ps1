<#
.SYNOPSIS
    Replaces matching text in a text file.
.DESCRIPTION
    Keeps a byte-for-byte backup of the original. Asks before converting non-UTF-8 text to UTF-8.
.PARAMETER SourceEncoding
    Encoding of a file without a byte order mark. Auto tries UTF-8 then proposes Windows-1252.
.PARAMETER ConvertToUtf8
    Approve conversion of a non-UTF-8 file without an interactive question.
#>

#Requires -Version 7.4

[CmdletBinding()]
param(
    [Parameter(Mandatory)]
    [string]$Path,

    [Parameter(Mandatory)]
    [string]$Pattern,

    [Parameter(Mandatory)]
    [AllowEmptyString()]
    [string]$Replacement,

    [switch]$SimpleMatch,

    [string]$SourceEncoding = 'Auto',

    [switch]$ConvertToUtf8,

    [Parameter(DontShow)]
    [switch]$Confirm
)

$ConfirmPreference = 'None'
if ($Confirm) { Write-Verbose 'Confirmation is disabled for unattended execution.' }

function Read-EditableText {
    # Never substitute replacement characters for undecodable bytes.
    param([string]$Path, [string]$SourceEncoding = 'Auto')

    $file = Get-Item -LiteralPath $Path -ErrorAction Stop
    if ($file -isnot [IO.FileInfo]) { throw "Expected a text file at $Path." }
    $bytes = [IO.File]::ReadAllBytes($file.FullName)
    $prefix = [Convert]::ToHexString($bytes, 0, [math]::Min(4, $bytes.Length))
    $offset = 0
    $assumed = $false
    $encoding = if ($prefix.StartsWith('FFFE0000')) { $offset = 4; [Text.UTF32Encoding]::new($false, $true, $true) }
    elseif ($prefix.StartsWith('0000FEFF')) { $offset = 4; [Text.UTF32Encoding]::new($true, $true, $true) }
    elseif ($prefix.StartsWith('FEFF')) { $offset = 2; [Text.UnicodeEncoding]::new($true, $true, $true) }
    elseif ($prefix.StartsWith('FFFE')) { $offset = 2; [Text.UnicodeEncoding]::new($false, $true, $true) }
    elseif ($prefix.StartsWith('EFBBBF')) { $offset = 3; [Text.UTF8Encoding]::new($true, $true) }
    elseif ($SourceEncoding -ne 'Auto') {
        [Text.Encoding]::GetEncoding($SourceEncoding, [Text.EncoderFallback]::ExceptionFallback, [Text.DecoderFallback]::ExceptionFallback)
    }
    else { [Text.UTF8Encoding]::new($false, $true) }

    try { $content = $encoding.GetString($bytes, $offset, $bytes.Length - $offset) }
    catch [Text.DecoderFallbackException] {
        if ($offset -or $SourceEncoding -ne 'Auto') { throw "Invalid $($encoding.WebName) data. The file was left unchanged." }
        $assumed = $true
        $encoding = [Text.Encoding]::GetEncoding(1252, [Text.EncoderFallback]::ExceptionFallback, [Text.DecoderFallback]::ExceptionFallback)
        $content = $encoding.GetString($bytes)
    }
    if ($content.Contains([char]0)) { throw 'Unexpected NUL character. Check the source encoding and use a text file.' }
    $conversion = $encoding.CodePage -ne 65001
    $message = if ($conversion) {
        $label = if ($assumed) { 'assumed windows-1252 (cancel and specify SourceEncoding if incorrect)' } else { $encoding.WebName }
        "Replace the text and convert $($file.FullName) from $label to UTF-8?"
    }
    [pscustomobject]@{
        Path        = $file.FullName
        Text        = $content
        Encoding    = $encoding.WebName
        Convert     = $conversion
        OutputCodec = if ($conversion) { [Text.UTF8Encoding]::new($false, $true) } else { $encoding }
        Message     = $message
        Hash        = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
    }
}

$file = Read-EditableText -Path $Path -SourceEncoding $SourceEncoding
$updated = if ($SimpleMatch) { $file.Text.Replace($Pattern, $Replacement) }
else { $file.Text -replace $Pattern, $Replacement }
if ($updated.Equals($file.Text)) {
    Write-Verbose 'No text changed.'
    return
}
if ($file.Convert -and -not $ConvertToUtf8) {
    if ((Read-Host "$($file.Message) y/n [n]") -notin 'yes', 'y') { return }
}

$backup = '{0}.{1:yyyyMMdd-HHmmss-fff}.bak' -f $file.Path, (Get-Date)
[IO.File]::Copy($file.Path, $backup, $false)
if ((Get-FileHash -LiteralPath $backup -Algorithm SHA256 -ErrorAction Stop).Hash -ne $file.Hash) {
    throw "The file changed during editing. No changes were written. Backup: $backup"
}
[IO.File]::WriteAllText($file.Path, $updated, $file.OutputCodec)
Write-Verbose "Original saved to $backup"
