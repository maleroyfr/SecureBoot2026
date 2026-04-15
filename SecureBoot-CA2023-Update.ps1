<#
.SYNOPSIS
    Intune Platform Script to check and trigger the Secure Boot CA 2023 update.

.DESCRIPTION
    Checks whether Secure Boot is enabled/supported, validates the required scheduled task,
    reads Secure Boot servicing state, and triggers the update when needed.
    
.NOTES
    Author: Mathieu LEROY https://mathieuleroy.fr/
    Original author: Florian Salzmann https://scloud.work/
#>

$ScriptName = "SecureBoot-CA2023-Update"
$LogPath = "$env:ProgramData\Microsoft\IntuneManagementExtension\Logs\$ScriptName.log"

$SecureBootPath = "HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot"
$ServicingPath  = "HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\Servicing"

$ScheduledTaskPath = "\Microsoft\Windows\PI\"
$ScheduledTaskName = "Secure-Boot-Update"

$DesiredAvailableUpdates = [int]0x5944

function Write-Log {
    param(
        [Parameter(Mandatory)]
        [string]$Message,

        [ValidateSet("INFO","WARN","ERROR")]
        [string]$Level = "INFO"
    )

    switch ($Level) {
        "INFO"  { Write-Host "[INFO] $Message" }
        "WARN"  { Write-Warning $Message }
        "ERROR" { Write-Error $Message }
    }
}

function Get-RegistryValueSafe {
    param(
        [Parameter(Mandatory)]
        [string]$Path,

        [Parameter(Mandatory)]
        [string]$Name
    )

    try {
        return Get-ItemPropertyValue -Path $Path -Name $Name -ErrorAction Stop
    }
    catch {
        return $null
    }
}

function Get-SecureBootState {
    # First try the cmdlet
    try {
        return [bool](Confirm-SecureBootUEFI -ErrorAction Stop)
    }
    catch {
        Write-Log "Confirm-SecureBootUEFI failed: $($_.Exception.Message)" -Level "WARN"
    }

    # Fallback to registry
    try {
        $regValue = Get-ItemPropertyValue -Path "HKLM:\SYSTEM\CurrentControlSet\Control\SecureBoot\State" -Name "UEFISecureBootEnabled" -ErrorAction Stop
        return [bool]$regValue
    }
    catch {
        Write-Log "Secure Boot registry fallback failed: $($_.Exception.Message)" -Level "WARN"
        return $false
    }
}

function Invoke-SecureBootCa2023Update {
    # Check Secure Boot state
    $secureBootEnabled = Get-SecureBootState
    if (-not $secureBootEnabled) {
        Write-Log "Secure Boot is disabled or not supported on this device. Cannot proceed." -Level "WARN"
        return 1
    }

    # Validate scheduled task
    $task = Get-ScheduledTask -TaskPath $ScheduledTaskPath -TaskName $ScheduledTaskName -ErrorAction SilentlyContinue
    if (-not $task) {
        Write-Log "Required scheduled task not found: $ScheduledTaskPath$ScheduledTaskName" -Level "ERROR"
        return 1
    }

    if ($task.State -eq "Disabled") {
        Write-Log "Required scheduled task is disabled: $ScheduledTaskPath$ScheduledTaskName" -Level "ERROR"
        return 1
    }

    # Read current registry state
    $status    = [string](Get-RegistryValueSafe -Path $ServicingPath -Name "UEFICA2023Status")
    $capable   = Get-RegistryValueSafe -Path $ServicingPath -Name "WindowsUEFICA2023Capable"
    $errorCode = Get-RegistryValueSafe -Path $ServicingPath -Name "UEFICA2023Error"
    $available = Get-RegistryValueSafe -Path $SecureBootPath -Name "AvailableUpdates"

    if ($null -eq $available) {
        $available = 0
    }

    Write-Log "Status=$status, Capable=$capable, AvailableUpdates=$('0x{0:X}' -f [int]$available), Error=$errorCode"

    if ([string]::IsNullOrWhiteSpace($status)) {
        $status = "NotStarted"
        Write-Log "UEFICA2023Status is empty or missing. Treating it as NotStarted." -Level "WARN"
    }

    switch ($status) {
        "Updated" {
            Write-Log "Secure Boot CA 2023 update is complete. No action needed."
            if ($null -ne $capable) {
                Write-Log "WindowsUEFICA2023Capable=$capable"
            }
            return 0
        }

        "InProgress" {
            if ($null -ne $errorCode -and [int]$errorCode -ne 0) {
                Write-Log "Update is in progress but UEFICA2023Error=$errorCode. Review the System event log." -Level "WARN"
            }
            else {
                Write-Log "Update is in progress. A reboot and/or the next scheduled task run may still be required."
            }
            return 0
        }

        "NotStarted" {
            # Merge bits instead of overwriting the whole value
            $newAvailable = ([int]$available -bor $DesiredAvailableUpdates)

            if ($newAvailable -ne [int]$available) {
                Set-ItemProperty -Path $SecureBootPath -Name "AvailableUpdates" -Value $newAvailable -Type DWord -ErrorAction Stop
                Write-Log "AvailableUpdates set to $('0x{0:X}' -f $newAvailable)"
            }
            else {
                Write-Log "Requested update bits are already present in AvailableUpdates."
            }

            Start-ScheduledTask -TaskPath $ScheduledTaskPath -TaskName $ScheduledTaskName -ErrorAction Stop
            Write-Log "Scheduled task triggered successfully. Reboot may be required."
            return 0
        }

        default {
            Write-Log "Unexpected UEFICA2023Status value: $status" -Level "ERROR"
            return 1
        }
    }
}

$exitCode = 1
$transcriptStarted = $false

try {
    Start-Transcript -Path $LogPath -Force | Out-Null
    $transcriptStarted = $true

    $exitCode = Invoke-SecureBootCa2023Update
}
catch {
    Write-Log "Unexpected error: $($_.Exception.Message)" -Level "ERROR"
    $exitCode = 1
}
finally {
    if ($transcriptStarted) {
        try {
            Stop-Transcript | Out-Null
        }
        catch {
            # Do not fail the script if transcript closure fails
        }
    }
}

exit $exitCode