#Requires -Version 5.1
<#
.SYNOPSIS
    WinUpdateGuard - Language-independent Windows 10 & 11 Update and Auto-Reboot Controller.
.DESCRIPTION
    Interactive utility to independently control Windows Automatic Updates, Auto-Reboots,
    Microsoft Store auto-updates, and Windows Defender scheduled updates.
    Built for Windows 10 and Windows 11 (Pro & Home) in any OS display language.

    Principles:
      * Every write is read back. "[OK]" is printed only if ALL steps were verified.
      * Nothing is changed unless a verified backup of the original state exists.
      * Restart protection is reported as it really is, never as a guarantee.
#>

# ==============================================================================
# METADATA & CONFIGURATION
# ==============================================================================
$ScriptName      = "WinUpdateGuard"
$ScriptVersion   = "1.4.2"
$ScriptAuthor    = "Juan Ignacio Peralta / grapako"
$ScriptAssistant = "Gemini Neon (High), Claude Opus 5.6 (High)"
$DataFormat      = 4

# Everything the tool needs to remember (original settings, history, open session) is in this one file,
# in the same folder as this script.
$BaseDir  = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$DataFile = Join-Path $BaseDir "WinUpdateGuard_Data.json"

# Universal Language-Independent SIDs
$SID_SYSTEM = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-18")
$SID_ADMINS = New-Object System.Security.Principal.SecurityIdentifier("S-1-5-32-544")

# Registry & Task Paths
$RegWU         = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate"
$RegAU         = "HKLM:\SOFTWARE\Policies\Microsoft\Windows\WindowsUpdate\AU"
$RegUX         = "HKLM:\SOFTWARE\Microsoft\WindowsUpdate\UX\Settings"
$RegStore      = "HKLM:\SOFTWARE\Policies\Microsoft\WindowsStore"
$RegDefSig     = "HKLM:\SOFTWARE\Policies\Microsoft\Windows Defender\Signature Updates"
$RegServices   = "HKLM:\SYSTEM\CurrentControlSet\Services"
$RegPending    = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired"
$TaskFolder    = "\Microsoft\Windows\UpdateOrchestrator"
$TaskFilesDir  = Join-Path $env:SystemRoot "System32\Tasks\Microsoft\Windows\UpdateOrchestrator"
$TaskCacheTree = "SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\Tree\Microsoft\Windows\UpdateOrchestrator"

$KeeperTaskName  = "WinUpdateGuard Active Hours Keeper"
$ManagedServices = @("wuauserv", "UsoSvc", "WaaSMedicSvc")

$RebootPolicyNames = @("NoAutoRebootWithLoggedOnUsers", "AlwaysAutoRebootAtScheduledTime", "AUPowerManagement", "RebootRelaunchTimeoutEnabled", "RebootRelaunchTimeout", "RebootWarningTimeoutEnabled", "RebootWarningTimeout")
$RebootHoursNames  = @("SetActiveHours", "ActiveHoursStart", "ActiveHoursEnd")
$RebootUxNames     = @("IsContinuousRestartEnabled", "RestartNotificationsAllowed2", "SmartActiveHoursState", "ActiveHoursStart", "ActiveHoursEnd", "UserChoiceActiveHoursStart", "UserChoiceActiveHoursEnd")
$PauseNames        = @("PauseFeatureUpdatesStartTime", "PauseFeatureUpdatesEndTime", "PauseQualityUpdatesStartTime", "PauseQualityUpdatesEndTime", "PauseUpdatesStartTime", "PauseUpdatesExpiryTime")
$DefenderNames     = @("ScheduleDay", "UpdateOnStartUp", "ForceUpdateFromMU")

# The ONLY registry values this tool backs up, writes or restores.
$ManagedRegistry = @(
    @{ Path = $RegWU;     Names = $RebootHoursNames },
    @{ Path = $RegAU;     Names = @("NoAutoUpdate", "AUOptions") + $RebootPolicyNames },
    @{ Path = $RegUX;     Names = @("FlightSettingsMaxPauseDays") + $PauseNames + $RebootUxNames },
    @{ Path = $RegStore;  Names = @("AutoDownload") },
    @{ Path = $RegDefSig; Names = $DefenderNames }
)

# ==============================================================================
# ELEVATION CHECK (LANGUAGE-INDEPENDENT VIA ADMIN SID)
# ==============================================================================
function Test-IsAdministrator {
    $identity  = [Security.Principal.WindowsIdentity]::GetCurrent()
    $principal = New-Object Security.Principal.WindowsPrincipal($identity)
    return $principal.IsInRole($SID_ADMINS)
}

# ==============================================================================
# TRANSPARENCY & CONFIRMATION HELPER
# ==============================================================================
function Confirm-TransparentAction {
    param(
        [string]$Title,
        [string[]]$WhatItDoes,
        [string[]]$Risks,
        [string[]]$HowToUndo,
        [switch]$Aggressive
    )
    Write-Host ""
    $borderColor = if ($Aggressive) { "Red" } else { "Cyan" }
    Write-Host "========================================================================" -ForegroundColor $borderColor
    if ($Aggressive) {
        Write-Host "  [WARNING - AGGRESSIVE MODE] $Title" -ForegroundColor Red
    } else {
        Write-Host "  [ACTION OVERVIEW] $Title" -ForegroundColor Cyan
    }
    Write-Host "========================================================================" -ForegroundColor $borderColor
    Write-Host "  WHAT IT DOES (Services, Policies & Scheduled Tasks):" -ForegroundColor White
    foreach ($line in $WhatItDoes) {
        Write-Host "    * $line" -ForegroundColor Gray
    }
    Write-Host ""
    Write-Host "  RISKS & SIDE EFFECTS:" -ForegroundColor Yellow
    foreach ($line in $Risks) {
        Write-Host "    * $line" -ForegroundColor Yellow
    }
    Write-Host ""
    Write-Host "  HOW TO UNDO / REVERT:" -ForegroundColor Green
    foreach ($line in $HowToUndo) {
        Write-Host "    * $line" -ForegroundColor Gray
    }
    Write-Host "========================================================================" -ForegroundColor $borderColor

    if ($Aggressive) {
        $ans = Read-Host "Type YES (uppercase) to confirm and apply (anything else cancels)"
        if ($ans -cne "YES") {
            Write-Host "[CANCELLED] No changes were made." -ForegroundColor Yellow
            return $false
        }
        return $true
    } else {
        $ans = Read-Host "Proceed with this change? [Y/N]"
        if ($ans -notmatch "^[Yy]$") {
            Write-Host "[CANCELLED] No changes were made." -ForegroundColor Yellow
            return $false
        }
        return $true
    }
}

# ==============================================================================
# CHANGE TRACKING (EVERY STEP IS VERIFIED; FAILURES ARE NEVER REPORTED AS OK)
# ==============================================================================
$script:StepFailures  = @()
$script:StepNotes     = @()
$script:StartupDrifts = @()
$script:AllowSystemFallback = $false
$script:LockMethod          = $null

# Clears the list of failed steps before an action.
function Start-ChangeSet {
    param([switch]$AllowSystem)
    $script:StepFailures = @()
    $script:StepNotes    = @()
    $script:AllowSystemFallback = [bool]$AllowSystem
}

# Records a step that could not be applied or verified.
function Add-StepFailure {
    param([string]$Message)
    $script:StepFailures += $Message
}

# Records information that is not a failure.
function Add-StepNote {
    param([string]$Message)
    $script:StepNotes += $Message
}

# Single place that prints and logs OK or INCOMPLETE.
function Complete-ChangeSet {
    param([string]$Action, [string]$Details, [string]$SuccessMessage)
    foreach ($n in $script:StepNotes) { Write-Host "  [NOTE] $n" -ForegroundColor Yellow }
    $failCount = @($script:StepFailures).Count
    if ($failCount -eq 0) {
        Update-ConfigLog -Action $Action -Details $Details
        Write-Host "[OK] $SuccessMessage" -ForegroundColor Green
        return
    }
    Write-Host "[INCOMPLETE] $failCount step(s) could NOT be applied or verified:" -ForegroundColor Red
    foreach ($f in $script:StepFailures) { Write-Host "    * $f" -ForegroundColor Yellow }
    Write-Host "  The status shown in the main menu reflects what is really in effect." -ForegroundColor Yellow
    Update-ConfigLog -Action "$($Action)_INCOMPLETE" -Details "$Details FAILED STEPS: $($script:StepFailures -join ' / ')"
}

# ==============================================================================
# LAZY PRIVILEGE HELPER (LOADED ONLY WHEN ACL / OWNERSHIP OPERATIONS ARE NEEDED)
# ==============================================================================
function Enable-AdminPrivileges {
    if (-not ([System.Management.Automation.PSTypeName]"WinUpdateGuard.PrivilegeHelper").Type) {
        try {
            Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;

namespace WinUpdateGuard {
    public static class PrivilegeHelper {
        [DllImport("advapi32.dll", ExactSpelling = true, SetLastError = true)]
        private static extern bool AdjustTokenPrivileges(IntPtr htok, bool disall, ref TokPriv1Luid newst, int len, IntPtr prev, IntPtr relen);

        [DllImport("kernel32.dll", ExactSpelling = true)]
        private static extern IntPtr GetCurrentProcess();

        [DllImport("advapi32.dll", ExactSpelling = true, SetLastError = true)]
        private static extern bool OpenProcessToken(IntPtr h, int acc, ref IntPtr phtok);

        [DllImport("advapi32.dll", SetLastError = true)]
        private static extern bool LookupPrivilegeValue(string host, string name, ref long pluid);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr hObject);

        [StructLayout(LayoutKind.Sequential, Pack = 1)]
        private struct TokPriv1Luid {
            public int Count;
            public long Luid;
            public int Attr;
        }

        private const int SE_PRIVILEGE_ENABLED = 0x00000002;
        private const int TOKEN_QUERY = 0x00000008;
        private const int TOKEN_ADJUST_PRIVILEGES = 0x00000020;

        public static bool EnablePrivilege(string privilegeName) {
            IntPtr htok = IntPtr.Zero;
            try {
                if (!OpenProcessToken(GetCurrentProcess(), TOKEN_ADJUST_PRIVILEGES | TOKEN_QUERY, ref htok))
                    return false;
                TokPriv1Luid tp = new TokPriv1Luid();
                tp.Count = 1;
                tp.Luid = 0;
                tp.Attr = SE_PRIVILEGE_ENABLED;
                if (!LookupPrivilegeValue(null, privilegeName, ref tp.Luid))
                    return false;
                return AdjustTokenPrivileges(htok, false, ref tp, 0, IntPtr.Zero, IntPtr.Zero);
            } finally {
                if (htok != IntPtr.Zero) CloseHandle(htok);
            }
        }
    }
}
"@ -ErrorAction Stop
        } catch {
            Write-Host "  [WARN] Could not initialize privilege helper: $($_.Exception.Message)" -ForegroundColor Yellow
            return $false
        }
    }

    try {
        [void][WinUpdateGuard.PrivilegeHelper]::EnablePrivilege("SeTakeOwnershipPrivilege")
        [void][WinUpdateGuard.PrivilegeHelper]::EnablePrivilege("SeRestorePrivilege")
        [void][WinUpdateGuard.PrivilegeHelper]::EnablePrivilege("SeBackupPrivilege")
        return $true
    } catch {
        return $false
    }
}

# ==============================================================================
# PERMISSION HELPERS (SDDL = TEXT FORM OF AN OBJECT'S OWNER AND PERMISSIONS)
# ==============================================================================
$AclSections     = [System.Security.AccessControl.AccessControlSections]"Access, Owner, Group"
$SystemDenyRegex = "\(D;[^)]*;;;SY\)"

# Opens a 64-bit HKLM key, read-only or with explicit rights.
function Open-HklmKey {
    param([string]$SubKeyPath, $Rights = $null)
    $base = [Microsoft.Win32.RegistryKey]::OpenBaseKey(
        [Microsoft.Win32.RegistryHive]::LocalMachine,
        [Microsoft.Win32.RegistryView]::Registry64
    )
    try {
        if ($null -eq $Rights) { return $base.OpenSubKey($SubKeyPath) }
        return $base.OpenSubKey(
            $SubKeyPath,
            [Microsoft.Win32.RegistryKeyPermissionCheck]::ReadWriteSubTree,
            [System.Security.AccessControl.RegistryRights]$Rights
        )
    } finally {
        $base.Close()
    }
}

# Reads owner + permissions of a key ($null if the key does not exist).
function Get-RegKeySddl {
    param([string]$SubKeyPath)
    $k = Open-HklmKey -SubKeyPath $SubKeyPath
    if ($null -eq $k) { return $null }
    try {
        return $k.GetAccessControl($AclSections).GetSecurityDescriptorSddlForm($AclSections)
    } finally {
        $k.Close()
    }
}

# Puts back owner + permissions of a key; throws on failure.
function Set-RegKeySddl {
    param([string]$SubKeyPath, [string]$Sddl)
    [void](Enable-AdminPrivileges)
    $k = Open-HklmKey -SubKeyPath $SubKeyPath -Rights "ChangePermissions, TakeOwnership, ReadPermissions"
    if ($null -eq $k) { throw "Registry key not found: $SubKeyPath" }
    try {
        $sec = New-Object System.Security.AccessControl.RegistrySecurity
        $sec.SetSecurityDescriptorSddlForm($Sddl, $AclSections)
        $k.SetAccessControl($sec)
    } finally {
        $k.Close()
    }
}

# Takes ownership of a key and gives Administrators full control; throws on failure.
function Grant-RegKeyAdminControl {
    param([string]$SubKeyPath)
    [void](Enable-AdminPrivileges)
    $k = Open-HklmKey -SubKeyPath $SubKeyPath -Rights "TakeOwnership"
    if ($null -eq $k) { throw "Registry key not found: $SubKeyPath" }
    try {
        $own = New-Object System.Security.AccessControl.RegistrySecurity
        $own.SetOwner($SID_ADMINS)
        $k.SetAccessControl($own)
    } finally {
        $k.Close()
    }

    $k = Open-HklmKey -SubKeyPath $SubKeyPath -Rights "ChangePermissions, ReadPermissions"
    try {
        $acl  = $k.GetAccessControl([System.Security.AccessControl.AccessControlSections]::Access)
        $rule = New-Object System.Security.AccessControl.RegistryAccessRule(
            $SID_ADMINS,
            [System.Security.AccessControl.RegistryRights]::FullControl,
            [System.Security.AccessControl.InheritanceFlags]::ContainerInherit,
            [System.Security.AccessControl.PropagationFlags]::None,
            [System.Security.AccessControl.AccessControlType]::Allow
        )
        $acl.SetAccessRule($rule)
        $k.SetAccessControl($acl)
    } finally {
        $k.Close()
    }
}

function Add-RegKeySystemDeny {
    param([string]$SubKeyPath)
    Grant-RegKeyAdminControl -SubKeyPath $SubKeyPath
    $k = Open-HklmKey -SubKeyPath $SubKeyPath -Rights "ChangePermissions, ReadPermissions"
    try {
        $acl  = $k.GetAccessControl([System.Security.AccessControl.AccessControlSections]::Access)
        $rule = New-Object System.Security.AccessControl.RegistryAccessRule(
            $SID_SYSTEM,
            [System.Security.AccessControl.RegistryRights]"SetValue, CreateSubKey, Delete, ChangePermissions, TakeOwnership",
            [System.Security.AccessControl.InheritanceFlags]::ContainerInherit,
            [System.Security.AccessControl.PropagationFlags]::None,
            [System.Security.AccessControl.AccessControlType]::Deny
        )
        $acl.AddAccessRule($rule)
        $k.SetAccessControl($acl)
    } finally {
        $k.Close()
    }
}

# Writes only the sections that were modified (Set-Acl rewrites them all).
function Set-FileSecurityObject {
    param([string]$FilePath, $Security)
    $fi = New-Object System.IO.FileInfo($FilePath)
    if ($PSVersionTable.PSEdition -eq "Core") {
        [System.IO.FileSystemAclExtensions]::SetAccessControl($fi, $Security)
    } else {
        $fi.SetAccessControl($Security)
    }
}

# Reads owner + permissions of a file ($null if it does not exist).
function Get-FileSddl {
    param([string]$FilePath)
    if (-not (Test-Path -LiteralPath $FilePath)) { return $null }
    return (Get-Acl -LiteralPath $FilePath -ErrorAction Stop).GetSecurityDescriptorSddlForm($AclSections)
}

# Puts back owner + permissions of a file; throws on failure.
function Set-FileSddl {
    param([string]$FilePath, [string]$Sddl)
    [void](Enable-AdminPrivileges)
    $sec = New-Object System.Security.AccessControl.FileSecurity
    $sec.SetSecurityDescriptorSddlForm($Sddl, $AclSections)
    Set-FileSecurityObject -FilePath $FilePath -Security $sec
}

function Add-FileSystemDeny {
    param([string]$FilePath)
    [void](Enable-AdminPrivileges)
    $own = New-Object System.Security.AccessControl.FileSecurity
    $own.SetOwner($SID_ADMINS)
    Set-FileSecurityObject -FilePath $FilePath -Security $own

    $acl = Get-Acl -LiteralPath $FilePath -ErrorAction Stop
    $allowAdmin = New-Object System.Security.AccessControl.FileSystemAccessRule(
        $SID_ADMINS,
        [System.Security.AccessControl.FileSystemRights]::FullControl,
        [System.Security.AccessControl.AccessControlType]::Allow
    )
    $denySystem = New-Object System.Security.AccessControl.FileSystemAccessRule(
        $SID_SYSTEM,
        [System.Security.AccessControl.FileSystemRights]"Write, Delete, ChangePermissions, TakeOwnership",
        [System.Security.AccessControl.AccessControlType]::Deny
    )
    $acl.SetAccessRule($allowAdmin)
    $acl.AddAccessRule($denySystem)
    Set-FileSecurityObject -FilePath $FilePath -Security $acl
}

# ==============================================================================
# REGISTRY VALUES & SERVICES
# ==============================================================================
function Get-RegVal {
    param([string]$Path, [string]$Name)
    if (-not (Test-Path $Path)) { return $null }
    try {
        $item = Get-ItemProperty -Path $Path -Name $Name -ErrorAction Stop
        return $item.$Name
    } catch {
        return $null
    }
}

# Writes and reads back; -ErrorAction Stop so "access denied" is really caught.
function Write-RegValue {
    param([string]$Path, [string]$Name, $Value, [string]$Type = "DWord")
    if (-not (Test-Path $Path)) {
        New-Item -Path $Path -Force -ErrorAction Stop | Out-Null
    }
    New-ItemProperty -Path $Path -Name $Name -Value $Value -PropertyType $Type -Force -ErrorAction Stop | Out-Null
    $now = Get-RegVal -Path $Path -Name $Name
    if ($null -eq $now -or [string]$now -ne [string]$Value) {
        throw "value read back is '$now' instead of '$Value'"
    }
}

function Set-RegVal {
    param([string]$Path, [string]$Name, $Value, [string]$Type = "DWord")
    try {
        Write-RegValue -Path $Path -Name $Name -Value $Value -Type $Type
    } catch {
        Add-StepFailure "Registry value $Name = $Value ($Path): $($_.Exception.Message)"
    }
}

function Remove-RegVal {
    param([string]$Path, [string]$Name)
    if ($null -eq (Get-RegVal -Path $Path -Name $Name)) { return }
    try {
        Remove-ItemProperty -Path $Path -Name $Name -Force -ErrorAction Stop
        if ($null -ne (Get-RegVal -Path $Path -Name $Name)) { throw "value is still present" }
    } catch {
        Add-StepFailure "Removing registry value $Name ($Path): $($_.Exception.Message)"
    }
}

function Get-ServiceStartType {
    param([string]$ServiceName)
    $val = Get-RegVal -Path "$RegServices\$ServiceName" -Name "Start"
    if ($null -eq $val) { return -1 }
    return [int]$val
}

function Format-StartType {
    param([int]$StartCode)
    switch ($StartCode) {
        2 { return "Auto (2)" }
        3 { return "Manual (3)" }
        4 { return "Disabled (4)" }
        default { return "Unknown ($StartCode)" }
    }
}

# Startup type according to Windows' own service manager (-1 if it cannot be read).
function Get-ServiceStartSeenByWindows {
    param([string]$ServiceName)
    $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
    if ($null -eq $svc -or $null -eq $svc.StartType) { return -1 }
    return [int]$svc.StartType
}

# Uses Windows' official method first and the Registry only if that is denied; checks the result in both places.
function Set-ServiceStartSafe {
    param(
        [string]$ServiceName,
        [int]$StartType,
        [switch]$StopNow,
        [switch]$StartNow
    )
    $svcRegPath = "$RegServices\$ServiceName"
    $subKeyPath = "SYSTEM\CurrentControlSet\Services\$ServiceName"

    if (-not (Test-Path $svcRegPath)) {
        Add-StepNote "Service $ServiceName does not exist on this system (skipped)."
        return
    }
    $wasDisabled = ((Get-ServiceStartType -ServiceName $ServiceName) -eq 4)

    if ((Get-ServiceStartType -ServiceName $ServiceName) -ne $StartType -or (Get-ServiceStartSeenByWindows -ServiceName $ServiceName) -notin @(-1, $StartType)) {
        $officialNames = @{ 2 = "Automatic"; 3 = "Manual"; 4 = "Disabled" }
        try {
            Set-Service -Name $ServiceName -StartupType $officialNames[$StartType] -ErrorAction Stop
        } catch {
            # Windows protects some services (such as WaaSMedicSvc) from this method; the Registry is tried next.
        }
    }

    if ((Get-ServiceStartType -ServiceName $ServiceName) -ne $StartType) {
        try {
            Write-RegValue -Path $svcRegPath -Name "Start" -Value $StartType -Type "DWord"
        } catch {
            $originalSddl = $null
            try {
                $originalSddl = Get-RegKeySddl -SubKeyPath $subKeyPath
                if (-not $originalSddl) { throw "original permissions could not be read, so they were not touched" }
                Grant-RegKeyAdminControl -SubKeyPath $subKeyPath
                Write-RegValue -Path $svcRegPath -Name "Start" -Value $StartType -Type "DWord"
            } catch {
                Add-StepFailure "Service $ServiceName startup -> $(Format-StartType $StartType): $($_.Exception.Message)"
            } finally {
                if ($originalSddl) {
                    try {
                        if ((Get-RegKeySddl -SubKeyPath $subKeyPath) -ne $originalSddl) {
                            Set-RegKeySddl -SubKeyPath $subKeyPath -Sddl $originalSddl
                        }
                    } catch {
                        Add-StepFailure "Original permissions of service key $ServiceName were not put back: $($_.Exception.Message)"
                    }
                }
            }
        }
    }

    $seen = Get-ServiceStartSeenByWindows -ServiceName $ServiceName
    if ($seen -ne -1 -and $seen -ne $StartType -and (Get-ServiceStartType -ServiceName $ServiceName) -eq $StartType) {
        Add-StepNote "Service $($ServiceName): the change is saved, but Windows still uses '$(Format-StartType $seen)' until the next restart."
    }

    if ($StopNow) {
        Stop-Service -Name $ServiceName -Force -ErrorAction SilentlyContinue
        $svc = Get-Service -Name $ServiceName -ErrorAction SilentlyContinue
        if ($svc -and $svc.Status -ne "Stopped") {
            Add-StepNote "Service $ServiceName is still running now; the new startup type applies from the next restart."
        }
    }
    if ($StartNow -or ($wasDisabled -and $StartType -eq 2)) {
        try {
            Start-Service -Name $ServiceName -ErrorAction Stop
        } catch {
            Add-StepNote "Service $ServiceName could not be started now: $($_.Exception.Message)"
        }
    }
}

function Get-SystemInfo {
    $cv      = "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion"
    $build   = 0
    $rawBld  = Get-RegVal -Path $cv -Name "CurrentBuildNumber"
    if ($rawBld) { [void][int]::TryParse([string]$rawBld, [ref]$build) }
    $ubr     = Get-RegVal -Path $cv -Name "UBR"
    $dispVer = Get-RegVal -Path $cv -Name "DisplayVersion"
    if (-not $dispVer) { $dispVer = Get-RegVal -Path $cv -Name "ReleaseId" }
    $edition = [string](Get-RegVal -Path $cv -Name "EditionID")
    $osLabel = if ($build -ge 22000) { "Windows 11" } else { "Windows 10" }
    $isHome  = ($edition -match "Core")

    return [PSCustomObject]@{
        OSName         = "$osLabel $edition"
        DisplayVersion = $dispVer
        BuildFull      = "$build.$ubr"
        BuildNumber    = $build
        EditionID      = $edition
        IsHome         = $isHome
    }
}

# ==============================================================================
# UPDATEORCHESTRATOR RESTART TASKS (READ ONE BY ONE THROUGH THE TASK SCHEDULER API)
# ==============================================================================
# Task Scheduler API. Get-ScheduledTask is not used because it can fail for the whole folder.
function Get-TaskFolderCom {
    $service = New-Object -ComObject "Schedule.Service"
    $service.Connect()
    return $service.GetFolder($TaskFolder)
}

# Names registered in Task Scheduler's registry cache.
function Get-TaskCacheNames {
    return @(Get-ChildItem -Path "HKLM:\$TaskCacheTree" -ErrorAction SilentlyContinue | ForEach-Object { $_.PSChildName })
}

# Names of the task files on disk.
function Get-TaskFileNames {
    return @(Get-ChildItem -LiteralPath $TaskFilesDir -Force -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer } | ForEach-Object { $_.Name })
}

# State of the restart tasks, read one by one; an unreadable task is reported, never hidden.
function Get-TaskStatusList {
    param([string]$NamePattern = "^Reboot|^USO_UxBroker$")
    $files  = @(Get-TaskFileNames)
    $cached = @(Get-TaskCacheNames)
    $names  = @(($files + $cached) | Where-Object { $_ -match $NamePattern } | Sort-Object -Unique)
    $folder = $null
    $folderError = ""
    try { $folder = Get-TaskFolderCom } catch { $folderError = $_.Exception.Message }

    foreach ($name in $names) {
        $hasFile  = $files -contains $name
        $hasCache = $cached -contains $name
        $state    = "Unreadable"
        $message  = $folderError
        if ($null -ne $folder) {
            try {
                $task  = $folder.GetTask($name)
                $state = if ($task.Enabled) { "Enabled" } else { "Disabled" }
            } catch {
                $message = $_.Exception.Message
                if (-not $hasCache) { $state = "NotRegistered" }
            }
        }
        [PSCustomObject]@{
            Name     = $name
            State    = $state
            HasFile  = $hasFile
            HasCache = $hasCache
            Locked   = (Test-RebootTaskLocked -Name $name -HasFile $hasFile -HasCache $hasCache)
            Message  = $message
        }
    }
}

function Test-RebootTaskLocked {
    param([string]$Name, [bool]$HasFile, [bool]$HasCache)
    try {
        if ($HasFile -and ((Get-FileSddl -FilePath (Join-Path $TaskFilesDir $Name)) -match $SystemDenyRegex)) { return $true }
        if ($HasCache -and ((Get-RegKeySddl -SubKeyPath "$TaskCacheTree\$Name") -match $SystemDenyRegex)) { return $true }
    } catch {}
    return $false
}

# Runs Windows' own schtasks.exe once as SYSTEM through a temporary task that is always deleted.
function Invoke-TaskChangeAsSystem {
    param([string]$Name, [bool]$Enabled, [switch]$InRoot)
    if ($Name -notmatch "^[A-Za-z0-9_]+$") { throw "unexpected task name" }
    $switchText = if ($Enabled) { "/ENABLE" } else { "/DISABLE" }
    $target     = if ($InRoot) { "\$Name" } else { "$TaskFolder\$Name" }
    $tempName   = "WinUpdateGuard_Temp_" + [guid]::NewGuid().ToString("N")
    $service    = New-Object -ComObject "Schedule.Service"
    $service.Connect()
    $root = $service.GetFolder("\")
    $definition = $service.NewTask(0)
    $definition.RegistrationInfo.Description  = "WinUpdateGuard: one-time change of a restart task. Safe to delete."
    $definition.Principal.UserId              = "S-1-5-18"
    $definition.Principal.LogonType           = 5
    $definition.Principal.RunLevel            = 1
    $definition.Settings.ExecutionTimeLimit   = "PT1M"
    $definition.Settings.DisallowStartIfOnBatteries = $false
    $definition.Settings.StopIfGoingOnBatteries     = $false
    $action = $definition.Actions.Create(0)
    $action.Path      = Join-Path $env:SystemRoot "System32\schtasks.exe"
    $action.Arguments = "/Change /TN `"$target`" $switchText"
    $registered = $false
    try {
        [void]$root.RegisterTaskDefinition($tempName, $definition, 6, "S-1-5-18", $null, 5)
        $registered = $true
        [void]$root.GetTask($tempName).Run($null)
        Wait-TaskFinished -Folder $root -Name $tempName -TimeoutSeconds 30
    } finally {
        if ($registered) {
            try {
                $root.DeleteTask($tempName, 0)
            } catch {
                Add-StepFailure "Temporary task '$tempName' could not be deleted; delete it in Task Scheduler (taskschd.msc)."
            }
        }
    }
}

# Waits until a task has run and checks its exit code; throws on timeout or error.
function Wait-TaskFinished {
    param($Folder, [string]$Name, [int]$TimeoutSeconds)
    # 267011 = has not run yet, 267009 = is running (Task Scheduler status codes)
    for ($i = 0; $i -lt ($TimeoutSeconds * 2); $i++) {
        Start-Sleep -Milliseconds 500
        $code = [int]$Folder.GetTask($Name).LastTaskResult
        if ($code -notin @(267009, 267011)) {
            if ($code -ne 0) { throw "Windows returned code $code" }
            return
        }
    }
    throw "no answer after $TimeoutSeconds seconds"
}

# Re-reads one task from Windows.
function Test-TaskEnabledIs {
    param([string]$Name, [bool]$Expected)
    return ([bool](Get-TaskFolderCom).GetTask($Name).Enabled -eq $Expected)
}

# Changes one task and reads it back; repeats it as SYSTEM only where that action's confirmation screen says so.
function Set-RebootTaskEnabled {
    param([string]$Name, [bool]$Enabled)
    $word = if ($Enabled) { "enabled" } else { "disabled" }
    try {
        try {
            $task = (Get-TaskFolderCom).GetTask($Name)
            $task.Enabled = $Enabled
            if (-not (Test-TaskEnabledIs -Name $Name -Expected $Enabled)) { throw "Windows kept the previous state" }
        } catch {
            $firstError = $_.Exception.Message
            if (-not $script:AllowSystemFallback) { throw "$firstError Strict Hardened Lock (Main Menu -> [4] -> [2]) can retry with the SYSTEM account." }
            Invoke-TaskChangeAsSystem -Name $Name -Enabled $Enabled
            if (-not (Test-TaskEnabledIs -Name $Name -Expected $Enabled)) { throw "Windows kept the previous state, even with the SYSTEM account" }
            Add-StepNote "Task '$Name' was $word with the SYSTEM account, because Windows denied it to administrators."
        }
    } catch {
        Add-StepFailure "Task '$Name' could not be $($word): $($_.Exception.Message)"
    }
}

# Turns off every restart task that is on; lifts our own lock only while doing it.
function Disable-RebootTasks {
    foreach ($t in @(Get-TaskStatusList)) {
        $hadLock = $t.Locked
        if ($hadLock -and $t.State -in @("Enabled", "Unreadable")) {
            Unlock-RebootTaskAcls -OnlyName $t.Name
            $t = @(Get-TaskStatusList | Where-Object { $_.Name -eq $t.Name })[0]
        }
        if ($t.State -eq "Unreadable") {
            Add-StepFailure "Task '$($t.Name)' is registered but could not be read: $($t.Message)"
        } elseif ($t.State -eq "Enabled") {
            Set-RebootTaskEnabled -Name $t.Name -Enabled $false
        }
        if ($hadLock -and -not (Test-RebootTaskLocked -Name $t.Name -HasFile $t.HasFile -HasCache $t.HasCache) -and $script:AllowSystemFallback) {
            [void](Lock-RebootTaskAcls -OnlyName $t.Name)
        }
    }
}

# Returns each task to its original state.
function Restore-TaskBaseline {
    param($Backup)
    foreach ($t in @(Get-TaskStatusList)) {
        $original = $Backup.Tasks.$($t.Name)
        if ($original -eq "Enabled" -and $t.State -eq "Disabled") {
            Set-RebootTaskEnabled -Name $t.Name -Enabled $true
        } elseif ($original -eq "Disabled" -and $t.State -eq "Enabled") {
            Set-RebootTaskEnabled -Name $t.Name -Enabled $false
        } elseif ($original -in @("Enabled", "Disabled") -and $t.State -ne $original) {
            Add-StepFailure "Task '$($t.Name)' was $original originally and is now $($t.State)."
        }
    }
}

# ==============================================================================
# ACTIVE HOURS KEEPER (WINDOWS ALLOWS 18 HOURS AT MOST, SO THE WINDOW MOVES WITH THE CLOCK)
# ==============================================================================
# Main folder of Task Scheduler.
function Get-RootTaskFolder {
    $service = New-Object -ComObject "Schedule.Service"
    $service.Connect()
    return $service.GetFolder("\")
}

# Is this hour inside the window Start -> End (which may cross midnight)?
function Test-HourCovered {
    param($Start, $End, [int]$Hour)
    if ($null -eq $Start -or $null -eq $End -or [int]$Start -eq [int]$End) { return $false }
    if ([int]$Start -lt [int]$End) { return ($Hour -ge [int]$Start -and $Hour -lt [int]$End) }
    return ($Hour -ge [int]$Start -or $Hour -lt [int]$End)
}

# "On" only if the task is enabled AND the current hour is really covered.
function Get-KeeperStatus {
    try {
        $task = (Get-RootTaskFolder).GetTask($KeeperTaskName)
    } catch {
        return "Off"
    }
    if (-not $task.Enabled) { return "Disabled" }
    if ((Get-RegVal -Path $RegWU -Name "SetActiveHours") -eq 1) { return "Overridden by a fixed-hours policy" }
    $start = Get-RegVal -Path $RegUX -Name "ActiveHoursStart"
    $end   = Get-RegVal -Path $RegUX -Name "ActiveHoursEnd"
    if (-not (Test-HourCovered -Start $start -End $end -Hour (Get-Date).Hour)) { return "Not covering the current hour" }
    return "On"
}

# Does the hourly task also turn off the restart tasks?
function Test-KeeperSweeps {
    try {
        return ((Get-RootTaskFolder).GetTask($KeeperTaskName).Xml -match "schtasks\.exe")
    } catch {
        return $false
    }
}

# Hourly SYSTEM task that sets Active Hours from 2 h before to 16 h after now. The command is stored inside the task, not in a file others could edit.
function Install-ActiveHoursKeeper {
    param([switch]$SweepTasks)
    foreach ($n in $RebootHoursNames) { Remove-RegVal -Path $RegWU -Name $n }
    $now = Get-Date
    foreach ($n in @("ActiveHoursStart", "UserChoiceActiveHoursStart")) { Set-RegVal -Path $RegUX -Name $n -Value $now.AddHours(-2).Hour -Type "DWord" }
    foreach ($n in @("ActiveHoursEnd", "UserChoiceActiveHoursEnd"))     { Set-RegVal -Path $RegUX -Name $n -Value $now.AddHours(16).Hour -Type "DWord" }
    try {
        Register-KeeperTask -SweepTasks:$SweepTasks
        if ($SweepTasks -and -not (Test-KeeperSweeps)) { throw "the hourly check of restart tasks is missing" }
        if ((Get-KeeperStatus) -ne "On") { throw "status after installing it: $(Get-KeeperStatus)" }
    } catch {
        Add-StepFailure "Active Hours Keeper: $($_.Exception.Message)"
    }
}

# Creates the keeper task, runs it once and checks its result; throws on failure.
function Register-KeeperTask {
    param([switch]$SweepTasks)
    # No percent signs or $-parenthesis here: Task Scheduler would treat them as variables.
    $command = "`$d=Get-Date;`$p='$RegUX';" +
               "foreach(`$n in 'ActiveHoursStart','UserChoiceActiveHoursStart'){Set-ItemProperty -Path `$p -Name `$n -Value `$d.AddHours(-2).Hour -Type DWord -ErrorAction Stop};" +
               "foreach(`$n in 'ActiveHoursEnd','UserChoiceActiveHoursEnd'){Set-ItemProperty -Path `$p -Name `$n -Value `$d.AddHours(16).Hour -Type DWord -ErrorAction Stop}"
    if ($SweepTasks) {
        $names = @(Get-TaskStatusList | Where-Object { $_.HasCache -and $_.Name -match "^[A-Za-z0-9_]+$" } | ForEach-Object { "'$($_.Name)'" }) -join ","
        if ($names) {
            $command = "foreach(`$t in $names){& `$env:SystemRoot\System32\schtasks.exe /Change /TN ('$TaskFolder\'+`$t) /DISABLE 2>&1|Out-Null};" + $command
        }
    }
    $service = New-Object -ComObject "Schedule.Service"
    $service.Connect()
    $root = $service.GetFolder("\")
    $definition = $service.NewTask(0)
    $definition.RegistrationInfo.Description  = "WinUpdateGuard: every hour, moves Windows Active Hours so the current time is always inside them and Windows Update does not restart the PC. In Strict mode it also turns the Windows Update restart tasks off again. Remove it from WinUpdateGuard: Main Menu -> [4] -> [3]."
    $definition.Principal.UserId              = "S-1-5-18"
    $definition.Principal.LogonType           = 5
    $definition.Principal.RunLevel            = 1
    $definition.Settings.ExecutionTimeLimit   = "PT5M"
    $definition.Settings.StartWhenAvailable   = $true
    $definition.Settings.DisallowStartIfOnBatteries = $false
    $definition.Settings.StopIfGoingOnBatteries     = $false
    $daily = $definition.Triggers.Create(2)
    $daily.StartBoundary       = (Get-Date).Date.ToString("yyyy-MM-ddTHH:mm:ss")
    $daily.DaysInterval        = 1
    $daily.Repetition.Interval = "PT1H"
    $daily.Repetition.Duration = "P1D"
    [void]$definition.Triggers.Create(8)
    $action = $definition.Actions.Create(0)
    $action.Path      = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
    $action.Arguments = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -Command `"$command`""
    [void]$root.RegisterTaskDefinition($KeeperTaskName, $definition, 6, "S-1-5-18", $null, 5)
    [void]$root.GetTask($KeeperTaskName).Run($null)
    Wait-TaskFinished -Folder $root -Name $KeeperTaskName -TimeoutSeconds 60
}

# Deletes the keeper task and checks that it is gone.
function Remove-ActiveHoursKeeper {
    if ((Get-KeeperStatus) -eq "Off") { return }
    try {
        (Get-RootTaskFolder).DeleteTask($KeeperTaskName, 0)
        if ((Get-KeeperStatus) -ne "Off") { throw "the task is still there" }
    } catch {
        Add-StepFailure "Active Hours Keeper could not be removed: $($_.Exception.Message)"
    }
}

# ==============================================================================
# LIVE STATE
# ==============================================================================
# What is really in effect now. Partial protections are shown as partial.
function Get-LiveState {
    $noAutoUpdate = Get-RegVal -Path $RegAU -Name "NoAutoUpdate"
    $auOptions    = Get-RegVal -Path $RegAU -Name "AUOptions"
    $pauseExpiry  = Get-RegVal -Path $RegUX -Name "PauseUpdatesExpiryTime"
    $wuStart      = Get-ServiceStartType -ServiceName "wuauserv"
    $usoStart     = Get-ServiceStartType -ServiceName "UsoSvc"
    $waasStart    = Get-ServiceStartType -ServiceName "WaaSMedicSvc"

    $pauseActive = $false
    if ($pauseExpiry) {
        try {
            $expDate = [DateTime]::Parse($pauseExpiry, [System.Globalization.CultureInfo]::InvariantCulture).ToUniversalTime()
            if ($expDate -gt (Get-Date).ToUniversalTime()) { $pauseActive = $true }
        } catch {}
    }

    $disabledServices = @()
    if ($wuStart -eq 4)   { $disabledServices += "wuauserv" }
    if ($usoStart -eq 4)  { $disabledServices += "UsoSvc" }
    if ($waasStart -eq 4) { $disabledServices += "WaaSMedicSvc" }

    $wuMode = "Default"
    if ($disabledServices.Count -eq 3 -and $noAutoUpdate -eq 1) {
        $wuMode = "Strict Hard Lock"
    } elseif ($disabledServices.Count -gt 0) {
        $wuMode = "Partial Lock (Disabled: $($disabledServices -join ', '))"
    } elseif ($noAutoUpdate -eq 1) {
        $wuMode = "Automatic Updates Off by Policy (NoAutoUpdate=1)"
    } elseif ($pauseActive) {
        $wuMode = "Extended UX Pause (Until $pauseExpiry)"
    } elseif ($auOptions -eq 2) {
        $wuMode = "Notify Only (AUOptions=2)"
    } elseif ($null -ne $auOptions) {
        $wuMode = "Other Policy (AUOptions=$auOptions)"
    }

    $policiesOn = ((Get-RegVal -Path $RegAU -Name "NoAutoRebootWithLoggedOnUsers") -eq 1) -and
                  ((Get-RegVal -Path $RegAU -Name "AlwaysAutoRebootAtScheduledTime") -eq 0)
    $keeper     = Get-KeeperStatus

    $tasks      = @(Get-TaskStatusList)
    $registered = @($tasks | Where-Object { $_.State -ne "NotRegistered" })
    $active     = @($tasks | Where-Object { $_.State -eq "Enabled" })
    $unreadable = @($tasks | Where-Object { $_.State -eq "Unreadable" })
    $lockable   = @($tasks | Where-Object { $_.Name -match "^Reboot" })
    $locked     = @($lockable | Where-Object { $_.Locked })
    $tasksSafe  = ($registered.Count -gt 0 -and $active.Count -eq 0 -and $unreadable.Count -eq 0)
    $taskText   = "$($active.Count) of $($registered.Count) restart tasks active, $($unreadable.Count) unreadable"

    $missing = @()
    if (-not $policiesOn)      { $missing += "restart policies" }
    if ($keeper -ne "On")      { $missing += "24-hour Active Hours" }
    if (-not $tasksSafe)       { $missing += "restart tasks ($taskText)" }
    $allLocked = ($lockable.Count -gt 0 -and $locked.Count -eq $lockable.Count)

    $sweeps    = ($keeper -eq "On" -and (Test-KeeperSweeps))
    if ($missing.Count -eq 0 -and $allLocked) {
        $rebootMode = "Strict Hardened Lock (Policies + 24h Active Hours + Tasks Disabled + Locked)"
    } elseif ($missing.Count -eq 0 -and $sweeps) {
        $rebootMode = "Strict Hourly Guard (Policies + 24h Active Hours + Tasks Disabled + Re-checked Every Hour)"
    } elseif ($missing.Count -eq 0) {
        $rebootMode = "Standard Block (Policies + 24h Active Hours + Tasks Disabled)"
    } elseif ($policiesOn -or $keeper -ne "Off") {
        $rebootMode = "Partial (missing: $($missing -join '; '))"
    } else {
        $rebootMode = "Default (Unprotected)"
    }

    $storeMode = if ($wuStart -eq 4) { "Not Working (the Windows Update service is off)" } elseif ((Get-RegVal -Path $RegStore -Name "AutoDownload") -eq 2) { "Manual Only (AutoDownload=2)" } else { "Default (Automatic)" }

    $defenderMode = if ((Get-RegVal -Path $RegDefSig -Name "ScheduleDay") -eq 8 -and (Get-RegVal -Path $RegDefSig -Name "UpdateOnStartUp") -eq 0) {
        "Manual Policy (Scheduled and Startup Checks Off)"
    } else {
        "Default (Windows-managed)"
    }

    return [PSCustomObject]@{
        WindowsUpdateMode = $wuMode
        AutoRebootMode    = $rebootMode
        StoreUpdateMode   = $storeMode
        DefenderMode      = $defenderMode
        PauseExpiry       = if ($pauseActive) { $pauseExpiry } else { "None" }
        WuauservStart     = Format-StartType $wuStart
        UsoSvcStart       = Format-StartType $usoStart
        WaaSMedicStart    = Format-StartType $waasStart
        RebootTasks       = $taskText
        AclLocked         = "$($locked.Count) of $($lockable.Count)"
        Keeper            = $keeper
        Sweeps            = $sweeps
        PoliciesOn        = $policiesOn
        Protected         = ($rebootMode -match "^(Strict|Standard)")
        Tasks             = $tasks
    }
}

# ==============================================================================
# DATA FILE AND BACKUP (VERIFIED ORIGINAL SETTINGS; NO BACKUP = NO CHANGES)
# ==============================================================================
# Anonymous identifier of this PC. If the folder is synced or copied to another PC, the tool must not
# restore there the original settings of this one.
function Get-PcId {
    $guid = [string](Get-RegVal -Path "HKLM:\SOFTWARE\Microsoft\Cryptography" -Name "MachineGuid")
    $sha  = [System.Security.Cryptography.SHA256]::Create()
    try {
        $bytes = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes("WinUpdateGuard|$guid"))
    } finally {
        $sha.Dispose()
    }
    return ([System.BitConverter]::ToString($bytes) -replace "-", "").Substring(0, 16)
}

# Reads the data file. A missing file is normal (first use); a damaged one throws, so it is never overwritten.
function Get-ToolData {
    if (-not (Test-Path -LiteralPath $DataFile)) {
        return [PSCustomObject]@{ DataFormat = $DataFormat; PcId = (Get-PcId); Original = $null; Session = $null; LastState = $null; History = @() }
    }
    $data = $null
    try { $data = Get-Content -LiteralPath $DataFile -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json } catch {}
    if ($null -eq $data -or $data.DataFormat -ne $DataFormat) {
        throw "The data file is damaged or comes from another version: $DataFile. If you cannot recover it, delete it and open the tool again: the restart protection can still be removed."
    }
    if ($data.PcId -and $data.PcId -ne (Get-PcId)) {
        throw "WinUpdateGuard_Data.json in this folder belongs to ANOTHER PC. Copy only WinUpdateGuard.ps1 and Launch-WinUpdateGuard.bat to a separate folder for this PC."
    }
    return $data
}

# Changes ONE part of the data file (Original, Session, LastState or History). Writes a temporary file,
# checks it, and only then replaces the real one. Throws on failure.
function Save-ToolData {
    param([hashtable]$Changes)
    $data = Get-ToolData
    foreach ($name in $Changes.Keys) { $data.$name = $Changes[$name] }
    $data | Add-Member -NotePropertyName "PcId" -NotePropertyValue (Get-PcId) -Force
    $temp = "$DataFile.tmp"
    Set-Content -LiteralPath $temp -Value ($data | ConvertTo-Json -Depth 8) -Encoding UTF8 -ErrorAction Stop
    $check = Get-Content -LiteralPath $temp -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
    if ($check.DataFormat -ne $DataFormat -or ($null -eq $check.Original) -ne ($null -eq $data.Original)) { throw "the data file could not be read back" }
    Move-Item -LiteralPath $temp -Destination $DataFile -Force -ErrorAction Stop
}

# Defender preferences this tool can change ($null if unavailable).
function Get-DefenderPreference {
    if (-not (Get-Command Get-MpPreference -ErrorAction SilentlyContinue)) { return $null }
    try {
        $p = Get-MpPreference -ErrorAction Stop
        return @{
            SignatureScheduleDay                = [int]$p.SignatureScheduleDay
            CheckForSignaturesBeforeRunningScan = [bool]$p.CheckForSignaturesBeforeRunningScan
        }
    } catch {
        return $null
    }
}

# Returns $true only if the original settings of this PC are saved and verified.
function Ensure-InitialBackup {
    if ($null -ne (Get-ToolData).Original) { return $true }

    try {
        $sys   = Get-SystemInfo
        $state = Get-LiveState
        if (Test-ProtectionPresent -State $state) {
            throw "restart protection is on, but the file with your previous settings is missing. Remove the protection first with Main Menu -> [4] -> [3]; after that, every option works again."
        }

        $regSnapshot = @{}
        foreach ($entry in $ManagedRegistry) {
            $subMap = @{}
            foreach ($n in $entry.Names) {
                $val = Get-RegVal -Path $entry.Path -Name $n
                if ($null -ne $val) { $subMap[$n] = $val }
            }
            $regSnapshot[$entry.Path] = $subMap
        }

        $svcSnapshot = @{}
        foreach ($s in $ManagedServices) { $svcSnapshot[$s] = Get-ServiceStartType -ServiceName $s }

        $taskSnapshot = @{}
        $fileSddl     = @{}
        $cacheSddl    = @{}
        foreach ($t in $state.Tasks) {
            $taskSnapshot[$t.Name] = $t.State
            try {
                if ($t.HasFile)  { $fileSddl[$t.Name]  = Get-FileSddl -FilePath (Join-Path $TaskFilesDir $t.Name) }
                if ($t.HasCache) { $cacheSddl[$t.Name] = Get-RegKeySddl -SubKeyPath "$TaskCacheTree\$($t.Name)" }
            } catch {
                Write-Host "  [NOTE] Permissions of task '$($t.Name)' could not be saved; the strict lock will skip it." -ForegroundColor Yellow
            }
        }

        Save-ToolData -Changes @{ Original = [PSCustomObject]@{
            BackupCreatedUtc = (Get-Date).ToUniversalTime().ToString("yyyy-MM-dd HH:mm:ss")
            ScriptVersion    = $ScriptVersion
            OS               = "$($sys.OSName) ($($sys.BuildFull))"
            OriginalState    = @{
                WindowsUpdate = $state.WindowsUpdateMode
                AutoReboot    = $state.AutoRebootMode
                Store         = $state.StoreUpdateMode
                Defender      = $state.DefenderMode
            }
            Registry         = $regSnapshot
            Services         = $svcSnapshot
            Tasks            = $taskSnapshot
            TaskFileSddl     = $fileSddl
            TaskCacheSddl    = $cacheSddl
            Defender         = Get-DefenderPreference
        } }
        Write-Host "  [OK] Original settings saved and verified." -ForegroundColor Green
        return $true
    } catch {
        Write-Host "[ABORTED] The backup of the original settings could not be created: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "  No changes were made." -ForegroundColor Yellow
        return $false
    }
}

# Original value if there was one, removed if there was none; only for values in $ManagedRegistry.
function Restore-RegistryBaseline {
    param($Backup, [string]$Path, [string[]]$Names)
    foreach ($n in $Names) {
        $original = $Backup.Registry.$Path.$n
        if ($null -eq $original) {
            Remove-RegVal -Path $Path -Name $n
        } elseif ($original -is [datetime]) {
            Set-RegVal -Path $Path -Name $n -Value $original.ToUniversalTime().ToString("yyyy-MM-ddTHH:mm:ssZ") -Type "String"
        } elseif ($original -is [string]) {
            Set-RegVal -Path $Path -Name $n -Value $original -Type "String"
        } else {
            Set-RegVal -Path $Path -Name $n -Value $original -Type "DWord"
        }
    }
}

# Original startup type, or the Windows default if the original was already Disabled.
function Get-ServiceTargetStart {
    param([string]$ServiceName)
    $backup = (Get-ToolData).Original
    if ($backup) {
        $original = [int]$backup.Services.$ServiceName
        if ($original -in @(2, 3)) { return $original }
    }
    if ($ServiceName -eq "UsoSvc" -and (Get-SystemInfo).BuildNumber -ge 17134) { return 2 }
    return 3
}

# Original startup type of the three update services (starts the automatic ones again).
function Restore-UpdateServices {
    param([switch]$OnlyIfDisabled)
    foreach ($s in $ManagedServices) {
        if ($OnlyIfDisabled -and (Get-ServiceStartType -ServiceName $s) -ne 4) { continue }
        Set-ServiceStartSafe -ServiceName $s -StartType (Get-ServiceTargetStart -ServiceName $s)
    }
}

# ==============================================================================
# HISTORY AND DRIFT DETECTION
# ==============================================================================
# Records what was done and the resulting state. The history keeps the last 300 entries.
function Update-ConfigLog {
    param(
        [string]$Action,
        [string]$Details
    )
    $sys   = Get-SystemInfo
    $state = Get-LiveState
    $now   = (Get-Date).ToString("yyyy-MM-dd HH:mm:ss")
    try {
        $entry   = "[$now] [$Action] $Details | WU=$($state.WindowsUpdateMode) ; Reboot=$($state.AutoRebootMode) ; Store=$($state.StoreUpdateMode) ; Defender=$($state.DefenderMode)"
        $history = @(@((Get-ToolData).History) + $entry | Where-Object { $_ } | Select-Object -Last 300)
        Save-ToolData -Changes @{
            History   = $history
            LastState = [PSCustomObject]@{
                ToolVersion          = $ScriptVersion
                LastUpdated          = $now
                System               = "$($sys.OSName) $($sys.DisplayVersion) (Build $($sys.BuildFull))"
                WindowsUpdateMode    = $state.WindowsUpdateMode
                AutoRebootMode       = $state.AutoRebootMode
                StoreUpdateMode      = $state.StoreUpdateMode
                DefenderMode         = $state.DefenderMode
                Service_wuauserv     = $state.WuauservStart
                Service_UsoSvc       = $state.UsoSvcStart
                Service_WaaSMedicSvc = $state.WaaSMedicStart
                RebootTasks          = $state.RebootTasks
                RebootTasksLocked    = $state.AclLocked
                ActiveHoursKeeper    = $state.Keeper
            }
        }
    } catch {
        Write-Host "[WARN] The history could not be saved: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

# Compares the live state with the last recorded one: did something else change these settings?
function Test-ConfigDrift {
    $logged = (Get-ToolData).LastState
    if ($null -eq $logged -or $logged.ToolVersion -ne $ScriptVersion) { return @() }
    $live = Get-LiveState
    $checks = [ordered]@{
        WindowsUpdateMode    = $live.WindowsUpdateMode
        AutoRebootMode       = $live.AutoRebootMode
        StoreUpdateMode      = $live.StoreUpdateMode
        DefenderMode         = $live.DefenderMode
        Service_wuauserv     = $live.WuauservStart
        Service_UsoSvc       = $live.UsoSvcStart
        Service_WaaSMedicSvc = $live.WaaSMedicStart
        RebootTasks          = $live.RebootTasks
        RebootTasksLocked    = $live.AclLocked
        ActiveHoursKeeper    = $live.Keeper
    }
    $drifts = @()
    foreach ($name in $checks.Keys) {
        if ($logged.$name -ne $checks[$name]) { $drifts += "$($name): was '$($logged.$name)' -> now '$($checks[$name])'" }
    }
    return $drifts
}

# ==============================================================================
# MODULE 1: WINDOWS UPDATE CONTROL
# ==============================================================================
function Clear-UXPause {
    foreach ($name in $PauseNames) { Remove-RegVal -Path $RegUX -Name $name }
}

function Set-WindowsUpdateDefault {
    $info = @{
        Title      = "Restore Windows Update to the Windows Default"
        WhatItDoes = @(
            "Removes the Windows Update policies NoAutoUpdate and AUOptions, even if"
            "you had set them yourself before using this tool."
            "Clears any active Windows Update pause and its extended limit."
            "Returns Windows Update (wuauserv), Update Orchestrator (UsoSvc) and"
            "Windows Update Medic (WaaSMedicSvc) to their original startup type."
        )
        Risks      = @(
            "Windows will resume checking, downloading, and installing updates"
            "automatically according to standard Microsoft behavior."
            "If a policy was set in the Local Group Policy Editor (gpedit.msc), Windows"
            "may write it again. Change it there too."
        )
        HowToUndo  = @(
            "Re-apply any control mode from Main Menu -> [3]."
            "To return to what this PC had before WinUpdateGuard, use Main Menu -> [9]."
        )
    }
    if (-not (Confirm-TransparentAction @info)) { return }
    if (-not (Ensure-InitialBackup)) { return }

    Start-ChangeSet
    Remove-RegVal -Path $RegAU -Name "NoAutoUpdate"
    Remove-RegVal -Path $RegAU -Name "AUOptions"
    Clear-UXPause
    Remove-RegVal -Path $RegUX -Name "FlightSettingsMaxPauseDays"
    Restore-UpdateServices
    Complete-ChangeSet -Action "WU_DEFAULT" -Details "Restored Windows Update to the Windows default." -SuccessMessage "Windows Update restored to the Windows default."
}

function Set-WindowsUpdateNotifyOnly {
    $info = @{
        Title      = "Windows Update: Notify Only (Pro / Enterprise)"
        WhatItDoes = @(
            "Sets Windows Update Group Policy to 'Notify for download and auto install'."
            "Re-enables Windows Update (wuauserv), Update Orchestrator (UsoSvc) and"
            "Windows Update Medic (WaaSMedicSvc) if a previous mode had disabled them."
            "Clears any active UX Pause dates so notifications work normally."
        )
        Risks      = @(
            "Security patches will NOT download or install until you trigger them manually."
            "Windows 10/11 Home editions may ignore this Group Policy (use Extended UX"
            "Pause or Strict mode if running Home)."
            "Does not by itself prevent restarts after you manually install an update --"
            "combine with Auto-Reboot Protection (Menu [4])."
        )
        HowToUndo  = @(
            "In WinUpdateGuard: Main Menu -> [3] -> [4] Windows Default, or Option [9]."
            "Manually in Windows: reset 'Configure Automatic Updates' to Not Configured"
            "in Local Group Policy Editor (gpedit.msc)."
        )
    }
    if (-not (Confirm-TransparentAction @info)) { return }
    if (-not (Ensure-InitialBackup)) { return }

    if ((Get-SystemInfo).IsHome) {
        Write-Host "[WARN] Windows Home edition detected. GPO 'Notify Only' may be ignored by Home." -ForegroundColor Yellow
    }
    Start-ChangeSet
    Clear-UXPause
    Restore-UpdateServices -OnlyIfDisabled
    Set-RegVal -Path $RegAU -Name "NoAutoUpdate" -Value 0 -Type "DWord"
    Set-RegVal -Path $RegAU -Name "AUOptions" -Value 2 -Type "DWord"
    Complete-ChangeSet -Action "WU_NOTIFY" -Details "Set Windows Update to Notify Only (AUOptions=2)." -SuccessMessage "Windows Update set to Notify Only (manual download & install)."
}

function Set-WindowsUpdatePauseInteractive {
    $info = @{
        Title      = "Windows Update: Extended UX Pause (Pro & Home)"
        WhatItDoes = @(
            "Extends Windows Update's built-in pause limit (FlightSettingsMaxPauseDays)"
            "and sets an active pause window for Feature and Quality updates."
            "Re-enables Windows Update (wuauserv), Update Orchestrator (UsoSvc) and"
            "Windows Update Medic (WaaSMedicSvc) if a previous mode had disabled them."
        )
        Risks      = @(
            "No Windows security or feature updates will install until the pause expires"
            "or you manually resume updates."
            "Does NOT prevent a reboot if an update is already pending installation"
            "-- pair with Auto-Reboot Protection (Menu [4])."
        )
        HowToUndo  = @(
            "In WinUpdateGuard: Main Menu -> [3] -> [4] Windows Default, or Option [9]."
            "Manually in Windows: open Settings -> Windows Update -> click 'Resume updates'."
        )
    }
    if (-not (Confirm-TransparentAction @info)) { return }

    $daysInput = Read-Host "Enter pause duration in days (1 to 7300, e.g., 30, 90, 365, 3650)"
    $days = 0
    if (-not ([int]::TryParse($daysInput, [ref]$days) -and $days -ge 1 -and $days -le 7300)) {
        Write-Host "[WARN] Invalid number of days (must be 1 to 7300). No changes made." -ForegroundColor Yellow
        return
    }
    if (-not (Ensure-InitialBackup)) { return }

    Start-ChangeSet
    Restore-UpdateServices -OnlyIfDisabled
    Remove-RegVal -Path $RegAU -Name "NoAutoUpdate"

    $maxDays  = [Math]::Max($days + 30, 3650)
    $nowUtc   = (Get-Date).ToUniversalTime()
    $startUtc = $nowUtc.ToString("yyyy-MM-ddTHH:mm:ssZ")
    $endUtc   = $nowUtc.AddDays($days).ToString("yyyy-MM-ddTHH:mm:ssZ")

    Set-RegVal -Path $RegUX -Name "FlightSettingsMaxPauseDays" -Value $maxDays -Type "DWord"
    foreach ($n in $PauseNames) {
        $value = if ($n -match "StartTime$") { $startUtc } else { $endUtc }
        Set-RegVal -Path $RegUX -Name $n -Value $value -Type "String"
    }
    Complete-ChangeSet -Action "WU_PAUSE" -Details "Paused Windows Updates for $days days (until $endUtc)." -SuccessMessage "Windows Updates paused for $days days (until $endUtc)."
}

function Set-WindowsUpdateStrict {
    $info = @{
        Aggressive = $true
        Title      = "Windows Update: Strict Hard Lock (Service Disable)"
        WhatItDoes = @(
            "Sets Windows Update policy to disable automatic updates (NoAutoUpdate=1)."
            "Stops and disables 3 core Windows services:"
            "  1) Windows Update (wuauserv)"
            "  2) Update Orchestrator Service (UsoSvc)"
            "  3) Windows Update Medic Service (WaaSMedicSvc)"
            "If Windows denies the change, Administrators temporarily take control of the"
            "service's registry key; its original permissions are put back right after."
        )
        Risks      = @(
            "NO Windows security updates will check or install until you manually unlock."
            "Microsoft Store app downloads/updates and Windows optional features"
            "(language packs, .NET 3.5, WSL components) will FAIL while wuauserv is off."
            "Settings -> Windows Update will display errors until you use Option [7]"
            "(Manual Update Session) or restore defaults."
            "Windows may re-enable these services by itself; if so, the main menu shows"
            "[DRIFT DETECTED] the next time you open this tool."
        )
        HowToUndo  = @(
            "In WinUpdateGuard: Main Menu -> [3] -> [4] Windows Default, or Option [9]."
            "For temporary manual updates: use Main Menu -> [7] Manual Update Session."
            "Manually in Windows: in the Registry Editor, set the Start value of wuauserv"
            "and WaaSMedicSvc to 3 and UsoSvc to 2, and remove NoAutoUpdate."
        )
    }
    if (-not (Confirm-TransparentAction @info)) { return }
    if (-not (Ensure-InitialBackup)) { return }

    Start-ChangeSet
    Set-RegVal -Path $RegAU -Name "NoAutoUpdate" -Value 1 -Type "DWord"
    Set-RegVal -Path $RegAU -Name "AUOptions" -Value 2 -Type "DWord"
    foreach ($s in $ManagedServices) { Set-ServiceStartSafe -ServiceName $s -StartType 4 -StopNow }
    Complete-ChangeSet -Action "WU_STRICT" -Details "Requested Strict Hard Lock on wuauserv, UsoSvc and WaaSMedicSvc." -SuccessMessage "Strict Hard Lock applied and verified. Use Option [7] whenever you want to update manually."
}

# ==============================================================================
# MODULE 2: AUTO-REBOOT PREVENTION (INDEPENDENT)
# ==============================================================================
# Core of the Standard Block, shared by Standard, Strict and Manual Session.
function Invoke-StandardRebootBlock {
    param([switch]$SweepTasks)
    Set-RegVal -Path $RegAU -Name "NoAutoRebootWithLoggedOnUsers" -Value 1 -Type "DWord"
    Set-RegVal -Path $RegAU -Name "AlwaysAutoRebootAtScheduledTime" -Value 0 -Type "DWord"
    Set-RegVal -Path $RegAU -Name "AUPowerManagement" -Value 0 -Type "DWord"
    Set-RegVal -Path $RegAU -Name "RebootRelaunchTimeoutEnabled" -Value 1 -Type "DWord"
    Set-RegVal -Path $RegAU -Name "RebootRelaunchTimeout" -Value 1440 -Type "DWord"
    Set-RegVal -Path $RegAU -Name "RebootWarningTimeoutEnabled" -Value 1 -Type "DWord"
    Set-RegVal -Path $RegAU -Name "RebootWarningTimeout" -Value 30 -Type "DWord"

    Set-RegVal -Path $RegUX -Name "IsContinuousRestartEnabled" -Value 0 -Type "DWord"
    Set-RegVal -Path $RegUX -Name "RestartNotificationsAllowed2" -Value 1 -Type "DWord"
    Set-RegVal -Path $RegUX -Name "SmartActiveHoursState" -Value 0 -Type "DWord"
    Install-ActiveHoursKeeper -SweepTasks:$SweepTasks

    Disable-RebootTasks
}

# Core of the Strict Lock, shared by its menu option and Quick Setup. Starts by removing any older lock.
function Invoke-StrictRebootBlock {
    Unlock-RebootTaskAcls
    Invoke-StandardRebootBlock -SweepTasks
    $lockedNames = @(Lock-RebootTaskAcls)
    $state = Get-LiveState
    foreach ($t in @($state.Tasks | Where-Object { $_.State -eq "Unreadable" })) {
        Add-StepFailure "Task '$($t.Name)' cannot be read by Windows: $($t.Message)"
    }
    if ($state.AutoRebootMode -notmatch "^Strict") { Add-StepFailure "Resulting protection level: $($state.AutoRebootMode)" }
    return $lockedNames
}

function Set-AutoRebootStandard {
    $info = @{
        Title      = "Auto-Reboot Protection: Standard Block"
        WhatItDoes = @(
            "Sets Windows Update policies that discourage automatic restarts and stop"
            "Windows Update from waking the PC from sleep."
            "Active Hours are the hours in which Windows does not restart for updates."
            "Windows allows 18 hours at most, so this tool creates a small scheduled task,"
            "'WinUpdateGuard Active Hours Keeper', that runs every hour as SYSTEM and moves"
            "that window. The current time is then always inside it, 24 hours a day."
            "Disables the restart tasks in Task Scheduler under"
            "\Microsoft\Windows\UpdateOrchestrator\ (Reboot, Reboot_AC, Reboot_Battery,"
            "USO_UxBroker) and checks each one."
        )
        Risks      = @(
            "Installed updates that require a restart will remain pending until YOU"
            "manually restart your PC."
            "This is NOT an absolute guarantee. Windows 11, Home editions and Notify Only"
            "mode may ignore the policies; the task and Active Hours parts still apply."
            "For a PC that must never restart by itself, use Strict Hardened Lock [2]."
            "If Strict was on, choosing Standard removes its locks and its hourly check."
            "Windows may deny changes to these tasks, or enable them again later. Both"
            "cases are reported on screen and in the log."
        )
        HowToUndo  = @(
            "In WinUpdateGuard: Main Menu -> [4] -> [3] Restore, or Option [9]."
            "Manually in Windows: re-enable the UpdateOrchestrator tasks in Task"
            "Scheduler (taskschd.msc) and reset Windows Update policies in gpedit.msc."
        )
    }
    if (-not (Confirm-TransparentAction @info)) { return }
    if (-not (Ensure-InitialBackup)) { return }

    Start-ChangeSet
    Unlock-RebootTaskAcls
    Invoke-StandardRebootBlock
    $state = Get-LiveState
    if (-not $state.Protected) { Add-StepFailure "Resulting protection level: $($state.AutoRebootMode)" }
    Complete-ChangeSet -Action "REBOOT_STANDARD" -Details "Requested Standard Auto-Reboot Block ($($state.RebootTasks))." -SuccessMessage "Standard Auto-Reboot Block applied and verified ($($state.RebootTasks))."
}

# Harmless, disabled task without schedule, used only to try the lock on it.
function Register-LockTestTask {
    param([string]$Name)
    $service = New-Object -ComObject "Schedule.Service"
    $service.Connect()
    $root = $service.GetFolder("\")
    $definition = $service.NewTask(0)
    $definition.RegistrationInfo.Description = "WinUpdateGuard: short test of the permission lock. Does nothing. Safe to delete."
    $definition.Principal.UserId    = "S-1-5-18"
    $definition.Principal.LogonType = 5
    $definition.Settings.Enabled    = $false
    $action = $definition.Actions.Create(0)
    $action.Path      = Join-Path $env:SystemRoot "System32\cmd.exe"
    $action.Arguments = "/c exit 0"
    [void]$root.RegisterTaskDefinition($Name, $definition, 6, "S-1-5-18", $null, 5)
}

# Finds, on a harmless test task, a lock that Windows cannot undo and that keeps the task readable.
function Select-LockMethod {
    if ($null -ne $script:LockMethod) { return }
    $script:LockMethod = ""
    Write-Host "  Testing on a harmless task which lock this Windows accepts (a few seconds)..." -ForegroundColor Gray
    $name = "WinUpdateGuard_LockTest"
    $file = Join-Path $env:SystemRoot "System32\Tasks\$name"
    $key  = "SOFTWARE\Microsoft\Windows NT\CurrentVersion\Schedule\TaskCache\Tree\$name"
    $created = $false
    try {
        Register-LockTestTask -Name $name
        $created  = $true
        $fileSddl = Get-FileSddl -FilePath $file
        $keySddl  = Get-RegKeySddl -SubKeyPath $key
        if (-not $fileSddl -or -not $keySddl) { throw "the test task could not be read" }

        # Control: without a lock, SYSTEM must be able to enable the task. Otherwise the test proves nothing.
        Invoke-TaskChangeAsSystem -Name $name -Enabled $true -InRoot
        if (-not (Get-RootTaskFolder).GetTask($name).Enabled) { throw "the control step did not work" }
        (Get-RootTaskFolder).GetTask($name).Enabled = $false

        foreach ($method in @("File and registry", "File", "Registry")) {
            $works = $false
            try {
                if ($method -match "File")     { Add-FileSystemDeny -FilePath $file }
                if ($method -match "registry") { Add-RegKeySystemDeny -SubKeyPath $key }
                if ((Get-RootTaskFolder).GetTask($name).Enabled) { throw "unexpected state" }
                $refused = $false
                try {
                    Invoke-TaskChangeAsSystem -Name $name -Enabled $true -InRoot
                } catch {
                    if ($_.Exception.Message -notmatch "returned code") { throw }
                    $refused = $true
                }
                $works = ($refused -and -not (Get-RootTaskFolder).GetTask($name).Enabled)
            } catch {
                $works = $false
            } finally {
                if ((Get-FileSddl -FilePath $file) -ne $fileSddl) { Set-FileSddl -FilePath $file -Sddl $fileSddl }
                if ((Get-RegKeySddl -SubKeyPath $key) -ne $keySddl) { Set-RegKeySddl -SubKeyPath $key -Sddl $keySddl }
            }
            if ((Get-RootTaskFolder).GetTask($name).Enabled) { (Get-RootTaskFolder).GetTask($name).Enabled = $false }
            if ($works) { $script:LockMethod = $method; break }
        }
    } catch {
        Add-StepNote "The lock test could not be completed: $($_.Exception.Message)"
    } finally {
        if ($created) {
            try {
                (Get-RootTaskFolder).DeleteTask($name, 0)
            } catch {
                Add-StepFailure "Test task '$name' could not be deleted. It does nothing; delete it in Task Scheduler (taskschd.msc)."
            }
        }
    }
}

# Locks only tasks that are off and whose permissions are saved; removes the lock if the task stops being readable.
function Lock-RebootTaskAcls {
    param([string]$OnlyName = "")
    $lockedNames = @()
    Select-LockMethod
    if (-not $script:LockMethod) {
        Add-StepNote "This Windows accepts no lock that keeps the restart tasks readable, so they are not locked. The hourly check turns them off again if Windows turns them on."
        return $lockedNames
    }
    $backup = (Get-ToolData).Original

    foreach ($t in @(Get-TaskStatusList -NamePattern "^Reboot")) {
        if ($OnlyName -and $t.Name -ne $OnlyName) { continue }
        if ($t.Locked) { $lockedNames += $t.Name; continue }
        if ($t.State -notin @("Disabled", "NotRegistered")) {
            Add-StepFailure "Task '$($t.Name)' was not locked because it is $($t.State); locking it now would freeze it that way."
            continue
        }
        $useFile  = ($t.HasFile -and $script:LockMethod -match "File")
        $useCache = ($t.HasCache -and $script:LockMethod -match "registry")
        if (-not $useFile -and -not $useCache) { continue }
        if (($useFile -and -not $backup.TaskFileSddl.$($t.Name)) -or ($useCache -and -not $backup.TaskCacheSddl.$($t.Name))) {
            Add-StepNote "Task '$($t.Name)' was not locked because its original permissions are not in the backup. The hourly check covers it."
            continue
        }
        try {
            if ($useFile)  { Add-FileSystemDeny -FilePath (Join-Path $TaskFilesDir $t.Name) }
            if ($useCache) { Add-RegKeySystemDeny -SubKeyPath "$TaskCacheTree\$($t.Name)" }
            $after = @(Get-TaskStatusList | Where-Object { $_.Name -eq $t.Name })[0]
            if (-not $after.Locked) { throw "the lock is not present when read back" }
            if ($after.State -ne $t.State) { throw "Windows could no longer read the task" }
            $lockedNames += $t.Name
        } catch {
            Add-StepNote "The lock on task '$($t.Name)' was removed again: $($_.Exception.Message). The hourly check covers it."
            Restore-TaskPermissions -Name $t.Name -Backup $backup
        }
    }
    return $lockedNames
}

# Original permissions from the backup; without them, removes only the SYSTEM deny entries.
function Restore-TaskPermissions {
    param([string]$Name, $Backup)
    $file = Join-Path $TaskFilesDir $Name
    $key  = "$TaskCacheTree\$Name"
    try {
        $current = Get-FileSddl -FilePath $file
        if ($current) {
            $target = if ($Backup.TaskFileSddl.$Name) { [string]$Backup.TaskFileSddl.$Name } else { $current }
            $target = $target -replace $SystemDenyRegex, ""
            if ($current -ne $target) { Set-FileSddl -FilePath $file -Sddl $target }
            if ((Get-FileSddl -FilePath $file) -match $SystemDenyRegex) { throw "the SYSTEM deny entry is still present" }
        }
    } catch {
        Add-StepFailure "Permissions of task file '$Name' were not restored: $($_.Exception.Message)"
    }
    try {
        $current = Get-RegKeySddl -SubKeyPath $key
        if ($current) {
            $target = if ($Backup.TaskCacheSddl.$Name) { [string]$Backup.TaskCacheSddl.$Name } else { $current }
            $target = $target -replace $SystemDenyRegex, ""
            if ($current -ne $target) { Set-RegKeySddl -SubKeyPath $key -Sddl $target }
            if ((Get-RegKeySddl -SubKeyPath $key) -match $SystemDenyRegex) { throw "the SYSTEM deny entry is still present" }
        }
    } catch {
        Add-StepFailure "Permissions of task registry key '$Name' were not restored: $($_.Exception.Message)"
    }
}

# Only touches tasks that carry our SYSTEM deny.
function Unlock-RebootTaskAcls {
    param([string]$OnlyName = "")
    $backup = (Get-ToolData).Original
    foreach ($t in @(Get-TaskStatusList -NamePattern "^Reboot")) {
        if ($OnlyName -and $t.Name -ne $OnlyName) { continue }
        $hasDeny = $true
        try {
            $f = if ($t.HasFile)  { Get-FileSddl -FilePath (Join-Path $TaskFilesDir $t.Name) } else { "" }
            $c = if ($t.HasCache) { Get-RegKeySddl -SubKeyPath "$TaskCacheTree\$($t.Name)" } else { "" }
            $hasDeny = ("$f" -match $SystemDenyRegex) -or ("$c" -match $SystemDenyRegex)
        } catch {
            Add-StepFailure "Permissions of task '$($t.Name)' could not be read: $($_.Exception.Message)"
            continue
        }
        if ($hasDeny) { Restore-TaskPermissions -Name $t.Name -Backup $backup }
    }
}

function Set-AutoRebootStrict {
    $info = @{
        Aggressive = $true
        Title      = "Auto-Reboot Protection: Strict Hardened Lock (ACL)"
        WhatItDoes = @(
            "Applies ALL Standard protections: restart policies, the hourly 'WinUpdateGuard"
            "Active Hours Keeper' task (24-hour Active Hours) and disabled restart tasks."
            "If Windows does not let an administrator disable a task, repeats that single"
            "change as SYSTEM (Windows' own account) through a temporary task that is"
            "deleted right after."
            "Every hour, that same task also turns the restart tasks off again, in case"
            "Windows turned them on."
            "Then denies Windows itself (the SYSTEM account) permission to change the Reboot,"
            "Reboot_AC and Reboot_Battery tasks. It first tries this lock on a harmless task"
            "of its own ('WinUpdateGuard_LockTest', deleted right after) and uses it only if"
            "Windows can still read the tasks. If not, the hourly check does the work alone."
            "Your original permissions are saved first."
        )
        Risks      = @(
            "Modifies file and Registry permissions on Windows system task objects."
            "Updates requiring a reboot will stay pending until YOU restart manually."
            "Still NOT an absolute guarantee: Windows can restart by other means."
            "Before installing a major Windows version upgrade, temporarily revert this"
            "lock so Windows Setup does not hit permission problems."
        )
        HowToUndo  = @(
            "In WinUpdateGuard: Main Menu -> [4] -> [3] Restore, or Option [9]"
            "(restores the original saved permissions and task states)."
            "Manually in Windows: remove the SYSTEM Deny permission on"
            "C:\Windows\System32\Tasks\Microsoft\Windows\UpdateOrchestrator\Reboot*"
            "and its TaskCache registry keys, then re-enable the tasks in Task Scheduler."
        )
    }
    if (-not (Confirm-TransparentAction @info)) { return }
    if (-not (Ensure-InitialBackup)) { return }

    Start-ChangeSet -AllowSystem
    $lockedNames = @(Invoke-StrictRebootBlock)
    $state = Get-LiveState
    $lockText = if ($lockedNames.Count -gt 0) { $lockedNames -join ', ' } else { "none" }
    Complete-ChangeSet -Action "REBOOT_STRICT_ACL" -Details "Requested Strict Hardened Reboot Lock (locked: $lockText; method: $($script:LockMethod); $($state.RebootTasks))." -SuccessMessage "Applied and verified: $($state.AutoRebootMode). Tasks locked: $lockText."
}

# Recommended setup. Blocks restarts FIRST; only if that is verified, returns Windows Update, Store and Defender to how they worked before this tool.
function Set-UpdatesOnRestartsBlocked {
    $info = @{
        Aggressive = $true
        Title      = "Quick Setup: Updates ON, Restarts BLOCKED"
        WhatItDoes = @(
            "STEP 1 - Blocks automatic restarts. The same as Main Menu -> [4] -> [2]: restart"
            "policies, 24-hour Active Hours, restart tasks turned off (as SYSTEM if Windows"
            "denies it to administrators), an hourly check, and a lock if Windows accepts it."
            "STEP 2 - Only if step 1 is verified: Windows Update, Microsoft Store and Defender"
            "go back to how they worked on this PC before WinUpdateGuard. If this tool had"
            "turned off the update services, they are turned on again."
        )
        Risks      = @(
            "An update that needs a restart stays pending until YOU restart the PC. Until then,"
            "that update does not protect you, so restart when it suits you."
            "NOT an absolute guarantee: Windows can restart by other means (for example, a"
            "power cut, a system failure, or a program that asks for it)."
        )
        HowToUndo  = @(
            "Only the restart protection: Main Menu -> [4] -> [3]."
            "Everything: Main Menu -> [9]."
        )
    }
    if (-not (Confirm-TransparentAction @info)) { return }
    if (-not (Ensure-InitialBackup)) { return }
    $backup = (Get-ToolData).Original

    Start-ChangeSet -AllowSystem
    Write-Host "Step 1: blocking automatic restarts..." -ForegroundColor Cyan
    $lockedNames = @(Invoke-StrictRebootBlock)
    if (@($script:StepFailures).Count -gt 0) {
        Add-StepFailure "Step 2 was NOT done: updates were left as they were, because restarts are not fully blocked."
        Complete-ChangeSet -Action "QUICK_SETUP" -Details "Requested Updates ON, Restarts BLOCKED." -SuccessMessage ""
        return
    }

    Write-Host "Step 2: returning updates to how they worked before..." -ForegroundColor Cyan
    Restore-RegistryBaseline -Backup $backup -Path $RegAU -Names @("NoAutoUpdate", "AUOptions")
    Restore-RegistryBaseline -Backup $backup -Path $RegUX -Names (@("FlightSettingsMaxPauseDays") + $PauseNames)
    Restore-RegistryBaseline -Backup $backup -Path $RegStore -Names @("AutoDownload")
    Restore-RegistryBaseline -Backup $backup -Path $RegDefSig -Names $DefenderNames
    if ($backup.Defender) { Restore-DefenderPreference -Backup $backup }
    Restore-UpdateServices

    $state = Get-LiveState
    $lockText = if ($lockedNames.Count -gt 0) { $lockedNames -join ", " } else { "none" }
    Complete-ChangeSet -Action "QUICK_SETUP" -Details "Updates ON, Restarts BLOCKED (locked: $lockText; method: $($script:LockMethod))." -SuccessMessage "Updates are ON and automatic restarts are BLOCKED."
    Write-Host "  Restarts       : $($state.AutoRebootMode)" -ForegroundColor Gray
    Write-Host "  Windows Update : $($state.WindowsUpdateMode)" -ForegroundColor Gray
    Write-Host "  Store          : $($state.StoreUpdateMode)" -ForegroundColor Gray
    Write-Host "  Defender       : $($state.DefenderMode)" -ForegroundColor Gray
    Show-RestartPendingWarning
}

# Is our restart protection on this PC, whatever the data file says?
function Test-ProtectionPresent {
    param($State = (Get-LiveState))
    return ($State.Keeper -ne "Off" -or @($State.Tasks | Where-Object { $_.Locked }).Count -gt 0)
}

# Used only when the data file is missing: removes the restart protection and leaves restarts as Windows
# ships them. It does not guess the other settings; it lists the ones that may need attention.
function Remove-ProtectionWithoutBackup {
    $info = @{
        Title      = "Remove Restart Protection (the file with your previous settings is missing)"
        WhatItDoes = @(
            "WinUpdateGuard_Data.json is missing, so your previous settings are unknown."
            "Restarts will be left as Windows ships them instead:"
            "  - Deletes the hourly 'WinUpdateGuard Active Hours Keeper' task."
            "  - Removes the restart-related Windows Update policies."
            "  - Sets Active Hours to 08:00-17:00."
            "  - Turns on the Reboot and USO_UxBroker tasks. Windows turns on Reboot_AC and"
            "    Reboot_Battery by itself when it needs them."
            "  - Removes any lock from the restart tasks."
            "If Windows denies a task change to administrators, that change is repeated as"
            "SYSTEM through a temporary task, deleted right after."
        )
        Risks      = @(
            "Windows will be allowed to restart your PC by itself again. If a restart is"
            "pending, save your work first."
            "Any Active Hours or restart policy you had set yourself is not recovered."
        )
        HowToUndo  = @("Turn the protection on again with Main Menu -> [1] or [4].")
    }
    if (-not (Confirm-TransparentAction @info)) { return }

    Start-ChangeSet -AllowSystem
    Unlock-RebootTaskAcls
    Remove-ActiveHoursKeeper
    foreach ($n in $RebootPolicyNames) { Remove-RegVal -Path $RegAU -Name $n }
    foreach ($n in $RebootHoursNames)  { Remove-RegVal -Path $RegWU -Name $n }
    foreach ($n in $RebootUxNames | Where-Object { $_ -notin @("ActiveHoursStart", "ActiveHoursEnd") }) { Remove-RegVal -Path $RegUX -Name $n }
    Set-RegVal -Path $RegUX -Name "ActiveHoursStart" -Value 8 -Type "DWord"
    Set-RegVal -Path $RegUX -Name "ActiveHoursEnd" -Value 17 -Type "DWord"
    foreach ($t in @(Get-TaskStatusList)) {
        if ($t.State -eq "Unreadable") {
            Add-StepFailure "Task '$($t.Name)' could not be read: $($t.Message)"
        } elseif ($t.State -eq "Disabled" -and $t.Name -in @("Reboot", "USO_UxBroker")) {
            Set-RebootTaskEnabled -Name $t.Name -Enabled $true
        }
    }
    if (Test-ProtectionPresent) { Add-StepFailure "Part of the restart protection is still on this PC." }
    Complete-ChangeSet -Action "PROTECTION_REMOVED_NO_BACKUP" -Details "Removed restart protection without the data file; restarts are as Windows ships them." -SuccessMessage "Restart protection removed. Restarts are as Windows ships them."
    Show-OtherChangedSettings
}

# Settings that this tool can change and are not at the Windows default. They may be yours, so they are only listed.
function Show-OtherChangedSettings {
    $state = Get-LiveState
    $lines = @()
    if ($state.WindowsUpdateMode -ne "Default")        { $lines += "Windows Update: $($state.WindowsUpdateMode). To reset it: Main Menu -> [3] -> [4]." }
    if ((Get-RegVal -Path $RegStore -Name "AutoDownload") -eq 2) { $lines += "Microsoft Store: automatic app updates are off. To reset it: Main Menu -> [5] -> [2]." }
    if ($state.DefenderMode -notmatch "^Default")      { $lines += "Defender: $($state.DefenderMode). To reset it: Main Menu -> [6] -> [3]." }
    if ($lines.Count -eq 0) { return }
    Write-Host "  These settings are not at the Windows default. They were left alone, because they" -ForegroundColor Yellow
    Write-Host "  may be your own:" -ForegroundColor Yellow
    foreach ($l in $lines) { Write-Host "    * $l" -ForegroundColor Yellow }
}

function Set-AutoRebootDefault {
    if ($null -eq (Get-ToolData).Original -and (Test-ProtectionPresent)) {
        Remove-ProtectionWithoutBackup
        return
    }
    $info = @{
        Title      = "Remove Auto-Reboot Protection"
        WhatItDoes = @(
            "Removes any SYSTEM Deny lock on UpdateOrchestrator restart tasks and puts"
            "back their original permissions."
            "Removes the restart-related Windows Update policies and deletes the hourly"
            "'WinUpdateGuard Active Hours Keeper' task."
            "Returns Active Hours and each restart task to the state they had on this PC"
            "before WinUpdateGuard. If Windows denies a task change to administrators, that"
            "change is repeated as SYSTEM through a temporary task, deleted right after."
        )
        Risks      = @(
            "Windows will be allowed to automatically restart your PC again after"
            "updates are installed. If a restart is already pending, save your work first."
        )
        HowToUndo  = @(
            "Re-apply Standard Block or Strict Hardened Lock from Main Menu -> [4]."
        )
    }
    if (-not (Confirm-TransparentAction @info)) { return }
    if (-not (Ensure-InitialBackup)) { return }
    $backup = (Get-ToolData).Original

    Start-ChangeSet -AllowSystem
    Unlock-RebootTaskAcls
    Remove-ActiveHoursKeeper
    foreach ($n in $RebootPolicyNames) { Remove-RegVal -Path $RegAU -Name $n }
    foreach ($n in $RebootHoursNames)  { Remove-RegVal -Path $RegWU -Name $n }
    Restore-RegistryBaseline -Backup $backup -Path $RegUX -Names $RebootUxNames
    Restore-TaskBaseline -Backup $backup
    Complete-ChangeSet -Action "REBOOT_DEFAULT" -Details "Removed Auto-Reboot protection." -SuccessMessage "Auto-Reboot protection removed; Active Hours and tasks are back to their original state."
}

# ==============================================================================
# MODULE 3: MICROSOFT STORE & WINDOWS DEFENDER (MANUAL CONTROL)
# ==============================================================================
function Set-StoreManual {
    param([bool]$EnableManual)
    if ($EnableManual) {
        $info = @{
            Title      = "Microsoft Store: Manual Updates Only"
            WhatItDoes = @(
                "Sets Microsoft Store Group Policy (AutoDownload=2) to stop automatic"
                "background downloading and updating of Store applications."
                "Does NOT disable the Microsoft Store app itself."
            )
            Risks      = @(
                "Built-in and Store apps (Photos, Terminal, Snipping Tool, etc.) will only"
                "update when you open Microsoft Store -> Library -> Get updates."
                "Windows Home editions may ignore this policy (also turn off 'App updates'"
                "inside Microsoft Store -> Settings on Home)."
            )
            HowToUndo  = @(
                "In WinUpdateGuard: Main Menu -> [5] -> [2] Restore Default, or Option [9]."
                "Manually in Windows: set 'Turn off Automatic Download and Install of"
                "updates' to Not Configured in Local Group Policy Editor (gpedit.msc)."
            )
        }
    } else {
        $info = @{
            Title      = "Restore Microsoft Store Updates to Default"
            WhatItDoes = @("Removes the Microsoft Store AutoDownload policy override.")
            Risks      = @(
                "Microsoft Store will resume downloading and installing app updates"
                "automatically in the background."
            )
            HowToUndo  = @("Re-apply Manual Updates Only from Main Menu -> [5] -> [1].")
        }
    }
    if (-not (Confirm-TransparentAction @info)) { return }
    if (-not (Ensure-InitialBackup)) { return }

    Start-ChangeSet
    if ($EnableManual) {
        Set-RegVal -Path $RegStore -Name "AutoDownload" -Value 2 -Type "DWord"
        Complete-ChangeSet -Action "STORE_MANUAL" -Details "Disabled Microsoft Store automatic app updates (AutoDownload=2)." -SuccessMessage "Microsoft Store set to Manual Updates Only."
    } else {
        Remove-RegVal -Path $RegStore -Name "AutoDownload"
        Complete-ChangeSet -Action "STORE_DEFAULT" -Details "Restored Microsoft Store automatic app updates to default." -SuccessMessage "Microsoft Store restored to Default."
    }
}

# Writes Defender preferences and reads them back.
function Set-DefenderPreferenceSafe {
    param([int]$ScheduleDay, [bool]$CheckBeforeScan)
    if (-not (Get-Command Set-MpPreference -ErrorAction SilentlyContinue)) {
        Add-StepNote "Windows Defender commands are not available; only the policy values were changed."
        return
    }
    try {
        Set-MpPreference -SignatureScheduleDay $ScheduleDay -CheckForSignaturesBeforeRunningScan $CheckBeforeScan -ErrorAction Stop
        $now = Get-DefenderPreference
        if ($null -eq $now -or $now.SignatureScheduleDay -ne $ScheduleDay -or $now.CheckForSignaturesBeforeRunningScan -ne $CheckBeforeScan) {
            throw "Defender kept other values (Tamper Protection or a policy may be blocking the change)"
        }
    } catch {
        Add-StepFailure "Defender preferences: $($_.Exception.Message)"
    }
}

# Original preferences; without them, the factory values 8 (no schedule) and False.
function Restore-DefenderPreference {
    param($Backup)
    $day   = 8
    $check = $false
    if ($Backup -and $Backup.Defender) {
        $day   = [int]$Backup.Defender.SignatureScheduleDay
        $check = [bool]$Backup.Defender.CheckForSignaturesBeforeRunningScan
    }
    Set-DefenderPreferenceSafe -ScheduleDay $day -CheckBeforeScan $check
}

function Set-DefenderManual {
    param([bool]$EnableManual)
    if ($EnableManual) {
        $info = @{
            Title      = "Windows Defender: Manual Definition Updates"
            WhatItDoes = @(
                "Sets Windows Defender policies and preferences so it does not schedule"
                "definition checks, does not check at startup and does not check before a scan."
                "Keeps Windows Defender Real-Time Protection and antivirus scanning ON."
            )
            Risks      = @(
                "Antivirus threat definitions may become outdated unless you update them"
                "manually (via Menu [6] -> [2], Option [7], or Windows Security)."
                "Definitions may still arrive by other channels, such as Windows Update."
                "Definition updates do not restart the PC."
                "If Windows Security 'Tamper Protection' is enabled, Defender may block"
                "preference changes; the script will tell you if this happens."
            )
            HowToUndo  = @(
                "In WinUpdateGuard: Main Menu -> [6] -> [3] Restore Default, or Option [9]."
                "Manually in Windows: reset the Defender 'Security Intelligence Updates'"
                "policies to Not Configured in gpedit.msc."
            )
        }
    } else {
        $info = @{
            Title      = "Restore Windows Defender Updates to Default"
            WhatItDoes = @(
                "Removes the Defender definition update policies set by this tool and returns"
                "Defender's update preferences to their original values."
            )
            Risks      = @(
                "Windows Defender will again update threat definitions on its own"
                "(definition updates do not restart the PC)."
            )
            HowToUndo  = @("Re-apply Manual Definition Updates from Main Menu -> [6] -> [1].")
        }
    }
    if (-not (Confirm-TransparentAction @info)) { return }
    if (-not (Ensure-InitialBackup)) { return }

    Start-ChangeSet
    if ($EnableManual) {
        Set-RegVal -Path $RegDefSig -Name "ScheduleDay" -Value 8 -Type "DWord"
        Set-RegVal -Path $RegDefSig -Name "UpdateOnStartUp" -Value 0 -Type "DWord"
        Set-RegVal -Path $RegDefSig -Name "ForceUpdateFromMU" -Value 0 -Type "DWord"
        Set-DefenderPreferenceSafe -ScheduleDay 8 -CheckBeforeScan $false
        Complete-ChangeSet -Action "DEFENDER_MANUAL" -Details "Turned off scheduled, startup and pre-scan Defender definition checks." -SuccessMessage "Windows Defender scheduled, startup and pre-scan definition checks are off."
    } else {
        foreach ($n in $DefenderNames) { Remove-RegVal -Path $RegDefSig -Name $n }
        Restore-DefenderPreference -Backup (Get-ToolData).Original
        Complete-ChangeSet -Action "DEFENDER_DEFAULT" -Details "Restored Windows Defender definition updates to default." -SuccessMessage "Windows Defender definition updates restored to Default."
    }
}

function Invoke-ManualDefenderUpdate {
    if (-not (Get-Command Update-MpSignature -ErrorAction SilentlyContinue)) {
        Write-Host "[WARN] Update-MpSignature cmdlet is not available on this system." -ForegroundColor Yellow
        return
    }
    Write-Host "Checking and updating Windows Defender definitions manually..." -ForegroundColor Cyan
    try {
        Update-MpSignature -ErrorAction Stop
        Write-Host "[OK] Windows Defender definitions updated successfully (no reboot required)." -ForegroundColor Green
        Update-ConfigLog -Action "DEFENDER_MANUAL_RUN" -Details "Manually triggered Update-MpSignature."
    } catch {
        Write-Host "[WARN] Defender update failed: $($_.Exception.Message)" -ForegroundColor Yellow
    }
}

# ==============================================================================
# MODULE 4: MANUAL UPDATE SESSION
# ==============================================================================
# Windows Update creates this key while an installed update waits for a restart.
function Test-RestartPending {
    return [bool](Test-Path $RegPending)
}

# Warns when an installed update is waiting for a restart.
function Show-RestartPendingWarning {
    if (Test-RestartPending) {
        Write-Host "  [RESTART PENDING] An installed update is waiting for a restart." -ForegroundColor Red
        Write-Host "  Save your work and restart the PC yourself when it suits you." -ForegroundColor Yellow
    }
}

# Puts back EXACTLY the Windows Update state saved when the session started.
function Restore-SessionState {
    param($Saved)
    foreach ($n in @("NoAutoUpdate", "AUOptions")) {
        if ($null -eq $Saved.$n) {
            Remove-RegVal -Path $RegAU -Name $n
        } else {
            Set-RegVal -Path $RegAU -Name $n -Value ([int]$Saved.$n) -Type "DWord"
        }
    }
    foreach ($s in @("wuauserv", "UsoSvc")) {
        $start = [int]$Saved.$s
        if ($start -ge 2) { Set-ServiceStartSafe -ServiceName $s -StartType $start -StopNow:($start -eq 4) }
    }
}

# Normal end and recovery of an interrupted session.
function Close-ManualUpdateSession {
    param($Saved)
    Write-Host ""
    Write-Host "Restoring the previous Windows Update state and re-checking restart tasks..." -ForegroundColor Cyan
    Start-ChangeSet -AllowSystem:([bool]$Saved.WasStrictReboot)
    Restore-SessionState -Saved $Saved
    if (@($script:StepFailures).Count -eq 0) {
        try {
            Save-ToolData -Changes @{ Session = $null }
        } catch {
            Add-StepFailure "The session could not be marked as closed: $($_.Exception.Message)"
        }
    }
    Disable-RebootTasks
    if ($Saved.WasStrictReboot) { [void](Lock-RebootTaskAcls) }
    $state = Get-LiveState
    Complete-ChangeSet -Action "MANUAL_SESSION_END" -Details "Closed Manual Update Session." -SuccessMessage "Manual Update Session finished; the previous Windows Update state is back."
    $color = if ($state.Protected) { "Green" } else { "Red" }
    Write-Host "  Restart protection now: $($state.AutoRebootMode)" -ForegroundColor $color
    Write-Host "  It stays on after the session. To remove it: Main Menu -> [4] -> [3]." -ForegroundColor Gray
    Show-RestartPendingWarning
    if ((Test-RestartPending) -and $state.WindowsUpdateMode -notmatch "^Strict") {
        Write-Host "  To keep Windows from finishing this restart by itself, also apply Main Menu -> [3] -> [3] (it stops Store updates too)." -ForegroundColor Yellow
    }
}

# Detects a session closed with the window's X or a power loss.
function Resume-InterruptedSession {
    $saved = (Get-ToolData).Session
    if ($null -eq $saved) { return }
    Write-Host ""
    Write-Host "[INTERRUPTED SESSION] A Manual Update Session from $($saved.StartedLocal) was not closed." -ForegroundColor Red
    Write-Host "  Windows Update may still be unlocked. Restoring returns it to its state before" -ForegroundColor Yellow
    Write-Host "  that session and re-checks the restart tasks." -ForegroundColor Yellow
    if ((Read-Host "Restore the previous state now? [Y/N]") -match "^[Yy]$") {
        Close-ManualUpdateSession -Saved $saved
        Read-Host "`nPress Enter to continue" | Out-Null
    }
}

# Saves the state first, so an interrupted session can be restored on the next start.
function Start-ManualUpdateSession {
    $info = @{
        Title      = "Manual Update Session"
        WhatItDoes = @(
            "Applies Auto-Reboot Protection FIRST (Standard Block, or keeps your Strict"
            "Lock) and tells you if any part of it is not in effect."
            "Temporarily enables Windows Update (wuauserv) and Update Orchestrator"
            "(UsoSvc) so you can manually update Windows, Store apps or Defender."
            "When you finish with [0], returns Windows Update to its exact previous state"
            "and disables any restart task Windows enabled meanwhile."
            "The Auto-Reboot Protection stays on afterwards, because an installed update"
            "may still be waiting for a restart."
        )
        Risks      = @(
            "While inside the session, updates you manually start will download/install."
            "Do NOT click 'Restart now' in Windows Settings unless you want to restart."
            "Automatic restarts are blocked as far as Windows allows, but this is not an"
            "absolute guarantee while an installed update is waiting for a restart."
            "If Extended UX Pause is active, Windows Update Settings may ask you to"
            "click 'Resume updates' before checking for OS updates."
        )
        HowToUndo  = @(
            "Press [0] inside the session. If the window is closed by accident, open"
            "WinUpdateGuard again: it offers to restore the previous state."
            "To also remove the Auto-Reboot Protection: Main Menu -> [4] -> [3]."
        )
    }
    if (-not (Confirm-TransparentAction @info)) { return }
    if ($null -ne (Get-ToolData).Session) {
        Write-Host "[ABORTED] A previous session was not closed. Restart WinUpdateGuard and restore it first." -ForegroundColor Red
        return
    }
    if (-not (Ensure-InitialBackup)) { return }

    $before = Get-LiveState
    $saved = [PSCustomObject]@{
        StartedLocal    = (Get-Date).ToString("yyyy-MM-dd HH:mm")
        wuauserv        = Get-ServiceStartType -ServiceName "wuauserv"
        UsoSvc          = Get-ServiceStartType -ServiceName "UsoSvc"
        NoAutoUpdate    = Get-RegVal -Path $RegAU -Name "NoAutoUpdate"
        AUOptions       = Get-RegVal -Path $RegAU -Name "AUOptions"
        WasStrictReboot = ($before.AutoRebootMode -match "^Strict")
    }

    Write-Host ""
    Write-Host "1. Applying Auto-Reboot Protection..." -ForegroundColor Cyan
    Start-ChangeSet -AllowSystem:($saved.WasStrictReboot)
    Invoke-StandardRebootBlock -SweepTasks:($saved.WasStrictReboot)
    $state = Get-LiveState
    if ($state.Protected) {
        Write-Host "   [OK] $($state.AutoRebootMode)" -ForegroundColor Green
    } else {
        Write-Host "   [INCOMPLETE] $($state.AutoRebootMode)" -ForegroundColor Red
        foreach ($f in $script:StepFailures) { Write-Host "    * $f" -ForegroundColor Yellow }
        Write-Host "   Windows could restart by itself after installing an update." -ForegroundColor Yellow
        if ((Read-Host "   Open the session anyway? [Y/N]") -notmatch "^[Yy]$") {
            Update-ConfigLog -Action "MANUAL_SESSION_CANCELLED" -Details "Restart protection was incomplete. The parts already applied stay on."
            Write-Host "[CANCELLED] Session not opened. The protections already applied stay on (undo: [4] -> [3])." -ForegroundColor Yellow
            return
        }
    }

    try {
        Save-ToolData -Changes @{ Session = $saved }
    } catch {
        Write-Host "[ABORTED] The session state could not be saved, so Windows Update was not unlocked: $($_.Exception.Message)" -ForegroundColor Red
        return
    }

    try {
        Write-Host "2. Temporarily enabling Windows Update services..." -ForegroundColor Cyan
        Start-ChangeSet
        Remove-RegVal -Path $RegAU -Name "NoAutoUpdate"
        Set-RegVal -Path $RegAU -Name "AUOptions" -Value 2 -Type "DWord"
        foreach ($s in @("wuauserv", "UsoSvc")) {
            if ((Get-ServiceStartType -ServiceName $s) -eq 4) {
                Set-ServiceStartSafe -ServiceName $s -StartType (Get-ServiceTargetStart -ServiceName $s) -StartNow
            }
        }
        Complete-ChangeSet -Action "MANUAL_SESSION_START" -Details "Entered Manual Update Session." -SuccessMessage "Session open."

        $inSession = $true
        while ($inSession) {
            Write-Host ""
            Write-Host "--- Manual Update Session ---" -ForegroundColor Cyan
            Write-Host "  [1] Open Windows Update Settings"
            Write-Host "  [2] Open Microsoft Store Downloads & Updates"
            Write-Host "  [3] Update Windows Defender Definitions Now (no reboot)"
            Write-Host "  [4] Re-check & Disable Restart Tasks Now"
            Write-Host "  [0] Finish Session & Restore Previous State"
            $sel = Read-Host "Select option"
            switch ($sel) {
                "1" { Start-Process "ms-settings:windowsupdate" }
                "2" { Start-Process "ms-windows-store://downloadsandupdates" }
                "3" { Invoke-ManualDefenderUpdate }
                "4" {
                    Start-ChangeSet -AllowSystem:($saved.WasStrictReboot)
                    Disable-RebootTasks
                    $sweep = Get-LiveState
                    if (-not $sweep.Protected) { Add-StepFailure "Resulting protection level: $($sweep.AutoRebootMode)" }
                    Complete-ChangeSet -Action "SESSION_SWEEP" -Details "Re-checked restart tasks." -SuccessMessage "Restart tasks verified: $($sweep.RebootTasks)."
                    Show-RestartPendingWarning
                }
                "0" { $inSession = $false }
                default { Write-Host "Invalid option." -ForegroundColor Yellow }
            }
        }
    } finally {
        Close-ManualUpdateSession -Saved $saved
    }
}

# ==============================================================================
# MODULE 5: DIAGNOSTICS & FULL RESTORE
# ==============================================================================
# One plain sentence for each status, used by the main menu and the status screen.
function Get-ModeMeaning {
    param([string]$Topic, [string]$Mode)
    switch ($Topic) {
        "Windows Update" {
            switch -Regex ($Mode) {
                "^Strict"       { return "Updates are fully off. Use [7] when you want to update." }
                "^Partial"      { return "Only some update services are off, so updates may still arrive." }
                "^Automatic Up" { return "Automatic updates are off by policy, but the update services still work." }
                "^Extended"     { return "Updates are paused until that date." }
                "^Notify"       { return "Windows should ask before downloading updates; you decide when." }
                "^Other"        { return "A policy not set by this tool controls updates." }
                default         { return "Windows downloads and installs updates by itself." }
            }
        }
        "Auto-Reboot" {
            switch -Regex ($Mode) {
                "^Strict Hourly" { return "All restart blocks are on, and they are checked again every hour." }
                "^Strict"   { return "All restart blocks are on, and Windows cannot easily undo them." }
                "^Standard" { return "All restart blocks are on, but Windows could turn a task back on." }
                "^Partial"  { return "Some blocks are missing: Windows may still restart this PC by itself." }
                default     { return "Nothing blocks restarts: Windows can restart this PC by itself." }
            }
        }
        "Store Updates" {
            if ($Mode -match "^Not Working") { return "Store apps cannot update until Windows Update is on again (see [1] or [3])." }
            if ($Mode -match "^Manual") { return "Store apps update only when you ask for it in Microsoft Store." }
            return "Store apps update by themselves in the background (this does not restart the PC)."
        }
        "Defender Updates" {
            if ($Mode -match "^Manual") { return "The antivirus does not schedule its own virus-list updates." }
            return "Windows decides when to update the antivirus virus list (this does not restart the PC)."
        }
    }
    return ""
}

# Prints a value, what it is, and what it means now.
function Write-Explained {
    param([string]$Name, [string]$Value, [string]$WhatItIs, [string]$Meaning = "", [string]$Color = "White")
    Write-Host ""
    Write-Host "  $($Name): $Value" -ForegroundColor $Color
    Write-Host "      What it is : $WhatItIs" -ForegroundColor DarkGray
    if ($Meaning) { Write-Host "      Right now  : $Meaning" -ForegroundColor Gray }
}

# Startup type in plain words.
function Get-ServiceMeaning {
    param([string]$StartText)
    switch -Regex ($StartText) {
        "^Auto"     { return "Starts by itself with Windows." }
        "^Manual"   { return "Starts only when Windows or a program needs it." }
        "^Disabled" { return "Turned off: it cannot start." }
        default     { return "Not found on this PC." }
    }
}

# Translates Microsoft's shutdown reason code (0x0002 = operating system; 0x10, 0x11, 0x12 = service pack, hotfix, security fix).
function Get-RestartEventMeaning {
    param([string]$ReasonCode, [bool]$BySystem)
    if ($ReasonCode -match "^0x8?0?0?2001[012]$" -and $BySystem) { return "WINDOWS restarted this PC by itself, to finish installing an update." }
    if ($BySystem) { return "Started by Windows itself or by a program running as Windows, not from a user's menu." }
    return "Requested from that user's account (for example, the Start menu)."
}

# Status screen: every item says what it is and what its current value means.
function Show-FullDiagnostics {
    $sys   = Get-SystemInfo
    $state = Get-LiveState
    Clear-Host
    Write-Host "======================= STATUS, EXPLAINED =======================" -ForegroundColor Cyan
    Write-Host "  This screen only reads information. It changes nothing." -ForegroundColor DarkGray

    Write-Host ""
    Write-Host "CAN WINDOWS RESTART THIS PC BY ITSELF?" -ForegroundColor Cyan
    if ($state.Protected) {
        Write-Host "  All the blocks this tool knows are on. It is not an absolute guarantee." -ForegroundColor Green
    } else {
        Write-Host "  YES. What is missing:" -ForegroundColor Red
        if (-not $state.PoliciesOn)  { Write-Host "    * The restart policies are not set." -ForegroundColor Yellow }
        if ($state.Keeper -ne "On")  { Write-Host "    * Active Hours do not cover the whole day (keeper: $($state.Keeper))." -ForegroundColor Yellow }
        foreach ($t in @($state.Tasks | Where-Object { $_.State -in @("Enabled", "Unreadable") })) {
            Write-Host "    * The task '$($t.Name)' is $($t.State)." -ForegroundColor Yellow
        }
        Write-Host "  To block restarts and keep updates on: Main Menu -> [1]." -ForegroundColor Gray
    }

    Write-Host ""
    Write-Host "THIS PC" -ForegroundColor Cyan
    $homeText = if ($sys.IsHome) { "Home edition: Windows may ignore the settings called 'policies'." } else { "Not a Home edition, so the settings called 'policies' are supported." }
    Write-Explained -Name "Windows version" -Value "$($sys.OSName) $($sys.DisplayVersion) (Build $($sys.BuildFull))" -WhatItIs "Your edition of Windows and its exact update level." -Meaning $homeText
    $pending = Test-RestartPending
    $pendingColor = if ($pending) { "Red" } else { "White" }
    $pendingText  = if ($pending) { "An installed update is waiting. Restart when it suits you." } else { "No installed update is waiting for a restart." }
    Write-Explained -Name "Restart pending" -Value $(if ($pending) { "Yes" } else { "No" }) -WhatItIs "Whether an update needs a restart to finish installing." -Meaning $pendingText -Color $pendingColor

    Write-Host ""
    Write-Host "THE FOUR THINGS THIS TOOL CONTROLS" -ForegroundColor Cyan
    Write-Explained -Name "Windows Update" -Value $state.WindowsUpdateMode -WhatItIs "How Windows itself gets updates. Change it in [3]." -Meaning (Get-ModeMeaning -Topic "Windows Update" -Mode $state.WindowsUpdateMode)
    $rebootColor = if ($state.Protected) { "Green" } else { "Red" }
    Write-Explained -Name "Auto-Reboot" -Value $state.AutoRebootMode -WhatItIs "Whether Windows may restart the PC to finish updates. Change it in [4]." -Meaning (Get-ModeMeaning -Topic "Auto-Reboot" -Mode $state.AutoRebootMode) -Color $rebootColor
    Write-Explained -Name "Microsoft Store" -Value $state.StoreUpdateMode -WhatItIs "Updates of apps installed from Microsoft Store. Change it in [5]." -Meaning (Get-ModeMeaning -Topic "Store Updates" -Mode $state.StoreUpdateMode)
    Write-Explained -Name "Defender" -Value $state.DefenderMode -WhatItIs "Updates of the virus list used by Windows' antivirus. Change it in [6]." -Meaning (Get-ModeMeaning -Topic "Defender Updates" -Mode $state.DefenderMode)

    Write-Host ""
    Write-Host "PAUSE AND ACTIVE HOURS" -ForegroundColor Cyan
    $pauseText = if ($state.PauseExpiry -eq "None") { "Updates are not paused." } else { "Updates stay paused until that date (UTC)." }
    Write-Explained -Name "Update pause ends" -Value $state.PauseExpiry -WhatItIs "The 'Pause updates' button of Windows Settings, which this tool can extend." -Meaning $pauseText
    $fixedPolicy = ((Get-RegVal -Path $RegWU -Name "SetActiveHours") -eq 1)
    $hoursPath   = if ($fixedPolicy) { $RegWU } else { $RegUX }
    $hStart = Get-RegVal -Path $hoursPath -Name "ActiveHoursStart"
    $hEnd   = Get-RegVal -Path $hoursPath -Name "ActiveHoursEnd"
    $hoursValue = if ($null -ne $hStart -and $null -ne $hEnd) { "{0:00}:00 to {1:00}:00" -f [int]$hStart, [int]$hEnd } else { "Not set" }
    $hoursText  = if ($state.Keeper -eq "On") { "They move every hour, so the current time is always inside." } else { "Outside these hours Windows may restart the PC for updates." }
    Write-Explained -Name "Active Hours" -Value $hoursValue -WhatItIs "Hours in which Windows does not restart for updates (18 at most)." -Meaning $hoursText
    $keeperText = switch ($state.Keeper) {
        "On"    { if ($state.Sweeps) { "Working: it runs every hour and also turns the restart tasks off again." } else { "Working: it runs every hour." } }
        "Off"   { "Not installed. It is added by [1], [4] -> [1] or [4] -> [2]." }
        default { "Installed, but not protecting now. Re-apply [1] or [4] -> [2]." }
    }
    Write-Explained -Name "Active Hours Keeper" -Value $state.Keeper -WhatItIs "This tool's own hourly task that moves Active Hours with the clock." -Meaning $keeperText

    Write-Host ""
    Write-Host "WINDOWS SERVICES THAT HANDLE UPDATES (programs that run in the background)" -ForegroundColor Cyan
    Write-Explained -Name "Windows Update (wuauserv)" -Value $state.WuauservStart -WhatItIs "Downloads and installs updates. Microsoft Store needs it too." -Meaning (Get-ServiceMeaning $state.WuauservStart)
    Write-Explained -Name "Update Orchestrator (UsoSvc)" -Value $state.UsoSvcStart -WhatItIs "Decides when to look for updates, install them and restart the PC." -Meaning (Get-ServiceMeaning $state.UsoSvcStart)
    Write-Explained -Name "Update Medic (WaaSMedicSvc)" -Value $state.WaaSMedicStart -WhatItIs "Repairs the update services, and can undo changes made to them." -Meaning (Get-ServiceMeaning $state.WaaSMedicStart)

    Write-Host ""
    Write-Host "RESTART TASKS (jobs that Windows runs at certain times or events)" -ForegroundColor Cyan
    Write-Host "  'Enabled' = Windows can use it. 'Disabled' = it cannot run. '[LOCKED]' = Windows" -ForegroundColor DarkGray
    Write-Host "  cannot easily turn it back on. 'NotRegistered' = a leftover file that does nothing." -ForegroundColor DarkGray
    $taskInfo = @{
        "Reboot"         = "Restarts the PC to finish updates."
        "Reboot_AC"      = "The same, while plugged in to power."
        "Reboot_Battery" = "The same, while on battery."
        "USO_UxBroker"   = "Shows update and restart notices; used by the restart process."
    }
    if ($state.Tasks.Count -eq 0) { Write-Host "  (No restart tasks found on this PC)" }
    foreach ($t in $state.Tasks) {
        $lockTag = if ($t.Locked) { "[LOCKED]" } else { "" }
        $color   = if ($t.State -in @("Enabled", "Unreadable")) { "Yellow" } else { "Green" }
        $what    = if ($taskInfo.ContainsKey($t.Name)) { $taskInfo[$t.Name] } else { "Another restart task of Windows Update." }
        Write-Host ("  {0,-15} {1,-13} {2,-8} {3}" -f $t.Name, $t.State, $lockTag, $what) -ForegroundColor $color
        if ($t.State -eq "Unreadable") { Write-Host "      Windows could not read it: $($t.Message)" -ForegroundColor Yellow }
    }
    $damaged = @(Get-TaskStatusList -NamePattern "." | Where-Object { $_.HasFile -ne $_.HasCache -or $_.State -eq "Unreadable" })
    if ($damaged.Count -gt 0) {
        Write-Host "  Other damaged Windows Update tasks (information only; this tool does not touch them):" -ForegroundColor DarkGray
        Write-Host "    $(($damaged | ForEach-Object { $_.Name }) -join ', ')" -ForegroundColor DarkGray
    }

    Write-Host ""
    Write-Host "WHO TURNED OFF OR RESTARTED THIS PC (last 5 times recorded by Windows)" -ForegroundColor Cyan
    try {
        $events = Get-WinEvent -FilterHashtable @{ LogName = "System"; Id = 1074 } -MaxEvents 5 -ErrorAction Stop
        foreach ($ev in $events) {
            $values = @($ev.Properties | ForEach-Object { [string]$_.Value })
            while ($values.Count -lt 7) { $values += "Unknown" }
            $bySystem = ($null -ne $ev.UserId -and $ev.UserId.Value -eq "S-1-5-18")
            $program  = ($values[0] -replace "\s*\([^)]*\)$", "").Split("\")[-1]
            $meaning  = Get-RestartEventMeaning -ReasonCode $values[3] -BySystem $bySystem
            $color    = if ($meaning -cmatch "^WINDOWS") { "Red" } else { "White" }
            Write-Host ""
            Write-Host "  $($ev.TimeCreated.ToString('yyyy-MM-dd HH:mm'))  $($values[4])" -ForegroundColor $color
            Write-Host "      Meaning : $meaning" -ForegroundColor Gray
            Write-Host "      Details : account $($values[6]), program $program, reason code $($values[3])" -ForegroundColor DarkGray
        }
    } catch {
        Write-Host "  (Windows has no such records, or they could not be read)"
    }
    Write-Host ""
    Write-Host "=================================================================" -ForegroundColor Cyan
}

# Returns to the original state of this PC (not to the Windows defaults) and shows it before asking.
function Restore-AllSettings {
    if ($null -eq (Get-ToolData).Original) {
        if (Test-ProtectionPresent) {
            Remove-ProtectionWithoutBackup
            return
        }
        Write-Host "[INFO] There are no saved settings to restore, and restart protection is off." -ForegroundColor Yellow
        Show-OtherChangedSettings
        return
    }
    $backup = (Get-ToolData).Original

    $info = @{
        Aggressive = $true
        Title      = "Restore the ORIGINAL State of This PC"
        WhatItDoes = @(
            "Returns every setting this tool manages to what it was on $($backup.BackupCreatedUtc) UTC:"
            "  Windows Update : $($backup.OriginalState.WindowsUpdate)"
            "  Auto-Reboot    : $($backup.OriginalState.AutoReboot)"
            "  Store          : $($backup.OriginalState.Store)"
            "  Defender       : $($backup.OriginalState.Defender)"
            "Includes policies, Active Hours, the 3 update services, restart tasks and"
            "their permissions. Values that did not exist before are removed, and so is the"
            "hourly 'WinUpdateGuard Active Hours Keeper' task."
            "If Windows denies a task change to administrators, that change is repeated as"
            "SYSTEM through a temporary task, deleted right after."
        )
        Risks      = @(
            "All protections added by WinUpdateGuard are removed. If a restart is pending,"
            "Windows may restart the PC on its own: save your work first."
            "This is your original state, not the factory state. For factory Windows Update"
            "behavior use Main Menu -> [3] -> [4]."
        )
        HowToUndo  = @("Re-apply any individual protection from Main Menu [3]-[6].")
    }
    if (-not (Confirm-TransparentAction @info)) { return }

    Start-ChangeSet -AllowSystem
    Unlock-RebootTaskAcls
    Remove-ActiveHoursKeeper
    foreach ($entry in $ManagedRegistry) {
        Restore-RegistryBaseline -Backup $backup -Path $entry.Path -Names $entry.Names
    }
    foreach ($s in $ManagedServices) {
        $start = [int]$backup.Services.$s
        if ($start -ge 2) { Set-ServiceStartSafe -ServiceName $s -StartType $start }
    }
    Restore-TaskBaseline -Backup $backup
    if ($backup.Defender) { Restore-DefenderPreference -Backup $backup }

    $state = Get-LiveState
    if ($state.WindowsUpdateMode -ne $backup.OriginalState.WindowsUpdate) {
        Add-StepNote "Windows Update mode is now '$($state.WindowsUpdateMode)'; it was '$($backup.OriginalState.WindowsUpdate)' (normal if an old pause has expired)."
    }
    $restored = (@($script:StepFailures).Count -eq 0)
    if ($restored) {
        try {
            Save-ToolData -Changes @{ Original = $null }
        } catch {
            Add-StepFailure "The old backup could not be cleared: $($_.Exception.Message)"
            $restored = $false
        }
    }
    Complete-ChangeSet -Action "RESTORE_ALL" -Details "Restored the original state of this PC." -SuccessMessage "Original state restored and verified."
    if ($restored) {
        Write-Host "  WinUpdateGuard has no changes left on this PC. To remove it, just delete its folder." -ForegroundColor Gray
    }
}

# ==============================================================================
# INTERACTIVE MENUS
# ==============================================================================
function Show-Header {
    Clear-Host
    $sys   = Get-SystemInfo
    $state = Get-LiveState

    Write-Host "========================================================================" -ForegroundColor Cyan
    Write-Host "  $ScriptName v$ScriptVersion" -ForegroundColor White
    Write-Host "  Author: $ScriptAuthor | Assisted by $ScriptAssistant" -ForegroundColor DarkGray
    Write-Host "========================================================================" -ForegroundColor Cyan
    Write-Host ("  System          : {0} {1} (Build {2})" -f $sys.OSName, $sys.DisplayVersion, $sys.BuildFull)
    if ($sys.IsHome) {
        Write-Host "  [NOTE] Home edition detected: UX Pause & Task blocking are recommended." -ForegroundColor Yellow
    }
    foreach ($row in @(
        @("Windows Update  ", $state.WindowsUpdateMode),
        @("Auto-Reboot     ", $state.AutoRebootMode),
        @("Store Updates   ", $state.StoreUpdateMode),
        @("Defender Updates", $state.DefenderMode)
    )) {
        Write-Host ("  {0}: {1}" -f $row[0], $row[1]) -ForegroundColor White
        Write-Host ("      {0}" -f (Get-ModeMeaning -Topic $row[0].Trim() -Mode $row[1])) -ForegroundColor DarkGray
    }
    Show-RestartPendingWarning
    if (@($script:StartupDrifts).Count -gt 0) {
        Write-Host "------------------------------------------------------------------------" -ForegroundColor Red
        Write-Host "  [DRIFT DETECTED] Settings had changed since the last use of this tool:" -ForegroundColor Red
        foreach ($d in $script:StartupDrifts) {
            Write-Host "    * $d" -ForegroundColor Yellow
        }
    }
    Write-Host "========================================================================" -ForegroundColor Cyan
}

function Menu-WindowsUpdate {
    Write-Host ""
    Write-Host "--- Configure Windows Update Mode ---" -ForegroundColor Cyan
    Write-Host "  (Each option shows affected services, risks, and undo steps before applying)" -ForegroundColor DarkGray
    Write-Host "  [1] Notify Only        - GPO notify before download/install (Pro/Enterprise)"
    Write-Host "  [2] Extended UX Pause  - Pause updates up to 7300 days (Pro & Home, Store stays ON)"
    Write-Host "  [3] Strict Hard Lock   - [AGGRESSIVE] Turns off ALL updates, including Microsoft Store"
    Write-Host "  [4] Windows Default    - Factory behavior: automatic updates ON"
    Write-Host "  [0] Back"
    $c = Read-Host "Select option"
    switch ($c) {
        "1" { Set-WindowsUpdateNotifyOnly }
        "2" { Set-WindowsUpdatePauseInteractive }
        "3" { Set-WindowsUpdateStrict }
        "4" { Set-WindowsUpdateDefault }
        "0" { return }
        default { Write-Host "Invalid option." -ForegroundColor Yellow }
    }
}

function Menu-AutoReboot {
    Write-Host ""
    Write-Host "--- Configure Auto-Reboot Protection (Independent of Updates) ---" -ForegroundColor Cyan
    Write-Host "  (Each option shows affected tasks/policies, risks, and undo steps before applying)" -ForegroundColor DarkGray
    Write-Host "  [1] Standard Block       - Asks Windows not to restart: policies, 24h Active Hours, tasks off"
    Write-Host "  [2] Strict Hardened Lock - [AGGRESSIVE] Standard + stops Windows from turning those tasks on"
    Write-Host "                             (recommended if this PC must never restart by itself)"
    Write-Host "  [3] Remove Protection    - Original Active Hours, tasks and permissions"
    Write-Host "  [0] Back"
    $c = Read-Host "Select option"
    switch ($c) {
        "1" { Set-AutoRebootStandard }
        "2" { Set-AutoRebootStrict }
        "3" { Set-AutoRebootDefault }
        "0" { return }
        default { Write-Host "Invalid option." -ForegroundColor Yellow }
    }
}

function Menu-Store {
    Write-Host ""
    Write-Host "--- Configure Microsoft Store Auto-Updates ---" -ForegroundColor Cyan
    Write-Host "  [1] Manual Updates Only - Disable automatic background app downloads (Policy)"
    Write-Host "  [2] Restore Default     - Allow automatic background Store app updates"
    Write-Host "  [0] Back"
    $c = Read-Host "Select option"
    switch ($c) {
        "1" { Set-StoreManual -EnableManual $true }
        "2" { Set-StoreManual -EnableManual $false }
        "0" { return }
        default { Write-Host "Invalid option." -ForegroundColor Yellow }
    }
}

function Menu-Defender {
    Write-Host ""
    Write-Host "--- Configure Windows Defender Definition Updates ---" -ForegroundColor Cyan
    Write-Host "  [1] Manual Updates Only         - Stop scheduled background definition downloads"
    Write-Host "  [2] Update Defender Now         - One-time manual definition update (no reboot)"
    Write-Host "  [3] Restore Default             - Resume automatic background definition updates"
    Write-Host "  [0] Back"
    $c = Read-Host "Select option"
    switch ($c) {
        "1" { Set-DefenderManual -EnableManual $true }
        "2" { Invoke-ManualDefenderUpdate }
        "3" { Set-DefenderManual -EnableManual $false }
        "0" { return }
        default { Write-Host "Invalid option." -ForegroundColor Yellow }
    }
}

function Show-ConfigLog {
    Clear-Host
    Write-Host "====================== HISTORY OF CHANGES =======================" -ForegroundColor Cyan
    Write-Host "  What this tool did on this PC, oldest first. Names ending in _INCOMPLETE had a step" -ForegroundColor DarkGray
    Write-Host "  that failed. DRIFT DETECTED means something else changed a setting." -ForegroundColor DarkGray
    Write-Host "  Option [2] explains the current status in plain words." -ForegroundColor DarkGray
    foreach ($line in @((Get-ToolData).History)) {
        if (-not $line) { continue }
        $parts = $line -split " \| WU=", 2
        Write-Host ""
        Write-Host "  $($parts[0])" -ForegroundColor White
        if ($parts.Count -eq 2) { Write-Host "      Result: Windows Update=$($parts[1])" -ForegroundColor DarkGray }
    }
    Write-Host ""
    Write-Host "  Saved in: $DataFile" -ForegroundColor DarkGray
}

# ==============================================================================
# MAIN ENTRY POINT WITH GLOBAL ERROR GUARD
# ==============================================================================
try {
    if (-not (Test-IsAdministrator)) {
        Write-Host "[ERROR] Administrator privileges are required." -ForegroundColor Red
        Write-Host "Please run Launch-WinUpdateGuard.bat or start PowerShell as Administrator." -ForegroundColor Yellow
        Read-Host "Press Enter to exit"
        exit 1
    }

    try {
        $lastState = (Get-ToolData).LastState
    } catch {
        Write-Host "[ERROR] $($_.Exception.Message)" -ForegroundColor Red
        Write-Host "Nothing was changed." -ForegroundColor Yellow
        Read-Host "Press Enter to exit"
        exit 1
    }
    if ($null -eq $lastState) {
        Update-ConfigLog -Action "FIRST_USE" -Details "Recorded the state of this PC before any change."
    } elseif ($lastState.ToolVersion -ne $ScriptVersion) {
        Update-ConfigLog -Action "TOOL_VERSION_CHANGE" -Details "Now using v$ScriptVersion."
    } else {
        $script:StartupDrifts = @(Test-ConfigDrift)
        if ($script:StartupDrifts.Count -gt 0) {
            Update-ConfigLog -Action "DRIFT DETECTED" -Details ($script:StartupDrifts -join " / ")
        }
    }

    Resume-InterruptedSession

    $running = $true
    while ($running) {
        Show-Header
        Write-Host "  [1] Quick Setup: Updates ON, Restarts BLOCKED (recommended)" -ForegroundColor Green
        Write-Host "  [2] View Full Status, Explained (what each thing is, and who restarted the PC)"
        Write-Host "  [3] Configure Windows Update Mode"
        Write-Host "  [4] Configure Auto-Reboot Protection"
        Write-Host "  [5] Configure Microsoft Store Auto-Updates"
        Write-Host "  [6] Configure Windows Defender Auto-Updates"
        Write-Host "  [7] Manual Update Session (with Auto-Reboot Protection)"
        Write-Host "  [8] View History of Changes"
        Write-Host "  [9] Restore the Original State of This PC"
        Write-Host "  [0] Exit"
        Write-Host ""
        $choice = Read-Host "Select an option"

        switch ($choice) {
            "1" { Set-UpdatesOnRestartsBlocked; Read-Host "`nPress Enter to continue" }
            "2" { Show-FullDiagnostics; Read-Host "`nPress Enter to continue" }
            "3" { Menu-WindowsUpdate; Read-Host "`nPress Enter to continue" }
            "4" { Menu-AutoReboot; Read-Host "`nPress Enter to continue" }
            "5" { Menu-Store; Read-Host "`nPress Enter to continue" }
            "6" { Menu-Defender; Read-Host "`nPress Enter to continue" }
            "7" { Start-ManualUpdateSession; Read-Host "`nPress Enter to continue" }
            "8" { Show-ConfigLog; Read-Host "`nPress Enter to continue" }
            "9" { Restore-AllSettings; Read-Host "`nPress Enter to continue" }
            "0" { $running = $false }
            default { Write-Host "Invalid option." -ForegroundColor Yellow; Start-Sleep -Seconds 1 }
        }
    }
} catch {
    Write-Host ""
    Write-Host "[FATAL ERROR] WinUpdateGuard encountered an unexpected error:" -ForegroundColor Red
    Write-Host "  Message : $($_.Exception.Message)" -ForegroundColor Yellow
    Write-Host "  Line    : $($_.InvocationInfo.ScriptLineNumber)" -ForegroundColor Yellow
    Write-Host "  Detail  : $($_.InvocationInfo.Line.Trim())" -ForegroundColor DarkGray
    Read-Host "`nPress Enter to close"
    exit 1
}