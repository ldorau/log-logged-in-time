#Requires -Version 5.1
<#
.SYNOPSIS
  Shows LoginTimeLogger task state and today's unlocked-time summary.
.DESCRIPTION
  Readable by the install admin (logs/config are denied to the measured
  target user). Does not require elevation for the admin account.
#>
[CmdletBinding()]
param(
    [string]$TaskName = 'LoginTimeLogger',
    [string]$TemplateConfigPath,
    [string]$ConfigPath
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$repoRoot = Split-Path -Parent $scriptDir
if ([string]::IsNullOrWhiteSpace($TemplateConfigPath)) {
    $TemplateConfigPath = Join-Path $repoRoot 'config\config.json'
}
$commonErrorPath = Join-Path $repoRoot 'src\Common-Error.ps1'
if (Test-Path -LiteralPath $commonErrorPath) {
    . $commonErrorPath
}
else {
    throw "Common-Error.ps1 missing at '$commonErrorPath'."
}

try {
    $null = Initialize-ErrorLog -ConfigPath $TemplateConfigPath
    if (Get-Command Initialize-SmtpAlerts -ErrorAction SilentlyContinue) {
        $null = Initialize-SmtpAlerts -ConfigPath $TemplateConfigPath
    }
    $administratorProfile = if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE) -and
        ($env:USERPROFILE -notmatch '\\System32\\config\\systemprofile$')) {
        $env:USERPROFILE
    }
    else {
        Join-Path $env:SystemDrive ('Users\{0}' -f $env:USERNAME)
    }

    $configPath = $null
    if (-not [string]::IsNullOrWhiteSpace($ConfigPath) -and (Test-Path -LiteralPath $ConfigPath)) {
        $configPath = $ConfigPath
    }
    else {
        $fromTask = Get-LoginTimeLoggerRuntimeConfigPath -TaskName $TaskName
        if ($fromTask) {
            $configPath = $fromTask
        }
    }

    if (Test-Path -LiteralPath $TemplateConfigPath) {
        try {
            $template = Get-Content -LiteralPath $TemplateConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $tplAdmin = Get-OptionalPropertyValue -InputObject $template -Name 'AdministratorProfile'
            if (-not [string]::IsNullOrWhiteSpace([string]$tplAdmin)) {
                $administratorProfile = [string]$tplAdmin
            }
        }
        catch {
            $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'Status' -Context (
                "Failed to parse template config '{0}'" -f $TemplateConfigPath)
        }
    }
    else {
        Write-Host ("WARNING: Template config not found: {0}" -f $TemplateConfigPath) -ForegroundColor Yellow
    }

    if (-not $configPath) {
        $runtimeConfigPath = Join-Path $administratorProfile 'LoginTimeLogger\config.json'
        if (Test-Path -LiteralPath $runtimeConfigPath) {
            $configPath = $runtimeConfigPath
        }
        else {
            Write-Host ("WARNING: Runtime config not found at '{0}'. Falling back to template." -f $runtimeConfigPath) -ForegroundColor Yellow
            $configPath = $TemplateConfigPath
        }
    }

    try {
        $null = Initialize-ErrorLog -ConfigPath $configPath
        if (Get-Command Initialize-SmtpAlerts -ErrorAction SilentlyContinue) {
            $null = Initialize-SmtpAlerts -ConfigPath $configPath
        }
    }
    catch { }
    Write-Host ("Error log file: {0}" -f (Get-ErrorLogPath))

    $logDirectory = Join-Path $administratorProfile 'LoginTimeLogs'
    $targetUsername = '(not set)'
    $lockSignalPath = Join-Path $env:ProgramData 'LoginTimeLogger\lock-signal.json'

    if (Test-Path -LiteralPath $configPath) {
        try {
            $raw = Get-Content -LiteralPath $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $cfgTarget = Get-OptionalPropertyValue -InputObject $raw -Name 'TargetUsername'
            if (-not [string]::IsNullOrWhiteSpace([string]$cfgTarget)) {
                $targetUsername = [string]$cfgTarget
            }
            $cfgAdminProfile = Get-OptionalPropertyValue -InputObject $raw -Name 'AdministratorProfile'
            if (-not [string]::IsNullOrWhiteSpace([string]$cfgAdminProfile)) {
                $administratorProfile = [string]$cfgAdminProfile
            }
            $cfgLogDir = Get-OptionalPropertyValue -InputObject $raw -Name 'LogDirectory'
            if (-not [string]::IsNullOrWhiteSpace([string]$cfgLogDir)) {
                $logDirectory = [string]$cfgLogDir
            }
            else {
                $logDirectory = Join-Path $administratorProfile 'LoginTimeLogs'
            }
            $cfgLockSignal = Get-OptionalPropertyValue -InputObject $raw -Name 'LockSignalPath'
            if (-not [string]::IsNullOrWhiteSpace([string]$cfgLockSignal)) {
                $lockSignalPath = [string]$cfgLockSignal
            }
        }
        catch {
            $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'Status' -Context (
                "Failed to parse config '{0}'" -f $configPath)
        }
    }
    else {
        $null = Write-ErrorMessage -Level WARN -Source 'Status' -Message "No config file available at '$configPath'."
    }

    # Scheduler success / informational codes (not monitor failures).
    # 0x0      = completed successfully (also seen while some hosts keep Running)
    # 0x41300  = SCHED_S_TASK_READY
    # 0x41301  = SCHED_S_TASK_RUNNING (normal while the long-running monitor is up)
    # LastTaskResult is Int32; high-bit HRESULTs are negative. Do not use [uint32]0x800710E0
    # (PS parses that hex as Int32 then the cast overflows).
    $schedTaskReady = [uint32]0x41300
    $schedTaskRunning = [uint32]0x41301
    $schedInstanceRunning = ConvertTo-UInt32Code -Value ([int]0x800710E0)

    $taskState = $null
    $lastTaskResult = $null
    $lastRunTime = $null
    try {
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($task) {
            $info = Get-ScheduledTaskInfo -TaskName $TaskName -ErrorAction Stop
            $taskState = [string]$task.State
            $lastTaskResult = ConvertTo-UInt32Code -Value $info.LastTaskResult
            $lastRunTime = $info.LastRunTime
            $resultHex = '0x{0:X8}' -f $lastTaskResult
            $resultNote = ''
            if ($lastTaskResult -eq [uint32]0) {
                $resultNote = 'success'
            }
            elseif ($lastTaskResult -eq $schedTaskRunning) {
                $resultNote = 'SCHED_S_TASK_RUNNING (normal while monitor is up)'
            }
            elseif ($lastTaskResult -eq $schedTaskReady) {
                $resultNote = 'SCHED_S_TASK_READY'
            }
            elseif ($lastTaskResult -eq $schedInstanceRunning) {
                # Common after Start-ScheduledTask when MultipleInstances=IgnoreNew and monitor already holds the mutex.
                $resultNote = 'HRESULT 0x800710E0 (often instance-already-running; OK if mutex/process healthy)'
            }
            Write-Host ("Task: {0} | State: {1} | LastResult: {2} ({3}){4} | LastRun: {5}" -f `
                    $TaskName, $task.State, $lastTaskResult, $resultHex, $(
                        if ($resultNote) { " = $resultNote" } else { '' }
                    ), $info.LastRunTime)

            $lastResultOk = ($lastTaskResult -eq [uint32]0) -or
                ($lastTaskResult -eq $schedTaskRunning) -or
                ($lastTaskResult -eq $schedTaskReady -and $taskState -eq 'Ready') -or
                ($lastTaskResult -eq $schedInstanceRunning)
            if (-not $lastResultOk) {
                Write-Host ("WARNING: Task last result {0} ({1}) looks like a failure. Check '{2}', '{3}', and Task Scheduler history." -f `
                        $lastTaskResult, $resultHex, (Get-ServiceLogPath -LogDirectory $logDirectory), (Get-ErrorLogPath)) -ForegroundColor Yellow
            }
        }
        else {
            Write-Host "Task '$TaskName' is not installed."
        }
    }
    catch {
        $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'Status' -Context (
            "Failed to query scheduled task '{0}'" -f $TaskName)
    }

    # Process / mutex liveness (task State alone can be Ready while a monitor still runs, or vice versa).
    $monitorMutexHeld = $false
    $monitorMutexPresent = $false
    $mutexProbeError = $null
    try {
        $existing = $null
        $opened = $false
        try {
            $opened = [System.Threading.Mutex]::TryOpenExisting('Global\LoginTimeLogger.Monitor', [ref]$existing)
        }
        catch [System.UnauthorizedAccessException] {
            throw
        }
        catch {
            # Fallback when TryOpenExisting is unavailable or fails differently.
            $existing = [System.Threading.Mutex]::OpenExisting('Global\LoginTimeLogger.Monitor')
            $opened = $true
        }
        if ($opened -and $existing) {
            $monitorMutexPresent = $true
            try {
                if ($existing.WaitOne(0, $false)) {
                    $existing.ReleaseMutex()
                    $monitorMutexHeld = $false
                }
                else {
                    $monitorMutexHeld = $true
                }
            }
            finally {
                $existing.Dispose()
            }
        }
    }
    catch [System.Threading.WaitHandleCannotBeOpenedException] {
        $monitorMutexPresent = $false
        $monitorMutexHeld = $false
    }
    catch [System.UnauthorizedAccessException] {
        $monitorMutexPresent = $false
        $monitorMutexHeld = $false
        $mutexProbeError = 'access denied (reinstall so mutex ACL allows Administrators)'
    }
    catch [System.Management.Automation.MethodInvocationException] {
        # TryOpenExisting wraps UnauthorizedAccessException on some hosts.
        if ($_.Exception.InnerException -is [System.UnauthorizedAccessException]) {
            $monitorMutexPresent = $false
            $monitorMutexHeld = $false
            $mutexProbeError = 'access denied (reinstall so mutex ACL allows Administrators)'
        }
        else {
            $mutexProbeError = $_.Exception.Message
        }
    }
    catch [System.Threading.AbandonedMutexException] {
        $monitorMutexPresent = $true
        $monitorMutexHeld = $false
    }
    catch {
        $mutexProbeError = $_.Exception.Message
        Write-Verbose -Message ("Mutex probe failed: {0}" -f $_.Exception.Message)
    }

    $monitorProcesses = @()
    try {
        $monitorProcesses = @(
            Get-CimInstance -ClassName Win32_Process -Filter "Name = 'powershell.exe'" -ErrorAction SilentlyContinue |
                Where-Object { $_.CommandLine -and ($_.CommandLine -match 'LoginTimeLogger\.ps1') } |
                Select-Object ProcessId, CommandLine
        )
    }
    catch {
        Write-Verbose -Message ("Process probe failed: {0}" -f $_.Exception.Message)
    }

    $processRunning = $monitorProcesses.Count -gt 0
    # Process evidence is authoritative; mutex held or Running+0x41301 are supporting signals.
    $monitorHealthy = $processRunning -or $monitorMutexHeld

    Write-Host ("Monitor mutex:   present={0}; held={1}{2}" -f $monitorMutexPresent, $monitorMutexHeld, $(
            if ($mutexProbeError) { "; probe={0}" -f $mutexProbeError } else { '' }
        ))
    Write-Host ("Monitor process: running={0}; count={1}" -f $processRunning, $monitorProcesses.Count)
    if ($processRunning) {
        foreach ($proc in $monitorProcesses) {
            Write-Host ("  PID {0}" -f $proc.ProcessId)
        }
    }
    if ($processRunning -and -not $monitorMutexPresent) {
        Write-Host 'Note: monitor process is up but Global mutex was not visible (reinstall refreshes mutex ACL for Status).' -ForegroundColor Yellow
    }
    if ($taskState -and ($taskState -ne 'Running') -and ($monitorMutexHeld -or $processRunning)) {
        Write-Host 'Note: task State is not Running, but a monitor instance appears active (mutex/process).' -ForegroundColor Yellow
    }
    elseif ($taskState -eq 'Running' -and -not $monitorMutexHeld -and -not $processRunning) {
        Write-Host 'Note: task State is Running, but no monitor mutex/process was detected yet.' -ForegroundColor Yellow
    }
    if ($monitorHealthy) {
        Write-Host 'Overall: monitor looks healthy.' -ForegroundColor Green
    }

    Write-Host "Config file:     $configPath"
    Write-Host "Target username: $targetUsername"
    Write-Host "Log directory:   $logDirectory"

    $lockSignalTask = Get-ScheduledTask -TaskName 'LoginTimeLoggerLockSignal' -ErrorAction SilentlyContinue
    if ($lockSignalTask) {
        $lockInfo = $null
        $lockLast = '?'
        $lockNote = ''
        try {
            $lockInfo = Get-ScheduledTaskInfo -TaskName 'LoginTimeLoggerLockSignal' -ErrorAction SilentlyContinue
            if ($lockInfo) {
                $lockCode = ConvertTo-UInt32Code -Value $lockInfo.LastTaskResult
                $lockLast = '0x{0:X8}' -f $lockCode
                if ($lockCode -eq $schedInstanceRunning) {
                    $lockNote = (' = HRESULT 0x800710E0 (often instance-already-running; ' +
                        'OK if signal file is fresh)')
                }
                elseif ($lockCode -eq $schedTaskRunning) {
                    $lockNote = ' = SCHED_S_TASK_RUNNING'
                }
                elseif ($lockCode -eq [uint32]0) {
                    $lockNote = ' = success'
                }
                elseif ($lockCode -eq [uint32]1) {
                    $lockNote = (' = exit 1 (often VBS/watcher unreadable under Program Files ' +
                        'Deny; run elevated .\scripts\Restart.ps1)')
                }
            }
        }
        catch {
            $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'Status' -Context (
                "Failed to query scheduled task 'LoginTimeLoggerLockSignal'")
        }
        Write-Host ("Lock signal task: LoginTimeLoggerLockSignal | State: {0} | LastResult: {1}{2}" -f `
                $lockSignalTask.State, $lockLast, $lockNote)
        if ($lockSignalTask.State -ne 'Running') {
            Write-Host ('WARNING: Lock signal task is not Running - Win+L may not be ' +
                'detected. Prefer elevated .\scripts\Restart.ps1 (republishes watcher to ' +
                'ProgramData), or Start-ScheduledTask LoginTimeLoggerLockSignal / log off/on.') `
                -ForegroundColor Yellow
        }
    }
    else {
        Write-Host 'Lock signal task: LoginTimeLoggerLockSignal is not installed.' -ForegroundColor Yellow
    }

    if (Test-Path -LiteralPath $lockSignalPath) {
        try {
            $sig = Get-Content -LiteralPath $lockSignalPath -Raw -Encoding UTF8 | ConvertFrom-Json
            Write-Host ("Lock signal file: Locked={0}; Reason={1}; UpdatedLocal={2}; Source={3}" -f `
                    (Get-OptionalPropertyValue -InputObject $sig -Name 'Locked'),
                    (Get-OptionalPropertyValue -InputObject $sig -Name 'Reason'),
                    (Get-OptionalPropertyValue -InputObject $sig -Name 'UpdatedLocal'),
                    (Get-OptionalPropertyValue -InputObject $sig -Name 'Source'))
            Write-Host ("  path: {0}" -f $lockSignalPath)
            $ageSec = $null
            $sigUpdatedUtc = Get-OptionalPropertyValue -InputObject $sig -Name 'UpdatedUtc'
            if (-not [string]::IsNullOrWhiteSpace([string]$sigUpdatedUtc)) {
                try {
                    $updatedUtc = [datetime]::Parse([string]$sigUpdatedUtc, $null, [System.Globalization.DateTimeStyles]::RoundtripKind)
                    $ageSec = [int]([datetime]::UtcNow - $updatedUtc.ToUniversalTime()).TotalSeconds
                }
                catch { }
            }
            if ($null -ne $ageSec -and $ageSec -gt 90) {
                Write-Host ("WARNING: Lock signal file is stale ({0}s old) - watcher likely dead." -f $ageSec) -ForegroundColor Yellow
            }
            elseif ($null -ne $ageSec) {
                Write-Host ("  age: {0}s (ok if under ~90s)" -f $ageSec)
            }
        }
        catch {
            Write-Host ("Lock signal file present but unreadable: {0}" -f $lockSignalPath) -ForegroundColor Yellow
        }
    }
    else {
        Write-Host ("Lock signal file missing: {0} (log on as target or Start-ScheduledTask LoginTimeLoggerLockSignal)" -f `
                $lockSignalPath) -ForegroundColor Yellow
    }

    $statePath = Join-Path $logDirectory 'state.json'
    $summaryPath = Join-Path $logDirectory 'unlocked-time-summary.csv'
    $todayLog = Join-Path $logDirectory ('unlocked-time-{0:yyyy-MM-dd}.log' -f (Get-Date))
    $serviceLog = Get-ServiceLogPath -LogDirectory $logDirectory

    if (Test-Path -LiteralPath $statePath) {
        try {
            $state = Get-Content -LiteralPath $statePath -Raw -Encoding UTF8 | ConvertFrom-Json
            $unlockedSeconds = Get-OptionalPropertyValue -InputObject $state -Name 'UnlockedSecondsToday'
            if ($null -eq $unlockedSeconds) { $unlockedSeconds = 0 }
            $hours = [Math]::Round(([double]$unlockedSeconds) / 3600.0, 2)
            Write-Host ("Today ({0}): {1:F0}s (~{2}h) | currently_unlocked_tracking={3}" -f `
                    (Get-OptionalPropertyValue -InputObject $state -Name 'Date'),
                    $unlockedSeconds,
                    $hours,
                    (Get-OptionalPropertyValue -InputObject $state -Name 'LastUnlocked'))
        }
        catch {
            $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'Status' -Context (
                "Failed to read state file '{0}'" -f $statePath)
        }
    }
    else {
        Write-Host "State file not found: $statePath"
    }

    if (Test-Path -LiteralPath $todayLog) {
        try {
            Write-Host '--- today log (last 15 lines) ---'
            Get-Content -LiteralPath $todayLog -Tail 15 -ErrorAction Stop
        }
        catch {
            $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'Status' -Context (
                "Failed to read today log '{0}'" -f $todayLog)
        }
    }
    else {
        Write-Host "Today log not found: $todayLog"
    }

    if (Test-Path -LiteralPath $summaryPath) {
        try {
            Write-Host '--- summary (last 10 days) ---'
            Get-Content -LiteralPath $summaryPath -Tail 10 -ErrorAction Stop
        }
        catch {
            $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'Status' -Context (
                "Failed to read summary '{0}'" -f $summaryPath)
        }
    }

    if (Test-Path -LiteralPath $serviceLog) {
        try {
            Write-Host ('--- {0} errors/warnings (last 20 matching lines) ---' -f (Split-Path -Leaf $serviceLog))
            Select-String -LiteralPath $serviceLog -Pattern '\[(ERROR|WARN)\]' -ErrorAction Stop |
                Select-Object -Last 20 |
                ForEach-Object { $_.Line }
        }
        catch {
            $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'Status' -Context (
                "Failed to scan service log '{0}'" -f $serviceLog)
        }
    }

    $errorLogPath = Get-ErrorLogPath
    if (Test-Path -LiteralPath $errorLogPath) {
        try {
            if ($monitorHealthy) {
                Write-Host ('--- {0} (last 20 lines; may include older failures; monitor currently healthy) ---' -f `
                        (Split-Path -Leaf $errorLogPath))
            }
            else {
                Write-Host ('--- {0} (last 20 lines) ---' -f (Split-Path -Leaf $errorLogPath))
            }
            Get-Content -LiteralPath $errorLogPath -Tail 20 -ErrorAction Stop
        }
        catch {
            $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'Status' -Context (
                "Failed to read error log '{0}'" -f $errorLogPath)
        }
    }

    # Helper -Verify (DoH / VPN / DNS-Force / SCP-Allow) is not run from
    # Status; use those scripts manually when needed.
}
catch {
    $null = Write-FatalError -ErrorRecord $_ -Context 'Status.ps1 failed' -Source 'Status' -NoThrow
    throw
}
