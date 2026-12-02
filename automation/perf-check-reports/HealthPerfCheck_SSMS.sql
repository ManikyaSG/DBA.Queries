/*******************************************************************************
 File    : HealthPerfCheck_SSMS.sql   (automation/perf-check-reports)
 Purpose : Health & performance check of the current instance, plain T-SQL.
           Two settings only (below), no thresholds, no procedures, nothing installed, no email.
           Open in SSMS, Results to Grid (Ctrl+D), press F5.
           Every grid starts with a [section] column naming it.
           Values are as of now (or since SQL Server started, where noted).
           Throughput (last section) is sampled every @SampleSec seconds for
           @DurationMin minutes - set both at the top. Default: 30 s for 5 min.
*******************************************************************************/
SET NOCOUNT ON;

DECLARE @SampleSec   int = 30,   -- seconds between throughput samples (last section)
        @DurationMin int = 5;    -- minutes the throughput sampling runs (0 = one interval of @SampleSec)

-- Instance
SELECT N'Instance' AS [section],
       @@SERVERNAME                                        AS server_name,
       SERVERPROPERTY('ComputerNamePhysicalNetBIOS')       AS active_node,
       SERVERPROPERTY('Edition')                           AS edition,
       SERVERPROPERTY('ProductVersion')                    AS build,
       SERVERPROPERTY('ProductLevel')                      AS product_level,
       SERVERPROPERTY('ProductUpdateLevel')                AS cumulative_update,
       SERVERPROPERTY('Collation')                         AS collation,
       SERVERPROPERTY('IsClustered')                       AS is_fci,
       SERVERPROPERTY('IsHadrEnabled')                     AS always_on_enabled,
       i.sqlserver_start_time                              AS sql_started,
       DATEDIFF(HOUR, i.sqlserver_start_time, GETDATE())   AS sql_uptime_hours,
       i.cpu_count                                         AS logical_cpus,
       i.physical_memory_kb / 1024                         AS physical_memory_mb
FROM sys.dm_os_sys_info AS i;

-- SQL Server services
SELECT N'SQL Server services' AS [section], servicename, status_desc, startup_type_desc, service_account, last_startup_time
FROM sys.dm_server_services
ORDER BY servicename;

-- Memory
SELECT N'Memory' AS [section],
       (SELECT cntr_value / 1024 FROM sys.dm_os_performance_counters WHERE counter_name = N'Target Server Memory (KB)' AND object_name LIKE N'%Memory Manager%') AS target_server_mb,
       (SELECT cntr_value / 1024 FROM sys.dm_os_performance_counters WHERE counter_name = N'Total Server Memory (KB)'  AND object_name LIKE N'%Memory Manager%') AS total_server_mb,
       (SELECT cntr_value FROM sys.dm_os_performance_counters WHERE counter_name = N'Memory Grants Pending' AND object_name LIKE N'%Memory Manager%')           AS memory_grants_pending,
       (SELECT cntr_value FROM sys.dm_os_performance_counters WHERE counter_name = N'Page life expectancy' AND object_name LIKE N'%Buffer Manager%')            AS page_life_expectancy_s,
       pm.physical_memory_in_use_kb / 1024 AS sql_memory_in_use_mb,
       sm.available_physical_memory_kb / 1024 AS os_available_mb,
       sm.system_memory_state_desc
FROM sys.dm_os_process_memory AS pm
CROSS JOIN sys.dm_os_sys_memory AS sm;

-- CPU, last 10 minutes (one row per minute)
SELECT TOP (10) N'CPU (last 10 min)' AS [section],
       DATEADD(ms, -1 * (si.ms_ticks - rb.[timestamp]), GETDATE()) AS sample_time,
       rb.record.value('(./Record/SchedulerMonitorEvent/SystemHealth/ProcessUtilization)[1]', 'int') AS sql_cpu_pct,
       100 - rb.record.value('(./Record/SchedulerMonitorEvent/SystemHealth/SystemIdle)[1]', 'int')
           - rb.record.value('(./Record/SchedulerMonitorEvent/SystemHealth/ProcessUtilization)[1]', 'int') AS other_cpu_pct
FROM (SELECT [timestamp], CONVERT(xml, record) AS record
      FROM sys.dm_os_ring_buffers
      WHERE ring_buffer_type = N'RING_BUFFER_SCHEDULER_MONITOR' AND record LIKE N'%<SystemHealth>%') AS rb
CROSS JOIN sys.dm_os_sys_info AS si
ORDER BY rb.[timestamp] DESC;

-- Databases & backups (backups from this instance's msdb only)
SELECT N'Databases & backups' AS [section],
       d.name, d.state_desc, d.user_access_desc, d.recovery_model_desc, d.compatibility_level,
       SUSER_SNAME(d.owner_sid) AS owner_name, sz.size_mb, lu.cntr_value AS log_used_pct, d.log_reuse_wait_desc,
       ag.name AS ag_name, rs.role_desc AS ag_role, drs.synchronization_state_desc AS ag_sync_state,
       bk.last_full, bk.last_diff, bk.last_log
FROM sys.databases AS d
OUTER APPLY (SELECT SUM(CAST(mf.size AS bigint)) * 8 / 1024 AS size_mb FROM sys.master_files AS mf WHERE mf.database_id = d.database_id) AS sz
LEFT JOIN sys.dm_os_performance_counters AS lu
       ON lu.object_name LIKE N'%:Databases%' AND lu.counter_name = N'Percent Log Used'
      AND RTRIM(lu.instance_name) COLLATE DATABASE_DEFAULT = d.name COLLATE DATABASE_DEFAULT
LEFT JOIN sys.availability_replicas AS ar ON ar.replica_id = d.replica_id
LEFT JOIN sys.availability_groups AS ag ON ag.group_id = ar.group_id
LEFT JOIN sys.dm_hadr_availability_replica_states AS rs ON rs.replica_id = d.replica_id
LEFT JOIN sys.dm_hadr_database_replica_states AS drs ON drs.database_id = d.database_id AND drs.is_local = 1
OUTER APPLY (SELECT MAX(CASE WHEN b.type = 'D' THEN b.backup_finish_date END) AS last_full,
                    MAX(CASE WHEN b.type = 'I' THEN b.backup_finish_date END) AS last_diff,
                    MAX(CASE WHEN b.type = 'L' THEN b.backup_finish_date END) AS last_log
             FROM msdb.dbo.backupset AS b
             WHERE b.database_name COLLATE DATABASE_DEFAULT = d.name COLLATE DATABASE_DEFAULT) AS bk
ORDER BY d.database_id;

-- Always On - replicas
SELECT N'Always On - replicas' AS [section],
       ag.name AS ag_name, ar.replica_server_name, gs.primary_replica, rs.role_desc,
       ar.availability_mode_desc, ar.failover_mode_desc, rs.connected_state_desc, rs.synchronization_health_desc,
       ar.secondary_role_allow_connections_desc, ar.endpoint_url, ar.backup_priority
FROM sys.availability_groups AS ag
JOIN sys.availability_replicas AS ar ON ar.group_id = ag.group_id
LEFT JOIN sys.dm_hadr_availability_replica_states AS rs ON rs.replica_id = ar.replica_id
LEFT JOIN sys.dm_hadr_availability_group_states AS gs ON gs.group_id = ag.group_id
ORDER BY ag.name, ar.replica_server_name;

-- Always On - listeners
SELECT N'Always On - listeners' AS [section],
       ag.name AS ag_name, l.dns_name AS listener, l.port, ip.ip_address, ip.ip_subnet_mask,
       CASE ip.is_dhcp WHEN 1 THEN N'DHCP' ELSE N'Static' END AS ip_type, ip.state_desc AS ip_state
FROM sys.availability_group_listeners AS l
JOIN sys.availability_groups AS ag ON ag.group_id = l.group_id
LEFT JOIN sys.availability_group_listener_ip_addresses AS ip ON ip.listener_id = l.listener_id
ORDER BY ag.name, l.dns_name;

-- Always On - databases per replica (queues in KB)
SELECT N'Always On - databases' AS [section],
       ag.name AS ag_name, adc.database_name, ar.replica_server_name, drs.is_primary_replica,
       drs.synchronization_state_desc, drs.synchronization_health_desc, drs.is_suspended,
       drs.log_send_queue_size AS send_queue_kb, drs.redo_queue_size AS redo_queue_kb, drs.last_commit_time
FROM sys.dm_hadr_database_replica_states AS drs
JOIN sys.availability_replicas AS ar ON ar.replica_id = drs.replica_id
JOIN sys.availability_groups AS ag ON ag.group_id = drs.group_id
LEFT JOIN sys.availability_databases_cluster AS adc ON adc.group_id = drs.group_id AND adc.group_database_id = drs.group_database_id
ORDER BY ag.name, adc.database_name, ar.replica_server_name;

-- Cluster & quorum
SELECT N'Cluster & quorum' AS [section],
       c.cluster_name, c.quorum_type_desc, c.quorum_state_desc,
       m.member_name, m.member_type_desc, m.member_state_desc, m.number_of_quorum_votes
FROM sys.dm_hadr_cluster_members AS m
CROSS JOIN sys.dm_hadr_cluster AS c
ORDER BY m.member_name;

-- Disk space (volumes holding database files)
SELECT DISTINCT N'Disk space' AS [section],
       vs.volume_mount_point, vs.logical_volume_name,
       CAST(vs.total_bytes / 1073741824.0 AS decimal(10, 1)) AS total_gb,
       CAST(vs.available_bytes / 1073741824.0 AS decimal(10, 1)) AS free_gb,
       CAST(vs.available_bytes * 100.0 / vs.total_bytes AS decimal(5, 1)) AS free_pct
FROM sys.master_files AS f
CROSS APPLY sys.dm_os_volume_stats(f.database_id, f.file_id) AS vs
ORDER BY free_pct;

-- Error log: current log, lines containing 'error' (xp_readerrorlog is undocumented but standard)
EXEC sys.xp_readerrorlog 0, 1, N'error';

-- sp_configure: key settings and pending changes
SELECT N'sp_configure' AS [section], name, value_in_use, value AS configured
FROM sys.configurations
WHERE CAST(value AS sql_variant) <> CAST(value_in_use AS sql_variant)
   OR name IN (N'max server memory (MB)', N'min server memory (MB)', N'max degree of parallelism', N'cost threshold for parallelism',
               N'optimize for ad hoc workloads', N'backup compression default', N'remote admin connections', N'Database Mail XPs',
               N'xp_cmdshell', N'clr enabled', N'blocked process threshold (s)')
ORDER BY name;

-- Linked servers, endpoints, certificates, XE sessions
SELECT N'Linked servers' AS [section], name, product, provider, data_source FROM sys.servers WHERE is_linked = 1 ORDER BY name;

SELECT N'Endpoints' AS [section], e.name, e.type_desc, e.state_desc, t.port
FROM sys.endpoints AS e LEFT JOIN sys.tcp_endpoints AS t ON t.endpoint_id = e.endpoint_id
WHERE e.endpoint_id > 5 ORDER BY e.name;

SELECT N'Certificates' AS [section], name, expiry_date FROM master.sys.certificates WHERE name NOT LIKE N'##%' ORDER BY expiry_date;

SELECT N'XE sessions' AS [section], s.name, CASE WHEN r.name IS NULL THEN N'stopped' ELSE N'running' END AS state
FROM sys.server_event_sessions AS s LEFT JOIN sys.dm_xe_sessions AS r ON r.name = s.name
ORDER BY s.name;

/*-----------------------------------------------------------------------------
  PERFORMANCE
-----------------------------------------------------------------------------*/
-- Blocked sessions (now)
SELECT N'Blocked sessions' AS [section],
       r.session_id, r.blocking_session_id, r.wait_type, r.wait_time / 1000 AS wait_s, r.wait_resource,
       DB_NAME(r.database_id) AS db, s.login_name, s.host_name, s.program_name, r.command, t.text AS sql_text
FROM sys.dm_exec_requests AS r
JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
WHERE r.blocking_session_id <> 0
ORDER BY r.wait_time DESC;

-- Head blockers (blocking others, not blocked themselves)
SELECT N'Head blockers' AS [section],
       s.session_id, s.login_name, s.host_name, s.program_name, s.status, s.open_transaction_count, t.text AS last_sql_text
FROM sys.dm_exec_sessions AS s
LEFT JOIN sys.dm_exec_connections AS c ON c.session_id = s.session_id
OUTER APPLY sys.dm_exec_sql_text(c.most_recent_sql_handle) AS t
WHERE s.session_id IN (SELECT blocking_session_id FROM sys.dm_exec_requests WHERE blocking_session_id <> 0)
  AND s.session_id NOT IN (SELECT session_id FROM sys.dm_exec_requests WHERE blocking_session_id <> 0);

-- Active user requests (now), longest first
SELECT N'Active requests' AS [section],
       r.session_id, r.status, r.command, DB_NAME(r.database_id) AS db, s.login_name, s.host_name, s.program_name,
       r.start_time, DATEDIFF(SECOND, r.start_time, GETDATE()) AS elapsed_s, r.cpu_time AS cpu_ms, r.logical_reads, r.writes,
       r.wait_type, r.wait_time AS wait_ms, r.blocking_session_id, r.granted_query_memory * 8 / 1024 AS granted_mb,
       SUBSTRING(t.text, r.statement_start_offset / 2 + 1,
                 (CASE r.statement_end_offset WHEN -1 THEN DATALENGTH(t.text) ELSE r.statement_end_offset END - r.statement_start_offset) / 2 + 1) AS statement
FROM sys.dm_exec_requests AS r
JOIN sys.dm_exec_sessions AS s ON s.session_id = r.session_id AND s.is_user_process = 1
OUTER APPLY sys.dm_exec_sql_text(r.sql_handle) AS t
WHERE r.session_id <> @@SPID
ORDER BY elapsed_s DESC;

-- Memory grants (now)
SELECT N'Memory grants' AS [section],
       g.session_id, s.login_name, s.program_name,
       CASE WHEN g.grant_time IS NULL THEN N'WAITING' ELSE N'GRANTED' END AS grant_state,
       g.requested_memory_kb / 1024 AS requested_mb, g.granted_memory_kb / 1024 AS granted_mb, g.used_memory_kb / 1024 AS used_mb,
       g.wait_time_ms, g.dop, t.text AS sql_text
FROM sys.dm_exec_query_memory_grants AS g
JOIN sys.dm_exec_sessions AS s ON s.session_id = g.session_id
OUTER APPLY sys.dm_exec_sql_text(g.sql_handle) AS t
ORDER BY g.requested_memory_kb DESC;

-- TempDB: space use and top 5 sessions
SELECT N'TempDB space' AS [section],
       SUM(unallocated_extent_page_count) * 8 / 1024   AS free_mb,
       SUM(user_object_reserved_page_count) * 8 / 1024  AS user_objects_mb,
       SUM(internal_object_reserved_page_count) * 8 / 1024 AS internal_objects_mb,
       SUM(version_store_reserved_page_count) * 8 / 1024 AS version_store_mb
FROM tempdb.sys.dm_db_file_space_usage;

SELECT TOP (5) N'TempDB users' AS [section],
       u.session_id, s.login_name, s.host_name, s.program_name,
       (u.user_objects_alloc_page_count - u.user_objects_dealloc_page_count) * 8 / 1024 AS user_objects_mb,
       (u.internal_objects_alloc_page_count - u.internal_objects_dealloc_page_count) * 8 / 1024 AS internal_objects_mb
FROM sys.dm_db_session_space_usage AS u
JOIN sys.dm_exec_sessions AS s ON s.session_id = u.session_id AND s.is_user_process = 1
ORDER BY (u.user_objects_alloc_page_count - u.user_objects_dealloc_page_count)
       + (u.internal_objects_alloc_page_count - u.internal_objects_dealloc_page_count) DESC;

-- Connections per application / host / login (now)
SELECT N'Connections' AS [section], program_name, host_name, login_name,
       COUNT(*) AS sessions, SUM(CASE WHEN status = N'running' THEN 1 ELSE 0 END) AS running
FROM sys.dm_exec_sessions
WHERE is_user_process = 1
GROUP BY program_name, host_name, login_name
ORDER BY sessions DESC;

-- Connections per IP / port the clients connected to (listener IPs show here)
SELECT N'Connections per local IP' AS [section], local_net_address, local_tcp_port, COUNT(*) AS connections
FROM sys.dm_exec_connections
GROUP BY local_net_address, local_tcp_port
ORDER BY connections DESC;

-- Top 10 waits since SQL Server started (common idle waits left out)
SELECT TOP (10) N'Top waits (since startup)' AS [section],
       wait_type, wait_time_ms / 1000 AS wait_s, waiting_tasks_count,
       CAST(wait_time_ms * 1.0 / NULLIF(waiting_tasks_count, 0) AS decimal(18, 1)) AS avg_wait_ms,
       CAST(100.0 * wait_time_ms / SUM(wait_time_ms) OVER () AS decimal(5, 1)) AS pct
FROM sys.dm_os_wait_stats
WHERE wait_time_ms > 0
  AND wait_type NOT IN (N'BROKER_EVENTHANDLER', N'BROKER_RECEIVE_WAITFOR', N'BROKER_TASK_STOP', N'BROKER_TO_FLUSH', N'BROKER_TRANSMITTER',
        N'CHECKPOINT_QUEUE', N'CLR_AUTO_EVENT', N'CLR_MANUAL_EVENT', N'CLR_SEMAPHORE', N'DIRTY_PAGE_POLL', N'DISPATCHER_QUEUE_SEMAPHORE',
        N'FT_IFTS_SCHEDULER_IDLE_WAIT', N'FT_IFTSHC_MUTEX', N'HADR_CLUSAPI_CALL', N'HADR_FILESTREAM_IOMGR_IOCOMPLETION', N'HADR_LOGCAPTURE_WAIT',
        N'HADR_NOTIFICATION_DEQUEUE', N'HADR_TIMER_TASK', N'HADR_WORK_QUEUE', N'LAZYWRITER_SLEEP', N'LOGMGR_QUEUE', N'ONDEMAND_TASK_QUEUE',
        N'PARALLEL_REDO_DRAIN_WORKER', N'PARALLEL_REDO_LOG_CACHE', N'PARALLEL_REDO_TRAN_LIST', N'PARALLEL_REDO_WORKER_SYNC', N'PARALLEL_REDO_WORKER_WAIT_WORK',
        N'PREEMPTIVE_XE_GETTARGETSTATE', N'PWAIT_ALL_COMPONENTS_INITIALIZED', N'PWAIT_DIRECTLOGCONSUMER_GETNEXT', N'QDS_ASYNC_QUEUE',
        N'QDS_CLEANUP_STALE_QUERIES_TASK_MAIN_LOOP_SLEEP', N'QDS_PERSIST_TASK_MAIN_LOOP_SLEEP', N'QDS_SHUTDOWN_QUEUE', N'REDO_THREAD_PENDING_WORK',
        N'REQUEST_FOR_DEADLOCK_SEARCH', N'RESOURCE_QUEUE', N'SERVER_IDLE_CHECK', N'SLEEP_BPOOL_FLUSH', N'SLEEP_DBSTARTUP', N'SLEEP_DCOMSTARTUP',
        N'SLEEP_MASTERDBREADY', N'SLEEP_MASTERMDREADY', N'SLEEP_MASTERUPGRADED', N'SLEEP_MSDBSTARTUP', N'SLEEP_SYSTEMTASK', N'SLEEP_TASK',
        N'SLEEP_TEMPDBSTARTUP', N'SNI_HTTP_ACCEPT', N'SOS_WORK_DISPATCHER', N'SP_SERVER_DIAGNOSTICS_SLEEP', N'SQLTRACE_BUFFER_FLUSH',
        N'SQLTRACE_INCREMENTAL_FLUSH_SLEEP', N'WAIT_FOR_RESULTS', N'WAITFOR', N'WAITFOR_TASKSHUTDOWN', N'WAIT_XTP_HOST_WAIT',
        N'WAIT_XTP_OFFLINE_CKPT_NEW_LOG', N'WAIT_XTP_CKPT_CLOSE', N'XE_DISPATCHER_JOIN', N'XE_DISPATCHER_WAIT', N'XE_TIMER_EVENT', N'XE_LIVE_TARGET_TVF')
ORDER BY wait_time_ms DESC;

-- Data / log file latency since SQL Server started
SELECT N'File latency (since startup)' AS [section],
       DB_NAME(vfs.database_id) AS db, mf.type_desc AS file_type, mf.physical_name,
       vfs.num_of_reads, CAST(vfs.io_stall_read_ms * 1.0 / NULLIF(vfs.num_of_reads, 0) AS decimal(18, 1)) AS avg_read_ms,
       vfs.num_of_writes, CAST(vfs.io_stall_write_ms * 1.0 / NULLIF(vfs.num_of_writes, 0) AS decimal(18, 1)) AS avg_write_ms
FROM sys.dm_io_virtual_file_stats(NULL, NULL) AS vfs
JOIN sys.master_files AS mf ON mf.database_id = vfs.database_id AND mf.file_id = vfs.file_id
ORDER BY avg_read_ms DESC;

-- Top 5 queries in the plan cache: by CPU, by duration, by logical reads
SELECT TOP (5) N'Top 5 queries by CPU' AS [section],
       DB_NAME(t.dbid) AS db, qs.execution_count, qs.total_worker_time / 1000 AS total_cpu_ms, qs.total_elapsed_time / 1000 AS total_duration_ms,
       qs.total_logical_reads, qs.last_execution_time,
       SUBSTRING(t.text, qs.statement_start_offset / 2 + 1,
                 (CASE qs.statement_end_offset WHEN -1 THEN DATALENGTH(t.text) ELSE qs.statement_end_offset END - qs.statement_start_offset) / 2 + 1) AS statement
FROM sys.dm_exec_query_stats AS qs
CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) AS t
ORDER BY qs.total_worker_time DESC;

SELECT TOP (5) N'Top 5 queries by duration' AS [section],
       DB_NAME(t.dbid) AS db, qs.execution_count, qs.total_elapsed_time / 1000 AS total_duration_ms, qs.total_worker_time / 1000 AS total_cpu_ms,
       qs.total_logical_reads, qs.last_execution_time,
       SUBSTRING(t.text, qs.statement_start_offset / 2 + 1,
                 (CASE qs.statement_end_offset WHEN -1 THEN DATALENGTH(t.text) ELSE qs.statement_end_offset END - qs.statement_start_offset) / 2 + 1) AS statement
FROM sys.dm_exec_query_stats AS qs
CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) AS t
ORDER BY qs.total_elapsed_time DESC;

SELECT TOP (5) N'Top 5 queries by logical reads' AS [section],
       DB_NAME(t.dbid) AS db, qs.execution_count, qs.total_logical_reads, qs.total_elapsed_time / 1000 AS total_duration_ms, qs.total_worker_time / 1000 AS total_cpu_ms,
       qs.last_execution_time,
       SUBSTRING(t.text, qs.statement_start_offset / 2 + 1,
                 (CASE qs.statement_end_offset WHEN -1 THEN DATALENGTH(t.text) ELSE qs.statement_end_offset END - qs.statement_start_offset) / 2 + 1) AS statement
FROM sys.dm_exec_query_stats AS qs
CROSS APPLY sys.dm_exec_sql_text(qs.sql_handle) AS t
ORDER BY qs.total_logical_reads DESC;

-- Deadlocks recorded by the built-in system_health session (latest 10; time is UTC)
SELECT TOP (10) N'Deadlocks (system_health)' AS [section],
       x.value('(event/@timestamp)[1]', 'datetime2(0)') AS event_time_utc,
       x.value('count(event/data/value/deadlock/process-list/process)', 'int') AS processes
FROM (SELECT CAST(event_data AS xml) AS x
      FROM sys.fn_xe_file_target_read_file(N'system_health*.xel', NULL, NULL, NULL)
      WHERE object_name = N'xml_deadlock_report') AS d
ORDER BY event_time_utc DESC;

-- Throughput: counters sampled every @SampleSec seconds for @DurationMin minutes (the only part that waits)
IF @SampleSec < 1 SET @SampleSec = 1;
DECLARE @i int = 0,
        @n int = CASE WHEN @DurationMin * 60 / @SampleSec < 1 THEN 1 ELSE @DurationMin * 60 / @SampleSec END,
        @delay char(8) = CONVERT(char(8), DATEADD(SECOND, @SampleSec, CAST(0 AS datetime)), 108);

DROP TABLE IF EXISTS #pc;
CREATE TABLE #pc (sample_no int NOT NULL, sample_time datetime NOT NULL, counter_name nvarchar(128) NOT NULL, cntr_value bigint NOT NULL);

WHILE @i <= @n
BEGIN
    INSERT #pc (sample_no, sample_time, counter_name, cntr_value)
    SELECT @i, GETDATE(), RTRIM(counter_name), cntr_value
    FROM sys.dm_os_performance_counters
    WHERE (counter_name IN (N'Batch Requests/sec', N'SQL Compilations/sec', N'SQL Re-Compilations/sec') AND object_name LIKE N'%SQL Statistics%')
       OR (counter_name IN (N'Lock Waits/sec', N'Lock Timeouts (timeout > 0)/sec', N'Number of Deadlocks/sec') AND object_name LIKE N'%:Locks%' AND instance_name = N'_Total')
       OR (counter_name = N'Transactions/sec' AND object_name LIKE N'%:Databases%' AND instance_name = N'_Total');
    IF @i < @n WAITFOR DELAY @delay;
    SET @i += 1;
END;

-- per interval: rate per second between two samples
WITH r AS (
    SELECT b.sample_no, b.sample_time, b.counter_name,
           CAST((b.cntr_value - a.cntr_value) * 1000.0 / NULLIF(DATEDIFF(MILLISECOND, a.sample_time, b.sample_time), 0) AS decimal(18, 1)) AS per_sec
    FROM #pc AS b
    JOIN #pc AS a ON a.sample_no = b.sample_no - 1 AND a.counter_name = b.counter_name
)
SELECT N'Throughput per interval' AS [section], CONVERT(char(8), sample_time, 108) AS [time],
       MAX(CASE WHEN counter_name = N'Batch Requests/sec'              THEN per_sec END) AS [batch req/s],
       MAX(CASE WHEN counter_name = N'Transactions/sec'                THEN per_sec END) AS [trans/s],
       MAX(CASE WHEN counter_name = N'SQL Compilations/sec'            THEN per_sec END) AS [compiles/s],
       MAX(CASE WHEN counter_name = N'SQL Re-Compilations/sec'         THEN per_sec END) AS [recompiles/s],
       MAX(CASE WHEN counter_name = N'Lock Waits/sec'                  THEN per_sec END) AS [lock waits/s],
       MAX(CASE WHEN counter_name = N'Lock Timeouts (timeout > 0)/sec' THEN per_sec END) AS [lock timeouts/s],
       MAX(CASE WHEN counter_name = N'Number of Deadlocks/sec'         THEN per_sec END) AS [deadlocks/s]
FROM r
GROUP BY sample_no, sample_time
ORDER BY sample_no;

-- whole window: average / min / max per second
WITH r AS (
    SELECT b.counter_name,
           (b.cntr_value - a.cntr_value) * 1000.0 / NULLIF(DATEDIFF(MILLISECOND, a.sample_time, b.sample_time), 0) AS per_sec
    FROM #pc AS b
    JOIN #pc AS a ON a.sample_no = b.sample_no - 1 AND a.counter_name = b.counter_name
)
SELECT N'Throughput summary' AS [section], counter_name,
       CAST(AVG(per_sec) AS decimal(18, 1)) AS avg_per_sec,
       CAST(MIN(per_sec) AS decimal(18, 1)) AS min_per_sec,
       CAST(MAX(per_sec) AS decimal(18, 1)) AS max_per_sec,
       COUNT(*) AS intervals
FROM r
GROUP BY counter_name
ORDER BY counter_name;

DROP TABLE IF EXISTS #pc;
