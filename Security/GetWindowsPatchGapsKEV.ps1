<#
.SYNOPSIS
    Lists known exploited Windows vulnerabilities that a computer is not yet patched against.
.DESCRIPTION
    Compares the Windows build and update revision with the fixed builds in Microsoft's security update data, and
    keeps the vulnerabilities in CISA's Known Exploited Vulnerabilities catalog. The result is a short list of
    what to patch first.

    Status is Exposed for each vulnerability, or a single NoKnownGap or Unknown row for a computer. Error says when
    a build no longer gets fixes. Only Windows itself is checked, not Office, Exchange or other products.
    Vulnerabilities fixed before the -Months period are not checked. A fix that also needs a manual setting is
    reported as patched. Update can name a hotpatch. Any later cumulative update also contains the fix.

    Reading a year of Microsoft's data takes about a minute.

    The computer that runs this script needs internet access to CISA and Microsoft. The computers it checks do
    not. -OSVersion checks a build without contacting any computer, on Windows, Linux or macOS. This script
    changes nothing.
.PARAMETER OSVersion
    Full Windows version, such as 10.0.26100.4652. The winver command shows the last two parts.
.PARAMETER WindowsServer
    The versions in -OSVersion are Windows Server. Client and server editions can share a build number but have
    different fixed revisions.
.PARAMETER KevSource
    Address or file path of the CISA catalog in JSON format.
.EXAMPLE
    ./GetWindowsPatchGapsKEV.ps1
.EXAMPLE
    ./GetWindowsPatchGapsKEV.ps1 -ComputerName (Get-Content ./servers.txt) | Sort-Object DueDate
.EXAMPLE
    ./GetWindowsPatchGapsKEV.ps1 -OSVersion 10.0.26100.4652
.LINK
    https://www.cisa.gov/known-exploited-vulnerabilities-catalog
#>

[CmdletBinding(DefaultParameterSetName = 'Computer')]
param(
    [Parameter(ParameterSetName = 'Computer', ValueFromPipeline, ValueFromPipelineByPropertyName)]
    [Alias('Name')]
    [string[]]$ComputerName = 'localhost',

    [Parameter(ParameterSetName = 'Computer')]
    [pscredential]$Credential,

    [Parameter(Mandatory, ParameterSetName = 'Version')]
    [ValidatePattern('^\d+\.\d+\.\d+\.\d+$')]
    [string[]]$OSVersion,

    [Parameter(ParameterSetName = 'Version')]
    [switch]$WindowsServer,

    [ValidateRange(1, 60)]
    [int]$Months = 12,

    [ValidateNotNullOrEmpty()]
    [string]$KevSource = 'https://www.cisa.gov/sites/default/files/feeds/known_exploited_vulnerabilities.json'
)

begin {
    if ($PSCmdlet.ParameterSetName -eq 'Computer' -and -not $IsWindows) { throw 'This script requires Windows, unless -OSVersion is used.' }

    $catalog = if ($KevSource -match '^https?://') { Invoke-RestMethod -Uri $KevSource -ErrorAction Stop }
    else { Get-Content -LiteralPath $KevSource -Raw -ErrorAction Stop | ConvertFrom-Json }
    $exploited = @{}
    foreach ($entry in $catalog.vulnerabilities) {
        if ($entry.vendorProject -eq 'Microsoft') { $exploited[$entry.cveID] = $entry }
    }
    if (-not $exploited.Count) { throw "No Microsoft entries were found in $KevSource." }

    $api = 'https://api.msrc.microsoft.com/cvrf/v3.0'
    $headers = @{ Accept = 'application/json' }
    $oldest = [datetime]::UtcNow.AddMonths(-$Months)
    $releases = @((Invoke-RestMethod -Uri "$api/updates" -Headers $headers -ErrorAction Stop).value |
            Where-Object { $_.ID -match '^\d{4}-[A-Za-z]{3}$' -and [datetime]$_.InitialReleaseDate -ge $oldest } |
            Sort-Object { [datetime]$_.InitialReleaseDate } -Descending)
    if (-not $releases.Count) { throw 'Microsoft returned no security releases for the requested period.' }

    # Edition and build, such as Server 10.0.26100, then vulnerability, then the lowest fixed revision.
    $fixes = @{}
    # Builds that were fixed in the newest release. The others no longer get updates.
    $supported = [Collections.Generic.HashSet[string]]::new()
    $newest = $null
    $done = 0
    foreach ($release in $releases) {
        Write-Progress -Activity 'Reading Microsoft security releases' -Status $release.ID -PercentComplete (100 * $done++ / $releases.Count)
        $document = Invoke-RestMethod -Uri "$api/cvrf/$($release.ID)" -Headers $headers -ErrorAction Stop
        $products = @{}
        foreach ($product in $document.ProductTree.FullProductName) { $products[[string]$product.ProductID] = [string]$product.Value }
        if (-not $supported.Count) {
            $newest = $release.ID
            foreach ($remediation in $document.Vulnerability.Remediations) {
                foreach ($fixedBuild in $remediation.FixedBuild) {
                    if ($fixedBuild -notmatch '^(\d+\.\d+\.\d{4,5})\.\d+$') { continue }
                    foreach ($product in $remediation.ProductID) {
                        $name = $products[[string]$product]
                        if ($name -like 'Windows*') { $null = $supported.Add("$(if ($name -like 'Windows Server*') { 'Server' } else { 'Client' }) $($Matches[1])") }
                    }
                }
            }
        }
        foreach ($vulnerability in $document.Vulnerability) {
            if (-not $exploited.ContainsKey([string]$vulnerability.CVE)) { continue }
            foreach ($remediation in $vulnerability.Remediations) {
                foreach ($fixedBuild in $remediation.FixedBuild) {
                    if ($fixedBuild -notmatch '^(\d+\.\d+\.\d{4,5})\.(\d+)$') { continue }
                    $build = $Matches[1]
                    $revision = [int]$Matches[2]
                    $names = @($remediation.ProductID | ForEach-Object { $products[[string]$_] } | Where-Object { $_ -like 'Windows*' })
                    foreach ($edition in $names | ForEach-Object { if ($_ -like 'Windows Server*') { 'Server' } else { 'Client' } } | Select-Object -Unique) {
                        $key = "$edition $build"
                        if (-not $fixes.ContainsKey($key)) { $fixes[$key] = @{} }
                        # Hotpatch and standard updates have different revisions. The lower one already contains the fix.
                        $known = $fixes[$key][$vulnerability.CVE]
                        if (-not $known -or $revision -lt $known.Revision) {
                            $fixes[$key][$vulnerability.CVE] = [pscustomobject]@{ Revision = $revision; Update = [string]$remediation.Description.Value }
                        }
                    }
                }
            }
        }
    }
    Write-Progress -Activity 'Reading Microsoft security releases' -Completed

    # Remote computers run this block in Windows PowerShell 5.1.
    $versionScript = {
        $current = Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -ErrorAction Stop
        $prefix = if ($null -ne $current.CurrentMajorVersionNumber) { "$($current.CurrentMajorVersionNumber).$($current.CurrentMinorVersionNumber)" } else { $current.CurrentVersion }
        [pscustomobject]@{ Version = "$prefix.$($current.CurrentBuildNumber).$($current.UBR)"; IsServer = $current.InstallationType -like 'Server*' }
    }

    function Compare-Build {
        param([string]$Computer, [string]$Version, [bool]$IsServer, [string]$Failure)

        $row = [ordered]@{
            ComputerName = $Computer; OSVersion = $Version; Status = 'Unknown'; CVE = $null; Name = $null; FixedBuild = $null
            Update = $null; DateAdded = $null; DueDate = $null; Ransomware = $null; Error = $Failure
        }
        if ($Failure) { return [pscustomobject]$row }
        if ($Version -notmatch '^(\d+\.\d+\.\d+)\.(\d+)$') { $row.Error = 'The Windows version could not be read.'; return [pscustomobject]$row }
        $build = $Matches[1]
        $revision = [int]$Matches[2]
        $key = "$(if ($IsServer) { 'Server' } else { 'Client' }) $build"
        if (-not $fixes.ContainsKey($key)) {
            $row.Error = "Microsoft's data has no matching fixes for $key. It may be out of support."
            return [pscustomobject]$row
        }

        if (-not $supported.Contains($key)) { $row.Error = "This build got no fixes in the $newest release. It may be out of support, so newer gaps are unknown." }

        $gaps = @($fixes[$key].GetEnumerator() | Where-Object { $_.Value.Revision -gt $revision })
        if (-not $gaps.Count) {
            if (-not $row.Error) { $row.Status = 'NoKnownGap' }
            return [pscustomobject]$row
        }
        foreach ($gap in $gaps | Sort-Object { $exploited[$_.Key].dueDate }, Key) {
            $entry = $exploited[$gap.Key]
            $row.Status = 'Exposed'
            $row.CVE = $gap.Key
            $row.Name = $entry.vulnerabilityName
            $row.FixedBuild = "$build.$($gap.Value.Revision)"
            $row.Update = if ($gap.Value.Update -match '^\d+$') { "KB$($gap.Value.Update)" } else { $gap.Value.Update }
            $row.DateAdded = [datetime]$entry.dateAdded
            $row.DueDate = [datetime]$entry.dueDate
            $row.Ransomware = $entry.knownRansomwareCampaignUse -eq 'Known'
            [pscustomobject]$row
        }
    }
}

process {
    if ($PSCmdlet.ParameterSetName -eq 'Version') {
        foreach ($version in $OSVersion) { Compare-Build -Version $version -IsServer $WindowsServer }
        return
    }
    foreach ($computer in $ComputerName) {
        $isLocal = $computer -in '.', 'localhost', $env:COMPUTERNAME
        $label = if ($isLocal) { $env:COMPUTERNAME } else { $computer }
        try {
            $system = if ($isLocal) { & $versionScript }
            else {
                $parameters = @{ ComputerName = $computer; ScriptBlock = $versionScript; ErrorAction = 'Stop' }
                if ($Credential) { $parameters.Credential = $Credential }
                Invoke-Command @parameters
            }
            Compare-Build -Computer $label -Version $system.Version -IsServer $system.IsServer
        }
        catch { Compare-Build -Computer $label -Failure $_.Exception.Message }
    }
}
