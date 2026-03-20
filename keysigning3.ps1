# Prompt the user to enter a custom DNS name
$dnsName = Read-Host "Enter the DNS name (e.g., computername.domain.com)"

# Ensure the input is not empty
while ([string]::IsNullOrEmpty($dnsName)) {
    Write-Output "DNS name cannot be empty. Please enter a valid DNS name."
    $dnsName = Read-Host "Enter the DNS name (e.g., computername.domain.com)"
}

# Define other parameters for the certificate
$certPath = "C:\Path\To\YourCert.cer"
$validityDays = 365
$keySize = 3072

try {
    # Create a self-signed code signing certificate
    $cert = New-SelfSignedCertificate -Type CodeSigningCert -DnsName $dnsName `
        -CertStoreLocation "Cert:\LocalMachine\My" `
        -KeyLength $keySize `
        -NotAfter (Get-Date).AddDays($validityDays)

    # Export the certificate to a .cer file
    Export-Certificate -Cert $cert -FilePath $certPath

    # Import the .cer certificate to the Trusted Root Certification Authorities store
    $certStore = New-Object System.Security.Cryptography.X509Certificates.X509Store("Root", "LocalMachine")
    $certStore.Open("ReadWrite")
    $certBytes = [System.IO.File]::ReadAllBytes($certPath)
    $certStore.Add($certBytes)
    $certStore.Close()

    # Optionally, delete the exported .cer file after importing it
    Remove-Item -Path $certPath

    # Output information about the created certificate
    Write-Output "Certificate created and installed successfully."
    Write-Output "Subject: $($cert.Subject)"
    Write-Output "Thumbprint: $($cert.Thumbprint)"
    Write-Output "Valid From: $($cert.NotBefore)"
    Write-Output "Valid Until: $($cert.NotAfter)"
    Write-Output ""

    # Function to sign a script
    function Sign-Script {
        param (
            [string]$scriptPath,
            [System.Security.Cryptography.X509Certificates.X509Certificate2]$cert
        )

        if (Test-Path -Path $scriptPath) {
            Set-AuthenticodeSignature -FilePath $scriptPath -Certificate $cert
            Write-Output "Script '$scriptPath' has been signed successfully."
        } else {
            Write-Output "The script file '$scriptPath' does not exist."
        }
    }

    # Menu to ask user what script needs to be signed
    while ($true) {
        $scriptPath = Read-Host "Enter the full path of the script you want to sign (or type 'exit' to quit)"
        if ($scriptPath -eq 'exit') {
            break
        }
        Sign-Script -scriptPath $scriptPath -cert $cert
    }

    Write-Output "Exiting the script signing tool."
} catch {
    Write-Output "Error occurred: $_"
}




