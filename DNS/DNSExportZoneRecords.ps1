<#
.SYNOPSIS
    Exports DNS zone records.
#>

[CmdletBinding()]
param(
    [string]$ComputerName = $env:COMPUTERNAME,

    [string]$OutputPath = (Join-Path -Path $PWD -ChildPath 'DNSRecords.csv'),
    [switch]$ShowGridView
)

$results = foreach ($zone in Get-DnsServerZone -ComputerName $ComputerName) {
    foreach ($record in Get-DnsServerResourceRecord -ComputerName $ComputerName -ZoneName $zone.ZoneName) {
        $data = @($record.RecordData.CimInstanceProperties | Where-Object { $null -ne $_.Value })
        [pscustomobject]@{
            ZoneName   = $zone.ZoneName
            HostName   = $record.HostName
            RecordType = $record.RecordType
            RecordData = if ($data.Count -eq 1) { "$($data[0].Value)" } else { @($data | ForEach-Object { "$($_.Name)=$($_.Value)" }) -join '; ' }
        }
    }
}

if ($ShowGridView) {
    if (Get-Command -Name Out-GridView -ErrorAction SilentlyContinue) {
        $results | Out-GridView -Title 'DNS Zone Records'
    }
    else {
        Write-Warning 'Out-GridView is not available in this session. Skipping the grid view display.'
    }
}

$results | Export-Csv -LiteralPath $OutputPath -Encoding utf8NoBOM
$results
