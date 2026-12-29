# PowerShell Administration Scripts

A collection of PowerShell scripts for Windows administration, Microsoft cloud services, infrastructure operations, troubleshooting, and cross-platform system management.

The repository contains 293 PowerShell files. Each administration snippet includes the functions it needs. Copy the file you want and check its help for required modules, tools and inputs.

## Script categories

| Location | Scripts | What they cover |
| --- | ---: | --- |
| [`ActiveDirectory/`](ActiveDirectory/) | 62 | Users and groups, passwords, account lockouts, domain controllers, replication, sites and subnets, OUs, Group Policy, FSMO roles, ADMT preparation, and domain migrations. |
| [`Azure/`](Azure/) | 24 | 23 standalone scripts for Azure inventory, costs, Functions, access reviews, monitoring, networking, SQL, storage and VM operations, plus an offline check. |
| [`CertManagement/`](CertManagement/) | 10 | Certificate discovery, expiration reporting, TLS endpoint checks, certificate requests, imports and exports, and self-signed certificates on Windows, Linux, and macOS. |
| [`Database/`](Database/) | 3 | SQL Server instance, database, and backup discovery. |
| [`DeploymentLicensing/`](DeploymentLicensing/) | 4 | Windows unattended deployment media, KMS activation, and local or remote product-key management. |
| [`DHCP/`](DHCP/) | 3 | DHCP Server installation, configuration, lease reporting, and XML exports. |
| [`DNS/`](DNS/) | 8 | DNS registration and cache operations, zone exports, stale or domain-controller record cleanup, Azure DNS CAA records, and DNS application load-balancing records. |
| [`Entra/`](Entra/) | 3 | Microsoft Entra application permissions, expiring application secrets and certificates, and multifactor authentication coverage. |
| [`FileManagement/`](FileManagement/) | 14 | Text, XML, and CSV operations; directory reports; duplicate detection; batch renaming; and file ownership. |
| [`HyperV/`](HyperV/) | 4 | Hyper-V virtual-machine creation, network adapters, snapshots, and Windows Server 2025 VM provisioning. |
| [`M365/`](M365/) | 18 | Microsoft Graph, Exchange Online, SharePoint Online, Purview, licensing, mailbox auditing and rules, email, recycle-bin cleanup, and Microsoft 365 removal utilities. |
| [`MonitoringDiagnostics/`](MonitoringDiagnostics/) | 8 | Event logs, reliability data, pending reboots, disk-space alerts, HTTP checks, CHKDSK results, and SMTP notifications. |
| [`MultiOS/`](MultiOS/) | 21 | Cross-platform inventory, expired certificate reports and cleanup, networking, DNS, processes, services, disk information, reboots, cleanup, VPN connectivity, and hardware audits for Windows, Linux, and macOS. |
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

Scripts are grouped by administrative purpose. The repository root contains documentation, configuration and the repository-wide `RunPSScriptAnalyzer.ps1` entry point.

- [SetDNSServers.ps1](MultiOS/SetDNSServers.ps1) includes the code for `-FlushCache`. Download just that script to set DNS servers and optionally clear the cache.
- [GetGeolocation.ps1](Networking/GetGeolocation.ps1) accepts a JSON request body. Supply your own file with `-RequestBodyPath` or customize [GeoLocate.json](Networking/GeoLocate.json) and save it beside the script.

Script filenames put the action first, the subject second, and any qualifier last. For example, `GetCertExpired.ps1` lists expired certificates. Update scheduled jobs and other callers to use the current filenames.

## Requirements and compatibility

Requirements vary by script:

- The scripts were checked with the PowerShell 7.7.0 parser and PSScriptAnalyzer 1.25.0. Runtime requirements depend on the script and target.
- Each [Azure script](Azure/README.md#powershell-files) runs independently with PowerShell 7.4 or later and the required Az modules. Directory sync also uses AzCopy.
- Windows administration scripts may require an elevated session and Windows-only modules, roles, or compatibility components.
- The MultiOS directory covers Windows, Linux, and macOS. Check individual script prerequisites. `RestartWindowsComputersFromFile.ps1` requires a Windows controller with WSMan remoting.
- `JoinComputerToDomain.ps1`, `JoinComputerToWorkgroup.ps1`, `MoveComputerToDomain.ps1`, and `TestComputerSecureChannel.ps1` use local Windows PowerShell 5.1 commands when launched from PowerShell 7 on Windows.
- Some scripts require Windows roles or tools such as Active Directory Domain Services, DNS Server, Hyper-V, RSAT, or SQL Server tooling.
- Microsoft 365 scripts may require modules such as Microsoft Graph, ExchangeOnlineManagement, or PartnerCenter, along with the appropriate tenant permissions.
- Certificate scripts for Linux or macOS may rely on native tools such as `openssl` or `security`.

Review the comment-based help and source of an individual script before running it. Compatibility is documented per script where available.

### SharePoint Online

The site, user and group reports and the SharePoint operations in [ClearM365RecycleBin.ps1](M365/ClearM365RecycleBin.ps1) support commercial SharePoint Online URLs under `sharepoint.com`. They use Microsoft's [SharePoint Client Object Model for .NET Standard](https://www.nuget.org/packages/Microsoft.SharePointOnline.CSOM/16.1.27911.12000) and [Microsoft Authentication Library for .NET](https://www.nuget.org/packages/Microsoft.Identity.Client/4.94.0). Each script runs independently once the libraries are available.

To prepare the libraries, review [SharePointSdk.csproj](Sharepoint/SharePointSdk.csproj) and run this command from the repository root. Only this setup step needs the [.NET SDK](https://dotnet.microsoft.com/download) 8 or later.

```powershell
dotnet publish ./Sharepoint/SharePointSdk.csproj --configuration Release --source https://api.nuget.org/v3/index.json --output (Join-Path $HOME '.sharepoint-sdk')
```

To use another folder, set `$env:SHAREPOINT_SDK_PATH` to the absolute path of the folder containing the published DLLs. The scripts do not download these libraries.

Supply `-Tenant`, `-ClientId` and `-CertificateThumbprint` for [certificate authentication](https://learn.microsoft.com/en-us/sharepoint/dev/solution-guidance/security-apponly-azuread). Use `-ClientId` for the SharePoint operations in `ClearM365RecycleBin.ps1` as well. Limit app permissions to the intended operation. [Tenant admin calls](https://learn.microsoft.com/en-us/sharepoint/dev/sp-add-ins/sharepoint-admin-apis-authentication-and-authorization), including site inventory, require admin consent for SharePoint application permission `Sites.FullControl.All`.

For site recycle bin operations, use the site collection root URL. Review the list before choosing items. The -All switch permanently deletes both stages across that collection.

[ConnectSPO.ps1](M365/ConnectSPO.ps1) and [ManageSPOSiteLock.ps1](M365/ManageSPOSiteLock.ps1) use the [Microsoft SharePoint Online Management Shell](https://learn.microsoft.com/en-us/powershell/sharepoint/sharepoint-online/connect-sharepoint-online?view=sharepoint-ps) on Windows.

### List expired certificates

[`MultiOS/GetCertExpired.ps1`](MultiOS/GetCertExpired.ps1) replaces the three OS-specific expiration reports. Update existing jobs to call this path with named parameters. It is read-only. Run it without arguments to use the current operating system’s default search locations.

```powershell
./MultiOS/GetCertExpired.ps1 | Format-Table Subject, NotAfter, Location
```

| Platform | Default search | Optional filters |
| --- | --- | --- |
| Windows | Current user and local machine certificate stores | `-StoreLocation`, `-StoreName` |
| macOS | Default keychain search list | `-Keychain` |
| Linux | Existing system and local certificate folders | `-Path`, `-Extension` |

Use `-AsOf` on any platform to list certificates that expired before a specific time. The report keeps the previous platform-specific fields and includes `Platform` and `Location` on every row. Private key status is available only on Windows. The script uses the Windows Certificate provider, PowerShell 7.1 or later with `security` on macOS, and PowerShell 7.5 or later on Linux.

### Delete selected expired certificates

[`MultiOS/DeleteCertExpired.ps1`](MultiOS/DeleteCertExpired.ps1) replaces all three OS-specific cleanup scripts. It runs under your current account. Use PowerShell 7.1 or later on Windows and macOS, or 7.5 or later on Linux.

```powershell
# Review only
./MultiOS/DeleteCertExpired.ps1 | Format-Table Number, Subject, NotAfter, Location, PrivateKey, Status

# Guided cleanup
./MultiOS/DeleteCertExpired.ps1 -Delete
```

Leave the path blank to scan the displayed locations. Windows defaults to `Cert:\CurrentUser\My`, macOS to your login keychain and Linux to existing certificate folders. To choose another location, supply `-Path`. The previous names `-StorePath`, `-Keychain` and `-SearchPath` remain aliases. An explicit path is required for a Windows computer store or the macOS System keychain.

Enter numbers separated by commas or type `All` to select every eligible certificate from this scan. Protected certificates are skipped. Review the selected locations and thumbprints, then type `RUN` to proceed. Press Enter at either prompt to cancel. A future `-AsOf` date cannot make a current certificate eligible for deletion.

**Expiry does not prove a certificate is unused.** The script checks Windows HTTP.sys, Remote Desktop and WinRM bindings, macOS keychain identities, and common Linux nginx and Apache configuration files. It protects known matches, detected private keys, certificate authorities, Windows trust stores and files containing extra data. Linux symbolic links are skipped. Separate keys, other applications and older encrypted data may still depend on a certificate. Automatic recovery is not guaranteed.

Before the first removal, the script verifies a backup of every selection in a new subfolder of `$HOME/PowerShell-Toolbox/CertificateBackups` or `-BackupFolder`. If a later removal fails, earlier changes remain. To recover a certificate, use `restore.json` to identify its original location and compare the SHA-256 with `Get-FileHash`. On Linux, restore the original file after checking for a replacement. On Windows or macOS, rename a copy of the backup to `.cer` and import it into the recorded store or keychain. Backups exclude private keys, permissions, trust settings and application bindings.

## Unattended use

Invoke snippets with the call operator and supply required parameters from the calling script. Start scheduled PowerShell jobs with `pwsh -NoProfile -NonInteractive` so a missing mandatory argument causes a binding error. Run under an identity with the required permissions. Cloud scripts accept an authorized session or application credentials as documented in each script. Use `-Interactive` only when deliberately opening a supported selection interface.

Outside `Azure/`, scripts execute the selected operation directly. They no longer expose `-WhatIf`. The legacy `-Confirm` switch on previously confirmable operations is accepted and ignored. Action switches such as `-Delete` or `-Install` still select the operation. Errors remain available to the caller.

The [Azure operations that change resources](Azure/README.md#operations-that-change-resources) preview by default, require `-Execute` and support `-WhatIf` and `-Confirm`. Use `-Yes` only after reviewing the preview for unattended execution.

### Defaults and unattended inputs

- `ActiveDirectory/SetADDomainPasswordPolicy.ps1` applies the full policy. The maximum password age is 180 days. It remembers nine passwords and locks accounts for 30 minutes after five failed attempts in 20 minutes. Reversible password storage is disabled unless you pass `-ReversibleEncryptionEnabled $true`.
- `FileManagement/EditTextFile.ps1` keeps a timestamped backup and asks before converting non-UTF-8 files. For unattended conversion, specify `-ConvertToUtf8` and set `-SourceEncoding` when needed. For unmarked files, automatic detection tries UTF-8 before proposing Windows-1252.
- [Expired certificate cleanup](#delete-selected-expired-certificates) requires an explicit `-Path`, `-Delete`, individually reviewed `-SelectionId` values from a prior `MultiOS/DeleteCertExpired.ps1` report, and `-Approval RUN` for unattended removal. Each ID identifies the exact location and contents. A changed, missing or protected selection stops cleanup. The legacy `-Confirm` switch cannot approve a deletion.
- The Graph writers in `M365` check the tenant ID and `-ExpectedAccount` when reusing an existing session. Use the signed-in user name or `app:<client-id>`. Certificate sign-ins derive the account from the application ID. Review the deleted objects in `ClearM365RecycleBin.ps1` before choosing `-ItemId` or `-All`.
- `WindowsUpdate/ManageWindowsUpdates.ps1 -MicrosoftUpdate` registers Microsoft Update without prompting. Registration persists after a scan.
- `RemoteManagement/CopyFileToRemotePC.ps1` requires `-Force` to overwrite an existing file at the exact destination path.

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
pwsh ./MultiOS/ExportHardwareReportText.ps1
```

## Important safety notice

Many scripts can change operating-system, directory-service, network, certificate, or cloud-tenant configuration. Before using a script in production:

1. Read the complete script and verify its parameters and prerequisites.
2. Test it in a non-production environment.
3. Use the least-privileged account appropriate for the task.
4. Supply required arguments, credentials, and explicit action switches before starting an unattended run.
5. Back up relevant systems or configuration before destructive operations.

Do not store passwords, access tokens, private keys, certificates, tenant identifiers, or other secrets in scripts or commit them to the repository.
