#Requires -Version 7.4

<#
.SYNOPSIS
    Reports Azure usage costs for the last 14 UTC dates or a specified number of days.
.DESCRIPTION
    Includes today. Cost data can lag and the current day is usually incomplete.
    Requires Az.Accounts and Cost Management query access to the selected subscription.
.EXAMPLE
    ./GetDailyCosts.ps1 -Days 7 -OutputFormat Tsv
#>
[CmdletBinding()]
param(
    [ValidateRange(1, [int]::MaxValue)]
    [int]$Days = 14,

    [Alias('Output')]
    [ValidateSet('Object', 'Table', 'Json', 'Tsv')]
    [string]$OutputFormat = 'Object'
)

$ErrorActionPreference = 'Stop'

function Get-AzureScriptContext {
    param([string[]]$Modules = @())

    foreach ($moduleName in (@('Az.Accounts') + $Modules)) {
        if (-not (Get-Module -Name $moduleName -ListAvailable)) {
            throw "Missing $moduleName. Install it with Install-PSResource $moduleName -Scope CurrentUser."
        }
    }

    $context = Get-AzContext -ErrorAction Stop
    if (-not ($context.Account.Id -and $context.Tenant.Id -and $context.Subscription.Id)) {
        throw 'Sign in with Connect-AzAccount and select a subscription with Set-AzContext -SubscriptionId <id>.'
    }
    return $context
}

function Write-AzureReport {
    param(
        [Parameter(Mandatory)]
        [AllowEmptyCollection()]
        [object[]]$Rows,

        [ValidateSet('Object', 'Table', 'Json', 'Tsv')]
        [string]$OutputFormat = 'Object'
    )

    switch ($OutputFormat) {
        'Object' { $Rows }
        'Table' { $Rows | Format-Table -AutoSize -Wrap }
        'Json' { ConvertTo-Json -InputObject $Rows -Depth 10 -EnumsAsStrings }
        'Tsv' { $Rows | ConvertTo-Csv -Delimiter "`t" -NoTypeInformation -UseQuotes AsNeeded }
    }
}

function Invoke-AzureResourceRequest {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][string]$Path,
        [string]$Payload
    )

    # A continuation URL may be absolute. Keep authentication on this cloud's ARM endpoint.
    $endpoint = [uri]$Context.Environment.ResourceManagerUrl
    $uri = [uri]::new($endpoint, $Path)
    if ($uri.Scheme -ne 'https' -or $uri.Authority -ne $endpoint.Authority -or $uri.UserInfo) {
        throw 'Unexpected Azure Resource Manager endpoint.'
    }

    $request = @{ Path = $uri.PathAndQuery; Method = 'GET'; DefaultProfile = $Context }
    if ($Payload) {
        $request.Method = 'POST'
        $request.Payload = $Payload
    }
    $response = Invoke-AzRestMethod @request -ErrorAction Stop
    if ($response.StatusCode -eq 204) { return }
    if ($response.StatusCode -ne 200) {
        $detail = ($response.Content | ConvertFrom-Json -ErrorAction SilentlyContinue).error.message
        throw "Azure Resource Manager returned HTTP $($response.StatusCode) for $($uri.AbsolutePath). $detail"
    }
    $response.Content | ConvertFrom-Json -Depth 100
}

function Get-AzureCostRow {
    param(
        [Parameter(Mandatory)]$Context,
        [Parameter(Mandatory)][datetime]$Start,
        [Parameter(Mandatory)][datetime]$End,
        [Parameter(Mandatory)][ValidateSet('UsageDate', 'ServiceName')][string]$Dimension
    )

    $periodStart = $Start.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)
    $periodEnd = $End.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)
    $dataset = @{
        granularity = 'Daily'
        aggregation = @{ totalCost = @{ name = 'PreTaxCost'; function = 'Sum' } }
    }
    if ($Dimension -eq 'ServiceName') {
        $dataset.granularity = 'None'
        $dataset.grouping = @(@{ type = 'Dimension'; name = 'ServiceName' })
    }
    $body = @{
        type       = 'Usage'
        timeframe  = 'Custom'
        timePeriod = @{ from = "${periodStart}T00:00:00Z"; to = "${periodEnd}T23:59:59Z" }
        dataset    = $dataset
    } | ConvertTo-Json -Depth 6

    $path = "/subscriptions/$($Context.Subscription.Id)/providers/Microsoft.CostManagement/query?api-version=2025-03-01"
    while ($path) {
        $page = Invoke-AzureResourceRequest -Context $Context -Path $path -Payload $body
        if ($null -eq $page) { return } # HTTP 204, no cost data
        $result = $page.properties
        $columns = @{}
        for ($i = 0; $i -lt $result.columns.Count; $i++) {
            $columns[$result.columns[$i].name] = $i
        }
        foreach ($name in $Dimension, 'PreTaxCost', 'Currency') {
            if (-not $columns.ContainsKey($name)) { throw "Missing Cost Management column '$name'." }
        }
        foreach ($row in $result.rows) {
            $value = $row[$columns[$Dimension]]
            $amount = $row[$columns.PreTaxCost]
            $currency = $row[$columns.Currency]
            if ($Dimension -eq 'UsageDate') {
                $date = [datetime]::ParseExact([string]$value, 'yyyyMMdd', [cultureinfo]::InvariantCulture)
                [pscustomobject]@{
                    Date     = $date.ToString('yyyy-MM-dd', [cultureinfo]::InvariantCulture)
                    Amount   = $amount
                    Currency = $currency
                }
            }
            else {
                [pscustomobject]@{
                    Service     = $value
                    Amount      = $amount
                    Currency    = $currency
                    PeriodStart = $periodStart
                    PeriodEnd   = $periodEnd
                }
            }
        }
        $path = $result.nextLink
    }
}

$context = Get-AzureScriptContext
$today = [datetime]::UtcNow.Date
$rows = @(Get-AzureCostRow -Context $context -Start $today.AddDays(1 - $Days) -End $today -Dimension UsageDate)
Write-AzureReport -Rows $rows -OutputFormat $OutputFormat
