# Azure administration with PowerShell

Use these scripts to inventory Azure resources, review access, monitor costs and manage virtual machines and storage. Keep `Shared/Azure.ps1` alongside the service folders.

## Getting started

Use PowerShell 7.4 or later and the [Az PowerShell modules](https://learn.microsoft.com/powershell/azure/install-azure-powershell). Each service script uses Az.Accounts. Check each script’s help for additional requirements.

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

Reports return PowerShell objects by default. Use `-OutputFormat Table`, `Json` or `Tsv` for display or export. JSON reports use arrays, including for a single row. TSV reports use the PowerShell property names as headers. The log stream emits text.

## PowerShell files

| Folder | File | Description |
| --- | --- | --- |
| Account | [GetAzureContext.ps1](Account/GetAzureContext.ps1) | Shows the active identity, tenant, subscription, state, cloud and default location. |
| CostManagement | [GetDailyCosts.ps1](CostManagement/GetDailyCosts.ps1) | Reports daily costs for the last 14 UTC dates including today. Use `-Days` to change the period. Requires Cost Management query access. |
| CostManagement | [GetMonthToDateCosts.ps1](CostManagement/GetMonthToDateCosts.ps1) | Groups month-to-date costs by service and sorts them from highest to lowest. Requires Cost Management query access. |
| Functions | [GetFunctionApps.ps1](Functions/GetFunctionApps.ps1) | Lists Function Apps, runtimes, host names and hosting plans. Use `-ResourceGroup` to narrow the results. |
| Functions | [GetFunctions.ps1](Functions/GetFunctions.ps1) | Lists functions, binding counts, disabled state and invocation URLs without retrieving keys. Requires `-App` and `-ResourceGroup`. |
| Functions | [WatchFunctionAppLogs.ps1](Functions/WatchFunctionAppLogs.ps1) | Streams live logs for `-App` and `-ResourceGroup`. Optionally filter by `-Provider`. Requires enabled logging and access to the [Kudu log stream](https://github.com/projectkudu/kudu/wiki/Diagnostic-Log-Stream). |
| IdentitySecurity | [AuditAppCredentials.ps1](IdentitySecurity/AuditAppCredentials.ps1) | Flags expired application passwords and certificates across the tenant and those expiring within 30 days by default. Requires Az.Resources and Microsoft Graph application read access. |
| IdentitySecurity | [GetOwnerAssignments.ps1](IdentitySecurity/GetOwnerAssignments.ps1) | Lists Azure RBAC Owner assignments, including inherited assignments and child scopes. Uses Az.Resources. |
| Legacy | [CreateUbuntuVM.ps1](Legacy/CreateUbuntuVM.ps1) | Previews or creates an Ubuntu lab VM with SSH keys and Nginx. Uses Az.Compute, Az.Network and Az.Resources. |
| Monitoring | [GetActivityLog.ps1](Monitoring/GetActivityLog.ps1) | Lists up to 100 events from the past six hours by default. Supports status and resource group filters. Uses Az.Monitor. |
| Monitoring | [GetLogAnalyticsWorkspaces.ps1](Monitoring/GetLogAnalyticsWorkspaces.ps1) | Lists Log Analytics workspaces, retention periods, daily quotas and public access settings. Uses Az.OperationalInsights. |
| Monitoring | [GetMetricAlerts.ps1](Monitoring/GetMetricAlerts.ps1) | Reports metric alert rules, severity, evaluation frequency and target scopes. Uses Az.Monitor. |
| Networking | [FindUnattachedPublicIPs.ps1](Networking/FindUnattachedPublicIPs.ps1) | Finds public IP addresses with no associated IP configuration or NAT gateway. |
| Networking | [GetLoadBalancers.ps1](Networking/GetLoadBalancers.ps1) | Lists load balancers and counts their frontends, backend pools and rules. Uses Az.Network. |
| Networking | [GetVirtualNetworks.ps1](Networking/GetVirtualNetworks.ps1) | Lists virtual networks, address spaces, subnet counts and peering counts. Uses Az.Network. |
| Shared | [Azure.ps1](Shared/Azure.ps1) | Provides shared context checks, report formatting, paged Azure Resource Manager requests and cost queries. |
| SQLDatabases | [AuditSQLFirewallRules.ps1](SQLDatabases/AuditSQLFirewallRules.ps1) | Reviews server-level firewall ranges and flags rules allowing all IPv4 addresses or Azure services. Uses Az.Sql. |
| SQLDatabases | [GetSQLDatabases.ps1](SQLDatabases/GetSQLDatabases.ps1) | Reports database status, service tier, capacity, size limits and zone redundancy. Requires Az.Sql, `-Server` and `-ResourceGroup`. |
| SQLDatabases | [GetSQLServers.ps1](SQLDatabases/GetSQLServers.ps1) | Lists logical SQL servers, their state, network access and minimum TLS version. |
| Storage | [AuditStoragePublicAccess.ps1](Storage/AuditStoragePublicAccess.ps1) | Reviews account and container access settings. Reports `INCOMPLETE_DATA` when containers cannot be read. Requires Az.Storage and Entra access to list containers. |
| Storage | [GetStorageAccounts.ps1](Storage/GetStorageAccounts.ps1) | Lists storage accounts and their transport, network and anonymous access settings. Uses Az.Storage. |
| Storage | [SyncStorageDirectory.ps1](Storage/SyncStorageDirectory.ps1) | Previews or synchronizes a local directory with Blob Storage. Requires AzCopy v10 with PowerShell authentication and permission to sync blobs. |
| Tests | [TestAzureScripts.ps1](Tests/TestAzureScripts.ps1) | Checks syntax and help offline. Runs PSScriptAnalyzer when installed. |
| VirtualMachines | [FindUnattachedDisks.ps1](VirtualMachines/FindUnattachedDisks.ps1) | Lists managed disks in the Unattached state, including size, SKU and creation date. Uses Az.Compute. |
| VirtualMachines | [GetAzureVMs.ps1](VirtualMachines/GetAzureVMs.ps1) | Lists virtual machines, sizes, power states and private and public IP addresses. Uses Az.Compute and Az.Network. |
| VirtualMachines | [StopAzureVMsByTag.ps1](VirtualMachines/StopAzureVMsByTag.ps1) | Previews or deallocates running VMs matching an exact, case-sensitive `-Tag 'Key=Value'`. Uses Az.Compute and Az.Network. |

## Operations that change resources

These three scripts preview by default. Previews still read Azure data. Review the targets before adding `-Execute`. Use `-Execute -WhatIf` to see the action without applying it. For reviewed automation, `-Yes` skips the confirmation prompt only. It never enables execution by itself.

- **VM deallocation** rechecks the VM identity, running state and exact tag before stopping each matching VM. This interrupts workloads. Storage and networking may still incur charges.
- **Blob sync** calls [AzCopy sync](https://github.com/Azure/azure-storage-azcopy/wiki/azcopy_sync) directly and requires a successful dry run first. Install AzCopy on PATH and use a [PowerShell sign-in available to AzCopy](https://learn.microsoft.com/azure/storage/common/storage-use-azcopy-authorize-azure-active-directory) with blob data permissions. The destination uses the current cloud's standard Blob endpoint. The optional `-Delete` removes destination-only blobs under the selected prefix during execution. Omitting `-Destination` targets the container root.
- **Ubuntu lab** requires an existing lab resource group. It uses Ubuntu 22.04, generates an SSH key pair, creates a public IP with port 22 open and installs Nginx through the [Linux Custom Script extension](https://learn.microsoft.com/azure/virtual-machines/extensions/custom-script-linux). Execution creates billable resources and leaves cleanup to the operator.

The offline check does not validate live Azure permissions, service responses, log streaming or changes to resources. Those checks belong in a sandbox.
