<#
.SYNOPSIS
    Finds Microsoft Entra applications that hold powerful permissions.
.DESCRIPTION
    Lists applications whose permissions would do serious damage if the application were compromised. Risk is:
      Critical  Can take control of the tenant, for example by granting itself roles or resetting passwords.
      High      Can read or change data across the tenant, such as all mail or files.

    Access is one of:
      Application  The application acts on its own, without a user.
      AllUsers     Delegated. An administrator consented for every user, and the user's own rights still apply.
      SomeUsers    Delegated. Individual users consented. See UserCount.

    Checks Microsoft Graph, Exchange Online and SharePoint Online permissions against a built-in list. Directory
    roles assigned to applications, and custom APIs, are not checked. Applications owned by Microsoft are left out
    unless -IncludeMicrosoft is used. An application without an owner has nobody to ask about it.

    Requires Application.Read.All and Directory.Read.All.
    Uses the current Microsoft Graph connection, or connects as an application with a certificate.
    This script changes nothing.
.EXAMPLE
    Connect-MgGraph -Scopes Application.Read.All, Directory.Read.All
    ./AuditEntraAppPermissions.ps1 | Sort-Object Risk, Access
.EXAMPLE
    ./AuditEntraAppPermissions.ps1 | Where-Object Access -EQ 'SomeUsers'
.LINK
    https://learn.microsoft.com/graph/permissions-reference
#>

#Requires -Modules Microsoft.Graph.Authentication

[CmdletBinding()]
param(
    [ValidateNotNullOrEmpty()]
    [string]$TenantId,

    [ValidateNotNullOrEmpty()]
    [string]$ClientId,

    [ValidatePattern('^[0-9A-Fa-f]{40}$')]
    [string]$CertificateThumbprint,

    [switch]$IncludeMicrosoft
)

$critical = @(
    'AppRoleAssignment.ReadWrite.All', 'Application.ReadWrite.All', 'Directory.ReadWrite.All', 'Domain.ReadWrite.All'
    'DeviceManagementConfiguration.ReadWrite.All', 'DeviceManagementManagedDevices.PrivilegedOperations.All', 'DeviceManagementRBAC.ReadWrite.All'
    'DeviceManagementScripts.ReadWrite.All', 'Group.ReadWrite.All', 'GroupMember.ReadWrite.All', 'Organization.ReadWrite.All'
    'Policy.ReadWrite.AuthenticationMethod', 'Policy.ReadWrite.ConditionalAccess', 'Policy.ReadWrite.PermissionGrant'
    'PrivilegedAccess.ReadWrite.AzureADGroup', 'PrivilegedAssignmentSchedule.ReadWrite.AzureADGroup', 'PrivilegedEligibilitySchedule.ReadWrite.AzureADGroup'
    'RoleAssignmentSchedule.ReadWrite.Directory', 'RoleEligibilitySchedule.ReadWrite.Directory', 'RoleManagement.ReadWrite.Directory', 'RoleManagementPolicy.ReadWrite.Directory'
    'User.DeleteRestore.All', 'User.EnableDisableAccount.All', 'User.ReadWrite.All', 'User-PasswordProfile.ReadWrite.All', 'UserAuthenticationMethod.ReadWrite.All'
    'Exchange.ManageAsApp'
)
$high = @(
    'Application.ReadWrite.OwnedBy', 'BitlockerKey.Read.All', 'ChannelMessage.Read.All', 'Chat.Read.All', 'Chat.ReadWrite.All', 'DeviceLocalCredential.Read.All'
    'Directory.AccessAsUser.All', 'EWS.AccessAsUser.All', 'Files.Read.All', 'Files.ReadWrite.All', 'full_access_as_app', 'Mail.Read', 'Mail.Read.All', 'Mail.ReadWrite', 'Mail.ReadWrite.All'
    'Mail.Send', 'Mail.Send.All', 'MailboxSettings.ReadWrite', 'Sites.FullControl.All', 'Sites.Manage.All', 'Sites.Read.All', 'Sites.ReadWrite.All'
    'AllSites.FullControl', 'AllSites.Manage', 'AllSites.Write'
)
$resources = @{
    '00000003-0000-0000-c000-000000000000' = 'Microsoft Graph'
    '00000002-0000-0ff1-ce00-000000000000' = 'Exchange Online'
    '00000003-0000-0ff1-ce00-000000000000' = 'SharePoint Online'
}
# The two tenants that own Microsoft's applications.
$skippedTenants = if ($IncludeMicrosoft) { @() } else { 'f8cdef31-a31e-4b4a-93e4-5f571e91255a', '72f988bf-86f1-41af-91ab-2d7cd011db47' }

function Get-GraphItem {
    param([string]$Uri)
    while ($Uri) {
        $page = Invoke-MgGraphRequest -Method GET -Uri $Uri -OutputType PSObject -ErrorAction Stop
        $page.value
        $Uri = $page.'@odata.nextLink'
    }
}

$ownsConnection = $false
try {
    if ($ClientId -or $CertificateThumbprint) {
        if (-not ($TenantId -and $ClientId -and $CertificateThumbprint)) { throw 'TenantId, ClientId and CertificateThumbprint must be used together.' }
        Connect-MgGraph -TenantId $TenantId -ClientId $ClientId -CertificateThumbprint $CertificateThumbprint -NoWelcome -ErrorAction Stop | Out-Null
        $ownsConnection = $true
    }
    else {
        $context = Get-MgContext
        if (-not $context -or ($TenantId -and $context.TenantId -ne $TenantId)) { throw "Connect to the tenant first with Connect-MgGraph -Scopes Application.Read.All, Directory.Read.All, or provide application certificate parameters." }
    }

    $api = 'https://graph.microsoft.com/v1.0'
    $principals = @{}
    Get-GraphItem -Uri "$api/servicePrincipals?`$select=id,appId,displayName,accountEnabled,appOwnerOrganizationId,servicePrincipalType,verifiedPublisher&`$top=100" | ForEach-Object { $principals[$_.id] = $_ }

    # One entry for each application, resource and kind of access.
    $found = @{}
    function Add-Permission {
        param([string]$PrincipalId, [string]$Resource, [string]$Access, [string]$Permission, [string]$UserId)
        $principal = $principals[$PrincipalId]
        if (-not $principal -or ($Permission -notin $critical -and $Permission -notin $high)) { return }
        if ($principal.appOwnerOrganizationId -in $skippedTenants) { return }
        $key = "$PrincipalId|$Resource|$Access"
        if (-not $found.ContainsKey($key)) {
            $found[$key] = @{ Principal = $principal; Resource = $Resource; Access = $Access; Permission = [Collections.Generic.SortedSet[string]]::new(); User = [Collections.Generic.HashSet[string]]::new() }
        }
        $null = $found[$key].Permission.Add($Permission)
        if ($UserId) { $null = $found[$key].User.Add($UserId) }
    }

    $resourceNames = @{}
    foreach ($resource in $principals.Values | Where-Object { $resources.ContainsKey([string]$_.appId) }) {
        $resourceNames[$resource.id] = $resources[[string]$resource.appId]
        $roles = @{}
        (Invoke-MgGraphRequest -Method GET -Uri "$api/servicePrincipals/$($resource.id)?`$select=appRoles" -OutputType PSObject -ErrorAction Stop).appRoles | ForEach-Object { $roles[[string]$_.id] = $_.value }
        foreach ($assignment in Get-GraphItem -Uri "$api/servicePrincipals/$($resource.id)/appRoleAssignedTo?`$top=999") {
            Add-Permission -PrincipalId $assignment.principalId -Resource $resourceNames[$resource.id] -Access 'Application' -Permission $roles[[string]$assignment.appRoleId]
        }
    }
    foreach ($grant in Get-GraphItem -Uri "$api/oauth2PermissionGrants?`$top=999") {
        if (-not $resourceNames.ContainsKey($grant.resourceId)) { continue }
        $access = if ($grant.consentType -eq 'AllPrincipals') { 'AllUsers' } else { 'SomeUsers' }
        foreach ($scope in $grant.scope -split '\s+' | Where-Object { $_ }) {
            Add-Permission -PrincipalId $grant.clientId -Resource $resourceNames[$grant.resourceId] -Access $access -Permission $scope -UserId $grant.principalId
        }
    }

    $owners = @{}
    foreach ($entry in $found.Values | Sort-Object { $_.Principal.displayName }, { $_.Resource }, { $_.Access }) {
        $principal = $entry.Principal
        if (-not $owners.ContainsKey($principal.id)) { $owners[$principal.id] = @(Get-GraphItem -Uri "$api/servicePrincipals/$($principal.id)/owners?`$select=id,displayName") }
        [pscustomobject]@{
            Application       = $principal.displayName
            Risk              = if (@($entry.Permission | Where-Object { $_ -in $critical }).Count) { 'Critical' } else { 'High' }
            Access            = $entry.Access
            Resource          = $entry.Resource
            Permission        = @($entry.Permission)
            UserCount         = if ($entry.Access -eq 'SomeUsers') { $entry.User.Count }
            Owner             = @($owners[$principal.id].displayName | Where-Object { $_ })
            VerifiedPublisher = $principal.verifiedPublisher.displayName
            Enabled           = $principal.accountEnabled
            Type              = $principal.servicePrincipalType
            AppId             = $principal.appId
            OwnerTenantId     = $principal.appOwnerOrganizationId
        }
    }
}
finally {
    if ($ownsConnection) { Disconnect-MgGraph -ErrorAction SilentlyContinue | Out-Null }
}
