<#
.SYNOPSIS
    Finds passwords, keys and tokens in a folder and, optionally, its Git history.
.DESCRIPTION
    Searches text files for known credential formats and for values assigned to names such as password or secret.
    Matches are masked in the output. A High finding has the format of a real credential. A Medium finding is a
    named value that needs a closer look.

    -IncludeHistory also searches lines added by any commit on any branch, including secrets that were later
    deleted. It requires git and reports the first commit that added each value. Merge commits are not searched.

    Replace any real secret at its source. Removing it from the files does not make it safe again. This script
    changes nothing and sends nothing over the network.
.EXAMPLE
    ./FindSecrets.ps1 -Path ./my-project
.EXAMPLE
    ./FindSecrets.ps1 -Path ./my-project -IncludeHistory | Where-Object Severity -EQ 'High'
#>

[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string]$Path = '.',

    [switch]$IncludeHistory,

    [string[]]$ExcludeDirectory = @('.git', 'node_modules', 'bin', 'obj', '.venv', 'vendor', 'dist'),

    [ValidateRange(1, 1024)]
    [int]$MaxFileSizeMB = 5
)

$root = (Resolve-Path -LiteralPath $Path -ErrorAction Stop).ProviderPath

# The named group "value" is the part to mask. Without it, the whole match is masked.
$definitions = @(
    , @('AWS access key', 'High', '\b(?:AKIA|ASIA)[0-9A-Z]{16}\b')
    , @('GitHub token', 'High', '\b(?:gh[pousr]_[A-Za-z0-9]{36,255}|github_pat_[A-Za-z0-9_]{82})\b')
    , @('GitLab token', 'High', '\bglpat-[A-Za-z0-9_-]{20,}')
    , @('Slack token', 'High', '\bxox[abeoprs]-[A-Za-z0-9-]{10,}')
    , @('Slack webhook', 'High', 'hooks\.slack\.com/services/(?<value>T[A-Za-z0-9]+/B[A-Za-z0-9]+/[A-Za-z0-9]+)')
    , @('Google API key', 'High', '\bAIza[0-9A-Za-z_-]{35}')
    , @('Stripe key', 'High', '\b[rs]k_live_[0-9A-Za-z]{16,}')
    , @('npm token', 'High', '\bnpm_[A-Za-z0-9]{36}\b')
    , @('Anthropic API key', 'High', '\bsk-ant-[A-Za-z0-9_-]{20,}')
    , @('OpenAI API key', 'High', '\bsk-[A-Za-z0-9_-]*T3BlbkFJ[A-Za-z0-9_-]{10,}')
    , @('Entra client secret', 'High', '(?<![A-Za-z0-9_~.-])[A-Za-z0-9_~.-]{3}\dQ~[A-Za-z0-9_~.-]{31,34}(?![A-Za-z0-9_~.-])')
    , @('Azure storage key', 'High', 'AccountKey=(?<value>[A-Za-z0-9+/]{86}==)')
    , @('Azure SAS signature', 'High', '[?&]sig=(?<value>[A-Za-z0-9%+/]{43,}(?:%3D|=))')
    , @('Private key', 'High', '-----BEGIN (?:RSA |EC |DSA |OPENSSH |ENCRYPTED |PGP )?PRIVATE KEY')
    , @('JSON web token', 'Medium', '\beyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}')
    , @('Password in URL', 'Medium', '\b[A-Za-z][A-Za-z0-9+.-]*://[^\s:/@''"]+:(?<value>[^\s:/@''"]{3,})@')
    , @('Connection string password', 'Medium', ';\s*(?:Password|Pwd)\s*=\s*(?<value>[^;''"\s]{4,})')
    , @('Assigned secret', 'Medium', '(?:password|passwd|pwd|secret|api[_-]?key|access[_-]?key|(?:access|auth|bearer)[_-]?token)["'']?\s*(?:=>|[:=])\s*["''](?<value>[^"''\s]{8,})["'']')
    , @('Environment file secret', 'Medium', '^\s*(?:export\s+)?[A-Z0-9_]*(?:PASSWORD|SECRET|TOKEN|API_?KEY)[A-Z0-9_]*=(?<value>[^\s''"]{8,})\s*$')
)
$options = [Text.RegularExpressions.RegexOptions]'Compiled, CultureInvariant'
$ignoreCase = 'Connection string password', 'Assigned secret'
$rules = foreach ($definition in $definitions) {
    $ruleOptions = if ($definition[0] -in $ignoreCase) { $options -bor [Text.RegularExpressions.RegexOptions]::IgnoreCase } else { $options }
    [pscustomobject]@{ Name = $definition[0]; Severity = $definition[1]; Regex = [regex]::new($definition[2], $ruleOptions) }
}
$placeholder = [regex]::new('^[$%{<(\[]|example|sample|changeme|change_me|placeholder|your[_-]|dummy|redacted|\*{3}|x{4}|\.{3}|^(.)\1+$', 'IgnoreCase, Compiled')

function Find-Secret {
    param([string]$Text)
    if ($Text.Length -gt 20000) { $Text = $Text.Substring(0, 20000) }
    $claimed = [Collections.Generic.List[string]]::new()
    foreach ($rule in $rules) {
        foreach ($match in $rule.Regex.Matches($Text)) {
            $value = if ($match.Groups['value'].Success) { $match.Groups['value'].Value } else { $match.Value }
            if ($rule.Severity -eq 'Medium') {
                if ($placeholder.IsMatch($value)) { continue }
                # A specific format was already reported for this value.
                if ($claimed.Where({ $value.Contains($_) -or $_.Contains($value) }, 'First').Count) { continue }
            }
            $claimed.Add($value)
            $masked = if ($rule.Name -eq 'Private key') { $value } else { '{0}*** ({1} characters)' -f $value.Substring(0, [Math]::Min(4, [Math]::Floor($value.Length / 4))), $value.Length }
            [pscustomobject]@{ Rule = $rule.Name; Severity = $rule.Severity; Value = $value; Masked = $masked }
        }
    }
}

function Get-CandidateFile {
    param([string]$Directory, [string[]]$Exclude, [long]$MaximumLength)
    $pending = [Collections.Generic.Stack[string]]::new()
    $pending.Push($Directory)
    while ($pending.Count) {
        $current = $pending.Pop()
        try { $entries = [IO.DirectoryInfo]::new($current).GetFileSystemInfos() }
        catch { Write-Warning "Skipped ${current}: $($_.Exception.Message)"; continue }
        foreach ($entry in $entries) {
            if ($entry.LinkTarget) { continue }
            if ($entry -is [IO.DirectoryInfo]) {
                if ($entry.Name -notin $Exclude) { $pending.Push($entry.FullName) }
            }
            elseif ($entry.Length -gt 0 -and $entry.Length -le $MaximumLength) { $entry }
        }
    }
}

function Test-BinaryFile {
    param([string]$File)
    $stream = [IO.File]::OpenRead($File)
    try {
        $buffer = [byte[]]::new(8000)
        $count = $stream.Read($buffer, 0, $buffer.Length)
        # UTF-16 text contains null bytes but starts with a byte order mark.
        if ($count -ge 2 -and (($buffer[0] -eq 0xFF -and $buffer[1] -eq 0xFE) -or ($buffer[0] -eq 0xFE -and $buffer[1] -eq 0xFF))) { return $false }
        $count -gt 0 -and [Array]::IndexOf($buffer, [byte]0, 0, $count) -ge 0
    }
    finally { $stream.Dispose() }
}

if (Test-Path -LiteralPath $root -PathType Leaf) {
    $files = @(Get-Item -LiteralPath $root -Force)
    $root = Split-Path $root
}
else { $files = Get-CandidateFile -Directory $root -Exclude $ExcludeDirectory -MaximumLength ($MaxFileSizeMB * 1MB) }

foreach ($file in $files) {
    try {
        if (Test-BinaryFile -File $file.FullName) { continue }
        $lineNumber = 0
        foreach ($line in [IO.File]::ReadLines($file.FullName)) {
            $lineNumber++
            foreach ($hit in Find-Secret -Text $line) {
                [pscustomobject]@{
                    Rule     = $hit.Rule
                    Severity = $hit.Severity
                    File     = [IO.Path]::GetRelativePath($root, $file.FullName)
                    Line     = $lineNumber
                    Match    = $hit.Masked
                    Commit   = $null
                    Date     = $null
                }
            }
        }
    }
    catch { Write-Warning "Skipped $($file.FullName): $($_.Exception.Message)" }
}

if (-not $IncludeHistory) { return }
if (-not (Get-Command git -CommandType Application -ErrorAction SilentlyContinue)) { throw 'Git is required for -IncludeHistory.' }
$null = & git -C $root rev-parse --git-dir 2>&1
if ($LASTEXITCODE) { throw "'$root' is not in a Git repository." }

$seen = [Collections.Generic.HashSet[string]]::new()
$commit = $date = $currentFile = $null
$removed = $added = $lineNumber = 0
$arguments = '-C', $root, '--no-pager', 'log', '--all', '--reverse', '-p', '--unified=0', '--no-color', '--no-ext-diff', '--no-textconv', '--no-show-signature', '--no-renames', '--src-prefix=a/', '--dst-prefix=b/', '--format=commit %H %cI', '--', '.'
& git @arguments | ForEach-Object {
    $line = $_
    # Hunk sizes separate file content from headers, because content can look like a header.
    if ($removed -gt 0 -and $line.StartsWith('-')) { $removed--; return }
    if ($added -gt 0 -and $line.StartsWith('+')) {
        foreach ($hit in Find-Secret -Text $line.Substring(1)) {
            if ($seen.Add("$($hit.Rule)|$currentFile|$($hit.Value)")) {
                [pscustomobject]@{
                    Rule     = $hit.Rule
                    Severity = $hit.Severity
                    File     = $currentFile
                    Line     = $lineNumber
                    Match    = $hit.Masked
                    Commit   = $commit
                    Date     = $date
                }
            }
        }
        $added--
        $lineNumber++
        return
    }
    if ($line -cmatch '^@@ -\d+(?:,(\d+))? \+(\d+)(?:,(\d+))? @@') {
        $removed = if ($Matches.ContainsKey(1)) { [int]$Matches[1] } else { 1 }
        $added = if ($Matches.ContainsKey(3)) { [int]$Matches[3] } else { 1 }
        $lineNumber = [int]$Matches[2]
    }
    elseif ($line -cmatch '^\+\+\+ "?b/(.+?)"?\t?$') { $currentFile = $Matches[1] }
    elseif ($line -cmatch '^commit ([0-9a-f]{40,64}) (\S+)$') {
        $commit = $Matches[1]
        $date = [datetimeoffset]::Parse($Matches[2], [cultureinfo]::InvariantCulture)
    }
}
if ($LASTEXITCODE) { Write-Error "git log failed with exit code $LASTEXITCODE. History results are incomplete." }
