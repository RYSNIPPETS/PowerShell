<#
.SYNOPSIS
    Finds risky settings in GitHub Actions workflows.
.DESCRIPTION
    Reads the workflow files in .github/workflows and any action.yml files below the path. Findings are:
      UntrustedCheckout    A privileged trigger checks out code from a pull request.
      ScriptInjection      Text that an outsider controls is inserted into a script.
      PrivilegedTrigger    The workflow runs with repository secrets for events that outsiders can cause.
      BroadPermissions     The workflow token has write access to everything.
      DefaultPermissions   The workflow does not limit its token, so the repository default applies.
      UnpinnedAction       An action is referenced by a tag or branch, which its owner can change.
      RemoteScript         A script is downloaded and run without a check.
      InheritedSecrets     Every secret is passed to a reusable workflow.
      SelfHostedRunner     Pull requests can run on a self-hosted runner.

    The files are read as text, without a YAML parser, so unusual formatting can hide a finding. This script
    changes nothing.
.EXAMPLE
    ./AuditGitHubWorkflows.ps1 -Path ./my-project
.EXAMPLE
    Get-ChildItem ~/GitHub -Directory | ./AuditGitHubWorkflows.ps1 | Where-Object Severity -EQ 'High'
.LINK
    https://docs.github.com/actions/reference/security/secure-use
#>

[CmdletBinding()]
param(
    [Parameter(ValueFromPipeline, ValueFromPipelineByPropertyName)]
    [Alias('FullName')]
    [string[]]$Path = '.'
)

begin {
    $untrusted = '\$\{\{[^}]*(?:github\.head_ref|github\.event\.(?:issue|pull_request|discussion|review|comment|review_comment|workflow_run|pages|commits|head_commit)\b[^}]*\.(?:title|body|message|email|name|ref|label|head_branch|display_title|page_name|default_branch)\b)[^}]*\}\}'

    function New-Finding {
        param([string]$Rule, [string]$Severity, [int]$Line, [string]$Detail)
        [pscustomobject]@{ Rule = $Rule; Severity = $Severity; Line = $Line; Detail = $Detail }
    }

    function Test-WorkflowFile {
        param([string]$File)

        $isAction = [IO.Path]::GetFileNameWithoutExtension($File) -eq 'action'
        $lines = [IO.File]::ReadAllLines($File)

        # Collect the trigger block, top-level permissions and the first line of each job.
        $section = $null
        $triggers = ''
        $triggerLine = 1
        $hasPermissions = $false
        $jobIndent = $propertyIndent = -1
        $jobs = [Collections.Generic.List[object]]::new()
        for ($index = 0; $index -lt $lines.Count; $index++) {
            $line = $lines[$index] -replace '(^|\s)#.*$'
            if (-not $line.Trim()) { continue }
            $indent = $line.Length - $line.TrimStart().Length
            if ($indent -eq 0 -and $line -match '^["'']?([\w-]+)["'']?\s*:\s*(.*)$') {
                $section = $Matches[1]
                if ($section -eq 'on') { $triggers = $Matches[2]; $triggerLine = $index + 1 }
                if ($section -eq 'permissions') { $hasPermissions = $true }
            }
            elseif ($section -eq 'on') { $triggers += "`n$line" }
            elseif ($section -eq 'jobs') {
                if ($jobIndent -lt 0) { $jobIndent = $indent }
                if ($indent -eq $jobIndent -and $line -match '^\s*["'']?([\w-]+)["'']?\s*:') {
                    $jobs.Add([pscustomobject]@{ Name = $Matches[1]; Line = $index + 1; HasPermissions = $false })
                    $propertyIndent = -1
                }
                elseif ($jobs.Count) {
                    if ($propertyIndent -lt 0) { $propertyIndent = $indent }
                    if ($indent -eq $propertyIndent -and $line -match '^\s*permissions\s*:') { $jobs[-1].HasPermissions = $true }
                }
            }
        }

        $privileged = [regex]::Matches($triggers, '\b(?:pull_request_target|workflow_run|issue_comment)\b').Value | Select-Object -Unique
        $fromPullRequest = $triggers -match '\bpull_request(?:_target)?\b'
        if ($privileged) {
            New-Finding PrivilegedTrigger Medium $triggerLine "Runs on $($privileged -join ', ') with access to secrets. Do not run code from the pull request."
        }
        if (-not $isAction -and -not $hasPermissions) {
            $unlimited = @($jobs | Where-Object { -not $_.HasPermissions })
            if ($unlimited.Count) {
                New-Finding DefaultPermissions Medium $unlimited[0].Line "No permissions set for: $($unlimited.Name -join ', ')."
            }
        }

        $scriptIndent = -1
        for ($index = 0; $index -lt $lines.Count; $index++) {
            $raw = $lines[$index]
            $number = $index + 1
            if (-not $raw.Trim()) { continue }
            $indent = $raw.Length - $raw.TrimStart().Length

            $code = $null
            if ($scriptIndent -ge 0 -and $indent -gt $scriptIndent) { $code = $raw }
            else {
                $scriptIndent = -1
                if ($raw -match '^(\s*(?:-\s+)?)(?:run|script)\s*:\s*(.*)$') {
                    $value = $Matches[2]
                    # Lines indented further than the key continue the script.
                    $scriptIndent = $Matches[1].Length
                    if ($value -notmatch '^[|>][-+\d]*\s*(?:#.*)?$') { $code = $value }
                }
            }

            if ($null -ne $code) {
                foreach ($match in [regex]::Matches($code, $untrusted)) {
                    New-Finding ScriptInjection High $number "Pass $($match.Value) through an environment variable."
                }
                if ($code -match '\b(?:curl|wget)\b[^|;&]*\|\s*(?:sudo\s+)?(?:ba|z|da)?sh\b|\b(?:iwr|irm|Invoke-WebRequest|Invoke-RestMethod)\b[^|;]*\|\s*(?:iex|Invoke-Expression)\b') {
                    New-Finding RemoteScript Medium $number $code.Trim()
                }
                if ($privileged -and $code -match '\bgh\s+pr\s+checkout\b|\brefs/pull/|\bpull/\$') {
                    New-Finding UntrustedCheckout High $number $code.Trim()
                }
                continue
            }

            $line = $raw -replace '(^|\s)#.*$'
            if ($line -match '^\s*(?:-\s+)?uses\s*:\s*["'']?([^"''\s]+)') {
                $action = $Matches[1]
                $isPinned = $action -match '^\.{1,2}/' -or $action -match '@(?:[0-9a-f]{40}|[0-9a-f]{64}|sha256:[0-9a-f]{64})$'
                if (-not $isPinned) {
                    $severity = if ($action -match '^(?:actions|github)/') { 'Low' } else { 'Medium' }
                    New-Finding UnpinnedAction $severity $number "$action is not pinned to a full commit."
                }
            }
            elseif ($line -match '^\s*permissions\s*:\s*["'']?write-all') {
                New-Finding BroadPermissions High $number 'permissions: write-all'
            }
            elseif ($line -match '^\s*secrets\s*:\s*["'']?inherit') {
                New-Finding InheritedSecrets Low $number 'Pass only the secrets that the reusable workflow needs.'
            }
            elseif ($line -match '\bself-hosted\b' -and $fromPullRequest) {
                New-Finding SelfHostedRunner Medium $number 'In a public repository, a pull request can run its code on this machine.'
            }
            elseif ($line -match '^\s*allow-unsafe-pr-checkout\s*:\s*["'']?true') {
                New-Finding UntrustedCheckout High $number 'The checkout protection for pull requests is turned off.'
            }
            elseif ($privileged -and $line -match '^\s*(?:ref|repository)\s*:.*(?:github\.head_ref|pull_request\.head|workflow_run\.head_|refs/pull/)') {
                New-Finding UntrustedCheckout High $number $line.Trim()
            }
        }
    }
}

process {
    foreach ($item in $Path) {
        $root = (Resolve-Path -LiteralPath $item -ErrorAction Stop).ProviderPath
        $workflows = Join-Path $root '.github/workflows'
        $files = @(
            if (Test-Path -LiteralPath $workflows) { Get-ChildItem -LiteralPath $workflows -File | Where-Object Extension -In '.yml', '.yaml' }
            Get-ChildItem -LiteralPath $root -Recurse -Force -File -Include action.yml, action.yaml -ErrorAction SilentlyContinue |
                Where-Object FullName -NotMatch '[\\/](?:node_modules|\.git)[\\/]'
        )
        if (-not $files.Count) { Write-Verbose "No workflow files in $root." }
        foreach ($file in $files) {
            Test-WorkflowFile -File $file.FullName |
                Select-Object Rule, Severity, @{ Name = 'File'; Expression = { [IO.Path]::GetRelativePath($root, $file.FullName) } }, Line, Detail
        }
    }
}
