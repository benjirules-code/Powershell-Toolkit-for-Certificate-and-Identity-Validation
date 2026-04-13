# Save as: Clean-OrphanedAppRegistry.ps1
param (
    [switch]$ExportToCSV
)

function Get-OrphanedApps {
    param (
        [string[]]$RegistryPaths
    )

    $orphaned = @()

    foreach ($path in $RegistryPaths) {
        if (Test-Path $path) {
            Get-ChildItem -Path $path -ErrorAction SilentlyContinue | ForEach-Object {
                $key = $_
                try {
                    $props = Get-ItemProperty -Path $key.PSPath

                    $displayName = $props.DisplayName
                    $publisher   = $props.Publisher
                    $version     = $props.DisplayVersion
                    $installLoc  = $props.InstallLocation
                    $uninstall   = $props.UninstallString

                    # Skip entries with no display name
                    if (-not $displayName) {
                        return
                    }

                    # Determine if the path exists
                    $pathExists = $false
                    if ($installLoc -and (Test-Path $installLoc)) {
                        $pathExists = $true
                    } elseif ($uninstall) {
                        # Extract folder or file from uninstall string
                        $exe = ($uninstall -split '"')[1]
                        if ($exe -and (Test-Path $exe)) {
                            $pathExists = $true
                        }
                    }

                    # If neither exists, it’s likely orphaned
                    if (-not $pathExists) {
                        $orphaned += [PSCustomObject]@{
                            DisplayName   = $displayName
                            Version       = $version
                            Publisher     = $publisher
                            InstallPath   = $installLoc
                            UninstallPath = $uninstall
                            RegistryPath  = $key.PSPath
                        }
                    }
                } catch {
                    # Skip unreadable keys
                }
            }
        }
    }

    return $orphaned
}

# Registry locations where app data is stored
$registryPaths = @(
    "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall",
    "HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall",
    "HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall"
)

Write-Host "`n[🔍] Scanning for orphaned application registry entries..." -ForegroundColor Cyan
$orphanedApps = Get-OrphanedApps -RegistryPaths $registryPaths

if ($orphanedApps.Count -eq 0) {
    Write-Host "`n[✔] No orphaned application entries found." -ForegroundColor Green
    return
}

Write-Host "`n[⚠] Found $($orphanedApps.Count) orphaned registry entries:" -ForegroundColor Yellow
$orphanedApps | Sort-Object DisplayName | Format-Table DisplayName, Version, Publisher, RegistryPath -AutoSize

# Optional CSV export
if ($ExportToCSV) {
    $csvPath = "$env:USERPROFILE\Desktop\OrphanedApps.csv"
    $orphanedApps | Export-Csv -Path $csvPath -NoTypeInformation -Encoding UTF8
    Write-Host "`n[📁] Exported orphaned entries to: $csvPath" -ForegroundColor Cyan
}

# Confirm deletion
$confirm = Read-Host "`nDo you want to delete these orphaned registry keys? (y/n)"
if
