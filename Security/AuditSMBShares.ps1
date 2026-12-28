<#
.SYNOPSIS
    Finds file shares open to ordinary users and weak SMB server settings.
.DESCRIPTION
    Issues are:
      SMB1Enabled         The server accepts SMBv1, which is obsolete and unsafe.
      SigningNotRequired  The server accepts unsigned connections, which allows relay attacks.
      OpenWrite           Ordinary users can change files in the share.
      OpenRead            Ordinary users can read files in the share. This is often intended.

    A share is open only if both the share permissions and the folder permissions allow it. Only the top folder is
    checked, and only Allow entries for Everyone, Anonymous, Authenticated Users, Interactive, Network, Users,
    Guests, Domain Users and Domain Guests. Built-in administrative shares such as C$ are left out. NETLOGON and
    SYSVOL on domain controllers are readable by design.

    Encrypted shows whether the share or the server requires SMB encryption. Requires elevation. Remote computers
    are queried through PowerShell remoting. This script changes nothing.
.EXAMPLE
    ./AuditSMBShares.ps1
.EXAMPLE
    ./AuditSMBShares.ps1 -ComputerName fs01, fs02 | Where-Object Issue -NE 'OpenRead'
.LINK
    https://learn.microsoft.com/windows-server/storage/file-server/smb-signing-overview
#>

[CmdletBinding()]
param(
    [Parameter(ValueFromPipeline, ValueFromPipelineByPropertyName)]
    [Alias('Name')]
    [string[]]$ComputerName = 'localhost',

    [pscredential]$Credential
)

begin {
    if (-not $IsWindows) { throw 'This script requires Windows.' }

    # Remote computers run this block in Windows PowerShell 5.1.
    $checkScript = {
        # Returns the ordinary identities that can read or write, from a list of allowed identities and rights.
        function Get-OpenAccess {
            param([object[]]$Entry)
            $access = @{ Read = @(); Write = @() }
            foreach ($item in $Entry) {
                $sid = [string]$item.Sid
                if ($sid -notin 'S-1-1-0', 'S-1-5-2', 'S-1-5-4', 'S-1-5-7', 'S-1-5-11', 'S-1-5-32-545', 'S-1-5-32-546' -and $sid -notmatch '^S-1-5-21-[\d-]+-(?:513|514)$') { continue }
                $name = try { $item.Sid.Translate([Security.Principal.NTAccount]).Value } catch { $sid }
                # Read data, generic read or generic all.
                if ($item.Rights -band 0x90000001) { $access.Read += $name }
                # Write data, append data, change permissions, take ownership, generic write or generic all.
                if ($item.Rights -band 0x500C0006) { $access.Write += $name }
            }
            $access
        }

        $server = Get-SmbServerConfiguration -ErrorAction Stop
        if ($server.EnableSMB1Protocol) { [pscustomobject]@{ Issue = 'SMB1Enabled'; Severity = 'High'; Share = $null; Path = $null; ShareAccess = @(); FolderAccess = @(); Encrypted = [bool]$server.EncryptData } }
        if (-not $server.RequireSecuritySignature) { [pscustomobject]@{ Issue = 'SigningNotRequired'; Severity = 'Medium'; Share = $null; Path = $null; ShareAccess = @(); FolderAccess = @(); Encrypted = [bool]$server.EncryptData } }

        foreach ($share in Get-SmbShare -ErrorAction Stop | Where-Object { -not $_.Special -and [string]$_.ShareType -eq 'FileSystemDirectory' }) {
            try {
                $descriptor = New-Object -TypeName Security.AccessControl.RawSecurityDescriptor -ArgumentList $share.SecurityDescriptor
                $shareAccess = Get-OpenAccess -Entry @($descriptor.DiscretionaryAcl | Where-Object { $_.AceType -eq 'AccessAllowed' } |
                        ForEach-Object { [pscustomobject]@{ Sid = $_.SecurityIdentifier; Rights = [long]$_.AccessMask -band 0xFFFFFFFFL } })
                $acl = Get-Acl -LiteralPath $share.Path -ErrorAction Stop
                $folderAccess = Get-OpenAccess -Entry @($acl.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) |
                        Where-Object { $_.AccessControlType -eq 'Allow' -and [string]$_.PropagationFlags -notmatch 'InheritOnly' } |
                        ForEach-Object { [pscustomobject]@{ Sid = $_.IdentityReference; Rights = [long]$_.FileSystemRights -band 0xFFFFFFFFL } })
            }
            catch { Write-Warning "$env:COMPUTERNAME share $($share.Name): $($_.Exception.Message)"; continue }

            $level = if ($shareAccess.Write.Count -and $folderAccess.Write.Count) { 'Write' } elseif ($shareAccess.Read.Count -and $folderAccess.Read.Count) { 'Read' } else { continue }
            [pscustomobject]@{
                Issue        = "Open$level"
                Severity     = if ($level -eq 'Write') { 'High' } else { 'Low' }
                Share        = $share.Name
                Path         = $share.Path
                ShareAccess  = @($shareAccess[$level] | Select-Object -Unique)
                FolderAccess = @($folderAccess[$level] | Select-Object -Unique)
                Encrypted    = [bool]($share.EncryptData -or $server.EncryptData)
            }
        }
    }
}

process {
    foreach ($computer in $ComputerName) {
        $isLocal = $computer -in '.', 'localhost', $env:COMPUTERNAME
        $label = if ($isLocal) { $env:COMPUTERNAME } else { $computer }
        try {
            $results = if ($isLocal) { & $checkScript }
            else {
                $parameters = @{ ComputerName = $computer; ScriptBlock = $checkScript; ErrorAction = 'Stop' }
                if ($Credential) { $parameters.Credential = $Credential }
                Invoke-Command @parameters
            }
            $results | Select-Object @{ Name = 'ComputerName'; Expression = { $label } }, Issue, Severity, Share, Path, ShareAccess, FolderAccess, Encrypted
        }
        catch { Write-Error "$label could not be checked: $($_.Exception.Message)" }
    }
}
