<# Laptop-FullDiagnostic.ps1 — v1.3
 - Shows progress for every step (including ExportJSON, BuildTriage, RenderHTML)
 - Clamps progress percentage to 0–100
 - Defensive null handling for HTML builder
 - Optional: -DeepScan, -FixNetwork, -Days N
#>

[CmdletBinding()]
param(
  [switch]$DeepScan,
  [switch]$FixNetwork,
  [int]$Days = 3
)

$ErrorActionPreference = 'Stop'

# --- Privilege check
$IsAdmin = ([Security.Principal.WindowsPrincipal] [Security.Principal.WindowsIdentity]::GetCurrent()
).IsInRole([Security.Principal.WindowsBuiltinRole]::Administrator)
if (-not $IsAdmin) { Write-Warning "Please run as Administrator for full diagnostics." }

# --- Paths
$TimeStamp = Get-Date -Format "yyyy-MM-dd_HH-mm-ss"
$Desk = [Environment]::GetFolderPath('Desktop')
$OutDir = Join-Path $Desk "Laptop-Diagnostic-$TimeStamp"
$null = New-Item -Path $OutDir -ItemType Directory -Force
$ReportHtml = Join-Path $OutDir "Laptop-Diagnostic-Report.html"
$Since = (Get-Date).AddDays(-1 * [math]::Abs($Days))

# --- Helpers
function Invoke-Safe {
  param([string]$Name, [scriptblock]$Script)
  Write-Verbose "Running section: $Name"
  try {
    $result = & $Script
    [PSCustomObject]@{ Name = $Name; Success = $true; Data = $result; Error = $null }
  }
  catch {
    [PSCustomObject]@{ Name = $Name; Success = $false; Data = $null; Error = $_.Exception.Message }
  }
}

function Export-Section {
  param([string]$SectionName, $Object)
  $jsonPath = Join-Path $OutDir "$SectionName.json"
  try { $Object | ConvertTo-Json -Depth 6 | Out-File -FilePath $jsonPath -Encoding UTF8 } catch {}
  return $jsonPath
}

function To-HtmlTable {
  [CmdletBinding()]
  param(
    [AllowNull()] $Data,
    [string]$Title = "Data"
  )
  $html = "<h3>$Title</h3>"
  if ($null -eq $Data) { return $html + "<p><i>No data</i></p>" }
  $html += ($Data | ConvertTo-Html -Fragment)
  return $html
}

# --- Progress bookkeeping
$work = @(
  'SystemInfo','BootConfig','Storage','DriverIssues','StartupItems',
  'ScheduledTasksMissingTargets','ServiceStartFailures','NetworkConfig',
  'NetworkErrorsInEventLog','WindowsUpdate','LogonAndProfileIssues',
  'AccountAndDomainStatus','GroupPolicyRecent'
)
if ($DeepScan) { $work += @('DISM_CheckHealth','SFC_Scan','DefenderQuickScan') }
if ($FixNetwork) { $work += @('NetworkReset') }

# include post-processing tasks
$work += @('ExportJSON','BuildTriage','RenderHTML')

$total = $work.Count
$step = 0

function Step-Progress {
  param([string]$Activity)
  $script:step++
  $pctRaw = ($step / [math]::Max($total,1)) * 100
  $pct = [int]([math]::Min([math]::Max($pctRaw,0),100))   # clamp 0–100
  Write-Progress -Activity "Laptop Full Diagnostic" -Status $Activity -PercentComplete $pct
  Write-Host ("[{0,2}/{1}] {2}" -f $step,$total,$Activity)
}

$sections = @()

# --- Sections
Step-Progress "Collecting System Info"
$sections += Invoke-Safe -Name "SystemInfo" -Script {
  $os = Get-CimInstance Win32_OperatingSystem
  $cs = Get-CimInstance Win32_ComputerSystem
  $bios = Get-CimInstance Win32_BIOS
  $tpm = $null; try { $tpm = Get-Tpm } catch {}
  [PSCustomObject]@{
    ComputerName = $env:COMPUTERNAME
    UserName     = $env:USERNAME
    OS           = "$($os.Caption) $($os.Version) (Build $($os.BuildNumber))"
    InstallDate  = ([Management.ManagementDateTimeConverter]::ToDateTime($os.InstallDate))
    LastBoot     = ([Management.ManagementDateTimeConverter]::ToDateTime($os.LastBootUpTime))
    UptimeHours  = [math]::Round(((Get-Date) - ([Management.ManagementDateTimeConverter]::ToDateTime($os.LastBootUpTime))).TotalHours, 2)
    Domain       = $cs.Domain
    PartOfDomain = $cs.PartOfDomain
    BIOSVersion  = $bios.SMBIOSBIOSVersion
    SecureBoot   = (Confirm-SecureBootUEFI -ErrorAction SilentlyContinue)
    TPMPresent   = $tpm.TpmPresent
    TPMReady     = $tpm.TpmReady
  }
}

Step-Progress "Reading BCD / Boot entries"
$sections += Invoke-Safe -Name "BootConfig" -Script {
  $raw = (bcdedit /enum) 2>$null
  [PSCustomObject]@{ Raw = if ($raw) { $raw -join "`n" } else { $null } }
}

Step-Progress "Checking storage & volumes"
$sections += Invoke-Safe -Name "Storage" -Script {
  $phys = Get-PhysicalDisk -ErrorAction SilentlyContinue
  $vols = Get-Volume -ErrorAction SilentlyContinue | Select DriveLetter, FileSystemLabel, FileSystem, Size, SizeRemaining, HealthStatus
  [PSCustomObject]@{ PhysicalDisks = $phys; Volumes = $vols }
}

Step-Progress "Scanning driver issues"
$sections += Invoke-Safe -Name "DriverIssues" -Script {
  Get-CimInstance Win32_PnPEntity |
    Where-Object { $_.ConfigManagerErrorCode -and $_.ConfigManagerErrorCode -ne 0 } |
    Select Name, PNPDeviceID, ConfigManagerErrorCode
}

Step-Progress "Collecting startup items"
$sections += Invoke-Safe -Name "StartupItems" -Script {
  Get-CimInstance Win32_StartupCommand | Select Name, Command, Location
}

Step-Progress "Scanning scheduled tasks for missing targets"
$sections += Invoke-Safe -Name "ScheduledTasksMissingTargets" -Script {
  $bad = @()
  foreach ($t in Get-ScheduledTask) {
    foreach ($a in $t.Actions) {
      if ($a.Execute) {
        $exe = $a.Execute
        $exists = (Test-Path $exe) -or ($exe -match '^(?i)(cmd|powershell|pwsh|wscript|cscript|schtasks|msiexec|rundll32|reg|dllhost|svchost|explorer)\.exe$')
        if (-not $exists) {
          $bad += [PSCustomObject]@{
            TaskPath   = $t.TaskPath
            TaskName   = $t.TaskName
            Execute    = $a.Execute
            Arguments  = $a.Arguments
            WorkingDir = $a.WorkingDirectory
          }
        }
      }
    }
  }
  $bad
}

Step-Progress "Pulling recent service failures"
$sections += Invoke-Safe -Name "ServiceStartFailures" -Script {
  Get-WinEvent -FilterHashtable @{LogName='System'; Level=2; StartTime=$Since } -ErrorAction SilentlyContinue |
    Where-Object { $_.ProviderName -in @('Service Control Manager','Service Control Manager Configuration','Service Control Manager - Eventlog Provider') } |
    Select TimeCreated, Id, ProviderName, Message | Sort TimeCreated -Descending
}

Step-Progress "Capturing network config (IPv4/IPv6, routes)"
$sections += Invoke-Safe -Name "NetworkConfig" -Script {
  [PSCustomObject]@{
    Adapters     = Get-NetAdapter | Select Name, InterfaceDescription, Status, LinkSpeed, MacAddress
    IPConfig     = Get-NetIPConfiguration | Select InterfaceAlias, IPv4Address, IPv6Address, DNSServer, NetProfile
    IPInterfaces = Get-NetIPInterface | Select InterfaceAlias, AddressFamily, Dhcp, ConnectionState, WeakHostSend, WeakHostReceive
    Routes       = Get-NetRoute | Select ifIndex, DestinationPrefix, NextHop, RouteMetric, Protocol
  }
}

Step-Progress "Scanning event logs for network errors"
$sections += Invoke-Safe -Name "NetworkErrorsInEventLog" -Script {
  Get-WinEvent -FilterHashtable @{LogName='System'; StartTime=$Since } -ErrorAction SilentlyContinue |
    Where-Object { $_.ProviderName -in @('Tcpip','DNS Client Events','WinHttpAutoProxySvc','NETLOGON') } |
    Select TimeCreated, Id, ProviderName, Message | Sort TimeCreated -Descending
}

Step-Progress "Collecting Windows Update events"
$sections += Invoke-Safe -Name "WindowsUpdate" -Script {
  Get-WinEvent -FilterHashtable @{LogName='System'; StartTime=$Since } -ErrorAction SilentlyContinue |
    Where-Object { $_.ProviderName -in @('WindowsUpdateClient','Microsoft-Windows-WindowsUpdateClient') } |
    Select TimeCreated, Id, ProviderName, Message | Sort TimeCreated -Descending
}

Step-Progress "Pulling logon/profile issues"
$sections += Invoke-Safe -Name "LogonAndProfileIssues" -Script {
  $sec = @()
  try {
    $sec = Get-WinEvent -FilterHashtable @{LogName='Security'; StartTime=$Since } -ErrorAction Stop |
      Where-Object { $_.Id -in 4625, 4740, 4771, 4776 } |
      Select TimeCreated, Id, ProviderName, Message
  } catch {}
  $sysProfile = Get-WinEvent -FilterHashtable @{LogName='Application'; StartTime=$Since } -ErrorAction SilentlyContinue |
    Where-Object { $_.ProviderName -in @('User Profile Service','Winlogon') -and ($_.Id -in 1502,1508,1511,1515,6006,6005) } |
    Select TimeCreated, Id, ProviderName, Message
  [PSCustomObject]@{
    SecurityEvents = if ($sec) { $sec | Sort TimeCreated -Descending } else { @() }
    ProfileEvents  = if ($sysProfile) { $sysProfile | Sort TimeCreated -Descending } else { @() }
  }
}

Step-Progress "Checking account & domain status"
$sections += Invoke-Safe -Name "AccountAndDomainStatus" -Script {
  $domainInfo = try {
    [PSCustomObject]@{
      IsDomainJoined = (Get-CimInstance Win32_ComputerSystem).PartOfDomain
      Domain         = (Get-CimInstance Win32_ComputerSystem).Domain
      SecureChannelOK= (Test-ComputerSecureChannel -Verbose:$false -ErrorAction Stop)
    }
  } catch { [PSCustomObject]@{ IsDomainJoined=$false; Domain=$null; SecureChannelOK=$null } }
  $localUsers = try { Get-LocalUser | Select Name, Enabled, PasswordExpires, PasswordChangeableDate, PasswordLastSet, LastLogon } catch { @() }
  [PSCustomObject]@{ DomainInfo = $domainInfo; LocalUsers = $localUsers }
}

Step-Progress "Summarising Group Policy"
$sections += Invoke-Safe -Name "GroupPolicyRecent" -Script {
  try { 
    $c = gpresult /r /scope computer
    $u = gpresult /r /scope user
    @($c;"";$u)
  } catch { "gpresult not available: $($_.Exception.Message)" }
}

if ($DeepScan) {
  Step-Progress "DISM /CheckHealth"
  $sections += Invoke-Safe -Name "DISM_CheckHealth" -Script { DISM /Online /Cleanup-Image /CheckHealth }
  Step-Progress "SFC /scannow"
  $sections += Invoke-Safe -Name "SFC_Scan" -Script { sfc /scannow }
  Step-Progress "Defender quick scan"
  $sections += Invoke-Safe -Name "DefenderQuickScan" -Script {
    try { Start-MpScan -ScanType QuickScan -ErrorAction Stop; Get-MpThreat -ErrorAction SilentlyContinue } 
    catch { "Defender scan not available or failed: $($_.Exception.Message)" }
  }
}

if ($FixNetwork) {
  Step-Progress "Resetting network (Winsock/IP) and flushing DNS"
  $sections += Invoke-Safe -Name "NetworkReset" -Script {
    netsh winsock reset
    netsh int ip reset
    ipconfig /flushdns
    "Winsock/IP reset and DNS cache flushed. A reboot is recommended."
  }
}

# --- Export JSON per section
Step-Progress "Exporting JSON data"
$jsonRefs = foreach ($s in $sections) {
  $secName = $s.Name
  $payload = if ($s.Success) { $s.Data } else { @{ Error = $s.Error } }
  [PSCustomObject]@{
    Name = $secName
    Json = Export-Section -SectionName $secName -Object $payload
    Success = $s.Success
    Error = $s.Error
  }
}

# --- Styles
$css = @"
<style>
body { font-family: Segoe UI, Roboto, Arial, sans-serif; margin: 24px; }
h1 { margin-bottom: 0; }
h2 { margin-top: 32px; border-bottom: 1px solid #ddd; padding-bottom: 8px; }
h3 { margin-top: 20px; }
pre, code { background: #f7f7f7; padding: 8px; border-radius: 6px; display:block; white-space: pre-wrap; }
.summary { background: #f0f6ff; border: 1px solid #cfe0ff; padding: 12px; border-radius: 8px; }
.ok { color: #1f7a1f; }
.warn { color: #a85e00; }
.err { color: #a80000; }
table { border-collapse: collapse; width: 100%; }
th, td { border: 1px solid #e5e5e5; padding: 6px 8px; font-size: 12px; }
th { background: #fafafa; }
.small { font-size: 12px; color: #666; }
</style>
"@

# --- Triage builder
function Build-Triage {
  param($sections, $Days)
  $triage = @()

  # Boot/BCD
  $bcd = $sections | Where-Object Name -eq 'BootConfig'
  $bcdRaw = $null; try { $bcdRaw = $bcd.Data.Raw } catch {}
  $multiBoot = $false
  if ($bcdRaw) {
    $multiBoot = (($bcdRaw -split "`r?`n" | Where-Object { $_ -match "identifier\s+\{" }).Count -gt 1)
  }
  $triage += [PSCustomObject]@{
    Area="Boot/BCD"
    Finding= if ($bcdRaw -and $multiBoot) {"Possible multiple boot entries"} elseif ($bcdRaw) {"Single boot entry"} else {"No BCD output (permission/UEFI quirk)"} 
    Severity= if ($bcdRaw -and $multiBoot) {"Warn"} elseif ($bcdRaw) {"OK"} else {"Warn"}
  }

  # Drivers
  $drv = $sections | Where-Object Name -eq 'DriverIssues'
  $drvCount = 0; try { $drvCount = ($drv.Data | Measure-Object).Count } catch {}
  $triage += [PSCustomObject]@{ Area="Drivers"; Finding="$drvCount devices reporting errors"; Severity= if ($drvCount -gt 0) {"Warn"} else {"OK"} }

  # Scheduled tasks
  $tsk = $sections | Where-Object Name -eq 'ScheduledTasksMissingTargets'
  $tskCount = 0; try { $tskCount = ($tsk.Data | Measure-Object).Count } catch {}
  $triage += [PSCustomObject]@{ Area="Scheduled Tasks"; Finding="$tskCount tasks with missing targets"; Severity= if ($tskCount -gt 0) {"Warn"} else {"OK"} }

  # Services
  $svc = $sections | Where-Object Name -eq 'ServiceStartFailures'
  $svcCount = 0; try { $svcCount = ($svc.Data | Measure-Object).Count } catch {}
  $triage += [PSCustomObject]@{ Area="Services"; Finding="$svcCount recent service failures"; Severity= if ($svcCount -gt 0) {"Warn"} else {"OK"} }

  # Network
  $net = $sections | Where-Object Name -eq 'NetworkConfig'
  $downCount = 0; try { $downCount = ($net.Data.Adapters | Where-Object { $_.Status -ne 'Up' }).Count } catch {}
  $triage += [PSCustomObject]@{ Area="Network"; Finding= if ($downCount -gt 0) {"Some adapters not Up"} else {"Adapters OK"}; Severity= if ($downCount -gt 0) {"Warn"} else {"OK"} }

  # Logon failures
  $log = $sections | Where-Object Name -eq 'LogonAndProfileIssues'
  $failCount = 0; try { $failCount = ($log.Data.SecurityEvents | Where-Object { $_.Id -eq 4625 }).Count } catch {}
  $triage += [PSCustomObject]@{ Area="Logon"; Finding="$failCount failed logons in last $Days day(s)"; Severity= if ($failCount -gt 0) {"Warn"} else {"OK"} }

  # Domain trust
  $acct = $sections | Where-Object Name -eq 'AccountAndDomainStatus'
  $isJoined = $false; $trustOK = $null
  try { $isJoined = [bool]$acct.Data.DomainInfo.IsDomainJoined; $trustOK = $acct.Data.DomainInfo.SecureChannelOK } catch {}
  if ($isJoined) {
    $triage += [PSCustomObject]@{ Area="Domain Trust"; Finding= if ($trustOK) {"Secure channel OK"} else {"Secure channel FAILED"}; Severity= if ($trustOK) {"OK"} else {"Err"} }
  }

  return $triage
}

# --- Build triage
Step-Progress "Building triage summary"
$triage = Build-Triage -sections $sections -Days $Days

# --- Build HTML
Step-Progress "Rendering HTML report"
$html = @()
$html += "<html><head><meta charset='utf-8'/>$css<title>Laptop Diagnostic Report</title></head><body>"
$html += "<h1>Laptop Diagnostic Report</h1>"
$html += "<div class='small'>Generated: $(Get-Date) &mdash; Scope: last $Days day(s)</div>"
$html += "<div class='summary'><b>Triage Summary</b><br/><ul>"
foreach ($t in $triage) {
  $cls = switch ($t.Severity) { 'OK' {'ok'} 'Warn' {'warn'} default {'err'} }
  $html += "<li><span class='$cls'>[$($t.Severity)]</span> <b>$($t.Area):</b> $($t.Finding)</li>"
}
$html += "</ul></div>"

foreach ($sec in $sections) {
  $html += "<h2>$($sec.Name)</h2>"
  if (-not $sec.Success) {
    $html += "<p class='err'><b>Error:</b> $([System.Web.HttpUtility]::HtmlEncode($sec.Error))</p>"
    continue
  }

  switch ($sec.Name) {
    "SystemInfo" { $html += To-HtmlTable -Data $sec.Data -Title "System Overview" }
    "BootConfig" {
      $content = if ($sec.Data.Raw) { $sec.Data.Raw } else { "(no BCD output)" }
      $html += "<pre>" + [System.Web.HttpUtility]::HtmlEncode($content) + "</pre>"
    }
    "Storage" {
      $html += To-HtmlTable -Data $sec.Data.PhysicalDisks -Title "Physical Disks"
      $html += To-HtmlTable -Data $sec.Data.Volumes -Title "Volumes"
    }
    "DriverIssues" { $html += To-HtmlTable -Data $sec.Data -Title "Devices with Config Errors" }
    "StartupItems" { $html += To-HtmlTable -Data $sec.Data -Title "Startup Items" }
    "ScheduledTasksMissingTargets" { $html += To-HtmlTable -Data $sec.Data -Title "Tasks with Missing Targets" }
    "ServiceStartFailures" { $html += To-HtmlTable -Data $sec.Data -Title "Recent Service Failures" }
    "NetworkConfig" {
      $html += To-HtmlTable -Data $sec.Data.Adapters -Title "Network Adapters"
      $html += To-HtmlTable -Data $sec.Data.IPConfig -Title "IP Configuration"
      $html += To-HtmlTable -Data $sec.Data.IPInterfaces -Title "IP Interfaces"
      $html += To-HtmlTable -Data $sec.Data.Routes -Title "Routes"
    }
    "NetworkErrorsInEventLog" { $html += To-HtmlTable -Data $sec.Data -Title "Network Errors in Event Log" }
    "WindowsUpdate" { $html += To-HtmlTable -Data $sec.Data -Title "Windows Update Events" }
    "LogonAndProfileIssues" {
      $html += To-HtmlTable -Data $sec.Data.SecurityEvents -Title "Security Log: Failed Logons / Lockouts"
      $html += To-HtmlTable -Data $sec.Data.ProfileEvents -Title "Profile/Winlogon Events"
    }
    "AccountAndDomainStatus" {
      $html += To-HtmlTable -Data $sec.Data.DomainInfo -Title "Domain Status"
      $html += To-HtmlTable -Data $sec.Data.LocalUsers -Title "Local Users"
    }
    default { $html += To-HtmlTable -Data $sec.Data -Title $sec.Name }
  }

  $jsonRef = $jsonRefs | Where-Object Name -eq $sec.Name
  if ($jsonRef) {
    $link = Split-Path -Leaf $jsonRef.Json
    $html += "<p class='small'>Raw data: <code>$link</code> (in report folder)</p>"
  }
}

$html += "<hr/><div class='small'>Report folder: $OutDir</div></body></html>"
$html -join "`n" | Out-File -FilePath $ReportHtml -Encoding UTF8

Write-Progress -Activity "Laptop Full Diagnostic" -Completed
Write-Host "`nReport written to:`n$ReportHtml" -ForegroundColor Cyan
Write-Host "Folder: $OutDir`n" -ForegroundColor Cyan

if ($triage | Where-Object { $_.Severity -eq 'Err' }) { exit 1 } else { exit 0 }
