#Requires -Version 5.1
<#
.SYNOPSIS
  Makes this Windows computer answer ping (ICMP echo) from other machines.
.DESCRIPTION
  Creates or reconciles inbound Windows Firewall Allow rules for:
    - ICMPv4 Echo Request (type 8)
    - ICMPv6 Echo Request (type 128)
  on all firewall profiles (Domain, Private, Public). Echo replies need no
  extra rule: the firewall is stateful and outbound traffic is allowed by
  default. Managed rules use the "ICMP-Allow:" display-name prefix.

  An enabled inbound Block rule that matches ICMP still wins over these Allow
  rules; -Verify lists such rules so they can be disabled.

.PARAMETER RemoteAddress
  Who may ping this computer. Default 'Any'. Examples: 'LocalSubnet',
  '192.168.1.0/24', or several values.
.PARAMETER IncludeIPv6
  Also allow ICMPv6 Echo Request. Enabled by default; use -IncludeIPv6:$false
  to allow IPv4 ping only.
.PARAMETER Remove
  Deletes all rules with the ICMP-Allow: prefix. Cannot combine with -Verify.
.PARAMETER Verify
  Checks that the expected allow rules exist and match, and reports enabled
  inbound ICMP Block rules. Exit 0 = OK, 1 = FAIL.
.PARAMETER Quiet
  With -Verify, suppress detail output (exit code only).
.EXAMPLE
  .\Allow-IcmpPingFirewall.ps1
.EXAMPLE
  .\Allow-IcmpPingFirewall.ps1 -RemoteAddress LocalSubnet
.EXAMPLE
  .\Allow-IcmpPingFirewall.ps1 -Verify
.EXAMPLE
  .\Allow-IcmpPingFirewall.ps1 -Remove
#>
[CmdletBinding(SupportsShouldProcess = $true, ConfirmImpact = 'Medium')]
param(
    [string[]]$RemoteAddress = @('Any'),
    [bool]$IncludeIPv6 = $true,
    [switch]$Remove,
    [switch]$Verify,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$RulePrefix = 'ICMP-Allow:'

$scriptDir = if ($PSScriptRoot) { $PSScriptRoot } else { Split-Path -Parent $MyInvocation.MyCommand.Path }
$useCommonError = Join-Path (Split-Path -Parent $scriptDir) 'src\Use-CommonError.ps1'
if (-not (Test-Path -LiteralPath $useCommonError)) {
    $useCommonError = Join-Path $env:ProgramFiles 'LoginTimeLogger\src\Use-CommonError.ps1'
}
if (Test-Path -LiteralPath $useCommonError) {
    . $useCommonError
}
trap {
    if (Get-Command Write-FatalError -ErrorAction SilentlyContinue) {
        $null = Write-FatalError -ErrorRecord $_ -Context 'Allow-IcmpPingFirewall.ps1 failed' `
            -Source 'Allow-IcmpPingFirewall' -NoThrow
    }
    else {
        Write-Host $_.Exception.ToString() -ForegroundColor Red
    }
    exit 1
}

if ($Remove -and $Verify) {
    Write-Host 'Specify only one of -Remove or -Verify (not both).' -ForegroundColor Red
    exit 1
}

function Write-IcmpAllowHost {
    param(
        [AllowEmptyString()][string]$Message = '',
        [ConsoleColor]$ForegroundColor
    )
    if ($Quiet) {
        return
    }
    if ($PSBoundParameters.ContainsKey('ForegroundColor')) {
        Write-Host $Message -ForegroundColor $ForegroundColor
    }
    else {
        Write-Host $Message
    }
}

$currentIdentity = [Security.Principal.WindowsIdentity]::GetCurrent()
$principal = New-Object Security.Principal.WindowsPrincipal($currentIdentity)
$isAdmin = $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $Verify -and -not $isAdmin) {
    Write-Host 'This script must be run from an elevated (Administrator) PowerShell prompt (except -Verify).' -ForegroundColor Red
    exit 1
}

if (-not (Get-Module -ListAvailable -Name NetSecurity)) {
    Write-Host 'NetSecurity module is required (Get/New/Remove-NetFirewallRule).' -ForegroundColor Red
    exit 1
}
Import-Module NetSecurity -ErrorAction Stop

if ($Remove) {
    Write-IcmpAllowHost ("Removing firewall rules with prefix '{0}'..." -f $RulePrefix) -ForegroundColor Yellow
    $existing = @(Get-NetFirewallRule -DisplayName "$RulePrefix*" -ErrorAction SilentlyContinue)
    if ($existing.Count -eq 0) {
        Write-IcmpAllowHost 'No matching rules found.' -ForegroundColor Green
        exit 0
    }
    if ($PSCmdlet.ShouldProcess(("$($existing.Count) ICMP-Allow rule(s)"), 'Remove firewall rules')) {
        $existing | Remove-NetFirewallRule
        Write-IcmpAllowHost ("Removed {0} rule(s)." -f $existing.Count) -ForegroundColor Green
    }
    exit 0
}

$expectedRemote = @($RemoteAddress |
        Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
        ForEach-Object { $_.Trim() } |
        Sort-Object -Unique)
if ($expectedRemote.Count -eq 0) {
    $expectedRemote = @('Any')
}

$specs = New-Object System.Collections.Generic.List[object]
$specs.Add([pscustomobject]@{
        Name     = ('{0} ICMPv4 Echo Request In' -f $RulePrefix)
        Protocol = 'ICMPv4'
        IcmpType = '8'
        Label    = 'ICMPv4 Echo Request (type 8)'
    })
if ($IncludeIPv6) {
    $specs.Add([pscustomobject]@{
            Name     = ('{0} ICMPv6 Echo Request In' -f $RulePrefix)
            Protocol = 'ICMPv6'
            IcmpType = '128'
            Label    = 'ICMPv6 Echo Request (type 128)'
        })
}

function ConvertTo-NormalizedAddressList {
    param($Values)
    return @($Values | ForEach-Object { [string]$_ } |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            ForEach-Object { $_.Trim().ToLowerInvariant() } |
            Sort-Object -Unique)
}

function Test-IcmpAllowRuleMatches {
    param(
        [Parameter(Mandatory)]$Rule,
        [Parameter(Mandatory)]$Spec
    )

    if ([string]$Rule.Enabled -ne 'True' -or [string]$Rule.Action -ne 'Allow' -or
        [string]$Rule.Direction -ne 'Inbound') {
        return [pscustomobject]@{ Ok = $false; Reason = 'Enabled/Action/Direction mismatch' }
    }
    if ([string]$Rule.Profile -ne 'Any') {
        return [pscustomobject]@{ Ok = $false; Reason = ("Profile mismatch (got {0})" -f $Rule.Profile) }
    }

    try {
        $portFilter = $Rule | Get-NetFirewallPortFilter -ErrorAction Stop
        $actualTypes = @($portFilter.IcmpType | ForEach-Object { [string]$_ })
        if ([string]$portFilter.Protocol -ne $Spec.Protocol -or
            ($actualTypes -join ',') -ne $Spec.IcmpType) {
            return [pscustomobject]@{
                Ok     = $false
                Reason = ("Protocol/IcmpType mismatch (got {0}/{1})" -f $portFilter.Protocol, ($actualTypes -join ','))
            }
        }

        $addrFilter = $Rule | Get-NetFirewallAddressFilter -ErrorAction Stop
        $actualRemote = ConvertTo-NormalizedAddressList -Values $addrFilter.RemoteAddress
        $wantRemote = ConvertTo-NormalizedAddressList -Values $expectedRemote
        if (($actualRemote -join ',') -ne ($wantRemote -join ',')) {
            return [pscustomobject]@{
                Ok     = $false
                Reason = ("RemoteAddress mismatch (got {0})" -f ($actualRemote -join ','))
            }
        }
    }
    catch {
        return [pscustomobject]@{ Ok = $false; Reason = $_.Exception.Message }
    }

    return [pscustomobject]@{ Ok = $true; Reason = '' }
}

function Get-InboundIcmpBlockRules {
    $found = @()
    $icmpFilters = @(Get-NetFirewallPortFilter -All -ErrorAction SilentlyContinue |
            Where-Object { @('ICMPv4', 'ICMPv6', '1', '58') -contains [string]$_.Protocol })
    foreach ($pf in $icmpFilters) {
        try {
            $rule = $pf | Get-NetFirewallRule -ErrorAction Stop
        }
        catch {
            continue
        }
        if ([string]$rule.Direction -eq 'Inbound' -and [string]$rule.Action -eq 'Block' -and
            [string]$rule.Enabled -eq 'True') {
            $found += [pscustomobject]@{
                DisplayName = [string]$rule.DisplayName
                Protocol    = [string]$pf.Protocol
            }
        }
    }
    return $found
}

if ($Verify) {
    Write-IcmpAllowHost '=== ICMP-Allow verification ===' -ForegroundColor Cyan
    $failed = $false
    foreach ($spec in $specs) {
        $rule = Get-NetFirewallRule -DisplayName $spec.Name -ErrorAction SilentlyContinue
        if (-not $rule) {
            Write-IcmpAllowHost ("FAIL: rule missing: {0}" -f $spec.Name) -ForegroundColor Red
            $failed = $true
            continue
        }
        $match = Test-IcmpAllowRuleMatches -Rule $rule -Spec $spec
        if (-not $match.Ok) {
            Write-IcmpAllowHost ("FAIL: {0} - {1}" -f $spec.Name, $match.Reason) -ForegroundColor Red
            $failed = $true
            continue
        }
        Write-IcmpAllowHost ("OK:   {0}" -f $spec.Name) -ForegroundColor Green
    }

    $blockRules = @(Get-InboundIcmpBlockRules)
    if ($blockRules.Count -gt 0) {
        # Block rules take precedence over Allow rules in Windows Firewall.
        Write-IcmpAllowHost ("FAIL: {0} enabled inbound Block rule(s) can still drop ping:" -f $blockRules.Count) `
            -ForegroundColor Red
        foreach ($b in $blockRules) {
            Write-IcmpAllowHost ("      {0} (Protocol={1})" -f $b.DisplayName, $b.Protocol) -ForegroundColor Red
        }
        $failed = $true
    }

    if ($failed) {
        exit 1
    }
    exit 0
}

# Add / reconcile
Write-IcmpAllowHost ("Ensuring inbound ping (ICMP echo) is allowed from {0}..." -f ($expectedRemote -join ', ')) `
    -ForegroundColor Cyan

foreach ($spec in $specs) {
    $existing = Get-NetFirewallRule -DisplayName $spec.Name -ErrorAction SilentlyContinue
    if ($existing) {
        $match = Test-IcmpAllowRuleMatches -Rule $existing -Spec $spec
        if ($match.Ok) {
            Write-IcmpAllowHost ("  [ok]     {0}" -f $spec.Name) -ForegroundColor DarkGray
            continue
        }
        if (-not $PSCmdlet.ShouldProcess($spec.Name, ("Recreate allow rule ({0})" -f $match.Reason))) {
            continue
        }
        $existing | Remove-NetFirewallRule -ErrorAction Stop
    }
    elseif (-not $PSCmdlet.ShouldProcess($spec.Name, 'Create inbound allow firewall rule')) {
        continue
    }

    New-NetFirewallRule `
        -DisplayName $spec.Name `
        -Description ("Allows inbound {0} so this computer answers ping (managed by Allow-IcmpPingFirewall.ps1)" -f $spec.Label) `
        -Direction Inbound `
        -Action Allow `
        -Protocol $spec.Protocol `
        -IcmpType $spec.IcmpType `
        -RemoteAddress $expectedRemote `
        -Profile Any `
        -Enabled True `
        -ErrorAction Stop `
        | Out-Null
    Write-IcmpAllowHost ("  [added]  {0}" -f $spec.Name) -ForegroundColor Green
}

$expectedNames = @($specs | ForEach-Object { $_.Name })
$orphans = @(Get-NetFirewallRule -DisplayName "$RulePrefix*" -ErrorAction SilentlyContinue |
        Where-Object { $expectedNames -notcontains $_.DisplayName })
foreach ($orphan in $orphans) {
    if ($PSCmdlet.ShouldProcess($orphan.DisplayName, 'Remove orphan ICMP-Allow rule')) {
        $orphan | Remove-NetFirewallRule -ErrorAction Stop
        Write-IcmpAllowHost ("  [orphan] removed {0}" -f $orphan.DisplayName) -ForegroundColor Yellow
    }
}

$blockRules = @(Get-InboundIcmpBlockRules)
if ($blockRules.Count -gt 0) {
    Write-IcmpAllowHost ("WARNING: {0} enabled inbound Block rule(s) can still drop ping (Block wins over Allow):" -f $blockRules.Count) `
        -ForegroundColor Yellow
    foreach ($b in $blockRules) {
        Write-IcmpAllowHost ("  {0} (Protocol={1})" -f $b.DisplayName, $b.Protocol) -ForegroundColor Yellow
    }
}

Write-IcmpAllowHost 'Done.' -ForegroundColor Cyan
Write-IcmpAllowHost "Run '.\Allow-IcmpPingFirewall.ps1 -Verify' to confirm." -ForegroundColor DarkGray
