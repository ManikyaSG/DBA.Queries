# =====================================================================
#  09 - Show cluster and AG health; optionally test a planned failover
#    .\09-Validate-Lab.ps1                 # status only
#    .\09-Validate-Lab.ps1 -TestFailover   # fail over to the current secondary
# =====================================================================
param([switch]$TestFailover)
. "$PSScriptRoot\LabCommon.ps1"
Assert-LabAdmin
Start-LabLog '09-Validate-Lab'
try {
    $domainCred = Get-LabDomainCred
    $nodes = @(Get-LabVM 'SQL' | ForEach-Object { $_.Name })
    $ag    = $Lab.AGName

    $statusSql = @"
SELECT ar.replica_server_name AS replica, rs.role_desc AS role,
       rs.synchronization_health_desc AS health, rs.connected_state_desc AS connected
FROM sys.dm_hadr_availability_replica_states rs
JOIN sys.availability_replicas ar ON ar.replica_id = rs.replica_id
JOIN sys.availability_groups g ON g.group_id = ar.group_id
WHERE g.name = N'$ag';
"@

    function Show-LabStatus {
        Write-LabStep 'Cluster nodes and groups'
        Invoke-Command -VMName $nodes[0] -Credential $domainCred -ScriptBlock {
            Get-ClusterNode  | Format-Table Name, State -AutoSize | Out-String
            Get-ClusterGroup | Format-Table Name, OwnerNode, State -AutoSize | Out-String
        }
        Write-LabStep "Availability group $ag"
        foreach ($n in $nodes) {
            Invoke-Command -VMName $n -Credential $domainCred -ScriptBlock {
                . ([scriptblock]::Create($using:LabTsqlHelper))
                $t = Invoke-LabTsql $using:statusSql -Table
                $t | Where-Object { $_.replica -eq $env:COMPUTERNAME } |
                    Format-Table replica, role, health, connected -AutoSize | Out-String
            }
        }
    }

    Show-LabStatus

    if ($TestFailover) {
        $target = foreach ($n in $nodes) {
            $role = Invoke-Command -VMName $n -Credential $domainCred -ScriptBlock {
                . ([scriptblock]::Create($using:LabTsqlHelper))
                $agName = $using:ag
                Invoke-LabTsql -Scalar @"
SELECT rs.role_desc FROM sys.dm_hadr_availability_replica_states rs
JOIN sys.availability_groups g ON g.group_id = rs.group_id
WHERE rs.is_local = 1 AND g.name = N'$agName'
"@
            }
            if ($role -eq 'SECONDARY') { $n; break }
        }
        if (-not $target) { throw 'No secondary replica found to fail over to.' }

        Write-LabStep "Planned failover of $ag to $target"
        Invoke-Command -VMName $target -Credential $domainCred -ScriptBlock {
            . ([scriptblock]::Create($using:LabTsqlHelper))
            $agName = $using:ag
            Invoke-LabTsql "ALTER AVAILABILITY GROUP [$agName] FAILOVER;"
            '    failover command completed'
        }
        Start-Sleep -Seconds 10
        Show-LabStatus
    }

    Write-Host "`nTo connect from SSMS on the host (not domain-joined), start SSMS with domain credentials for network access only:"
    Write-Host "    runas /netonly /user:$($Lab.DomainFqdnAdmin) `"<path to Ssms.exe>`""
    Write-Host "then connect to '$($Lab.ListenerIP),$($Lab.ListenerPort)' with Windows authentication. Or RDP to a VM and use SSMS there."

} finally { Stop-Transcript | Out-Null }
