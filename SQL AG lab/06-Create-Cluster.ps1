# =====================================================================
#  06 - Build the Windows Server Failover Cluster (no shared storage)
#  Installs Failover Clustering on the SQL nodes, validates, creates the
#  cluster, then adds a file share witness on DC01.
#  Safe to re-run: an existing cluster is reused.
#
#  NOTE: New-Cluster runs inside SQL01 and has to reach SQL02 and the DC.
#  If it fails with "access denied" (a credential double-hop problem),
#  sign in to SQL01 as LAB\Administrator (Hyper-V Connect or RDP) and run
#  the commands printed at the end of this script there.
# =====================================================================
. "$PSScriptRoot\LabCommon.ps1"
Assert-LabAdmin
Start-LabLog '06-Create-Cluster'
try {
    $domainCred = Get-LabDomainCred
    $dc     = Get-LabVM 'DC' | Select-Object -First 1
    $nodes  = @(Get-LabVM 'SQL' | ForEach-Object { $_.Name })
    $first  = $nodes[0]
    $witnessPath = "\\$($dc.Name)\$($Lab.WitnessShare)"

    Write-LabStep "Installing Failover Clustering on $($nodes -join ', ')"
    foreach ($n in $nodes) {
        $r = Invoke-Command -VMName $n -Credential $domainCred -ScriptBlock {
            Install-WindowsFeature Failover-Clustering -IncludeManagementTools
        }
        Write-Host "    $n : $($r.ExitCode)"
        if ("$($r.RestartNeeded)" -eq 'Yes') { Restart-LabVM -VMName $n -Credential $domainCred }
    }

    Write-LabStep 'Creating the cluster'
    $fallback = @"
Test-Cluster -Node $($nodes -join ',') -Include 'Inventory','Network','System Configuration'
New-Cluster -Name $($Lab.ClusterName) -Node $($nodes -join ',') -StaticAddress $($Lab.ClusterIP) -NoStorage
"@
    try {
        Invoke-Command -VMName $first -Credential $domainCred -ErrorAction Stop `
            -ArgumentList $Lab.ClusterName, $nodes, $Lab.ClusterIP -ScriptBlock {
            param($clu, $nodes, $ip)
            $existing = Get-Cluster -ErrorAction SilentlyContinue
            if ($existing) { "    cluster $($existing.Name) already exists"; return }
            "    validating (storage tests skipped; no shared disks in an AG lab)"
            $report = Test-Cluster -Node $nodes -Include 'Inventory', 'Network', 'System Configuration' -WarningAction SilentlyContinue
            "    validation report: $($report.FullName)"
            New-Cluster -Name $clu -Node $nodes -StaticAddress $ip -NoStorage -WarningAction SilentlyContinue | Out-Null
            "    cluster $clu created"
        }
    } catch {
        Write-Warning "Cluster creation failed: $($_.Exception.Message)"
        Write-Host "`nRun this inside $first as $($Lab.DomainFqdnAdmin), then re-run this script:`n" -ForegroundColor Yellow
        Write-Host $fallback
        throw
    }

    Write-LabStep "Creating file share witness $witnessPath"
    Invoke-Command -VMName $dc.Name -Credential $domainCred `
        -ArgumentList $Lab.WitnessShare, "$($Lab.DomainNetbios)\$($Lab.ClusterName)`$", "$($Lab.DomainNetbios)\Domain Admins" -ScriptBlock {
        param($share, $cno, $admins)
        $path = "C:\$share"
        New-Item -ItemType Directory -Path $path -Force | Out-Null
        if (-not (Get-SmbShare -Name $share -ErrorAction SilentlyContinue)) {
            New-SmbShare -Name $share -Path $path -FullAccess $cno, $admins | Out-Null
        }
        & icacls.exe $path /grant "${cno}:(OI)(CI)F" | Out-Null
        "    share ready, $cno has full control"
    }

    Write-LabStep 'Setting quorum to the file share witness'
    try {
        Invoke-Command -VMName $first -Credential $domainCred -ErrorAction Stop -ArgumentList $witnessPath -ScriptBlock {
            param($w)
            Set-ClusterQuorum -FileShareWitness $w | Out-Null
            Get-ClusterQuorum | Format-List Cluster, QuorumResource | Out-String
        }
    } catch {
        Write-Warning "Quorum change failed: $($_.Exception.Message)"
        Write-Host "Run inside $first : Set-ClusterQuorum -FileShareWitness $witnessPath" -ForegroundColor Yellow
        throw
    }

    Write-LabStep 'Cluster ready. Next: 07-Install-SQL.ps1'
} finally { Stop-Transcript | Out-Null }
