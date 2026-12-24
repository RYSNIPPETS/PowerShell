<#
.SYNOPSIS
    Checks the TLS certificates that servers present, and warns before they expire.
.DESCRIPTION
    Connects to each server and reads its certificate. Runs on Windows, Linux and macOS. Status is one of:
      Valid        Trusted, matches the name and does not expire soon.
      Expiring     Expires within -WarningDays.
      Expired      Has expired, or is not valid yet.
      NotTrusted   This computer does not trust the issuer, or the chain has another problem. See Problems.
      WrongName    The certificate does not cover the server name that was used.
      Unreachable  No TLS connection. See Problems.

    Public certificates now last 200 days at most, and 100 days from March 2027, so renewals must be automatic.
    LifetimeDays shows the total lifetime. Revocation is not checked. Services that start without encryption and
    switch later, such as SMTP on port 25 or 587, are not supported.
.PARAMETER Endpoint
    Server names, with an optional port, such as www.contoso.com, ldap.contoso.com:636 or [2001:db8::1]:8443.
.EXAMPLE
    ./CertCheckRemoteEndpoint.ps1 -Endpoint www.contoso.com, ldap.contoso.com:636
.EXAMPLE
    Get-Content ./endpoints.txt | ./CertCheckRemoteEndpoint.ps1 -WarningDays 14 | Where-Object Status -NE 'Valid'
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory, ValueFromPipeline)]
    [ValidateNotNullOrEmpty()]
    [string[]]$Endpoint,

    # Used when an endpoint does not include a port.
    [ValidateRange(1, 65535)]
    [int]$Port = 443,

    [ValidateRange(0, 3650)]
    [int]$WarningDays = 30,

    [ValidateRange(1, 300)]
    [int]$TimeoutSeconds = 10
)

process {
    foreach ($item in $Endpoint) {
        $target = $item.Trim() -replace '^https://' -replace '/.*$'
        $name = $target
        $targetPort = $Port
        if ($target -match '^\[([^\]]+)\](?::(\d+))?$' -or $target -match '^([^:]+):(\d+)$') {
            $name = $Matches[1]
            if ($Matches[2]) { $targetPort = [int]$Matches[2] }
        }

        $row = [ordered]@{
            Endpoint = "$($name -match ':' ? "[$name]" : $name):$targetPort"; Status = 'Unreachable'; DaysRemaining = $null; Expires = $null; Subject = $null; DnsName = @()
            Issuer = $null; LifetimeDays = $null; Protocol = $null; Thumbprint = $null; Problems = @()
        }
        $client = [Net.Sockets.TcpClient]::new()
        $stream = $null
        try {
            if (-not $client.ConnectAsync($name, $targetPort).Wait($TimeoutSeconds * 1000)) { throw "No connection within $TimeoutSeconds seconds." }
            $client.ReceiveTimeout = $client.SendTimeout = $TimeoutSeconds * 1000

            # The certificate is only read here. No data is sent, so accepting an untrusted one is safe.
            $seen = @{ Policy = $null; Certificate = $null; Chain = @() }
            $callback = {
                param($origin, $certificate, $chain, $policyErrors)
                $null = $origin
                $seen.Policy = [string]$policyErrors
                if ($certificate) { $seen.Certificate = [Security.Cryptography.X509Certificates.X509Certificate2]::new($certificate) }
                if ($chain) { $seen.Chain = @($chain.ChainStatus | ForEach-Object { [string]$_.Status }) }
                $true
            }.GetNewClosure()
            $stream = [Net.Security.SslStream]::new($client.GetStream(), $false, $callback)
            $stream.AuthenticateAsClient($name)

            $certificate = $seen.Certificate
            $now = Get-Date
            $row.DaysRemaining = [Math]::Floor(($certificate.NotAfter - $now).TotalDays)
            $row.Expires = $certificate.NotAfter
            $row.Subject = $certificate.Subject
            $row.DnsName = @($certificate.Extensions | Where-Object { $_ -is [Security.Cryptography.X509Certificates.X509SubjectAlternativeNameExtension] } | ForEach-Object { $_.EnumerateDnsNames() })
            $row.Issuer = $certificate.Issuer
            $row.LifetimeDays = [Math]::Round(($certificate.NotAfter - $certificate.NotBefore).TotalDays)
            $row.Protocol = [string]$stream.SslProtocol
            $row.Thumbprint = $certificate.Thumbprint
            $row.Problems = @(
                if ($seen.Policy -match 'NameMismatch') { 'NameMismatch' }
                $seen.Chain | Select-Object -Unique
            )
            $row.Status = if ($certificate.NotAfter -lt $now -or $certificate.NotBefore -gt $now) { 'Expired' }
            elseif ($seen.Policy -match 'NameMismatch') { 'WrongName' }
            elseif ($seen.Policy -match 'ChainErrors') { 'NotTrusted' }
            elseif ($row.DaysRemaining -le $WarningDays) { 'Expiring' }
            else { 'Valid' }
        }
        catch { $row.Problems = @($_.Exception.GetBaseException().Message) }
        finally {
            if ($stream) { $stream.Dispose() }
            $client.Dispose()
        }
        [pscustomobject]$row
    }
}
