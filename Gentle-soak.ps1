<# Gentle-SoakTest.ps1 — v3.2
   • Gentle overnight soak with CPU/Memory/Disk/Network load
   • Live timer/heartbeat on screen
   • Robust path handling (OneDrive/Desktop), auto-create output folders
   • CSV logging + summary.txt, safe cleanup

    Usage example:
      .\Gentle-soak.ps1 -DurationHours 12 -CpuTarget 40 -MemoryMB 2048 -MaxDiskMBps 10 -LogIntervalSec 60

   Version: 1.4 alpha — 14 Oct 2025
            
#>

[CmdletBinding()]
param(
  [ValidateRange(1,48)]  [int]$DurationHours  = 8,
  [ValidateRange(5,90)]  [int]$CpuTarget      = 35,
  [ValidateRange(0,32768)][int]$MemoryMB       = 1024,
  [ValidateRange(1,50)]  [int]$MaxDiskMBps    = 5,
  [ValidateRange(10,300)][int]$LogIntervalSec = 30
)

$ErrorActionPreference = 'Stop'

# --- Folder sanity check & creation (handles OneDrive/Desktop) ---
try {
    $desk = [Environment]::GetFolderPath('Desktop')
    if (-not (Test-Path $desk)) {
        $desk = Join-Path $env:USERPROFILE 'Desktop'
        if (-not (Test-Path $desk)) {
            Write-Host "Creating Desktop path: $desk" -ForegroundColor Yellow
            New-Item -ItemType Directory -Force -Path $desk | Out-Null
        }
    }
    $stamp  = Get-Date -Format 'yyyy-MM-dd_HH-mm-ss'
    $outDir = Join-Path $desk "Gentle-SoakTest_$stamp"
    if (-not (Test-Path $outDir)) {
        New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    }
    $tempDir = Join-Path $outDir 'temp'
    if (-not (Test-Path $tempDir)) {
        New-Item -ItemType Directory -Force -Path $tempDir | Out-Null
    }

    $logCsv     = Join-Path $outDir 'soak_metrics.csv'
    $summaryTxt = Join-Path $outDir 'summary.txt'
    Write-Host "Output directory ready: $outDir" -ForegroundColor Cyan
}
catch {
    Write-Error "Failed to prepare log folder: $($_.Exception.Message)"
    exit 1
}

Write-Host "`nStarting gentle soak test..." -ForegroundColor Cyan
Write-Host "Logs will be written to: $outDir`n"

# --- Time window ---
$StartTime = Get-Date
$EndTime   = (Get-Date).AddHours($DurationHours)

# --- Helpers ---
function Get-ThermalC {
  try {
    $t = Get-WmiObject -Namespace "root/wmi" -Class MSAcpi_ThermalZoneTemperature -ErrorAction Stop | Select-Object -First 1
    if ($t -and $t.CurrentTemperature) { [Math]::Round(($t.CurrentTemperature/10) - 273.15, 1) } else { $null }
  } catch { $null }
}

function Start-CpuWorkers {
  param([int]$Threads,[int]$WorkMs,[int]$RestMs,[datetime]$Until)
  $jobs = @()
  1..$Threads | ForEach-Object {
    $jobs += Start-Job -ScriptBlock {
      param($WorkMs, $RestMs, [datetime]$Until)
      $r = [Random]::new()
      while ((Get-Date) -lt $Until) {
        for ($i = 0; $i -lt 50000; $i++) { [Math]::Sqrt($i + $r.NextDouble()) | Out-Null }
        Start-Sleep -Milliseconds $WorkMs
        Start-Sleep -Milliseconds $RestMs
      }
    } -ArgumentList $WorkMs, $RestMs, $Until
  }
  return $jobs
}

function Start-MemWorker {
  param([int]$MB,[datetime]$Until)
  if ($MB -le 0) { return $null }
  return Start-Job -ScriptBlock {
    param([int]$MB,[datetime]$Until)
    try {
      $bytes = $MB * 1MB
      $buf = New-Object byte[] ($bytes)
      $rnd = [Random]::new()
      $chunk = [Math]::Max(4096, [int]($bytes * 0.01))
      while ((Get-Date) -lt $Until) {
        $off = $rnd.Next(0, [Math]::Max(1,$bytes - $chunk))
        $rnd.NextBytes($buf[$off..([Math]::Min($bytes-1,$off+$chunk-1))])
        Start-Sleep -Milliseconds 200
      }
    } catch {}
  } -ArgumentList $MB,$Until
}

function Start-DiskWorker {
  param([int]$MBps,[string]$Dir,[datetime]$Until)
  $MBps = [Math]::Max(1,[Math]::Min($MBps,50))
  $chunkBytes = 4MB
  $sleepMs = [int][Math]::Max(5, [Math]::Round( (1000.0 * $chunkBytes) / ([double]$MBps*1MB) ))
  $file = Join-Path $Dir 'io_throttle.bin'
  return Start-Job -ScriptBlock {
    param($file,$chunkBytes,$sleepMs,[datetime]$Until)
    try {
      $buf = New-Object byte[] ($chunkBytes)
      $rnd = [Random]::new()
      while ((Get-Date) -lt $Until) {
        $rnd.NextBytes($buf)
        # Write (append) then light read to exercise both directions
        if (-not (Test-Path $file)) { [System.IO.File]::WriteAllBytes($file, [byte[]]@()) }
        $fs = [System.IO.File]::Open($file, [System.IO.FileMode]::Open, [System.IO.FileAccess]::ReadWrite, [System.IO.FileShare]::Read)
        try {
          $fs.Seek(0, [System.IO.SeekOrigin]::End) | Out-Null
          $fs.Write($buf, 0, $buf.Length)
          $fs.Flush()
        } finally { $fs.Dispose() }
        [void][System.IO.File]::ReadAllBytes($file)
        Start-Sleep -Milliseconds $sleepMs
      }
    } catch {}
  } -ArgumentList $file,$chunkBytes,$sleepMs,$Until
}

function Start-NetWorker {
  param([datetime]$Until)
  $gw = "127.0.0.1"
  try {
    $route = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction Stop | Sort-Object RouteMetric | Select-Object -First 1
    if ($route -and $route.NextHop) { $gw = $route.NextHop }
  } catch {}
  return Start-Job -ScriptBlock {
    param($gw,[datetime]$Until)
    while ((Get-Date) -lt $Until) {
      try { Test-Connection -TargetName $gw -Count 1 -Quiet | Out-Null } catch {}
      Start-Sleep -Seconds 2
    }
  } -ArgumentList $gw,$Until
}

# --- Safe memory cap (keep ~1GB free)
try {
  $os = Get-CimInstance Win32_OperatingSystem
  $freeMB = [int]([double]$os.FreePhysicalMemory / 1024)
} catch { $freeMB = 2048 }
$maxAlloc = [Math]::Max(0, $freeMB - 1024)
if ($MemoryMB -gt $maxAlloc) {
  Write-Host "Capping MemoryMB from $MemoryMB → $maxAlloc (free mem guard)" -ForegroundColor Yellow
  $MemoryMB = $maxAlloc
}

# --- CPU worker sizing ---
$lp = [Environment]::ProcessorCount
$workers = [Math]::Max(1, [Math]::Min($lp, [Math]::Round($lp * ($CpuTarget/100.0))))
$workMs  = 50
$restMs  = [int][Math]::Max(10, [Math]::Round($workMs * ((100-$CpuTarget)/[double]$CpuTarget)))

Write-Host ("CPU workers: {0} (target ~{1}% load)" -f $workers,$CpuTarget) -ForegroundColor Yellow

# --- CSV header ---
"timestamp,cpu_total,mem_available_mb,mem_reserved_mb,disk_bps,net_bps,therm_celsius" | Out-File -FilePath $logCsv -Encoding UTF8 -Force

# --- Start background workers ---
$cpuJobs = Start-CpuWorkers -Threads $workers -WorkMs $workMs -RestMs $restMs -Until $EndTime
$memJob  = Start-MemWorker -MB $MemoryMB -Until $EndTime
$diskJob = Start-DiskWorker -MBps $MaxDiskMBps -Dir $tempDir -Until $EndTime
$netJob  = Start-NetWorker -Until $EndTime

# --- Perf counters we sample ---
$counterPaths = @(
  '\Processor(_Total)\% Processor Time',
  '\Memory\Available MBytes',
  '\PhysicalDisk(_Total)\Disk Bytes/sec',
  '\Network Interface(*)\Bytes Total/sec'
)

# --- Main loop with live timer/heartbeat ---
while ((Get-Date) -lt $EndTime) {
  $now      = Get-Date
  $elapsed  = New-TimeSpan -Start $StartTime -End $now

  # Defaults
  $cpu=$null; $memAvail=$null; $diskBps=$null; $netBps=$null; $therm=$null

  try {
    $c = Get-Counter -Counter $counterPaths -SampleInterval 1 -MaxSamples 1 -ErrorAction Stop
    $cpu      = [math]::Round(($c.CounterSamples | Where-Object {$_.Path -like '*Processor(_Total)% Processor Time*'}).CookedValue,1)
    $memAvail = [int][math]::Round(($c.CounterSamples | Where-Object {$_.Path -like '*Memory*Available MBytes*'}).CookedValue,0)
    $diskBps  = [int][math]::Round(($c.CounterSamples | Where-Object {$_.Path -like '*PhysicalDisk(_Total)Disk Bytes/sec*'}).CookedValue,0)
    $netVals  = ($c.CounterSamples | Where-Object {$_.Path -like '*Network Interface(*)Bytes Total/sec*'}).CookedValue
    if ($netVals) { $netBps = [int]([decimal]($netVals | Measure-Object -Sum).Sum) }
    $therm    = Get-ThermalC
  } catch {}

  # Log CSV
  "{0},{1},{2},{3},{4},{5},{6}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'),($cpu -as [string]),($memAvail -as [string]),$MemoryMB,($diskBps -as [string]),($netBps -as [string]),($therm -as [string]) |
    Out-File -FilePath $logCsv -Append -Encoding UTF8

  # On-screen heartbeat
  $cpuStr   = if ($cpu -ne $null) { "{0,3:N0}%" -f $cpu } else { "---" }
  $memStr   = if ($memAvail -ne $null) { "{0,5:N0} MB" -f $memAvail } else { "---" }
  $diskStr  = if ($diskBps -ne $null) { "{0,5:N1} MB/s" -f ($diskBps/1MB) } else { "---" }
  $thermStr = if ($therm -ne $null) { "{0,3:N0}°C" -f $therm } else { "--" }

  Write-Host ("`r[{0:HH:mm:ss}]  Runtime: {1:hh\:mm\:ss}  |  CPU: {2}  MEM Avail: {3}  Disk: {4}  Temp: {5}    " `
             -f $now,$elapsed,$cpuStr,$memStr,$diskStr,$thermStr) -ForegroundColor Green -NoNewline

  Start-Sleep -Seconds $LogIntervalSec
}

Write-Host "`nTest duration complete. Finalizing..." -ForegroundColor Cyan

# --- Teardown & cleanup ---
Get-Job | Stop-Job -Force -ErrorAction SilentlyContinue
Get-Job | Receive-Job -AutoRemoveJob -ErrorAction SilentlyContinue | Out-Null
Remove-Item -Path $tempDir -Recurse -Force -ErrorAction SilentlyContinue

# --- Summary ---
try {
  $rows = Import-Csv -Path $logCsv
  if ($rows.Count -gt 0) {
    $cpuAvg    = [math]::Round((($rows | Measure-Object -Property cpu_total -Average).Average),1)
    $cpuMax    = [math]::Round((($rows | Measure-Object -Property cpu_total -Maximum).Maximum),1)
    $memMin    = [int](($rows | Measure-Object -Property mem_available_mb -Minimum).Minimum)
    $diskMax   = [int](($rows | Measure-Object -Property disk_bps -Maximum).Maximum)
    $netMax    = [int](($rows | Measure-Object -Property net_bps -Maximum).Maximum)
    $thermMax  = ($rows | Where-Object { $_.therm_celsius } | Measure-Object -Property therm_celsius -Maximum).Maximum

@"
Gentle Soak Test Summary
========================
Start:  $StartTime
End:    $(Get-Date)
Samples: $($rows.Count)  (interval ${LogIntervalSec}s)

CPU avg/max: $cpuAvg% / $cpuMax%
Memory reserved: $MemoryMB MB   (min available: $memMin MB)
Disk peak: $([math]::Round($diskMax/1MB,1)) MB/s
Net peak:  $([math]::Round($netMax/1MB,2)) MB/s
Thermal max: $thermMax °C

Log folder: $outDir
"@ | Out-File -FilePath $summaryTxt -Encoding UTF8 -Force
  } else {
    "No samples recorded." | Out-File -FilePath $summaryTxt -Encoding UTF8 -Force
  }
} catch {
  ("Summary failed: {0}" -f $_.Exception.Message) | Out-File -FilePath $summaryTxt -Encoding UTF8 -Force
}

Write-Host "`nDone. Results saved in: $outDir" -ForegroundColor Green

