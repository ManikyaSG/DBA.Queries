# =====================================================================
#  07 - Install a default SQL Server instance on each SQL node (silent)
#  Attaches the SQL ISO to each VM's DVD drive and runs setup.exe /Q.
#  Safe to re-run: nodes that already have MSSQLSERVER are skipped.
#
#  The SQL ISO must be full media. If you downloaded the small
#  "SQL20xx-SSEI-Dev.exe" installer, run it, pick "Download Media",
#  choose ISO, and point SqlIso in LabConfig.ps1 at that ISO.
# =====================================================================
. "$PSScriptRoot\LabCommon.ps1"
Assert-LabAdmin
Start-LabLog '07-Install-SQL'
try {
    $domainCred = Get-LabDomainCred

    foreach ($vm in (Get-LabVM 'SQL')) {
        $name = $vm.Name
        Write-LabStep "SQL Server on $name"

        $installed = Invoke-Command -VMName $name -Credential $domainCred -ScriptBlock {
            [bool](Get-Service -Name MSSQLSERVER -ErrorAction SilentlyContinue)
        }
        if ($installed) { Write-Host '    MSSQLSERVER already installed, skipping.'; continue }

        Write-Host '    attaching SQL ISO'
        Set-VMDvdDrive -VMName $name -Path $Lab.SqlIso
        Start-Sleep -Seconds 5

        Write-Host '    running setup (10-20 minutes)'
        $result = Invoke-Command -VMName $name -Credential $domainCred -ArgumentList `
            $Lab.SqlServiceUpn, $Lab.SqlServicePassword, $Lab.DomainFqdnAdmin, "$($Lab.DomainNetbios)\Domain Admins", $Lab.SqlProductKey -ScriptBlock {
            param($svc, $svcPw, $admin, $adminGroup, $productKey)
            $cd = Get-Volume | Where-Object { $_.DriveType -eq 'CD-ROM' -and $_.DriveLetter } |
                  Where-Object { Test-Path "$($_.DriveLetter):\setup.exe" } | Select-Object -First 1
            if (-not $cd) { throw 'SQL setup.exe not found on any DVD drive.' }
            $setupArgs = @(
                '/Q', '/ACTION=Install', '/FEATURES=SQLENGINE', '/INSTANCENAME=MSSQLSERVER',
                "/SQLSVCACCOUNT=`"$svc`"", "/SQLSVCPASSWORD=`"$svcPw`"",
                "/AGTSVCACCOUNT=`"$svc`"", "/AGTSVCPASSWORD=`"$svcPw`"", '/AGTSVCSTARTUPTYPE=Automatic',
                "/SQLSYSADMINACCOUNTS=`"$admin`" `"$adminGroup`"",
                '/TCPENABLED=1', '/UPDATEENABLED=False', '/IACCEPTSQLSERVERLICENSETERMS'
            )
            if ($productKey) { $setupArgs += "/PID=`"$productKey`"" }
            $p = Start-Process -FilePath "$($cd.DriveLetter):\setup.exe" -ArgumentList $setupArgs -Wait -PassThru
            [pscustomobject]@{ ExitCode = $p.ExitCode }
        }

        # 0 = success, 3010 = success but a reboot is required
        switch ($result.ExitCode) {
            0     { Write-Host '    installed.' -ForegroundColor Green }
            3010  { Write-Host '    installed; reboot required.' -ForegroundColor Yellow
                    Restart-LabVM -VMName $name -Credential $domainCred }
            default {
                throw ("Setup on $name failed with exit code $($result.ExitCode). " +
                       "Check Summary.txt under C:\Program Files\Microsoft SQL Server\<version>\Setup Bootstrap\Log on $name.")
            }
        }
        Set-VMDvdDrive -VMName $name -Path $null
    }

    Write-LabStep 'SQL Server installed. Next: 08-Configure-AG.ps1'
} finally { Stop-Transcript | Out-Null }
