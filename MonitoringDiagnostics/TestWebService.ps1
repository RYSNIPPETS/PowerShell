<#
.SYNOPSIS
    Tests HTTP endpoints and returns status information.
#>

[CmdletBinding()]
param(
    [Parameter(Mandatory, ValueFromPipeline)]
    [uri[]]$Uri,

    [ValidateRange(1, 300)]
    [int]$TimeoutSeconds = 30
)

process {
    foreach ($endpoint in $Uri) {
        $stopwatch = [Diagnostics.Stopwatch]::StartNew()
        try {
            $response = Invoke-WebRequest -Uri $endpoint -Method Head -TimeoutSec $TimeoutSeconds -ErrorAction Stop
            [pscustomobject]@{
                Uri          = $endpoint
                IsReachable  = $true
                StatusCode   = [int]$response.StatusCode
                Status       = $response.StatusDescription
                ElapsedMs    = $stopwatch.ElapsedMilliseconds
                ErrorMessage = $null
            }
        }
        catch {
            # HTTP errors such as 404 carry a response. Connection failures do not.
            $failure = $_.Exception.Response
            [pscustomobject]@{
                Uri          = $endpoint
                IsReachable  = $false
                StatusCode   = if ($failure) { [int]$failure.StatusCode }
                Status       = $failure.ReasonPhrase
                ElapsedMs    = $stopwatch.ElapsedMilliseconds
                ErrorMessage = $_.Exception.Message
            }
        }
        finally {
            $stopwatch.Stop()
        }
    }
}
