# PowerShell Administration Scripts

A collection of PowerShell scripts for Windows administration, Microsoft cloud services, infrastructure operations, troubleshooting, and cross-platform system management.

The repository currently contains 271 standalone scripts. It is a script library rather than a single PowerShell module, so each script has its own purpose, parameters, prerequisites, and platform requirements.

## Script categories

| Location | Scripts | What they cover |
| --- | ---: | --- |
| [`ActiveDirectory/`](ActiveDirectory/) | 62 | Users and groups, passwords, account lockouts, domain controllers, replication, sites and subnets, OUs, Group Policy, FSMO roles, ADMT preparation, and domain migrations. |
| [`CertManagement/`](CertManagement/) | 13 | Certificate discovery, expiration reporting and cleanup, TLS endpoint checks, certificate requests, imports and exports, and self-signed certificates on Windows, Linux, and macOS. |
| [`Database/`](Database/) | 3 | SQL Server instance, database, and backup discovery. |
| [`DeploymentLicensing/`](DeploymentLicensing/) | 4 | Windows unattended deployment media, KMS activation, and local or remote product-key management. |
| [`DHCP/`](DHCP/) | 3 | DHCP Server installation, configuration, lease reporting, and XML exports. |
| [`DNS/`](DNS/) | 8 | DNS registration and cache operations, zone exports, stale or domain-controller record cleanup, Azure DNS CAA records, and DNS application load-balancing records. |
| [`Entra/`](Entra/) | 3 | Microsoft Entra application permissions, expiring application secrets and certificates, and multifactor authentication coverage. |
| [`FileManagement/`](FileManagement/) | 14 | Text, XML, and CSV operations; directory reports; duplicate detection; batch renaming; and file ownership. |
| [`HyperV/`](HyperV/) | 4 | Hyper-V virtual-machine creation, network adapters, snapshots, and Windows Server 2025 VM provisioning. |
| [`M365/`](M365/) | 18 | Microsoft Graph, Exchange Online, SharePoint Online, Purview, licensing, mailbox auditing and rules, email, recycle-bin cleanup, and Microsoft 365 removal utilities. |
| [`MonitoringDiagnostics/`](MonitoringDiagnostics/) | 8 | Event logs, reliability data, pending reboots, disk-space alerts, HTTP checks, CHKDSK results, and SMTP notifications. |
| [`MultiOS/`](MultiOS/) | 20 | Cross-platform inventory, expired certificate reports, networking, DNS, processes, services, disk information, reboots, cleanup, VPN connectivity, and hardware audits for Windows, Linux, and macOS. |
| [`Networking/`](Networking/) | 13 | Address and adapter configuration, ARP, IPv4 and IPv6 lease operations, bandwidth measurement, geolocation, and TCP utilities. |
| [`PowerShell/`](PowerShell/) | 14 | PowerShell installation, modules, repositories, environment configuration, console customization, and reusable examples. |
| [`RemoteManagement/`](RemoteManagement/) | 15 | WinRM, PowerShell remoting, SSH, RDP, remote file transfer, remote maintenance, and client/server remoting configuration. |
| [`Security/`](Security/) | 23 | Read-only audits of Active Directory, certificate templates, Kerberos and NTLM, LAPS, BitLocker, file shares, services, open ports, logging, and missing patches; secret and risky-code scans for repositories; and hardening settings for BitLocker, UAC, TLS, Windows Firewall, and CredSSP. |
| [`ServicesProcesses/`](ServicesProcesses/) | 10 | Service and process discovery, service-account usage, reporting, resource monitoring, start, stop, and termination operations. |
| [`Sharepoint/`](Sharepoint/) | 2 | SharePoint user and group membership reporting. |
| [`SystemConfiguration/`](SystemConfiguration/) | 9 | Registry inspection, storage and hibernation configuration, WMI repair, NTP, reboot, and local computer settings. |
| [`SystemInventory/`](SystemInventory/) | 6 | Computer, BIOS, motherboard, driver, and installed-software inventory. |
| [`UserManagement/`](UserManagement/) | 5 | Local administrators, user profiles, shell-folder redirection, and logged-on session discovery. |
| [`WindowsFeatures/`](WindowsFeatures/) | 6 | Windows Server role and feature discovery, installation, and removal, including RSAT and File Services. |
| [`WindowsUpdate/`](WindowsUpdate/) | 7 | Update history, hotfix searches, patch installation, Windows Update enable/disable operations, and component reset. |
| Repository root | 1 | Repository-wide PSScriptAnalyzer entry point and its settings file. |

### Repository organization

Scripts are grouped by administrative purpose rather than only by operating system or execution method. The repository root is reserved for documentation, repository configuration, and the repository-wide `PSScriptAnalyzer.ps1` entry point. Companion data files, such as `Networking/GeoLocate.json`, are stored beside the scripts that consume them.

## Requirements and compatibility

Requirements vary by script:

- The scripts were checked with the PowerShell 7.7.0 parser and PSScriptAnalyzer 1.25.0. Runtime requirements depend on the script and target.
- Windows administration scripts may require an elevated session and Windows-only modules, roles, or compatibility components.
- The MultiOS directory covers Windows, Linux, and macOS. Check individual script prerequisites. RebootFromTextFile requires a Windows controller with WSMan remoting.
- Add2Domain, Add2Workgroup, Move2NewDomain, and ComputerTrustRelationship use local Windows PowerShell 5.1 commands when launched from PowerShell 7 on Windows.
- Some scripts require Windows roles or tools such as Active Directory Domain Services, DNS Server, Hyper-V, RSAT, or SQL Server tooling.
- Microsoft 365 scripts may require modules such as Microsoft Graph, ExchangeOnlineManagement, PnP.PowerShell, or PartnerCenter, along with the appropriate tenant permissions.
- Certificate scripts for Linux or macOS may rely on native tools such as `openssl` or `security`.

Review the comment-based help and source of an individual script before running it. Compatibility is documented per script where available.

### List expired certificates

[`MultiOS/CertGetExpired.ps1`](MultiOS/CertGetExpired.ps1) replaces the three OS-specific expiration reports. Update existing jobs to call this path with named parameters. It is read-only. Run it without arguments to use the current operating system’s default search locations.

```powershell
./MultiOS/CertGetExpired.ps1 | Format-Table Subject, NotAfter, Location
```

| Platform | Default search | Optional filters |
| --- | --- | --- |
| Windows | Current user and local machine certificate stores | `-StoreLocation`, `-StoreName` |
| macOS | Default keychain search list | `-Keychain` |
| Linux | Existing system and local certificate folders | `-Path`, `-Extension` |

Use `-AsOf` on any platform to list certificates that expired before a specific time. The report keeps the previous platform-specific fields and includes `Platform` and `Location` on every row. Private key status is available only on Windows. The script uses the Windows Certificate provider, PowerShell 7.1 or later with `security` on macOS, and PowerShell 7.5 or later on Linux.

## Unattended use

Invoke snippets with the call operator and supply required parameters from the calling script. Start scheduled PowerShell jobs with `pwsh -NoProfile -NonInteractive` so a missing mandatory argument causes a binding error. Run under an identity with the required permissions. Cloud scripts accept an authorized session or application credentials as documented in each script. Use `-Interactive` only when deliberately opening a supported selection interface.

Scripts execute the selected operation directly. They no longer expose `-WhatIf`. The legacy `-Confirm` switch on previously confirmable operations is accepted and ignored. Action switches such as `-Delete` or `-Install` still select the operation. Errors remain available to the caller.

### Defaults and unattended inputs

- `ActiveDirectory/ADPasswordPolicy.ps1` applies the full policy. The maximum password age is 180 days. It remembers nine passwords and locks accounts for 30 minutes after five failed attempts in 20 minutes. Reversible password storage is disabled unless you pass `-ReversibleEncryptionEnabled $true`.
- `FileManagement/EditTextFile.ps1` keeps a timestamped backup and asks before converting non-UTF-8 files. For unattended conversion, specify `-ConvertToUtf8` and set `-SourceEncoding` when needed. For unmarked files, automatic detection tries UTF-8 before proposing Windows-1252.
- `CertManagement/CertDeleteExpired_Linux.ps1 -Delete` follows symlinks to expired certificate files, even outside the search path. It skips bundles and files with additional data.
- The Graph writers in `M365` check the tenant ID and `-ExpectedAccount` when reusing an existing session. Use the signed-in user name or `app:<client-id>`. Certificate sign-ins derive the account from the application ID. Review the deleted objects in `RecycleBinRemove.ps1` before choosing `-ItemId` or `-All`.
- `WindowsUpdate/WindowsUpdate.ps1 -MicrosoftUpdate` registers Microsoft Update without prompting. Registration persists after a scan.
- `RemoteManagement/FileCopy2RemotePC.ps1` requires `-Force` to overwrite an existing file at the exact destination path.

## Repository validation

Install the current PSScriptAnalyzer release, then run the repository checks from its root:

```powershell
Install-PSResource PSScriptAnalyzer -Scope CurrentUser

# Syntax: parse every script without executing it.
$parseErrors = Get-ChildItem -Recurse -Filter *.ps1 | ForEach-Object {
    $tokens = $null
    $errors = $null
    [void][System.Management.Automation.Language.Parser]::ParseFile(
        $_.FullName,
        [ref]$tokens,
        [ref]$errors
    )
    $errors
}
if ($parseErrors) { $parseErrors; throw 'PowerShell parser validation failed.' }

# Correctness and style rules for this script collection.
Invoke-ScriptAnalyzer -Path . -Recurse -Settings ./PSScriptAnalyzerSettings.psd1

# Formatting check (reports files whose current text differs from Invoke-Formatter output).
Get-ChildItem -Recurse -Filter *.ps1 | Where-Object {
    $content = Get-Content -LiteralPath $_.FullName -Raw
    (Invoke-Formatter -ScriptDefinition $content) -cne $content
}
```

## Getting started

Clone the repository:

```powershell
git clone https://github.com/RYSNIPPETS/PowerShell.git
Set-Location ./PowerShell
```

Inspect a script's help before using it:

```powershell
Get-Help ./SystemInventory/GetComputerInfo.ps1 -Full
```

Run a script from the repository directory:

```powershell
./SystemInventory/GetComputerInfo.ps1
```

On Linux or macOS, invoke cross-platform scripts with `pwsh` when necessary:

```powershell
pwsh ./MultiOS/GetSysInfo.ps1
```

## Important safety notice

Many scripts can change operating-system, directory-service, network, certificate, or cloud-tenant configuration. Before using a script in production:

1. Read the complete script and verify its parameters and prerequisites.
2. Test it in a non-production environment.
3. Use the least-privileged account appropriate for the task.
4. Supply required arguments, credentials, and explicit action switches before starting an unattended run.
5. Back up relevant systems or configuration before destructive operations.

Do not store passwords, access tokens, private keys, certificates, tenant identifiers, or other secrets in scripts or commit them to the repository.
