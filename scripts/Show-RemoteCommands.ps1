#Requires -Version 5.1
<#
.SYNOPSIS
  Prints every remote commands.txt command with arguments and description.
.DESCRIPTION
  Documents the verbs the monitor accepts in ScpRemoteDirectory/commands.txt
  (downloaded each 1-minute commands cycle). One command per line; blank lines and
  # comments are ignored. Does not contact the remote host.
.EXAMPLE
  .\scripts\Show-RemoteCommands.ps1
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$commands = @(
    [pscustomobject]@{
        Command     = 'update'
        Arguments   = '(none)'
        Description = 'Force-sync the update clone (git fetch + reset --hard), log git log -1 --oneline in the commands-run transcript, always publish into Program Files from the synced clone, then restart the monitor.'
    }
    [pscustomobject]@{
        Command     = 'restart'
        Arguments   = '(none)'
        Description = 'Restart the LoginTimeLogger scheduled task (release mutex, delayed Start-ScheduledTask, exit). Runs after remote clear / email when queued with other commands; if update also runs and publishes, that restart covers it.'
    }
    [pscustomobject]@{
        Command     = 'reset-time'
        Arguments   = '(none)'
        Description = 'Set today''s cumulative unlocked time (state.json UnlockedSecondsToday) to 0. Writes a CUMULATIVE_RESET line to the unlocked-time day log. Same semantics as Reset-CumulativeTime.ps1 with no TIME.'
    }
    [pscustomobject]@{
        Command     = 'reset-time'
        Arguments   = 'TIME'
        Description = 'Set today''s cumulative unlocked time to TIME. TIME is HH:MM:SS (hours may exceed 24) or whole seconds (e.g. 01:30:00 or 5400). Logs CUMULATIVE_SET (or CUMULATIVE_RESET if TIME is 0).'
    }
    [pscustomobject]@{
        Command     = 'reset-time'
        Arguments   = '+TIME'
        Description = 'Add TIME to today''s cumulative unlocked time. TIME is HH:MM:SS or whole seconds (e.g. +00:15:00 or +600). Logs CUMULATIVE_ADD.'
    }
    [pscustomobject]@{
        Command     = 'reset-time'
        Arguments   = '-TIME'
        Description = 'Subtract TIME from today''s cumulative unlocked time (floored at 0). TIME is HH:MM:SS or whole seconds (e.g. -00:10:00 or -600). Logs CUMULATIVE_DEC.'
    }
    [pscustomobject]@{
        Command     = 'break'
        Arguments   = '(none)'
        Description = 'Show a topmost countdown on the target user''s desktop (message "PRZERWA! - chodź do nas!", current cumulative unlocked time, 5s timer), then lock the screen - same flow as the unlock-quota warning, different message. Ignored when the target session is already locked (commands-run email still sent).'
    }
    [pscustomobject]@{
        Command     = 'disable-break'
        Arguments   = '(none)'
        Description = 'Disable the hourly forced rest (Twoje oczy unlock-quota + minimum 5 min of actual locked screen time) for the current calendar day only. Persisted immediately to state.json (ForcedBreakDisabledDate) so it survives update/restart in the same commands.txt batch. Cleared automatically at midnight / next day rollover so forced breaks resume without another command. Cancels any in-progress minimum-break lock window.'
    }
    [pscustomobject]@{
        Command     = 'enable-break'
        Arguments   = '(none)'
        Description = 'Undo disable-break (remote or automatic, e.g. minecraft) for the current day: clears ForcedBreakDisabledDate in state.json immediately (survives update/restart in the same batch) and logs ENABLE_FORCED_BREAK. The next hourly forced break comes at the next UnlockQuotaMinutes boundary of unlocked time (missed boundaries do not fire at once). Has no effect while set-break f (UnlockQuotaEnabled=false) is in force. If both enable-break and disable-break are in one commands.txt, the later line wins.'
    }
    [pscustomobject]@{
        Command     = 'set-break'
        Arguments   = '[t|f]'
        Description = 'Persist UnlockQuotaEnabled in the installed runtime config.json and apply it live (no restart). Omitting the argument defaults to t (true). f turns off hourly Twoje-oczy forced locks until set to t again (also cancels any in-progress minimum-break window). Pending value is written to state.json immediately so update/restart in the same commands.txt batch cannot drop it; cleared from state.json after config.json is updated. Unlike disable-break, the config setting itself survives day rollover.'
    }
    [pscustomobject]@{
        Command     = 'disable-unlocking'
        Arguments   = '(none)'
        Description = 'Disable the TargetUsername local Windows account so the target user cannot unlock a locked screen (password, PIN or Windows Hello) or sign in; programs already running in the session keep running, and an unlocked session is not locked by this command. Applied immediately during the commands exchange (before update/restart) for the current calendar day only, like disable-break: the day is saved to state.json (UnlockingDisabledDate) and the monitor re-enables the account automatically on its first poll of a later day (also after a reboot or resume from hibernate into a new day; logs UNLOCKING_ENABLED with reason=day_rollover). Logs UNLOCKING_DISABLED with until_date=. Refused for exempt accounts (ldorau / GER\ldorau), members of Administrators and domain accounts.'
    }
    [pscustomobject]@{
        Command     = 'enable-unlocking'
        Arguments   = '(none)'
        Description = 'Re-enable the TargetUsername local Windows account now (undo today''s disable-unlocking) so the target user can unlock the screen and sign in again; clears UnlockingDisabledDate in state.json. Locally (as administrator on the monitored computer) scripts\Enable-Unlocking.ps1 does the same. Logs UNLOCKING_ENABLED. If both disable-unlocking and enable-unlocking are in one commands.txt, the later line wins.'
    }
    [pscustomobject]@{
        Command     = 'upload-config'
        Arguments   = '(none)'
        Description = 'Upload the installed runtime config.json (AdministratorProfile\LoginTimeLogger\config.json) to ScpRemoteDirectory/config.json on the SCP host so it can be inspected or edited remotely.'
    }
    [pscustomobject]@{
        Command     = 'download-config'
        Arguments   = '(none)'
        Description = 'Download ScpRemoteDirectory/config.json from the SCP host and replace the installed runtime config.json (validated as JSON; ACL preserved when possible). The monitor reloads settings on the next poll (or on restart if update/restart is also queued).'
    }
    [pscustomobject]@{
        Command     = 'hibernate'
        Arguments   = '(none)'
        Description = 'Hibernate the local computer immediately (shutdown.exe /h) after the commands exchange finishes (remote clear + email). Requires hibernation to be enabled. When queued with restart, hibernate takes precedence (restart is skipped unless hibernate fails). Just before shutdown /h it also runs disable-unlocking for the current day (UNLOCKING_DISABLED ... reason=hibernate), so after resume the target user cannot unlock until the next day or enable-unlocking; a refused/failed disable never prevents the hibernate. Then writes HIBERNATE (threshold=now) to the day log and uploads today''s unlocked-time log one last time (single SCP attempt) before shutdown /h. Never runs when the current or TargetUsername account is ldorau or GER\ldorau.'
    }
    [pscustomobject]@{
        Command     = 'hibernate'
        Arguments   = 'HH:MM'
        Description = 'Schedule hibernate when today''s cumulative unlocked time (UnlockedSecondsToday) reaches HH:MM (hours may exceed 24, e.g. 04:00 or 10:30). Persisted to state.json so it survives update/restart; cleared at day rollover. When within five minutes of unlocked time of the threshold, shows a topmost dialog ("UWAGA: za MM:SS minut:sekund komputer zostanie zahibernowany !!!") with the real remaining unlocked time and OK to dismiss. If cumulative is already >= HH:MM when the command runs, hibernates immediately (no warning). A later hibernate with no argument hibernates now and clears any schedule. When the threshold is reached, the HIBERNATE line is written, disable-unlocking for the current day runs, and today''s unlocked-time log is uploaded one last time (single SCP attempt) just before shutdown /h. Never hibernates when the current or TargetUsername account is ldorau or GER\ldorau.'
    }
)

Write-Host 'Remote commands.txt verbs (one command per line on the remote host)' -ForegroundColor Cyan
Write-Host 'File: ScpUser@ScpHost:ScpRemoteDirectory/commands.txt' -ForegroundColor DarkGray
Write-Host 'Format: <command> [arg1] [arg2] ...' -ForegroundColor DarkGray
Write-Host 'Ignored: blank lines and lines starting with #' -ForegroundColor DarkGray
Write-Host ''

$i = 0
foreach ($c in $commands) {
    $i++
    Write-Host ('{0}. {1} {2}' -f $i, $c.Command, $c.Arguments) -ForegroundColor Yellow
    Write-Host ('   {0}' -f $c.Description)
    Write-Host ''
}

Write-Host 'Examples (remote commands.txt content):' -ForegroundColor Cyan
Write-Host '  update'
Write-Host '  restart'
Write-Host '  reset-time'
Write-Host '  reset-time 01:30:00'
Write-Host '  reset-time +00:15:00'
Write-Host '  reset-time -00:10:00'
Write-Host '  break'
Write-Host '  disable-break'
Write-Host '  enable-break'
Write-Host '  set-break'
Write-Host '  set-break f'
Write-Host '  set-break t'
Write-Host '  disable-unlocking'
Write-Host '  enable-unlocking'
Write-Host '  upload-config'
Write-Host '  download-config'
Write-Host '  hibernate'
Write-Host '  hibernate 04:00'
Write-Host '  update'
Write-Host '  reset-time 0'
