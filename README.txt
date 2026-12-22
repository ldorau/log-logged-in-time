Login Time Logger (Windows 11)
==============================

Background monitor that tracks how long a configured Windows account is logged
in with the screen unlocked. Time while logged in but the screen is locked
(Win+L) is not counted.

Pass AdminUsername (install owner) and TargetUsername (measured user) to
bootstrap/install. For testing, both may be the same account. Runtime config
is stored under the admin profile, e.g.:
  C:\Users\AdminName\LoginTimeLogger\config.json
ACL: that admin account + SYSTEM full control; target user is denied all
access (no read/write/execute) on config, logs, and Program Files sources
(SSH keys under LoginTimeLogger\ssh stay admin + SYSTEM only).

The monitor starts at system startup with elevated privileges (Scheduled Task
running as SYSTEM, Run level Highest). Log files are under the Administrator
profile; the measured user cannot read or write them.


Requirements
------------
- Windows 11
- PowerShell 5.1 or later (included with Windows)
- An Administrator account to install (run Status/Get-LockedTime as admin)
- AdminUsername and TargetUsername passed to bootstrap/install
- OpenSSH Client (scp.exe) when ScpOnLockEnabled=true
  (Install.ps1 installs the Windows capability if missing)
- Git for Windows when UpdateEnabled=true
  (Install.ps1 downloads and installs it if missing)


Installation
------------
One-file bootstrap (download only Bootstrap-Install.ps1 from GitHub):
  Elevated PowerShell:
    Set-ExecutionPolicy -Scope Process Bypass
    Invoke-WebRequest -Uri "https://raw.githubusercontent.com/ldorau/log-logged-in-time/main/Bootstrap-Install.ps1" -OutFile "$env:TEMP\Bootstrap-Install.ps1"
    & "$env:TEMP\Bootstrap-Install.ps1" -AdminUsername AdminName -TargetUsername UserName -StartNow
  Args: (1) admin account (2) measured user (may be the same for testing).
  Installs Git if needed, clones, runs Install.ps1.

From an existing clone:
  .\scripts\Install.ps1 -AdminUsername AdminName -TargetUsername UserName -StartNow
  Follow INSTALL.txt for status/uninstall. Optional: .\scripts\Test-LockCycle.ps1


How unlocked time is measured
-----------------------------
Every few seconds the monitor queries Windows Terminal Services APIs
(WTSEnumerateSessions / WTSSessionInfoEx) for sessions owned by TargetUsername
from the config file. Time is counted only when that session is Active and
not locked.

Gaps caused by sleep or hibernate are capped so they are not credited as
unlocked time.


Log files (admin profile only)
------------------------------
Default location (example AdministratorProfile=C:\Users\AdminName):
  C:\Users\AdminName\LoginTimeLogs

  unlocked-time-YYYY-MM-DD.log  - lock/unlock transitions, heartbeats, day total
  unlocked-time-summary.csv     - one row per completed day
  state.json                    - running total for the current day
  service-YYYY-MM-DD.log        - monitor diagnostics (one file per day)

Daily log fields (unlocked-time-YYYY-MM-DD.log):
  cumulative_today=
    Total unlocked time so far today (current calendar day), as HH:MM:SS.
    Appears on UNLOCKED_ACTIVE, LOCKED_OR_AWAY, and HEARTBEAT lines and
    grows while the session is unlocked.

  unlocked=
    Meaning depends on the line type:
      HEARTBEAT  - boolean: is the user unlocked right now? (True/False)
      DAY_TOTAL  - duration: final unlocked total for the day that just
                   ended (HH:MM:SS), plus hours in (1.50h)

  Difference:
    cumulative_today=     running counter for today
    DAY_TOTAL unlocked=   same kind of counter, but the closed total for
                          a past day (written at day rollover; the line
                          timestamp is when rollover ran, and the line is
                          appended to that ended day's log file)
    On HEARTBEAT, unlocked= is not a duration — only locked/unlocked
    status; the duration is still cumulative_today=

Error log (same admin profile; separate from daily time logs):
  C:\Users\AdminName\LoginTimeLogger\errors-YYYY-MM-DD.log (one file per day)
  All script errors/warnings are printed to the screen and appended here.

Self-update (on by default; UpdateEnabled=true):
  When online, compares allowlisted GitHub tip to
  C:\Program Files\LoginTimeLogger\installed-commit.txt
  If different: sync LoginTimeLogger\repo, refresh Program Files, restart
  via the scheduled task.
  Offline: retry in 10 minutes.
  Git for Windows is installed (Authenticode-checked) when UpdateEnabled=true.
  Set UpdateEnabled=false to disable.

SCP on lock (opt-in; ScpOnLockEnabled=false by default):
  When enabled, on each lock copies the two newest unlocked-time-*.log files
  and all error logs via OpenSSH scp to ScpUser@ScpHost:ScpRemoteDirectory/
  using an SSH key
  (default <AdministratorProfile>\LoginTimeLogger\ssh\id_ed25519).
  Also reconciles an outbound firewall Allow for ScpHost:ScpPort
  (scripts\Allow-ScpOutboundFirewall.ps1) at Install and once per daily update.

Email alerts (optional SMTP / Gmail app password):
  <AdministratorProfile>\LoginTimeLogger\smtp.json
  Admin + SYSTEM ACL only (target users cannot read). Enable and fill
  host/port/from/to/username/password. Alerts on update/SCP/DNS-force/Status
  failures and other ERROR fatals (cooldown between duplicate keys).


Project layout
--------------
  Bootstrap-Install.ps1       - one-file bootstrap (Git + clone + Install.ps1)
  config\config.json          - optional settings template (accounts are CLI args)
  src\LoginTimeLogger.ps1     - background monitor (reads runtime config)
  src\SessionQuery.cs         - session/lock detection helpers
  src\Update-Check.ps1        - daily GitHub self-update helper
  src\Scp-OnLock.ps1          - copy time + error logs via scp on lock
  scripts\Install.ps1         - installs task; writes runtime config under Administrator
  scripts\Reinstall.ps1       - git pull (optional) + Install.ps1 -StartNow
  scripts\Test-ScpOnLock.ps1  - test remote log copy (SCP on lock) + debug
  scripts\Copy-LogsViaScp.ps1 - manual SCP of all day logs + errors + summary + state
  scripts\Allow-ScpOutboundFirewall.ps1 - outbound Allow for ScpHost:ScpPort
  scripts\Uninstall.ps1       - remove scheduled task
  scripts\Status.ps1          - show task state and today's total
  scripts\Get-LockedTime.ps1  - estimate locked/away time from daily logs
  scripts\Test-Session.ps1    - list sessions / test unlock detection
  scripts\Test-LockCycle.ps1  - lock/unlock calibration for current user
  scripts\Test-WtsLockProbe.ps1 - one-account WTS lock probe (Win+L)
  scripts\WtsLockProbe.ps1    - background worker for Test-WtsLockProbe
  scripts\Invoke-UnlockedTimeInvestigation.ps1 - two-account investigation
  scripts\Invoke-UnlockedTimeInvestigation-OneAccount.ps1 - one-account investigation
  src\Common-Error.ps1        - screen + Administrator error log helper
  INSTALL.txt                 - installation guide
  README.txt                  - this file


Notes
-----
- Account args: local SAM, DOMAIN\user, or user@upn.domain
  (not the display name). Unknown lock state is treated as locked
  (fail closed — time is not counted).
- Supported on Windows 11 Home. Pass -AdminUsername for a real elevated
  user (for example AdminName -> C:\Users\AdminName). The built-in
  Administrator account / BUILTIN\Administrators group is not required.
- The target user cannot read, write, or execute logs/config/sources;
  only the install admin and SYSTEM can.
