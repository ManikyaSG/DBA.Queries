# =====================================================================
#  10 - Add more availability groups, one database and listener each
#  Run after 08. Reuses the existing HADR endpoints and permissions.
#  Edit $NewAGs below to change names, IPs or which node is primary.
#  Safe to re-run: existing databases, AGs, joins and listeners are skipped.
# =====================================================================
. "$PSScriptRoot\LabCommon.ps1"
Assert-LabAdmin
Start-LabLog '10-Add-AGs'

# Primaries are split across both nodes so you can practise with
# AGs owned by different replicas. Listener IPs must be free in the lab subnet.
$NewAGs = @(
    @{ Name = 'LabAG2'; Database = 'AG2DB'; Listener = 'LabAG2L'; ListenerIP = '192.168.50.21'; Primary = 'SQL01' }
    @{ Name = 'LabAG3'; Database = 'AG3DB'; Listener = 'LabAG3L'; ListenerIP = '192.168.50.22'; Primary = 'SQL02' }
    @{ Name = 'LabAG4'; Database = 'AG4DB'; Listener = 'LabAG4L'; ListenerIP = '192.168.50.23'; Primary = 'SQL01' }
)

try {
    $domainCred = Get-LabDomainCred
    $nodes = @(Get-LabVM 'SQL' | ForEach-Object { $_.Name })
    $fqdn  = $Lab.DomainName
    $ep    = $Lab.EndpointPort

    $replicaList = ($nodes | ForEach-Object {
@"
    N'$_' WITH (
        ENDPOINT_URL = N'TCP://$_.$($fqdn):$ep',
        AVAILABILITY_MODE = SYNCHRONOUS_COMMIT,
        FAILOVER_MODE = AUTOMATIC,
        SEEDING_MODE = AUTOMATIC,
        SECONDARY_ROLE (ALLOW_CONNECTIONS = ALL))
"@ }) -join ",`n"

    foreach ($a in $NewAGs) {
        $ag = $a.Name; $db = $a.Database; $primary = $a.Primary
        if ($nodes -notcontains $primary) { throw "Primary '$primary' for $ag is not one of: $($nodes -join ', ')" }
        $secondaries = @($nodes | Where-Object { $_ -ne $primary })

        # ---------- database + AG on the chosen primary ----------
        $primarySql = @"
IF DB_ID(N'$db') IS NULL
    CREATE DATABASE [$db];
ALTER DATABASE [$db] SET RECOVERY FULL;
IF NOT EXISTS (SELECT 1 FROM sys.availability_groups WHERE name = N'$ag')
BEGIN
    BACKUP DATABASE [$db] TO DISK = N'NUL';
    EXEC (N'USE [$db]; IF OBJECT_ID(N''dbo.Heartbeat'') IS NULL
            CREATE TABLE dbo.Heartbeat (Id int IDENTITY PRIMARY KEY, WrittenOn sysname DEFAULT @@SERVERNAME, At datetime2 DEFAULT SYSDATETIME());
          INSERT dbo.Heartbeat DEFAULT VALUES;');
    CREATE AVAILABILITY GROUP [$ag]
    WITH (AUTOMATED_BACKUP_PREFERENCE = SECONDARY, DB_FAILOVER = ON)
    FOR DATABASE [$db]
    REPLICA ON
$replicaList;
END
"@
        Write-LabStep "Creating $db and $ag on $primary"
        Invoke-Command -VMName $primary -Credential $domainCred -ScriptBlock {
            . ([scriptblock]::Create($using:LabTsqlHelper))
            Invoke-LabTsql $using:primarySql
            '    done'
        }

        # ---------- join the other replicas ----------
        $joinSql = @"
IF NOT EXISTS (SELECT 1 FROM sys.availability_groups WHERE name = N'$ag')
    ALTER AVAILABILITY GROUP [$ag] JOIN;
ALTER AVAILABILITY GROUP [$ag] GRANT CREATE ANY DATABASE;
"@
        foreach ($s in $secondaries) {
            Write-LabStep "Joining $s to $ag"
            Invoke-Command -VMName $s -Credential $domainCred -ScriptBlock {
                . ([scriptblock]::Create($using:LabTsqlHelper))
                Invoke-LabTsql $using:joinSql
                '    joined'
            }
        }

        # ---------- listener ----------
        $listenerSql = @"
IF NOT EXISTS (SELECT 1 FROM sys.availability_group_listeners WHERE dns_name = N'$($a.Listener)')
    ALTER AVAILABILITY GROUP [$ag]
    ADD LISTENER N'$($a.Listener)' (
        WITH IP ((N'$($a.ListenerIP)', N'$($Lab.SubnetMask)')),
        PORT = $($Lab.ListenerPort));
"@
        Write-LabStep "Adding listener $($a.Listener) ($($a.ListenerIP))"
        Invoke-Command -VMName $primary -Credential $domainCred -ScriptBlock {
            . ([scriptblock]::Create($using:LabTsqlHelper))
            Invoke-LabTsql $using:listenerSql
            '    done'
        }
    }

    # ---------- wait for seeding of all new databases ----------
    Write-LabStep 'Waiting for automatic seeding (up to 5 minutes)'
    $agNames = ($NewAGs | ForEach-Object { "N'$($_.Name)'" }) -join ','
    $expected = $NewAGs.Count * $nodes.Count
    $healthSql = @"
SELECT g.name AS ag, ar.replica_server_name AS replica, drs.synchronization_state_desc AS state
FROM sys.dm_hadr_database_replica_states drs
JOIN sys.availability_replicas ar ON ar.replica_id = drs.replica_id
JOIN sys.availability_groups g ON g.group_id = drs.group_id
WHERE g.name IN ($agNames);
"@
    $deadline = (Get-Date).AddMinutes(5)
    do {
        Start-Sleep -Seconds 15
        # Each primary sees all replica rows for its own AGs, so ask every node and de-duplicate.
        $rows = foreach ($n in $nodes) {
            Invoke-Command -VMName $n -Credential $domainCred -ScriptBlock {
                . ([scriptblock]::Create($using:LabTsqlHelper))
                Invoke-LabTsql $using:healthSql -Table | ForEach-Object { "$($_.ag)/$($_.replica)=$($_.state)" }
            }
        }
        $rows = @($rows | Sort-Object -Unique)
        Write-Host "    $($rows -join ', ')"
        $synced = @($rows | Where-Object { $_ -like '*=SYNCHRONIZED' }).Count
    } while ($synced -lt $expected -and (Get-Date) -lt $deadline)

    if ($synced -lt $expected) {
        Write-Warning 'Not every database reports SYNCHRONIZED yet. Check the AG dashboard in SSMS.'
    }
    Write-LabStep 'Done. Run 09-Validate-Lab.ps1 to see the cluster groups.'
} finally { Stop-Transcript | Out-Null }
