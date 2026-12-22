# Login Time Logger (Windows 11)

Background monitor that tracks how long a configured Windows account is logged in **with the screen unlocked**. Time while logged in but locked (Win+L) is excluded.

Pass two account names at install time: **AdminUsername** (owns config/logs) and **TargetUsername** (measured unlocked time; `user`, `DOMAIN\user`, or `user@upn.domain`). For testing, both may be the same account. On install, the runtime config is written under the admin profile:

`<AdministratorProfile>\LoginTimeLogger\config.json` (for example `C:\Users\AdminName\LoginTimeLogger\config.json`)

That file (and the logs) are ACL-owned by the **AdministratorProfile account + SYSTEM** (not `BUILTIN\Administrators`). The measured target user is **denied FullControl** (no read, write, or execute) on config, logs, and `Program Files\LoginTimeLogger` sources/scripts. `LoginTimeLogger\ssh` (private keys) stays admin + SYSTEM only. The startup task reads that config copy.

Runs at system startup with elevated privileges (Scheduled Task as `SYSTEM`, Run level Highest).

## Requirements

- Windows 11
- PowerShell 5.1+ (built in)
- An Administrator account to install
- Admin and measured account names passed to bootstrap/install
- OpenSSH Client (`scp.exe`) when `ScpOnLockEnabled` is true — `Install.ps1` installs the Windows OpenSSH Client capability if missing
- Git for Windows when `UpdateEnabled` is true — `Install.ps1` downloads and installs it if missing

## Configure

`AdminUsername` and `TargetUsername` are **script arguments** (not required in the template before install). Optional settings remain in `config/config.json`:

```json
{
  "AdminUsername": "",
  "TargetUsername": "",
  "AdministratorProfile": "",
  "LogDirectory": "",
  "PollIntervalSeconds": 5,
  "UpdateEnabled": true,
  "UpdateRepoUrl": "https://github.com/ldorau/log-logged-in-time.git",
  "UpdateBranch": "main",
  "UpdateClonePath": "",
  "ServerDNS": "",
  "ScpOnLockEnabled": false,
  "ScpHost": "",
  "ScpUser": "",
  "ScpRemoteDirectory": "",
  "ScpPort": 22,
  "ScpIdentityFile": "",
  "ScpKnownHostsFile": ""
}
```

Account forms: `UserName`, `CONTOSO\UserName`, or `UserName@contoso.com`. Leave `LogDirectory` empty to use `<AdministratorProfile>\LoginTimeLogs` (derived from `AdminUsername` as `C:\Users\<sam>`).

Unknown lock state is treated as **locked** (fail closed). The startup task uses `-WindowStyle Hidden`. Verify lock detection with `Test-Session.ps1` while locked from another session when relying on WTS flags.

### Self-update

**On by default** (`UpdateEnabled: true`). Once per day the monitor compares the installed commit to the latest `main` tip on the allowlisted GitHub repo (`https://github.com/ldorau/log-logged-in-time.git` only). If they differ, it syncs the clone, refreshes Program Files, and restarts via the scheduled task. Offline checks retry every 10 minutes. Git for Windows is installed (Authenticode-verified) when updates are enabled. Set `UpdateEnabled: false` to disable.

After publishing updated files, self-update also merges **new** fields from the repo templates (`config/config.json`, `config/smtp.json`) into the installed `<AdministratorProfile>\LoginTimeLogger\config.json` and `smtp.json`. Existing values are left unchanged; only missing keys (and nested missing keys) are added with template defaults. Merges also run on the daily up-to-date path (idempotent retry). Rewrites use in-place writes and re-assert admin + `SYSTEM` ACL on `smtp.json` (fail closed if the admin SID cannot be resolved).

### Unlock-time quota warning + lock

**On by default for new installs** (`UnlockQuotaEnabled: true` in the installed runtime config). If the key is **missing**, the monitor treats it as **disabled** (safe for older configs). Each time the target accumulates another `UnlockQuotaMinutes` (default **60**) of unlocked time for the day, the monitor launches a **blocking** topmost countdown window (“Twoje oczy…”) **in that user’s session** for `UnlockQuotaWarnSeconds` (default **3**), then calls `LockWorkStation` from a process created in the same session (`CreateProcessAsUser` / WTS user token). After that, the screen must stay **locked for `UnlockQuotaMinBreakMinutes` (default **5**) of actual locked time**—only locked time counts down; unlocking early re-shows the warning and re-locks with no unlocked credit, **unless** locked/inactive time in the last **`UnlockQuotaMinutes`** already meets that minimum (min-break clears; no re-prompt). If the target was already locked/inactive for at least that many minutes during the last **`UnlockQuotaMinutes`** (rolling window), the forced break is **skipped** at quota fire (bucket advances; `UNLOCK_QUOTA_SKIPPED` is logged). That is a real screen lock for the target user—not a SYSTEM-session lock. Set `UnlockQuotaEnabled: false` to disable. Remote `commands.txt` verb `disable-break` skips this hourly forced rest for the **current calendar day only** (auto re-enabled next day). Just before a forced break would start (hourly or after `Postpone-Break.ps1`), if a process whose name contains `minecraft` (case-insensitive) is running, the break is not started and `disable-break` is applied for the rest of the day (`DISABLE_FORCED_BREAK … reason=minecraft` in the day log); skipped when the current account or `TargetUsername` is `ldorau` / `GER\ldorau`.

Existing installs that receive `UnlockQuota*` via **self-update** merge get `UnlockQuotaEnabled: false` (opt-in); set it to `true` in the runtime config to enable. `Restart.ps1` merges missing keys with the template default (`true`) so an explicit admin restart turns the feature on when the keys were absent.

### SCP on lock

**Off by default** (`ScpOnLockEnabled: false`). When enabled, each time the target session leaves unlocked-active (screen lock / away), the monitor runs `scp` to copy:

- the **two newest** `unlocked-time-*.log` files under `LogDirectory`
- today's and yesterday's per-day error logs (`errors-YYYY-MM-DD.log`, plus any `*error*.log` under `LogDirectory`)
- today's and yesterday's per-day service logs (`service-YYYY-MM-DD.log`)

to `ScpUser@ScpHost:ScpRemoteDirectory/`. Uses OpenSSH `scp.exe` with key auth (`BatchMode=yes`), `ServerAliveInterval` keepalives, and a **payload-scaled hard process timeout** (90–600s) so a stalled transfer cannot block the monitor for hours. Defaults for empty key paths:

- `ScpIdentityFile` → `<AdministratorProfile>\LoginTimeLogger\ssh\id_ed25519`
- `ScpKnownHostsFile` → `<AdministratorProfile>\LoginTimeLogger\ssh\known_hosts`

`Install.ps1` installs OpenSSH Client if `scp.exe` is missing and generates an ed25519 key at `ScpIdentityFile` when that file does not exist (prints the public key to add to the remote `authorized_keys`). Keys are ACL-protected for admin + `SYSTEM` only. You can also run `.\scripts\Test-ScpOnLock.ps1 -GenerateIdentity` to create the key without a full reinstall.

When SCP-on-lock is enabled, Install and the daily self-update check also reconcile an outbound Windows Firewall **Allow** rule for `ScpHost:ScpPort` (`scripts/Allow-ScpOutboundFirewall.ps1`, prefix `SCP-Allow:`).

When `ScpHost` / `ScpUser` / `ScpRemoteDirectory` are set, the monitor also runs a **1‑minute** cycle. It starts by checking the machine’s **primary IPv4** (skipped entirely when the current account or `TargetUsername` is `ldorau` or `GER\ldorau`): if the address does **not** start with `192.168.`, it emails that IP (retries until SMTP send succeeds; hibernate is deferred if email cannot be confirmed), then immediately hibernates via `shutdown /h`. Hibernate is also **never** performed for those exempt accounts on any other hibernate path. Otherwise it continues with lock-signal check, heartbeat, **ICMP-ping** of `ScpHost` when `ScpHost` + `ScpUser` and SMTP alerts are configured (the host counts as down only after **5 failed pings in a row**; shorter misses are logged as `SCP_PING_MISS` and ignored; then unreachable emails with exponential spacing **1, 2, 4, 8, 16, 32…** minutes; recovery email when the host answers again; skipped if those are missing — `ScpRemoteDirectory` / `ScpIdentityFile` not required for ping), then upload of today’s unlocked-time log, then (only if that upload succeeded) a retry of a failed previous-day upload (see below). At the **end** of that cycle it:

1. Downloads `ScpRemoteDirectory/commands.txt` → `LogDirectory\commands\commands.txt` (missing remote file is OK; any other SCP failure is **FATAL**)
2. Immediately uploads a **0-byte** `LogDirectory\commands-empty\commands.txt` to overwrite the remote `commands.txt` (SCP failure is **FATAL**)
3. Reads each non-empty, non-`#` line as `<command> [args…]`, logs a set `-x` style transcript under `LogDirectory\commands\commands-run-YYYY-MM-DD-HHmmss.log`, and emails that transcript **inlined at the start of the body** (not as an attachment) only when the downloaded file is **non-empty** (size &gt; 0). Supported commands: `update` (force repo sync/publish), `restart` (restart the monitor), `reset-time` / `reset-time TIME` / `reset-time +TIME` / `reset-time -TIME` (same semantics as `Reset-CumulativeTime.ps1`), `break` (countdown + lock on the target desktop), `disable-break` (skip hourly Twoje-oczy forced rest for today only; persisted to `state.json` before update/restart, cleared next day), `enable-break` (undo today's `disable-break`, remote or automatic; next forced break at the next quota boundary), `set-break` / `set-break t|f` (persist `UnlockQuotaEnabled` in runtime config; default **t**; pending saved to `state.json` before update/restart, cleared after `config.json` write), `disable-unlocking` / `enable-unlocking` (disable / re-enable the `TargetUsername` local Windows account so a locked screen cannot be unlocked; applied immediately, for the current day only like `disable-break` — the day is saved to `state.json` and the account is re-enabled automatically on the first poll of a later day; refused for exempt, administrator and domain accounts), `upload-config` (push local `AdministratorProfile\LoginTimeLogger\config.json` to `ScpRemoteDirectory/config.json`), `download-config` (pull remote `config.json` into the installed runtime config and reload on the next poll), `hibernate` (hibernate now via `shutdown /h` after remote clear + email), `hibernate HH:MM` (hibernate when today’s cumulative unlocked time reaches that threshold; 5‑minute OK warning dialog beforehand; persisted in `state.json`); both forms run `disable-unlocking` for the current day just before `shutdown /h` (`reason=hibernate`; a refused/failed disable never prevents the hibernate), write a `HIBERNATE` line to the day log (`threshold=now` for the immediate form), and then upload today's unlocked-time log one last time (single attempt) so that line reaches the SCP host before the machine hibernates. Then deletes the local download.

List every remote command with arguments and description:

```powershell
.\scripts\Show-RemoteCommands.ps1
```

To upload a fuller set **manually** (every `unlocked-time-*.log`, all error logs, `debug.log`, every `*.csv` under `LogDirectory`, and `state.json`):

```powershell
.\scripts\Copy-LogsViaScp.ps1 -Force
```

### Email alerts (SMTP)

Optional. Install creates `<AdministratorProfile>\LoginTimeLogger\smtp.json` (admin + `SYSTEM` only; the measured user cannot read it). Template also lives at `config/smtp.json` in the repo (disabled, empty secrets).

Set `Enabled` to `true` and fill `SmtpHost`, `SmtpPort`, `UseSsl`, `From`, `To`, `Username`, and `Password` (Gmail: `smtp.gmail.com`, port `587`, app password). Alerts cover update failures, SCP auth failures, DNS-force skips/failures, Status FAIL lines, and other ERROR-level fatals. Duplicate alerts for the same key are suppressed for `CooldownMinutes` (default 60).

## Install

### One-file bootstrap (download only `Bootstrap-Install.ps1`)

From an **elevated** PowerShell prompt (no prior clone needed):

```powershell
Set-ExecutionPolicy -Scope Process Bypass
Invoke-WebRequest `
  -Uri 'https://raw.githubusercontent.com/ldorau/log-logged-in-time/main/Bootstrap-Install.ps1' `
  -OutFile "$env:TEMP\Bootstrap-Install.ps1"
& "$env:TEMP\Bootstrap-Install.ps1" -AdminUsername AdminName -TargetUsername UserName -StartNow
```

Arguments (required, positional): **1)** `AdminUsername` — administrative account for install/config/logs; **2)** `TargetUsername` — account to measure. For testing, both may be the same account. The bootstrap installs Git if missing, clones to `%USERPROFILE%\log-logged-in-time`, then runs `scripts\Install.ps1` with those accounts. Optional: `-ClonePath`, `-Force`.

### From an existing clone

Open an **elevated** PowerShell prompt in this folder:

```powershell
Set-ExecutionPolicy -Scope Process Bypass
.\scripts\Install.ps1 -AdminUsername AdminName -TargetUsername UserName -StartNow
```

`Install.ps1` stores the runtime config under `C:\Users\<AdminUsername>\...` and points the scheduled task at that path.

## Verify lock detection

```powershell
.\scripts\Test-Session.ps1
.\scripts\Test-LockCycle.ps1   # interactive for current user; no Admin files
.\scripts\Test-WtsLockProbe.ps1  # one-account WTS probe (Win+L; no second session)
```

## Status / logs

```powershell
.\scripts\Status.ps1
.\scripts\Get-LockedTime.ps1          # estimate locked/away time from log transitions
.\scripts\Get-LockedTime.ps1 -AllDays
.\scripts\Show-RemoteCommands.ps1     # list remote commands.txt verbs/args
.\scripts\Reset-CumulativeTime.ps1              # set today's cumulative to 0
.\scripts\Reset-CumulativeTime.ps1 01:30:00     # set to 1h30m
.\scripts\Reset-CumulativeTime.ps1 +00:15:00    # add 15m
.\scripts\Reset-CumulativeTime.ps1 '-00:10:00'  # subtract 10m (quote the leading '-')
.\scripts\Postpone-Break.ps1          # postpone the forced break in progress by 10 min
.\scripts\Postpone-Break.ps1 30       # ... by 30 min (again while postponed = extend)
.\scripts\Enable-Unlocking.ps1        # local enable-unlocking: re-enable the target account now
.\scripts\Copy-LogsViaScp.ps1 -Force  # manual SCP of all day logs + errors + CSVs + state + config.json
```

**Unlocked-time logs** (when the target user was logged in with the screen unlocked):

`C:\Users\AdminName\LoginTimeLogs\` (example when `AdministratorProfile` is `C:\Users\AdminName`)

That is `LogDirectory` from config, or `<AdministratorProfile>\LoginTimeLogs` when `LogDirectory` is empty.

| File | Contents |
|------|----------|
| `unlocked-time-YYYY-MM-DD.log` | Lock/unlock transitions, heartbeats, day total, manual cumulative tags |
| `unlocked-time-summary.csv` | One row per completed day (`Date;UnlockedSeconds;UnlockedHours;TargetUsername`) |
| `previous-day-date.txt` | Date (`YYYY-MM-DD`) of the day that ended at the last day rollover; overwritten at every rollover |
| `previous-day-uploaded.txt` | Date of the last previous day whose logs were uploaded (see below) |

**Previous-day upload.** At every day rollover (when `ScpHost` / `ScpUser` / `ScpRemoteDirectory` / `ScpIdentityFile` are set), the monitor uploads every file whose name contains the date from `previous-day-date.txt` — under `LogDirectory` (recursive: `unlocked-time-YYYY-MM-DD.log`, `service-YYYY-MM-DD.log`, `bhist\log-history-*-YYYY-MM-DD.csv`, …) and `errors-YYYY-MM-DD.log` next to the error log. On success it writes that date to `previous-day-uploaded.txt`; until then the 1‑minute cycle retries (also after a restart or update), but only in a cycle where the upload of today’s unlocked-time log has just succeeded, so an unreachable host does not stall the monitor twice per minute.
| `state.json` | Running total for the current day |
| `service-YYYY-MM-DD.log` | Monitor diagnostics (one file per day) |
| `debug.log` | Verbose traces (e.g. remote `break` dialog/launch) |

### Daily log field meanings (`unlocked-time-YYYY-MM-DD.log`)

**`cumulative_today=`**  
Total unlocked time **so far today** (current calendar day), as `HH:MM:SS`.  
It appears on `UNLOCKED_ACTIVE`, `LOCKED_OR_AWAY`, `HEARTBEAT`, and manual cumulative tags below, and grows while the session is unlocked.

**Event tags**

| Tag | Meaning |
|-----|--------|
| `UNLOCKED_ACTIVE` / `LOCKED_OR_AWAY` | Session became unlocked-active or locked/away |
| `HEARTBEAT` | Periodic status sample |
| `DAY_TOTAL` | Closed total for the day that just ended |
| `CUMULATIVE_RESET` | `Reset-CumulativeTime.ps1` set today's counter to 0 |
| `CUMULATIVE_SET` | `Reset-CumulativeTime.ps1` set today's counter to an absolute time |
| `CUMULATIVE_ADD` | `Reset-CumulativeTime.ps1` added (`+TIME`) |
| `CUMULATIVE_DEC` | `Reset-CumulativeTime.ps1` subtracted (`-TIME`) |
| `BREAK_POSTPONED` | `Postpone-Break.ps1` cancelled the forced break in progress until `until=` (`break_remaining_was=` = locked time it still needed) |
| `BREAK_RESUMED` | Postponement ended; a full `min_break=` forced break started |
| `DISABLE_FORCED_BREAK` | Hourly forced breaks disabled for `until_date=` (`disable-break`, or `reason=minecraft`) |
| `ENABLE_FORCED_BREAK` | Remote `enable-break` re-enabled them (`was_disabled_for=` = the day that was disabled) |
| `UNLOCKING_DISABLED` | Remote `disable-unlocking` disabled the target account (`account=`) until the end of `until_date=`; its locked screen cannot be unlocked |
| `UNLOCKING_ENABLED` | The target account was re-enabled (`account=`): remote `enable-unlocking`, `reason=Enable-Unlocking.ps1`, or `reason=day_rollover` (`was_disabled_for=` = the day that was disabled) |

Manual cumulative lines also include `previous=` (value before the change) and `adjustment=` (requested delta or absolute).

**`unlocked=`** — two different meanings by line type:

| Line | Meaning |
|------|--------|
| `HEARTBEAT` | **Boolean:** is the user unlocked right now? (`True` / `False`) |
| `DAY_TOTAL` | **Duration:** final unlocked total for the **day that just ended** (`HH:MM:SS`), plus hours in `(1.50h)` |

**Difference**

- `cumulative_today=` = running counter for **today**
- `DAY_TOTAL`’s `unlocked=` = same kind of counter, but the **closed total for a past day** (written at day rollover; the line timestamp is when rollover ran, and the line is appended to that ended day’s log file)
- On `HEARTBEAT`, `unlocked=` is **not** a duration — only locked/unlocked status; the duration is still `cumulative_today=`

**Error log** (install, monitor, and helper failures — separate from the daily time logs):

`<AdministratorProfile>\LoginTimeLogger\errors-YYYY-MM-DD.log`, one file per day (example: `C:\Users\AdminName\LoginTimeLogger\errors-2026-12-22.log`)

Errors are also printed to the screen. If that path is not writable, a fallback is used: `%TEMP%\LoginTimeLogger\errors-YYYY-MM-DD.log`.

## Reinstall

From an elevated PowerShell in a git clone of this repo:

```powershell
.\scripts\Reinstall.ps1
```

Pulls `origin/main` when possible, then runs `Install.ps1 -StartNow`. Account names come from the installed runtime config (`AdminUsername` / `TargetUsername`). Pass `-ConfigPath` if needed, or `-SkipGitPull` to reinstall without fetching.

## Uninstall

```powershell
.\scripts\Uninstall.ps1
# also delete logs:
.\scripts\Uninstall.ps1 -RemoveLogs
```

## How unlocked time is measured

Every few seconds the monitor calls Windows Terminal Services APIs (`WTSEnumerateSessions` / `WTSSessionInfoEx`) for sessions owned by `TargetUsername` from the config file. Seconds are counted only when that session is **Active** and **not locked**.

Gaps larger than a short cap (sleep/hibernate) are not credited as unlocked time.

## Notes

- Use a real account id (SAM / `DOMAIN\user` / UPN), not a display name.
- The target user cannot read or write logs, config, or installed sources/scripts; only the install admin (and SYSTEM) can.
- Supported on **Windows 11 Home**. Pass `-AdminUsername` for a real elevated user (for example `AdminName` → `C:\Users\AdminName`). The built-in Administrator account is not required.
- See `INSTALL.txt` for a full plain-text install guide.
