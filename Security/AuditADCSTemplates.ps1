<#
.SYNOPSIS
    Finds Active Directory certificate templates that ordinary users could abuse to gain higher access.
.DESCRIPTION
    Reads the certificate templates and enterprise CAs from Active Directory. Risks use the common ESC names:
      ESC1   The requester can name any user in a certificate that allows sign-in.
      ESC2   The certificate can be used for any purpose.
      ESC3   The certificate lets its holder enroll on behalf of other users.
      ESC4   Ordinary users can change the template.
      ESC9   The certificate allows sign-in but omits the security extension that identifies the user.
      ESC15  A version 1 template lets the requester supply the subject. Safe if the CA has the fix for CVE-2024-49019.

    Ordinary users means Everyone, Anonymous, Authenticated Users, Users, Guests, Domain Users, Domain Computers
    and Domain Guests. Other groups with wide membership are not expanded, so review EnrollmentRights as well.
    CA settings and web enrollment (ESC6, ESC7, ESC8 and ESC11) are not checked.

    By default only published templates with a risk are returned. This script changes nothing.
.EXAMPLE
    ./AuditADCSTemplates.ps1
.EXAMPLE
    ./AuditADCSTemplates.ps1 -All | Export-Csv ./templates.csv
.LINK
    https://learn.microsoft.com/defender-for-identity/security-posture-assessments/certificates
#>

#Requires -Modules ActiveDirectory

[CmdletBinding()]
param(
    [string]$Server,

    [pscredential]$Credential,

    # Also return unpublished templates and templates without a known risk.
    [switch]$All
)

$connection = @{ ErrorAction = 'Stop' }
if ($Server) { $connection.Server = $Server }
if ($Credential) { $connection.Credential = $Credential }

$services = "CN=Public Key Services,CN=Services,$((Get-ADRootDSE @connection).configurationNamingContext)"
$publishedBy = @{}
foreach ($authority in Get-ADObject @connection -SearchBase "CN=Enrollment Services,$services" -LDAPFilter '(objectClass=pKIEnrollmentService)' -Properties certificateTemplates) {
    foreach ($name in $authority.certificateTemplates) { $publishedBy[$name] = @($publishedBy[$name]) + $authority.Name | Where-Object { $_ } }
}

$enrollRight = [guid]'0e10c968-78fb-11d2-90d4-00c04f79dc55'
$autoEnrollRight = [guid]'a05b8cc2-17bc-4802-a710-e7c15ab866a2'
$signInUsages = '1.3.6.1.5.5.7.3.2', '1.3.6.1.4.1.311.20.2.2', '1.3.6.1.5.2.3.4'
$anyPurpose = '2.5.29.37.0'
$enrollmentAgent = '1.3.6.1.4.1.311.20.2.1'

function Test-OrdinaryIdentity {
    param([string]$Sid)
    $Sid -in 'S-1-1-0', 'S-1-5-7', 'S-1-5-11', 'S-1-5-32-545', 'S-1-5-32-546' -or $Sid -match '^S-1-5-21-[\d-]+-(?:513|514|515)$'
}

function Resolve-Identity {
    param($Sid)
    try { $Sid.Translate([Security.Principal.NTAccount]).Value }
    catch { [string]$Sid }
}

$properties = 'displayName', 'nTSecurityDescriptor', 'pKIExtendedKeyUsage', 'msPKI-Certificate-Application-Policy', 'msPKI-Certificate-Name-Flag',
'msPKI-Enrollment-Flag', 'msPKI-RA-Signature', 'msPKI-Template-Schema-Version'

foreach ($template in Get-ADObject @connection -SearchBase "CN=Certificate Templates,$services" -LDAPFilter '(objectClass=pKICertificateTemplate)' -Properties $properties | Sort-Object Name) {
    $security = $template.nTSecurityDescriptor
    $enrollers = [Collections.Generic.List[object]]::new()
    $editors = [Collections.Generic.List[object]]::new()
    $denied = [Collections.Generic.HashSet[string]]::new()

    $accessRules = @($security.GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]))
    foreach ($rule in $accessRules) {
        $isEnroll = ([int]$rule.ActiveDirectoryRights -band 0x100) -and $rule.ObjectType -in $enrollRight, [guid]::Empty
        if ($rule.AccessControlType -eq 'Deny' -and $isEnroll) { $null = $denied.Add([string]$rule.IdentityReference) }
    }
    foreach ($rule in $accessRules) {
        if ($rule.AccessControlType -ne 'Allow' -or [string]$rule.PropagationFlags -match 'InheritOnly') { continue }
        $rights = [int]$rule.ActiveDirectoryRights
        # Extended right (0x100) with the Enroll or AutoEnroll identifier, or with none, which means all of them.
        if (($rights -band 0x100) -and $rule.ObjectType -in $enrollRight, $autoEnrollRight, [guid]::Empty -and -not $denied.Contains([string]$rule.IdentityReference)) { $enrollers.Add($rule.IdentityReference) }
        # WriteDacl, WriteOwner, or WriteProperty on every property.
        if (($rights -band 0xC0000) -or (($rights -band 0x20) -and $rule.ObjectType -eq [guid]::Empty)) { $editors.Add($rule.IdentityReference) }
    }
    $editors.Add($security.GetOwner([Security.Principal.SecurityIdentifier]))

    $nameFlags = [int]$template.'msPKI-Certificate-Name-Flag'
    $enrollmentFlags = [int]$template.'msPKI-Enrollment-Flag'
    $schemaVersion = [int]$template.'msPKI-Template-Schema-Version'
    $usages = @($template.pKIExtendedKeyUsage) + @($template.'msPKI-Certificate-Application-Policy') | Where-Object { $_ } | Select-Object -Unique
    $suppliesSubject = [bool]($nameFlags -band 0x10001)
    $needsApproval = [bool]($enrollmentFlags -band 0x2)
    $needsSignature = [int]$template.'msPKI-RA-Signature' -gt 0
    $isAnyPurpose = -not $usages -or $anyPurpose -in $usages
    $allowsSignIn = $isAnyPurpose -or @($usages | Where-Object { $_ -in $signInUsages }).Count -gt 0
    $openEnrollers = @($enrollers | Where-Object { Test-OrdinaryIdentity -Sid $_ } | Select-Object -Unique)
    $openEditors = @($editors | Where-Object { Test-OrdinaryIdentity -Sid $_ } | Select-Object -Unique)
    $isOpen = $openEnrollers.Count -and -not $needsApproval -and -not $needsSignature

    $risks = @(
        if ($isOpen -and $suppliesSubject -and $allowsSignIn) { 'ESC1' }
        if ($isOpen -and $isAnyPurpose) { 'ESC2' }
        if ($isOpen -and $enrollmentAgent -in $usages) { 'ESC3' }
        if ($openEditors.Count) { 'ESC4' }
        if ($isOpen -and $allowsSignIn -and ($enrollmentFlags -band 0x80000)) { 'ESC9' }
        if ($isOpen -and $suppliesSubject -and $schemaVersion -eq 1) { 'ESC15' }
    )
    $published = @($publishedBy[$template.Name])
    $isPublished = $null -ne $publishedBy[$template.Name]
    if (-not $All -and -not ($risks.Count -and $isPublished)) { continue }

    [pscustomobject]@{
        Template          = $template.Name
        DisplayName       = $template.displayName
        Risk              = $risks
        PublishedBy       = if ($isPublished) { $published } else { @() }
        OpenEnrollment    = @($openEnrollers | ForEach-Object { Resolve-Identity -Sid $_ })
        OpenEditing       = @($openEditors | ForEach-Object { Resolve-Identity -Sid $_ })
        EnrollmentRights  = @($enrollers | Select-Object -Unique | ForEach-Object { Resolve-Identity -Sid $_ })
        SuppliesSubject   = $suppliesSubject
        AllowsSignIn      = $allowsSignIn
        ManagerApproval   = $needsApproval
        SignatureRequired = $needsSignature
        SchemaVersion     = $schemaVersion
    }
}
