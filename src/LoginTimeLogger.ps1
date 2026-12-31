#Requires -Version 5.1
<#
.SYNOPSIS
  Background monitor: accumulates time the target user is logged in with the screen unlocked.
.DESCRIPTION
  Intended to run elevated (SYSTEM or Administrator) via a startup Scheduled Task.
  Locked sessions are excluded. Log files are written under the Administrator profile.
#>
[CmdletBinding()]
param(
    [string]$ConfigPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Initialize before any Write-LoggerEvent call (StrictMode forbids reading unset script vars).
# LogDirectory for the per-day service-yyyy-MM-dd.log ($null = not set up yet).
$script:ServiceLogDirectory = $null
$script:DebugLogPath = $null
$script:InstanceMutex = $null
$script:InstallRoot = $null
# Remote "break" launch retries (cleared only after success or max attempts).
$script:PendingBreakAttempts = 0
# Remote "disable-break" — applied on next poll to live state (today only).
$script:PendingDisableForcedBreak = $false
# True when disable-break was already written to state.json during commands exchange
# (so Apply-PendingDisableForcedBreak only syncs live $state and skips a second day-log line).
$script:DisableForcedBreakDiskSaved = $false
# Remote "enable-break" — undo today's disable-break on next poll.
$script:PendingEnableForcedBreak = $false
$script:EnableForcedBreakDiskSaved = $false
# Remote "disable-unlocking" / "enable-unlocking" — day to sync into live state
# ($null = nothing pending; '' = cleared by enable-unlocking).
$script:PendingUnlockingDisabledDate = $null
$script:UnlockingReenableFailLogged = $false
# Remote "set-break [t|f]" — persist UnlockQuotaEnabled ($null = none).
$script:PendingUnlockQuotaEnabled = $null
# Remote "download-config" — reload runtime config.json on next poll.
$script:PendingConfigReload = $false
# Remote "hibernate [HH:MM]" — hibernate when UnlockedSecondsToday >= threshold.
$script:PendingHibernateAfterSeconds = $null
# SCP host ICMP ping failure streak (1-minute cycle email backoff).
$script:ScpPingFailStartedUtc = $null
$script:ScpPingFailEmailsSent = 0
$script:ScpPingLastEmailUtc = $null
$script:ScpPingConsecutiveFails = 0
$script:ScpPingFirstFailUtc = $null
$script:ScpPingFailThreshold = 5
# Log exempt non-LAN skip once per process (avoid per-minute spam).
$script:NonLanIpExemptSkipLogged = $false

$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path (Split-Path -Parent $scriptDir) 'config\config.json'
}

$commonErrorPath = Join-Path $scriptDir 'Common-Error.ps1'
if (-not (Test-Path -LiteralPath $commonErrorPath)) {
    throw @"
LoginTimeLogger startup failed: shared error helper missing.
Expected file: $commonErrorPath
ScriptDir: $scriptDir
ConfigPath argument: $ConfigPath
"@
}
. $commonErrorPath
$null = Initialize-ErrorLog -ConfigPath $ConfigPath
if (Get-Command Initialize-SmtpAlerts -ErrorAction SilentlyContinue) {
    $null = Initialize-SmtpAlerts -ConfigPath $ConfigPath
}

function Write-LoggerEvent {
    param(
        [Parameter(Mandatory)][string]$Message,
        [ValidateSet('INFO', 'WARN', 'ERROR')][string]$Level = 'INFO'
    )
    $line = '{0:yyyy-MM-dd HH:mm:ss} [{1}] {2}' -f (Get-Date), $Level, $Message
    # Never Write-Output: callers that both log and return
    # (Read-UpdateState, Sync-UpdateRepository, Read-State) would
    # otherwise receive Object[] and StrictMode property sets fail.
    Write-Host $line
    if (-not [string]::IsNullOrWhiteSpace([string]$script:ServiceLogDirectory)) {
        $serviceLogPath = Get-ServiceLogPath -LogDirectory $script:ServiceLogDirectory
        try {
            Add-Content -LiteralPath $serviceLogPath -Value $line -Encoding UTF8
        }
        catch {
            $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'LoginTimeLogger' -Context (
                "Write-LoggerEvent failed writing to '{0}'" -f $serviceLogPath)
        }
    }
    if ($Level -eq 'ERROR' -or $Level -eq 'WARN') {
        $null = Write-ErrorMessage -Message $Message -Level $Level -Source 'LoginTimeLogger'
    }
}

function Write-DebugLog {
    <#
      Append a debug line to LogDirectory\debug.log (and Host). Never throws.
      Used to diagnose remote commands.txt "break" and other hard-to-see paths.
    #>
    param(
        [Parameter(Mandatory)][string]$Message,
        [string]$Source = 'LoginTimeLogger'
    )

    $line = '{0:yyyy-MM-dd HH:mm:ss.fff} [DEBUG] [{1}] {2}' -f (Get-Date), $Source, $Message
    try { Write-Host $line } catch { }
    $path = [string]$script:DebugLogPath
    if ([string]::IsNullOrWhiteSpace($path)) {
        return
    }
    try {
        $dir = Split-Path -Parent $path
        if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        Add-Content -LiteralPath $path -Value $line -Encoding UTF8
    }
    catch {
        # Never fail the monitor on debug I/O.
    }
}

function Import-SessionQueryType {
    param([Parameter(Mandatory)][string]$SourcePath)

    if (-not (Test-Path -LiteralPath $SourcePath)) {
        throw @"
SessionQuery source file not found.
Path: $SourcePath
ScriptDir: $scriptDir
"@
    }

    if (-not ('SessionQuery' -as [type])) {
        try {
            $source = Get-Content -LiteralPath $SourcePath -Raw -Encoding UTF8
            Add-Type -TypeDefinition $source -Language CSharp -ErrorAction Stop
        }
        catch {
            $details = Format-ErrorDetails -ErrorRecord $_ -Context ("Add-Type failed for SessionQuery.cs at '{0}'" -f $SourcePath)
            throw (New-Object System.Exception(("Failed to compile SessionQuery from '{0}'.`r`n{1}" -f $SourcePath, $details), $_.Exception))
        }
    }
}

function Get-Config {
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        throw @"
Config file not found.
Path: $Path
ScriptDir: $scriptDir
Current user: $env:USERNAME
"@
    }

    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    }
    catch {
        $details = Format-ErrorDetails -ErrorRecord $_ -Context ("Parsing config JSON failed: '{0}'" -f $Path)
        throw (New-Object System.Exception(("Invalid config JSON at '{0}'.`r`n{1}" -f $Path, $details), $_.Exception))
    }

    $cfgTargetUsername = Get-OptionalPropertyValue -InputObject $raw -Name 'TargetUsername'
    if ([string]::IsNullOrWhiteSpace([string]$cfgTargetUsername)) {
        $cfgAdminHint = Get-OptionalPropertyValue -InputObject $raw -Name 'AdministratorProfile'
        $cfgLogHint = Get-OptionalPropertyValue -InputObject $raw -Name 'LogDirectory'
        throw @"
Config.TargetUsername is required (local SAM, DOMAIN\user, or user@upn.domain).
Config path: $Path
AdministratorProfile in file: $cfgAdminHint
LogDirectory in file: $cfgLogHint
"@
    }

    # Prefer configured admin profile (e.g. C:\Users\AdminName). Fall back to the
    # elevating user's profile when possible - do not require built-in Administrator.
    $adminHome = $null
    $cfgAdminProfile = Get-OptionalPropertyValue -InputObject $raw -Name 'AdministratorProfile'
    if (-not [string]::IsNullOrWhiteSpace([string]$cfgAdminProfile)) {
        $adminHome = [string]$cfgAdminProfile
    }
    elseif (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE) -and
        ($env:USERPROFILE -notmatch '\\System32\\config\\systemprofile$')) {
        $adminHome = $env:USERPROFILE
    }
    else {
        $adminHome = Join-Path $env:SystemDrive ('Users\{0}' -f $env:USERNAME)
    }

    $logDirectory = Join-Path $adminHome 'LoginTimeLogs'
    $cfgLogDir = Get-OptionalPropertyValue -InputObject $raw -Name 'LogDirectory'
    if (-not [string]::IsNullOrWhiteSpace([string]$cfgLogDir)) {
        $logDirectory = [string]$cfgLogDir
    }

    $pollSeconds = 5
    $cfgPoll = Get-OptionalPropertyValue -InputObject $raw -Name 'PollIntervalSeconds'
    if ($null -ne $cfgPoll -and [int]$cfgPoll -gt 0) {
        $pollSeconds = [int]$cfgPoll
    }

    # Opt-in: self-update is off unless explicitly enabled (remote code as SYSTEM).
    $updateEnabled = $true
    $cfgUpdateEnabled = Get-OptionalPropertyValue -InputObject $raw -Name 'UpdateEnabled'
    if ($null -ne $cfgUpdateEnabled) {
        $updateEnabled = [bool]$cfgUpdateEnabled
    }

    $updateRepoUrl = 'https://github.com/ldorau/log-logged-in-time.git'
    $cfgUpdateRepo = Get-OptionalPropertyValue -InputObject $raw -Name 'UpdateRepoUrl'
    if (-not [string]::IsNullOrWhiteSpace([string]$cfgUpdateRepo)) {
        $updateRepoUrl = [string]$cfgUpdateRepo
    }

    $updateBranch = 'main'
    $cfgUpdateBranch = Get-OptionalPropertyValue -InputObject $raw -Name 'UpdateBranch'
    if (-not [string]::IsNullOrWhiteSpace([string]$cfgUpdateBranch)) {
        $updateBranch = [string]$cfgUpdateBranch
    }

    $updateClonePath = Join-Path $adminHome 'LoginTimeLogger\repo'
    $cfgUpdateClone = Get-OptionalPropertyValue -InputObject $raw -Name 'UpdateClonePath'
    if (-not [string]::IsNullOrWhiteSpace([string]$cfgUpdateClone)) {
        $updateClonePath = [string]$cfgUpdateClone
    }

    $serverDns = ''
    $cfgServerDns = Get-OptionalPropertyValue -InputObject $raw -Name 'ServerDNS'
    if (-not [string]::IsNullOrWhiteSpace([string]$cfgServerDns)) {
        $serverDns = [string]$cfgServerDns.Trim()
    }

    $scpOnLockEnabled = $false
    $cfgScpEnabled = Get-OptionalPropertyValue -InputObject $raw -Name 'ScpOnLockEnabled'
    if ($null -ne $cfgScpEnabled) {
        $scpOnLockEnabled = [bool]$cfgScpEnabled
    }

    $scpHost = ''
    $cfgScpHost = Get-OptionalPropertyValue -InputObject $raw -Name 'ScpHost'
    if (-not [string]::IsNullOrWhiteSpace([string]$cfgScpHost)) {
        $scpHost = [string]$cfgScpHost
    }

    $scpUser = ''
    $cfgScpUser = Get-OptionalPropertyValue -InputObject $raw -Name 'ScpUser'
    if (-not [string]::IsNullOrWhiteSpace([string]$cfgScpUser)) {
        $scpUser = [string]$cfgScpUser
    }

    $scpRemoteDirectory = ''
    $cfgScpRemote = Get-OptionalPropertyValue -InputObject $raw -Name 'ScpRemoteDirectory'
    if (-not [string]::IsNullOrWhiteSpace([string]$cfgScpRemote)) {
        $scpRemoteDirectory = [string]$cfgScpRemote
    }

    $scpPort = 22
    $cfgScpPort = Get-OptionalPropertyValue -InputObject $raw -Name 'ScpPort'
    if ($null -ne $cfgScpPort -and [int]$cfgScpPort -gt 0) {
        $scpPort = [int]$cfgScpPort
    }

    # BHistory SCP is always on when the SCP endpoint is configured.
    $scpNeedsIdentity = $scpOnLockEnabled -or -not [string]::IsNullOrWhiteSpace($scpHost)

    $scpIdentityFile = ''
    $cfgScpIdentity = Get-OptionalPropertyValue -InputObject $raw -Name 'ScpIdentityFile'
    if (-not [string]::IsNullOrWhiteSpace([string]$cfgScpIdentity)) {
        $scpIdentityFile = [string]$cfgScpIdentity
    }
    elseif ($scpNeedsIdentity) {
        $scpIdentityFile = Join-Path $adminHome 'LoginTimeLogger\ssh\id_ed25519'
    }

    $scpKnownHostsFile = ''
    $cfgScpKnownHosts = Get-OptionalPropertyValue -InputObject $raw -Name 'ScpKnownHostsFile'
    if (-not [string]::IsNullOrWhiteSpace([string]$cfgScpKnownHosts)) {
        $scpKnownHostsFile = [string]$cfgScpKnownHosts
    }
    elseif ($scpNeedsIdentity) {
        $scpKnownHostsFile = Join-Path $adminHome 'LoginTimeLogger\ssh\known_hosts'
    }

    $adminUsername = ''
    $cfgAdminUser = Get-OptionalPropertyValue -InputObject $raw -Name 'AdminUsername'
    if (-not [string]::IsNullOrWhiteSpace([string]$cfgAdminUser)) {
        $adminUsername = [string]$cfgAdminUser
    }

    $lockSignalPath = Join-Path $env:ProgramData 'LoginTimeLogger\lock-signal.json'
    $cfgLockSignal = Get-OptionalPropertyValue -InputObject $raw -Name 'LockSignalPath'
    if (-not [string]::IsNullOrWhiteSpace([string]$cfgLockSignal)) {
        $lockSignalPath = [string]$cfgLockSignal
    }

    # Every N minutes of unlocked time: warn (Twoje oczy...) then LockWorkStation.
    # Missing UnlockQuotaEnabled => disabled (opt-in for older runtime configs).
    $unlockQuotaEnabled = $false
    $cfgUnlockQuotaEnabled = Get-OptionalPropertyValue -InputObject $raw -Name 'UnlockQuotaEnabled'
    if ($null -ne $cfgUnlockQuotaEnabled) {
        $unlockQuotaEnabled = [bool]$cfgUnlockQuotaEnabled
    }
    $unlockQuotaMinutes = 60
    $cfgUnlockQuotaMinutes = Get-OptionalPropertyValue -InputObject $raw -Name 'UnlockQuotaMinutes'
    if ($null -ne $cfgUnlockQuotaMinutes -and [int]$cfgUnlockQuotaMinutes -gt 0) {
        $unlockQuotaMinutes = [int]$cfgUnlockQuotaMinutes
    }
    $unlockQuotaWarnSeconds = 3
    $cfgUnlockQuotaWarn = Get-OptionalPropertyValue -InputObject $raw -Name 'UnlockQuotaWarnSeconds'
    if ($null -ne $cfgUnlockQuotaWarn -and [int]$cfgUnlockQuotaWarn -gt 0) {
        $unlockQuotaWarnSeconds = [int]$cfgUnlockQuotaWarn
    }
    # After a forced lock, require this many minutes locked before unlocked time continues.
    $unlockQuotaMinBreakMinutes = 5
    $cfgMinBreak = Get-OptionalPropertyValue -InputObject $raw -Name 'UnlockQuotaMinBreakMinutes'
    if ($null -ne $cfgMinBreak -and [int]$cfgMinBreak -gt 0) {
        $unlockQuotaMinBreakMinutes = [int]$cfgMinBreak
    }

    [pscustomobject]@{
        AdminUsername           = $adminUsername
        TargetUsername          = [string]$cfgTargetUsername
        AdministratorProfile    = $adminHome
        LogDirectory            = $logDirectory
        PollIntervalSeconds     = $pollSeconds
        ConfigPath              = $Path
        LockSignalPath          = $lockSignalPath
        UpdateEnabled           = $updateEnabled
        UpdateRepoUrl           = $updateRepoUrl
        UpdateBranch            = $updateBranch
        UpdateClonePath         = $updateClonePath
        ServerDNS               = $serverDns
        ScpOnLockEnabled        = $scpOnLockEnabled
        ScpHost                 = $scpHost
        ScpUser                 = $scpUser
        ScpRemoteDirectory      = $scpRemoteDirectory
        ScpPort                 = $scpPort
        ScpIdentityFile         = $scpIdentityFile
        ScpKnownHostsFile       = $scpKnownHostsFile
        UnlockQuotaEnabled      = $unlockQuotaEnabled
        UnlockQuotaMinutes      = $unlockQuotaMinutes
        UnlockQuotaWarnSeconds  = $unlockQuotaWarnSeconds
        UnlockQuotaMinBreakMinutes = $unlockQuotaMinBreakMinutes
    }
}

function Initialize-SecureLogDirectory {
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)]
        [Alias('DeniedUsername')]
        [string]$TargetUsername,
        [Parameter(Mandatory)][string]$AdministratorProfile,
        [string]$AdminUsername = ''
    )

    try {
        if (-not (Test-Path -LiteralPath $Directory)) {
            New-Item -ItemType Directory -Path $Directory -Force | Out-Null
        }

        $acl = Get-Acl -LiteralPath $Directory
        $acl.SetAccessRuleProtection($true, $false)

        foreach ($rule in @($acl.Access)) {
            $null = $acl.RemoveAccessRule($rule)
        }

        # Allow the admin account + SYSTEM. Prefer AdminUsername (DOMAIN\user / UPN);
        # fall back to ProfileList match on AdministratorProfile (works under SYSTEM).
        # Target gets Deny FullControl (no read/write/execute) unless target == admin.
        $sidSystem = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
        $allowedAdminSid = $null
        if (-not [string]::IsNullOrWhiteSpace($AdminUsername)) {
            $allowedAdminSid = Resolve-WindowsAccountSid -UserName $AdminUsername -ProfilePath $AdministratorProfile
        }
        if (-not $allowedAdminSid) {
            $allowedAdminSid = Resolve-WindowsAccountSid -UserName $AdministratorProfile -ProfilePath $AdministratorProfile
        }
        if (-not $allowedAdminSid) {
            $adminLeaf = Split-Path -Leaf (Get-NormalizedProfilePath -Path $AdministratorProfile)
            throw ("Could not resolve administrator account for ACL Allow. AdminUsername='{0}'; profile='{1}'; leaf='{2}'. Tried NTAccount and ProfileList." -f `
                    $AdminUsername, $AdministratorProfile, $adminLeaf)
        }

        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                    $allowedAdminSid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                    $sidSystem, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))

        $targetSid = Resolve-WindowsAccountSid -UserName $TargetUsername -ProfilePath $AdministratorProfile
        if ($targetSid) {
            if ($targetSid.Value -eq $allowedAdminSid.Value) {
                # Allowed for testing when admin and measured user are the same account.
                Write-LoggerEvent -Level INFO -Message (
                    "TargetUsername '{0}' matches admin profile account; skipping target deny ACE on '{1}' (OK for testing)." -f `
                        $TargetUsername, $Directory)
            }
            else {
                try {
                    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                                $targetSid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Deny')))
                }
                catch {
                    $details = Format-ErrorDetails -ErrorRecord $_ -Context (
                        "Adding target deny ACE failed; user='{0}'; sid='{1}'; directory='{2}'" -f `
                            $TargetUsername, $targetSid.Value, $Directory)
                    Write-LoggerEvent -Level WARN -Message $details
                }
            }
        }
        else {
            Write-LoggerEvent -Level WARN -Message (
                "Could not resolve '{0}' to a SID for deny ACE on '{1}'." -f $TargetUsername, $Directory)
        }

        Set-Acl -LiteralPath $Directory -AclObject $acl
    }
    catch {
        $details = Format-ErrorDetails -ErrorRecord $_ -Context (
            "Initialize-SecureLogDirectory failed; directory='{0}'; targetUser='{1}'" -f $Directory, $TargetUsername)
        throw (New-Object System.Exception($details, $_.Exception))
    }
}

function Initialize-SecureInstallRoot {
    <#
      Program Files\LoginTimeLogger: admin + SYSTEM FullControl; target Deny
      FullControl (no read/write/execute of sources/scripts).
    #>
    param(
        [Parameter(Mandatory)][string]$InstallRoot,
        [Parameter(Mandatory)][string]$TargetUsername,
        [Parameter(Mandatory)][string]$AdministratorProfile,
        [string]$AdminUsername = ''
    )

    try {
        if (-not (Test-Path -LiteralPath $InstallRoot)) {
            return
        }

        $acl = Get-Acl -LiteralPath $InstallRoot
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($rule in @($acl.Access)) {
            $null = $acl.RemoveAccessRule($rule)
        }

        $sidSystem = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
        $allowedAdminSid = $null
        if (-not [string]::IsNullOrWhiteSpace($AdminUsername)) {
            $allowedAdminSid = Resolve-WindowsAccountSid -UserName $AdminUsername -ProfilePath $AdministratorProfile
        }
        if (-not $allowedAdminSid) {
            $allowedAdminSid = Resolve-WindowsAccountSid -UserName $AdministratorProfile -ProfilePath $AdministratorProfile
        }
        if (-not $allowedAdminSid) {
            throw ("Could not resolve administrator account for install-root ACL. AdminUsername='{0}'; profile='{1}'." -f `
                    $AdminUsername, $AdministratorProfile)
        }

        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                    $allowedAdminSid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                    $sidSystem, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))

        $targetSid = Resolve-WindowsAccountSid -UserName $TargetUsername -ProfilePath $AdministratorProfile
        if ($targetSid -and $targetSid.Value -ne $allowedAdminSid.Value) {
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                        $targetSid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Deny')))
        }
        elseif ($targetSid -and $targetSid.Value -eq $allowedAdminSid.Value) {
            Write-LoggerEvent -Level INFO -Message (
                "TargetUsername '{0}' matches admin; skipping deny ACE on install root '{1}'." -f `
                    $TargetUsername, $InstallRoot)
        }

        Set-Acl -LiteralPath $InstallRoot -AclObject $acl
        Get-ChildItem -LiteralPath $InstallRoot -Recurse -Force -ErrorAction SilentlyContinue |
            ForEach-Object {
                try {
                    Set-Acl -LiteralPath $_.FullName -AclObject $acl
                }
                catch { }
            }
    }
    catch {
        $details = Format-ErrorDetails -ErrorRecord $_ -Context (
            "Initialize-SecureInstallRoot failed; installRoot='{0}'; targetUser='{1}'" -f `
                $InstallRoot, $TargetUsername)
        Write-LoggerEvent -Level WARN -Message $details
    }
}

function Initialize-SecureSshDirectory {
    param(
        [Parameter(Mandatory)][string]$Directory,
        [Parameter(Mandatory)][string]$AdministratorProfile,
        [string]$AdminUsername = ''
    )

    try {
        if (-not (Test-Path -LiteralPath $Directory)) {
            New-Item -ItemType Directory -Path $Directory -Force | Out-Null
        }

        $sidSystem = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
        $allowedAdminSid = $null
        if (-not [string]::IsNullOrWhiteSpace($AdminUsername)) {
            $allowedAdminSid = Resolve-WindowsAccountSid -UserName $AdminUsername -ProfilePath $AdministratorProfile
        }
        if (-not $allowedAdminSid) {
            $allowedAdminSid = Resolve-WindowsAccountSid -UserName $AdministratorProfile -ProfilePath $AdministratorProfile
        }
        if (-not $allowedAdminSid) {
            throw ("Could not resolve administrator account for SSH ACL. AdminUsername='{0}'; profile='{1}'." -f `
                    $AdminUsername, $AdministratorProfile)
        }

        $acl = Get-Acl -LiteralPath $Directory
        $acl.SetAccessRuleProtection($true, $false)
        foreach ($rule in @($acl.Access)) {
            $null = $acl.RemoveAccessRule($rule)
        }
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                    $allowedAdminSid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                    $sidSystem, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
        Set-Acl -LiteralPath $Directory -AclObject $acl
        Get-ChildItem -LiteralPath $Directory -Force -ErrorAction SilentlyContinue | ForEach-Object {
            try { Set-Acl -LiteralPath $_.FullName -AclObject $acl } catch { }
        }
    }
    catch {
        $details = Format-ErrorDetails -ErrorRecord $_ -Context (
            "Initialize-SecureSshDirectory failed; directory='{0}'" -f $Directory)
        Write-LoggerEvent -Level WARN -Message $details
    }
}

function Get-StatePath {
    param([Parameter(Mandatory)][string]$LogDirectory)
    Join-Path $LogDirectory 'state.json'
}

function Get-DailyLogPath {
    param(
        [Parameter(Mandatory)][string]$LogDirectory,
        [Parameter(Mandatory)][datetime]$Date
    )
    Join-Path $LogDirectory ('unlocked-time-{0:yyyy-MM-dd}.log' -f $Date)
}

function Get-SummaryPath {
    param([Parameter(Mandatory)][string]$LogDirectory)
    Join-Path $LogDirectory 'unlocked-time-summary.csv'
}

function Get-PreviousDayDatePath {
    param([Parameter(Mandatory)][string]$LogDirectory)
    Join-Path $LogDirectory 'previous-day-date.txt'
}

function Write-PreviousDayDate {
    <#
      Day rollover: overwrite LogDirectory\previous-day-date.txt with the
      ended day (yyyy-MM-dd, no BOM). Failures are logged, never thrown.
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$EndedDate
    )
    $path = Get-PreviousDayDatePath -LogDirectory $Config.LogDirectory
    try {
        [System.IO.File]::WriteAllText($path, $EndedDate + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
    }
    catch {
        Write-LoggerEvent -Level WARN -Message (
            "Failed to write previous day date '{0}' to '{1}': {2}" -f $EndedDate, $path, $_.Exception.Message)
    }
}

function Invoke-PreviousDayLogsUploadIfPending {
    <#
      Uploads every *yyyy-MM-dd* log of the day in previous-day-date.txt once.
      Done when previous-day-uploaded.txt holds the same date, so a failed
      upload is retried (1-minute cycle) across restarts and updates.
    #>
    param([Parameter(Mandatory)]$Config)

    if (-not (Get-Command Invoke-ScpDayLogsCopy -ErrorAction SilentlyContinue)) {
        return
    }
    $datePath = Get-PreviousDayDatePath -LogDirectory $Config.LogDirectory
    if (-not (Test-Path -LiteralPath $datePath)) {
        return
    }
    $prevDay = ([string](Get-Content -LiteralPath $datePath -Raw -ErrorAction SilentlyContinue)).Trim()
    if ($prevDay -notmatch '^\d{4}-\d{2}-\d{2}$') {
        return
    }
    $donePath = Join-Path $Config.LogDirectory 'previous-day-uploaded.txt'
    if (Test-Path -LiteralPath $donePath) {
        $doneDay = ([string](Get-Content -LiteralPath $donePath -Raw -ErrorAction SilentlyContinue)).Trim()
        if ($doneDay -eq $prevDay) {
            return
        }
    }
    if (Invoke-ScpDayLogsCopy -Config $Config -Date $prevDay) {
        try {
            [System.IO.File]::WriteAllText($donePath, $prevDay + "`r`n", (New-Object System.Text.UTF8Encoding($false)))
        }
        catch {
            Write-LoggerEvent -Level WARN -Message (
                "Failed to write '{0}': {1}" -f $donePath, $_.Exception.Message)
        }
    }
}

function Normalize-LockIntervals {
    <#
      Coerce LockIntervals JSON/array into @{ StartUtc; EndUtc } objects.
    #>
    param($Raw)

    $out = New-Object System.Collections.ArrayList
    if ($null -eq $Raw) {
        return @()
    }
    foreach ($item in @($Raw)) {
        if ($null -eq $item) { continue }
        $start = [string](Get-OptionalPropertyValue -InputObject $item -Name 'StartUtc')
        $end = [string](Get-OptionalPropertyValue -InputObject $item -Name 'EndUtc')
        if ([string]::IsNullOrWhiteSpace($start) -or [string]::IsNullOrWhiteSpace($end)) {
            continue
        }
        [void]$out.Add([pscustomobject]@{
                StartUtc = $start
                EndUtc   = $end
            })
    }
    return @($out)
}

function New-LoggerStateObject {
    <#
      Always materialize every NoteProperty so StrictMode never throws on
      $state.Date / LastUnlockQuotaBucket after a polluted Read-State return
      (Object[]) or older JSON missing keys.
    #>
    param(
        [string]$Date = '',
        [double]$UnlockedSecondsToday = 0,
        [bool]$LastUnlocked = $false,
        [AllowNull()]$LastTransitionUtc = $null,
        [int]$LastUnlockQuotaBucket = 0,
        [string]$InstalledCommitSha = '',
        [string]$ForcedBreakDisabledDate = '',
        [double]$ForcedBreakRemainingSeconds = 0,
        # $null = none; $true/$false = remote set-break pending config write.
        [AllowNull()]$PendingUnlockQuotaEnabled = $null,
        # ISO UTC when the current locked period began (null while unlocked).
        [AllowNull()]$CurrentLockStartUtc = $null,
        # Completed lock intervals @{ StartUtc; EndUtc } for rolling locked-time window.
        [AllowNull()]$LockIntervals = $null,
        # Remote hibernate HH:MM threshold (UnlockedSecondsToday); $null = none.
        [AllowNull()]$PendingHibernateAfterSeconds = $null,
        # True after the 5-minute pre-hibernate warning was shown for this schedule.
        [bool]$PendingHibernateWarnShown = $false,
        # ISO UTC when a break postponed by Postpone-Break.ps1 restarts (null = none).
        [AllowNull()]$ForcedBreakPostponedUntilUtc = $null,
        # yyyy-MM-dd when remote "disable-unlocking" disabled the target account.
        [string]$UnlockingDisabledDate = ''
    )

    if ([string]::IsNullOrWhiteSpace($Date)) {
        $Date = (Get-Date).ToString('yyyy-MM-dd')
    }
    if ($ForcedBreakRemainingSeconds -lt 0) {
        $ForcedBreakRemainingSeconds = 0
    }
    $pendingUq = $null
    if ($null -ne $PendingUnlockQuotaEnabled) {
        try { $pendingUq = [bool]$PendingUnlockQuotaEnabled } catch { $pendingUq = $null }
    }
    $lockStart = $null
    if ($null -ne $CurrentLockStartUtc -and -not [string]::IsNullOrWhiteSpace([string]$CurrentLockStartUtc)) {
        $lockStart = [string]$CurrentLockStartUtc
    }
    $intervals = @(Normalize-LockIntervals -Raw $LockIntervals)
    $pendingHib = $null
    if ($null -ne $PendingHibernateAfterSeconds) {
        try {
            $ph = [double]$PendingHibernateAfterSeconds
            if ($ph -ge 0) { $pendingHib = $ph }
        }
        catch { $pendingHib = $null }
    }
    $hibWarnShown = $false
    try { $hibWarnShown = [bool]$PendingHibernateWarnShown } catch { $hibWarnShown = $false }
    $postponedUntil = $null
    if ($null -ne $ForcedBreakPostponedUntilUtc -and
        -not [string]::IsNullOrWhiteSpace([string]$ForcedBreakPostponedUntilUtc)) {
        $postponedUntil = [string]$ForcedBreakPostponedUntilUtc
    }

    return [pscustomobject]@{
        Date                     = [string]$Date
        UnlockedSecondsToday     = [double]$UnlockedSecondsToday
        LastUnlocked             = [bool]$LastUnlocked
        LastTransitionUtc        = $(if ($LastTransitionUtc) { [string]$LastTransitionUtc } else { $null })
        LastUnlockQuotaBucket    = [int]$LastUnlockQuotaBucket
        InstalledCommitSha       = [string]$InstalledCommitSha
        # yyyy-MM-dd when remote "disable-break" disabled hourly forced rest for that day.
        ForcedBreakDisabledDate  = [string]$ForcedBreakDisabledDate
        # Seconds of actual locked time still required for the current min-break window.
        ForcedBreakRemainingSeconds = [double]$ForcedBreakRemainingSeconds
        # Pending set-break value until config.json is written; then cleared.
        PendingUnlockQuotaEnabled = $pendingUq
        CurrentLockStartUtc      = $lockStart
        LockIntervals            = $intervals
        PendingHibernateAfterSeconds = $pendingHib
        PendingHibernateWarnShown = [bool]$hibWarnShown
        ForcedBreakPostponedUntilUtc = $postponedUntil
        # Not auto-expired on load: an older date means the account must be re-enabled.
        UnlockingDisabledDate    = [string]$UnlockingDisabledDate
    }
}

function New-LoggerStateFrom {
    <#
      Rebuild state from an existing object, overriding selected fields.
    #>
    param(
        [Parameter(Mandatory)]$State,
        [hashtable]$Set = $null
    )

    $p = @{
        Date                        = $State.Date
        UnlockedSecondsToday        = $State.UnlockedSecondsToday
        LastUnlocked                = $State.LastUnlocked
        LastTransitionUtc           = $State.LastTransitionUtc
        LastUnlockQuotaBucket       = $State.LastUnlockQuotaBucket
        InstalledCommitSha          = $State.InstalledCommitSha
        ForcedBreakDisabledDate     = $State.ForcedBreakDisabledDate
        ForcedBreakRemainingSeconds = $State.ForcedBreakRemainingSeconds
        PendingUnlockQuotaEnabled    = $State.PendingUnlockQuotaEnabled
        CurrentLockStartUtc          = $State.CurrentLockStartUtc
        LockIntervals                = $State.LockIntervals
        PendingHibernateAfterSeconds = $State.PendingHibernateAfterSeconds
        PendingHibernateWarnShown    = $State.PendingHibernateWarnShown
        ForcedBreakPostponedUntilUtc = $State.ForcedBreakPostponedUntilUtc
        UnlockingDisabledDate        = $State.UnlockingDisabledDate
    }
    if ($null -ne $Set) {
        foreach ($k in $Set.Keys) {
            $p[$k] = $Set[$k]
        }
    }
    return (New-LoggerStateObject @p)
}

function ConvertTo-LoggerStateObject {
    <#
      Rebuild a full state object from any partial/polluted input (e.g. Object[]
      from a historical Write-Output log line + state hashtable).
    #>
    param(
        $State,
        [int]$UnlockQuotaMinutes = 60
    )

    if ($UnlockQuotaMinutes -lt 1) {
        $UnlockQuotaMinutes = 60
    }
    $quotaSeconds = [double]($UnlockQuotaMinutes * 60)

    # If Read-State was polluted into Object[], prefer the last object that
    # looks like state (has UnlockedSecondsToday or Date).
    if ($State -is [System.Array]) {
        $picked = $null
        foreach ($item in $State) {
            if ($null -eq $item) { continue }
            if ($null -ne $item.PSObject -and (
                    $null -ne $item.PSObject.Properties['Date'] -or
                    $null -ne $item.PSObject.Properties['UnlockedSecondsToday'])) {
                $picked = $item
            }
        }
        $State = $picked
    }

    $date = [string](Get-OptionalPropertyValue -InputObject $State -Name 'Date')
    $secondsRaw = Get-OptionalPropertyValue -InputObject $State -Name 'UnlockedSecondsToday'
    $seconds = 0.0
    if ($null -ne $secondsRaw) {
        try { $seconds = [double]$secondsRaw } catch { $seconds = 0.0 }
    }
    $lastUnlockedVal = Get-OptionalPropertyValue -InputObject $State -Name 'LastUnlocked'
    $lastUnlocked = $false
    if ($null -ne $lastUnlockedVal) {
        try { $lastUnlocked = [bool]$lastUnlockedVal } catch { $lastUnlocked = $false }
    }
    $lastTransition = Get-OptionalPropertyValue -InputObject $State -Name 'LastTransitionUtc'
    $bucketRaw = Get-OptionalPropertyValue -InputObject $State -Name 'LastUnlockQuotaBucket'
    if ($null -ne $bucketRaw) {
        try { $bucket = [int]$bucketRaw } catch {
            $bucket = [int][Math]::Floor($seconds / $quotaSeconds)
        }
    }
    else {
        # Do not retroactively fire quotas for time already accumulated.
        $bucket = [int][Math]::Floor($seconds / $quotaSeconds)
    }

    $commitSha = [string](Get-OptionalPropertyValue -InputObject $State -Name 'InstalledCommitSha')
    $disabledDate = [string](Get-OptionalPropertyValue -InputObject $State -Name 'ForcedBreakDisabledDate')
    # Auto-expire disable-break on a new calendar day (state.Date already rolled).
    # Keep it when it is dated today even if state.Date is still an older day.
    if (-not [string]::IsNullOrWhiteSpace($disabledDate) -and
        -not [string]::IsNullOrWhiteSpace($date) -and
        $disabledDate -ne $date -and
        $disabledDate -ne (Get-Date).ToString('yyyy-MM-dd')) {
        $disabledDate = ''
    }
    $breakRemain = 0.0
    $breakRemainRaw = Get-OptionalPropertyValue -InputObject $State -Name 'ForcedBreakRemainingSeconds'
    if ($null -ne $breakRemainRaw) {
        try { $breakRemain = [double]$breakRemainRaw } catch { $breakRemain = 0.0 }
    }
    elseif ($null -ne (Get-OptionalPropertyValue -InputObject $State -Name 'ForcedBreakUntilUtc')) {
        # Migrate older wall-clock deadline → remaining locked seconds (best effort).
        $legacyUntil = [string](Get-OptionalPropertyValue -InputObject $State -Name 'ForcedBreakUntilUtc')
        if (-not [string]::IsNullOrWhiteSpace($legacyUntil)) {
            try {
                $untilUtc = [datetime]::Parse($legacyUntil, $null,
                    [System.Globalization.DateTimeStyles]::RoundtripKind)
                $breakRemain = [Math]::Max(0.0, ($untilUtc - [datetime]::UtcNow).TotalSeconds)
            }
            catch { $breakRemain = 0.0 }
        }
    }
    if ($breakRemain -lt 0) { $breakRemain = 0.0 }

    $pendingUq = $null
    $pendingUqRaw = Get-OptionalPropertyValue -InputObject $State -Name 'PendingUnlockQuotaEnabled'
    if ($null -ne $pendingUqRaw) {
        if ($pendingUqRaw -is [bool]) {
            $pendingUq = [bool]$pendingUqRaw
        }
        else {
            $s = ([string]$pendingUqRaw).Trim().ToLowerInvariant()
            if ($s -in @('true', 't', '1')) { $pendingUq = $true }
            elseif ($s -in @('false', 'f', '0')) { $pendingUq = $false }
        }
    }

    $lockStartRaw = Get-OptionalPropertyValue -InputObject $State -Name 'CurrentLockStartUtc'
    $lockStart = $null
    if ($lastUnlocked) {
        # Unlocked: never keep a stale open-lock start (would inflate locked-window sums).
        $lockStart = $null
    }
    else {
        if ($null -ne $lockStartRaw -and -not [string]::IsNullOrWhiteSpace([string]$lockStartRaw)) {
            $lockStart = [string]$lockStartRaw
        }
        # If currently locked but CurrentLockStartUtc missing, seed from LastTransitionUtc.
        if ([string]::IsNullOrWhiteSpace($lockStart) -and
            -not [string]::IsNullOrWhiteSpace([string]$lastTransition)) {
            $lockStart = [string]$lastTransition
        }
    }
    $lockIntervals = Normalize-LockIntervals `
        -Raw (Get-OptionalPropertyValue -InputObject $State -Name 'LockIntervals')

    $pendingHib = $null
    $pendingHibRaw = Get-OptionalPropertyValue -InputObject $State -Name 'PendingHibernateAfterSeconds'
    if ($null -ne $pendingHibRaw -and -not [string]::IsNullOrWhiteSpace([string]$pendingHibRaw)) {
        try {
            $ph = [double]$pendingHibRaw
            if ($ph -ge 0) { $pendingHib = $ph }
        }
        catch { $pendingHib = $null }
    }
    $hibWarnShown = $false
    $hibWarnRaw = Get-OptionalPropertyValue -InputObject $State -Name 'PendingHibernateWarnShown'
    if ($null -ne $hibWarnRaw) {
        try { $hibWarnShown = [bool]$hibWarnRaw } catch { $hibWarnShown = $false }
    }
    $postponedUntil = Get-OptionalPropertyValue -InputObject $State -Name 'ForcedBreakPostponedUntilUtc'
    $unlockingDisabledDate = [string](Get-OptionalPropertyValue -InputObject $State -Name 'UnlockingDisabledDate')

    return (New-LoggerStateObject `
            -Date $date `
            -UnlockedSecondsToday $seconds `
            -LastUnlocked $lastUnlocked `
            -LastTransitionUtc $lastTransition `
            -LastUnlockQuotaBucket $bucket `
            -InstalledCommitSha $commitSha `
            -ForcedBreakDisabledDate $disabledDate `
            -ForcedBreakRemainingSeconds $breakRemain `
            -PendingUnlockQuotaEnabled $pendingUq `
            -CurrentLockStartUtc $lockStart `
            -LockIntervals $lockIntervals `
            -PendingHibernateAfterSeconds $pendingHib `
            -PendingHibernateWarnShown $hibWarnShown `
            -ForcedBreakPostponedUntilUtc $postponedUntil `
            -UnlockingDisabledDate $unlockingDisabledDate)
}

function Get-LockedSecondsInWindow {
    <#
      Sum locked (inactive) wall time overlapping [NowUtc - WindowSeconds, NowUtc].
    #>
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][datetime]$NowUtc,
        [double]$WindowSeconds = 3600
    )

    if ($WindowSeconds -lt 1) { $WindowSeconds = 3600 }
    $windowStart = $NowUtc.AddSeconds(-$WindowSeconds)
    $total = 0.0

    foreach ($iv in @(Normalize-LockIntervals -Raw $State.LockIntervals)) {
        try {
            $s = [datetime]::Parse([string]$iv.StartUtc, $null,
                [System.Globalization.DateTimeStyles]::RoundtripKind)
            $e = [datetime]::Parse([string]$iv.EndUtc, $null,
                [System.Globalization.DateTimeStyles]::RoundtripKind)
        }
        catch { continue }
        if ($e -le $windowStart -or $s -ge $NowUtc) { continue }
        if ($s -lt $windowStart) { $s = $windowStart }
        if ($e -gt $NowUtc) { $e = $NowUtc }
        if ($e -gt $s) {
            $total += ($e - $s).TotalSeconds
        }
    }

    $isUnlocked = $true
    try { $isUnlocked = [bool]$State.LastUnlocked } catch { $isUnlocked = $true }
    $curStartRaw = $null
    try { $curStartRaw = $State.CurrentLockStartUtc } catch { $curStartRaw = $null }
    # Only count an open lock interval while currently locked.
    if (-not $isUnlocked -and
        $null -ne $curStartRaw -and
        -not [string]::IsNullOrWhiteSpace([string]$curStartRaw)) {
        try {
            $s = [datetime]::Parse([string]$curStartRaw, $null,
                [System.Globalization.DateTimeStyles]::RoundtripKind)
            if ($s -lt $windowStart) { $s = $windowStart }
            if ($NowUtc -gt $s) {
                $total += ($NowUtc - $s).TotalSeconds
            }
        }
        catch { }
    }

    if ($total -lt 0) { $total = 0.0 }
    return [double]$total
}

function Update-StateLockTracking {
    <#
      On lock/unlock transition: open or close CurrentLockStartUtc and append
      LockIntervals. Prunes intervals that ended before NowUtc - RetainSeconds
      (default 2h; callers should pass at least UnlockQuotaMinutes).
    #>
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][bool]$Unlocked,
        [Parameter(Mandatory)][datetime]$NowUtc,
        [double]$RetainSeconds = 7200
    )

    if ($RetainSeconds -lt 7200) { $RetainSeconds = 7200 }

    $intervals = New-Object System.Collections.ArrayList
    foreach ($iv in @(Normalize-LockIntervals -Raw $State.LockIntervals)) {
        [void]$intervals.Add($iv)
    }

    $prevUnlocked = $true
    try { $prevUnlocked = [bool]$State.LastUnlocked } catch { $prevUnlocked = $true }

    if ($prevUnlocked -and -not $Unlocked) {
        # Became locked.
        return (New-LoggerStateFrom -State $State -Set @{
                CurrentLockStartUtc = $NowUtc.ToString('o')
                LockIntervals       = @($intervals)
            })
    }

    if ((-not $prevUnlocked) -and $Unlocked) {
        # Became unlocked: close open lock interval.
        $startRaw = $null
        try { $startRaw = $State.CurrentLockStartUtc } catch { $startRaw = $null }
        if ([string]::IsNullOrWhiteSpace([string]$startRaw)) {
            try { $startRaw = $State.LastTransitionUtc } catch { $startRaw = $null }
        }
        if (-not [string]::IsNullOrWhiteSpace([string]$startRaw)) {
            [void]$intervals.Add([pscustomobject]@{
                    StartUtc = [string]$startRaw
                    EndUtc   = $NowUtc.ToString('o')
                })
        }
    }

    # Prune intervals that ended before the retain window.
    $pruneBefore = $NowUtc.AddSeconds(-$RetainSeconds)
    $kept = New-Object System.Collections.ArrayList
    foreach ($iv in @($intervals)) {
        try {
            $e = [datetime]::Parse([string]$iv.EndUtc, $null,
                [System.Globalization.DateTimeStyles]::RoundtripKind)
            if ($e -ge $pruneBefore) {
                [void]$kept.Add($iv)
            }
        }
        catch {
            [void]$kept.Add($iv)
        }
    }

    $curStart = $null
    if (-not $Unlocked) {
        try { $curStart = $State.CurrentLockStartUtc } catch { $curStart = $null }
        if ([string]::IsNullOrWhiteSpace([string]$curStart)) {
            $curStart = $NowUtc.ToString('o')
        }
    }

    return (New-LoggerStateFrom -State $State -Set @{
            CurrentLockStartUtc = $curStart
            LockIntervals       = @($kept)
        })
}

function ConvertFrom-DurationText {
    <#
      Parses HH:MM:SS (hours may exceed 24) into whole seconds. Returns $null if invalid.
    #>
    param([AllowNull()][string]$Text)

    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $null
    }
    if ($Text -match '^(?<h>\d+):(?<m>[0-5]?\d):(?<s>[0-5]?\d)$') {
        try {
            return [double](
                ([int]$Matches['h'] * 3600) +
                ([int]$Matches['m'] * 60) +
                [int]$Matches['s'])
        }
        catch {
            return $null
        }
    }
    return $null
}

function Get-UnlockedSecondsFromDailyLog {
    <#
      Reads the newest non-zero cumulative_today=HH:MM:SS from a day log
      (tail scan). Skips 00:00:00 so a post-corrupt reset line does not
      hide earlier recovered time.
    #>
    param([Parameter(Mandatory)][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) {
        return $null
    }

    try {
        $lines = @(Get-Content -LiteralPath $Path -Tail 200 -ErrorAction Stop)
    }
    catch {
        return $null
    }

    for ($i = $lines.Count - 1; $i -ge 0; $i--) {
        $line = [string]$lines[$i]
        if ($line -match 'cumulative_today=(?<dur>\d+:\d{2}:\d{2})') {
            $seconds = ConvertFrom-DurationText -Text $Matches['dur']
            if ($null -ne $seconds -and [double]$seconds -gt 0) {
                return $seconds
            }
        }
    }
    return $null
}

function Read-State {
    param(
        [Parameter(Mandatory)][string]$Path,
        [int]$UnlockQuotaMinutes = 60
    )

    if ($UnlockQuotaMinutes -lt 1) {
        $UnlockQuotaMinutes = 60
    }

    if (-not (Test-Path -LiteralPath $Path)) {
        return (New-LoggerStateObject)
    }

    try {
        $raw = Get-Content -LiteralPath $Path -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) {
            throw (New-Object System.Exception('state.json is empty'))
        }
        $json = $raw | ConvertFrom-Json
        return (ConvertTo-LoggerStateObject -State $json `
                -UnlockQuotaMinutes $UnlockQuotaMinutes)
    }
    catch {
        $details = Format-ErrorDetails -ErrorRecord $_ -Context ("Read-State failed for '{0}'" -f $Path)
        # Quarantine corrupt file so the next write does not fight a bad inode.
        try {
            $stamp = [datetime]::UtcNow.ToString('yyyyMMddTHHmmss')
            Move-Item -LiteralPath $Path -Destination ("{0}.corrupt-{1}" -f $Path, $stamp) -Force `
                -ErrorAction SilentlyContinue
        }
        catch { }

        $fresh = New-LoggerStateObject
        $logDir = Split-Path -Parent $Path
        $dailyPath = Join-Path $logDir ('unlocked-time-{0:yyyy-MM-dd}.log' -f (Get-Date))
        $recovered = Get-UnlockedSecondsFromDailyLog -Path $dailyPath
        if ($null -ne $recovered -and [double]$recovered -gt 0) {
            $quotaSeconds = [double]($UnlockQuotaMinutes * 60)
            $fresh.UnlockedSecondsToday = [double]$recovered
            $fresh.LastUnlockQuotaBucket = [int][Math]::Floor([double]$recovered / $quotaSeconds)
            $null = Write-LoggerEvent -Level WARN -Message (
                ("Corrupt state file; recovered UnlockedSecondsToday={0} ({1}) from '{2}'.`r`n{3}" -f `
                    $recovered, (Format-Duration -Seconds $recovered), $dailyPath, $details))
            return $fresh
        }

        $null = Write-LoggerEvent -Level WARN -Message ("Corrupt state file; starting fresh.`r`n{0}" -f $details)
        return $fresh
    }
}

function Publish-UnlockQuotaWarningForUserLaunch {
    <#
      Program Files\LoginTimeLogger denies the target user (no read/execute).
      CreateProcessAsUser runs the UI as that user, so stage a readable copy.
      Prefer Public (world-readable), then target LocalAppData, then
      ProgramData\LoginTimeLogger\ui. Exit 0xFFFD0000 in ~200ms is the usual
      symptom when -File points at a path the interactive user cannot read.
      -DestFileName selects the staged leaf (quota UI or hibernate warning).
    #>
    param(
        [Parameter(Mandatory)][string]$SourceScriptPath,
        [Parameter(Mandatory)]$Config,
        [string]$DestFileName = 'Show-UnlockQuotaWarning.ps1'
    )

    if ([string]::IsNullOrWhiteSpace($DestFileName)) {
        $DestFileName = 'Show-UnlockQuotaWarning.ps1'
    }

    if (-not (Test-Path -LiteralPath $SourceScriptPath)) {
        return ''
    }

    $sidSystem = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-18')
    $sidUsers = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
    $sidAuthenticated = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-11')
    $adminSid = $null
    $targetSid = $null
    try {
        $adminSid = Resolve-WindowsAccountSid -UserName ([string]$Config.AdminUsername) `
            -ProfilePath ([string]$Config.AdministratorProfile)
    }
    catch { }
    try {
        $targetSid = Resolve-WindowsAccountSid -UserName ([string]$Config.TargetUsername) `
            -ProfilePath ([string]$Config.AdministratorProfile)
    }
    catch { }

    $candidateDirs = New-Object System.Collections.Generic.List[string]
    # Public first: no per-user profile dependency; readable by interactive users.
    if (-not [string]::IsNullOrWhiteSpace($env:PUBLIC)) {
        $candidateDirs.Add((Join-Path $env:PUBLIC 'LoginTimeLoggerUI'))
    }
    $candidateDirs.Add('C:\Users\Public\LoginTimeLoggerUI')
    if ($targetSid -and (Get-Command Get-ProfilePathForSid -ErrorAction SilentlyContinue)) {
        try {
            $profilePath = Get-ProfilePathForSid -Sid $targetSid
            if (-not [string]::IsNullOrWhiteSpace($profilePath)) {
                $candidateDirs.Add((Join-Path $profilePath 'AppData\Local\LoginTimeLoggerUI'))
            }
        }
        catch { }
    }
    $candidateDirs.Add((Join-Path $env:ProgramData 'LoginTimeLogger\ui'))

    $seenDirs = @{}
    foreach ($uiDir in @($candidateDirs)) {
        if ([string]::IsNullOrWhiteSpace($uiDir)) { continue }
        try {
            $uiDirFull = [System.IO.Path]::GetFullPath($uiDir)
        }
        catch {
            $uiDirFull = $uiDir
        }
        $dirKey = $uiDirFull.ToLowerInvariant()
        if ($seenDirs.ContainsKey($dirKey)) { continue }
        $seenDirs[$dirKey] = $true

        $dest = Join-Path $uiDirFull $DestFileName
        try {
            if (-not (Test-Path -LiteralPath $uiDirFull)) {
                New-Item -ItemType Directory -Path $uiDirFull -Force | Out-Null
            }
            Copy-Item -LiteralPath $SourceScriptPath -Destination $dest -Force
        }
        catch {
            Write-DebugLog -Source 'UnlockWarn' -Message (
                "stage UI copy failed for '{0}': {1}" -f $uiDirFull, $_.Exception.Message)
            continue
        }

        # ACL is best-effort. Public/LocalAppData copies are usually already
        # readable; do not discard a good copy when Set-Acl fails.
        try {
            $acl = Get-Acl -LiteralPath $uiDirFull
            $acl.SetAccessRuleProtection($true, $false)
            foreach ($rule in @($acl.Access)) {
                $null = $acl.RemoveAccessRule($rule)
            }
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                        $sidSystem, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                        $sidUsers, 'ReadAndExecute', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
            $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                        $sidAuthenticated, 'ReadAndExecute', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
            if ($adminSid) {
                $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                            $adminSid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
            }
            if ($targetSid) {
                $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                            $targetSid, 'FullControl', 'ContainerInherit,ObjectInherit', 'None', 'Allow')))
            }
            Set-Acl -LiteralPath $uiDirFull -AclObject $acl

            $fileAcl = Get-Acl -LiteralPath $dest
            $fileAcl.SetAccessRuleProtection($true, $false)
            foreach ($rule in @($fileAcl.Access)) {
                $null = $fileAcl.RemoveAccessRule($rule)
            }
            $fileAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                        $sidSystem, 'FullControl', 'None', 'None', 'Allow')))
            $fileAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                        $sidUsers, 'ReadAndExecute', 'None', 'None', 'Allow')))
            $fileAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                        $sidAuthenticated, 'ReadAndExecute', 'None', 'None', 'Allow')))
            if ($adminSid) {
                $fileAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                            $adminSid, 'FullControl', 'None', 'None', 'Allow')))
            }
            if ($targetSid) {
                $fileAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                            $targetSid, 'ReadAndExecute', 'None', 'None', 'Allow')))
            }
            Set-Acl -LiteralPath $dest -AclObject $fileAcl
        }
        catch {
            Write-DebugLog -Source 'UnlockWarn' -Message (
                "stage UI ACL best-effort failed for '{0}': {1}" -f $uiDirFull, $_.Exception.Message)
        }

        if (Test-Path -LiteralPath $dest) {
            Write-DebugLog -Source 'UnlockWarn' -Message ("staged UI script -> {0}" -f $dest)
            return $dest
        }
    }
    return ''
}

function Get-UnlockQuotaWarningEncodedLaunchArgs {
    <#
      Embed Show-UnlockQuotaWarning.ps1 as -EncodedCommand so CreateProcessAsUser
      does not need the target user to read Program Files (0xFFFD0000 on -File).
      SYSTEM reads the source; the interactive session only needs powershell.exe.
    #>
    param(
        [Parameter(Mandatory)][string]$SourceScriptPath,
        [Parameter(Mandatory)][int]$Minutes,
        [Parameter(Mandatory)][int]$CountdownSeconds,
        [switch]$BreakMessage,
        [double]$UnlockedSeconds = -1,
        [int]$MinBreakMinutes = 5,
        [string]$DebugLogPath = ''
    )

    if (-not (Test-Path -LiteralPath $SourceScriptPath)) {
        throw ("Encoded launch source missing: {0}" -f $SourceScriptPath)
    }

    $raw = [System.IO.File]::ReadAllText($SourceScriptPath)
    $raw = [regex]::Replace($raw, '(?m)^\s*#Requires[^\r\n]*\r?\n?', '')
    $raw = [regex]::Replace($raw, '(?s)^\s*<#.*?#>\s*', '')
    $raw = [regex]::Replace($raw, '(?s)^\s*\[CmdletBinding\(\)\]\s*param\s*\(.*?\)\s*', '')

    $dbgEsc = ([string]$DebugLogPath) -replace "'", "''"
    $bmLit = if ($BreakMessage) { '$true' } else { '$false' }
    if ($MinBreakMinutes -lt 1) { $MinBreakMinutes = 5 }
    $prelude = @(
        'Set-StrictMode -Version Latest'
        '$ErrorActionPreference = ''Stop'''
        ('$Minutes = {0}' -f [int]$Minutes)
        ('$CountdownSeconds = {0}' -f [int]$CountdownSeconds)
        ('$BreakMessage = [bool]({0})' -f $bmLit)
        ('$UnlockedSeconds = [double]{0}' -f ([double]$UnlockedSeconds))
        ('$MinBreakMinutes = {0}' -f [int]$MinBreakMinutes)
        ("`$DebugLogPath = '{0}'" -f $dbgEsc)
    ) -join [Environment]::NewLine

    $full = $prelude + [Environment]::NewLine + $raw
    $b64 = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($full))
    return ('-NoProfile -NoLogo -STA -ExecutionPolicy Bypass -EncodedCommand {0}' -f $b64)
}

function Invoke-UnlockQuotaWarningAndLock {
    <#
      Shows a blocking countdown on the target user's desktop, then LockWorkStation
      inside that session via CreateProcessAsUser (SessionQuery.LaunchInUserSession).
      Waits for the child to exit successfully before the caller advances the quota bucket.
      -BreakMessage / -UnlockedSeconds / -CountdownSeconds support the remote "break"
      command (fixed Polish message, 5s countdown, show cumulative HH:MM:SS).
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$WarningScriptPath,
        [Parameter(Mandatory)][int]$ElapsedMinutes,
        [int]$CountdownSeconds = 0,
        [switch]$BreakMessage,
        [double]$UnlockedSeconds = -1
    )

    $tag = if ($BreakMessage) { 'break' } else { 'unlock-quota' }
    Write-DebugLog -Source 'UnlockWarn' -Message (
        "begin tag={0}; target={1}; script={2}; exists={3}; minutes={4}; countdown={5}; unlockedSeconds={6}; debugLog={7}" -f `
            $tag, $Config.TargetUsername, $WarningScriptPath,
        (Test-Path -LiteralPath $WarningScriptPath), $ElapsedMinutes, $CountdownSeconds,
        $UnlockedSeconds, $script:DebugLogPath)

    if (-not (Test-Path -LiteralPath $WarningScriptPath)) {
        Write-LoggerEvent -Level WARN -Message ("Unlock-quota warning script missing: {0}" -f $WarningScriptPath)
        Write-DebugLog -Source 'UnlockWarn' -Message ("ABORT: warning script missing: {0}" -f $WarningScriptPath)
        return $false
    }

    # Target cannot read Program Files\LoginTimeLogger (Deny ACE); stage a readable copy.
    # Never launch the Program Files path in the user session (exit 0xFFFD0000).
    $launchScript = Publish-UnlockQuotaWarningForUserLaunch `
        -SourceScriptPath $WarningScriptPath `
        -Config $Config
    if ([string]::IsNullOrWhiteSpace($launchScript) -or -not (Test-Path -LiteralPath $launchScript)) {
        Write-LoggerEvent -Level WARN -Message (
            "Unlock-quota: could not stage user-readable UI script from '{0}'." -f $WarningScriptPath)
        Write-DebugLog -Source 'UnlockWarn' -Message 'ABORT: staged UI script missing'
        return $false
    }
    $pfRoot = [string]$env:ProgramFiles
    if (-not [string]::IsNullOrWhiteSpace($pfRoot) -and
        $launchScript.StartsWith($pfRoot, [System.StringComparison]::OrdinalIgnoreCase)) {
        Write-LoggerEvent -Level WARN -Message (
            "Unlock-quota: refusing to launch Program Files UI path as target user: {0}" -f $launchScript)
        Write-DebugLog -Source 'UnlockWarn' -Message (
            "ABORT: launch path still under Program Files: {0}" -f $launchScript)
        return $false
    }
    Write-DebugLog -Source 'UnlockWarn' -Message ("staged UI script for user launch: {0}" -f $launchScript)

    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $psExe)) {
        Write-LoggerEvent -Level WARN -Message ("Unlock-quota: powershell.exe not found at {0}" -f $psExe)
        Write-DebugLog -Source 'UnlockWarn' -Message ("ABORT: powershell.exe missing: {0}" -f $psExe)
        return $false
    }

    if ($ElapsedMinutes -lt 1 -and $UnlockedSeconds -lt 0) {
        $ElapsedMinutes = [int]$Config.UnlockQuotaMinutes
    }
    $seconds = [int]$CountdownSeconds
    if ($seconds -lt 1) {
        $seconds = [int]$Config.UnlockQuotaWarnSeconds
    }
    if ($seconds -lt 1) { $seconds = 3 }
    $minBreakMinutes = 5
    try {
        if ($null -ne $Config.UnlockQuotaMinBreakMinutes -and
            [int]$Config.UnlockQuotaMinBreakMinutes -gt 0) {
            $minBreakMinutes = [int]$Config.UnlockQuotaMinBreakMinutes
        }
    }
    catch { $minBreakMinutes = 5 }

    # UI debug log must be writable by the target user (LogDirectory is denied).
    # Prefer same directory as the staged script (user LocalAppData or ProgramData\ui).
    $uiDebugLog = Join-Path (Split-Path -Parent $launchScript) 'debug-ui.log'
    try {
        if (-not (Test-Path -LiteralPath $uiDebugLog)) {
            Set-Content -LiteralPath $uiDebugLog -Value '' -Encoding UTF8
        }
        $dbgAcl = Get-Acl -LiteralPath $uiDebugLog
        $sidUsersDbg = New-Object System.Security.Principal.SecurityIdentifier('S-1-5-32-545')
        $dbgAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                    $sidUsersDbg, 'Modify', 'None', 'None', 'Allow')))
        $dbgTargetSid = $null
        try {
            $dbgTargetSid = Resolve-WindowsAccountSid -UserName ([string]$Config.TargetUsername) `
                -ProfilePath ([string]$Config.AdministratorProfile)
        }
        catch { }
        if ($dbgTargetSid) {
            $dbgAcl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule(
                        $dbgTargetSid, 'Modify', 'None', 'None', 'Allow')))
        }
        Set-Acl -LiteralPath $uiDebugLog -AclObject $dbgAcl
    }
    catch {
        Write-DebugLog -Source 'UnlockWarn' -Message (
            "ui debug log ACL best-effort failed: {0}" -f $_.Exception.Message)
    }

    # Always show the interactive desktop UI: no -WindowStyle Hidden, and
    # LaunchInUserSession(showWindow=true) so CREATE_NO_WINDOW is not set.
    $arguments = '-NoProfile -NoLogo -STA -ExecutionPolicy Bypass -File "{0}" -Minutes {1} -CountdownSeconds {2} -MinBreakMinutes {3}' -f `
        $launchScript, $ElapsedMinutes, $seconds, $minBreakMinutes
    if ($BreakMessage) {
        $arguments += ' -BreakMessage'
    }
    if ($UnlockedSeconds -ge 0) {
        $arguments += (' -UnlockedSeconds {0}' -f ([int][Math]::Floor($UnlockedSeconds)))
    }
    $arguments += (' -DebugLogPath "{0}"' -f $uiDebugLog)

    # Wait for countdown + LockWorkStation + script teardown, with grace.
    $waitMs = ($seconds * 1000) + 30000
    $sessionUnlocked = $null
    try { $sessionUnlocked = [SessionQuery]::IsUserUnlocked($Config.TargetUsername) } catch { $sessionUnlocked = "err:$($_.Exception.Message)" }
    Write-DebugLog -Source 'UnlockWarn' -Message (
        "launch psExe={0}; showWindow=True; waitMs={1}; sessionUnlocked={2}; args={3}" -f `
            $psExe, $waitMs, $sessionUnlocked, $arguments)

    $launchError = ''
    $ok = [SessionQuery]::LaunchInUserSession(
        $Config.TargetUsername, $psExe, $arguments, [ref]$launchError, $true, $waitMs)
    Write-DebugLog -Source 'UnlockWarn' -Message (
        "LaunchInUserSession ok={0}; error={1}; LastError={2}; uiDebug={3}" -f `
            $ok, $launchError, $(try { [SessionQuery]::LastError } catch { '(n/a)' }), $uiDebugLog)

    # 0xFFFD0000 = -File not readable in the user session. Retry with the script
    # body embedded as -EncodedCommand (SYSTEM reads Program Files; user does not).
    $fileAclFail = (-not $ok) -and (
        ([string]$launchError -match '(?i)0xFFFD0000|FFFD0000') -or
        ([string]$launchError -match '4294770688') -or
        ([string]$launchError -match '(?i)not readable in the user session')
    )
    if ($fileAclFail) {
        Write-DebugLog -Source 'UnlockWarn' -Message (
            'retrying with -EncodedCommand (bypass user -File ACL)')
        try {
            $encArgs = Get-UnlockQuotaWarningEncodedLaunchArgs `
                -SourceScriptPath $WarningScriptPath `
                -Minutes $ElapsedMinutes `
                -CountdownSeconds $seconds `
                -BreakMessage:$BreakMessage `
                -UnlockedSeconds $UnlockedSeconds `
                -MinBreakMinutes $minBreakMinutes `
                -DebugLogPath $uiDebugLog
            $launchError2 = ''
            $ok = [SessionQuery]::LaunchInUserSession(
                $Config.TargetUsername, $psExe, $encArgs, [ref]$launchError2, $true, $waitMs)
            $launchError = $launchError2
            Write-DebugLog -Source 'UnlockWarn' -Message (
                "EncodedCommand LaunchInUserSession ok={0}; error={1}" -f $ok, $launchError)
        }
        catch {
            Write-DebugLog -Source 'UnlockWarn' -Message (
                "EncodedCommand fallback failed: {0}" -f $_.Exception.Message)
        }
    }

    if (-not $ok) {
        # Pull child UI traces into the monitor debug.log (child may have exited
        # before writing, or only wrote under the staged dir).
        try {
            if (-not [string]::IsNullOrWhiteSpace($uiDebugLog) -and (Test-Path -LiteralPath $uiDebugLog)) {
                $uiTail = Get-Content -LiteralPath $uiDebugLog -Tail 40 -ErrorAction SilentlyContinue
                if ($uiTail -and @($uiTail).Count -gt 0) {
                    Write-DebugLog -Source 'UnlockWarn' -Message (
                        "uiDebug tail ({0}):" -f $uiDebugLog)
                    foreach ($ul in @($uiTail)) {
                        Write-DebugLog -Source 'UnlockWarn' -Message ("  {0}" -f $ul)
                    }
                }
                else {
                    Write-DebugLog -Source 'UnlockWarn' -Message (
                        "uiDebug empty (script likely never started; check ACL on {0})" -f $launchScript)
                }
            }
        }
        catch { }
        Write-LoggerEvent -Level WARN -Message ("Unlock-quota launch failed: {0}" -f $launchError)
        return $false
    }

    # Child exit 0 means ShowDialog completed and LockWorkStation reported success
    # inside the user session. Confirm with a short probe; if the probe lags
    # (stale lock-signal / WTS), still treat exit 0 as success so the quota
    # bucket advances. Returning false here used to re-show the dialog every
    # UnlockQuotaRetryAfterUtc (60s) — looking like "every 1 minute".
    $stillUnlocked = $true
    for ($i = 0; $i -lt 20; $i++) {
        Start-Sleep -Milliseconds 500
        try {
            if (-not [SessionQuery]::IsUserUnlocked($Config.TargetUsername)) {
                $stillUnlocked = $false
                break
            }
        }
        catch {
            # Probe failed; keep trying briefly.
        }
    }
    Write-DebugLog -Source 'UnlockWarn' -Message (
        "post-launch stillUnlocked={0} (probe after child exit 0)" -f $stillUnlocked)
    if ($stillUnlocked) {
        Write-LoggerEvent -Level WARN -Message (
            ("{0}: child exited 0 but session still reports unlocked for {1}; " +
                "treating dialog+LockWorkStation as success (probe lag).") -f `
                $(if ($BreakMessage) { 'Remote break' } else { 'Unlock-quota' }),
            $Config.TargetUsername)
        Write-DebugLog -Source 'UnlockWarn' -Message (
            "SUCCESS tag={0}; trusting child exit 0 despite probe" -f $tag)
        return $true
    }

    if ($BreakMessage) {
        Write-LoggerEvent ("Remote break: showed {0}s warning; session locked." -f $seconds)
    }
    else {
        Write-LoggerEvent ("Unlock-quota: showed {0}s warning for {1} unlocked minutes; session locked." -f `
                $seconds, $ElapsedMinutes)
    }
    Write-DebugLog -Source 'UnlockWarn' -Message ("SUCCESS tag={0}; session locked" -f $tag)
    return $true
}

function Test-ForcedBreakDisabledToday {
    <#
      True when remote "disable-break" disabled hourly forced rest for state.Date.
    #>
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][string]$Today
    )

    $disabled = ''
    try {
        $disabled = [string](Get-OptionalPropertyValue -InputObject $State -Name 'ForcedBreakDisabledDate')
    }
    catch { $disabled = '' }
    return (-not [string]::IsNullOrWhiteSpace($disabled) -and $disabled -eq $Today)
}

function Get-ForcedBreakRemainingSeconds {
    param([Parameter(Mandatory)]$State)

    $raw = Get-OptionalPropertyValue -InputObject $State -Name 'ForcedBreakRemainingSeconds'
    if ($null -eq $raw) {
        return 0.0
    }
    try {
        $v = [double]$raw
        if ($v -lt 0) { return 0.0 }
        return $v
    }
    catch {
        return 0.0
    }
}

function Save-DisableForcedBreakToStateFile {
    <#
      Persist remote "disable-break" into state.json immediately (before update/
      restart can wipe in-memory PendingDisableForcedBreak). Sets
      ForcedBreakDisabledDate=today and clears ForcedBreakRemainingSeconds.
      Cleared automatically on the next calendar day (ConvertTo / day rollover).
      Returns $true when state.json was written.
    #>
    param([Parameter(Mandatory)]$Config)

    $logDir = ''
    try { $logDir = [string]$Config.LogDirectory } catch { $logDir = '' }
    if ([string]::IsNullOrWhiteSpace($logDir)) {
        throw 'LogDirectory missing; cannot persist disable-break to state.json.'
    }

    $today = (Get-Date).ToString('yyyy-MM-dd')
    $statePath = Get-StatePath -LogDirectory $logDir
    $quotaMinutes = 60
    try {
        if ($null -ne $Config.UnlockQuotaMinutes -and [int]$Config.UnlockQuotaMinutes -ge 1) {
            $quotaMinutes = [int]$Config.UnlockQuotaMinutes
        }
    }
    catch { $quotaMinutes = 60 }

    $state = New-LoggerStateObject
    if (Get-Command Read-State -ErrorAction SilentlyContinue) {
        $state = ConvertTo-LoggerStateObject `
            -State (Read-State -Path $statePath -UnlockQuotaMinutes $quotaMinutes) `
            -UnlockQuotaMinutes $quotaMinutes
    }

    $already = $false
    try {
        $already = (-not [string]::IsNullOrWhiteSpace([string]$state.ForcedBreakDisabledDate) -and
            [string]$state.ForcedBreakDisabledDate -eq $today)
    }
    catch { $already = $false }

    $state = New-LoggerStateFrom -State $state -Set @{
        Date                        = $(if ([string]::IsNullOrWhiteSpace([string]$state.Date)) { $today } else { [string]$state.Date })
        ForcedBreakDisabledDate     = $today
        ForcedBreakRemainingSeconds = 0
    }

    Write-State -Path $statePath -State $state
    $script:DisableForcedBreakDiskSaved = $true

    if (-not $already) {
        $dailyPath = Get-DailyLogPath -LogDirectory $logDir -Date (Get-Date)
        $line = '{0:yyyy-MM-dd HH:mm:ss} | DISABLE_FORCED_BREAK | cumulative_today={1} | until_date={2}' -f `
            (Get-Date), (Format-Duration $state.UnlockedSecondsToday), $today
        try {
            Write-DailyLogLine -Path $dailyPath -Line $line
        }
        catch { }
        Write-LoggerEvent ("Forced hourly break disabled for {0} (remote disable-break; persisted to state.json)." -f $today)
    }
    else {
        Write-LoggerEvent ("Forced hourly break already disabled for {0}; state.json refreshed." -f $today)
    }
    Write-DebugLog -Source 'UnlockQuota' -Message (
        "disable-break persisted; ForcedBreakDisabledDate={0}; path={1}" -f $today, $statePath)
    return $true
}

function Apply-PendingDisableForcedBreak {
    <#
      Remote commands.txt "disable-break": sync live $state for today.
      Prefer Save-DisableForcedBreakToStateFile during commands exchange (survives
      update/restart). Cleared automatically on day rollover
      (ForcedBreakDisabledDate != Date / fresh New-LoggerStateObject).
    #>
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][string]$Today,
        [Parameter(Mandatory)][string]$DailyLogPath
    )

    $pending = $false
    try { $pending = [bool]$script:PendingDisableForcedBreak } catch { $pending = $false }
    if (-not $pending) {
        return $State
    }
    $script:PendingDisableForcedBreak = $false

    $diskSaved = $false
    try { $diskSaved = [bool]$script:DisableForcedBreakDiskSaved } catch { $diskSaved = $false }
    $script:DisableForcedBreakDiskSaved = $false

    $State = New-LoggerStateFrom -State $State -Set @{
        ForcedBreakDisabledDate     = $Today
        ForcedBreakRemainingSeconds = 0
    }

    if (-not $diskSaved) {
        # Fallback when exchange could not persist (or pending-only path).
        $line = '{0:yyyy-MM-dd HH:mm:ss} | DISABLE_FORCED_BREAK | cumulative_today={1} | until_date={2}' -f `
            (Get-Date), (Format-Duration $State.UnlockedSecondsToday), $Today
        try {
            Write-DailyLogLine -Path $DailyLogPath -Line $line
        }
        catch { }
        Write-LoggerEvent ("Forced hourly break disabled for {0} (remote disable-break)." -f $Today)
    }
    Write-DebugLog -Source 'UnlockQuota' -Message (
        "disable-break applied to live state; ForcedBreakDisabledDate={0}; diskSaved={1}" -f `
            $Today, $diskSaved)
    return $State
}

function Get-EnableForcedBreakStateFields {
    <#
      Fields that undo disable-break: clear ForcedBreakDisabledDate and move
      LastUnlockQuotaBucket to the current bucket, so the next forced break
      comes at the next UnlockQuotaMinutes boundary instead of immediately
      (buckets were not advanced while disabled).
    #>
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)]$Config
    )

    $bucket = [int]$State.LastUnlockQuotaBucket
    $quotaMinutes = 0
    try { $quotaMinutes = [int]$Config.UnlockQuotaMinutes } catch { $quotaMinutes = 0 }
    if ($quotaMinutes -gt 0) {
        $bucket = [Math]::Max($bucket, [int][Math]::Floor(
                [double]$State.UnlockedSecondsToday / [double]($quotaMinutes * 60)))
    }
    return @{
        ForcedBreakDisabledDate = ''
        LastUnlockQuotaBucket   = $bucket
    }
}

function Write-EnableForcedBreakLogLine {
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][string]$DailyLogPath,
        [Parameter(Mandatory)][string]$WasDisabledDate
    )

    $line = '{0:yyyy-MM-dd HH:mm:ss} | ENABLE_FORCED_BREAK | cumulative_today={1} | was_disabled_for={2}' -f `
        (Get-Date), (Format-Duration $State.UnlockedSecondsToday), $WasDisabledDate
    try { Write-DailyLogLine -Path $DailyLogPath -Line $line } catch { }
    Write-LoggerEvent ("Forced hourly break re-enabled (remote enable-break; was disabled for {0})." -f `
            $WasDisabledDate)
}

function Save-EnableForcedBreakToStateFile {
    <#
      Persist remote "enable-break" into state.json immediately (before update/
      restart can wipe in-memory PendingEnableForcedBreak). Returns $true when
      state.json was written.
    #>
    param([Parameter(Mandatory)]$Config)

    $logDir = ''
    try { $logDir = [string]$Config.LogDirectory } catch { $logDir = '' }
    if ([string]::IsNullOrWhiteSpace($logDir)) {
        throw 'LogDirectory missing; cannot persist enable-break to state.json.'
    }

    $statePath = Get-StatePath -LogDirectory $logDir
    $quotaMinutes = 60
    try {
        if ($null -ne $Config.UnlockQuotaMinutes -and [int]$Config.UnlockQuotaMinutes -ge 1) {
            $quotaMinutes = [int]$Config.UnlockQuotaMinutes
        }
    }
    catch { $quotaMinutes = 60 }

    $state = ConvertTo-LoggerStateObject `
        -State (Read-State -Path $statePath -UnlockQuotaMinutes $quotaMinutes) `
        -UnlockQuotaMinutes $quotaMinutes
    $wasDisabled = [string]$state.ForcedBreakDisabledDate

    $state = New-LoggerStateFrom -State $state -Set (Get-EnableForcedBreakStateFields -State $state -Config $Config)
    Write-State -Path $statePath -State $state
    $script:EnableForcedBreakDiskSaved = $true

    if (-not [string]::IsNullOrWhiteSpace($wasDisabled)) {
        $dailyPath = Get-DailyLogPath -LogDirectory $logDir -Date (Get-Date)
        Write-EnableForcedBreakLogLine -State $state -DailyLogPath $dailyPath -WasDisabledDate $wasDisabled
    }
    else {
        Write-LoggerEvent 'Forced hourly break was not disabled; enable-break changed nothing.'
    }
    return $true
}

function Apply-PendingEnableForcedBreak {
    <#
      Remote commands.txt "enable-break": sync live $state (undo disable-break).
    #>
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$DailyLogPath
    )

    $pending = $false
    try { $pending = [bool]$script:PendingEnableForcedBreak } catch { $pending = $false }
    if (-not $pending) {
        return $State
    }
    $script:PendingEnableForcedBreak = $false

    $diskSaved = $false
    try { $diskSaved = [bool]$script:EnableForcedBreakDiskSaved } catch { $diskSaved = $false }
    $script:EnableForcedBreakDiskSaved = $false

    $wasDisabled = [string]$State.ForcedBreakDisabledDate
    $State = New-LoggerStateFrom -State $State -Set (Get-EnableForcedBreakStateFields -State $State -Config $Config)
    if (-not $diskSaved -and -not [string]::IsNullOrWhiteSpace($wasDisabled)) {
        Write-EnableForcedBreakLogLine -State $State -DailyLogPath $DailyLogPath -WasDisabledDate $wasDisabled
    }
    return $State
}

function Get-MinecraftProcessNames {
    <#
      Distinct names of running processes whose name contains "minecraft"
      (case-insensitive), e.g. MinecraftLauncher, Minecraft.Windows.
    #>
    $names = @()
    try {
        $names = @(Get-Process -ErrorAction SilentlyContinue |
                Where-Object { $_.ProcessName -match '(?i)minecraft' } |
                ForEach-Object { [string]$_.ProcessName } |
                Sort-Object -Unique)
    }
    catch { $names = @() }
    return $names
}

function Invoke-MinecraftForcedBreakGuard {
    <#
      Called just before an hourly forced break starts. Unless the current or
      TargetUsername account is exempt (ldorau / GER\ldorau), a running
      "minecraft" process cancels the break and applies disable-break for the
      rest of the day (ForcedBreakDisabledDate=today, persisted to state.json).
      Returns @{ Disabled; State }.
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][string]$Today,
        [Parameter(Mandatory)][string]$DailyLogPath,
        [Parameter(Mandatory)][string]$StatePath
    )

    $exempt = Test-ShouldSkipForExemptAccount -TargetUsername ([string]$Config.TargetUsername)
    if ($exempt.Skip) {
        return @{ Disabled = $false; State = $State }
    }

    $processNames = @(Get-MinecraftProcessNames)
    if ($processNames.Count -eq 0) {
        return @{ Disabled = $false; State = $State }
    }

    $State = New-LoggerStateFrom -State $State -Set @{
        ForcedBreakDisabledDate      = $Today
        ForcedBreakRemainingSeconds  = 0
        ForcedBreakPostponedUntilUtc = $null
    }
    $processList = $processNames -join ','
    $line = ('{0:yyyy-MM-dd HH:mm:ss} | DISABLE_FORCED_BREAK | cumulative_today={1} | until_date={2} | reason=minecraft | process={3}' -f `
            (Get-Date), (Format-Duration $State.UnlockedSecondsToday), $Today, $processList)
    try { Write-DailyLogLine -Path $DailyLogPath -Line $line } catch { }
    Write-LoggerEvent (
        "Forced hourly break disabled for {0}: minecraft process running ({1})." -f $Today, $processList)
    Write-State -Path $StatePath -State $State
    return @{ Disabled = $true; State = $State }
}

function Format-HibernateThresholdHhMmLocal {
    param([Parameter(Mandatory)][double]$Seconds)
    if (Get-Command Format-HibernateThresholdHhMm -ErrorAction SilentlyContinue) {
        return (Format-HibernateThresholdHhMm -Seconds $Seconds)
    }
    $sec = [Math]::Max(0, [Math]::Floor($Seconds))
    $h = [int][Math]::Floor($sec / 3600)
    $m = [int](($sec % 3600) / 60)
    return ('{0:00}:{1:00}' -f $h, $m)
}

function Save-PendingHibernateAfterToStateFile {
    <#
      Persist remote hibernate HH:MM threshold into state.json (survives update/restart).
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][double]$AfterSeconds
    )

    $logDir = ''
    try { $logDir = [string]$Config.LogDirectory } catch { $logDir = '' }
    if ([string]::IsNullOrWhiteSpace($logDir)) {
        throw 'LogDirectory missing; cannot persist hibernate schedule to state.json.'
    }

    $statePath = Get-StatePath -LogDirectory $logDir
    $quotaMinutes = 60
    try {
        if ($null -ne $Config.UnlockQuotaMinutes -and [int]$Config.UnlockQuotaMinutes -ge 1) {
            $quotaMinutes = [int]$Config.UnlockQuotaMinutes
        }
    }
    catch { $quotaMinutes = 60 }

    $state = New-LoggerStateObject
    if (Get-Command Read-State -ErrorAction SilentlyContinue) {
        $state = ConvertTo-LoggerStateObject `
            -State (Read-State -Path $statePath -UnlockQuotaMinutes $quotaMinutes) `
            -UnlockQuotaMinutes $quotaMinutes
    }
    $state = New-LoggerStateFrom -State $state -Set @{
        PendingHibernateAfterSeconds = [double]$AfterSeconds
        PendingHibernateWarnShown    = $false
    }
    Write-State -Path $statePath -State $state
    $script:PendingHibernateAfterSeconds = [double]$AfterSeconds
    return $true
}

function Clear-PendingHibernateAfterFromStateFile {
    param([Parameter(Mandatory)]$Config)

    $logDir = ''
    try { $logDir = [string]$Config.LogDirectory } catch { $logDir = '' }
    if ([string]::IsNullOrWhiteSpace($logDir)) {
        return $false
    }
    $statePath = Get-StatePath -LogDirectory $logDir
    $quotaMinutes = 60
    try {
        if ($null -ne $Config.UnlockQuotaMinutes -and [int]$Config.UnlockQuotaMinutes -ge 1) {
            $quotaMinutes = [int]$Config.UnlockQuotaMinutes
        }
    }
    catch { $quotaMinutes = 60 }

    $state = New-LoggerStateObject
    if (Get-Command Read-State -ErrorAction SilentlyContinue) {
        $state = ConvertTo-LoggerStateObject `
            -State (Read-State -Path $statePath -UnlockQuotaMinutes $quotaMinutes) `
            -UnlockQuotaMinutes $quotaMinutes
    }
    $state = New-LoggerStateFrom -State $state -Set @{
        PendingHibernateAfterSeconds = $null
        PendingHibernateWarnShown    = $false
    }
    Write-State -Path $statePath -State $state
    $script:PendingHibernateAfterSeconds = $null
    return $true
}

function Save-UnlockingDisabledDateToStateFile {
    <#
      Persist the remote "disable-unlocking" day ('' after "enable-unlocking")
      into state.json now, so update/restart in the same batch keeps it; the
      poll loop syncs live state from $script:PendingUnlockingDisabledDate.
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][AllowEmptyString()][string]$Date
    )

    $logDir = ''
    try { $logDir = [string]$Config.LogDirectory } catch { $logDir = '' }
    if ([string]::IsNullOrWhiteSpace($logDir)) {
        throw 'LogDirectory missing; cannot persist disable-unlocking to state.json.'
    }
    $statePath = Get-StatePath -LogDirectory $logDir
    $quotaMinutes = 60
    try {
        if ($null -ne $Config.UnlockQuotaMinutes -and [int]$Config.UnlockQuotaMinutes -ge 1) {
            $quotaMinutes = [int]$Config.UnlockQuotaMinutes
        }
    }
    catch { $quotaMinutes = 60 }

    $state = ConvertTo-LoggerStateObject `
        -State (Read-State -Path $statePath -UnlockQuotaMinutes $quotaMinutes) `
        -UnlockQuotaMinutes $quotaMinutes
    $state = New-LoggerStateFrom -State $state -Set @{ UnlockingDisabledDate = $Date }
    Write-State -Path $statePath -State $state
    $script:PendingUnlockingDisabledDate = $Date
    return $true
}

function Get-PrimaryIPv4Address {
    <#
      Best-effort primary IPv4 for this machine (default-route interface first).
      Skips loopback and APIPA. Returns $null when none can be determined.
    #>
    try {
        $rows = @(Get-NetIPConfiguration -ErrorAction Stop |
                Where-Object {
                    $null -ne $_.IPv4DefaultGateway -and
                    $null -ne $_.NetAdapter -and
                    $_.NetAdapter.Status -eq 'Up'
                })
        foreach ($row in $rows) {
            foreach ($a in @($row.IPv4Address)) {
                $ip = [string]$a.IPAddress
                if (-not [string]::IsNullOrWhiteSpace($ip) -and $ip -notlike '127.*') {
                    return $ip.Trim()
                }
            }
        }
    }
    catch { }

    try {
        $candidates = @(Get-NetIPAddress -AddressFamily IPv4 -AddressState Preferred -ErrorAction Stop |
                Where-Object {
                    $_.IPAddress -notlike '127.*' -and
                    $_.IPAddress -notlike '169.254.*'
                } |
                Sort-Object InterfaceIndex)
        if ($candidates.Count -gt 0) {
            return ([string]$candidates[0].IPAddress).Trim()
        }
    }
    catch { }

    try {
        foreach ($addr in [System.Net.Dns]::GetHostAddresses([System.Net.Dns]::GetHostName())) {
            if ($addr.AddressFamily -ne [System.Net.Sockets.AddressFamily]::InterNetwork) {
                continue
            }
            $s = $addr.ToString()
            if ($s -notlike '127.*' -and $s -notlike '169.254.*') {
                return $s
            }
        }
    }
    catch { }

    return $null
}

function Invoke-NonLanIpHibernateGuard {
    <#
      Every 1 minute (first step of the 1-minute cycle): if the primary IPv4 does
      not start with "192.168.", email that address (retry until Send-MailMessage
      succeeds), then hibernate. Hibernate is deferred when email cannot be sent.
      Entirely skipped when current or TargetUsername is ldorau / GER\ldorau.
      Returns @{ Hibernating; Ip }.
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$DailyLogPath
    )

    $targetUser = ''
    try { $targetUser = [string]$Config.TargetUsername } catch { $targetUser = '' }
    if (Get-Command Test-ShouldBlockComputerHibernate -ErrorAction SilentlyContinue) {
        $exempt = Test-ShouldBlockComputerHibernate -TargetUsername $targetUser
        if ([bool]$exempt.Block) {
            # Do not run IP check / email / hibernate for exempt accounts.
            $acct = ''
            try { $acct = [string]$exempt.Account } catch { $acct = $targetUser }
            if (-not $script:NonLanIpExemptSkipLogged) {
                $script:NonLanIpExemptSkipLogged = $true
                Write-LoggerEvent (
                    ("non-LAN IP guard: skipped for exempt account '{0}' " +
                        '(no IP check / email / hibernate this process).') -f $acct)
            }
            return @{ Hibernating = $false; Ip = $null; Skipped = $true }
        }
    }

    $ip = Get-PrimaryIPv4Address
    if ([string]::IsNullOrWhiteSpace($ip)) {
        Write-LoggerEvent -Level WARN -Message (
            'non-LAN IP guard: could not determine primary IPv4; skipping.')
        return @{ Hibernating = $false; Ip = $null }
    }

    if ($ip.StartsWith('192.168.')) {
        return @{ Hibernating = $false; Ip = $ip }
    }

    Write-LoggerEvent -Level WARN -Message (
        ("non-LAN IP guard: primary IPv4 '{0}' does not start with 192.168.; " +
            'emailing then hibernating.') -f $ip)

    $body = @(
        'Primary IPv4 address is outside the 192.168.0.0/16 LAN prefix.'
        ''
        ('IPv4: {0}' -f $ip)
        ('TargetUsername: {0}' -f $Config.TargetUsername)
    ) -join [Environment]::NewLine

    $sent = $false
    if (Get-Command Send-LoginTimeSmtpAlert -ErrorAction SilentlyContinue) {
        # Block until the mail API reports success (or this cycle's budget is spent).
        for ($attempt = 1; $attempt -le 12; $attempt++) {
            try {
                $sent = [bool](Send-LoginTimeSmtpAlert `
                        -Subject ('Non-LAN IP {0}' -f $ip) `
                        -Body $body `
                        -AlertKey 'non-lan-ip-hibernate' `
                        -BypassCooldown)
            }
            catch {
                $sent = $false
                $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'NonLanIp' `
                    -Context ("SMTP send attempt {0}/12 failed" -f $attempt)
            }
            if ($sent) {
                Write-LoggerEvent (
                    'non-LAN IP guard: alert email sent (attempt {0}).' -f $attempt)
                break
            }
            Write-LoggerEvent -Level WARN -Message (
                'non-LAN IP guard: SMTP send attempt {0}/12 failed; retrying in 5s...' -f $attempt)
            Start-Sleep -Seconds 5
        }
    }
    else {
        Write-LoggerEvent -Level ERROR -Message (
            'non-LAN IP guard: Send-LoginTimeSmtpAlert not loaded; cannot email.')
    }

    $line = ('{0:yyyy-MM-dd HH:mm:ss} | NON_LAN_IP | ip={1} | email_sent={2}' -f `
            (Get-Date), $ip, $sent)
    try { Write-DailyLogLine -Path $DailyLogPath -Line $line } catch { }

    if (-not $sent) {
        Write-LoggerEvent -Level ERROR -Message (
            'non-LAN IP guard: email not confirmed sent; hibernate deferred until next cycle.')
        return @{ Hibernating = $false; Ip = $ip }
    }

    if (Get-Command Invoke-ComputerHibernate -ErrorAction SilentlyContinue) {
        $hib = Invoke-ComputerHibernate -TargetUsername $targetUser
        if ([bool]$hib.Ok) {
            Write-LoggerEvent (
                'non-LAN IP guard: hibernate requested after email ({0}).' -f $hib.Detail)
            return @{ Hibernating = $true; Ip = $ip }
        }
        $blocked = $false
        try { $blocked = [bool]$hib.Blocked } catch { $blocked = $false }
        if ($blocked) {
            Write-LoggerEvent -Level WARN -Message (
                'non-LAN IP guard: hibernate skipped ({0}).' -f $hib.Detail)
        }
        else {
            Write-LoggerEvent -Level ERROR -Message (
                'non-LAN IP guard: hibernate failed after email: {0}' -f $hib.Detail)
        }
    }
    else {
        Write-LoggerEvent -Level ERROR -Message (
            'non-LAN IP guard: Invoke-ComputerHibernate not loaded.')
    }

    return @{ Hibernating = $false; Ip = $ip }
}

function Test-ScpHostIcmpPing {
    <#
      One ICMP echo to HostName. Returns $true on reply, $false on timeout/error.
    #>
    param(
        [Parameter(Mandatory)][string]$HostName,
        [int]$TimeoutMs = 3000
    )

    if ([string]::IsNullOrWhiteSpace($HostName)) {
        return $false
    }

    try {
        if (Get-Command Test-Connection -ErrorAction SilentlyContinue) {
            # PS 5.1: -Count 1; Quiet returns bool. -ErrorAction Stop on hard failures.
            $ok = Test-Connection -ComputerName $HostName.Trim() -Count 1 -Quiet `
                -ErrorAction Stop
            return [bool]$ok
        }
    }
    catch { }

    # Fallback: ping.exe (-w is timeout per echo in ms).
    $pingExe = Join-Path $env:SystemRoot 'System32\ping.exe'
    if (-not (Test-Path -LiteralPath $pingExe)) {
        return $false
    }
    try {
        $p = Start-Process -FilePath $pingExe `
            -ArgumentList @('-n', '1', '-w', ([string][Math]::Max(500, $TimeoutMs)), $HostName.Trim()) `
            -Wait -PassThru -WindowStyle Hidden -ErrorAction Stop
        return ($null -ne $p -and [int]$p.ExitCode -eq 0)
    }
    catch {
        return $false
    }
}

function Reset-ScpHostPingFailureState {
    $script:ScpPingFailStartedUtc = $null
    $script:ScpPingFailEmailsSent = 0
    $script:ScpPingLastEmailUtc = $null
    $script:ScpPingConsecutiveFails = 0
    $script:ScpPingFirstFailUtc = $null
}

function Test-SmtpAlertsReadyForPingGuard {
    <#
      True when smtp.json is enabled and complete enough to send alerts.
    #>
    if (-not (Get-Command Read-SmtpAlertConfig -ErrorAction SilentlyContinue)) {
        return $false
    }
    if (-not (Get-Command Test-SmtpAlertConfigured -ErrorAction SilentlyContinue)) {
        return $false
    }
    try {
        $smtpCfg = Read-SmtpAlertConfig
        return [bool](Test-SmtpAlertConfigured -SmtpConfig $smtpCfg)
    }
    catch {
        return $false
    }
}

function Invoke-ScpHostPingGuard {
    <#
      Every 1 minute (after heartbeat, before daily unlocked-time upload):
      ICMP-ping ScpHost. A failure streak starts only after
      $script:ScpPingFailThreshold (5) failed pings in a row; it is dated from
      the first of those pings. During a streak, email with exponential spacing
      1, 2, 4, 8, 16, 32… minutes (gap after fail-start / prior email =
      2^emailsSent, capped). Success clears the streak and the miss counter. Skipped entirely when ScpHost/ScpUser
      or SMTP alerts are not configured (remote dir / identity not required).
      Returns @{ Reachable; Emailed; Skipped }.
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$DailyLogPath
    )

    # Ping only needs ScpHost + ScpUser (remote dir / identity optional).
    $scpHost = ''
    $scpUser = ''
    try { $scpHost = ([string]$Config.ScpHost).Trim() } catch { $scpHost = '' }
    try { $scpUser = ([string]$Config.ScpUser).Trim() } catch { $scpUser = '' }
    if ([string]::IsNullOrWhiteSpace($scpHost) -or [string]::IsNullOrWhiteSpace($scpUser)) {
        Reset-ScpHostPingFailureState
        return @{ Reachable = $true; Emailed = $false; Skipped = $true }
    }

    if (-not (Test-SmtpAlertsReadyForPingGuard)) {
        Reset-ScpHostPingFailureState
        return @{ Reachable = $true; Emailed = $false; Skipped = $true }
    }

    $reachable = $false
    try {
        $reachable = [bool](Test-ScpHostIcmpPing -HostName $scpHost)
    }
    catch {
        $reachable = $false
    }

    $nowUtc = [datetime]::UtcNow

    if ($reachable) {
        $emailedRecovery = $false
        if ($null -eq $script:ScpPingFailStartedUtc -and [int]$script:ScpPingConsecutiveFails -gt 0) {
            Write-LoggerEvent (
                ("SCP ping: host '{0}' answered again after {1} missed ping(s) " +
                    '(below threshold {2}; no failure streak).') -f `
                    $scpHost, [int]$script:ScpPingConsecutiveFails, [int]$script:ScpPingFailThreshold)
        }
        if ($null -ne $script:ScpPingFailStartedUtc) {
            $downMin = ($nowUtc - [datetime]$script:ScpPingFailStartedUtc).TotalMinutes
            $failEmails = 0
            try { $failEmails = [int]$script:ScpPingFailEmailsSent } catch { $failEmails = 0 }
            Write-LoggerEvent (
                ("SCP ping: host '{0}' reachable again after {1:N1} min down " +
                    "({2} alert email(s) sent).") -f `
                    $scpHost, $downMin, $failEmails)

            $body = @(
                'SCP remote host is answering ICMP ping again.'
                ''
                ('ScpHost: {0}' -f $scpHost)
                ('Failure streak started (UTC): {0:o}' -f [datetime]$script:ScpPingFailStartedUtc)
                ('Down for (minutes): {0:N1}' -f $downMin)
                ('Unreachable alert emails sent during outage: {0}' -f $failEmails)
            ) -join [Environment]::NewLine

            if (Get-Command Send-LoginTimeSmtpAlert -ErrorAction SilentlyContinue) {
                try {
                    $emailedRecovery = [bool](Send-LoginTimeSmtpAlert `
                            -Subject ('SCP host ping recovered: {0}' -f $scpHost) `
                            -Body $body `
                            -AlertKey 'scp-host-ping-recovered' `
                            -BypassCooldown)
                }
                catch {
                    $emailedRecovery = $false
                    $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'ScpPing' `
                        -Context 'SCP host ping-recovery SMTP alert failed'
                }
            }
            else {
                Write-LoggerEvent -Level ERROR -Message (
                    'SCP ping: Send-LoginTimeSmtpAlert not loaded; cannot email recovery.')
            }

            if ($emailedRecovery) {
                Write-LoggerEvent (
                    "SCP ping: emailed recovery for host '{0}'." -f $scpHost)
            }
            else {
                Write-LoggerEvent -Level WARN -Message (
                    ("SCP ping: recovery email not sent for '{0}' " +
                        '(streak still cleared).') -f $scpHost)
            }

            $okLine = ('{0:yyyy-MM-dd HH:mm:ss} | SCP_PING_OK | host={1} | down_minutes={2:N1} | email_sent={3}' -f `
                    (Get-Date), $scpHost, $downMin, $emailedRecovery)
            try { Write-DailyLogLine -Path $DailyLogPath -Line $okLine } catch { }
        }
        Reset-ScpHostPingFailureState
        return @{ Reachable = $true; Emailed = [bool]$emailedRecovery }
    }

    $script:ScpPingConsecutiveFails = [int]$script:ScpPingConsecutiveFails + 1
    if ($null -eq $script:ScpPingFirstFailUtc) {
        $script:ScpPingFirstFailUtc = $nowUtc
    }

    if ($null -eq $script:ScpPingFailStartedUtc) {
        $threshold = [int]$script:ScpPingFailThreshold
        if ([int]$script:ScpPingConsecutiveFails -lt $threshold) {
            $missLine = ('{0:yyyy-MM-dd HH:mm:ss} | SCP_PING_MISS | host={1} | consecutive={2} | threshold={3}' -f `
                    (Get-Date), $scpHost, [int]$script:ScpPingConsecutiveFails, $threshold)
            try { Write-DailyLogLine -Path $DailyLogPath -Line $missLine } catch { }
            return @{ Reachable = $false; Emailed = $false }
        }
        $script:ScpPingFailStartedUtc = $script:ScpPingFirstFailUtc
        $script:ScpPingFailEmailsSent = 0
        $script:ScpPingLastEmailUtc = $null
        Write-LoggerEvent -Level WARN -Message (
            ("SCP ping: host '{0}' not answering ({1} pings in a row); starting failure streak.") -f `
                $scpHost, [int]$script:ScpPingConsecutiveFails)
    }

    $emailsSent = 0
    try { $emailsSent = [int]$script:ScpPingFailEmailsSent } catch { $emailsSent = 0 }
    if ($emailsSent -lt 0) { $emailsSent = 0 }

    # Gap minutes before next email: 1, 2, 4, 8, 16, 32, ... (cap exponent at 15 → 32768 min).
    $exp = [Math]::Min($emailsSent, 15)
    $gapMinutes = [Math]::Pow(2.0, $exp)
    $anchorUtc = $script:ScpPingFailStartedUtc
    if ($emailsSent -gt 0 -and $null -ne $script:ScpPingLastEmailUtc) {
        $anchorUtc = $script:ScpPingLastEmailUtc
    }
    $sinceAnchorMin = ($nowUtc - [datetime]$anchorUtc).TotalMinutes
    $emailDue = ($sinceAnchorMin -ge $gapMinutes)

    $failLine = ('{0:yyyy-MM-dd HH:mm:ss} | SCP_PING_FAIL | host={1} | emails_sent={2} | next_gap_min={3} | due={4}' -f `
            (Get-Date), $scpHost, $emailsSent, $gapMinutes, $emailDue)
    try { Write-DailyLogLine -Path $DailyLogPath -Line $failLine } catch { }

    if (-not $emailDue) {
        return @{ Reachable = $false; Emailed = $false }
    }

    $downMin = ($nowUtc - [datetime]$script:ScpPingFailStartedUtc).TotalMinutes
    $body = @(
        'SCP remote host is not answering ICMP ping.'
        ''
        ('ScpHost: {0}' -f $scpHost)
        ('Failure streak started (UTC): {0:o}' -f [datetime]$script:ScpPingFailStartedUtc)
        ('Down for (minutes): {0:N1}' -f $downMin)
        ('Alert number in this streak: {0}' -f ($emailsSent + 1))
        ('Next backoff gap after this email (minutes): {0}' -f ([Math]::Pow(2.0, [Math]::Min($emailsSent + 1, 15))))
    ) -join [Environment]::NewLine

    $sent = $false
    if (Get-Command Send-LoginTimeSmtpAlert -ErrorAction SilentlyContinue) {
        try {
            # Own exponential schedule — do not also apply smtp.json CooldownMinutes.
            $sent = [bool](Send-LoginTimeSmtpAlert `
                    -Subject ('SCP host ping failed: {0}' -f $scpHost) `
                    -Body $body `
                    -AlertKey 'scp-host-ping-fail' `
                    -BypassCooldown)
        }
        catch {
            $sent = $false
            $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'ScpPing' `
                -Context 'SCP host ping-fail SMTP alert failed'
        }
    }
    else {
        Write-LoggerEvent -Level ERROR -Message (
            'SCP ping: Send-LoginTimeSmtpAlert not loaded; cannot email.')
    }

    if ($sent) {
        $script:ScpPingFailEmailsSent = $emailsSent + 1
        $script:ScpPingLastEmailUtc = $nowUtc
        Write-LoggerEvent -Level WARN -Message (
            ("SCP ping: emailed unreachable host '{0}' (alert #{1}; next gap {2} min).") -f `
                $scpHost,
            $script:ScpPingFailEmailsSent,
            ([Math]::Pow(2.0, [Math]::Min($script:ScpPingFailEmailsSent, 15))))
    }
    else {
        Write-LoggerEvent -Level WARN -Message (
            ("SCP ping: email not sent for unreachable '{0}'; will retry when gap elapses.") -f `
                $scpHost)
    }

    return @{ Reachable = $false; Emailed = [bool]$sent }
}

function Invoke-HibernateWarningInUserSession {
    <#
      Fire-and-forget topmost OK dialog in the target session (waitTimeoutMs=0).
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$WarningScriptPath,
        [double]$RemainingSeconds = 300
    )

    if (-not (Test-Path -LiteralPath $WarningScriptPath)) {
        Write-LoggerEvent -Level WARN -Message (
            "hibernate warning script missing: {0}" -f $WarningScriptPath)
        return $false
    }

    $launchScript = Publish-UnlockQuotaWarningForUserLaunch `
        -SourceScriptPath $WarningScriptPath `
        -Config $Config `
        -DestFileName 'Show-HibernateWarning.ps1'
    if ([string]::IsNullOrWhiteSpace($launchScript) -or -not (Test-Path -LiteralPath $launchScript)) {
        Write-LoggerEvent -Level WARN -Message 'hibernate warning: could not stage user-readable UI script.'
        return $false
    }

    $psExe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    if (-not (Test-Path -LiteralPath $psExe)) {
        return $false
    }

    $remainSec = [Math]::Max(0.0, [double]$RemainingSeconds)
    $uiDebugLog = Join-Path (Split-Path -Parent $launchScript) 'debug-ui-hibernate.log'
    $arguments = (
        '-NoProfile -NoLogo -STA -ExecutionPolicy Bypass -File "{0}" -RemainingSeconds {1} -DebugLogPath "{2}"' -f `
            $launchScript,
        ([string]([Math]::Round($remainSec, 3))),
        $uiDebugLog)

    $launchError = ''
    # waitTimeoutMs=0: do not block the monitor; OK dismisses the dialog independently.
    $ok = [SessionQuery]::LaunchInUserSession(
        $Config.TargetUsername, $psExe, $arguments, [ref]$launchError, $true, 0)
    if (-not $ok) {
        Write-LoggerEvent -Level WARN -Message (
            "hibernate warning launch failed: {0}" -f $launchError)
        return $false
    }
    Write-LoggerEvent (
        ('hibernate: showed warning dialog in user session (remaining {0:N0}s).' -f $remainSec))
    return $true
}

function Apply-PendingHibernate {
    <#
      For scheduled hibernate HH:MM:
        - when cumulative reaches threshold-5min, show OK warning once
        - when cumulative >= threshold, hibernate (shutdown /h) and clear pending
    #>
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$DailyLogPath,
        [string]$WarningScriptPath = ''
    )

    $threshold = $null
    if ($null -ne $script:PendingHibernateAfterSeconds) {
        try { $threshold = [double]$script:PendingHibernateAfterSeconds } catch { $threshold = $null }
    }
    if ($null -eq $threshold) {
        try {
            if ($null -ne $State.PendingHibernateAfterSeconds) {
                $threshold = [double]$State.PendingHibernateAfterSeconds
            }
        }
        catch { $threshold = $null }
    }
    if ($null -eq $threshold) {
        return @{ State = $State; Hibernating = $false }
    }

    $cumulative = 0.0
    try { $cumulative = [double]$State.UnlockedSecondsToday } catch { $cumulative = 0.0 }
    $warnShown = $false
    try { $warnShown = [bool]$State.PendingHibernateWarnShown } catch { $warnShown = $false }

    $warnLeadSeconds = 300.0
    $warnAt = [Math]::Max(0.0, $threshold - $warnLeadSeconds)

    if ($cumulative -lt $threshold) {
        if (-not $warnShown -and $cumulative -ge $warnAt) {
            $warned = $false
            $remainSec = [Math]::Max(0.0, $threshold - $cumulative)
            if (-not [string]::IsNullOrWhiteSpace($WarningScriptPath) -and
                (Get-Command Invoke-HibernateWarningInUserSession -ErrorAction SilentlyContinue)) {
                try {
                    $warned = [bool](Invoke-HibernateWarningInUserSession `
                            -Config $Config `
                            -WarningScriptPath $WarningScriptPath `
                            -RemainingSeconds $remainSec)
                }
                catch {
                    $warned = $false
                    $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'Hibernate' `
                        -Context 'hibernate warning launch failed'
                }
            }
            # Mark shown even on launch failure to avoid dialog spam every poll.
            $warnShown = $true
            $line = ('{0:yyyy-MM-dd HH:mm:ss} | HIBERNATE_WARN | cumulative_today={1} | threshold={2} | launched={3}' -f `
                    (Get-Date), (Format-Duration $cumulative),
                (Format-HibernateThresholdHhMmLocal -Seconds $threshold), $warned)
            try { Write-DailyLogLine -Path $DailyLogPath -Line $line } catch { }
        }

        $State = New-LoggerStateFrom -State $State -Set @{
            PendingHibernateAfterSeconds = [double]$threshold
            PendingHibernateWarnShown    = [bool]$warnShown
        }
        $script:PendingHibernateAfterSeconds = [double]$threshold
        return @{ State = $State; Hibernating = $false }
    }

    $threshLabel = Format-HibernateThresholdHhMmLocal -Seconds $threshold
    $cumLabel = Format-HibernateThresholdHhMmLocal -Seconds $cumulative
    $line = ('{0:yyyy-MM-dd HH:mm:ss} | HIBERNATE | cumulative_today={1} | threshold={2}' -f `
            (Get-Date), (Format-Duration $cumulative), $threshLabel)
    try { Write-DailyLogLine -Path $DailyLogPath -Line $line } catch { }

    $State = New-LoggerStateFrom -State $State -Set @{
        PendingHibernateAfterSeconds = $null
        PendingHibernateWarnShown    = $false
    }
    $script:PendingHibernateAfterSeconds = $null
    Write-LoggerEvent (
        ("hibernate: cumulative {0} >= {1}; requesting shutdown /h." -f $cumLabel, $threshLabel))

    # commands.txt hibernate also disables unlocking for today, just before shutdown /h.
    # Put the day into the live state too: on Hibernating the poll loop writes
    # $State and skips the later pending sync, which would drop the day.
    if (Get-Command Invoke-HibernateDisableUnlocking -ErrorAction SilentlyContinue) {
        $unlBeforeHib = Invoke-HibernateDisableUnlocking -Config $Config
        if (-not [string]::IsNullOrWhiteSpace([string]$unlBeforeHib.Date)) {
            $State = New-LoggerStateFrom -State $State -Set @{ UnlockingDisabledDate = [string]$unlBeforeHib.Date }
            $script:PendingUnlockingDisabledDate = $null
        }
    }
    # Last upload after the HIBERNATE line, so the SCP host has it before shutdown /h.
    if (Get-Command Invoke-HibernateFinalUpload -ErrorAction SilentlyContinue) {
        Invoke-HibernateFinalUpload -Config $Config
    }

    $targetUser = ''
    try { $targetUser = [string]$Config.TargetUsername } catch { $targetUser = '' }
    if (Get-Command Invoke-ComputerHibernate -ErrorAction SilentlyContinue) {
        $hib = Invoke-ComputerHibernate -TargetUsername $targetUser
        if (-not [bool]$hib.Ok) {
            $blocked = $false
            try { $blocked = [bool]$hib.Blocked } catch { $blocked = $false }
            if ($blocked) {
                Write-LoggerEvent -Level WARN -Message (
                    "hibernate: skipped ({0}); clearing schedule." -f $hib.Detail)
                # Do not re-arm — exempt accounts must never hibernate.
                return @{ State = $State; Hibernating = $false }
            }
            Write-LoggerEvent -Level ERROR -Message (
                "hibernate: shutdown /h failed: {0}" -f $hib.Detail)
            # Re-arm so the next poll can retry (keep warn-shown so no re-dialog).
            $State = New-LoggerStateFrom -State $State -Set @{
                PendingHibernateAfterSeconds = [double]$threshold
                PendingHibernateWarnShown    = $true
            }
            $script:PendingHibernateAfterSeconds = [double]$threshold
            return @{ State = $State; Hibernating = $false }
        }
        return @{ State = $State; Hibernating = $true }
    }

    Write-LoggerEvent -Level ERROR -Message 'hibernate: Invoke-ComputerHibernate not loaded.'
    $State = New-LoggerStateFrom -State $State -Set @{
        PendingHibernateAfterSeconds = [double]$threshold
        PendingHibernateWarnShown    = $true
    }
    $script:PendingHibernateAfterSeconds = [double]$threshold
    return @{ State = $State; Hibernating = $false }
}

function Save-UnlockQuotaEnabledPendingToStateFile {
    <#
      Persist remote set-break into state.json immediately (before
      update/restart). Cleared after UnlockQuotaEnabled is written to config.json.
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][bool]$Enabled
    )

    $logDir = ''
    try { $logDir = [string]$Config.LogDirectory } catch { $logDir = '' }
    if ([string]::IsNullOrWhiteSpace($logDir)) {
        throw 'LogDirectory missing; cannot persist set-break to state.json.'
    }

    $statePath = Get-StatePath -LogDirectory $logDir
    $quotaMinutes = 60
    try {
        if ($null -ne $Config.UnlockQuotaMinutes -and [int]$Config.UnlockQuotaMinutes -ge 1) {
            $quotaMinutes = [int]$Config.UnlockQuotaMinutes
        }
    }
    catch { $quotaMinutes = 60 }

    $state = New-LoggerStateObject
    if (Get-Command Read-State -ErrorAction SilentlyContinue) {
        $state = ConvertTo-LoggerStateObject `
            -State (Read-State -Path $statePath -UnlockQuotaMinutes $quotaMinutes) `
            -UnlockQuotaMinutes $quotaMinutes
    }

    $state = New-LoggerStateFrom -State $state -Set @{
        PendingUnlockQuotaEnabled = [bool]$Enabled
    }

    Write-State -Path $statePath -State $state
    Write-LoggerEvent ("set-break {0} persisted to state.json (pending config.json write)." -f `
            $(if ($Enabled) { 't' } else { 'f' }))
    Write-DebugLog -Source 'UnlockQuota' -Message (
        "set-break pending saved; PendingUnlockQuotaEnabled={0}; path={1}" -f `
            $(if ($Enabled) { 'true' } else { 'false' }), $statePath)
    return $true
}

function Set-RuntimeUnlockQuotaEnabled {
    <#
      Persist UnlockQuotaEnabled into the installed runtime config.json (in place).
    #>
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][bool]$Enabled
    )

    $configPath = ''
    try { $configPath = [string]$Config.ConfigPath } catch { $configPath = '' }
    if ([string]::IsNullOrWhiteSpace($configPath) -or -not (Test-Path -LiteralPath $configPath)) {
        throw ("Runtime config.json missing: '{0}'" -f $configPath)
    }

    $rawText = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 -ErrorAction Stop
    $obj = $rawText | ConvertFrom-Json -ErrorAction Stop
    if ($null -eq $obj) {
        throw ("Runtime config.json is empty/invalid: '{0}'" -f $configPath)
    }

    if ($null -ne $obj.PSObject.Properties['UnlockQuotaEnabled']) {
        $obj.UnlockQuotaEnabled = [bool]$Enabled
    }
    else {
        $obj | Add-Member -NotePropertyName 'UnlockQuotaEnabled' -NotePropertyValue ([bool]$Enabled) -Force
    }

    $jsonText = $obj | ConvertTo-Json -Depth 12
    if (Get-Command Write-JsonFilePreserveAcl -ErrorAction SilentlyContinue) {
        Write-JsonFilePreserveAcl -DestPath $configPath -JsonText $jsonText
    }
    else {
        Set-Content -LiteralPath $configPath -Value $jsonText -Encoding UTF8
    }
}

function Apply-PendingUnlockQuotaEnabled {
    <#
      Remote commands.txt "set-break [t|f]":
      write UnlockQuotaEnabled to config.json, apply live, then clear
      PendingUnlockQuotaEnabled from state.json (and in-memory pending).
      Source of pending: $script:PendingUnlockQuotaEnabled, else state.json.
      When disabling, also clears ForcedBreakRemainingSeconds.
    #>
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$DailyLogPath
    )

    $enabled = $null
    if ($null -ne $script:PendingUnlockQuotaEnabled) {
        $enabled = [bool]$script:PendingUnlockQuotaEnabled
    }
    else {
        try {
            if ($null -ne $State.PendingUnlockQuotaEnabled) {
                $enabled = [bool]$State.PendingUnlockQuotaEnabled
            }
        }
        catch { $enabled = $null }
    }
    if ($null -eq $enabled) {
        return @{ State = $State; Config = $Config }
    }

    Set-RuntimeUnlockQuotaEnabled -Config $Config -Enabled ([bool]$enabled)
    $Config.UnlockQuotaEnabled = [bool]$enabled
    $script:PendingUnlockQuotaEnabled = $null

    $breakRemain = 0.0
    if ([bool]$enabled) {
        try { $breakRemain = [double]$State.ForcedBreakRemainingSeconds } catch { $breakRemain = 0.0 }
    }

    # Clear pending from state.json after config.json write succeeded.
    $State = New-LoggerStateFrom -State $State -Set @{
        ForcedBreakRemainingSeconds = $breakRemain
        PendingUnlockQuotaEnabled   = $null
    }

    $line = '{0:yyyy-MM-dd HH:mm:ss} | SET_UNLOCK_QUOTA_ENABLED | enabled={1} | cumulative_today={2}' -f `
        (Get-Date), $(if ($enabled) { 'true' } else { 'false' }), (Format-Duration $State.UnlockedSecondsToday)
    try {
        Write-DailyLogLine -Path $DailyLogPath -Line $line
    }
    catch { }
    Write-LoggerEvent ("UnlockQuotaEnabled set to {0} (remote set-break; cleared state pending)." -f `
            $(if ($enabled) { 'true' } else { 'false' }))
    Write-DebugLog -Source 'UnlockQuota' -Message (
        "set-break applied; UnlockQuotaEnabled={0}; state pending cleared" -f `
            $(if ($enabled) { 'true' } else { 'false' }))

    return @{ State = $State; Config = $Config }
}

function Apply-PendingRemoteBreak {
    <#
      After remote commands.txt "break": show the break dialog on the target
      desktop (cumulative time + PRZERWA message, 5s countdown) then lock.
      Does not change LastUnlockQuotaBucket. Keeps the pending flag until
      launch succeeds (or max attempts) so a failed poll can retry.
    #>
    param(
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$WarningScriptPath
    )

    $pending = $false
    try { $pending = [bool]$script:PendingBreakRequested } catch { $pending = $false }
    Write-DebugLog -Source 'Break' -Message (
        "Apply-PendingRemoteBreak enter; PendingBreakRequested={0}; attempts={1}; warnScript={2}; exists={3}" -f `
            $pending, $script:PendingBreakAttempts, $WarningScriptPath,
        (Test-Path -LiteralPath $WarningScriptPath))

    if (-not $pending) {
        return $false
    }

    # If the session locked after the command was queued, drop the pending
    # break (no dialog on an already-locked desktop).
    try {
        if (('SessionQuery' -as [type]) -and
            -not [string]::IsNullOrWhiteSpace([string]$Config.TargetUsername) -and
            -not [bool][SessionQuery]::IsUserUnlocked([string]$Config.TargetUsername)) {
            Write-DebugLog -Source 'Break' -Message (
                "ABORT: session already locked for '{0}'; clearing PendingBreakRequested" -f `
                    $Config.TargetUsername)
            Write-LoggerEvent (
                "Remote break ignored: target '{0}' session already locked." -f $Config.TargetUsername)
            $script:PendingBreakRequested = $false
            $script:PendingBreakAttempts = 0
            return $false
        }
    }
    catch {
        Write-DebugLog -Source 'Break' -Message (
            "lock-state probe failed; continuing with break: {0}" -f $_.Exception.Message)
    }

    $maxAttempts = 5
    $script:PendingBreakAttempts = [int]$script:PendingBreakAttempts + 1
    if ($script:PendingBreakAttempts -gt $maxAttempts) {
        Write-DebugLog -Source 'Break' -Message (
            "ABORT: exceeded max attempts ({0}); clearing PendingBreakRequested" -f $maxAttempts)
        Write-LoggerEvent -Level WARN -Message (
            "Remote break: giving up after {0} failed launch attempts." -f $maxAttempts)
        $script:PendingBreakRequested = $false
        $script:PendingBreakAttempts = 0
        return $false
    }

    $unlockedSeconds = 0.0
    try { $unlockedSeconds = [double]$State.UnlockedSecondsToday } catch { $unlockedSeconds = 0.0 }
    if ($unlockedSeconds -lt 0) { $unlockedSeconds = 0.0 }

    $elapsedMinutes = [int][Math]::Floor($unlockedSeconds / 60.0)
    if ($elapsedMinutes -lt 1) { $elapsedMinutes = 1 }

    Write-DebugLog -Source 'Break' -Message (
        "launching dialog; attempt={0}/{1}; unlockedSeconds={2}; elapsedMinutes={3}; target={4}" -f `
            $script:PendingBreakAttempts, $maxAttempts, $unlockedSeconds, $elapsedMinutes,
        $Config.TargetUsername)

    $launched = $false
    try {
        $launched = [bool](Invoke-UnlockQuotaWarningAndLock `
                -Config $Config `
                -WarningScriptPath $WarningScriptPath `
                -ElapsedMinutes $elapsedMinutes `
                -CountdownSeconds 5 `
                -BreakMessage `
                -UnlockedSeconds $unlockedSeconds)
    }
    catch {
        $launched = $false
        Write-DebugLog -Source 'Break' -Message (
            "Invoke-UnlockQuotaWarningAndLock threw: {0}" -f $_.Exception.Message)
        $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'ScpCommands' -Context (
            'Remote break warning/lock launch failed')
    }

    if ($launched) {
        Write-DebugLog -Source 'Break' -Message 'launch OK; clearing PendingBreakRequested'
        $script:PendingBreakRequested = $false
        $script:PendingBreakAttempts = 0
    }
    else {
        Write-DebugLog -Source 'Break' -Message (
            "launch FAILED; keeping PendingBreakRequested for retry (attempt {0}/{1})" -f `
                $script:PendingBreakAttempts, $maxAttempts)
    }
    return $launched
}

function Get-CurrentInstalledCommitSha {
    <#
      SHA from Program Files\LoginTimeLogger\installed-commit.txt when available.
    #>
    if ([string]::IsNullOrWhiteSpace([string]$script:InstallRoot)) {
        return ''
    }
    if (-not (Get-Command Get-InstalledCommit -ErrorAction SilentlyContinue)) {
        return ''
    }
    try {
        $sha = Get-InstalledCommit -InstallRoot ([string]$script:InstallRoot)
        if ([string]::IsNullOrWhiteSpace([string]$sha)) {
            return ''
        }
        return ([string]$sha).Trim().ToLowerInvariant()
    }
    catch {
        return ''
    }
}

function Write-State {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$State
    )
    try {
        $normalized = ConvertTo-LoggerStateObject -State $State
        $commitSha = Get-CurrentInstalledCommitSha
        if (-not [string]::IsNullOrWhiteSpace($commitSha)) {
            $normalized.InstalledCommitSha = $commitSha
        }
        $jsonText = ($normalized | ConvertTo-Json -Depth 4)
        # Refuse to publish non-object JSON (guards against corrupt/partial payloads).
        $roundTrip = $jsonText | ConvertFrom-Json
        if ($null -eq $roundTrip -or $null -eq $roundTrip.PSObject.Properties['Date']) {
            throw (New-Object System.Exception('Write-State JSON round-trip validation failed'))
        }

        $tempPath = "$Path.tmp"
        Set-Content -LiteralPath $tempPath -Value $jsonText -Encoding UTF8
        $verifyRaw = Get-Content -LiteralPath $tempPath -Raw -Encoding UTF8
        $null = $verifyRaw | ConvertFrom-Json

        # Replace in place. If destination is a zeroed/locked leftover, remove
        # then rename so Move-Item -Force is not the only recovery path.
        try {
            Move-Item -LiteralPath $tempPath -Destination $Path -Force -ErrorAction Stop
        }
        catch {
            if (Test-Path -LiteralPath $Path) {
                Remove-Item -LiteralPath $Path -Force -ErrorAction Stop
            }
            Move-Item -LiteralPath $tempPath -Destination $Path -Force -ErrorAction Stop
        }
    }
    catch {
        $details = Format-ErrorDetails -ErrorRecord $_ -Context ("Write-State failed for '{0}'" -f $Path)
        throw (New-Object System.Exception($details, $_.Exception))
    }
}

function Repair-UnlockedTimeSummaryCsv {
    <#
      Rewrites summary CSV to semicolon separators. Also repairs locale-broken
      legacy comma rows where UnlockedHours used ',' as the decimal separator
      (e.g. "2026-11-02,4230,1,1751,piter" -> five fields). UnlockedHours is
      always recomputed from UnlockedSeconds as HH:MM:SS.
      Returns $true when the file was rewritten.
    #>
    param([Parameter(Mandatory)][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) {
        return $false
    }

    try {
        $rawLines = @(Get-Content -LiteralPath $Path -ErrorAction Stop)
    }
    catch {
        return $false
    }

    $header = 'Date;UnlockedSeconds;UnlockedHours;TargetUsername'
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $out = New-Object System.Collections.Generic.List[string]
    $out.Add($header)
    $changed = $false
    $seenDate = @{}

    foreach ($line in $rawLines) {
        if ([string]::IsNullOrWhiteSpace($line)) {
            continue
        }
        $trim = $line.Trim().TrimStart([char]0xFEFF)
        if ($trim -match '^\s*Date\s*[;,]') {
            if (-not [string]::Equals($trim, $header, [System.StringComparison]::Ordinal)) {
                $changed = $true
            }
            continue
        }

        $sep = if ($trim.IndexOf(';') -ge 0) { ';' } else { ',' }
        $parts = @($trim.Split([char]$sep))
        $date = ''
        $seconds = $null
        $user = ''

        if ($parts.Count -eq 4 -and $parts[0] -match '^\d{4}-\d{2}-\d{2}$') {
            $date = $parts[0]
            $secParsed = 0.0
            if (-not [double]::TryParse($parts[1], [System.Globalization.NumberStyles]::Float, $inv, [ref]$secParsed)) {
                $out.Add($trim)
                continue
            }
            $seconds = $secParsed
            $user = $parts[3]
            $hoursExpected = Format-Duration -Seconds $seconds
            if (-not [string]::Equals($parts[2], $hoursExpected, [System.StringComparison]::Ordinal)) {
                # Normalize decimal / locale / HH:MM:SS drift from UnlockedSeconds.
                $changed = $true
            }
        }
        elseif ($parts.Count -ge 5 -and $parts[0] -match '^\d{4}-\d{2}-\d{2}$') {
            # Broken locale row: Date,Seconds,hoursLeft,hoursRight...,User
            $date = $parts[0]
            $secParsed = 0.0
            if (-not [double]::TryParse($parts[1], [System.Globalization.NumberStyles]::Float, $inv, [ref]$secParsed)) {
                $changed = $true
                continue
            }
            $seconds = $secParsed
            $user = $parts[$parts.Count - 1]
            $changed = $true
        }
        else {
            # Unknown shape: keep as-is so we do not discard data silently.
            $out.Add($trim)
            continue
        }

        if ($seenDate.ContainsKey($date)) {
            $changed = $true
            continue
        }
        $seenDate[$date] = $true

        $hoursText = Format-Duration -Seconds ([double]$seconds)
        $row = [string]::Format(
            $inv,
            '{0};{1:F0};{2};{3}',
            $date,
            $seconds,
            $hoursText,
            $user)
        if (-not [string]::Equals($trim, $row, [System.StringComparison]::Ordinal)) {
            $changed = $true
        }
        $out.Add($row)
    }

    if (-not $changed) {
        return $false
    }

    try {
        Set-Content -LiteralPath $Path -Value @($out) -Encoding UTF8
        return $true
    }
    catch {
        return $false
    }
}

function Ensure-SummaryHeader {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        try {
            Set-Content -LiteralPath $Path -Value 'Date;UnlockedSeconds;UnlockedHours;TargetUsername' -Encoding UTF8
        }
        catch {
            $details = Format-ErrorDetails -ErrorRecord $_ -Context ("Ensure-SummaryHeader failed for '{0}'" -f $Path)
            throw (New-Object System.Exception($details, $_.Exception))
        }
        return
    }

    $null = Repair-UnlockedTimeSummaryCsv -Path $Path
}

function Format-Duration {
    param([Parameter(Mandatory)][double]$Seconds)
    $ts = [TimeSpan]::FromSeconds([Math]::Max(0, [Math]::Floor($Seconds)))
    # Use Floor(TotalHours), not [int] cast: PowerShell casts double->int with rounding,
    # so [int]0.5..0.99 becomes 1 and cumulative_today jumps from 00:mm:ss to 01:mm:ss
    # after ~30 minutes of unlocked time (display bug; state seconds stayed correct).
    '{0:00}:{1:00}:{2:00}' -f [int][Math]::Floor($ts.TotalHours), $ts.Minutes, $ts.Seconds
}

function Write-DailyLogLine {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)][string]$Line
    )
    try {
        Add-Content -LiteralPath $Path -Value $Line -Encoding UTF8
    }
    catch {
        $details = Format-ErrorDetails -ErrorRecord $_ -Context ("Write-DailyLogLine failed for '{0}'" -f $Path)
        throw (New-Object System.Exception($details, $_.Exception))
    }
}

function Write-DayRollover {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)]$State,
        [Parameter(Mandatory)][string]$EndedDate
    )

    try {
        $summaryPath = Get-SummaryPath -LogDirectory $Config.LogDirectory
        Ensure-SummaryHeader -Path $summaryPath

        $durationText = Format-Duration -Seconds $State.UnlockedSecondsToday
        # InvariantCulture for UnlockedSeconds; ';' separator (Excel / EU locales).
        $inv = [System.Globalization.CultureInfo]::InvariantCulture
        $row = [string]::Format(
            $inv,
            '{0};{1:F0};{2};{3}',
            $EndedDate,
            $State.UnlockedSecondsToday,
            $durationText,
            $Config.TargetUsername)
        Add-Content -LiteralPath $summaryPath -Value $row -Encoding UTF8

        $dailyPath = Get-DailyLogPath -LogDirectory $Config.LogDirectory -Date ([datetime]::ParseExact($EndedDate, 'yyyy-MM-dd', $null))
        Write-DailyLogLine -Path $dailyPath -Line (
            '{0:yyyy-MM-dd HH:mm:ss} | DAY_TOTAL | unlocked={1}' -f `
                (Get-Date), $durationText
        )
    }
    catch {
        $details = Format-ErrorDetails -ErrorRecord $_ -Context (
            "Write-DayRollover failed; endedDate='{0}'; logDir='{1}'" -f $EndedDate, $Config.LogDirectory)
        throw (New-Object System.Exception($details, $_.Exception))
    }
}

# --- single-instance guard (survives scheduled-task restart after updates) ---
$script:InstanceMutex = $null
try {
    $createdNew = $false
    $script:InstanceMutex = New-Object System.Threading.Mutex(
        $false,
        'Global\LoginTimeLogger.Monitor',
        [ref]$createdNew)
    # Wait briefly so a restarting instance can exit and release the mutex.
    if (-not $script:InstanceMutex.WaitOne(15000, $false)) {
        Write-Host 'Another LoginTimeLogger instance is already running; exiting.'
        exit 0
    }
    # Allow Administrators + SYSTEM to open the Global mutex so Status.ps1 (elevated)
    # can probe it. Default SYSTEM-created DACLs often deny other admins (access denied).
    # Refresh after acquire so a task restart repairs an older restrictive ACL.
    try {
        if ($script:InstanceMutex.PSObject.Methods.Name -contains 'SetAccessControl') {
            $mutexSecurity = New-Object System.Security.AccessControl.MutexSecurity
            $mutexRights = [System.Security.AccessControl.MutexRights]::FullControl
            foreach ($sidValue in @('S-1-5-18', 'S-1-5-32-544')) {
                $sid = New-Object System.Security.Principal.SecurityIdentifier($sidValue)
                $mutexSecurity.AddAccessRule((New-Object System.Security.AccessControl.MutexAccessRule(
                            $sid, $mutexRights, [System.Security.AccessControl.AccessControlType]::Allow)))
            }
            $script:InstanceMutex.SetAccessControl($mutexSecurity)
        }
    }
    catch {
        Write-Host ("WARNING: could not set monitor mutex ACL (Status may not see it): {0}" -f $_.Exception.Message)
    }
}
catch {
    $null = Write-FatalError -ErrorRecord $_ -Context 'LoginTimeLogger could not acquire instance mutex' `
        -Source 'LoginTimeLogger'
}

# --- main ---
try {
    $config = Get-Config -Path $ConfigPath
    $null = Initialize-ErrorLog -AdministratorProfile $config.AdministratorProfile
    Write-Host ("Error log file: {0}" -f (Get-ErrorLogPath))

    $updateHelper = Join-Path $scriptDir 'Update-Check.ps1'
    if (-not (Test-Path -LiteralPath $updateHelper)) {
        throw "Update-Check.ps1 missing at '$updateHelper'."
    }
    . $updateHelper

    $scpHelper = Join-Path $scriptDir 'Scp-OnLock.ps1'
    if (-not (Test-Path -LiteralPath $scpHelper)) {
        throw "Scp-OnLock.ps1 missing at '$scpHelper'."
    }
    . $scpHelper

    $lockSignalLauncherHelper = Join-Path $scriptDir 'LockSignalLauncher.ps1'
    if (Test-Path -LiteralPath $lockSignalLauncherHelper) {
        . $lockSignalLauncherHelper
    }

    $csPath = Join-Path $scriptDir 'SessionQuery.cs'
    Import-SessionQueryType -SourcePath $csPath
    if (-not [string]::IsNullOrWhiteSpace([string]$config.LockSignalPath)) {
        [SessionQuery]::LockSignalPath = [string]$config.LockSignalPath
    }

    Initialize-SecureLogDirectory -Directory $config.LogDirectory `
        -TargetUsername $config.TargetUsername `
        -AdministratorProfile $config.AdministratorProfile `
        -AdminUsername $config.AdminUsername

    $adminAppDirectory = Join-Path $config.AdministratorProfile 'LoginTimeLogger'
    Initialize-SecureLogDirectory -Directory $adminAppDirectory `
        -TargetUsername $config.TargetUsername `
        -AdministratorProfile $config.AdministratorProfile `
        -AdminUsername $config.AdminUsername
    Initialize-SecureSshDirectory `
        -Directory (Join-Path $adminAppDirectory 'ssh') `
        -AdministratorProfile $config.AdministratorProfile `
        -AdminUsername $config.AdminUsername
    Initialize-SecureInstallRoot `
        -InstallRoot (Join-Path $env:ProgramFiles 'LoginTimeLogger') `
        -TargetUsername $config.TargetUsername `
        -AdministratorProfile $config.AdministratorProfile `
        -AdminUsername $config.AdminUsername

    $script:ServiceLogDirectory = [string]$config.LogDirectory
    $script:DebugLogPath = Join-Path $config.LogDirectory 'debug.log'
    Write-DebugLog -Source 'LoginTimeLogger' -Message (
        "monitor start; DebugLogPath={0}; ServiceLogPath={1}; TargetUsername={2}" -f `
            $script:DebugLogPath, (Get-ServiceLogPath -LogDirectory $script:ServiceLogDirectory), $config.TargetUsername)
    $summaryPath = Get-SummaryPath -LogDirectory $config.LogDirectory
    try {
        if (Repair-UnlockedTimeSummaryCsv -Path $summaryPath) {
            Write-LoggerEvent ("Repaired locale-broken rows in summary CSV: {0}" -f $summaryPath)
        }
    }
    catch {
        Write-LoggerEvent -Level WARN -Message (
            "Summary CSV repair skipped: {0}" -f $_.Exception.Message)
    }
    $statePath = Get-StatePath -LogDirectory $config.LogDirectory
    $state = ConvertTo-LoggerStateObject `
        -State (Read-State -Path $statePath -UnlockQuotaMinutes ([int]$config.UnlockQuotaMinutes)) `
        -UnlockQuotaMinutes ([int]$config.UnlockQuotaMinutes)

    $installedSrc = Join-Path $env:ProgramFiles 'LoginTimeLogger\src'
    if ([string]::Equals($scriptDir, $installedSrc, [System.StringComparison]::OrdinalIgnoreCase)) {
        $installRoot = Join-Path $env:ProgramFiles 'LoginTimeLogger'
    }
    else {
        # Dev/fallback: parent of src/
        $installRoot = Split-Path -Parent $scriptDir
    }
    $script:InstallRoot = $installRoot

    Write-LoggerEvent ("LoginTimeLogger started. TargetUser={0}; LogDir={1}; Poll={2}s; Config={3}; ErrorLog={4}; UpdateEnabled={5}; ScpOnLock={6}; LockSignal={7}; UnlockQuota={8}/{9}m/{10}s/minBreak={11}m" -f `
            $config.TargetUsername, $config.LogDirectory, $config.PollIntervalSeconds, $config.ConfigPath, (Get-ErrorLogPath), $config.UpdateEnabled, $config.ScpOnLockEnabled, $config.LockSignalPath, $config.UnlockQuotaEnabled, $config.UnlockQuotaMinutes, $config.UnlockQuotaWarnSeconds, $config.UnlockQuotaMinBreakMinutes)

    # If the interactive lock-signal watcher died (common after PF ACL Deny on the
    # old Program Files VBS path), ask Task Scheduler to start it again.
    if (Get-Command Start-LockSignalTaskIfStale -ErrorAction SilentlyContinue) {
        try {
            if (Start-LockSignalTaskIfStale -SignalPath ([string]$config.LockSignalPath)) {
                Write-LoggerEvent 'Started LoginTimeLoggerLockSignal (lock-signal.json was stale/missing).'
            }
        }
        catch {
            Write-LoggerEvent -Level WARN -Message (
                "Lock-signal stale start skipped: {0}" -f $_.Exception.Message)
        }
    }

    # Pre-stage break/unlock UI under Public so the first remote "break" does not
    # race CreateProcessAsUser against a missing user-readable copy.
    try {
        $warnSrc = Join-Path $scriptDir 'Show-UnlockQuotaWarning.ps1'
        if (Test-Path -LiteralPath $warnSrc) {
            $staged = Publish-UnlockQuotaWarningForUserLaunch -SourceScriptPath $warnSrc -Config $config
            if (-not [string]::IsNullOrWhiteSpace($staged)) {
                Write-LoggerEvent ("Staged unlock/break UI for user launch: {0}" -f $staged)
            }
            else {
                Write-LoggerEvent -Level WARN -Message (
                    "Could not pre-stage unlock/break UI from '{0}'." -f $warnSrc)
            }
        }
        $hibSrc = Join-Path $scriptDir 'Show-HibernateWarning.ps1'
        if (Test-Path -LiteralPath $hibSrc) {
            $stagedHib = Publish-UnlockQuotaWarningForUserLaunch `
                -SourceScriptPath $hibSrc `
                -Config $config `
                -DestFileName 'Show-HibernateWarning.ps1'
            if (-not [string]::IsNullOrWhiteSpace($stagedHib)) {
                Write-LoggerEvent ("Staged hibernate warning UI for user launch: {0}" -f $stagedHib)
            }
        }
    }
    catch {
        Write-LoggerEvent -Level WARN -Message (
            "Unlock/break UI pre-stage skipped: {0}" -f $_.Exception.Message)
    }

    # Replay scheduled hibernate HH:MM from state.json (survives update/restart).
    try {
        if ($null -ne $state.PendingHibernateAfterSeconds) {
            $script:PendingHibernateAfterSeconds = [double]$state.PendingHibernateAfterSeconds
            Write-LoggerEvent (
                ("Pending hibernate from state.json: cumulative_today >= {0}." -f `
                    (Format-HibernateThresholdHhMmLocal -Seconds $script:PendingHibernateAfterSeconds)))
        }
    }
    catch { }

    # Replay set-break pending from state.json (survives update/restart).
    if ($null -ne $state.PendingUnlockQuotaEnabled -and
        (Get-Command Apply-PendingUnlockQuotaEnabled -ErrorAction SilentlyContinue)) {
        try {
            $startupDaily = Get-DailyLogPath -LogDirectory $config.LogDirectory -Date (Get-Date)
            $appliedStartup = Apply-PendingUnlockQuotaEnabled `
                -State $state `
                -Config $config `
                -DailyLogPath $startupDaily
            $state = $appliedStartup.State
            $config = $appliedStartup.Config
            Write-LoggerEvent (
                "Applied PendingUnlockQuotaEnabled from state.json on startup (UnlockQuotaEnabled={0})." -f `
                    $(if ($config.UnlockQuotaEnabled) { 'true' } else { 'false' }))
        }
        catch {
            Write-LoggerEvent -Level WARN -Message (
                "Startup PendingUnlockQuotaEnabled apply failed: {0}" -f $_.Exception.Message)
        }
    }

    # Persist InstalledCommitSha into state.json on startup (and every later Write-State).
    Write-State -Path $statePath -State $state
    $state = ConvertTo-LoggerStateObject `
        -State (Read-State -Path $statePath -UnlockQuotaMinutes ([int]$config.UnlockQuotaMinutes)) `
        -UnlockQuotaMinutes ([int]$config.UnlockQuotaMinutes)
}
catch {
    $null = Write-FatalError -ErrorRecord $_ -Context 'LoginTimeLogger startup failed' -Source 'LoginTimeLogger'
}

$lastPollUtc = [datetime]::UtcNow
$script:LastPollErrorKey = $null
$script:LastPollErrorUtc = [datetime]::MinValue
# After a failed unlock-quota lock, wait before showing the dialog again
# (otherwise a 5s poll would re-popup every cycle while the bucket stalls).
$script:UnlockQuotaRetryAfterUtc = [datetime]::MinValue
# BHistory SCP every 5 min; daily unlocked-time + commands every 1 min.
# Start BH clock at now so the first poll does not pile BH on top of 1-min SCPs.
$script:LastBHistoryScpUtc = [datetime]::UtcNow
$script:LastScpDailyLogUtc = [datetime]::MinValue
$script:LastScpCommandsUtc = [datetime]::MinValue
$script:LastBHistorySourceWriteUtc = [datetime]::MinValue
$script:LastBHistoryScpSucceeded = $false
$script:LastBHistoryMissingWarnUtc = [datetime]::MinValue

while ($true) {
    try {
        $nowLocal = Get-Date
        $nowUtc = [datetime]::UtcNow
        $today = $nowLocal.ToString('yyyy-MM-dd')

        # Re-wrap every poll so a polluted/partial $state cannot throw
        # PropertyNotFoundStrict on .Date under Set-StrictMode.
        $state = ConvertTo-LoggerStateObject -State $state `
            -UnlockQuotaMinutes ([int]$config.UnlockQuotaMinutes)

        $rolledOver = $false
        if ($state.Date -ne $today) {
            $rolledOver = $true
            if ($state.UnlockedSecondsToday -gt 0 -or $state.LastUnlocked) {
                Write-DayRollover -Config $config -State $state -EndedDate $state.Date
            }
            # Every rollover, also after a day with no unlocked time.
            if (-not [string]::IsNullOrWhiteSpace([string]$state.Date)) {
                Write-PreviousDayDate -Config $config -EndedDate ([string]$state.Date)
            }
            # Reset day counters; keep session/lock tracking and in-progress min-break.
            # ForcedBreakDisabledDate is day-scoped (cleared unless it is already
            # dated today). LastUnlocked stays so we do not invent a lock->unlock
            # transition at midnight.
            $pendingUqRoll = $null
            try { $pendingUqRoll = $state.PendingUnlockQuotaEnabled } catch { $pendingUqRoll = $null }
            $disabledRoll = ''
            if ([string]$state.ForcedBreakDisabledDate -eq $today) {
                $disabledRoll = $today
            }
            # Day-scoped: drop scheduled hibernate (threshold is vs today's cumulative).
            $script:PendingHibernateAfterSeconds = $null
            $state = New-LoggerStateFrom -State $state -Set @{
                Date                         = $today
                UnlockedSecondsToday         = 0
                LastUnlockQuotaBucket        = 0
                ForcedBreakDisabledDate      = $disabledRoll
                PendingUnlockQuotaEnabled    = $pendingUqRoll
                PendingHibernateAfterSeconds = $null
                PendingHibernateWarnShown    = $false
            }
            # Persist the rollover now: the commands exchange later in this poll
            # edits state.json directly (disable-break, hibernate HH:MM, ...) and
            # an update/restart may follow before the next Write-State.
            Write-State -Path $statePath -State $state
        }

        # disable-unlocking is day-scoped: re-enable the target account on the
        # first poll of a later day (also after resume/reboot into a new day).
        $unlockingDay = [string]$state.UnlockingDisabledDate
        if (-not [string]::IsNullOrWhiteSpace($unlockingDay) -and $unlockingDay -ne $today -and
            (Get-Command Set-TargetUserUnlockingEnabled -ErrorAction SilentlyContinue)) {
            $unl = $null
            try {
                $unl = Set-TargetUserUnlockingEnabled -Config $config -Enabled $true `
                    -Reason ('day_rollover; was_disabled_for={0}' -f $unlockingDay)
            }
            catch {
                $unl = @{ Ok = $false; Changed = $false; Detail = $_.Exception.Message }
            }
            if ([bool]$unl.Ok) {
                $state = New-LoggerStateFrom -State $state -Set @{ UnlockingDisabledDate = '' }
                Write-State -Path $statePath -State $state
                Write-LoggerEvent ("disable-unlocking for {0} expired: {1}." -f $unlockingDay, $unl.Detail)
                $script:UnlockingReenableFailLogged = $false
            }
            elseif (-not [bool]$script:UnlockingReenableFailLogged) {
                # Retried every poll; logged once so a persistent failure does not spam.
                Write-LoggerEvent -Level WARN -Message (
                    "disable-unlocking for {0} expired but re-enabling failed (retrying each poll): {1}" -f `
                        $unlockingDay, $unl.Detail)
                $script:UnlockingReenableFailLogged = $true
            }
        }

        # Upload the ended day's logs now; failures retry on the 1-minute cycle.
        if ($rolledOver) {
            try {
                Invoke-PreviousDayLogsUploadIfPending -Config $config
            }
            catch {
                $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'ScpDayLogs' -Context (
                    'Unexpected previous-day logs upload failure')
            }
        }

        # Daily (or postponed) self-update against GitHub tip. Runs after the day
        # rollover and the unlocking re-enable: on a due day it also runs the
        # DNS/DoH/VPN/SCP-Allow reconciles (~2 min), which must not keep the
        # target account disabled after a resume into a new day.
        try {
            Invoke-LoginTimeLoggerUpdateCheck -Config $config -InstallRoot $installRoot -AdminAppDirectory $adminAppDirectory
        }
        catch {
            $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'UpdateCheck' -Context 'Unexpected update-check failure'
        }
        # Re-read the clock so the lock/quota logic below does not use a time from
        # before the update check. Across midnight keep the old values: $today and
        # $state.Date stay consistent and the next poll does the rollover.
        $afterUpdateLocal = Get-Date
        if ($afterUpdateLocal.ToString('yyyy-MM-dd') -eq $today) {
            $nowLocal = $afterUpdateLocal
            $nowUtc = [datetime]::UtcNow
        }

        $wallElapsed = ($nowUtc - $lastPollUtc).TotalSeconds
        if ($wallElapsed -lt 0) {
            $wallElapsed = 0
        }
        $elapsed = $wallElapsed
        # Cap delta so sleep/hibernate gaps are not counted as unlocked time.
        $maxCredit = [Math]::Max($config.PollIntervalSeconds * 2, 15)
        if ($elapsed -gt $maxCredit) {
            $elapsed = $config.PollIntervalSeconds
        }

        try {
            $unlocked = [SessionQuery]::IsUserUnlocked($config.TargetUsername)
        }
        catch {
            $sessionLastError = $null
            try { $sessionLastError = [SessionQuery]::LastError } catch { $sessionLastError = '(unavailable)' }
            $details = Format-ErrorDetails -ErrorRecord $_ -Context (
                "SessionQuery.IsUserUnlocked failed; target='{0}'; SessionQuery.LastError='{1}'" -f `
                    $config.TargetUsername, $sessionLastError)
            throw (New-Object System.Exception($details, $_.Exception))
        }

        $dailyPath = Get-DailyLogPath -LogDirectory $config.LogDirectory -Date $nowLocal

        $forcedBreakDisabled = Test-ForcedBreakDisabledToday -State $state -Today $today
        $breakRemain = Get-ForcedBreakRemainingSeconds -State $state
        if ($forcedBreakDisabled -and $breakRemain -gt 0) {
            $breakRemain = 0.0
            $state = New-LoggerStateFrom -State $state -Set @{
                ForcedBreakRemainingSeconds = 0
            }
        }
        $inMinBreak = (-not $forcedBreakDisabled -and $breakRemain -gt 0)

        $warnScript = Join-Path $scriptDir 'Show-UnlockQuotaWarning.ps1'
        $minBreakMinutes = 5
        try {
            if ($null -ne $config.UnlockQuotaMinBreakMinutes -and
                [int]$config.UnlockQuotaMinBreakMinutes -gt 0) {
                $minBreakMinutes = [int]$config.UnlockQuotaMinBreakMinutes
            }
        }
        catch { $minBreakMinutes = 5 }

        # Break postponed by Postpone-Break.ps1: no forced breaks until the deadline,
        # then restart a full UnlockQuotaMinBreakMinutes break.
        $breakPostponed = $false
        $postponedUntilText = [string]$state.ForcedBreakPostponedUntilUtc
        if (-not [string]::IsNullOrWhiteSpace($postponedUntilText)) {
            $postponedUntilUtc = $null
            try {
                $postponedUntilUtc = [datetime]::Parse($postponedUntilText, $null,
                    [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
            }
            catch { $postponedUntilUtc = $null }

            if ($null -ne $postponedUntilUtc -and $nowUtc -lt $postponedUntilUtc) {
                $breakPostponed = $true
            }
            elseif ($null -eq $postponedUntilUtc -or $forcedBreakDisabled -or -not $config.UnlockQuotaEnabled) {
                $state = New-LoggerStateFrom -State $state -Set @{
                    ForcedBreakPostponedUntilUtc = $null
                }
                Write-State -Path $statePath -State $state
            }
            else {
                $minecraftGuard = Invoke-MinecraftForcedBreakGuard -Config $config -State $state `
                    -Today $today -DailyLogPath $dailyPath -StatePath $statePath
                $state = $minecraftGuard.State
                if ($minecraftGuard.Disabled) {
                    $forcedBreakDisabled = $true
                }
                else {
                    $breakRemain = [double]($minBreakMinutes * 60)
                    $resumeBucket = [int]$state.LastUnlockQuotaBucket
                    if ([int]$config.UnlockQuotaMinutes -gt 0) {
                        $resumeBucket = [Math]::Max($resumeBucket, [int][Math]::Floor(
                                $state.UnlockedSecondsToday / [double]([int]$config.UnlockQuotaMinutes * 60)))
                    }
                    $state = New-LoggerStateFrom -State $state -Set @{
                        ForcedBreakPostponedUntilUtc = $null
                        ForcedBreakRemainingSeconds  = $breakRemain
                        LastUnlockQuotaBucket        = $resumeBucket
                    }
                    $script:UnlockQuotaRetryAfterUtc = [datetime]::MinValue
                    $resumeLine = ('{0:yyyy-MM-dd HH:mm:ss} | BREAK_RESUMED | cumulative_today={1} | min_break={2}' -f `
                            $nowLocal, (Format-Duration $state.UnlockedSecondsToday), (Format-Duration $breakRemain))
                    try { Write-DailyLogLine -Path $dailyPath -Line $resumeLine } catch { }
                    Write-LoggerEvent (
                        "Unlock-quota: postponed break started ({0} min required)." -f $minBreakMinutes)
                    Write-State -Path $statePath -State $state
                    $inMinBreak = $true
                }
            }
        }
        if ($breakPostponed) {
            $inMinBreak = $false
        }

        if ($inMinBreak) {
            # Require actual locked time: countdown only while locked; re-lock if awake.
            # Exception: if locked time in the rolling UnlockQuotaMinutes window already
            # meets UnlockQuotaMinBreakMinutes, clear the min-break and do not re-show
            # the dialog (same rule as UNLOCK_QUOTA_SKIPPED at quota fire).
            $minBreakSeconds = [double]($minBreakMinutes * 60)
            $quotaWindowSecondsForBreak = 3600.0
            if ($null -ne $config.UnlockQuotaMinutes -and [int]$config.UnlockQuotaMinutes -gt 0) {
                $quotaWindowSecondsForBreak = [double]([int]$config.UnlockQuotaMinutes * 60)
            }
            $lockedInQuotaWindowForBreak = Get-LockedSecondsInWindow -State $state `
                -NowUtc $nowUtc -WindowSeconds $quotaWindowSecondsForBreak

            if ($unlocked) {
                if ($lockedInQuotaWindowForBreak -ge $minBreakSeconds) {
                    $state = New-LoggerStateFrom -State $state -Set @{
                        ForcedBreakRemainingSeconds = 0
                    }
                    $script:UnlockQuotaRetryAfterUtc = [datetime]::MinValue
                    Write-LoggerEvent (
                        ("Unlock-quota: min break cleared on unlock " +
                            "(locked {0} in last {1} min >= {2} min); no re-prompt.") -f `
                            (Format-Duration $lockedInQuotaWindowForBreak),
                        [int]($quotaWindowSecondsForBreak / 60.0),
                        $minBreakMinutes)
                    Write-State -Path $statePath -State $state
                }
                elseif ([datetime]::UtcNow -ge $script:UnlockQuotaRetryAfterUtc) {
                    $launched = $false
                    try {
                        $remainMin = [Math]::Max(1, [int][Math]::Ceiling($breakRemain / 60.0))
                        $launched = [bool](Invoke-UnlockQuotaWarningAndLock `
                                -Config $config `
                                -WarningScriptPath $warnScript `
                                -ElapsedMinutes $remainMin `
                                -UnlockedSeconds ([double]$state.UnlockedSecondsToday))
                    }
                    catch {
                        $launched = $false
                        $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'UnlockQuota' -Context (
                            'Min-break re-lock launch failed')
                    }
                    if ($launched) {
                        $script:UnlockQuotaRetryAfterUtc = [datetime]::MinValue
                        Write-State -Path $statePath -State $state
                    }
                    else {
                        $script:UnlockQuotaRetryAfterUtc = [datetime]::UtcNow.AddSeconds(60)
                    }
                }
            }
            else {
                # Count real locked wall time (sleep/hibernate still counts as rest).
                $breakRemain = [Math]::Max(0.0, $breakRemain - $wallElapsed)
                # Also finish early when the rolling locked window already meets min break
                # (e.g. prior rests in the same UnlockQuotaMinutes window).
                if ($lockedInQuotaWindowForBreak -ge $minBreakSeconds) {
                    $breakRemain = 0.0
                }
                $state = New-LoggerStateFrom -State $state -Set @{
                    ForcedBreakRemainingSeconds = $breakRemain
                }
                if ($breakRemain -le 0) {
                    Write-LoggerEvent (
                        "Unlock-quota: min break satisfied ({0} min locked)." -f $minBreakMinutes)
                }
            }
        }
        elseif ($unlocked) {
            $state.UnlockedSecondsToday += $elapsed

            if ($config.UnlockQuotaEnabled -and [int]$config.UnlockQuotaMinutes -gt 0 -and
                -not $forcedBreakDisabled -and -not $breakPostponed) {
                $quotaSeconds = [double]([int]$config.UnlockQuotaMinutes * 60)
                $newBucket = [int][Math]::Floor($state.UnlockedSecondsToday / $quotaSeconds)
                # At most one warning/lock per poll. Catch up the bucket only after a
                # successful in-session lock (avoids parallel dialogs after sleep and
                # retries when CreateProcessAsUser / LockWorkStation fails).
                if ($newBucket -gt [int]$state.LastUnlockQuotaBucket -and
                    [datetime]::UtcNow -ge $script:UnlockQuotaRetryAfterUtc) {
                    $elapsedMinutes = [int]($newBucket * [int]$config.UnlockQuotaMinutes)
                    $quotaWindowSeconds = [double]([int]$config.UnlockQuotaMinutes * 60)
                    $lockedInQuotaWindow = Get-LockedSecondsInWindow -State $state -NowUtc $nowUtc `
                        -WindowSeconds $quotaWindowSeconds
                    $minBreakSeconds = [double]($minBreakMinutes * 60)
                    if ($lockedInQuotaWindow -ge $minBreakSeconds) {
                        # Already rested enough in the last UnlockQuotaMinutes; skip forced break.
                        $state = New-LoggerStateFrom -State $state -Set @{
                            LastUnlockQuotaBucket = $newBucket
                        }
                        $script:UnlockQuotaRetryAfterUtc = [datetime]::MinValue
                        $skipLine = ('{0:yyyy-MM-dd HH:mm:ss} | UNLOCK_QUOTA_SKIPPED | ' +
                            'cumulative_today={1} | locked_last_quota={2} | quota_min={3} | min_break={4}') -f `
                            $nowLocal,
                        (Format-Duration $state.UnlockedSecondsToday),
                        (Format-Duration $lockedInQuotaWindow),
                        [int]$config.UnlockQuotaMinutes,
                        (Format-Duration $minBreakSeconds)
                        try { Write-DailyLogLine -Path $dailyPath -Line $skipLine } catch { }
                        Write-LoggerEvent (
                            ("Unlock-quota: skipped break (locked {0} in last {1} min >= {2} min)." -f `
                                (Format-Duration $lockedInQuotaWindow),
                            [int]$config.UnlockQuotaMinutes,
                            $minBreakMinutes))
                        Write-State -Path $statePath -State $state
                    }
                    else {
                        $minecraftGuard = Invoke-MinecraftForcedBreakGuard -Config $config -State $state `
                            -Today $today -DailyLogPath $dailyPath -StatePath $statePath
                        $state = $minecraftGuard.State
                        if ($minecraftGuard.Disabled) {
                            $forcedBreakDisabled = $true
                            $state = New-LoggerStateFrom -State $state -Set @{
                                LastUnlockQuotaBucket = $newBucket
                            }
                            Write-State -Path $statePath -State $state
                        }
                        else {
                            $launched = $false
                            try {
                                $launched = [bool](Invoke-UnlockQuotaWarningAndLock `
                                        -Config $config `
                                        -WarningScriptPath $warnScript `
                                        -ElapsedMinutes $elapsedMinutes `
                                        -UnlockedSeconds ([double]$state.UnlockedSecondsToday))
                            }
                            catch {
                                $launched = $false
                                $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'UnlockQuota' -Context (
                                    'Unlock-quota warning/lock launch failed')
                            }
                            if ($launched) {
                                $breakRemain = [double]($minBreakMinutes * 60)
                                $state = New-LoggerStateFrom -State $state -Set @{
                                    LastUnlockQuotaBucket       = $newBucket
                                    ForcedBreakRemainingSeconds = $breakRemain
                                }
                                $script:UnlockQuotaRetryAfterUtc = [datetime]::MinValue
                                Write-LoggerEvent (
                                    "Unlock-quota: min locked break started ({0} min required)." -f `
                                        $minBreakMinutes)
                                Write-State -Path $statePath -State $state
                            }
                            else {
                                $script:UnlockQuotaRetryAfterUtc = [datetime]::UtcNow.AddSeconds(60)
                            }
                        }
                    }
                }
            }
        }

        if ($unlocked -ne $state.LastUnlocked) {
            $retainSec = 7200.0
            if ($null -ne $config.UnlockQuotaMinutes -and [int]$config.UnlockQuotaMinutes -gt 0) {
                $retainSec = [Math]::Max(7200.0, [double]([int]$config.UnlockQuotaMinutes * 60))
            }
            $state = Update-StateLockTracking -State $state -Unlocked $unlocked -NowUtc $nowUtc `
                -RetainSeconds $retainSec
            $eventName = if ($unlocked) { 'UNLOCKED_ACTIVE' } else { 'LOCKED_OR_AWAY' }
            $lockSource = '(unknown)'
            $wtsFlags = -1
            try { $lockSource = [SessionQuery]::LastLockSource } catch { }
            try { $wtsFlags = [SessionQuery]::LastWtsSessionFlags } catch { }
            $line = '{0:yyyy-MM-dd HH:mm:ss} | {1} | cumulative_today={2} | LockSource={3} | WtsFlags={4}' -f `
                $nowLocal, $eventName, (Format-Duration $state.UnlockedSecondsToday), $lockSource, $wtsFlags
            Write-DailyLogLine -Path $dailyPath -Line $line
            Write-LoggerEvent $line
            $state.LastTransitionUtc = $nowUtc.ToString('o')
            $state.LastUnlocked = $unlocked

            # On lock (or leaving unlocked-active), push today's time log + error log via scp.
            if (-not $unlocked) {
                Write-State -Path $statePath -State $state
                try {
                    Invoke-ScpLogCopyOnLock `
                        -Config $config `
                        -TimeLogPath $dailyPath `
                        -ErrorLogPath (Get-ErrorLogPath)
                }
                catch {
                    $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'ScpOnLock' -Context 'Unexpected SCP-on-lock failure'
                }
            }
        }

        # --- Every 1 minute: non-LAN IP, lock-signal, heartbeat, SCP ping, daily SCP ---
        $ranOneMinuteScp = $false
        $dailyIntervalMin = [int]$script:ScpDailyLogIntervalMinutes
        if ($dailyIntervalMin -le 0) { $dailyIntervalMin = 1 }
        $dueDaily = ($nowUtc - $script:LastScpDailyLogUtc).TotalMinutes -ge $dailyIntervalMin
        if ($dueDaily) {
            $script:LastScpDailyLogUtc = $nowUtc

            # 1) First: if primary IPv4 is not 192.168.*, email then hibernate.
            try {
                if (Get-Command Invoke-NonLanIpHibernateGuard -ErrorAction SilentlyContinue) {
                    $ipGuard = Invoke-NonLanIpHibernateGuard `
                        -Config $config `
                        -DailyLogPath $dailyPath
                    if ([bool]$ipGuard.Hibernating) {
                        Write-State -Path $statePath -State $state
                        $lastPollUtc = $nowUtc
                        continue
                    }
                }
            }
            catch {
                $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'NonLanIp' -Context (
                    'Unexpected non-LAN IP guard failure')
            }

            if (Get-Command Start-LockSignalTaskIfStale -ErrorAction SilentlyContinue) {
                try {
                    if (Start-LockSignalTaskIfStale -SignalPath ([string]$config.LockSignalPath)) {
                        Write-LoggerEvent -Level WARN -Message (
                            'Restarted LoginTimeLoggerLockSignal (lock-signal.json was stale/missing).')
                    }
                }
                catch { }
            }
            $hb = '{0:yyyy-MM-dd HH:mm:ss} | HEARTBEAT | cumulative_today={1} | unlocked={2}' -f `
                $nowLocal, (Format-Duration $state.UnlockedSecondsToday), $unlocked
            Write-DailyLogLine -Path $dailyPath -Line $hb

            # Before daily upload: ICMP ping ScpHost; email on failure with 1/2/4/8… backoff.
            try {
                if (Get-Command Invoke-ScpHostPingGuard -ErrorAction SilentlyContinue) {
                    $null = Invoke-ScpHostPingGuard `
                        -Config $config `
                        -DailyLogPath $dailyPath
                }
            }
            catch {
                $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'ScpPing' -Context (
                    'Unexpected SCP host ping guard failure')
            }

            $dailyOkBefore = $script:LastScpDailyOkUtc
            try {
                if (Get-Command Invoke-ScpDailyUnlockedTimeCopy -ErrorAction SilentlyContinue) {
                    Invoke-ScpDailyUnlockedTimeCopy -Config $config
                    $ranOneMinuteScp = $true
                }
            }
            catch {
                $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'ScpDaily' -Context (
                    'Unexpected SCP daily unlocked-time failure')
            }

            # Retry a previous-day upload that failed at rollover (no-op once done).
            # Skipped on the rollover poll itself (it already tried) and unless the
            # day-log upload above just succeeded: failed connects block the poll
            # loop, and blocked time is not credited as unlocked time.
            $dailyOkNow = ($null -ne $script:LastScpDailyOkUtc) -and
                ($null -eq $dailyOkBefore -or $script:LastScpDailyOkUtc -gt $dailyOkBefore)
            if (-not $rolledOver -and $dailyOkNow) {
                try {
                    Invoke-PreviousDayLogsUploadIfPending -Config $config
                }
                catch {
                    $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'ScpDayLogs' -Context (
                        'Unexpected previous-day logs upload failure')
                }
            }
        }

        # Remote commands.txt: same OpenSSH scp path, 1-minute timer.
        $commandsIntervalMin = [int]$script:ScpCommandsIntervalMinutes
        if ($commandsIntervalMin -le 0) {
            $commandsIntervalMin = 1
        }
        $dueCommands = ($nowUtc - $script:LastScpCommandsUtc).TotalMinutes -ge $commandsIntervalMin
        if ($dueCommands) {
            $script:LastScpCommandsUtc = $nowUtc
            # Brief gap after daily SCP so sshd MaxStartups can cool down.
            if ($ranOneMinuteScp) {
                Start-Sleep -Seconds 3
            }
            try {
                if ((Get-Command Test-ScpEndpointConfigured -ErrorAction SilentlyContinue) -and
                    (Get-Command Invoke-ScpCommandsFileExchange -ErrorAction SilentlyContinue) -and
                    (Test-ScpEndpointConfigured -Config $config)) {
                    $scpExeCmd = Find-ScpExecutable
                    if (-not [string]::IsNullOrWhiteSpace($scpExeCmd)) {
                        Invoke-ScpCommandsFileExchange -Config $config -ScpExe $scpExeCmd
                        $ranOneMinuteScp = $true
                    }
                }
            }
            catch {
                $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'ScpCommands' -Context (
                    'Unexpected SCP commands.txt exchange failure')
            }
            # Remote commands.txt "reset-time [[+|-]TIME]" — apply to live state this poll.
            if (Get-Command Apply-PendingCumulativeResets -ErrorAction SilentlyContinue) {
                try {
                    $state = Apply-PendingCumulativeResets -State $state -Config $config
                    $state = ConvertTo-LoggerStateObject -State $state `
                        -UnlockQuotaMinutes ([int]$config.UnlockQuotaMinutes)
                }
                catch {
                    $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'ScpCommands' -Context (
                        'Apply-PendingCumulativeResets failed')
                }
            }
        }

        # Remote commands.txt "disable-break" — every poll once queued.
        $disableBreakPending = $false
        try { $disableBreakPending = [bool]$script:PendingDisableForcedBreak } catch { $disableBreakPending = $false }
        if ($disableBreakPending -and (Get-Command Apply-PendingDisableForcedBreak -ErrorAction SilentlyContinue)) {
            try {
                $state = Apply-PendingDisableForcedBreak `
                    -State $state `
                    -Today $today `
                    -DailyLogPath $dailyPath
                Write-State -Path $statePath -State $state
            }
            catch {
                $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'ScpCommands' -Context (
                    'Apply-PendingDisableForcedBreak failed')
            }
        }

        # Remote commands.txt "enable-break" — undo today's disable-break.
        $enableBreakPending = $false
        try { $enableBreakPending = [bool]$script:PendingEnableForcedBreak } catch { $enableBreakPending = $false }
        if ($enableBreakPending) {
            try {
                $state = Apply-PendingEnableForcedBreak `
                    -State $state `
                    -Config $config `
                    -DailyLogPath $dailyPath
                Write-State -Path $statePath -State $state
            }
            catch {
                $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'ScpCommands' -Context (
                    'Apply-PendingEnableForcedBreak failed')
            }
        }

        # Remote commands.txt "disable-unlocking" / "enable-unlocking" — sync live
        # state with the day already saved to state.json during the exchange.
        if ($null -ne $script:PendingUnlockingDisabledDate) {
            $state = New-LoggerStateFrom -State $state -Set @{
                UnlockingDisabledDate = [string]$script:PendingUnlockingDisabledDate
            }
            $script:PendingUnlockingDisabledDate = $null
            Write-State -Path $statePath -State $state
        }

        # Remote commands.txt "set-break [t|f]" — config.json write + clear state pending.
        $uqPending = ($null -ne $script:PendingUnlockQuotaEnabled)
        if (-not $uqPending) {
            try { $uqPending = ($null -ne $state.PendingUnlockQuotaEnabled) } catch { $uqPending = $false }
        }
        if ($uqPending -and (Get-Command Apply-PendingUnlockQuotaEnabled -ErrorAction SilentlyContinue)) {
            try {
                $applied = Apply-PendingUnlockQuotaEnabled `
                    -State $state `
                    -Config $config `
                    -DailyLogPath $dailyPath
                $state = $applied.State
                $config = $applied.Config
                Write-State -Path $statePath -State $state
            }
            catch {
                $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'ScpCommands' -Context (
                    'Apply-PendingUnlockQuotaEnabled failed')
            }
        }

        # Remote commands.txt "download-config" — reload runtime config.json into live $config.
        $configReloadPending = $false
        try { $configReloadPending = [bool]$script:PendingConfigReload } catch { $configReloadPending = $false }
        if ($configReloadPending) {
            try {
                $config = Get-Config -Path $ConfigPath
                $script:PendingConfigReload = $false
                $reloadLine = ('{0:yyyy-MM-dd HH:mm:ss} | CONFIG_RELOADED | path={1}' -f `
                        $nowLocal, $ConfigPath)
                try { Write-DailyLogLine -Path $dailyPath -Line $reloadLine } catch { }
                Write-LoggerEvent ("download-config: reloaded runtime config from '{0}'." -f $ConfigPath)
            }
            catch {
                $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'ScpCommands' -Context (
                    'PendingConfigReload (download-config) failed')
            }
        }

        # --- Every 5 minutes: BHistory CSV convert + SCP ---
        $bHistoryIntervalMin = [int]$script:ScpBHistoryIntervalMinutes
        if ($bHistoryIntervalMin -le 0) {
            $bHistoryIntervalMin = 5
        }
        $dueBHistory = ($nowUtc - $script:LastBHistoryScpUtc).TotalMinutes -ge $bHistoryIntervalMin
        if ($dueBHistory) {
            $script:LastBHistoryScpUtc = $nowUtc
            # Do not open another SSH session immediately after 1-minute SCPs.
            if ($ranOneMinuteScp) {
                Start-Sleep -Seconds 5
            }
            try {
                Invoke-ScpBHistoryCopy -Config $config
            }
            catch {
                $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'ScpBHistory' -Context (
                    'Unexpected SCP BHistory failure')
            }
        }

        # Remote commands.txt "hibernate HH:MM" — when cumulative reaches threshold.
        $hibThresholdPending = $false
        try {
            $hibThresholdPending = ($null -ne $script:PendingHibernateAfterSeconds)
        }
        catch { $hibThresholdPending = $false }
        if (-not $hibThresholdPending) {
            try {
                $hibThresholdPending = ($null -ne $state.PendingHibernateAfterSeconds)
            }
            catch { $hibThresholdPending = $false }
        }
        if ($hibThresholdPending -and (Get-Command Apply-PendingHibernate -ErrorAction SilentlyContinue)) {
            try {
                $hibWarnScript = Join-Path $scriptDir 'Show-HibernateWarning.ps1'
                $hibApplied = Apply-PendingHibernate `
                    -State $state `
                    -Config $config `
                    -DailyLogPath $dailyPath `
                    -WarningScriptPath $hibWarnScript
                $state = $hibApplied.State
                if ([bool]$hibApplied.Hibernating) {
                    Write-State -Path $statePath -State $state
                    # Machine should enter hibernate; stop this poll cycle.
                    $lastPollUtc = $nowUtc
                    continue
                }
            }
            catch {
                $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'ScpCommands' -Context (
                    'Apply-PendingHibernate failed')
            }
        }

        # Remote commands.txt "break" — every poll so a failed launch can retry.
        $breakPending = $false
        try { $breakPending = [bool]$script:PendingBreakRequested } catch { $breakPending = $false }
        if ($breakPending -and (Get-Command Apply-PendingRemoteBreak -ErrorAction SilentlyContinue)) {
            Write-DebugLog -Source 'Break' -Message (
                "poll: PendingBreakRequested=true; applying (after resets/SCP this cycle)")
            try {
                $warnScript = Join-Path $scriptDir 'Show-UnlockQuotaWarning.ps1'
                $null = Apply-PendingRemoteBreak `
                    -State $state `
                    -Config $config `
                    -WarningScriptPath $warnScript
            }
            catch {
                Write-DebugLog -Source 'Break' -Message (
                    "Apply-PendingRemoteBreak threw: {0}" -f $_.Exception.Message)
                $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'ScpCommands' -Context (
                    'Apply-PendingRemoteBreak failed')
            }
        }

        Write-State -Path $statePath -State $state
        $lastPollUtc = $nowUtc
    }
    catch {
        # Advance the poll clock on failure so a partial credit + retry cannot
        # double-count the same wall interval after the next successful loop.
        $lastPollUtc = [datetime]::UtcNow
        $sessionLastError = $null
        try { $sessionLastError = [SessionQuery]::LastError } catch { $sessionLastError = '(unavailable)' }
        # Throttle identical poll failures (a StrictMode death spiral previously
        # wrote tens of MB to errors.log at every 5s poll).
        $errKey = [string]$_.Exception.Message
        $nowErr = [datetime]::UtcNow
        $logThis = ($errKey -ne $script:LastPollErrorKey) -or
            (($nowErr - $script:LastPollErrorUtc).TotalMinutes -ge 5)
        if ($logThis) {
            $script:LastPollErrorKey = $errKey
            $script:LastPollErrorUtc = $nowErr
            $null = Write-VerboseError -ErrorRecord $_ -Source 'LoginTimeLogger' -Context (
                "Poll loop error; target='{0}'; logDir='{1}'; statePath='{2}'; SessionQuery.LastError='{3}'" -f `
                    $config.TargetUsername, $config.LogDirectory, $statePath, $sessionLastError)
        }
    }

    Start-Sleep -Seconds $config.PollIntervalSeconds
}
