# Define the threshold for short-lived certificates (in days)
$shortCertificateThreshold = 7

# Define the path to save the output CSV file
$csvFilePath = "C:\Path\To\Output\ShortCertificates.csv"

# Initialize an array to store certificate details
$certificateDetails = @()

# Function to analyze signed binaries
Function AnalyzeSignedBinaries {
    param ($rootPath)

    Get-ChildItem -Path $rootPath -Recurse -File -ErrorAction SilentlyContinue | ForEach-Object {
        $fileSignature = Get-AuthenticodeSignature $_.FullName
        if ($fileSignature.Status -eq "Valid" -and $fileSignature.SignerCertificate) {
            # Calculate certificate validity period
            $validFrom = $fileSignature.SignerCertificate.NotBefore
            $validTo = $fileSignature.SignerCertificate.NotAfter
            $validityDays = ($validTo - $validFrom).Days

            if ($validityDays -le $shortCertificateThreshold) {
                # Check if the file was timestamped
                $isTimestamped = $fileSignature.TimestampServer ? "Yes" : "No"

                # Store certificate details
                $certificateDetails += [PSCustomObject]@{
                    FilePath      = $_.FullName
                    Issuer        = $fileSignature.SignerCertificate.Issuer
                    Thumbprint    = $fileSignature.SignerCertificate.Thumbprint
                    ValidityDays  = $validityDays
                    Timestamped   = $isTimestamped
                }
            }
        }
    }
}

# Function to analyze processes authenticated by certificates
Function AnalyzeProcesses {
    Get-Process | ForEach-Object {
        $processPath = $_.MainModule.FileName 2>$null
        if ($processPath) {
            $fileSignature = Get-AuthenticodeSignature $processPath
            if ($fileSignature.Status -eq "Valid" -and $fileSignature.SignerCertificate) {
                Write-Output "Process: $($_.ProcessName) authenticated by certificate issued by $($fileSignature.SignerCertificate.Issuer)"
            }
        }
    }
}

# Scan all drives for signed binaries and analyze them
Write-Output "Analyzing signed binaries across all drives..."
$drives = Get-PSDrive -PSProvider FileSystem
foreach ($drive in $drives) {
    AnalyzeSignedBinaries $drive.Root
}

# Export the certificate details to a CSV file
Write-Output "Exporting certificate details to CSV..."
$certificateDetails | Export-Csv -Path $csvFilePath -NoTypeInformation

# Analyze running processes
Write-Output "Analyzing processes authenticated by certificates..."
AnalyzeProcesses

Write-Output "Script execution completed. Results saved to $csvFilePath"
