<#
.SYNOPSIS
    Reviews, backs up and deletes selected expired certificates on Windows, macOS and Linux.
.DESCRIPTION
    Reports only unless you specify -Delete. In guided cleanup, enter numbers
    separated by commas or type All to select every eligible certificate from
    this scan. Protected certificates are skipped. Review the selection and
    type RUN to approve it. Press Enter at either prompt to cancel. Every
    selection is checked again and backed up before removal.

    Expired certificates may still be needed by software or encrypted data.
    Dependency checks are limited. A certificate backup cannot restore private
    keys, application settings or trust decisions.
.PARAMETER Path
    A named Windows certificate store, macOS keychain file, or Linux folder or file.
    Omit for the current user's Personal store, login keychain, or detected Linux
    certificate folders. StorePath, Keychain and SearchPath are accepted aliases.
.PARAMETER Extension
    Linux certificate extensions. Defaults to .pem, .crt and .cer.
.PARAMETER AsOf
    Report certificates that expired before this time. Defaults to now. A future
    date cannot authorize deleting a certificate that has not expired.
.PARAMETER Delete
    Enable guided cleanup. Omitting this switch always leaves certificates alone.
.PARAMETER BackupFolder
    Parent folder for a new verified backup set. Defaults to
    PowerShell-Toolbox/CertificateBackups under the current user's home folder.
.PARAMETER SelectionId
    For unattended cleanup, supply only specific IDs from a previous report for
    the same explicit paths. Numbers and All are only valid in the interactive review.
.PARAMETER Approval
    For unattended cleanup, the exact word RUN. Requires -Delete, -Path and -SelectionId.
.NOTES
    Run with the permissions needed for the selected locations. Linux requires
    PowerShell 7.5 or later. This standalone script does not request elevation.
.EXAMPLE
    ./DeleteCertExpired.ps1
.EXAMPLE
    ./DeleteCertExpired.ps1 -Delete
.EXAMPLE
    ./DeleteCertExpired.ps1 -Path 'Cert:\LocalMachine\My' -Delete
#>

#Requires -Version 7.1

[CmdletBinding(PositionalBinding = $false)]
param(
    [Alias('StorePath', 'Keychain', 'SearchPath')]
    [ValidateNotNullOrEmpty()]
    [string[]]$Path,

    [ValidateNotNullOrEmpty()]
    [string[]]$Extension = @('.pem', '.crt', '.cer'),

    [datetime]$AsOf = (Get-Date),

    [switch]$Delete,

    [string]$BackupFolder,

    [ValidateNotNullOrEmpty()]
    [ValidatePattern('^[0-9A-Fa-f]{64}$')]
    [string[]]$SelectionId,

    [string]$Approval,

    [Parameter(DontShow)]
    [switch]$Confirm
)

$ErrorActionPreference = 'Stop'
if ($Confirm) { Write-Verbose 'The legacy Confirm flag cannot approve a deletion.' }

function Get-CertificateStorageType {
    if ($IsWindows) { 'Store' }
    elseif ($IsMacOS) { 'Keychain' }
    elseif ($IsLinux) { 'File' }
    else { throw 'This script supports Windows, macOS and Linux.' }
}

function Get-CertificateCleanupPath {
    switch (Get-CertificateStorageType) {
        Store { 'Cert:\CurrentUser\My' }
        Keychain { Join-Path $HOME 'Library/Keychains/login.keychain-db' }
        File {
            '/etc/ssl/certs', '/etc/pki/tls/certs', '/usr/local/share/ca-certificates', '/etc/pki/ca-trust/source/anchors' |
                Where-Object { [IO.Directory]::Exists($_) -and -not (Test-CertificateLink ([IO.DirectoryInfo]::new($_))) }
        }
    }
}

function Test-CertificateLink {
    # A linked parent can redirect an otherwise ordinary file outside the reviewed folder.
    param([IO.FileSystemInfo]$Item)

    while ($Item) {
        if ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint) { return $true }
        $Item = if ($Item -is [IO.FileInfo]) { $Item.Directory } else { $Item.Parent }
    }
    $false
}

function Invoke-NativeTool {
    # Runs a Windows command and turns a nonzero exit code into an error that includes the command's output.
    param(
        [Parameter(Mandatory)]
        [string]$FileName,

        [string[]]$ArgumentList
    )

    $path = Join-Path $env:SystemRoot "System32\$FileName"
    $PSNativeCommandUseErrorActionPreference = $false
    $output = & $path @ArgumentList
    if ($LASTEXITCODE -ne 0) {
        throw ('{0} {1} failed (exit code {2}). {3}' -f $FileName, ($ArgumentList -join ' '), $LASTEXITCODE, (($output -join ' ').Trim()))
    }
    $output
}

function Invoke-UnixTool {
    # Runs a Linux or macOS command and turns a nonzero exit code into an error that includes the command's output.
    param(
        [Parameter(Mandatory)]
        [string]$FileName,

        [string[]]$ArgumentList
    )

    if (-not (Get-Command $FileName -CommandType Application -ErrorAction SilentlyContinue)) { throw "The command $FileName was not found." }
    $PSNativeCommandUseErrorActionPreference = $false
    $output = & $FileName @ArgumentList 2>&1 | ForEach-Object { "$_" }
    if ($LASTEXITCODE -ne 0) {
        throw ('{0} {1} failed (exit code {2}). {3}' -f $FileName, ($ArgumentList -join ' '), $LASTEXITCODE, (($output -join ' ').Trim()))
    }
    $output
}

function Get-WindowsCertificateBinding {
    # Query local bindings without elevating during a preview. An empty thumbprint reports a gap in coverage.
    $ErrorActionPreference = 'Stop'
    try {
        # The field names in netsh output are localized. Match only a complete SHA-1 value.
        $lines = Invoke-NativeTool netsh.exe http, show, sslcert
        if (-not $lines) { throw 'No response from netsh.' }
        foreach ($line in $lines) {
            if ($line -match ':\s*([0-9a-f]{40})\s*$') {
                [pscustomobject]@{ Thumbprint = $Matches[1].ToUpperInvariant(); Description = 'HTTP.sys HTTPS binding (including IIS)' }
            }
        }
    }
    catch { [pscustomobject]@{ Thumbprint = ''; Description = 'Could not check HTTP.sys HTTPS bindings (including IIS).' } }

    try {
        $settings = Get-CimInstance -Namespace root\cimv2\TerminalServices -ClassName Win32_TSGeneralSetting -ErrorAction Stop
        foreach ($setting in $settings) {
            if ($setting.SSLCertificateSHA1Hash) {
                [pscustomobject]@{ Thumbprint = $setting.SSLCertificateSHA1Hash.Trim().ToUpperInvariant(); Description = "Remote Desktop listener $($setting.TerminalName)" }
            }
        }
    }
    catch { [pscustomobject]@{ Thumbprint = ''; Description = 'Could not check Remote Desktop listeners.' } }

    try {
        if ((Get-Service -Name WinRM -ErrorAction Stop).Status -ne 'Running') { throw 'WinRM is stopped.' }
        $listeners = Get-WSManInstance -ResourceURI winrm/config/listener -Enumerate -ErrorAction Stop
        foreach ($listener in $listeners) {
            if ($listener.CertificateThumbprint) {
                [pscustomobject]@{ Thumbprint = $listener.CertificateThumbprint.Trim().ToUpperInvariant(); Description = "WinRM listener on port $($listener.Port)" }
            }
        }
    }
    catch { [pscustomobject]@{ Thumbprint = ''; Description = 'Could not check WinRM listeners.' } }
}

function Get-LinuxCertificateBinding {
    # Static hints only. Never run a server, expand includes or read a referenced certificate or key.
    param([string[]]$ConfigurationDirectory = @('/etc/nginx', '/etc/apache2', '/etc/httpd'))

    $nginx = '(?:(?:proxy|grpc|uwsgi)_)?ssl_(?:client_|trusted_)?certificate'
    $apache = 'SSL(?:Certificate(?:Chain)?|(?:Proxy)?CACertificate|ProxyMachineCertificate)File'
    $directive = "(?im)^[ \t]*(?<name>$nginx|$apache)[ \t]+(?<value>[^\r\n]*)"
    $literal = '^(?:"([^"]+)"|''([^'']+)''|([^\s;#"'']+))\s*(?:;\s*)?(?:#.*)?$'
    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    $remaining = 512
    $budget = 8MB
    $references = 2048
    $partial = $false
    :roots foreach ($root in $ConfigurationDirectory) {
        foreach ($sub in '', 'conf', 'conf.d', 'conf-enabled', 'mods-enabled', 'sites-enabled', 'snippets') {
            $folder = [IO.DirectoryInfo]::new([IO.Path]::Combine($root, $sub))
            if (-not $folder.Exists) { continue }
            try {
                if ($folder.LinkTarget) { $partial = $true; continue }
                foreach ($entry in $folder.EnumerateFiles()) {
                    if (--$remaining -lt 0) { $partial = $true; break roots }
                    if ($entry.Extension -ne '.conf' -and $sub -ne 'sites-enabled') { continue }
                    try {
                        # Allow enabled links to sibling *-available directories, never arbitrary link targets.
                        $file = $entry.ResolveLinkTarget($true) ?? $entry
                        if ($file.FullName -cne $entry.FullName) {
                            $available = [IO.Path]::Combine($root, ($sub -replace '-enabled$', '-available'))
                            if ($sub -notlike '*-enabled' -or $file.DirectoryName -cne $available -or $file.Directory.LinkTarget) {
                                $partial = $true; continue
                            }
                        }
                        if ($file.Extension -ne '.conf' -and ($sub -ne 'sites-enabled' -or $file.Extension)) { $partial = $true; continue }
                        if (-not $seen.Add($file.FullName)) { continue }
                        if ($file.Length -gt 256KB -or $file.Length -gt $budget) { $partial = $true; continue }
                        if (-not $file.Length) { continue }
                        $reader = [IO.BinaryReader]::new($file.OpenRead())
                        try { $bytes = $reader.ReadBytes($file.Length + 1) }
                        finally { $reader.Dispose() }
                        $budget -= $bytes.Length
                        if ($bytes.Length -ne $file.Length) { $partial = $true; continue }
                        $text = [Text.Encoding]::UTF8.GetString($bytes)
                        foreach ($match in [regex]::Matches($text, $directive)) {
                            if (--$references -lt 0) { $partial = $true; break roots }
                            if ($match.Groups['value'].Value -notmatch $literal) { $partial = $true; continue }
                            $path = $Matches[1] ?? $Matches[2] ?? $Matches[3]
                            if (-not $path.StartsWith('/') -or $path -match '[$*?\\]') { $partial = $true; continue }
                            $name = $match.Groups['name'].Value
                            $server = if ($name -match '_') { 'nginx' } else { 'Apache' }
                            if (-not $IsWindows -and [IO.File]::Exists($path)) {
                                $target = [IO.FileInfo]::new($path)
                                $path = $target.ResolveLinkTarget($true)?.FullName ?? $target.FullName
                            }
                            [pscustomobject]@{ Path = $path; Description = "$server $name in $($entry.FullName)" }
                        }
                    }
                    catch { $partial = $true }
                }
            }
            catch { $partial = $true }
        }
    }
    if ($partial) {
        [pscustomobject]@{ Path = ''; Description = 'Some nginx or Apache configurations or certificate paths could not be checked.' }
    }
}

function Get-KeychainIdentityHash {
    param([string]$Path)

    # A PEM export never includes its key. Query identities separately, including expired ones (no -v).
    $output = @(Invoke-UnixTool /usr/bin/security 'find-identity', '-p', 'basic', $Path) -join "`n"
    # Valid identities can be repeated after the first summary. They cannot fill a gap
    # in the all-identities section, where expired key pairs must also appear.
    $footer = [regex]::Match($output, '(?im)^[ \t]*(\d+) identit(?:y|ies) found[ \t]*\r?$')
    if (-not $footer.Success) { throw 'Unrecognized keychain identity report.' }
    $all = $output.Substring(0, $footer.Index)
    $identities = [regex]::Matches($all, '(?im)^[ \t]*\d+\)[ \t]+([a-f0-9]{40})[ \t]+')
    if ($identities.Count -ne [int]$footer.Groups[1].Value) { throw 'Incomplete keychain identity report.' }
    foreach ($identity in $identities) { $identity.Groups[1].Value }
}

function Get-CertificateItem {
    param([string[]]$Path)

    $storage = Get-CertificateStorageType
    $pemPattern = '(?s)-----BEGIN CERTIFICATE-----.*?-----END CERTIFICATE-----'
    $result = {
        param($Certificate, $Location, $ItemPath, $Alone, $FileBytes, $ContainsKey)

        if ($Certificate.NotAfter.ToUniversalTime() -ge $AsOf.ToUniversalTime()) { return }
        $authority = $Certificate.Extensions | Where-Object {
            $_ -is [Security.Cryptography.X509Certificates.X509BasicConstraintsExtension] -and $_.CertificateAuthority
        }
        [pscustomobject]@{
            Location = $Location; Subject = $Certificate.Subject; Issuer = $Certificate.Issuer
            Expires = $Certificate.NotAfter; Thumbprint = $Certificate.Thumbprint
            HasPrivateKey = $Certificate.HasPrivateKey -or $ContainsKey
            IsAuthority = [bool]$authority; ItemPath = $ItemPath; Alone = $Alone
            Bytes         = if ($Alone) { , ($FileBytes ?? $Certificate.RawData) }
        }
    }

    if ($storage -eq 'Store') {
        foreach ($store in $Path) {
            if (-not (Test-Path -LiteralPath $store -PathType Container)) { throw "Store $store was not found." }
            foreach ($cert in Get-ChildItem -LiteralPath $store) {
                if ($cert -is [Security.Cryptography.X509Certificates.X509Certificate2]) {
                    & $result $cert $store $cert.PSPath $true
                }
            }
        }
        return
    }

    if ($storage -eq 'Keychain') {
        foreach ($chain in $Path) {
            $text = @(Invoke-UnixTool /usr/bin/security 'find-certificate', '-a', '-p', $chain) -join "`n"
            foreach ($match in [regex]::Matches($text, $pemPattern)) {
                $base64 = $match.Value -replace '-----BEGIN CERTIFICATE-----|-----END CERTIFICATE-----', ''
                $cert = [Security.Cryptography.X509Certificates.X509Certificate2]::new([Convert]::FromBase64String($base64))
                try { & $result $cert $chain $chain $true }
                finally { $cert.Dispose() }
            }
        }
        return
    }

    $seen = [Collections.Generic.HashSet[string]]::new([StringComparer]::Ordinal)
    foreach ($entry in $Path) {
        $files = if ([IO.File]::Exists($entry)) { Get-Item -LiteralPath $entry -Force }
        else { Get-ChildItem -LiteralPath $entry -Recurse -File }
        foreach ($file in $files) {
            $target = $file.FullName
            if ($file.Extension -notin $Extension -or (Test-CertificateLink $file) -or -not $seen.Add($target)) { continue }
            try {
                $bytes = [IO.File]::ReadAllBytes($target)
                if ($bytes.Length -and $bytes[0] -eq 0x30) {
                    $cert = [Security.Cryptography.X509Certificates.X509CertificateLoader]::LoadCertificate($bytes)
                    try { & $result $cert $target $target ($bytes.Length -eq $cert.RawData.Length) $bytes }
                    finally { $cert.Dispose() }
                    continue
                }
                $text = [Text.Encoding]::ASCII.GetString($bytes)
                $blocks = [regex]::Matches($text, $pemPattern)
                $alone = $blocks.Count -eq 1 -and -not $text.Replace($blocks[0].Value, '').Trim()
                $containsKey = $text -match '-----BEGIN [^-]*PRIVATE KEY-----'
                foreach ($block in $blocks) {
                    $cert = [Security.Cryptography.X509Certificates.X509Certificate2]::CreateFromPem($block.Value)
                    try { & $result $cert $target $target $alone $bytes $containsKey }
                    finally { $cert.Dispose() }
                }
            }
            catch { Write-Warning "Unable to read '$target'. $($_.Exception.Message)" }
        }
    }
}

function Get-CertificateRemovalPlan {
    [CmdletBinding()]
    param([string[]]$Path, [string]$BackupFolder, [switch]$IncludeContent)

    $ErrorActionPreference = 'Stop'
    $storage = Get-CertificateStorageType
    if (-not $Path) { $Path = @(Get-CertificateCleanupPath) }
    if (-not $Path) { throw 'No default certificate location was found. Enter a custom path.' }
    if (-not $BackupFolder) { $BackupFolder = Join-Path $HOME 'PowerShell-Toolbox/CertificateBackups' }
    $provider = $drive = $null
    $backup = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($BackupFolder, [ref]$provider, [ref]$drive)
    if ($provider.Name -ne 'FileSystem' -or -not [IO.Path]::IsPathFullyQualified($backup)) { throw 'Choose a filesystem folder for the backup.' }
    if ([IO.File]::Exists($backup)) { throw 'Choose a folder for the backup, not an existing file.' }

    $paths = [Collections.Generic.List[string]]::new()
    foreach ($value in $Path) {
        if ([string]::IsNullOrWhiteSpace($value) -or $value -match '[\p{Cc}]') { throw 'Enter a valid certificate location.' }
        if ($storage -eq 'Store') {
            if ($value -notmatch '^Cert:[\\/](CurrentUser|LocalMachine)[\\/]([\w .-]+)[\\/]?$' -or $Matches[2] -in '.', '..') {
                throw 'Choose one named store per path, such as Cert:\CurrentUser\My.'
            }
            $location = "Cert:\$($Matches[1])\$($Matches[2])"
            if ($location -in $paths) { continue }
        }
        else {
            $entry = Get-Item -LiteralPath $value -Force
            if ($storage -eq 'Keychain' -and ($entry -isnot [IO.FileInfo] -or (Test-CertificateLink $entry))) { throw "Choose a keychain file without symbolic links. Check $value." }
            if ($storage -eq 'File' -and ($entry -isnot [IO.FileSystemInfo] -or (Test-CertificateLink $entry))) { throw "Choose a regular file or folder without symbolic links. Check $value." }
            $location = $entry.FullName
            if ($paths.Contains($location)) { continue }
        }
        $paths.Add($location)
    }

    $expired = @(Get-CertificateItem -Path $paths.ToArray() | Sort-Object Expires, Location, Thumbprint)
    $notes = [Collections.Generic.List[string]]::new()
    $notes.Add("Scanned $($paths -join ', ')")
    $notes.Add("Backup folder for approved deletions: $backup")
    $bindings = @()
    $identities = [Collections.Generic.Dictionary[string, string[]]]::new([StringComparer]::Ordinal)
    if ($storage -eq 'File') { $notes.Add('Symbolic links are skipped. Separate private keys may exist.') }
    if ($expired) {
        if ($storage -eq 'Store') {
            $bindings = @(Get-WindowsCertificateBinding)
            foreach ($binding in $bindings) { if (-not $binding.Thumbprint) { $notes.Add($binding.Description) } }
        }
        elseif ($storage -eq 'File') {
            $bindings = @(Get-LinuxCertificateBinding)
            foreach ($binding in $bindings) { if (-not $binding.Path) { $notes.Add($binding.Description) } }
        }
        else {
            foreach ($keychain in $paths) {
                try { $identities[$keychain] = @(Get-KeychainIdentityHash $keychain) }
                catch { $notes.Add("Could not check private keys in $keychain. Its certificates are protected.") }
            }
        }
        $notes.Add('Dependency checks are limited. Verify that applications and older encrypted data no longer need each selection.')
    }

    $number = 0
    $candidates = @(foreach ($item in $expired) {
            $number++
            $reasons = [Collections.Generic.List[string]]::new()
            $location = $item.Location
            $key = 'No'
            if ($item.Expires.ToUniversalTime() -ge (Get-Date).ToUniversalTime()) { $reasons.Add('Not expired yet') }
            if ($item.IsAuthority) { $reasons.Add('Certificate authority') }
            if (-not $item.Alone) { $reasons.Add('File contains other data or certificates') }
            if ($storage -eq 'Keychain') {
                if (-not $identities.ContainsKey($location)) {
                    $key = 'Unknown'
                    $reasons.Add('Identity check unavailable')
                }
                elseif ($item.Thumbprint -in $identities[$location]) { $key = 'Yes' }
            }
            elseif ($storage -eq 'Store') {
                if ($location -match '\\(Root|AuthRoot|CA|Disallowed|TrustedPeople|TrustedPublisher)$') { $reasons.Add('Windows trust store') }
                foreach ($binding in $bindings) { if ($binding.Thumbprint -eq $item.Thumbprint) { $reasons.Add($binding.Description) } }
            }
            else {
                $key = 'None in file'
                if ([IO.File]::Exists([IO.Path]::ChangeExtension($location, '.key'))) { $reasons.Add('Possible matching .key file') }
                foreach ($binding in $bindings) { if ($binding.Path -ceq $location) { $reasons.Add($binding.Description) } }
            }
            if ($item.HasPrivateKey) { $key = 'Yes' }
            if ($key -eq 'Yes') { $reasons.Add('Associated private key') }

            # Bind the selection to this location and exact bytes, independent of numbering or scan order.
            $id = $hash = $null
            if (-not $reasons.Count) {
                $hash = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($item.Bytes))
                $id = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes("$hash $location")))
            }
            $status = if ($reasons.Count) { "Protected. $($reasons -join ', ')" } else { 'Review before deletion' }
            $display = @(
                "$number. $($item.Subject)   Expiration $($item.Expires.ToString('yyyy-MM-dd HH:mm'))"
                "   $location   Private key: $key"
                "   $($item.Thumbprint)   $status"
            ) -replace '[\p{Cc}\p{Cf}]', '?'
            $row = [ordered]@{
                Number = $number; Subject = $item.Subject; Issuer = $item.Issuer
                NotAfter = $item.Expires; Location = $location; Deleted = $false; Backup = $null
                StorePath = if ($storage -eq 'Store') { $location }
                Keychain  = if ($storage -eq 'Keychain') { $location }
                FilePath  = if ($storage -eq 'File') { $location }
                Thumbprint = $item.Thumbprint; PrivateKey = $key; Status = $status; CanDelete = [bool]$id
                SelectionId = $id; Display = $display -join [Environment]::NewLine
            }
            if ($IncludeContent -and $id) {
                $row.ItemPath = $item.ItemPath
                $row.Bytes = $item.Bytes
                $row.Hash = $hash
            }
            [pscustomobject]$row
        })
    [pscustomobject]@{
        Argument   = [ordered]@{ Path = $paths.ToArray(); BackupFolder = $backup }
        Summary    = $notes -join [Environment]::NewLine
        Candidates = $candidates
    }
}

function Save-CertificateBackup {
    # Verify every file and the restore manifest before the first removal.
    param([object[]]$Certificate, [string]$Folder)

    $directory = Join-Path $Folder ("{0:yyyyMMdd-HHmmss}-{1:N}" -f (Get-Date), [guid]::NewGuid())
    if ($IsWindows) { $null = [IO.Directory]::CreateDirectory($directory) }
    elseif ($PSVersionTable.PSVersion -ge [version]'7.3') {
        $null = [IO.Directory]::CreateDirectory($directory, [IO.UnixFileMode]'UserRead, UserWrite, UserExecute')
    }
    else {
        # PowerShell 7.1 and 7.2 on macOS predate the UnixFileMode overload.
        $null = [IO.Directory]::CreateDirectory($directory)
        $null = Invoke-UnixTool /bin/chmod '700', $directory
    }
    $manifest = @(foreach ($row in $Certificate) {
            $file = "$($row.SelectionId).bak"
            $path = Join-Path $directory $file
            $stream = [IO.File]::Open($path, 'CreateNew', 'Write', 'None')
            try { $stream.Write($row.Bytes, 0, $row.Bytes.Length) }
            finally { $stream.Dispose() }
            if ((Get-FileHash -LiteralPath $path -Algorithm SHA256 -ErrorAction Stop).Hash -ne $row.Hash) {
                throw "Could not verify the backup of $($row.Location)."
            }
            [pscustomobject]@{
                File = $file; Location = $row.Location; Subject = $row.Subject; Expires = $row.NotAfter
                Thumbprint = $row.Thumbprint; SHA256 = $row.Hash
            }
        })
    $metadata = Join-Path $directory 'restore.json'
    $json = ConvertTo-Json -InputObject $manifest -Depth 3
    $writer = [IO.StreamWriter]::new([IO.File]::Open($metadata, 'CreateNew', 'Write', 'None'))
    try { $writer.Write($json) }
    finally { $writer.Dispose() }
    if ([IO.File]::ReadAllText($metadata) -cne $json) { throw 'Could not verify the backup manifest.' }
    $directory
}

function Read-CertificateSelection {
    param($Plan)

    Write-Host $Plan.Summary -ForegroundColor Yellow
    foreach ($row in $Plan.Candidates) { Write-Host "`n$($row.Display)" }
    $eligible = @($Plan.Candidates | Where-Object CanDelete)
    if (-not $eligible.Count) {
        if ($Plan.Candidates) { Write-Host 'All listed certificates are protected.' }
        else { Write-Host 'No expired certificates found.' }
        return
    }
    while ($true) {
        $answer = Read-Host "Numbers to delete (e.g. 1,3), All ($($eligible.Count) eligible), or Enter to cancel"
        $answer = ([string]$answer).Trim()
        if (-not $answer -or $answer -eq 'cancel') { return }
        try {
            if ($answer -eq 'All') { $indices = [int[]]$eligible.Number }
            elseif ($answer -match '^[0-9]+(\s*,\s*[0-9]+)*$') { $indices = [int[]]($answer -split '\s*,\s*') }
            else { throw 'Enter All or certificate numbers separated by commas.' }
            $chosen = @(foreach ($index in $indices) {
                    if ($index -lt 1 -or $index -gt $Plan.Candidates.Count) { throw "There is no certificate numbered $index." }
                    $row = $Plan.Candidates[$index - 1]
                    if (-not $row.CanDelete) { throw "Certificate $index is protected." }
                    $row
                })
            if (@($chosen.SelectionId | Sort-Object -Unique).Count -ne $chosen.Count) { throw 'Select each certificate once.' }
            break
        }
        catch { Write-Host $_.Exception.Message -ForegroundColor Yellow }
    }

    Write-Host "`nSelected for deletion ($($chosen.Count))" -ForegroundColor Yellow
    foreach ($row in $chosen) { Write-Host $row.Display }
    Write-Host "Backups will be verified under $($Plan.Argument.BackupFolder)." -ForegroundColor Yellow
    Write-Host $warningText -ForegroundColor Red
    if ((Read-Host 'Type RUN to delete these certificates, or press Enter to cancel') -ceq 'RUN') {
        $chosen.SelectionId
    }
}

function Get-SelectedCertificate {
    param($Plan, [string[]]$Id)

    $byId = @{}
    foreach ($row in $Plan.Candidates) {
        if (-not $row.CanDelete) { continue }
        if ($byId.ContainsKey($row.SelectionId)) { throw 'Duplicate certificate detected. Review the paths again.' }
        $byId[$row.SelectionId] = $row
    }
    if (-not $Id -or @($Id | Sort-Object -Unique).Count -ne $Id.Count -or ($Id | Where-Object { -not $byId.ContainsKey($_) })) {
        throw 'A selected certificate changed, is missing, is protected or was selected twice. Review the certificates again.'
    }
    foreach ($key in $Id) { $byId[$key] }
}

$storage = Get-CertificateStorageType
if ($storage -eq 'File' -and $PSVersionTable.PSVersion -lt [version]'7.5') { throw 'Linux requires PowerShell 7.5 or later.' }
if ($storage -ne 'File' -and $PSBoundParameters.ContainsKey('Extension')) { throw 'The Extension filter applies only to Linux files.' }
$unattended = $PSBoundParameters.ContainsKey('SelectionId') -or $PSBoundParameters.ContainsKey('Approval')
if ($unattended -and (-not $Delete -or -not $Path -or -not $SelectionId -or $Approval -cne 'RUN')) {
    throw 'Unattended cleanup requires -Delete, an explicit -Path, reviewed -SelectionId values and -Approval RUN.'
}

$warningText = 'Expired certificates may still be in use. Deletion can interrupt services or permanently prevent access to encrypted files, email or databases. Automatic recovery is not guaranteed. Backups preserve certificates only, without private keys or application settings.'
if ($Delete -and -not $unattended -and -not $Path) {
    $defaults = @(Get-CertificateCleanupPath)
    $description = switch ($storage) {
        Store { 'your Personal certificate store' }
        Keychain { 'your login keychain' }
        File { 'the detected certificate folders' }
    }
    if ($defaults) {
        Write-Host "Leave blank to scan $description. Type cancel to go back."
        $prompt = "Path [$($defaults -join ', ')]"
    }
    else { $prompt = 'No default location found. Enter a path or press Enter to cancel' }
    $answer = Read-Host $prompt
    if ($null -eq $answer -or $answer.Trim() -eq 'cancel') { return }
    if ($answer.Trim()) { $Path = @($answer.Trim().Trim('"', "'")) }
    elseif ($defaults) { $Path = $defaults }
    else { return }
}

if ($Delete -and -not $unattended -and -not $BackupFolder) {
    $defaultBackup = Join-Path $HOME 'PowerShell-Toolbox/CertificateBackups'
    $answer = Read-Host "Backup folder. Leave blank for the default [$defaultBackup]"
    if ($null -eq $answer -or $answer.Trim() -eq 'cancel') { return }
    $BackupFolder = if ($answer.Trim()) { $answer.Trim().Trim('"', "'") } else { $defaultBackup }
}

$plan = Get-CertificateRemovalPlan -Path $Path -BackupFolder $BackupFolder
if (-not $Delete) {
    if ($plan.Candidates) { Write-Warning $plan.Summary }
    $plan.Candidates | Select-Object -Property * -ExcludeProperty Display
    return
}
if ($unattended) {
    Write-Warning $plan.Summary
    Write-Warning $warningText
    $ids = $SelectionId
}
else {
    $ids = @(Read-CertificateSelection $plan)
    if (-not $ids) { return }
}

# Never rescan an entire directory for deletion. Only exact reviewed locations and IDs are eligible.
$reviewed = @(Get-SelectedCertificate -Plan $plan -Id $ids)
$folder = $plan.Argument.BackupFolder
$fresh = Get-CertificateRemovalPlan -Path $reviewed.Location -BackupFolder $folder -IncludeContent
$selected = @(Get-SelectedCertificate -Plan $fresh -Id $ids)
$backup = Save-CertificateBackup -Certificate $selected -Folder $folder
Write-Information "Verified backups saved in $backup" -InformationAction Continue

foreach ($row in $selected) {
    $copy = Join-Path $backup "$($row.SelectionId).bak"
    if ((Get-FileHash -LiteralPath $copy -Algorithm SHA256).Hash -ne $row.Hash) { throw "Backup verification failed for $copy." }
    $latest = Get-CertificateRemovalPlan -Path $row.Location -BackupFolder $folder -IncludeContent
    $current = Get-SelectedCertificate -Plan $latest -Id $row.SelectionId
    if ($storage -eq 'Keychain') {
        $null = Invoke-UnixTool /usr/bin/security 'delete-certificate', '-Z', $current.Hash, $current.ItemPath
    }
    else {
        if ($storage -eq 'File') {
            # The dependency scan can take time. Check the actual file again before removal.
            $file = Get-Item -LiteralPath $current.ItemPath -Force
            if ($file -isnot [IO.FileInfo] -or (Test-CertificateLink $file) -or
                (Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256).Hash -ne $current.Hash) {
                throw "Certificate file changed. Stopped at $($current.Location)."
            }
        }
        Remove-Item -LiteralPath $current.ItemPath -Force -ErrorAction Stop
    }
    $current.Number = ($reviewed | Where-Object SelectionId -EQ $row.SelectionId).Number
    $current.Deleted = $true
    $current.CanDelete = $false
    $current.Status = 'Deleted'
    $current.Backup = $copy
    $current | Select-Object -Property * -ExcludeProperty Bytes, Hash, ItemPath, Display
}
