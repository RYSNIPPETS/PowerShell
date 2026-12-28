<#
.SYNOPSIS
    Creates certificate on remote pc.
#>

function New-RemoteRDPCertificate {
    <#
        .SYNOPSIS
            Creates a new self-signed certificate on a remote Windows computer and binds it to RDP.
    #>
    [CmdletBinding(DefaultParameterSetName = 'ByComputerName', PositionalBinding = $false)]
    [OutputType([psobject])]
    param (
        [Parameter(Mandatory = $true, ParameterSetName = 'ByComputerName', Position = 0)]
        [ValidateNotNullOrEmpty()]
        [string]$ComputerName,

        [Parameter(Mandatory = $true, ParameterSetName = 'ByPSSession', ValueFromPipeline = $true)]
        [System.Management.Automation.Runspaces.PSSession]$PSSession,

        [Parameter()]
        [ValidateNotNull()]
        [datetime]$ValidUntil = (Get-Date).AddYears(1),

        [Parameter()]
        [ValidateSet('SHA256', 'SHA384', 'SHA512')]
        [string]$HashAlgorithm = 'SHA256',

        [Parameter()]
        [ValidateSet(2048, 4096, 8192, 16384)]
        [int]$KeyLength = 2048,

        [Parameter()]
        [switch]$PassThru,

        [Parameter(DontShow)]
        [switch]$Confirm
    )

    begin {
        $ConfirmPreference = 'None'
        if ($Confirm) { Write-Verbose 'Confirmation is disabled for unattended execution.' }

        $createdSession = $false
        if ($PSBoundParameters.ContainsKey('ComputerName')) {
            $PSSession = New-PSSession -ComputerName $ComputerName
            $createdSession = $true
        }
    }

    process {
        $result = Invoke-Command -Session $PSSession -HideComputerName -ScriptBlock {
            # Without this, a rejected certificate would still be reported as bound.
            $ErrorActionPreference = 'Stop'

            # Remote Desktop rejects certificates whose key uses the legacy SChannel provider, so use the default one.
            $certificateParameters = @{
                Type              = 'SSLServerAuthentication'
                Subject           = "CN=$env:COMPUTERNAME"
                DnsName           = $env:COMPUTERNAME
                FriendlyName      = "$env:COMPUTERNAME RDP"
                KeyAlgorithm      = 'RSA'
                KeyLength         = $using:KeyLength
                KeyExportPolicy   = 'NonExportable'
                HashAlgorithm     = $using:HashAlgorithm
                NotAfter          = $using:ValidUntil
                CertStoreLocation = 'Cert:\LocalMachine\My'
            }
            $certificate = New-SelfSignedCertificate @certificateParameters

            Get-CimInstance -Namespace 'root\cimv2\TerminalServices' -ClassName 'Win32_TSGeneralSetting' -Filter 'TerminalName = "RDP-Tcp"' |
                Set-CimInstance -Property @{ SSLCertificateSHA1Hash = $certificate.Thumbprint }

            [pscustomobject]@{
                ComputerName = $env:COMPUTERNAME
                Thumbprint   = $certificate.Thumbprint
                NotAfter     = $certificate.NotAfter
                Certificate  = $certificate
            }
        }

        if ($PassThru) {
            Write-Output $result -NoEnumerate
        }
    }

    end {
        if ($createdSession -and $PSSession) {
            Remove-PSSession -Session $PSSession
        }
    }
}
