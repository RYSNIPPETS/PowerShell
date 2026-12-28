<#
.SYNOPSIS
    Finds PowerShell code that is open to injection or weakens security.
.DESCRIPTION
    Parses each .ps1, .psm1 and .psd1 file without running it. It complements PSScriptAnalyzer, which covers
    style and correctness. Findings are:
      DynamicExecution      Invoke-Expression or a script block is built from a variable.
      DownloadAndRun        Downloaded text is run directly.
      CertificateBypass     TLS certificate checks are disabled.
      HardcodedPassword     A plain-text password is written in the code.
      SqlInjection          A SQL statement contains a variable.
      CommandInjection      A cmd.exe or shell command line contains a variable.
      UnsafeDeserialization BinaryFormatter or a similar type can run code from its input.
      UnencryptedAccess     Unencrypted authentication or an http:// download.
      WeakHash              MD5 or SHA-1 is used.
      PolicyBypass          The execution policy is bypassed or a command is encoded.

    A finding is a place to review, not proof of a flaw. This script changes nothing.
.EXAMPLE
    ./ScanPowerShellCodeForRisks.ps1 -Path ./my-scripts
.EXAMPLE
    ./ScanPowerShellCodeForRisks.ps1 | Group-Object Rule -NoElement
#>

[CmdletBinding()]
param(
    [Parameter(ValueFromPipeline, ValueFromPipelineByPropertyName)]
    [Alias('FullName')]
    [string[]]$Path = '.'
)

begin {
    $downloadNames = 'Invoke-WebRequest', 'Invoke-RestMethod', 'iwr', 'irm', 'curl', 'wget', 'Start-BitsTransfer'
    $expressionNames = 'Invoke-Expression', 'iex'

    # Literal text, including constant strings joined by commas or parentheses, cannot carry injected input.
    function Test-Dynamic {
        param($Ast)
        $null -ne $Ast.Find({
                param($node)
                ($node -is [Management.Automation.Language.VariableExpressionAst] -and $node.VariablePath.UserPath -notin 'true', 'false', 'null') -or
                $node -is [Management.Automation.Language.CommandAst] -or
                $node -is [Management.Automation.Language.InvokeMemberExpressionAst]
            }, $true)
    }

    function Get-ParameterArgument {
        param($Command, [string]$Name, [int]$MinimumLength = 1)
        $elements = $Command.CommandElements
        for ($index = 1; $index -lt $elements.Count; $index++) {
            $element = $elements[$index]
            if ($element -isnot [Management.Automation.Language.CommandParameterAst]) { continue }
            if ($element.ParameterName.Length -lt $MinimumLength -or -not $Name.StartsWith($element.ParameterName, 'OrdinalIgnoreCase')) { continue }
            if ($element.Argument) { return $element.Argument }
            if ($index + 1 -lt $elements.Count -and $elements[$index + 1] -isnot [Management.Automation.Language.CommandParameterAst]) { return $elements[$index + 1] }
            return $element
        }
    }

    function Find-RiskyCode {
        param([Management.Automation.Language.ScriptBlockAst]$Ast)

        $emit = {
            param($Rule, $Severity, $Node)
            $text = ($Node.Extent.Text -split '\r?\n')[0].Trim()
            if ($Rule -eq 'HardcodedPassword') { $text = $text -replace '(["'']).*?\1', '$1***$1' }
            if ($text.Length -gt 160) { $text = $text.Substring(0, 157) + '...' }
            [pscustomobject]@{ Rule = $Rule; Severity = $Severity; File = $Node.Extent.File; Line = $Node.Extent.StartLineNumber; Code = $text }
        }

        foreach ($node in $Ast.FindAll({ $true }, $true)) {
            if ($node -is [Management.Automation.Language.CommandAst]) {
                $name = $node.GetCommandName()
                $arguments = @($node.CommandElements | Select-Object -Skip 1)

                if ($name -in $expressionNames) {
                    $pipeline = $node.Parent
                    $position = if ($pipeline -is [Management.Automation.Language.PipelineAst]) { $pipeline.PipelineElements.IndexOf($node) } else { 0 }
                    $sources = @($arguments) + @(if ($position -gt 0) { $pipeline.PipelineElements[0..($position - 1)] })
                    $text = $sources.Extent.Text -join ' '
                    if ($text -match "\b(?:$($downloadNames -join '|'))\b|DownloadString|GetStringAsync") { & $emit DownloadAndRun High $node.Parent }
                    elseif ($sources.Where({ Test-Dynamic -Ast $_ }, 'First').Count) { & $emit DynamicExecution High $node }
                }
                elseif ($name -eq 'ConvertTo-SecureString') {
                    $isPlain = Get-ParameterArgument $node 'AsPlainText' 2
                    if ($isPlain) {
                        $value = Get-ParameterArgument $node 'String' 2
                        if (-not $value) { $value = $arguments.Where({ $_ -is [Management.Automation.Language.StringConstantExpressionAst] }, 'First')[0] }
                        $piped = if ($node.Parent -is [Management.Automation.Language.PipelineAst] -and $node.Parent.PipelineElements[0] -ne $node) { $node.Parent.PipelineElements[0].Expression }
                        if (-not $value) { $value = $piped }
                        if ($value -is [Management.Automation.Language.StringConstantExpressionAst]) { & $emit HardcodedPassword High $node.Parent }
                    }
                }
                elseif ($name -in 'cmd', 'cmd.exe', 'bash', 'sh', 'powershell', 'powershell.exe', 'pwsh') {
                    if ($node.Extent.Text -match '\s(?:/c|/k|-c|-Command)\s' -and $arguments.Where({ $_ -isnot [Management.Automation.Language.CommandParameterAst] -and $_ -isnot [Management.Automation.Language.ScriptBlockExpressionAst] -and (Test-Dynamic -Ast $_) }, 'First').Count) {
                        & $emit CommandInjection Medium $node
                    }
                }
                elseif ($name -in 'Invoke-Sqlcmd', 'Invoke-SqliteQuery', 'Invoke-DbaQuery') {
                    $query = Get-ParameterArgument $node 'Query'
                    if ($query -is [Management.Automation.Language.ExpandableStringExpressionAst]) { & $emit SqlInjection High $node }
                }
                elseif ($name -eq 'Add-Type') {
                    $definition = Get-ParameterArgument $node 'TypeDefinition'
                    if ($definition -is [Management.Automation.Language.ExpandableStringExpressionAst]) { & $emit DynamicExecution Medium $node }
                }
                elseif ($name -eq 'Get-FileHash') {
                    $algorithm = Get-ParameterArgument $node 'Algorithm'
                    if ($algorithm.Extent.Text -match '^["'']?(?:MD5|SHA1)["'']?$') { & $emit WeakHash Low $node }
                }

                if ($name -in $downloadNames -and $node.Extent.Text -match '["''\s]http://(?!localhost\b|127\.0\.0\.1\b)') { & $emit UnencryptedAccess Medium $node }
                foreach ($parameter in $arguments.Where({ $_ -is [Management.Automation.Language.CommandParameterAst] })) {
                    $isDisabled = $parameter.Argument.Extent.Text -eq '$false'
                    if ($parameter.ParameterName -in 'SkipCertificateCheck', 'SkipCACheck', 'SkipCNCheck', 'TrustServerCertificate' -and -not $isDisabled) { & $emit CertificateBypass High $node }
                    elseif ($parameter.ParameterName -eq 'AllowUnencryptedAuthentication' -and -not $isDisabled) { & $emit UnencryptedAccess Medium $node }
                }
                if ($node.Extent.Text -match '-(?:EncodedCommand|enc|ec)\s' -and $name -match '^(?:powershell|pwsh)(?:\.exe)?$|^Start-Process$|^saps$') { & $emit PolicyBypass Medium $node }
                if ($node.Extent.Text -match '-(?:ExecutionPolicy|ep|ex)\s+["'']?(?:Bypass|Unrestricted)\b' -or ($name -eq 'Set-ExecutionPolicy' -and $node.Extent.Text -match '\b(?:Bypass|Unrestricted)\b')) { & $emit PolicyBypass Low $node }
            }
            elseif ($node -is [Management.Automation.Language.InvokeMemberExpressionAst]) {
                $type = if ($node.Expression -is [Management.Automation.Language.TypeExpressionAst]) { $node.Expression.TypeName.FullName }
                if ($type -match '^(?:System\.Management\.Automation\.)?ScriptBlock$' -and $node.Member.Value -eq 'Create' -and $node.Arguments.Where({ Test-Dynamic -Ast $_ }).Count) { & $emit DynamicExecution Medium $node }
                elseif ($node.Member.Value -in 'InvokeScript', 'AddScript', 'ExpandString' -and $node.Arguments.Where({ Test-Dynamic -Ast $_ }).Count) { & $emit DynamicExecution Medium $node }
                elseif ($type -match '(?:MD5|SHA1)(?:CryptoServiceProvider|Managed|Cng)?$') { & $emit WeakHash Low $node }
            }
            elseif ($node -is [Management.Automation.Language.AssignmentStatementAst]) {
                $target = $node.Left.Extent.Text
                if ($target -match 'ServerCertificateValidationCallback|ServerCertificateCustomValidationCallback' -and $node.Right.Extent.Text -notmatch '^\$null$') { & $emit CertificateBypass High $node }
                elseif ($target -match '\.CommandText$' -and $node.Right.Expression -is [Management.Automation.Language.ExpandableStringExpressionAst]) { & $emit SqlInjection High $node }
                elseif ($target -match '^\$\w*(?:password|passwd|pwd)$' -and $node.Right.Expression -is [Management.Automation.Language.StringConstantExpressionAst] -and $node.Right.Expression.Value.Length -ge 4) { & $emit HardcodedPassword High $node }
            }
            elseif ($node -is [Management.Automation.Language.StringConstantExpressionAst] -or $node -is [Management.Automation.Language.TypeExpressionAst]) {
                if ($node.Extent.Text -match '^[\["'']?(?:System\.)?(?:Runtime\.Serialization\.Formatters\.Binary\.BinaryFormatter|Runtime\.Serialization\.NetDataContractSerializer|Web\.UI\.LosFormatter)[\]"'']?$') { & $emit UnsafeDeserialization High $node }
            }
        }
    }
}

process {
    foreach ($item in $Path) {
        foreach ($file in Get-ChildItem -LiteralPath $item -Recurse -File -ErrorAction Stop | Where-Object Extension -In '.ps1', '.psm1', '.psd1') {
            $tokens = $parseErrors = $null
            $ast = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$tokens, [ref]$parseErrors)
            if ($parseErrors.Count) { Write-Warning "$($file.FullName) has $($parseErrors.Count) syntax errors, so results may be incomplete." }
            Find-RiskyCode -Ast $ast
        }
    }
}
