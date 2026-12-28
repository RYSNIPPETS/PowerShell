<#
.SYNOPSIS
    Takes ownership of a folder and its contents using cmd.
#>

function Set-AdminOwnershipAndPermission {
    [CmdletBinding()] # Accepts legacy confirmation arguments
    param(
        [Parameter(Mandatory = $true, Position = 0)]
        [string]$Path,

        [Parameter(DontShow)]
        [switch]$Confirm
    )
    $ConfirmPreference = 'None'
    if ($Confirm) { Write-Verbose 'Confirmation is disabled for unattended execution.' }

    # --- Pre-Checks ---
    # Check if running as Administrator
    $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object System.Security.Principal.WindowsPrincipal($currentUser)
    if (-not $principal.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)) {
        Write-Error "This script must be run with Administrator privileges." -ErrorAction Stop
    }

    # Check if path exists
    if (-not (Test-Path $Path)) {
        Write-Error "The specified path '$Path' does not exist." -ErrorAction Stop
    }

    Write-Host "Attempting to take ownership of '$Path' recursively..."
    try {
        # Execute takeown
        takeown /R /A /F $Path /D Y # Changed /D N to /D Y to suppress prompt by default
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "takeown command finished with exit code $LASTEXITCODE. There might have been issues."
            # Depending on severity, you might want to stop here:
            # throw "takeown failed with exit code $LASTEXITCODE"
        }
        else {
            Write-Host "Ownership taken successfully (or command completed)."
        }

        Write-Host "Attempting to grant Administrators Full Control on '$Path' recursively..."
        # Execute icacls
        icacls $Path /grant Administrators:F /T /C
        if ($LASTEXITCODE -ne 0) {
            Write-Warning "icacls command finished with exit code $LASTEXITCODE. There might have been issues granting permissions."
            # throw "icacls failed with exit code $LASTEXITCODE"
        }
        else {
            Write-Host "Permissions granted successfully (or command completed)."
        }
    }
    catch {
        Write-Error "An error occurred while executing external commands: $($_.Exception.Message)"
    }
}

# --- How to use the function ---
# Save the code above as a .ps1 file (e.g., SetFolderOwnershipAndAccessCMD.ps1)
# Dot-source it in your PowerShell session: . .\SetFolderOwnershipAndAccessCMD.ps1
# Then call the function:
