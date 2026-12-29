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

## Operations that change resources

These three scripts preview by default. Previews still read Azure data. Review the targets before adding `-Execute`. Use `-Execute -WhatIf` to see the action without applying it. For reviewed automation, `-Yes` skips the confirmation prompt only. It never enables execution by itself.

- **VM deallocation** rechecks the VM identity, running state and exact tag before stopping each matching VM. This interrupts workloads. Storage and networking may still incur charges.
- **Blob sync** calls [AzCopy sync](https://github.com/Azure/azure-storage-azcopy/wiki/azcopy_sync) directly and requires a successful dry run first. Install AzCopy on PATH and use a [PowerShell sign-in available to AzCopy](https://learn.microsoft.com/azure/storage/common/storage-use-azcopy-authorize-azure-active-directory) with blob data permissions. The destination uses the current cloud's standard Blob endpoint. The optional `-Delete` removes destination-only blobs under the selected prefix during execution. Omitting `-Destination` targets the container root.
- **Ubuntu lab** takes an existing lab resource group in place of the original course-specific name. It uses Ubuntu 22.04, generates an SSH key pair, creates a public IP with port 22 open and installs Nginx through the [Linux Custom Script extension](https://learn.microsoft.com/azure/virtual-machines/extensions/custom-script-linux). The guest setup is embedded in the PowerShell file so the VM does not download a mutable setup script. Execution creates billable resources and leaves cleanup to the operator.

The offline check does not validate live Azure permissions, service responses, log streaming or changes to resources. Those checks belong in a sandbox.
