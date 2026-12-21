#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Postpones the forced break that is currently in progress.
.DESCRIPTION
  Stops the LoginTimeLogger task briefly, cancels the current minimum-break
  window (ForcedBreakRemainingSeconds) in state.json and sets
  ForcedBreakPostponedUntilUtc, appends a BREAK_POSTPONED line to today's
  unlocked-time-*.log, then starts the task again.

  Until the deadline the target user may unlock and work normally (unlocked
  time is counted, hourly forced breaks are not started). At the deadline the
  monitor starts a full UnlockQuotaMinBreakMinutes break (BREAK_RESUMED),
  re-locking the session if needed.

  Running it again while a break is already postponed extends the existing
  deadline by -Minutes.
.PARAMETER Minutes
  How many minutes to postpone the break by (default 10, 1-1440).
.PARAMETER TaskName
  Scheduled task name (default LoginTimeLogger).
.PARAMETER ConfigPath
  Runtime config JSON. Default: path from the LoginTimeLogger task -ConfigPath
  argument, then %USERPROFILE%\LoginTimeLogger\config.json.
.PARAMETER LogDirectory
  Override log folder (default: from runtime config / Administrator profile).
.EXAMPLE
  .\scripts\Postpone-Break.ps1
.EXAMPLE
  .\scripts\Postpone-Break.ps1 30
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateRange(1, 1440)]
    [int]$Minutes = 10,

    [string]$TaskName = 'LoginTimeLogger',
    [string]$TemplateConfigPath,
    [string]$ConfigPath = '',
    [string]$LogDirectory = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$repoRoot = Split-Path -Parent $scriptDir
if ([string]::IsNullOrWhiteSpace($TemplateConfigPath)) {
    $TemplateConfigPath = Join-Path $repoRoot 'config\config.json'
}

$commonErrorPath = Join-Path $repoRoot 'src\Common-Error.ps1'
if (-not (Test-Path -LiteralPath $commonErrorPath)) {
    throw "Common-Error.ps1 missing at '$commonErrorPath'."
}
. $commonErrorPath

function Format-BreakDuration {
    param([Parameter(Mandatory)][double]$Seconds)
    $ts = [TimeSpan]::FromSeconds([Math]::Max(0, [Math]::Floor($Seconds)))
    '{0:00}:{1:00}:{2:00}' -f [int][Math]::Floor($ts.TotalHours), $ts.Minutes, $ts.Seconds
}

function Resolve-RuntimeConfigPath {
    param(
        [string]$ConfigPath,
        [string]$TaskName,
        [string]$AdministratorProfile
    )

    if (-not [string]::IsNullOrWhiteSpace($ConfigPath)) {
        if (-not (Test-Path -LiteralPath $ConfigPath)) {
            throw "ConfigPath not found: '$ConfigPath'."
        }
        return $ConfigPath
    }

    $fromTask = Get-LoginTimeLoggerRuntimeConfigPath -TaskName $TaskName
    if ($fromTask) {
        return $fromTask
    }

    $guess = Join-Path $AdministratorProfile 'LoginTimeLogger\config.json'
    if (Test-Path -LiteralPath $guess) {
        return $guess
    }

    throw @"
Could not find the current runtime config.
Pass -ConfigPath to the installed file, for example:
  .\scripts\Postpone-Break.ps1 -ConfigPath 'C:\Users\AdminName\LoginTimeLogger\config.json'
Or ensure scheduled task '$TaskName' exists with a -ConfigPath argument.
"@
}

function Start-LoginTimeLoggerTask {
    param([Parameter(Mandatory)][string]$Name)

    try {
        Start-ScheduledTask -TaskName $Name -ErrorAction Stop
        return
    }
    catch {
        $schtasks = Join-Path $env:SystemRoot 'System32\schtasks.exe'
        $proc = Start-Process -FilePath $schtasks -ArgumentList @('/Run', '/TN', $Name) `
            -Wait -PassThru -WindowStyle Hidden
        if ($null -eq $proc -or $proc.ExitCode -ne 0) {
            $exit = if ($null -ne $proc) { $proc.ExitCode } else { '(null)' }
            throw ("Start-ScheduledTask and schtasks /Run both failed for '{0}' (schtasks exit={1})." -f $Name, $exit)
        }
    }
}

function Write-StateFileAtomic {
    param(
        [Parameter(Mandatory)][string]$Path,
        [Parameter(Mandatory)]$State
    )

    $jsonText = ($State | ConvertTo-Json -Depth 4)
    $roundTrip = $jsonText | ConvertFrom-Json
    if ($null -eq $roundTrip -or $null -eq $roundTrip.PSObject.Properties['Date']) {
        throw (New-Object System.Exception('state.json JSON round-trip validation failed'))
    }

    $tempPath = "$Path.tmp"
    Set-Content -LiteralPath $tempPath -Value $jsonText -Encoding UTF8
    $null = (Get-Content -LiteralPath $tempPath -Raw -Encoding UTF8) | ConvertFrom-Json
    try {
        Move-Item -LiteralPath $tempPath -Destination $Path -Force -ErrorAction Stop
    }
    catch {
        if (Test-Path -LiteralPath $Path) {
            Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        }
        Move-Item -LiteralPath $tempPath -Destination $Path -Force -ErrorAction Stop
    }
}

function Read-BreakState {
    <#
      Returns @{ State; RemainingSeconds; PostponedUntilUtc } from state.json.
    #>
    param([Parameter(Mandatory)][string]$Path)

    if (-not (Test-Path -LiteralPath $Path)) {
        throw "state.json not found: '$Path'."
    }
    $state = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $state -or $null -eq $state.PSObject.Properties['Date']) {
        throw "state.json is not a valid LoginTimeLogger state file: '$Path'."
    }

    $remaining = 0.0
    $remainingRaw = Get-OptionalPropertyValue -InputObject $state -Name 'ForcedBreakRemainingSeconds'
    if ($null -ne $remainingRaw) {
        try { $remaining = [double]$remainingRaw } catch { $remaining = 0.0 }
    }

    $postponedUntil = $null
    $postponedRaw = Get-OptionalPropertyValue -InputObject $state -Name 'ForcedBreakPostponedUntilUtc'
    if ($null -ne $postponedRaw -and -not [string]::IsNullOrWhiteSpace([string]$postponedRaw)) {
        try {
            $postponedUntil = [datetime]::Parse([string]$postponedRaw, $null,
                [System.Globalization.DateTimeStyles]::RoundtripKind).ToUniversalTime()
        }
        catch { $postponedUntil = $null }
    }

    return @{
        State             = $state
        RemainingSeconds  = [Math]::Max(0.0, $remaining)
        PostponedUntilUtc = $postponedUntil
    }
}

function Test-BreakActive {
    param([Parameter(Mandatory)][hashtable]$BreakState)

    if ([double]$BreakState.RemainingSeconds -gt 0) {
        return $true
    }
    return ($null -ne $BreakState.PostponedUntilUtc -and
        [datetime]$BreakState.PostponedUntilUtc -gt [datetime]::UtcNow)
}

try {
    $null = Initialize-ErrorLog -ConfigPath $TemplateConfigPath

    $administratorProfile = if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE) -and
        ($env:USERPROFILE -notmatch '\\System32\\config\\systemprofile$')) {
        $env:USERPROFILE
    }
    else {
        Join-Path $env:SystemDrive ('Users\{0}' -f $env:USERNAME)
    }

    $resolvedConfigPath = Resolve-RuntimeConfigPath `
        -ConfigPath $ConfigPath `
        -TaskName $TaskName `
        -AdministratorProfile $administratorProfile

    try {
        $null = Initialize-ErrorLog -ConfigPath $resolvedConfigPath
    }
    catch { }

    # PowerShell names are case-insensitive: $logDirectory below IS the parameter.
    $logDirectoryOverride = $LogDirectory
    $logDirectory = Join-Path $administratorProfile 'LoginTimeLogs'
    $raw = Get-Content -LiteralPath $resolvedConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $cfgAdmin = Get-OptionalPropertyValue -InputObject $raw -Name 'AdministratorProfile'
    if (-not [string]::IsNullOrWhiteSpace([string]$cfgAdmin)) {
        $administratorProfile = [string]$cfgAdmin
        $logDirectory = Join-Path $administratorProfile 'LoginTimeLogs'
    }
    $cfgLogDir = Get-OptionalPropertyValue -InputObject $raw -Name 'LogDirectory'
    if (-not [string]::IsNullOrWhiteSpace([string]$cfgLogDir)) {
        $logDirectory = [string]$cfgLogDir
    }
    if (-not [string]::IsNullOrWhiteSpace($logDirectoryOverride)) {
        $logDirectory = $logDirectoryOverride
    }

    $statePath = Join-Path $logDirectory 'state.json'

    if (-not (Test-BreakActive -BreakState (Read-BreakState -Path $statePath))) {
        Write-Host 'No forced break is in progress; nothing to postpone.' -ForegroundColor Yellow
        exit 1
    }

    $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
    if ($null -ne $task -and $task.State -eq 'Running') {
        Write-Host ("Stopping '{0}'..." -f $TaskName)
        try {
            Stop-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        }
        catch {
            $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'Postpone-Break' -Context (
                "Stop-ScheduledTask failed for '{0}'; continuing with state write" -f $TaskName)
        }
        Start-Sleep -Seconds 2
    }
    elseif ($null -eq $task) {
        Write-Host ("WARNING: scheduled task '{0}' not found; updating state.json only." -f $TaskName) `
            -ForegroundColor Yellow
    }

    # Re-read after the monitor stopped: it may have finished the break meanwhile.
    $breakState = Read-BreakState -Path $statePath
    $postponed = $false
    if (Test-BreakActive -BreakState $breakState) {
        $nowUtc = [datetime]::UtcNow
        $baseUtc = $nowUtc
        if ($null -ne $breakState.PostponedUntilUtc -and [datetime]$breakState.PostponedUntilUtc -gt $nowUtc) {
            $baseUtc = [datetime]$breakState.PostponedUntilUtc
        }
        $untilUtc = $baseUtc.AddMinutes($Minutes)

        $state = $breakState.State
        $state | Add-Member -NotePropertyName 'ForcedBreakRemainingSeconds' -NotePropertyValue 0.0 -Force
        $state | Add-Member -NotePropertyName 'ForcedBreakPostponedUntilUtc' `
            -NotePropertyValue $untilUtc.ToString('o') -Force
        Write-StateFileAtomic -Path $statePath -State $state
        $postponed = $true

        $nowLocal = Get-Date
        $untilLocal = $untilUtc.ToLocalTime()
        $today = $nowLocal.ToString('yyyy-MM-dd')
        $dailyLogPath = Join-Path $logDirectory ('unlocked-time-{0}.log' -f $today)
        $line = ('{0:yyyy-MM-dd HH:mm:ss} | BREAK_POSTPONED | minutes={1} | until={2:yyyy-MM-dd HH:mm:ss} | break_remaining_was={3}' -f `
                $nowLocal, $Minutes, $untilLocal, (Format-BreakDuration -Seconds $breakState.RemainingSeconds))
        try {
            Add-Content -LiteralPath $dailyLogPath -Value $line -Encoding UTF8
        }
        catch {
            Write-Host ("WARNING: state updated but day-log append failed: {0}" -f $_.Exception.Message) `
                -ForegroundColor Yellow
        }

        Write-Host ("state.json: {0}" -f $statePath)
        Write-Host ("Break postponed by {0} min; it restarts at {1:yyyy-MM-dd HH:mm:ss}." -f $Minutes, $untilLocal)
        Write-Host 'The session stays locked until the user unlocks it; it will not be re-locked before then.'
    }
    else {
        Write-Host 'The forced break finished in the meantime; nothing to postpone.' -ForegroundColor Yellow
    }

    if ($null -ne $task) {
        Write-Host ("Starting '{0}'..." -f $TaskName)
        Start-LoginTimeLoggerTask -Name $TaskName
        Start-Sleep -Seconds 1
        $taskAfter = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($null -ne $taskAfter) {
            Write-Host ("Task '{0}' state: {1}" -f $TaskName, $taskAfter.State)
            if ($taskAfter.State -ne 'Running') {
                Write-Host ("WARNING: task state is '{0}' (expected Running)." -f $taskAfter.State) `
                    -ForegroundColor Yellow
                exit 1
            }
        }
    }

    if (-not $postponed) {
        exit 1
    }
    Write-Host 'Break postponed.' -ForegroundColor Green
    exit 0
}
catch {
    $null = Write-FatalError -ErrorRecord $_ -Context 'Postpone-Break.ps1 failed' `
        -Source 'Postpone-Break'
    exit 1
}
