# =====================================================================
#  08 - Enable Always On and build the availability group
#   1. Install the SqlServer PowerShell module on each node (from PSGallery,
#      through the lab NAT) and run Enable-SqlAlwaysOn (restarts SQL).
#   2. Create HADR endpoints, logins and permissions on every node.
#   3. Create a test database and the AG on the first node (automatic seeding).
#   4. Join the other nodes, then add the listener.
#  Safe to re-run: each step checks before it creates.
# =====================================================================
. "$PSScriptRoot\LabCommon.ps1"
Assert-LabAdmin
Start-LabLog '08-Configure-AG'
try {
    $domainCred = Get-LabDomainCred
    $nodes   = @(Get-LabVM 'SQL' | ForEach-Object { $_.Name })
    $primary = $nodes[0]
    $fqdn    = $Lab.DomainName
    $svc     = $Lab.SqlServiceUpn
    $ep      = $Lab.EndpointPort

    # ---------- 1. Enable Always On ----------
    foreach ($n in $nodes) {
        Write-LabStep "Enabling Always On on $n"
        Invoke-Command -VMName $n -Credential $domainCred -ScriptBlock {
            . ([scriptblock]::Create($using:LabTsqlHelper))
            if ((Invoke-LabTsql "SELECT CAST(SERVERPROPERTY('IsHadrEnabled') AS int)" -Scalar) -eq 1) {
                '    already enabled'; return
            }
            [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
            if (-not (Get-Module -ListAvailable SqlServer)) {
                Install-PackageProvider -Name NuGet -MinimumVersion 2.8.5.201 -Force | Out-Null
                Set-PSRepository -Name PSGallery -InstallationPolicy Trusted
                Install-Module SqlServer -Scope AllUsers -Force -AllowClobber
            }
            Import-Module SqlServer
            Enable-SqlAlwaysOn -ServerInstance $env:COMPUTERNAME -Force    # restarts the SQL service
            Start-Service SQLSERVERAGENT -ErrorAction SilentlyContinue
            Start-Sleep -Seconds 10
            "    IsHadrEnabled = $(Invoke-LabTsql "SELECT CAST(SERVERPROPERTY('IsHadrEnabled') AS int)" -Scalar)"
        }
    }

    # ---------- 2. Endpoints, logins, permissions on every node ----------
    $nodeSql = @"
IF NOT EXISTS (SELECT 1 FROM sys.database_mirroring_endpoints)
    CREATE ENDPOINT [Hadr_endpoint] STATE = STARTED
        AS TCP (LISTENER_PORT = $ep)
        FOR DATABASE_MIRRORING (ROLE = ALL, ENCRYPTION = REQUIRED ALGORITHM AES);
IF NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'$svc')
    CREATE LOGIN [$svc] FROM WINDOWS;
GRANT CONNECT ON ENDPOINT::[Hadr_endpoint] TO [$svc];
IF NOT EXISTS (SELECT 1 FROM sys.server_principals WHERE name = N'NT AUTHORITY\SYSTEM')
    CREATE LOGIN [NT AUTHORITY\SYSTEM] FROM WINDOWS;
GRANT ALTER ANY AVAILABILITY GROUP TO [NT AUTHORITY\SYSTEM];
GRANT CONNECT SQL TO [NT AUTHORITY\SYSTEM];
GRANT VIEW SERVER STATE TO [NT AUTHORITY\SYSTEM];
IF EXISTS (SELECT 1 FROM sys.server_event_sessions WHERE name = 'AlwaysOn_health')
BEGIN
    ALTER EVENT SESSION [AlwaysOn_health] ON SERVER WITH (STARTUP_STATE = ON);
    IF NOT EXISTS (SELECT 1 FROM sys.dm_xe_sessions WHERE name = 'AlwaysOn_health')
        ALTER EVENT SESSION [AlwaysOn_health] ON SERVER STATE = START;
END
"@
    foreach ($n in $nodes) {
        Write-LabStep "Endpoint and permissions on $n"
        Invoke-Command -VMName $n -Credential $domainCred -ScriptBlock {
            . ([scriptblock]::Create($using:LabTsqlHelper))
            Invoke-LabTsql $using:nodeSql
            '    done'
        }
    }

    # ---------- 3. Test database and AG on the primary ----------
    $replicaList = ($nodes | ForEach-Object {
@"
    N'$_' WITH (
        ENDPOINT_URL = N'TCP://$_.$($fqdn):$ep',
        AVAILABILITY_MODE = SYNCHRONOUS_COMMIT,
        FAILOVER_MODE = AUTOMATIC,
        SEEDING_MODE = AUTOMATIC,
        SECONDARY_ROLE (ALLOW_CONNECTIONS = ALL))
"@ }) -join ",`n"

    $db = $Lab.TestDatabase
    $ag = $Lab.AGName
    $primarySql = @"
IF DB_ID(N'$db') IS NULL
BEGIN
    CREATE DATABASE [$db];
END;
ALTER DATABASE [$db] SET RECOVERY FULL;
IF NOT EXISTS (SELECT 1 FROM sys.availability_groups WHERE name = N'$ag')
BEGIN
    BACKUP DATABASE [$db] TO DISK = N'NUL';   -- a full backup is required before joining an AG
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
    Write-LabStep "Creating database $db and availability group $ag on $primary"
    Invoke-Command -VMName $primary -Credential $domainCred -ScriptBlock {
        . ([scriptblock]::Create($using:LabTsqlHelper))
        Invoke-LabTsql $using:primarySql
        '    done'
    }

    # ---------- 4. Join secondaries ----------
    $joinSql = @"
IF NOT EXISTS (SELECT 1 FROM sys.availability_groups WHERE name = N'$ag')
    ALTER AVAILABILITY GROUP [$ag] JOIN;
ALTER AVAILABILITY GROUP [$ag] GRANT CREATE ANY DATABASE;   -- lets automatic seeding create the DB
"@
    foreach ($n in ($nodes | Select-Object -Skip 1)) {
        Write-LabStep "Joining $n to $ag"
        Invoke-Command -VMName $n -Credential $domainCred -ScriptBlock {
            . ([scriptblock]::Create($using:LabTsqlHelper))
            Invoke-LabTsql $using:joinSql
            '    joined'
        }
    }

    # ---------- 5. Listener ----------
    $listenerSql = @"
IF NOT EXISTS (SELECT 1 FROM sys.availability_group_listeners WHERE dns_name = N'$($Lab.ListenerName)')
    ALTER AVAILABILITY GROUP [$ag]
    ADD LISTENER N'$($Lab.ListenerName)' (
        WITH IP ((N'$($Lab.ListenerIP)', N'$($Lab.SubnetMask)')),
        PORT = $($Lab.ListenerPort));
"@
    Write-LabStep "Adding listener $($Lab.ListenerName) ($($Lab.ListenerIP))"
    Invoke-Command -VMName $primary -Credential $domainCred -ScriptBlock {
        . ([scriptblock]::Create($using:LabTsqlHelper))
        Invoke-LabTsql $using:listenerSql
        '    done'
    }

    Write-LabStep 'Waiting for automatic seeding (up to 5 minutes)'
    $deadline = (Get-Date).AddMinutes(5)
    do {
        Start-Sleep -Seconds 15
        $health = Invoke-Command -VMName $primary -Credential $domainCred -ScriptBlock {
            . ([scriptblock]::Create($using:LabTsqlHelper))
            Invoke-LabTsql -Table @"
SELECT ar.replica_server_name, drs.synchronization_state_desc
FROM sys.dm_hadr_database_replica_states drs
JOIN sys.availability_replicas ar ON ar.replica_id = drs.replica_id
"@ | ForEach-Object { "$($_.replica_server_name)=$($_.synchronization_state_desc)" }
        }
        Write-Host "    $($health -join ', ')"
        $synced = @($health | Where-Object { $_ -like '*=SYNCHRONIZED' }).Count
    } while ($synced -lt $nodes.Count -and (Get-Date) -lt $deadline)

    Write-LabStep 'AG configured. Next: 09-Validate-Lab.ps1'
} finally { Stop-Transcript | Out-Null }
