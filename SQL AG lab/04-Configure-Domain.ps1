# =====================================================================
#  04 - Promote DC01 to a new forest, then create the SQL service account
#  After promotion, LAB\Administrator has the same password as the old
#  local Administrator (AdminPassword in LabConfig.ps1).
#  Safe to re-run: skips promotion if the domain already exists.
# =====================================================================
. "$PSScriptRoot\LabCommon.ps1"
Assert-LabAdmin
Start-LabLog '04-Configure-Domain'
try {
    $dc = Get-LabVM 'DC' | Select-Object -First 1
    $localCred  = Get-LabLocalCred
    $domainCred = Get-LabDomainCred

    # Is it already a DC? Try a domain logon first.
    $isDc = $false
    try {
        $isDc = Invoke-Command -VMName $dc.Name -Credential $domainCred -ErrorAction Stop -ScriptBlock {
            (Get-CimInstance Win32_ComputerSystem).DomainRole -ge 4
        }
    } catch { $isDc = $false }

    if (-not $isDc) {
        Write-LabStep "Installing AD DS on $($dc.Name) and creating forest $($Lab.DomainName)"
        Invoke-Command -VMName $dc.Name -Credential $localCred `
            -ArgumentList $Lab.DomainName, $Lab.DomainNetbios, $Lab.AdminPassword -ScriptBlock {
            param($domain, $netbios, $pw)
            Install-WindowsFeature AD-Domain-Services, DNS -IncludeManagementTools | Out-Null
            Import-Module ADDSDeployment
            Install-ADDSForest -DomainName $domain -DomainNetbiosName $netbios `
                -SafeModeAdministratorPassword (ConvertTo-SecureString $pw -AsPlainText -Force) `
                -InstallDns -NoRebootOnCompletion -Force -WarningAction SilentlyContinue | Out-Null
        }
        Restart-LabVM -VMName $dc.Name -Credential $domainCred
    } else {
        Write-LabStep "$($dc.Name) is already a domain controller"
    }

    Write-LabStep 'Waiting for Active Directory Web Services'
    $deadline = (Get-Date).AddMinutes(15)
    while ($true) {
        try {
            $d = Invoke-Command -VMName $dc.Name -Credential $domainCred -ErrorAction Stop -ScriptBlock { (Get-ADDomain).DNSRoot }
            Write-Host "    domain $d is answering."
            break
        } catch {
            if ((Get-Date) -gt $deadline) { throw 'AD did not come up within 15 minutes.' }
            Start-Sleep -Seconds 15
        }
    }

    Write-LabStep 'Configuring DNS and creating the SQL service account'
    Invoke-Command -VMName $dc.Name -Credential $domainCred `
        -ArgumentList $dc.IP, $Lab.DnsForwarder, $Lab.SqlServiceAccount, $Lab.SqlServicePassword -ScriptBlock {
        param($dcIp, $fwd, $svc, $svcPw)
        $nic = Get-NetAdapter | Where-Object Status -eq 'Up' | Select-Object -First 1
        Set-DnsClientServerAddress -InterfaceIndex $nic.ifIndex -ServerAddresses $dcIp
        $existing = @((Get-DnsServerForwarder).IPAddress | ForEach-Object { $_.IPAddressToString })
        if ($existing -notcontains $fwd) {
            Add-DnsServerForwarder -IPAddress $fwd -ErrorAction SilentlyContinue
        }
        $securePw = ConvertTo-SecureString $svcPw -AsPlainText -Force
        if (-not (Get-ADUser -Filter "SamAccountName -eq '$svc'")) {
            New-ADUser -Name $svc -SamAccountName $svc -Enabled $true -PasswordNeverExpires $true `
                -CannotChangePassword $true -Description 'SQL Server lab service account' `
                -AccountPassword $securePw -ErrorAction Stop
            "    created $svc"
        } else {
            # Keep the account in step with LabConfig.ps1, and repair it if an
            # earlier run left it disabled without a password.
            Set-ADAccountPassword -Identity $svc -Reset -NewPassword $securePw -ErrorAction Stop
            Enable-ADAccount -Identity $svc -ErrorAction Stop
            "    $svc already existed: password reset to the config value and account enabled"
        }
    }

    Write-LabStep 'Domain ready. Next: 05-Join-Domain.ps1'
} finally { Stop-Transcript | Out-Null }
