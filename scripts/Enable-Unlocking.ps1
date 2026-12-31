#Requires -Version 5.1
#Requires -RunAsAdministrator
<#
.SYNOPSIS
  Re-enables the target user's local account (local "enable-unlocking").
.DESCRIPTION
  Same effect as the remote commands.txt "enable-unlocking" command, for use
  directly on the monitored computer: re-enables the TargetUsername local
  Windows account (disabled by "disable-unlocking") so the target user can
  unlock the screen and sign in again, and appends an UNLOCKING_ENABLED line
  to today's unlocked-time-*.log.

  When state.json still holds UnlockingDisabledDate, the LoginTimeLogger task
  is stopped briefly, the field is cleared and the task is started again (so
  the running monitor cannot write the old value back).
.PARAMETER UserName
  Local account to enable. Default: TargetUsername from the runtime config.
.PARAMETER TaskName
  Scheduled task name (default LoginTimeLogger).
.PARAMETER ConfigPath
  Runtime config JSON. Default: path from the LoginTimeLogger task -ConfigPath
  argument, then %USERPROFILE%\LoginTimeLogger\config.json.
.PARAMETER LogDirectory
  Override log folder (default: from runtime config / Administrator profile).
.EXAMPLE
  .\scripts\Enable-Unlocking.ps1
.EXAMPLE
  .\scripts\Enable-Unlocking.ps1 -UserName piter
#>
[CmdletBinding()]
param(
    [string]$UserName = '',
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
  .\scripts\Enable-Unlocking.ps1 -ConfigPath 'C:\Users\AdminName\LoginTimeLogger\config.json'
Or pass -UserName and -LogDirectory explicitly.
"@
}

function Resolve-LocalAccountUserName {
    <#
      'piter', '.\piter' or 'COMPUTERNAME\piter' -> 'piter'; $null for a
      domain (or other machine) account.
    #>
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) { return $null }
    $n = $Name.Trim() -replace '/', '\'
    if (-not $n.Contains('\')) { return $n }
    $parts = $n.Split([char[]]@('\'), 2)
    if ($parts[0] -ne '.' -and $parts[0] -ine $env:COMPUTERNAME) { return $null }
    if ([string]::IsNullOrWhiteSpace($parts[1])) { return $null }
    return $parts[1]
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

function Read-StateFile {
    param([Parameter(Mandatory)][string]$Path)
    if (-not (Test-Path -LiteralPath $Path)) {
        return $null
    }
    $state = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($null -eq $state -or $null -eq $state.PSObject.Properties['Date']) {
        throw "state.json is not a valid LoginTimeLogger state file: '$Path'."
    }
    return $state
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

    $raw = $null
    if ([string]::IsNullOrWhiteSpace($UserName) -or [string]::IsNullOrWhiteSpace($LogDirectory)) {
        $resolvedConfigPath = Resolve-RuntimeConfigPath `
            -ConfigPath $ConfigPath `
            -TaskName $TaskName `
            -AdministratorProfile $administratorProfile
        try {
            $null = Initialize-ErrorLog -ConfigPath $resolvedConfigPath
        }
        catch { }
        $raw = Get-Content -LiteralPath $resolvedConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
    }

    # PowerShell names are case-insensitive: $logDirectory below IS the parameter.
    $logDirectoryOverride = $LogDirectory
    $logDirectory = Join-Path $administratorProfile 'LoginTimeLogs'
    if ($null -ne $raw) {
        $cfgAdmin = Get-OptionalPropertyValue -InputObject $raw -Name 'AdministratorProfile'
        if (-not [string]::IsNullOrWhiteSpace([string]$cfgAdmin)) {
            $logDirectory = Join-Path ([string]$cfgAdmin) 'LoginTimeLogs'
        }
        $cfgLogDir = Get-OptionalPropertyValue -InputObject $raw -Name 'LogDirectory'
        if (-not [string]::IsNullOrWhiteSpace([string]$cfgLogDir)) {
            $logDirectory = [string]$cfgLogDir
        }
    }
    if (-not [string]::IsNullOrWhiteSpace($logDirectoryOverride)) {
        $logDirectory = $logDirectoryOverride
    }

    $target = $UserName
    if ([string]::IsNullOrWhiteSpace($target) -and $null -ne $raw) {
        $target = [string](Get-OptionalPropertyValue -InputObject $raw -Name 'TargetUsername')
    }
    $user = Resolve-LocalAccountUserName -Name $target
    if ([string]::IsNullOrWhiteSpace($user)) {
        throw ("Target '{0}' is empty or not a local account; pass -UserName." -f $target)
    }

    $ADS_UF_ACCOUNTDISABLE = 0x2
    try {
        $account = [ADSI]('WinNT://{0}/{1},user' -f $env:COMPUTERNAME, $user)
        $flags = [int]$account.UserFlags.Value
    }
    catch {
        throw ("Local account '{0}' not found: {1}" -f $user, $_.Exception.Message)
    }
    $wasDisabled = (($flags -band $ADS_UF_ACCOUNTDISABLE) -ne 0)
    if ($wasDisabled) {
        $account.UserFlags.Value = ($flags -band (-bnot $ADS_UF_ACCOUNTDISABLE))
        $null = $account.SetInfo()
        Write-Host ("Account '{0}' enabled; the user can unlock the screen again." -f $user) -ForegroundColor Green
    }
    else {
        Write-Host ("Account '{0}' is already enabled." -f $user)
    }

    $statePath = Join-Path $logDirectory 'state.json'
    $state = Read-StateFile -Path $statePath
    $disabledDate = ''
    if ($null -ne $state) {
        $disabledDate = [string](Get-OptionalPropertyValue -InputObject $state -Name 'UnlockingDisabledDate')
    }

    if (-not [string]::IsNullOrWhiteSpace($disabledDate)) {
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
        if ($null -ne $task -and $task.State -eq 'Running') {
            Write-Host ("Stopping '{0}'..." -f $TaskName)
            try {
                Stop-ScheduledTask -TaskName $TaskName -ErrorAction Stop
            }
            catch {
                $null = Write-VerboseError -ErrorRecord $_ -Level Warning -Source 'Enable-Unlocking' -Context (
                    "Stop-ScheduledTask failed for '{0}'; continuing with state write" -f $TaskName)
            }
            Start-Sleep -Seconds 2
        }

        # Re-read after the monitor stopped (it may have written state meanwhile).
        $state = Read-StateFile -Path $statePath
        $state | Add-Member -NotePropertyName 'UnlockingDisabledDate' -NotePropertyValue '' -Force
        Write-StateFileAtomic -Path $statePath -State $state
        Write-Host ("state.json: cleared UnlockingDisabledDate (was {0}): {1}" -f $disabledDate, $statePath)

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
                }
            }
        }
    }

    if ($wasDisabled -or -not [string]::IsNullOrWhiteSpace($disabledDate)) {
        $nowLocal = Get-Date
        $dailyLogPath = Join-Path $logDirectory ('unlocked-time-{0:yyyy-MM-dd}.log' -f $nowLocal)
        $line = '{0:yyyy-MM-dd HH:mm:ss} | UNLOCKING_ENABLED | account={1} | reason=Enable-Unlocking.ps1' -f `
            $nowLocal, $user
        if (-not [string]::IsNullOrWhiteSpace($disabledDate)) {
            $line += (' | was_disabled_for={0}' -f $disabledDate)
        }
        try {
            Add-Content -LiteralPath $dailyLogPath -Value $line -Encoding UTF8
        }
        catch {
            Write-Host ("WARNING: day-log append failed: {0}" -f $_.Exception.Message) -ForegroundColor Yellow
        }
    }
    exit 0
}
catch {
    $null = Write-FatalError -ErrorRecord $_ -Context 'Enable-Unlocking.ps1 failed' `
        -Source 'Enable-Unlocking'
    exit 1
}
