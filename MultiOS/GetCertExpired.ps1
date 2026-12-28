<#
.SYNOPSIS
    Lists expired certificates on Windows, macOS and Linux.
.DESCRIPTION
    Searches the local computer using its operating system's certificate locations.
    Without filters, Windows searches user and computer stores, macOS uses the default
    keychain search list, and Linux searches common certificate folders that exist.
    This report is read-only. It does not import, export or delete private keys.
.PARAMETER AsOf
    Return certificates that expired strictly before this date and time. Defaults to now.
.PARAMETER StoreLocation
    Windows only. Search CurrentUser, LocalMachine or both.
.PARAMETER StoreName
    Windows only. Store names or wildcard patterns. Defaults to all stores.
.PARAMETER Keychain
    macOS only. One or more keychains to search instead of the default search list.
.PARAMETER Path
    Linux only. One or more folders to search recursively for PEM and DER certificates.
.PARAMETER Extension
    Linux only. File extensions to include. Defaults to .crt, .pem and .cer.
.OUTPUTS
    One object per expired certificate. Location identifies the source. HasPrivateKey
    is reported only by Windows and is unknown for keychain exports and Linux files.
.NOTES
    Requires the Certificate provider on Windows, PowerShell 7.1 and security on macOS,
    or PowerShell 7.5 on Linux.
.EXAMPLE
    ./GetCertExpired.ps1
.EXAMPLE
    ./GetCertExpired.ps1 -StoreLocation CurrentUser -StoreName My
.EXAMPLE
    ./GetCertExpired.ps1 -Keychain "$HOME/Library/Keychains/login.keychain-db"
.EXAMPLE
    ./GetCertExpired.ps1 -Path /etc/ssl/certs -Extension .pem,.crt
#>

[CmdletBinding(DefaultParameterSetName = 'Auto', PositionalBinding = $false)]
param(
    [datetime]$AsOf = (Get-Date),

    [Parameter(ParameterSetName = 'Windows')]
    [ValidateSet('CurrentUser', 'LocalMachine')]
    [string[]]$StoreLocation = @('CurrentUser', 'LocalMachine'),

    [Parameter(ParameterSetName = 'Windows')]
    [ValidateNotNullOrEmpty()]
    [string[]]$StoreName = @('*'),

    [Parameter(ParameterSetName = 'macOS')]
    [ValidateNotNullOrEmpty()]
    [string[]]$Keychain,

    [Parameter(ParameterSetName = 'Linux')]
    [ValidateNotNullOrEmpty()]
    [string[]]$Path = @(
        '/etc/ssl/certs',
        '/etc/pki/tls/certs',
        '/etc/pki/ca-trust/extracted/pem',
        '/usr/local/share/ca-certificates',
        '/usr/share/ca-certificates'
    ),

    [Parameter(ParameterSetName = 'Linux')]
    [ValidateNotNullOrEmpty()]
    [string[]]$Extension = @('.crt', '.pem', '.cer')
)

$platform = if ($PSVersionTable.PSEdition -eq 'Desktop' -or $IsWindows) { 'Windows' }
elseif ($IsMacOS) { 'macOS' }
elseif ($IsLinux) { 'Linux' }
else { throw 'This script supports Windows, macOS and Linux.' }

if ($PSCmdlet.ParameterSetName -notin 'Auto', $platform) {
    throw "The selected filters apply to $($PSCmdlet.ParameterSetName). This computer runs $platform."
}

$cutoff = $AsOf.ToUniversalTime()
function Get-ExpiredCertificateRow {
    param($Certificate, [string]$Source, [string]$Store)

    if ($Certificate.NotAfter.ToUniversalTime() -ge $cutoff) { return }
    [pscustomobject]@{
        Platform      = $platform
        Location      = $Source
        Subject       = $Certificate.Subject
        Issuer        = $Certificate.Issuer
        Thumbprint    = $Certificate.Thumbprint
        Serial        = $Certificate.SerialNumber
        NotBefore     = $Certificate.NotBefore
        NotAfter      = $Certificate.NotAfter
        HasPrivateKey = if ($platform -eq 'Windows') { $Certificate.HasPrivateKey }
        # Keep the original source fields for callers that filter or export them.
        StoreLocation = if ($platform -eq 'Windows') { $Store }
        StoreName     = if ($platform -eq 'Windows') { $Source }
        Keychain      = if ($platform -eq 'macOS') { $Source }
        FilePath      = if ($platform -eq 'Linux') { $Source }
    }
}

if ($platform -eq 'Windows') {
    foreach ($store in $StoreLocation) {
        foreach ($name in $StoreName) {
            Get-ChildItem -Path "Cert:\$store\$name" -Recurse -ErrorAction SilentlyContinue |
                Where-Object { -not $_.PSIsContainer -and $_.NotAfter } |
                ForEach-Object {
                    Get-ExpiredCertificateRow $_ ($_.PSParentPath -replace '^.*Certificate::', '') $store
                }
        }
    }
    return
}

if ($platform -eq 'macOS') {
    if ($PSVersionTable.PSVersion -lt [version]'7.1') { throw 'macOS requires PowerShell 7.1 or later.' }
    if (-not (Test-Path -LiteralPath '/usr/bin/security' -PathType Leaf)) { throw 'The macOS security command was not found.' }
    # Omitting the keychain argument searches the user's configured list.
    $keychains = if ($Keychain) { $Keychain } else { '' }
    foreach ($keychainPath in $keychains) {
        $arguments = @('find-certificate', '-a', '-p')
        if ($keychainPath) { $arguments += $keychainPath }
        $source = if ($keychainPath) { $keychainPath } else { 'Default keychains' }
        $pem = (& /usr/bin/security @arguments 2>$null) -join "`n"
        if ($LASTEXITCODE -ne 0) { throw "Could not read certificates from '$source'." }
        foreach ($block in [regex]::Matches($pem, '(?s)-----BEGIN CERTIFICATE-----(.*?)-----END CERTIFICATE-----')) {
            $bytes = [Convert]::FromBase64String($block.Groups[1].Value)
            $certificate = [Security.Cryptography.X509Certificates.X509Certificate2]::new($bytes)
            try { Get-ExpiredCertificateRow $certificate $source }
            finally { $certificate.Dispose() }
        }
    }
    return
}

if ($PSVersionTable.PSVersion -lt [version]'7.5') { throw 'Linux requires PowerShell 7.5 or later.' }
$files = foreach ($directory in $Path) {
    if (Test-Path -LiteralPath $directory -PathType Container) {
        Get-ChildItem -LiteralPath $directory -File -Recurse -ErrorAction SilentlyContinue |
            Where-Object Extension -In $Extension
    }
    elseif ($PSBoundParameters.ContainsKey('Path')) { Write-Warning "Folder '$directory' was not found." }
}

foreach ($file in $files | Sort-Object FullName -CaseSensitive -Unique) {
    $certificates = [Security.Cryptography.X509Certificates.X509Certificate2Collection]::new()
    try {
        $bytes = [IO.File]::ReadAllBytes($file.FullName)
        if ($bytes.Length -and $bytes[0] -eq 0x30) {
            $null = $certificates.Add([Security.Cryptography.X509Certificates.X509CertificateLoader]::LoadCertificate($bytes))
        }
        else {
            $certificates.ImportFromPem([Text.Encoding]::ASCII.GetString($bytes))
            if (-not $certificates.Count) { throw 'No PEM certificate found.' }
        }
        foreach ($certificate in $certificates) { Get-ExpiredCertificateRow $certificate $file.FullName }
    }
    catch { Write-Warning "Unable to read '$($file.FullName)': $($_.Exception.Message)" }
    finally { foreach ($certificate in $certificates) { $certificate.Dispose() } }
}
