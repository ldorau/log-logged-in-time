# Shared verbose error formatting and dual logging for LoginTimeLogger scripts.
# Dot-source this file from install/monitor/helper scripts.
#
# Every error/warning is printed to the screen and appended to a separate file
# under the Administrator profile:
#   <AdministratorProfile>\LoginTimeLogger\errors-yyyy-MM-dd.log (one file per day)
#
# FATAL errors must use Write-FatalError (or Write-ErrorMessage -Level ERROR /
# Write-VerboseError without -Level Warning). That path always:
#   1) prints to the screen
#   2) appends to today's errors-yyyy-MM-dd.log
#   3) sends an SMTP alert when smtp.json is enabled (see Common-Smtp.ps1)
#
# WARN-level messages are screen+log only (no auto-email) unless the caller
# sends a custom Send-LoginTimeSmtpAlert (e.g. with attachments).

$script:LoginTimeErrorLogPath = $null
# Set by Write-FatalError so outer catch blocks (including parent scripts that
# invoked a child with &) can avoid double-reporting. Global so nested
# & script.ps1 scopes share the flag.
if (-not (Get-Variable -Name LoginTimeFatalAlreadyReported -Scope Global -ErrorAction SilentlyContinue)) {
    $global:LoginTimeFatalAlreadyReported = $false
}

# Optional SMTP helper (same folder). Missing file is fine for older installs.
$script:LoginTimeSmtpHelperPath = Join-Path $PSScriptRoot 'Common-Smtp.ps1'
if (-not (Test-Path -LiteralPath $script:LoginTimeSmtpHelperPath)) {
    # When dot-sourced via full path, $PSScriptRoot may be empty in PS 5.1.
    if ($MyInvocation.MyCommand.Path) {
        $script:LoginTimeSmtpHelperPath = Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) 'Common-Smtp.ps1'
    }
}
if ((Test-Path -LiteralPath $script:LoginTimeSmtpHelperPath) -and -not (Get-Command Send-LoginTimeSmtpAlert -ErrorAction SilentlyContinue)) {
    . $script:LoginTimeSmtpHelperPath
}

function Initialize-EnglishErrorCulture {
    <#
      Force en-US so .NET / Win32 exception text is English on non-English Windows.
    #>
    try {
        $en = [System.Globalization.CultureInfo]::GetCultureInfo('en-US')
        [System.Globalization.CultureInfo]::DefaultThreadCurrentCulture = $en
        [System.Globalization.CultureInfo]::DefaultThreadCurrentUICulture = $en
        [System.Threading.Thread]::CurrentThread.CurrentCulture = $en
        [System.Threading.Thread]::CurrentThread.CurrentUICulture = $en
    }
    catch { }
}

function Get-SocketErrorMessageEnglish {
    param([System.Net.Sockets.SocketError]$Code)
    switch ($Code) {
        ([System.Net.Sockets.SocketError]::ConnectionReset) {
            return 'An existing connection was forcibly closed by the remote host.'
        }
        ([System.Net.Sockets.SocketError]::ConnectionAborted) {
            return 'An established connection was aborted by the software in your host machine.'
        }
        ([System.Net.Sockets.SocketError]::ConnectionRefused) {
            return 'No connection could be made because the target machine actively refused it.'
        }
        ([System.Net.Sockets.SocketError]::TimedOut) {
            return 'A connection attempt failed because the connected party did not properly respond after a period of time, or established connection failed because connected host has failed to respond.'
        }
        ([System.Net.Sockets.SocketError]::HostNotFound) {
            return 'No such host is known.'
        }
        ([System.Net.Sockets.SocketError]::NetworkUnreachable) {
            return 'A socket operation was attempted to an unreachable network.'
        }
        ([System.Net.Sockets.SocketError]::HostUnreachable) {
            return 'A socket operation was attempted to an unreachable host.'
        }
        ([System.Net.Sockets.SocketError]::Shutdown) {
            return 'A request to send or receive data was disallowed because the socket had already been shut down.'
        }
        ([System.Net.Sockets.SocketError]::NotConnected) {
            return 'A request to send or receive data was disallowed because the socket is not connected.'
        }
        default {
            return ('Socket error: {0} ({1})' -f [int]$Code, $Code)
        }
    }
}

function Get-Win32ErrorMessageEnglish {
    param([int]$NativeErrorCode)
    $prevUi = $null
    $prevCult = $null
    try {
        $en = [System.Globalization.CultureInfo]::GetCultureInfo('en-US')
        $prevUi = [System.Threading.Thread]::CurrentThread.CurrentUICulture
        $prevCult = [System.Threading.Thread]::CurrentThread.CurrentCulture
        [System.Threading.Thread]::CurrentThread.CurrentUICulture = $en
        [System.Threading.Thread]::CurrentThread.CurrentCulture = $en
        return ([System.ComponentModel.Win32Exception]::new($NativeErrorCode)).Message
    }
    catch {
        return ('Win32 error {0} (0x{0:X8})' -f $NativeErrorCode)
    }
    finally {
        try {
            if ($null -ne $prevUi) {
                [System.Threading.Thread]::CurrentThread.CurrentUICulture = $prevUi
            }
            if ($null -ne $prevCult) {
                [System.Threading.Thread]::CurrentThread.CurrentCulture = $prevCult
            }
        }
        catch { }
    }
}

function Get-SingleExceptionMessageEnglish {
    <#
      English text for one exception object (no inner walk).
    #>
    param([AllowNull()]$Exception)

    if ($null -eq $Exception) {
        return ''
    }
    try {
        if ($Exception -is [System.Net.Sockets.SocketException]) {
            return (Get-SocketErrorMessageEnglish -Code $Exception.SocketErrorCode)
        }
        if ($Exception -is [System.ComponentModel.Win32Exception]) {
            return (Get-Win32ErrorMessageEnglish -NativeErrorCode ([int]$Exception.NativeErrorCode))
        }
        # Localized IOException often wraps SocketException on non-English Windows.
        if ($Exception -is [System.IO.IOException] -and
            $null -ne $Exception.InnerException -and
            $Exception.InnerException -is [System.Net.Sockets.SocketException]) {
            return 'Unable to write data to the transport connection'
        }
        return ([string]$Exception.Message)
    }
    catch {
        try { return [string]$Exception.Message } catch { return $Exception.ToString() }
    }
}

function Get-ExceptionMessageEnglish {
    <#
      Build an English message from an exception chain. Prefer SocketError /
      Win32 codes over OS-localized Exception.Message (Polish etc.).
    #>
    param(
        [AllowNull()]$Exception,
        [switch]$ThisLevelOnly
    )

    if ($null -eq $Exception) {
        return ''
    }

    Initialize-EnglishErrorCulture

    if ($ThisLevelOnly) {
        $one = Get-SingleExceptionMessageEnglish -Exception $Exception
        if ([string]::IsNullOrWhiteSpace($one)) {
            try { return [string]$Exception.ToString() } catch { return 'Unknown error' }
        }
        return $one.Trim()
    }

    $parts = New-Object System.Collections.Generic.List[string]
    $cur = $Exception
    $depth = 0
    while ($null -ne $cur -and $depth -lt 8) {
        $piece = Get-SingleExceptionMessageEnglish -Exception $cur
        if (-not [string]::IsNullOrWhiteSpace($piece)) {
            # Avoid duplicating the same text when outer IOException already
            # embeds the inner English message after culture init.
            $dup = $false
            foreach ($existing in @($parts)) {
                if ($existing -eq $piece -or $existing.Contains($piece) -or $piece.Contains($existing)) {
                    $dup = $true
                    break
                }
            }
            if (-not $dup) {
                $parts.Add($piece.Trim())
            }
        }
        try { $cur = $cur.InnerException } catch { $cur = $null }
        $depth++
    }

    if ($parts.Count -eq 0) {
        try { return [string]$Exception.ToString() } catch { return 'Unknown error' }
    }
    return ($parts -join ': ')
}

# Apply as soon as shared error helpers load (monitor, install, SMTP, etc.).
Initialize-EnglishErrorCulture

function Normalize-AccountNameForExemptCompare {
    param([string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) {
        return ''
    }
    $n = $Name.Trim() -replace '/', '\'
    while ($n.Contains('\\')) {
        $n = $n.Replace('\\', '\')
    }
    return $n
}

function Test-IsLoginTimeExemptAccount {
    <#
      True when Name is ldorau or GER\ldorau (case-insensitive).
    #>
    param([string]$Name)
    $n = Normalize-AccountNameForExemptCompare -Name $Name
    if ([string]::IsNullOrWhiteSpace($n)) {
        return $false
    }
    return ($n -ieq 'ldorau' -or $n -ieq 'GER\ldorau')
}

function Test-ShouldSkipForExemptAccount {
    <#
      True when the current process identity or TargetUsername is an exempt
      account (ldorau / GER\ldorau). Returns @{ Skip; Account }.
    #>
    param([string]$TargetUsername = '')

    $names = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($TargetUsername)) {
        $names.Add($TargetUsername.Trim())
    }
    if (-not [string]::IsNullOrWhiteSpace($env:USERNAME)) {
        $names.Add($env:USERNAME.Trim())
        if (-not [string]::IsNullOrWhiteSpace($env:USERDOMAIN)) {
            $names.Add(('{0}\{1}' -f $env:USERDOMAIN.Trim(), $env:USERNAME.Trim()))
        }
    }
    try {
        $idName = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        if (-not [string]::IsNullOrWhiteSpace($idName)) {
            $names.Add($idName)
        }
    }
    catch { }

    foreach ($raw in @($names)) {
        if (Test-IsLoginTimeExemptAccount -Name $raw) {
            return @{
                Skip    = $true
                Account = (Normalize-AccountNameForExemptCompare -Name $raw)
            }
        }
    }
    return @{ Skip = $false; Account = '' }
}

function Get-DefaultAdministratorProfile {
    # Prefer the current interactive/elevated user's profile (e.g. C:\Users\AdminName).
    # Do not require the built-in Administrator account.
    if (-not [string]::IsNullOrWhiteSpace($env:USERPROFILE) -and
        ($env:USERPROFILE -notmatch '\\System32\\config\\systemprofile$')) {
        return $env:USERPROFILE
    }
    if (-not [string]::IsNullOrWhiteSpace($env:USERNAME) -and ($env:USERNAME -ne 'SYSTEM')) {
        return (Join-Path $env:SystemDrive ('Users\{0}' -f $env:USERNAME))
    }
    return (Join-Path $env:SystemDrive 'Users\Administrator')
}

function Get-OptionalPropertyValue {
    <#
      StrictMode-safe property read. ConvertFrom-Json omits missing keys; under
      Set-StrictMode, $obj.Missing throws PropertyNotFoundStrict.
    #>
    param(
        [AllowNull()]$InputObject,
        [Parameter(Mandatory)][string]$Name
    )
    if ($null -eq $InputObject) {
        return $null
    }
    $prop = $InputObject.PSObject.Properties[$Name]
    if ($null -eq $prop) {
        return $null
    }
    return $prop.Value
}

function ConvertTo-UInt32Code {
    <#
      Normalize Task Scheduler LastTaskResult (HRESULT-like) to UInt32.
      Hosts may return signed Int32 (-2147020576) or unsigned 2147946720 for
      0x800710E0; PowerShell [uint32]/[int32] casts overflow either way.
      Prefer numeric widening before any [int32] cast so large
      unsigned forms (string/decimal/int64) never hit
      OverflowException.
    #>
    param([AllowNull()]$Value)
    if ($null -eq $Value) {
        return [uint32]0
    }
    if ($Value -is [uint32]) {
        return [uint32]$Value
    }
    if ($Value -is [uint16] -or $Value -is [byte]) {
        return [uint32]$Value
    }
    if ($Value -is [int32] -or $Value -is [int16] -or $Value -is [sbyte]) {
        return [BitConverter]::ToUInt32([BitConverter]::GetBytes([int32]$Value), 0)
    }

    # Int64 / UInt64 / Decimal / string / other numeric forms of the same HRESULT.
    try {
        $asInt64 = [int64]$Value
    }
    catch {
        # Last resort: parse hex or decimal text.
        $text = "$Value".Trim()
        if ($text -match '^0x([0-9a-fA-F]+)$') {
            return [uint32]([Convert]::ToUInt64($Matches[1], 16) -band [uint64]0xFFFFFFFF)
        }
        $asInt64 = [int64]$text
    }
    if ($asInt64 -ge 0 -and $asInt64 -le [int64][uint32]::MaxValue) {
        return [uint32]$asInt64
    }
    if ($asInt64 -lt 0 -and $asInt64 -ge [int64][int32]::MinValue) {
        return [BitConverter]::ToUInt32([BitConverter]::GetBytes([int32]$asInt64), 0)
    }

    return [uint32]([uint64]($asInt64 -band [int64]0xFFFFFFFF))
}

function ConvertTo-StartProcessArgumentString {
    <#
      Start-Process -ArgumentList with a string[] joins on spaces WITHOUT quoting.
      Paths under "C:\Program Files\..." then break (-File sees C:\Program and
      powershell.exe exits -196608 / 0xFFFD0000). Build one quoted string instead.
    #>
    param([Parameter(Mandatory)][AllowEmptyCollection()][string[]]$Argument)

    $parts = New-Object System.Collections.Generic.List[string]
    foreach ($a in $Argument) {
        if ($null -eq $a) {
            continue
        }
        $s = [string]$a
        if ($s -match '[\s"]') {
            $parts.Add('"' + ($s.Replace('"', '\"')) + '"')
        }
        else {
            $parts.Add($s)
        }
    }
    return ($parts -join ' ')
}

function Invoke-WindowsPowerShellFile {
    <#
      Runs powershell.exe -File <script> with correctly quoted ArgumentList so
      InstallRoot under Program Files works.

      Default: returns the Process object.
      -CaptureOutput: redirects stdout/stderr (Write-Host is included when the
      child has no console) and returns a PSCustomObject with ExitCode/StdOut/StdErr/Output.
    #>
    param(
        [Parameter(Mandatory)][string]$ScriptPath,
        [string[]]$ScriptArgument = @(),
        [switch]$CaptureOutput
    )

    if (-not (Test-Path -LiteralPath $ScriptPath)) {
        throw ("PowerShell script not found: {0}" -f $ScriptPath)
    }

    $windowsPowerShell = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $argTokens = New-Object System.Collections.Generic.List[string]
    $argTokens.Add('-NoProfile')
    $argTokens.Add('-NonInteractive')
    $argTokens.Add('-ExecutionPolicy')
    $argTokens.Add('Bypass')
    $argTokens.Add('-File')
    $argTokens.Add($ScriptPath)
    foreach ($a in @($ScriptArgument)) {
        if ($null -ne $a) {
            $argTokens.Add([string]$a)
        }
    }

    $argLine = ConvertTo-StartProcessArgumentString -Argument $argTokens.ToArray()

    if (-not $CaptureOutput) {
        return (Start-Process -FilePath $windowsPowerShell -ArgumentList $argLine `
                -Wait -PassThru -WindowStyle Hidden)
    }

    $stamp = [guid]::NewGuid().ToString('N')
    $stdoutFile = Join-Path $env:TEMP ("LoginTimeLogger-ps-out-{0}.txt" -f $stamp)
    $stderrFile = Join-Path $env:TEMP ("LoginTimeLogger-ps-err-{0}.txt" -f $stamp)
    try {
        $proc = Start-Process -FilePath $windowsPowerShell -ArgumentList $argLine `
            -Wait -PassThru -WindowStyle Hidden `
            -RedirectStandardOutput $stdoutFile `
            -RedirectStandardError $stderrFile

        $stdout = ''
        $stderr = ''
        if (Test-Path -LiteralPath $stdoutFile) {
            $stdout = [string](Get-Content -LiteralPath $stdoutFile -Raw -ErrorAction SilentlyContinue)
        }
        if (Test-Path -LiteralPath $stderrFile) {
            $stderr = [string](Get-Content -LiteralPath $stderrFile -Raw -ErrorAction SilentlyContinue)
        }
        if ($null -eq $stdout) { $stdout = '' }
        if ($null -eq $stderr) { $stderr = '' }

        $exitCode = 0
        if ($null -ne $proc) {
            $exitCode = [int]$proc.ExitCode
        }

        $combined = (($stdout, $stderr | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }) -join [Environment]::NewLine).Trim()
        return [pscustomobject]@{
            ExitCode = $exitCode
            StdOut   = $stdout.TrimEnd()
            StdErr   = $stderr.TrimEnd()
            Output   = $combined
            Process  = $proc
        }
    }
    finally {
        Remove-Item -LiteralPath $stdoutFile, $stderrFile -Force -ErrorAction SilentlyContinue
    }
}

function Limit-TextForAlert {
    <#
      Keeps SMTP bodies readable: prefer the tail when truncating.
    #>
    param(
        [AllowNull()][string]$Text,
        [int]$MaxChars = 12000
    )
    if ([string]::IsNullOrWhiteSpace($Text)) {
        return ''
    }
    $t = $Text.TrimEnd()
    if ($t.Length -le $MaxChars) {
        return $t
    }
    $tail = $t.Substring($t.Length - $MaxChars)
    return ("...[truncated {0} chars]...{1}{2}" -f ($t.Length - $MaxChars), [Environment]::NewLine, $tail)
}

function Get-PowerShellFileExitHint {
    <#
      powershell.exe -File returns -196608 (0xFFFD0000) when the script path cannot
      be loaded (missing file, or Start-Process split an unquoted Program Files path).
    #>
    param(
        [int]$ExitCode,
        [string]$ScriptPath
    )
    if ($ExitCode -ne -196608) {
        return ''
    }
    return (" exit -196608 (0xFFFD0000) usually means -File could not load the script (missing path or unquoted spaces). Script='{0}'." -f $ScriptPath)
}

function Get-DefaultErrorLogPath {
    param([string]$AdministratorProfile)

    if ([string]::IsNullOrWhiteSpace($AdministratorProfile)) {
        $AdministratorProfile = Get-DefaultAdministratorProfile
    }
    return (Join-Path $AdministratorProfile 'LoginTimeLogger\errors.log')
}

function Resolve-ErrorLogPathFromConfig {
    param([string]$ConfigPath)

    $adminProfile = Get-DefaultAdministratorProfile
    if (-not [string]::IsNullOrWhiteSpace($ConfigPath) -and (Test-Path -LiteralPath $ConfigPath)) {
        try {
            $raw = Get-Content -LiteralPath $ConfigPath -Raw -Encoding UTF8 | ConvertFrom-Json
            $cfgAdmin = Get-OptionalPropertyValue -InputObject $raw -Name 'AdministratorProfile'
            if (-not [string]::IsNullOrWhiteSpace([string]$cfgAdmin)) {
                $adminProfile = [string]$cfgAdmin
            }
        }
        catch {
            # Keep default profile if config cannot be read yet.
        }
    }
    return (Get-DefaultErrorLogPath -AdministratorProfile $adminProfile)
}

function Get-LoginTimeLoggerRuntimeConfigPath {
    <#
      Resolves the installed runtime config path from the LoginTimeLogger task
      (-ConfigPath argument). Lets Status/Get-LockedTime find the admin
      runtime config without guessing the profile path.
    #>
    param([string]$TaskName = 'LoginTimeLogger')

    try {
        $task = Get-ScheduledTask -TaskName $TaskName -ErrorAction Stop
        foreach ($action in @($task.Actions)) {
            $arguments = [string]$action.Arguments
            if ([string]::IsNullOrWhiteSpace($arguments)) {
                continue
            }
            if ($arguments -match '-ConfigPath\s+"([^"]+)"') {
                $path = $Matches[1]
            }
            elseif ($arguments -match "-ConfigPath\s+'([^']+)'") {
                $path = $Matches[1]
            }
            elseif ($arguments -match '-ConfigPath\s+(\S+)') {
                $path = $Matches[1].TrimEnd('"').TrimEnd("'")
            }
            else {
                continue
            }
            if (-not [string]::IsNullOrWhiteSpace($path) -and (Test-Path -LiteralPath $path)) {
                return $path
            }
        }
    }
    catch {
        # Task missing or not queryable; caller falls back.
    }
    return $null
}

function Initialize-ErrorLog {
    [CmdletBinding()]
    param(
        [string]$AdministratorProfile,
        [string]$ConfigPath,
        [string]$ErrorLogPath
    )

    if (-not [string]::IsNullOrWhiteSpace($ErrorLogPath)) {
        $script:LoginTimeErrorLogPath = $ErrorLogPath
    }
    elseif (-not [string]::IsNullOrWhiteSpace($AdministratorProfile)) {
        $script:LoginTimeErrorLogPath = Get-DefaultErrorLogPath -AdministratorProfile $AdministratorProfile
    }
    elseif (-not [string]::IsNullOrWhiteSpace($ConfigPath)) {
        $script:LoginTimeErrorLogPath = Resolve-ErrorLogPathFromConfig -ConfigPath $ConfigPath
    }
    elseif ([string]::IsNullOrWhiteSpace($script:LoginTimeErrorLogPath)) {
        $script:LoginTimeErrorLogPath = Get-DefaultErrorLogPath
    }

    $dir = Split-Path -Parent $script:LoginTimeErrorLogPath
    if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
        try {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        catch {
            # Directory creation may fail before elevation; Write-ErrorLog will report that.
        }
    }

    return (ConvertTo-DatedLogPath -Path $script:LoginTimeErrorLogPath)
}

function ConvertTo-DatedLogPath {
    <#
      Per-day log file name: 'DIR\errors.log' -> 'DIR\errors-yyyy-MM-dd.log'.
      A name that already ends in -yyyy-MM-dd is re-dated, not dated twice.
    #>
    param(
        [Parameter(Mandatory)][string]$Path,
        [datetime]$Date = (Get-Date)
    )
    $dir = Split-Path -Parent $Path
    $base = [System.IO.Path]::GetFileNameWithoutExtension($Path) -replace '-\d{4}-\d{2}-\d{2}$', ''
    $ext = [System.IO.Path]::GetExtension($Path)
    $leaf = '{0}-{1:yyyy-MM-dd}{2}' -f $base, $Date, $ext
    if ([string]::IsNullOrEmpty($dir)) {
        return $leaf
    }
    return (Join-Path $dir $leaf)
}

function Get-ErrorLogPath {
    <#
      Today's (or -Date's) error log: <configured dir>\errors-yyyy-MM-dd.log.
    #>
    param([datetime]$Date = (Get-Date))
    if ([string]::IsNullOrWhiteSpace($script:LoginTimeErrorLogPath)) {
        $null = Initialize-ErrorLog
    }
    return (ConvertTo-DatedLogPath -Path $script:LoginTimeErrorLogPath -Date $Date)
}

function Get-ServiceLogPath {
    <#
      Today's (or -Date's) monitor diagnostics log: LogDirectory\service-yyyy-MM-dd.log.
    #>
    param(
        [Parameter(Mandatory)][string]$LogDirectory,
        [datetime]$Date = (Get-Date)
    )
    return (Join-Path $LogDirectory ('service-{0:yyyy-MM-dd}.log' -f $Date))
}

function Clear-LoginTimeLoggerLogFile {
    <#
      Truncates a text log in place (FileShare.ReadWrite so a running monitor
      can keep the handle) or creates an empty file. Returns $true on success.
    #>
    param([Parameter(Mandatory)][string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) {
        return $false
    }

    try {
        $dir = Split-Path -Parent $Path
        if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }

        if (Test-Path -LiteralPath $Path) {
            $stream = [System.IO.File]::Open(
                $Path,
                [System.IO.FileMode]::Open,
                [System.IO.FileAccess]::Write,
                [System.IO.FileShare]::ReadWrite)
            try {
                $stream.SetLength(0)
            }
            finally {
                $stream.Dispose()
            }
        }
        else {
            [System.IO.File]::WriteAllText($Path, [string]::Empty)
        }
        return $true
    }
    catch {
        return $false
    }
}

function Reset-LoginTimeLoggerOperationalLogs {
    <#
      Clears today's errors-yyyy-MM-dd.log and service-yyyy-MM-dd.log when paths are known.
      Returns the list of paths successfully cleared.
    #>
    param(
        [string]$ErrorLogPath = '',
        [string]$LogDirectory = ''
    )

    $cleared = New-Object System.Collections.Generic.List[string]

    if (-not [string]::IsNullOrWhiteSpace($ErrorLogPath)) {
        if (Clear-LoginTimeLoggerLogFile -Path $ErrorLogPath) {
            $cleared.Add($ErrorLogPath)
        }
    }

    if (-not [string]::IsNullOrWhiteSpace($LogDirectory)) {
        $serviceLog = Get-ServiceLogPath -LogDirectory $LogDirectory
        if (Clear-LoginTimeLoggerLogFile -Path $serviceLog) {
            $cleared.Add($serviceLog)
        }
    }

    # Do not wrap with unary comma: callers use @() / -join and a wrapped
    # array becomes one System.String[] element in the display string.
    return [string[]]$cleared.ToArray()
}

function Write-ErrorLogFile {
    param(
        [Parameter(Mandatory)][string]$Text
    )

    $path = Get-ErrorLogPath
    $dir = Split-Path -Parent $path
    try {
        if (-not (Test-Path -LiteralPath $dir)) {
            New-Item -ItemType Directory -Path $dir -Force | Out-Null
        }
        Add-Content -LiteralPath $path -Value $Text -Encoding UTF8
        return $path
    }
    catch {
        $fallbackDir = Join-Path $env:TEMP 'LoginTimeLogger'
        $fallbackPath = Join-Path $fallbackDir ('errors-{0:yyyy-MM-dd}.log' -f (Get-Date))
        try {
            if (-not (Test-Path -LiteralPath $fallbackDir)) {
                New-Item -ItemType Directory -Path $fallbackDir -Force | Out-Null
            }
            $note = @(
                "FAILED to write Administrator error log: $path"
                "Fallback log: $fallbackPath"
                ("Write error: {0}" -f (Get-ExceptionMessageEnglish -Exception $_.Exception))
                $Text
            ) -join [Environment]::NewLine
            Add-Content -LiteralPath $fallbackPath -Value $note -Encoding UTF8
            Write-Host ("WARNING: Could not write error log to '{0}'. Wrote fallback: '{1}'" -f $path, $fallbackPath) -ForegroundColor Yellow
            return $fallbackPath
        }
        catch {
            Write-Host ("WARNING: Could not write error log to '{0}' or TEMP fallback. Screen output only. Reason: {1}" -f `
                    $path, (Get-ExceptionMessageEnglish -Exception $_.Exception)) -ForegroundColor Yellow
            return $null
        }
    }
}

function Write-ErrorMessage {
    <#
    .SYNOPSIS
      Prints an error/warning to the screen and appends it to the Administrator error log.
    #>
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)][string]$Message,

        [ValidateSet('ERROR', 'WARN')]
        [string]$Level = 'ERROR',

        [string]$Source = ''
    )

    if ([string]::IsNullOrWhiteSpace($script:LoginTimeErrorLogPath)) {
        $null = Initialize-ErrorLog
    }

    $stamp = Get-Date -Format 'yyyy-MM-dd HH:mm:ss'
    $sourcePart = if ([string]::IsNullOrWhiteSpace($Source)) { '' } else { " [$Source]" }
    $header = '{0} [{1}]{2}' -f $stamp, $Level, $sourcePart
    $banner = '---------- ERROR DETAILS ----------'
    $footer = '-----------------------------------'
    $text = "{0}`r`n{1}`r`n{2}`r`n{3}`r`n" -f $banner, $header, $Message, $footer

    if ($Level -eq 'WARN') {
        Write-Host $text -ForegroundColor Yellow
    }
    else {
        Write-Host $text -ForegroundColor Red
    }

    $logPath = Write-ErrorLogFile -Text $text
    if ($logPath) {
        Write-Host ("Error also logged to: {0}" -f $logPath) -ForegroundColor DarkYellow
    }

    if ($Level -eq 'ERROR' -and $Source -ne 'SmtpAlert' -and (Get-Command Send-LoginTimeSmtpAlert -ErrorAction SilentlyContinue)) {
        $alertSubject = if ([string]::IsNullOrWhiteSpace($Source)) { 'Fatal error' } else { "Fatal error ($Source)" }
        $null = Send-LoginTimeSmtpAlert -Subject $alertSubject -Body $Message -AlertKey ("fatal-{0}" -f $(if ($Source) { $Source } else { 'general' }))
    }

    return $Message
}

function Format-ErrorDetails {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        $ErrorRecord,

        [string]$Context = ''
    )

    if ($null -eq $ErrorRecord) {
        return 'ErrorRecord was null.'
    }

    $lines = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($Context)) {
        $lines.Add("Context: $Context")
    }

    $ex = $ErrorRecord.Exception
    if ($null -eq $ex) {
        $lines.Add("Message: $($ErrorRecord.ToString())")
    }
    else {
        $lines.Add(('Message: {0}' -f (Get-ExceptionMessageEnglish -Exception $ex)))
        $lines.Add("ExceptionType: $($ex.GetType().FullName)")
        try {
            $lines.Add(('HResult: 0x{0:X8}' -f $ex.HResult))
        }
        catch {
            # ignore
        }
        if ($ex -is [System.ComponentModel.Win32Exception]) {
            $lines.Add("NativeErrorCode: $($ex.NativeErrorCode)")
        }
        if ($ex -is [System.IO.IOException] -and $ex.PSObject.Properties['HResult']) {
            $lines.Add("IO HResult: $($ex.HResult)")
        }
    }

    if ($ErrorRecord.FullyQualifiedErrorId) {
        $lines.Add("FullyQualifiedErrorId: $($ErrorRecord.FullyQualifiedErrorId)")
    }
    if ($ErrorRecord.CategoryInfo) {
        $lines.Add("CategoryInfo: $($ErrorRecord.CategoryInfo.ToString())")
    }

    $invocation = $ErrorRecord.InvocationInfo
    if ($null -ne $invocation) {
        if ($invocation.MyCommand) {
            $lines.Add("Command: $($invocation.MyCommand)")
        }
        if ($invocation.ScriptName) {
            $lines.Add("ScriptName: $($invocation.ScriptName)")
        }
        $lines.Add("ScriptLineNumber: $($invocation.ScriptLineNumber)")
        $lines.Add("OffsetInLine: $($invocation.OffsetInLine)")
        if ($invocation.Line) {
            $lines.Add("Code: $($invocation.Line.Trim())")
        }
        if ($invocation.PipelinePosition) {
            $lines.Add("PipelinePosition: $($invocation.PipelinePosition)")
        }
    }

    if ($ErrorRecord.ScriptStackTrace) {
        $lines.Add('ScriptStackTrace:')
        foreach ($stackLine in ($ErrorRecord.ScriptStackTrace -split "`r?`n")) {
            if (-not [string]::IsNullOrWhiteSpace($stackLine)) {
                $lines.Add("  $stackLine")
            }
        }
    }

    $inner = if ($null -ne $ex) { $ex.InnerException } else { $null }
    $depth = 0
    while ($null -ne $inner -and $depth -lt 8) {
        $lines.Add(("InnerException[{0}]: {1}: {2}" -f `
                $depth,
            $inner.GetType().FullName,
            (Get-ExceptionMessageEnglish -Exception $inner -ThisLevelOnly)))
        try {
            $lines.Add(('  HResult: 0x{0:X8}' -f $inner.HResult))
        }
        catch {
            # ignore
        }
        if ($inner -is [System.ComponentModel.Win32Exception]) {
            $lines.Add("  NativeErrorCode: $($inner.NativeErrorCode)")
        }
        $inner = $inner.InnerException
        $depth++
    }

    if (Get-Variable -Name PSVersionTable -ErrorAction SilentlyContinue) {
        $lines.Add(("PSVersion: {0} ({1})" -f $PSVersionTable.PSVersion, $PSVersionTable.PSEdition))
    }
    $lines.Add(("ProcessId: {0}; User: {1}" -f $PID, $env:USERNAME))
    $lines.Add(("TimestampUtc: {0:o}" -f [datetime]::UtcNow))
    $lines.Add(("ErrorLogPath: {0}" -f (Get-ErrorLogPath)))

    return ($lines -join [Environment]::NewLine)
}

function Write-VerboseError {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        $ErrorRecord,

        [string]$Context = '',

        [ValidateSet('Error', 'Warning')]
        [string]$Level = 'Error',

        [string]$Source = ''
    )

    $details = Format-ErrorDetails -ErrorRecord $ErrorRecord -Context $Context
    $logLevel = if ($Level -eq 'Warning') { 'WARN' } else { 'ERROR' }
    $null = Write-ErrorMessage -Message $details -Level $logLevel -Source $Source
    return $details
}

function Write-FatalError {
    <#
    .SYNOPSIS
      Fatal error path: screen + errors.log + SMTP (when configured).
    .DESCRIPTION
      Prefer this for terminating failures. Uses ERROR-level Write-ErrorMessage
      so all three channels fire. Default rethrows; pass -NoThrow when the
      caller will exit instead. Sets $global:LoginTimeFatalAlreadyReported so
      outer catch blocks (and parent scripts) can skip a second report.
    #>
    [CmdletBinding(DefaultParameterSetName = 'Record')]
    param(
        [Parameter(ParameterSetName = 'Record', Mandatory)]
        $ErrorRecord,

        [Parameter(ParameterSetName = 'Message', Mandatory)]
        [string]$Message,

        [string]$Context = 'Fatal error',

        [string]$Source = '',

        [switch]$NoThrow
    )

    if ([string]::IsNullOrWhiteSpace($script:LoginTimeErrorLogPath)) {
        $null = Initialize-ErrorLog
    }
    if (Get-Command Initialize-SmtpAlerts -ErrorAction SilentlyContinue) {
        try { $null = Initialize-SmtpAlerts } catch { }
    }

    $details = $null
    if ($PSCmdlet.ParameterSetName -eq 'Message') {
        $body = if ([string]::IsNullOrWhiteSpace($Context) -or $Context -eq 'Fatal error') {
            $Message
        }
        else {
            "{0}`r`n{1}" -f $Context, $Message
        }
        $details = Write-ErrorMessage -Message $body -Level ERROR -Source $Source
    }
    else {
        $details = Write-VerboseError -ErrorRecord $ErrorRecord -Context $Context -Source $Source -Level Error
    }

    $global:LoginTimeFatalAlreadyReported = $true

    if (-not $NoThrow) {
        throw $details
    }
    return $details
}

function Test-LoginTimeFatalAlreadyReported {
    return [bool]$global:LoginTimeFatalAlreadyReported
}

function Reset-LoginTimeFatalAlreadyReported {
    $global:LoginTimeFatalAlreadyReported = $false
}

function New-VerboseException {
    [CmdletBinding()]
    param(
        [Parameter(Mandatory)]
        [string]$Message,

        [Parameter(Mandatory)]
        $ErrorRecord,

        [string]$Context = ''
    )

    $details = Format-ErrorDetails -ErrorRecord $ErrorRecord -Context $Context
    return (New-Object System.Exception(("{0}`r`n{1}" -f $Message, $details), $ErrorRecord.Exception))
}

function Get-NormalizedProfilePath {
    param([Parameter(Mandatory)][string]$Path)

    $expanded = [Environment]::ExpandEnvironmentVariables($Path.Trim()).TrimEnd('\', '/')
    return $expanded
}

function Test-LooksLikeFilePath {
    param([Parameter(Mandatory)][string]$Value)

    $v = $Value.Trim()
    return ($v -match '^[A-Za-z]:\\' -or $v.StartsWith('\\'))
}

function Get-AccountSamLeaf {
    param([Parameter(Mandatory)][string]$UserName)

    $sam = $UserName.Trim()
    if ($sam -match '^(?<domain>[^\\]+)\\(?<user>.+)$') {
        return $Matches['user']
    }
    if ($sam -match '^(?<user>[^@]+)@') {
        return $Matches['user']
    }
    return $sam
}

function Resolve-SidFromProfilePath {
    <#
    .SYNOPSIS
      Finds the account SID whose ProfileList ProfileImagePath matches the given profile folder.
      Works under SYSTEM when NTAccount name translation fails (Microsoft / Entra accounts).
    #>
    param([Parameter(Mandatory)][string]$ProfilePath)

    $want = Get-NormalizedProfilePath -Path $ProfilePath
    if ([string]::IsNullOrWhiteSpace($want)) {
        return $null
    }

    $profileList = 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList'
    if (-not (Test-Path -LiteralPath $profileList)) {
        return $null
    }

    foreach ($key in @(Get-ChildItem -LiteralPath $profileList -ErrorAction SilentlyContinue)) {
        try {
            $props = Get-ItemProperty -LiteralPath $key.PSPath -ErrorAction Stop
            $image = [string]$props.ProfileImagePath
            if ([string]::IsNullOrWhiteSpace($image)) {
                continue
            }
            $have = Get-NormalizedProfilePath -Path $image
            if ([string]::Equals($have, $want, [System.StringComparison]::OrdinalIgnoreCase)) {
                return (New-Object System.Security.Principal.SecurityIdentifier($key.PSChildName))
            }
        }
        catch { }
    }
    return $null
}

function Get-ProfilePathForSid {
    param([Parameter(Mandatory)][System.Security.Principal.SecurityIdentifier]$Sid)

    $keyPath = Join-Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList' $Sid.Value
    if (-not (Test-Path -LiteralPath $keyPath)) {
        return $null
    }
    try {
        $image = [string](Get-ItemProperty -LiteralPath $keyPath -ErrorAction Stop).ProfileImagePath
        if ([string]::IsNullOrWhiteSpace($image)) {
            return $null
        }
        return (Get-NormalizedProfilePath -Path $image)
    }
    catch {
        return $null
    }
}

function Resolve-WindowsAccountSid {
    <#
    .SYNOPSIS
      Resolves a Windows account to a SID for ACLs.
      Accepts: user | DOMAIN\user | user@upn | .\user | profile path (C:\Users\...).
      Falls back to ProfileList when NTAccount translation fails.
    #>
    param(
        [Parameter(Mandatory)][string]$UserName,
        [string]$ProfilePath = ''
    )

    $trimmed = $UserName.Trim()
    if ([string]::IsNullOrWhiteSpace($trimmed)) {
        return $null
    }

    if (Test-LooksLikeFilePath -Value $trimmed) {
        $sidFromPath = Resolve-SidFromProfilePath -ProfilePath $trimmed
        if ($sidFromPath) {
            return $sidFromPath
        }
    }

    $candidates = New-Object System.Collections.Generic.List[string]
    $candidates.Add($trimmed)

    $sam = Get-AccountSamLeaf -UserName $trimmed
    if ($sam -ne $trimmed -and -not (Test-LooksLikeFilePath -Value $trimmed)) {
        $candidates.Add($sam)
    }
    if ($sam -notmatch '[\\@]' -and -not (Test-LooksLikeFilePath -Value $sam)) {
        # Prefer concatenation over -f inside .Add(...): PowerShell parses
        # Add(fmt -f a, b) as Add((fmt -f a), b), which breaks {1} placeholders.
        $candidates.Add('.\' + $sam)
        if (-not [string]::IsNullOrWhiteSpace($env:COMPUTERNAME)) {
            $candidates.Add($env:COMPUTERNAME + '\' + $sam)
        }
        if (-not [string]::IsNullOrWhiteSpace($env:USERDOMAIN)) {
            $candidates.Add($env:USERDOMAIN + '\' + $sam)
        }
        if (-not [string]::IsNullOrWhiteSpace($env:USERDNSDOMAIN)) {
            $candidates.Add($env:USERDNSDOMAIN + '\' + $sam)
        }
    }

    foreach ($name in $candidates) {
        try {
            $ntAccount = New-Object System.Security.Principal.NTAccount($name)
            return $ntAccount.Translate([System.Security.Principal.SecurityIdentifier])
        }
        catch { }
    }

    $profileCandidates = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($ProfilePath)) {
        $profileCandidates.Add($ProfilePath)
    }
    if (-not (Test-LooksLikeFilePath -Value $trimmed) -and -not [string]::IsNullOrWhiteSpace($sam)) {
        $profileCandidates.Add((Join-Path $env:SystemDrive ('Users\{0}' -f $sam)))
    }
    foreach ($p in $profileCandidates) {
        $sid = Resolve-SidFromProfilePath -ProfilePath $p
        if ($sid) {
            return $sid
        }
    }

    return $null
}
