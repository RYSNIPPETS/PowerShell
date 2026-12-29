# Azure administration with PowerShell

This directory mirrors all 12 script folders at [RYSNIPPETS/Azure, revision `820f10a`](https://github.com/RYSNIPPETS/Azure/tree/820f10ac0b03eb9cc5d129fcd1d1548228aafa9f). It contains PowerShell versions of all 23 supported scripts, the shared helper, the offline check and the legacy Ubuntu VM exercise. Keep `Shared/Azure.ps1` alongside the service folders.

## Getting started

Use PowerShell 7.4 or later and the [Az PowerShell modules](https://learn.microsoft.com/powershell/azure/install-azure-powershell). Each service script uses Az.Accounts. The table lists any additional dependencies. Bash, jq and Azure CLI are unnecessary.

From the PowerShell repository root, inspect help or run the offline check without signing in.

```powershell
Get-Help ./Azure/VirtualMachines/GetAzureVMs.ps1 -Full
./Azure/Tests/TestAzureScripts.ps1
```

For a sandbox session, install the modules you need, sign in and verify the selected subscription before running a report.

```powershell
Install-PSResource -Name Az.Accounts, Az.Compute, Az.Network -Scope CurrentUser
Connect-AzAccount
Set-AzContext -SubscriptionId '<sandbox-subscription-id>'
./Azure/Account/GetAzureContext.ps1
./Azure/VirtualMachines/GetAzureVMs.ps1 -ResourceGroup lab | Select-Object Name, PowerState
./Azure/CostManagement/GetDailyCosts.ps1 -Days 7 -OutputFormat Tsv
```

The scripts use the [active Az PowerShell context](https://learn.microsoft.com/powershell/azure/context-persistence). An Azure CLI sign-in or subscription selection is separate. The account report also checks the configured default location, starting with `$PSDefaultParameterValues['*:Location']`, then `AZURE_DEFAULTS_LOCATION` and the CLI config file.

Reports return PowerShell objects by default. Use `-OutputFormat Table`, `Json` or `Tsv` for display or export. JSON reports use arrays, including for a single row. TSV reports use the PowerShell property names as headers. Existing shell pipelines may need to adjust their column names. The log stream emits text.

## Conversion map

| Original file | PowerShell file in the same folder | Additional requirements or behavior |
| --- | --- | --- |
| `Account/whoami.sh` | [GetAzureContext.ps1](Account/GetAzureContext.ps1) | Shows identity, tenant, subscription, state, cloud and default location. |
| `CostManagement/daily-costs.sh` | [GetDailyCosts.ps1](CostManagement/GetDailyCosts.ps1) | Cost Management query access. Defaults to 14 UTC dates including today. |
| `CostManagement/month-to-date.sh` | [GetMonthToDateCosts.ps1](CostManagement/GetMonthToDateCosts.ps1) | Cost Management query access. Groups by service and sorts by amount. |
| `Functions/inventory.sh` | [GetFunctionApps.ps1](Functions/GetFunctionApps.ps1) | Optionally limit to a resource group. |
| `Functions/list-functions.sh` | [GetFunctions.ps1](Functions/GetFunctions.ps1) | Requires `-App` and `-ResourceGroup`. Reads metadata without retrieving function keys. |
| `Functions/tail-logs.sh` | [WatchFunctionAppLogs.ps1](Functions/WatchFunctionAppLogs.ps1) | Requires `-App`, `-ResourceGroup`, enabled logging and access to the [Kudu log stream](https://github.com/projectkudu/kudu/wiki/Diagnostic-Log-Stream). Optional `-Provider`. |
| `IdentitySecurity/audit-app-credentials.sh` | [AuditAppCredentials.ps1](IdentitySecurity/AuditAppCredentials.ps1) | Az.Resources and Microsoft Graph application read access. Checks tenant-wide password and certificate metadata. Defaults to 30 days. |
| `IdentitySecurity/list-owner-assignments.sh` | [GetOwnerAssignments.ps1](IdentitySecurity/GetOwnerAssignments.ps1) | Az.Resources. Includes child scopes and inherited Owner assignments. |
| `Monitoring/activity-log.sh` | [GetActivityLog.ps1](Monitoring/GetActivityLog.ps1) | Az.Monitor. Defaults to six hours and 100 events. Optional status and resource group filters. |
| `Monitoring/list-metric-alerts.sh` | [GetMetricAlerts.ps1](Monitoring/GetMetricAlerts.ps1) | Az.Monitor. Reports metric alert rules and target scopes. |
| `Monitoring/list-workspaces.sh` | [GetLogAnalyticsWorkspaces.ps1](Monitoring/GetLogAnalyticsWorkspaces.ps1) | Az.OperationalInsights. Includes retention, daily quotas and public access settings. |
| `Networking/find-unattached-public-ips.sh` | [FindUnattachedPublicIPs.ps1](Networking/FindUnattachedPublicIPs.ps1) | Excludes addresses attached to IP configurations or NAT gateways. |
| `Networking/inventory-load-balancers.sh` | [GetLoadBalancers.ps1](Networking/GetLoadBalancers.ps1) | Az.Network. Counts frontends, backend pools and rules. |
| `Networking/inventory-vnets.sh` | [GetVirtualNetworks.ps1](Networking/GetVirtualNetworks.ps1) | Az.Network. Includes address spaces, subnet counts and peering counts. |
| `SQLDatabases/audit-firewall-rules.sh` | [AuditSQLFirewallRules.ps1](SQLDatabases/AuditSQLFirewallRules.ps1) | Az.Sql. Reviews server-level ranges, including the Azure services rule. |
| `SQLDatabases/inventory-databases.sh` | [GetSQLDatabases.ps1](SQLDatabases/GetSQLDatabases.ps1) | Az.Sql. Requires `-Server` and `-ResourceGroup`. |
| `SQLDatabases/inventory-servers.sh` | [GetSQLServers.ps1](SQLDatabases/GetSQLServers.ps1) | Reports logical server state, network and TLS settings. |
| `Storage/audit-public-access.sh` | [AuditStoragePublicAccess.ps1](Storage/AuditStoragePublicAccess.ps1) | Az.Storage and Entra access to list containers. Unreadable containers result in `INCOMPLETE_DATA`. |
| `Storage/inventory.sh` | [GetStorageAccounts.ps1](Storage/GetStorageAccounts.ps1) | Az.Storage. Includes transport, network and anonymous access settings. |
| `Storage/sync-directory.sh` | [SyncStorageDirectory.ps1](Storage/SyncStorageDirectory.ps1) | AzCopy v10 with PowerShell authentication and permission to sync blobs. |
| `VirtualMachines/deallocate-by-tag.sh` | [StopAzureVMsByTag.ps1](VirtualMachines/StopAzureVMsByTag.ps1) | Az.Compute and Az.Network. Matches running VMs by exact, case-sensitive `-Tag 'Key=Value'`. |
| `VirtualMachines/find-unattached-disks.sh` | [FindUnattachedDisks.ps1](VirtualMachines/FindUnattachedDisks.ps1) | Az.Compute. Reports disks in the Unattached state. |
| `VirtualMachines/inventory.sh` | [GetAzureVMs.ps1](VirtualMachines/GetAzureVMs.ps1) | Az.Compute and Az.Network. Includes instance power state and IPs. |
| `Legacy/CreateUbuntuVM.azcli` | [CreateUbuntuVM.ps1](Legacy/CreateUbuntuVM.ps1) | Az.Compute, Az.Network and Az.Resources. Lab exercise only. |
| `Shared/azure.sh` | [Azure.ps1](Shared/Azure.ps1) | Shared context, report formatting, paged Azure Resource Manager requests and cost queries. |
| `Tests/smoke.sh` | [TestAzureScripts.ps1](Tests/TestAzureScripts.ps1) | Offline syntax and help checks. Runs PSScriptAnalyzer if installed. |

## Operations that change resources

These three scripts preview by default. Previews still read Azure data. Review the targets before adding `-Execute`. Use `-Execute -WhatIf` to see the action without applying it. For reviewed automation, `-Yes` skips the confirmation prompt only. It never enables execution by itself.

- **VM deallocation** rechecks the VM identity, running state and exact tag before stopping each matching VM. This interrupts workloads. Storage and networking may still incur charges.
- **Blob sync** calls [AzCopy sync](https://github.com/Azure/azure-storage-azcopy/wiki/azcopy_sync) directly and requires a successful dry run first. Install AzCopy on PATH and use a [PowerShell sign-in available to AzCopy](https://learn.microsoft.com/azure/storage/common/storage-use-azcopy-authorize-azure-active-directory) with blob data permissions. The destination uses the current cloud's standard Blob endpoint. The optional `-Delete` removes destination-only blobs under the selected prefix during execution. Omitting `-Destination` targets the container root.
- **Ubuntu lab** takes an existing lab resource group in place of the original course-specific name. It uses Ubuntu 22.04, generates an SSH key pair, creates a public IP with port 22 open and installs Nginx through the [Linux Custom Script extension](https://learn.microsoft.com/azure/virtual-machines/extensions/custom-script-linux). The guest setup is embedded in the PowerShell file so the VM does not download a mutable setup script. Execution creates billable resources and leaves cleanup to the operator.

The offline check does not validate live Azure permissions, service responses, log streaming or changes to resources. Those checks belong in a sandbox.
