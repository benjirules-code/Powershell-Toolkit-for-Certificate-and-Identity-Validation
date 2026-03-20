<# Laptop-Repair1.ps1 — v2.1 (conservative, reversible)
 - BCD: set default to current, hide menu, timeout 0 (no deletes)
 - Services: identify failures, restart, optional DelayedAutoStart
 - Network: enable IPv4/IPv6 on active physical NICs; optional disable stale adapters; optional Winsock/IP reset
 - Drivers: report devices with error codes + HWIDs (no force changes)
 - Logon: analyze 4625 reason codes and sources
 - DRY RUN by default; use -Apply to act. Feature flags: -DoBCD -DoServices -DoNetwork -DoWinsockReset
#>

[CmdletBinding()]
param(
  [switch]$Apply,
  [switch]$DoBCD,
  [switch]$DoServices,
  [switch]$DoNetwork,
  [switch]$DoWinsockReset,
  [int]$Days = 3,
  [switch]$MakeServicesDelayedStart
)

$ErrorActionPreference = 'Stop'

# Admin check
if (-not ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
).IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)) {
  Write-Warning "Please run PowerShell as Administrator."
  return
}

$since = (Get-Date).AddDays(-1 * [math]::Abs($Days))
$dry = -not $Apply

function Act {
  param(
    [Parameter(Mandatory)][string]$Message,
    [Parameter(Mandatory)][scriptblock]$Script
  )
  if ($dry) {
    Write-Host "[DRY] $Message" -ForegroundColor Yellow
  } else {
    Write-Host "[ACT] $Message" -ForegroundColor Cyan
    & $Script
  }
}

Write-Host "`n=== TRIAGE: quick summary ===" -ForegroundColor Cyan

# BCD peek
try {
  $bcd = bcdedit /enum | Out-String
  $loaderCount = ($bcd -split "`r?`n" | Where-Object { $_ -match 'identifier\s+\{' }).Count
  Write-Host ("BCD entries detected: {0}" -f $loaderCount)
} catch {
  Write-Host "BCD read error (UEFI/permissions): $($_.Exception.Message)" -ForegroundColor Yellow
}

# Driver issues
$badDevs = Get-CimInstance Win32_PnPEntity | Where-Object { $_.ConfigManagerErrorCode -and $_.ConfigManagerErrorCode -ne 0 }
Write-Host ("Driver issues: {0}" -f ($badDevs | Measure-Object).Count)

# Service failures
$svcFails = Get-WinEvent -FilterHashtable @{LogName='System'; Level=2; StartTime=$since } -ErrorAction SilentlyContinue |
  Where-Object { $_.ProviderName -like 'Service Control Manager*' } | Select-Object -First 20
Write-Host ("Recent service failures: {0}" -f ($svcFails | Measure-Object).Count)

# Network adapters (physical only; exclude VPN/VM/etc)
$phys = Get-NetAdapter | Where-Object {
  $_.HardwareInterface -eq $true -and
  $_.InterfaceDescription -notmatch '(Hyper-V|VirtualBox|VMware|TAP|TUN|WireGuard|OpenVPN|Cisco|Fortinet|Check Point|Juniper|Zscaler|CrowdStrike)'
}
$downPhys = $phys | Where-Object Status -ne 'Up'
Write-Host ("Physical adapters not Up: {0}" -f ($downPhys | Measure-Object).Count)

# 4625 failed logons
try {
  $E4625 = Get-WinEvent -FilterHashtable @{LogName='Security'; Id=4625; StartTime=$since } -ErrorAction Stop
  Write-Host ("Failed logons (4625): {0}" -f ($E4625 | Measure-Object).Count)
} catch {
  Write-Host "Security log not readable or auditing disabled." -ForegroundColor Yellow
}

# ==================== BCD: safe defaults only ====================
if ($DoBCD) {
  Write-Host "`n=== BCD: set safe defaults (no deletions) ===" -ForegroundColor Cyan
  try {
    Act "Set default boot entry to {current}" { bcdedit /default {current} | Out-Null }
    Act "Hide boot menu (displaybootmenu No)" { bcdedit /set {bootmgr} displaybootmenu No | Out-Null }
    Act "Set boot timeout to 0 seconds" { bcdedit /timeout 0 | Out-Null }
    Write-Host "BCD defaults set. (To undo: set displaybootmenu Yes; timeout to 5+.)" -ForegroundColor Green
  } catch {
    Write-Warning "BCD action failed: $($_.Exception.Message)"
  }
}

# ==================== Services: analyze & stabilize ====================
if ($DoServices) {
  Write-Host "`n=== Services: analyze & stabilize ===" -ForegroundColor Cyan
  if ($svcFails) {
    foreach ($ev in $svcFails) {
      $svcName = $null
      if ($ev.Message -match 'service named?\s+([^\s\.\r\n]+)') { $svcName = $matches[1] }
      elseif ($ev.Message -match 'The ([^ ]+) service') { $svcName = $matches[1] }

      if ($null -eq $svcName) { continue }

      try {
        $svc = Get-Service -Name $svcName -ErrorAction Stop
        $wmi = Get-CimInstance Win32_Service -Filter "Name='$svcName'" -ErrorAction SilentlyContinue
        Write-Host ("Service: {0}  Status: {1}  StartMode: {2}" -f $svcName, $svc.Status, ($wmi.StartMode)) -ForegroundColor White

        Act "Restart $svcName" { Restart-Service -Name $svcName -ErrorAction Continue }

        if ($MakeServicesDelayedStart -and $wmi -and $wmi.StartMode -eq 'Auto') {
          Act "Set $svcName to DelayedAutoStart" { sc.exe config $svcName start= delayed-auto | Out-Null }
        }
      } catch {
        Write-Warning "Could not manage service ${svcName}: $($_.Exception.Message)"
      }
    }
  } else {
    Write-Host "No recent Service Control Manager failures found." -ForegroundColor Green
  }
}

# ==================== Network: careful clean ====================
if ($DoNetwork) {
  Write-Host "`n=== Network: ensure IPv4/IPv6 on active physical NICs ===" -ForegroundColor Cyan

  # Ensure IPv4/IPv6 enabled on UP physical adapters
  foreach ($a in ($phys | Where-Object Status -eq 'Up')) {
    Act "Enable IPv4 on $($a.Name)" { Enable-NetAdapterBinding -Name $a.Name -ComponentID ms_tcpip -ErrorAction SilentlyContinue | Out-Null }
    Act "Enable IPv6 on $($a.Name)" { Enable-NetAdapterBinding -Name $a.Name -ComponentID ms_tcpip6 -ErrorAction SilentlyContinue | Out-Null }
  }

  # Offer to disable stale physical NICs (disconnected)
  $stale = foreach ($ad in $phys | Where-Object Status -ne 'Up') {
    [PSCustomObject]@{ Name=$ad.Name; IfDesc=$ad.InterfaceDescription; Status=$ad.Status; Mac=$ad.MacAddress }
  }

  if ($stale.Count -gt 0) {
    Write-Host "`nStale physical NICs (disconnected):" -ForegroundColor Yellow
    $stale | Format-Table Name, IfDesc, Status, Mac -AutoSize
    $ans = Read-Host "Disable all listed stale adapters? (y/N)"
    if ($ans -match '^(?i)y$') {
      foreach ($s in $stale) {
        Act "Disable adapter $($s.Name)" { Disable-NetAdapter -Name $s.Name -Confirm:$false -ErrorAction Continue }
      }
    }
  }

  # Optional: Winsock/IP reset
  if ($DoWinsockReset) {
    Write-Host "`nWinsock/IP reset + DNS flush" -ForegroundColor Cyan
    Act "netsh winsock reset" { netsh winsock reset | Out-Null }
    Act "netsh int ip reset" { netsh int ip reset | Out-Null }
    Act "ipconfig /flushdns" { ipconfig /flushdns | Out-Null }
    Write-Host "Network stack changes staged; reboot recommended." -ForegroundColor Green
  }
}  # <-- closes DoNetwork

# ==================== Drivers: detailed report ====================
Write-Host "`n=== Drivers with errors (report only) ===" -ForegroundColor Cyan
function Get-CMErrorExplanation([int]$code){
  switch ($code) {
    1 {'Not configured correctly (reinstall)'}
    10 {'Device failed to start'}
    12 {'Resource conflict (memory/IRQ)'}
    14 {'Needs restart'}
    18 {'Reinstall the drivers'}
    22 {'Disabled'}
    28 {'Driver not installed'}
    31 {'Driver not working properly'}
    32 {'Driver service missing'}
    37 {'Driver init failed'}
    39 {'Driver corrupted/missing'}
    43 {'Device reported a problem'}
    default {"Code $code (see Device Manager details)"}
  }
}
if ($badDevs) {
  foreach ($d in $badDevs) {
    $ids = (Get-PnpDeviceProperty -InstanceId $d.PNPDeviceID -KeyName 'DEVPKEY_Device_HardwareIds' -ErrorAction SilentlyContinue).Data
    Write-Host ("- {0}" -f $d.Name) -ForegroundColor White
    Write-Host ("    Code: {0} → {1}" -f $d.ConfigManagerErrorCode, (Get-CMErrorExplanation $d.ConfigManagerErrorCode)) -ForegroundColor DarkGray
    if ($ids) { $ids | ForEach-Object { Write-Host ("    HWID: {0}" -f $_) -ForegroundColor DarkGray } }
  }
  Write-Host "Tip: Prefer vendor driver packages for Code 28/31/39/43. Use Device Manager → Update driver, or vendor installers." -ForegroundColor Yellow
} else {
  Write-Host "No problematic devices currently reported." -ForegroundColor Green
}

# ==================== Logon failures (4625): explain reasons ====================
Write-Host "`n=== Logon failures (4625) analysis ===" -ForegroundColor Cyan
try {
  if ($E4625 -and $E4625.Count -gt 0) {
    $parsed = foreach ($ev in $E4625) {
      $msg = $ev.Message
      $reasonHex = if ($msg -match 'Status:\s+0x([0-9A-Fa-f]+)') { "0x$($matches[1])" } else { $null }
      $ip = if ($msg -match 'Source Network Address:\s+([0-9A-Fa-f\:\.]+)') { $matches[1] } else { $null }
      $acct = if ($msg -match 'Account For Which Logon Failed:\s*Security ID:\s*.+\s*Account Name:\s*([^\r\n]+)') { $matches[1].Trim() } else { $null }
      [PSCustomObject]@{ Time=$ev.TimeCreated; Account=$acct; Status=$reasonHex; Source=$ip }
    }

    $map = @{
      '0xC000006A'='Bad password'
      '0xC0000064'='Unknown user'
      '0xC000006D'='Bad credentials'
      '0xC000018D'='Trust relationship failed'
      '0xC0000234'='Account locked out'
      '0xC0000070'='Workstation restriction'
      '0xC0000071'='Password expired'
    }

    $grp = $parsed | Group-Object Status | Sort-Object Count -Descending
    foreach ($g in $grp) {
      $meaning = if ($map.ContainsKey($g.Name)) { $map[$g.Name] } else { "See event details" }
      Write-Host ("{0} → {1} event(s) — {2}" -f $g.Name, $g.Count, $meaning)
    }

    $parsed | Sort-Object Time -Descending | Select-Object -First 5 | Format-Table Time, Account, Status, Source -AutoSize
    Write-Host "If trust failures (0xC000018D), check domain secure channel. If bad passwords, check saved creds, services, or RDP attempts." -ForegroundColor Yellow
  } else {
    Write-Host "No 4625 events in the selected window." -ForegroundColor Green
  }
} catch {
  Write-Warning "Could not read Security log."
}

Write-Host "`n=== Done. Next steps ===" -ForegroundColor Cyan
Write-Host "1) If you applied BCD or Winsock/IP changes, reboot."
Write-Host "2) Re-run your Laptop-FullDiagnostic.ps1 to verify warnings are reduced."
Write-Host "3) For drivers still in error, fetch vendor driver packages and install."
Write-Host "4) For persistent service failures, consider setting to DelayedAutoStart or disabling if non-critical."
Write-Host "5) For frequent logon failures, investigate source IPs and accounts; check saved credentials and services."
Write-Host "6) If domain trust failures (0xC000018D), consider repairing secure channel (see below)."