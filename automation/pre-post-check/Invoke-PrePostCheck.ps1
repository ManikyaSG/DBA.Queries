<#
.SYNOPSIS
    PRE / POST change health check for every SQL Server instance on this VM.
    PRE  : collects a full health-check snapshot (HC_Snapshot.sql), stores it on the VM
           as JSON and emails a "PRE captured" report.
    POST : collects the same snapshot, compares it with the stored PRE and emails
           SUCCESS (no differences) or DIFFERENCES FOUND (with a before -> after table).

.DESCRIPTION
    RDP in with the generic admin account and double-click Run-PrePostCheck.bat:
      1. Choose PRE or POST and enter the change ticket.
      2. Enter YOUR Windows account (as for SSMS "Run as different user"); the script
         starts the Secondary Logon service if needed and relaunches itself as you in a
         hidden window; its progress is shown in this window, so there is one window.
         Fail-safe: any instance your account can't log in to (or has no VIEW SERVER
         STATE on) is retried as the logged-in RDP account, and if run-as can't start
         at all, your account is used from this window. Cancel = RDP account only.
      3. Every SQL instance on the VM (+ ExtraInstances in $Config) is checked.
      4. Every run removes files older than CleanupHours from Snapshots / Reports / Logs.
    Only 3 files are needed: Run-PrePostCheck.bat, Invoke-PrePostCheck.ps1, HC_Snapshot.sql.
    Snapshots : Snapshots\<ticket>\<instance>_PRE|POST_<yyyyMMdd_HHmmss>.json
    Reports   : Reports\<instance>_<PRE|POST>_<ticket>_<yyyyMMdd_HHmm>.html
    Email     : Database Mail on each instance (preferred profile, else default/only profile).

    What is compared (POST vs PRE):
      instance settings, services, sp_configure, global trace flags, databases (state,
      recovery model, compat, owner, options, AG role/sync), AG replicas
      (roles, primary, modes, health, listeners), AG databases per replica, cluster &
      quorum, disks, data/log files (paths, growth, max size), jobs (enabled, owner),
      logins, server role members, linked servers, endpoints, certificates, XE sessions,
      and NEW problems (issues present after but not before).
    Expected changes (listed, not failures): build / CU / KB / product level, SQL start time.
    Size drift is ignored unless big: file/DB size change > FileSizeDriftPct % and
    > FileSizeDriftMinMB MB, disk free space change > DiskFreeDriftPct % of the disk.

    Requirements: Windows PowerShell 5.1. No modules, sqlcmd or internet needed.
    Your SQL permissions: VIEW SERVER STATE, read msdb, DatabaseMailUserRole (or sysadmin).

.EXAMPLE
    .\Invoke-PrePostCheck.ps1                                    # interactive (what the .bat does)
.EXAMPLE
    .\Invoke-PrePostCheck.ps1 -Phase PRE  -Ticket CHG0012345
.EXAMPLE
    .\Invoke-PrePostCheck.ps1 -Phase POST -Ticket CHG0012345 -UseCurrentUser
#>
[CmdletBinding()]
param(
    [string]   $Phase = '',          # PRE, POST or HEALTH (prompted if empty)
    [string]   $Ticket,
    [switch]   $UseCurrentUser,
    [string[]] $Instances,
    [string]   $SqlFile,
    [string]   $SettingsFile,        # default: settings.psd1 next to this script (optional)
    [switch]   $Inner,
    [string]   $HandOff,              # internal: result file shared with the original (RDP) window
    [string]   $ConsoleFile,          # internal: the hidden run-as window writes its progress here; this window shows it
    [string]   $FailbackFile,         # internal: AG failback results of the original (RDP) window, read by the hidden window
    [ValidateSet('Ask', 'Yes', 'No')]
    [string]   $BaselineFallback = 'Ask'   # POST without a PRE for the ticket: use the instance's latest PRE? (asked before the run)
)

$ToolVersion = '1.3.0'               # shown in the report / email footer; keep the same as --@version in HC_Snapshot.sql

# =============================================================================
#  DEFAULT SETTINGS
#  Don't change them here: put your values in settings.psd1 next to this script
#  (copy settings.example.psd1). settings.psd1 is kept when you copy in a newer
#  version of this script, so your recipients, mail profile etc. are never lost.
# =============================================================================
$Config = @{
    Recipients            = 'dba-team@yourcompany.com'   # ; separated
    CopyRecipients        = ''
    FromAddress           = 'noreply@company.com'        # always the sender of the email (the profile's own address is never used)
    ReplyTo               = ''                           # optional reply-to address
    MailProfile           = 'DBA_Mail'                   # preferred; else default / only profile on the instance
    AutoSetupDbMail       = $true    # XPs off -> enable them; no mail profile -> run DbMailSetupFile; then re-check
    DbMailSetupFile       = Join-Path $PSScriptRoot 'db_mail_setup.sql'   # your Database Mail setup script (GO-separated batches)
    ReportTitle           = 'SQL Server Change Check'
    HealthReportTitle     = 'SQL Server Health Check'      # used for -Phase HEALTH
    IncludeLocalInstances = $true
    ExtraInstances        = @()      # other instances to add, e.g. @('SQLVM2', 'SQLVM3\INST2', 'SQLVM4,14330')
    SnapshotRoot          = Join-Path $PSScriptRoot 'Snapshots'
    ReportsFolder         = Join-Path $PSScriptRoot 'Reports'
    LogsFolder            = Join-Path $PSScriptRoot 'Logs'
    FileSizeDriftPct      = 10       # flag file / DB size change above this % ...
    FileSizeDriftMinMB    = 512      # ... and above this many MB
    DiskFreeDriftPct      = 5        # flag disk free-space change above this % of the disk size
    ConnectTimeoutSec     = 15
    QueryTimeoutSec       = 900
    Encrypt               = $false
    MailCheckDelaySec     = 20
    AttachReport          = $true    # attach the combined HTML report to the email (falls back to the email body)
    CleanupHours          = 48       # every run deletes Reports / Logs / finished Snapshots older than this (0 = off)
    KeepPreWithoutPostDays = 7       # a PRE still waiting for its POST is kept this long
    FailbackAGs           = $true    # POST: before the snapshot, fail each AG back to the primary recorded in this ticket's PRE
    FailbackDryRun        = $false   # $true = only show which AGs would be failed back, change nothing
    FailbackSyncWaitMin   = 10       # wait up to this long for the PRE primary to be SYNCHRONIZED before failing over
    FailbackResyncWaitMin = 10       # after the failover, wait up to this long for the AG to resynchronize
    SharedAdminAccounts   = @('admin.partner.db', 'partner.admin.db')   # generic (shared RDP) accounts: they fail back only AGs whose PRE they captured
    RestoreAgModes        = $true    # POST: set each replica's commit mode and failover mode back to the PRE values (FailbackDryRun applies too)
    StartServices         = $true    # POST: start SQL / Agent / SSIS / SSRS / SSAS services of this VM that were running at PRE and are stopped
    StartServicesDryRun   = $false   # only show which services would be started
    StartServicesWaitSec  = 120      # wait up to this long for each service to reach Running
}

$ErrorActionPreference = 'Stop'

# ---- settings.psd1: overrides the defaults above --------------------------------
# Only the settings in the file are changed. Unknown names are reported (typo?) and ignored.
# Relative paths (settings ending in Folder / File / Root) are relative to the settings file.
if (-not $SettingsFile) { $SettingsFile = Join-Path $PSScriptRoot 'settings.psd1' }
$script:SettingsUsed = $null
if (Test-Path -LiteralPath $SettingsFile) {
    try {
        $userSettings = Import-PowerShellDataFile -LiteralPath $SettingsFile
        $settingsDir = Split-Path -Parent (Resolve-Path -LiteralPath $SettingsFile).Path
        foreach ($k in @($userSettings.Keys)) {
            if (-not $Config.ContainsKey($k)) { Write-Host "Settings: '$k' in $SettingsFile is not a known setting - ignored (typo?)." -ForegroundColor Yellow; continue }
            $v = $userSettings[$k]
            if ($v -is [string] -and $v -and $k -match '(Folder|File|Root)$' -and -not [System.IO.Path]::IsPathRooted($v)) { $v = Join-Path $settingsDir $v }
            if ($v -is [object[]]) { $v = @($v) }
            $Config[$k] = $v
        }
        $script:SettingsUsed = (Resolve-Path -LiteralPath $SettingsFile).Path
    }
    catch {
        Write-Host "ERROR: $SettingsFile could not be read: $($_.Exception.Message)" -ForegroundColor Red
        Write-Host 'Fix the file (compare it with settings.example.psd1) and run again.' -ForegroundColor Red
        if (-not $Inner) { Read-Host 'Press Enter to close' }
        exit 1
    }
}

$Phase = ([string]$Phase).Trim().ToUpperInvariant()
if ($Phase -eq 'HC') { $Phase = 'HEALTH' }
if ($Phase -eq 'CLEANUP') {
    Write-Host 'CLEANUP is no longer a separate option: every PRE / POST / HEALTH run removes old Snapshots / Reports / Logs (CleanupHours).' -ForegroundColor Yellow
    exit 1
}
if ($Inner -and $Phase -notin @('PRE', 'POST', 'HEALTH')) { throw "Invalid -Phase '$Phase' (use PRE, POST or HEALTH)." }
if ($Instances) { $Instances = @($Instances -split ',' | ForEach-Object { $_.Trim(" '`"") } | Where-Object { $_ }) }

# What to compare per section: Key = identifies a row, Compare = must be equal,
# Expected = may change (listed as expected), Drift = numeric tolerance rule.
$Spec = [ordered]@{
    instance       = @{ Title = 'Instance';            Key = @('property_code'); Compare = @('value'); ExpectedKeys = @('build', 'sp_level', 'cu', 'kb', 'start_time', 'os_boot_time'); IgnoreKeys = @('sql_uptime', 'os_uptime') }
    services       = @{ Title = 'SQL Server services'; Key = @('servicename');   Compare = @('status', 'startup_type', 'service_account', 'ifi'); Expected = @('last_startup') }
    config         = @{ Title = 'sp_configure';        Key = @('name');          Compare = @('value_in_use') }
    traceflags     = @{ Title = 'Global trace flags';  Key = @('trace_flag');    Compare = @() }
    databases      = @{ Title = 'Databases';           Key = @('name');
                        Compare = @('state', 'user_access', 'recovery_model', 'compat_level', 'owner_name', 'is_read_only', 'page_verify', 'rcsi',
                                    'snapshot_isolation', 'is_encrypted', 'broker', 'trustworthy', 'query_store', 'ag_name', 'ag_role', 'ag_sync_state')
                        Drift = @{ size_mb = 'pct' } }
    ag_replicas    = @{ Title = 'Always On replicas';  Key = @('ag_name', 'replica_node');
                        Compare = @('primary_replica', 'role', 'availability_mode', 'failover_mode', 'connected_state', 'sync_health', 'readable',
                                    'endpoint_url', 'backup_priority', 'listeners') }
    ag_listeners   = @{ Title = 'Always On listeners'; Key = @('ag_name', 'listener', 'ip_address'); Compare = @('port', 'subnet_mask', 'ip_type', 'network_subnet', 'ip_state', 'is_conformant') }
    ag_databases   = @{ Title = 'Always On databases'; Key = @('ag_name', 'database_name', 'replica_node'); Compare = @('role', 'sync_state', 'sync_health', 'is_suspended') }
    cluster        = @{ Title = 'Cluster & quorum';    Key = @('member_name');   Compare = @('quorum_type', 'quorum_state', 'member_type', 'member_state', 'votes') }
    disks          = @{ Title = 'Disks';               Key = @('volume');        Compare = @('total_gb'); Drift = @{ free_gb = 'disk' } }
    files          = @{ Title = 'Data & log files';    Key = @('database_name', 'logical_name'); Compare = @('type', 'physical_name', 'state', 'growth', 'max_size'); Drift = @{ size_mb = 'pct' } }
    jobs           = @{ Title = 'Agent jobs';          Key = @('name');          Compare = @('enabled', 'owner', 'category') }
    logins         = @{ Title = 'Logins';              Key = @('name');          Compare = @('type', 'is_disabled', 'default_database') }
    server_roles   = @{ Title = 'Server role members'; Key = @('role', 'member'); Compare = @() }
    linked_servers = @{ Title = 'Linked servers';      Key = @('name');          Compare = @('product', 'provider', 'data_source') }
    endpoints      = @{ Title = 'Endpoints';           Key = @('name');          Compare = @('type', 'state', 'port') }
    certificates   = @{ Title = 'Certificates';        Key = @('name');          Compare = @('thumbprint', 'expiry') }
    xe_sessions    = @{ Title = 'XE sessions';         Key = @('name');          Compare = @('running') }
    bi_services    = @{ Title = 'SSIS / SSRS / SSAS services'; Key = @('name'); Compare = @('state', 'start_mode', 'account') }
    ssis_catalog   = @{ Title = 'SSIS catalog settings'; Key = @('property_name'); Compare = @('property_value'); ExpectedKeys = @('SCHEMA_BUILD', 'SCHEMA_VERSION') }
    ssis_projects  = @{ Title = 'SSIS projects';       Key = @('folder', 'project'); Compare = @('packages', 'object_version_lsn', 'deployed_by') }
    ssis_environments = @{ Title = 'SSIS environments'; Key = @('folder', 'environment'); Compare = @('variables') }
    ssrs_summary   = @{ Title = 'SSRS content';        Key = @('rs_database');   Compare = @('folders', 'reports', 'datasources', 'datasets', 'other_items', 'subscriptions', 'schedules') }
    ssrs_subscriptions = @{ Title = 'SSRS subscriptions'; Key = @('rs_database', 'subscription_id'); Compare = @('report_path', 'owner', 'inactive_flags', 'is_failing') }
    ssas_server    = @{ Title = 'SSAS instances';      Key = @('ssas_instance'); Compare = @('service_state', 'connected'); Expected = @('version') }
    ssas_databases = @{ Title = 'SSAS databases';      Key = @('ssas_instance', 'database'); Compare = @('compatibility_level', 'type'); Expected = @('date_modified') }
}
# Order + titles for the full report in the email
$ReportSections = [ordered]@{
    issues = 'Needs attention'; instance = 'Instance'; services = 'SQL Server services'; vitals = 'Vitals'; databases = 'Databases & backups'
    ag_replicas = 'Always On - availability groups (primary / secondary)'; ag_listeners = 'Always On - listeners (IP / DHCP)'; ag_databases = 'Always On - databases per replica'; cluster = 'Cluster & quorum'; disks = 'Disk space'
    files = 'Data & log files'; job_failures = 'Failed job steps (24 h)'; errorlog = 'Severe error log entries (24 h)'
    traceflags = 'Global trace flags'; config = 'sp_configure'
    linked_servers = 'Linked servers'; endpoints = 'Endpoints'; certificates = 'Certificates'; xe_sessions = 'XE sessions'
    bi_services = 'SSIS / SSRS / SSAS services (this VM)'; ssis_catalog = 'SSIS catalog settings'; ssis_projects = 'SSIS projects'
    ssis_environments = 'SSIS environments'; ssis_failures = 'SSIS failed executions (24 h)'; ssrs_summary = 'SSRS content (report server databases)'
    ssrs_subscriptions = 'SSRS subscriptions'; ssas_server = 'SSAS instances (this VM)'; ssas_databases = 'SSAS databases'
}

# =============================================================================
#  HELPERS
# =============================================================================
Add-Type -AssemblyName System.Web.Extensions
$Json = New-Object System.Web.Script.Serialization.JavaScriptSerializer
$Json.MaxJsonLength = [int]::MaxValue

function ConvertTo-PlainObject($InputObject) {
    # JavaScriptSerializer can't handle PowerShell-wrapped values (e.g. strings from Get-Date / function
    # output arrive as PSObject and cause "circular reference ... PSParameterizedProperty").
    # Recursively unwrap everything to plain .NET strings / numbers / dictionaries / arrays.
    if ($null -eq $InputObject) { return $null }
    $base = $InputObject.PSObject.BaseObject
    if ($base -is [string] -or $base -is [System.ValueType]) { return $base }
    if ($base -is [System.Collections.IDictionary]) {
        $d = New-Object 'System.Collections.Generic.Dictionary[string,object]'
        foreach ($k in @($base.Keys)) { $d[[string]$k] = ConvertTo-PlainObject $base[$k] }
        return ,$d
    }
    if ($base -is [System.Collections.IEnumerable]) {
        $l = New-Object 'System.Collections.Generic.List[object]'
        foreach ($item in $base) { $l.Add((ConvertTo-PlainObject $item)) }
        return ,($l.ToArray())
    }
    return [string]$base
}

$script:ConsoleFile = $ConsoleFile
$script:Utf8NoBom = New-Object System.Text.UTF8Encoding $false
function Write-Step([string]$Text, [string]$Color = 'Cyan') {
    Write-Host $Text -ForegroundColor $Color
    # Hidden run-as window: also write the line to the console file; the visible window shows it.
    if ($script:ConsoleFile) {
        $lines = @(([string]$Text) -split "`r?`n" | ForEach-Object { "$Color`t$_" })
        try { [System.IO.File]::AppendAllText($script:ConsoleFile, (($lines -join "`n") + "`n"), $script:Utf8NoBom) } catch { }
    }
}

function Show-ConsoleFile([string]$Path, [ref]$Position, [switch]$Final) {
    # Prints the complete lines added to the console file since $Position (with their colour). -Final also prints a last unfinished line.
    if (-not (Test-Path -LiteralPath $Path)) { return }
    try {
        $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, ([System.IO.FileShare]::ReadWrite -bor [System.IO.FileShare]::Delete))
        try {
            if ($fs.Length -le $Position.Value) { return }
            $fs.Position = $Position.Value
            $buf = New-Object byte[] ([int]($fs.Length - $Position.Value))
            $n = $fs.Read($buf, 0, $buf.Length)
        }
        finally { $fs.Dispose() }
    }
    catch { return }
    $end = if ($Final) { $n } else { [Array]::LastIndexOf($buf, [byte]10, $n - 1) + 1 }   # up to the last complete line
    if ($end -le 0) { return }
    $Position.Value += $end
    foreach ($line in ($script:Utf8NoBom.GetString($buf, 0, $end) -split "`n")) {
        if ($line -eq '') { continue }
        $color, $text = $line -split "`t", 2
        if ($null -eq $text) { $text = $color; $color = 'Gray' }
        try { Write-Host $text -ForegroundColor $color } catch { Write-Host $text }
    }
}

function Start-SecondaryLogonService {
    # "Run as different user" / Start-Process -Credential need the Secondary Logon service (seclogon).
    # Starts it if stopped; if it is Disabled, sets it to Manual first. Needs local admin - if this
    # window is not elevated, a UAC prompt starts it. Returns $true when the service is running.
    $svc = Get-Service -Name seclogon -ErrorAction SilentlyContinue
    if (-not $svc) { Write-Step 'WARNING: Secondary Logon service (seclogon) not found on this VM.' 'Yellow'; return $false }
    if ($svc.Status -eq 'Running') { Write-Step 'Secondary Logon service: running'; return $true }

    $startType = (Get-CimInstance -ClassName Win32_Service -Filter "Name='seclogon'" -ErrorAction SilentlyContinue).StartMode
    Write-Step "Secondary Logon service is $($svc.Status) (startup: $startType) - starting it..." 'Yellow'
    try {
        if ($startType -eq 'Disabled') { Set-Service -Name seclogon -StartupType Manual -ErrorAction Stop }
        Start-Service -Name seclogon -ErrorAction Stop
    }
    catch {
        Write-Step 'Not running elevated - approve the UAC prompt to start the Secondary Logon service.' 'Yellow'
        $cmd = "if ((Get-CimInstance Win32_Service -Filter `"Name='seclogon'`").StartMode -eq 'Disabled') { Set-Service seclogon -StartupType Manual }; Start-Service seclogon"
        try { Start-Process -FilePath "$PSHOME\powershell.exe" -Verb RunAs -Wait -WindowStyle Hidden -ArgumentList @('-NoProfile', '-Command', $cmd) }
        catch { Write-Step "Could not elevate: $($_.Exception.Message)" 'Red' }
    }
    $svc = Get-Service -Name seclogon
    for ($i = 0; $i -lt 10 -and $svc.Status -ne 'Running'; $i++) { Start-Sleep -Seconds 1; $svc.Refresh() }
    if ($svc.Status -eq 'Running') {
        Write-Step 'Secondary Logon service: started' 'Green'
        if ($startType -eq 'Disabled') { Write-Step 'NOTE: its startup type was Disabled and is now Manual (needed for Run as different user).' 'Yellow' }
        return $true
    }
    Write-Step 'WARNING: Secondary Logon service could not be started - running as a different user will fail.' 'Red'
    return $false
}

function Get-SafeFileName([string]$Value) { return ($Value -replace '[\\/:*?"<>|\s,]', '_') }
function Enc([string]$Value) { return [System.Net.WebUtility]::HtmlEncode($Value) }

function Get-Val($Row, [string]$Col) {
    if ($null -eq $Row) { return '' }
    if ($Row -is [System.Collections.IDictionary]) {
        if ($Row.ContainsKey($Col) -and $null -ne $Row[$Col]) { return ([string]$Row[$Col]).Trim() }
        return ''
    }
    $p = $Row.PSObject.Properties[$Col]
    if ($p -and $null -ne $p.Value) { return ([string]$p.Value).Trim() }
    return ''
}

function Find-PreSnapshot([string]$Instance) {
    # PRE snapshot for this ticket (SameTicket = $true), else the instance's latest PRE of any ticket, else $null.
    $safe = Get-SafeFileName $Instance
    $f = Get-ChildItem -Path (Join-Path $Config.SnapshotRoot $Ticket) -Filter ("{0}_PRE_*.json" -f $safe) -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
    if ($f) { return [pscustomobject]@{ File = $f; SameTicket = $true } }
    $c = Get-ChildItem -Path $Config.SnapshotRoot -Recurse -Filter ("{0}_PRE_*.json" -f $safe) -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($c) { return [pscustomobject]@{ File = $c; SameTicket = $false } }
    return $null
}

function Get-SnapshotMeta($File) {
    try { $m = $Json.DeserializeObject([System.IO.File]::ReadAllText($File.FullName))['meta']; if ($m) { return $m } } catch { }
    return @{ ticket = '?'; taken_at = '?'; taken_by = '?' }
}

# ---- AG failback (POST) ----
# Before the POST snapshot, every AG whose primary is not the replica recorded as primary in THIS ticket's
# PRE is failed back to it: a planned failover without data loss only (target synchronous-commit and
# SYNCHRONIZED; never forced), run on the PRE primary. Accounts:
#   - a generic admin account (SharedAdminAccounts, e.g. the RDP account) fails back ONLY the AGs whose PRE
#     that same account captured; it does this in the visible window BEFORE the hidden window starts, so
#     every failover happens before any POST snapshot
#   - an individual account (yours, via Secondary Logon or keyed in for the fail-safe) fails back every AG
#     of this ticket's PRE, whoever captured it
# An AG already on its PRE primary is left alone, so POST can run on every VM of the cluster.
function Get-SqlRow($Connection, [string]$Query, [hashtable]$Params = @{}) {
    $cmd = $Connection.CreateCommand(); $cmd.CommandText = $Query; $cmd.CommandTimeout = 60
    foreach ($k in $Params.Keys) { [void]$cmd.Parameters.AddWithValue($k, $Params[$k]) }
    $r = $cmd.ExecuteReader()
    try {
        if (-not $r.Read()) { return $null }
        $h = @{}; for ($i = 0; $i -lt $r.FieldCount; $i++) { $h[$r.GetName($i)] = if ($r.IsDBNull($i)) { '' } else { $r.GetValue($i) } }
        return $h
    }
    finally { $r.Close() }
}

function Get-PreAgPrimaries($Targets) {
    # AG name -> primary replica recorded in this ticket's PRE (a PRE taken under another ticket is not used)
    $map = [ordered]@{}
    foreach ($t in @($Targets)) {
        $p = Find-PreSnapshot $t.Instance
        if (-not $p -or -not $p.SameTicket) { continue }
        try { $snap = $Json.DeserializeObject([System.IO.File]::ReadAllText($p.File.FullName)) } catch { continue }
        foreach ($r in @(Get-Rows $snap 'ag_replicas')) {
            $ag = Get-Val $r 'ag_name'; $prim = Get-Val $r 'primary_replica'
            if ($ag -and $prim -and -not $map.Contains($ag)) {
                $by = (([string]$snap['meta']['taken_by']) -split ' \(')[0].Trim()     # 'DOMAIN\user (fallback: ...)' -> 'DOMAIN\user'
                $reps = @(Get-Rows $snap 'ag_replicas' | Where-Object { (Get-Val $_ 'ag_name') -eq $ag } | ForEach-Object {
                    [pscustomobject]@{ Node = Get-Val $_ 'replica_node'; Mode = Get-Val $_ 'availability_mode'; Failover = Get-Val $_ 'failover_mode' } })
                $map[$ag] = [pscustomobject]@{ AG = $ag; PrePrimary = $prim; PreFrom = $t.Instance; TakenBy = $by; Replicas = $reps }
            }
        }
    }
    return $map
}

function Get-AgFailbackState($Connection, [string]$Ag) {
    # The AG as seen from this replica: current primary, this replica's role / commit mode, its databases' sync state
    $ct = Invoke-Scalar $Connection "SELECT COL_LENGTH('sys.availability_groups', 'cluster_type_desc');"
    $ctCol = if ($null -ne $ct -and $ct -isnot [DBNull]) { 'ag.cluster_type_desc' } else { "N'WSFC'" }
    $q = @"
SELECT TOP (1) ISNULL(ags.primary_replica, N'') AS primary_replica, CAST(ag.is_distributed AS int) AS is_distributed,
       $ctCol AS cluster_type, ISNULL(lrs.role_desc, N'') AS local_role, ISNULL(lar.availability_mode_desc, N'') AS local_mode,
       (SELECT COUNT(*) FROM sys.dm_hadr_database_replica_states AS d WHERE d.group_id = ag.group_id AND d.is_local = 1) AS local_dbs,
       (SELECT COUNT(*) FROM sys.dm_hadr_database_replica_states AS d WHERE d.group_id = ag.group_id AND d.is_local = 1
          AND d.synchronization_state_desc = 'SYNCHRONIZED' AND d.is_suspended = 0) AS local_synced
FROM sys.availability_groups AS ag
LEFT JOIN sys.dm_hadr_availability_group_states AS ags ON ags.group_id = ag.group_id
LEFT JOIN sys.dm_hadr_availability_replica_states AS lrs ON lrs.group_id = ag.group_id AND lrs.is_local = 1
LEFT JOIN sys.availability_replicas AS lar ON lar.replica_id = lrs.replica_id
WHERE ag.name = @ag;
"@
    return (Get-SqlRow $Connection $q @{ '@ag' = $Ag })
}

function Invoke-OneAgFailback($Ag, [string]$RunAs, [switch]$Impersonate) {
    $res = [ordered]@{ AG = $Ag.AG; 'PRE primary' = $Ag.PrePrimary; 'PRE taken by' = $Ag.TakenBy; 'Run as' = $RunAs
                       'Primary before' = ''; Result = ''; Detail = ''; status = 'OK' }
    $done = {
        param($Result, $Detail, $Status)
        $res.Result = $Result; $res.Detail = $Detail; $res.status = $Status
        $color = switch ($Status) { 'CRITICAL' { 'Red' } 'WARNING' { 'Yellow' } default { 'Green' } }
        Write-Step ("  {0}: {1}{2}" -f $Ag.AG, $Result, $(if ($Detail) { " - $Detail" })) $color
        return [pscustomobject]$res
    }
    $target = $Ag.PrePrimary
    $conn = New-SqlConnection $target; $ctx = $null
    try { if ($Impersonate) { $ctx = $script:ImpIdentity.Impersonate() }; $conn.Open() }      # the login is fixed when the connection opens
    catch { $conn.Dispose(); return (& $done 'SKIPPED' "cannot connect to $target as $($RunAs): $($_.Exception.Message)" 'WARNING') }
    finally { if ($ctx) { $ctx.Undo() } }
    try {
        $st = Get-AgFailbackState $conn $Ag.AG
        if (-not $st) { return (& $done 'SKIPPED' "AG not found on $target" 'WARNING') }
        $before = [string]$st.primary_replica; $res.'Primary before' = $before
        if ([int]$st.is_distributed -eq 1) { return (& $done 'SKIPPED' 'distributed AG - not handled' 'INFO') }
        if ([string]$st.cluster_type -in @('NONE', 'EXTERNAL')) { return (& $done 'SKIPPED' "cluster type $($st.cluster_type) (read-scale / external) - not handled" 'INFO') }
        if ($st.local_role -eq 'PRIMARY' -or $before -eq $target) { return (& $done 'ALREADY ON PRE PRIMARY' '' 'OK') }
        if ($st.local_role -ne 'SECONDARY') { return (& $done 'SKIPPED' "$target is not a connected secondary (role '$($st.local_role)')" 'WARNING') }
        if ($st.local_mode -ne 'SYNCHRONOUS_COMMIT') { return (& $done 'SKIPPED' "$target is $($st.local_mode) - only a failover without data loss is done here; fail back by hand" 'WARNING') }

        # wait until the PRE primary is SYNCHRONIZED (no data loss)
        $deadline = (Get-Date).AddMinutes([double]$Config.FailbackSyncWaitMin); $shown = ''; $shownAt = [datetime]::MinValue
        while ([int]$st.local_synced -lt [int]$st.local_dbs -and -not $Config.FailbackDryRun -and (Get-Date) -lt $deadline) {
            $now = "$($st.local_synced) of $($st.local_dbs)"
            if ($now -ne $shown -or ((Get-Date) - $shownAt).TotalSeconds -ge 60) {
                Write-Step ("  {0}: waiting for {1} to be SYNCHRONIZED ({2} databases)..." -f $Ag.AG, $target, $now) 'DarkGray'
                $shown = $now; $shownAt = Get-Date
            }
            Start-Sleep -Seconds 15
            $st = Get-AgFailbackState $conn $Ag.AG
        }
        $synced = [int]$st.local_synced -ge [int]$st.local_dbs
        if ($Config.FailbackDryRun) {
            $note = if ($synced) { '' } else { " (now $($st.local_synced) of $($st.local_dbs) databases SYNCHRONIZED - it would wait up to $($Config.FailbackSyncWaitMin) min)" }
            return (& $done 'DRY RUN' "would fail over $before -> $target$note" 'INFO')
        }
        if (-not $synced) { return (& $done 'SKIPPED' "$target not SYNCHRONIZED after $($Config.FailbackSyncWaitMin) min ($($st.local_synced) of $($st.local_dbs) databases) - not failed over" 'WARNING') }

        # planned failover, run on the target replica
        Write-Step ("  {0}: failing over {1} -> {2} ..." -f $Ag.AG, $before, $target) 'Yellow'
        try {
            $cmd = $conn.CreateCommand(); $cmd.CommandTimeout = 600
            $cmd.CommandText = 'ALTER AVAILABILITY GROUP [' + ($Ag.AG -replace '\]', ']]') + '] FAILOVER;'
            [void]$cmd.ExecuteNonQuery()
        }
        catch {
            $err = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
            $st = Get-AgFailbackState $conn $Ag.AG
            if ($st -and $st.local_role -eq 'PRIMARY') { return (& $done 'ALREADY ON PRE PRIMARY' 'failed back at the same time by another run' 'OK') }
            return (& $done 'FAILED' "failover $before -> $target failed: $err" 'CRITICAL')
        }
        $until = (Get-Date).AddSeconds(60)
        do { $st = Get-AgFailbackState $conn $Ag.AG; if ($st.local_role -eq 'PRIMARY') { break }; Start-Sleep -Seconds 3 } while ((Get-Date) -lt $until)
        if ($st.local_role -ne 'PRIMARY') { return (& $done 'FAILED' "failover command finished but $target is $($st.local_role), not PRIMARY" 'CRITICAL') }

        # wait for every database copy to resynchronize (synchronous replicas SYNCHRONIZED, asynchronous SYNCHRONIZING)
        $q = @"
SELECT COUNT(*) FROM sys.dm_hadr_database_replica_states AS d
JOIN sys.availability_replicas AS ar ON ar.replica_id = d.replica_id
JOIN sys.availability_groups AS ag ON ag.group_id = d.group_id
WHERE ag.name = @ag AND (d.is_suspended = 1 OR NOT (
      (ar.availability_mode_desc = 'SYNCHRONOUS_COMMIT' AND d.synchronization_state_desc = 'SYNCHRONIZED')
   OR (ar.availability_mode_desc <> 'SYNCHRONOUS_COMMIT' AND d.synchronization_state_desc IN ('SYNCHRONIZING', 'SYNCHRONIZED'))));
"@
        $t0 = Get-Date; $deadline = $t0.AddMinutes([double]$Config.FailbackResyncWaitMin); $bad = -1; $shown = -1; $shownAt = [datetime]::MinValue
        while ($true) {
            $bad = [int](Invoke-Scalar $conn $q @{ '@ag' = $Ag.AG })
            if ($bad -eq 0 -or (Get-Date) -ge $deadline) { break }
            if ($bad -ne $shown -or ((Get-Date) - $shownAt).TotalSeconds -ge 60) {
                Write-Step ("  {0}: waiting for the AG to resynchronize ({1} database copies not yet)..." -f $Ag.AG, $bad) 'DarkGray'
                $shown = $bad; $shownAt = Get-Date
            }
            Start-Sleep -Seconds 10
        }
        $secs = [int]((Get-Date) - $t0).TotalSeconds
        if ($bad -eq 0) { return (& $done 'FAILED BACK' "$before -> $target, resynchronized after $secs s" 'OK') }
        return (& $done 'FAILED BACK' "$before -> $target, but $bad database copies are not synchronized after $($Config.FailbackResyncWaitMin) min" 'WARNING')
    }
    catch { return (& $done 'FAILED' $_.Exception.Message 'CRITICAL') }
    finally { $conn.Dispose() }
}

function Test-SharedAdmin([string]$Account) {
    # generic admin account? (DOMAIN\name or name@domain; only the name is compared)
    $n = ($Account -split '\\')[-1] -replace '@.*$', ''
    return [bool](@($Config.SharedAdminAccounts) | Where-Object { $_ -and $_ -eq $n })
}

function Invoke-AgFailback($Targets, [string[]]$OnlyAGs = $null, [switch]$Impersonate) {
    # -OnlyAGs: only these AGs. -Impersonate: as the keyed-in account (fail-safe in the visible window).
    # Rule: a generic admin account (SharedAdminAccounts) only fails back AGs whose PRE it captured;
    #       an individual account fails back every AG of this ticket's PRE.
    $runAs = if ($Impersonate) { $script:ImpUser } else { "$($env:USERDOMAIN)\$($env:USERNAME)" }
    $shared = Test-SharedAdmin $runAs
    $pre = Get-PreAgPrimaries $Targets
    $list = @($pre.Values | Where-Object { $null -eq $OnlyAGs -or $OnlyAGs -contains $_.AG })
    if ($list.Count -eq 0) { return @() }
    Write-Step ("`n=== AG failback / replica modes as recorded in PRE ({0} AG(s), as {1}{2}){3} ===" -f $list.Count, $runAs, $(if ($shared) { ' - generic admin: only AGs whose PRE it captured' }), $(if ($Config.FailbackDryRun) { ' - DRY RUN, nothing is changed' })) 'Green'
    $out = @()
    foreach ($ag in $list) {
        if ($shared -and $ag.TakenBy -ne $runAs) {
            $why = "PRE was captured by $(if ($ag.TakenBy) { $ag.TakenBy } else { 'an unknown account' }); the generic admin account $runAs only fails back AGs whose PRE it captured - run POST with your own account (Secondary Logon) or fail back by hand"
            Write-Step "  $($ag.AG): SKIPPED - $why" 'Yellow'
            $out += [pscustomobject]@{ AG = $ag.AG; 'PRE primary' = $ag.PrePrimary; 'PRE taken by' = $ag.TakenBy; 'Run as' = $runAs; 'Primary before' = ''; Result = 'SKIPPED'; Detail = $why; status = 'WARNING' }
            continue
        }
        if ($Config.FailbackAGs) { $out += Invoke-OneAgFailback $ag $runAs -Impersonate:$Impersonate }
        if ($Config.RestoreAgModes) {
            try { $out += @(Invoke-AgModeRestore $ag $runAs -Impersonate:$Impersonate) }
            catch { $out += [pscustomobject][ordered]@{ Action = 'Mode'; AG = $ag.AG; Replica = '(all)'; 'PRE setting' = ''; Before = ''; Result = 'FAILED'; 'Run as' = $runAs; 'PRE taken by' = $ag.TakenBy; Detail = $_.Exception.Message; status = 'CRITICAL' } }
        }
    }
    return $out
}

function Test-FailbackRetryable($Row) {
    # Another account may succeed: no connection / login, AG not visible, the failover command failed, or the
    # generic admin account was not allowed. Safety skips (async, not synchronized, distributed, read-scale)
    # would be the same for any account.
    return ($Row.Result -eq 'FAILED' -or ($Row.Result -eq 'SKIPPED' -and ([string]$Row.Detail -like 'cannot connect*' -or [string]$Row.Detail -like 'AG not found*' -or [string]$Row.Detail -like '*only fails back AGs whose PRE it captured*')))
}

function Get-FailbackKey($Row) {
    if ([string]$Row.Action -eq 'Mode') { return "$($Row.AG)|mode|$($Row.Replica)" }
    return [string]$Row.AG
}

function Merge-FailbackResults($Prior, $New) {
    # one row per AG (failback) and per AG + replica (mode restore); a newer attempt replaces an older one.
    # A retryable mode row of an AG that was handled again is dropped: the new attempt found nothing left to change.
    $m = [ordered]@{}; $again = @{}
    foreach ($r in @($New)) { if ($r) { $again[[string]$r.AG] = $true } }
    foreach ($r in @($Prior)) {
        if (-not $r -or $r.AG -eq '(all)') { continue }
        if ([string]$r.Action -eq 'Mode' -and $again.ContainsKey([string]$r.AG) -and (Test-FailbackRetryable $r)) { continue }
        $m[(Get-FailbackKey $r)] = $r
    }
    foreach ($r in @($New)) { if ($r -and $r.AG -ne '(all)') { $m[(Get-FailbackKey $r)] = $r } }
    foreach ($r in @($New)) { if ($r -and $r.AG -eq '(all)') { $m['(all)'] = $r } }
    return @($m.Values)
}

function Get-FailbackTodo($Targets, $Prior) {
    # AGs of this ticket's PRE that were not tried yet, or that another account might still handle
    $prev = @{}; $modeRetry = @{}
    foreach ($r in @($Prior)) {
        if (-not $r -or $r.AG -eq '(all)') { continue }
        if ([string]$r.Action -eq 'Mode') { if (Test-FailbackRetryable $r) { $modeRetry[[string]$r.AG] = $true } }
        else { $prev[[string]$r.AG] = $r }
    }
    return @((Get-PreAgPrimaries $Targets).Values | Where-Object { -not $prev.ContainsKey($_.AG) -or (Test-FailbackRetryable $prev[$_.AG]) -or $modeRetry.ContainsKey($_.AG) } | ForEach-Object { $_.AG })
}

# ---- AG replica modes (POST) ----
# After the failback, every replica's availability mode (synchronous / asynchronous commit) and failover mode
# (automatic / manual) is set back to what this ticket's PRE recorded - e.g. a DR replica made synchronous for
# the change goes back to asynchronous. Run on the current primary, in three passes so each step is valid:
#   1. failover mode AUTOMATIC -> MANUAL   2. availability mode   3. failover mode MANUAL -> AUTOMATIC
function Get-SqlRows($Connection, [string]$Query, [hashtable]$Params = @{}) {
    $cmd = $Connection.CreateCommand(); $cmd.CommandText = $Query; $cmd.CommandTimeout = 60
    foreach ($k in $Params.Keys) { [void]$cmd.Parameters.AddWithValue($k, $Params[$k]) }
    $r = $cmd.ExecuteReader(); $rows = @()
    try { while ($r.Read()) { $h = @{}; for ($i = 0; $i -lt $r.FieldCount; $i++) { $h[$r.GetName($i)] = if ($r.IsDBNull($i)) { '' } else { [string]$r.GetValue($i) } }; $rows += $h } }
    finally { $r.Close() }
    return $rows
}

function Open-AgConnection([string]$Target, [switch]$Impersonate) {
    $c = New-SqlConnection $Target; $ctx = $null
    try { if ($Impersonate) { $ctx = $script:ImpIdentity.Impersonate() }; $c.Open() }
    catch { $c.Dispose(); throw }
    finally { if ($ctx) { $ctx.Undo() } }
    return $c
}

function Invoke-AgModeRestore($Ag, [string]$RunAs, [switch]$Impersonate) {
    $out = @()
    $mk = {
        param($Replica, $PreSet, $Before, $Result, $Detail, $Status)
        $color = switch ($Status) { 'CRITICAL' { 'Red' } 'WARNING' { 'Yellow' } default { 'Green' } }
        Write-Step ("  {0} / {1}: {2}{3}" -f $Ag.AG, $Replica, $Result, $(if ($Detail) { " - $Detail" })) $color
        [pscustomobject][ordered]@{ Action = 'Mode'; AG = $Ag.AG; Replica = $Replica; 'PRE setting' = $PreSet; Before = $Before; Result = $Result
                                    'Run as' = $RunAs; 'PRE taken by' = $Ag.TakenBy; Detail = $Detail; status = $Status }
    }
    $okMode = @('SYNCHRONOUS_COMMIT', 'ASYNCHRONOUS_COMMIT'); $okFo = @('AUTOMATIC', 'MANUAL')
    $pre = @($Ag.Replicas | Where-Object { $_.Node -and $okMode -contains $_.Mode -and $okFo -contains $_.Failover })
    if ($pre.Count -eq 0) { return @() }

    # Only on the PRE primary, once the AG is back on it: a secondary is synchronous only when the primary is
    # synchronous too, so setting a DR replica that is still primary to asynchronous would block the failback.
    $conn = $null
    try {
        try { $conn = Open-AgConnection $Ag.PrePrimary -Impersonate:$Impersonate }
        catch { return ,(& $mk '(all)' '' '' 'SKIPPED' "cannot connect to $($Ag.PrePrimary) as $($RunAs): $($_.Exception.Message)" 'WARNING') }
        $st = Get-AgFailbackState $conn $Ag.AG
        if (-not $st) { return ,(& $mk '(all)' '' '' 'SKIPPED' "AG not found on $($Ag.PrePrimary)" 'WARNING') }
        if ($st.local_role -ne 'PRIMARY') {
            return ,(& $mk '(all)' '' '' 'SKIPPED' "the AG is on $(if ($st.primary_replica) { $st.primary_replica } else { 'another replica' }), not its PRE primary $($Ag.PrePrimary) - replica modes are set back once it is failed back; run POST again then" 'WARNING')
        }
        if ([int]$st.is_distributed -eq 1 -or [string]$st.cluster_type -eq 'EXTERNAL') { return @() }

        $q = "SELECT ar.replica_server_name AS node, ar.availability_mode_desc AS mode, ar.failover_mode_desc AS failover FROM sys.availability_replicas AS ar JOIN sys.availability_groups AS ag ON ag.group_id = ar.group_id WHERE ag.name = @ag;"
        $now = @{}; foreach ($r in @(Get-SqlRows $conn $q @{ '@ag' = $Ag.AG })) { $now[[string]$r.node] = $r }
        $plan = @()
        foreach ($r in $pre) {
            if (-not $now.ContainsKey($r.Node)) { $out += & $mk $r.Node "$($r.Mode) / $($r.Failover)" '' 'SKIPPED' 'replica is no longer in the AG' 'WARNING'; continue }
            $c = $now[$r.Node]
            if ($c.mode -eq $r.Mode -and $c.failover -eq $r.Failover) { continue }
            if ($okMode -notcontains $c.mode -or $okFo -notcontains $c.failover) { $out += & $mk $r.Node "$($r.Mode) / $($r.Failover)" "$($c.mode) / $($c.failover)" 'SKIPPED' 'current setting is not handled here - set it by hand' 'WARNING'; continue }
            $ops = @()
            if ($r.Failover -eq 'MANUAL' -and $c.failover -eq 'AUTOMATIC') { $ops += [pscustomobject]@{ Pass = 1; Set = 'FAILOVER_MODE = MANUAL' } }
            if ($r.Mode -ne $c.mode) { $ops += [pscustomobject]@{ Pass = 2; Set = "AVAILABILITY_MODE = $($r.Mode)" } }
            if ($r.Failover -eq 'AUTOMATIC' -and $c.failover -eq 'MANUAL') { $ops += [pscustomobject]@{ Pass = 3; Set = 'FAILOVER_MODE = AUTOMATIC' } }
            $plan += [pscustomobject]@{ Node = $r.Node; Pre = "$($r.Mode) / $($r.Failover)"; Before = "$($c.mode) / $($c.failover)"; Ops = $ops; Err = '' }
        }
        if ($plan.Count -eq 0) { return $out }
        if ($Config.FailbackDryRun) {
            foreach ($p in $plan) { $out += & $mk $p.Node $p.Pre $p.Before 'DRY RUN' ("would set " + (($p.Ops | ForEach-Object { $_.Set }) -join ', then ')) 'INFO' }
            return $out
        }
        $agQ = '[' + ($Ag.AG -replace '\]', ']]') + ']'
        foreach ($pass in 1, 2, 3) {
            foreach ($p in @($plan | Where-Object { -not $_.Err })) {
                foreach ($op in @($p.Ops | Where-Object { $_.Pass -eq $pass })) {
                    try {
                        $cmd = $conn.CreateCommand(); $cmd.CommandTimeout = 120
                        $cmd.CommandText = "ALTER AVAILABILITY GROUP $agQ MODIFY REPLICA ON N'" + ($p.Node -replace "'", "''") + "' WITH ($($op.Set));"
                        [void]$cmd.ExecuteNonQuery()
                    }
                    catch { $p.Err = "$($op.Set) failed: " + $(if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }) }
                }
            }
        }
        $now = @{}; foreach ($r in @(Get-SqlRows $conn $q @{ '@ag' = $Ag.AG })) { $now[[string]$r.node] = $r }
        foreach ($p in $plan) {
            $c = $now[$p.Node]; $after = if ($c) { "$($c.mode) / $($c.failover)" } else { 'not found' }
            if ($p.Err) { $out += & $mk $p.Node $p.Pre $p.Before 'FAILED' "$($p.Err) (now $after)" 'CRITICAL' }
            elseif ($after -eq $p.Pre) { $out += & $mk $p.Node $p.Pre $p.Before 'RESTORED' "$($p.Before) -> $after" 'OK' }
            else { $out += & $mk $p.Node $p.Pre $p.Before 'FAILED' "commands ran but the replica is $after" 'CRITICAL' }
        }
        return $out
    }
    finally { if ($conn) { $conn.Dispose() } }
}

# ---- Start services (POST) ----
# Before anything else in POST, the visible window (the RDP account, local admin) starts the SQL Server /
# Agent / Full-Text / SSIS / SSRS / SSAS / Browser services of THIS VM that the ticket's PRE saw running and
# that are stopped now. A service stopped at PRE stays stopped. FCI services are left to the cluster.
function Get-PreRunningServices($Targets) {
    $map = [ordered]@{}
    foreach ($t in @($Targets | Where-Object { $_.Service })) {
        $p = Find-PreSnapshot $t.Instance
        if (-not $p -or -not $p.SameTicket) { continue }
        try { $snap = $Json.DeserializeObject([System.IO.File]::ReadAllText($p.File.FullName)) } catch { continue }
        $fci = (Get-Val (@(Get-Rows $snap 'instance') | Where-Object { (Get-Val $_ 'property_code') -eq 'is_fci' } | Select-Object -First 1) 'value') -eq '1'
        foreach ($r in @(Get-Rows $snap 'services')) {
            $n = Get-Val $r 'servicename'
            if ($n -and (Get-Val $r 'status') -eq 'Running' -and -not $map.Contains("D|$n")) { $map["D|$n"] = [pscustomobject]@{ By = 'DisplayName'; Id = $n; Label = $n; Instance = $t.Instance; Fci = $fci } }
        }
        foreach ($r in @(Get-Rows $snap 'bi_services')) {
            $n = Get-Val $r 'name'
            if ($n -and (Get-Val $r 'state') -eq 'Running' -and -not $map.Contains("N|$n")) { $map["N|$n"] = [pscustomobject]@{ By = 'Name'; Id = $n; Label = $(if (Get-Val $r 'display_name') { Get-Val $r 'display_name' } else { $n }); Instance = ''; Fci = $false } }
        }
    }
    return @($map.Values)
}

function Start-OneService([string]$Name, [int]$WaitSec) {
    # start one Windows service and wait for Running; returns the final state
    Add-Type -AssemblyName System.ServiceProcess -ErrorAction SilentlyContinue
    $sc = New-Object System.ServiceProcess.ServiceController($Name)
    try {
        if ($sc.Status -ne [System.ServiceProcess.ServiceControllerStatus]::StartPending) { $sc.Start() }
        try { $sc.WaitForStatus([System.ServiceProcess.ServiceControllerStatus]::Running, [TimeSpan]::FromSeconds($WaitSec)) } catch { }
        $sc.Refresh(); return [string]$sc.Status
    }
    finally { $sc.Dispose() }
}

function Invoke-ServiceStart($Targets) {
    $want = @(Get-PreRunningServices $Targets)
    if ($want.Count -eq 0) { return @() }
    $all = @(Get-CimInstance -ClassName Win32_Service -ErrorAction Stop)
    $out = @(); $todo = @()
    $mk = {
        param($W, $Before, $Result, $Detail, $Status)
        $color = switch ($Status) { 'CRITICAL' { 'Red' } 'WARNING' { 'Yellow' } default { 'Green' } }
        Write-Step ("  {0}: {1}{2}" -f $W.Label, $Result, $(if ($Detail) { " - $Detail" })) $color
        [pscustomobject][ordered]@{ Service = $W.Label; Instance = $W.Instance; 'At PRE' = 'Running'; Before = $Before; Result = $Result; Detail = $Detail; status = $Status }
    }
    foreach ($w in $want) {
        $s = @($all | Where-Object { $(if ($w.By -eq 'Name') { $_.Name } else { $_.DisplayName }) -eq $w.Id }) | Select-Object -First 1
        if (-not $s) { $out += & $mk $w '' 'SKIPPED' 'service not found on this VM' 'WARNING'; continue }
        if ([string]$s.State -eq 'Running') { continue }
        $todo += [pscustomobject]@{ W = $w; S = $s }
    }
    if ($todo.Count -eq 0 -and $out.Count -eq 0) { Write-Step 'Services: everything that was running at PRE is running.' 'DarkGray'; return @() }
    Write-Step ("`n=== Starting services that were running at PRE ({0}, as {1}){2} ===" -f $todo.Count, "$($env:USERDOMAIN)\$($env:USERNAME)", $(if ($Config.StartServicesDryRun) { ' - DRY RUN, nothing is started' })) 'Green'
    # database engines first, then everything else, SQL Agent last
    $order = { $d = [string]$_.S.DisplayName; if ($d -like 'SQL Server (*') { 0 } elseif ($d -like 'SQL Server Agent*') { 2 } else { 1 } }
    foreach ($x in @($todo | Sort-Object $order)) {
        $w = $x.W; $s = $x.S; $before = "$($s.State) ($($s.StartMode))"
        if ($w.Fci) { $out += & $mk $w $before 'SKIPPED' 'failover cluster instance - the cluster manages it; bring the role online in Failover Cluster Manager' 'WARNING'; continue }
        if ([string]$s.StartMode -eq 'Disabled') { $out += & $mk $w $before 'SKIPPED' 'startup type is Disabled - not started' 'WARNING'; continue }
        if ($Config.StartServicesDryRun) { $out += & $mk $w $before 'DRY RUN' "would start $($s.Name)" 'INFO'; continue }
        Write-Step "  $($w.Label): starting..." 'Yellow'
        try {
            $t0 = Get-Date
            $final = Start-OneService ([string]$s.Name) ([int]$Config.StartServicesWaitSec)
            $secs = [int]((Get-Date) - $t0).TotalSeconds
            if ($final -eq 'Running') { $out += & $mk $w $before 'STARTED' "running after $secs s" 'OK' }
            else { $out += & $mk $w $before 'FAILED' "still $final after $($Config.StartServicesWaitSec) s - check the Windows event log" 'CRITICAL' }
        }
        catch {
            $e = $_.Exception; while ($e.InnerException) { $e = $e.InnerException }
            $hint = if ($e.Message -match 'denied') { ' (needs local admin on the VM)' } else { '' }
            $out += & $mk $w $before 'FAILED' "$($e.Message)$hint" 'CRITICAL'
        }
    }
    return $out
}

function Get-SqlFilePath {
    if ($SqlFile) { return (Resolve-Path $SqlFile).Path }
    $c = Join-Path $PSScriptRoot 'HC_Snapshot.sql'
    if (Test-Path $c) { return (Resolve-Path $c).Path }
    throw 'HC_Snapshot.sql not found next to this script (or pass -SqlFile).'
}

function Get-LocalSqlInstances {
    $result = @()
    $regKey = 'HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\Instance Names\SQL'
    if (-not (Test-Path $regKey)) { return $result }
    $skip = 'PSPath', 'PSParentPath', 'PSChildName', 'PSDrive', 'PSProvider'
    try { $props = Get-ItemProperty -Path $regKey -ErrorAction Stop }
    catch { Write-Step "WARNING: could not read the SQL Server instance list from the registry: $($_.Exception.Message)" 'Yellow'; return $result }
    foreach ($p in $props.PSObject.Properties | Where-Object { $skip -notcontains $_.Name }) {
        $instName = $p.Name; $instId = $p.Value
        $svcName  = if ($instName -eq 'MSSQLSERVER') { 'MSSQLSERVER' } else { 'MSSQL$' + $instName }
        $svc      = Get-Service -Name $svcName -ErrorAction SilentlyContinue
        $hostName = $env:COMPUTERNAME
        $clusterKey = "HKLM:\SOFTWARE\Microsoft\Microsoft SQL Server\$instId\Cluster"
        if (Test-Path $clusterKey) {
            $vn = (Get-ItemProperty -Path $clusterKey -ErrorAction SilentlyContinue).ClusterName
            if ($vn) { $hostName = $vn }
        }
        $connName = if ($instName -eq 'MSSQLSERVER') { $hostName } else { "$hostName\$instName" }
        $result += [pscustomobject]@{ Instance = $connName; Service = $svcName; Status = $(if ($svc) { [string]$svc.Status } else { 'Unknown' }) }
    }
    return $result
}

function Get-TargetInstances {
    $targets = @()
    if ($Instances) {
        foreach ($i in $Instances) { $targets += [pscustomobject]@{ Instance = $i; Service = ''; Status = 'Listed' } }
        return $targets
    }
    if ($Config.IncludeLocalInstances) { $targets += Get-LocalSqlInstances }
    foreach ($x in @($Config.ExtraInstances)) { if ([string]$x) { $targets += [pscustomobject]@{ Instance = ([string]$x).Trim(); Service = ''; Status = 'Listed' } } }
    $seen = @{}; $unique = @()
    foreach ($t in $targets) { $k = $t.Instance.ToUpperInvariant(); if (-not $seen.ContainsKey($k)) { $seen[$k] = $true; $unique += $t } }
    return $unique
}

function Invoke-Cleanup([int]$Hours = $Config.CleanupHours, [int]$KeepPreDays = $Config.KeepPreWithoutPostDays) {
    # Reports / Logs: files older than $Hours. Snapshots: only once the ticket has a POST
    # (a PRE still waiting for its POST is kept $KeepPreDays days). Empty ticket folders are removed.
    if ($Hours -le 0) { return }
    $cutoff = (Get-Date).AddHours(-$Hours); $preCutoff = (Get-Date).AddDays(-$KeepPreDays); $n = 0
    $del = { param($f) try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; $true } catch { Write-Step "  could not delete $($f.FullName): $($_.Exception.Message)" 'DarkGray'; $false } }
    foreach ($folder in @($Config.ReportsFolder, $Config.LogsFolder)) {
        if (-not (Test-Path $folder)) { continue }
        Get-ChildItem -Path $folder -File -Recurse -ErrorAction SilentlyContinue | Where-Object { $_.LastWriteTime -lt $cutoff } | ForEach-Object { if (& $del $_) { $n++ } }
    }
    if (Test-Path $Config.SnapshotRoot) {
        foreach ($dir in Get-ChildItem -Path $Config.SnapshotRoot -Directory -ErrorAction SilentlyContinue) {
            $files   = @(Get-ChildItem -Path $dir.FullName -File -ErrorAction SilentlyContinue)
            $hasPost = @($files | Where-Object { $_.Name -like '*_POST_*' }).Count -gt 0
            $limit   = if ($hasPost) { $cutoff } else { $preCutoff }
            foreach ($f in $files) { if ($f.LastWriteTime -lt $limit) { if (& $del $f) { $n++ } } }
            if (-not (Get-ChildItem -Path $dir.FullName -Force -ErrorAction SilentlyContinue)) { Remove-Item -LiteralPath $dir.FullName -Force -ErrorAction SilentlyContinue }
        }
    }
    Write-Step "Cleanup    : $n file(s) older than $Hours h removed (PRE without POST kept $KeepPreDays days)" 'DarkGray'
}

function Grant-FolderAccess([string[]]$Accounts) {
    # Your account (run-as window) and the RDP account (fail-safe) both write snapshots, reports and logs.
    # Give both Modify on this folder, inherited by everything below it, so neither gets "Access denied".
    $ErrorActionPreference = 'Continue'      # icacls writes failures to stderr
    foreach ($f in @($Config.SnapshotRoot, $Config.ReportsFolder, $Config.LogsFolder)) {
        if (-not (Test-Path $f)) { try { New-Item -ItemType Directory -Path $f -Force | Out-Null } catch { } }
    }
    foreach ($a in @($Accounts | Where-Object { $_ } | Select-Object -Unique)) {
        $acct = if ($a -match '\\|@') { $a } else { "$env:USERDOMAIN\$a" }
        $out = & icacls.exe "$PSScriptRoot" /grant "$($acct):(OI)(CI)M" /T /C /Q 2>&1
        if ($LASTEXITCODE -eq 0) { Write-Step "Folder access : $acct can write to $PSScriptRoot" 'DarkGray' }
        else { Write-Step "WARNING: could not give $acct write access to $PSScriptRoot - $(($out | Out-String).Trim())" 'Yellow'
               Write-Step '  Ask a local admin to grant it Modify on this folder, or snapshots for some instances may fail with Access denied.' 'Yellow' }
    }
}

function New-SqlConnection([string]$Instance) {
    $enc = if ($Config.Encrypt) { 'True' } else { 'False' }
    $cs = "Server=$Instance;Database=master;Integrated Security=SSPI;Application Name=DBA PrePostCheck;" +
          "Connect Timeout=$($Config.ConnectTimeoutSec);Encrypt=$enc;TrustServerCertificate=True"
    return New-Object System.Data.SqlClient.SqlConnection $cs
}

# ---- Fail-safe connections ----
# Normal path: the script relaunches itself as YOUR account (Secondary Logon) and connects as you.
# Fail-safe 1: if the relaunch can't start, this window logs on as you in-process (impersonation).
# Fail-safe 2: instances your account can't use are retried as the logged-in RDP account.
if (-not ('DbaLogon' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class DbaLogon {
    [DllImport("advapi32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    public static extern bool LogonUser(string user, string domain, string password, int logonType, int provider, out IntPtr token);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr handle);
}
"@
}
$script:ImpIdentity = $null
$script:ImpUser     = $null
$script:RetryErrors = $null   # set in the original window when the run-as window hands instances back
$script:HandOffRows = $null
$script:FailbackResults = @()
$script:ServiceStartResults = @()
$script:HandOffMail = $null
$script:RunStart = Get-Date           # used to avoid sending the same report twice
$script:DbMailNotes = [ordered]@{}   # instance -> why Database Mail auto-setup didn't give a usable profile
$script:KeyedUser   = $null

function Get-LogonErrorHint([int]$Code) {
    switch ($Code) {
        1326 { 'wrong user name or password (or no domain in the user name)' }
        1385 { 'the account is not allowed to log on locally on this VM ("Allow log on locally" / "Deny log on locally" policy)' }
        1327 { 'account restriction (logon hours, workstations, or blank password)' }
        1330 { 'password expired' }
        1331 { 'account disabled' }
        1909 { 'account locked out' }
        1058 { 'the Secondary Logon service is disabled' }
        267  { "your account can't open the script folder $PSScriptRoot" }
        5    { "access denied - your account can't read $PSScriptRoot or $PSHOME" }
        default { '' }
    }
}

function Connect-AsUser([pscredential]$Credential) {
    # Returns $true if the keyed-in Windows account could be logged on (password / logon rights OK).
    $name = $Credential.UserName; $domain = $null; $user = $name
    if ($name -match '^(.+)\\(.+)$') { $domain = $Matches[1]; $user = $Matches[2] }
    elseif ($name -notmatch '@') { $domain = $env:USERDOMAIN }
    $pw = $Credential.GetNetworkCredential().Password
    foreach ($type in 2, 8, 3) {        # interactive, network cleartext, network
        $token = [IntPtr]::Zero
        if ([DbaLogon]::LogonUser($user, $domain, $pw, $type, 0, [ref]$token)) {
            $script:ImpIdentity = New-Object System.Security.Principal.WindowsIdentity($token)
            [void][DbaLogon]::CloseHandle($token)
            $script:ImpUser = $script:ImpIdentity.Name
            $script:ImpLogonType = $type
            if ($type -ne 2) {
                Write-Step "Note: $name is not allowed to log on locally here (error $script:LastLogonError); using a network logon. Local instances may then see ANONYMOUS LOGON." 'Yellow'
            }
            return $true
        }
        $err = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
        if ($type -eq 2) { $script:LastLogonError = $err }
        if ($err -eq 1326) { Write-Step "Logon failed for $name - wrong user name or password." 'Red'; return $false }
        if ($err -in 1327, 1330, 1331, 1909) { Write-Step "Logon failed for $name - account restricted, expired, disabled or locked (error $err)." 'Red'; return $false }
    }
    Write-Step "Logon failed for $name (error $err)." 'Red'
    return $false
}

function Test-SqlAccess($Connection) {
    # Enough access for the checks: sysadmin, CONTROL SERVER, VIEW SERVER STATE, or (2022+) VIEW SERVER PERFORMANCE STATE.
    # Sets $script:LastAccessInfo to what SQL Server sees (login name, sysadmin, permission) for the log.
    $q = @"
SELECT SUSER_SNAME() + ' (sysadmin=' + CAST(ISNULL(IS_SRVROLEMEMBER('sysadmin'), 0) AS varchar(1))
     + ', VIEW SERVER STATE=' + CAST(ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, 'VIEW SERVER STATE'), 0) AS varchar(1)) + ')',
       CASE WHEN ISNULL(IS_SRVROLEMEMBER('sysadmin'), 0) = 1
              OR ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, 'CONTROL SERVER'), 0) = 1
              OR ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, 'VIEW SERVER STATE'), 0) = 1
              OR ISNULL(HAS_PERMS_BY_NAME(NULL, NULL, 'VIEW SERVER PERFORMANCE STATE'), 0) = 1
            THEN 1 ELSE 0 END;
"@
    $script:LastAccessInfo = ''
    try {
        $cmd = $Connection.CreateCommand(); $cmd.CommandText = $q; $cmd.CommandTimeout = 60
        $r = $cmd.ExecuteReader()
        try { [void]$r.Read(); $script:LastAccessInfo = "SQL Server sees login $([string]$r.GetValue(0))"; return ([int]$r.GetValue(1) -eq 1) }
        finally { $r.Close() }
    }
    catch { $script:LastAccessInfo = "access check failed: $($_.Exception.Message)"; return $false }
}

function Open-SqlConnection([string]$Instance, [switch]$RequirePerms, [switch]$NoImpersonation) {
    # 1st: the keyed-in account (impersonated). 2nd: the account running this script.
    # -RequirePerms: fail instead of continuing without VIEW SERVER STATE (so the RDP user can retry it).
    $notes = @()
    $current = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    if ($script:ImpIdentity -and -not $NoImpersonation) {
        $conn = New-SqlConnection $Instance; $ctx = $null
        try { $ctx = $script:ImpIdentity.Impersonate(); $conn.Open() }
        catch { $notes += "$($script:ImpUser): $($_.Exception.Message)"; $conn.Dispose(); $conn = $null }
        finally { if ($ctx) { $ctx.Undo() } }
        if ($conn) {
            if (Test-SqlAccess $conn) { return [pscustomobject]@{ Connection = $conn; As = $script:ImpUser } }
            $notes += "$($script:ImpUser): connected but has no VIEW SERVER STATE - $($script:LastAccessInfo)"
            $conn.Dispose()
        }
        Write-Step "  $($script:ImpUser) can't be used on $Instance - trying $current" 'Yellow'
        $notes | ForEach-Object { Write-Step "    $_" 'DarkGray' }
    }
    $conn = New-SqlConnection $Instance
    try { $conn.Open() }
    catch {
        $conn.Dispose()
        throw ((@($notes) + "$($current): $($_.Exception.Message)") -join ' | ')
    }
    if (-not (Test-SqlAccess $conn)) {
        if ($RequirePerms) { $conn.Dispose(); throw "$current connected to $Instance but has no VIEW SERVER STATE - $($script:LastAccessInfo)" }
        Write-Step "  WARNING: $current has no VIEW SERVER STATE on $Instance - some checks will be empty ($($script:LastAccessInfo))." 'Yellow'
    }
    return [pscustomobject]@{ Connection = $conn; As = $current }
}

function Invoke-Scalar($Connection, [string]$Query, [hashtable]$Params = @{}) {
    $cmd = $Connection.CreateCommand(); $cmd.CommandText = $Query; $cmd.CommandTimeout = 60
    foreach ($k in $Params.Keys) { [void]$cmd.Parameters.AddWithValue($k, $Params[$k]) }
    return $cmd.ExecuteScalar()
}

function Get-MailProfileName($Connection) {
    # 'Database Mail XPs' off = profiles may exist but sp_send_dbmail is blocked -> treat as not configured
    $xps = Invoke-Scalar $Connection "SELECT CAST(value_in_use AS int) FROM sys.configurations WHERE name = N'Database Mail XPs';"
    if ($null -eq $xps -or $xps -is [DBNull] -or [int]$xps -ne 1) { return $null }
    $q = @"
SELECT TOP (1) p.name
FROM msdb.dbo.sysmail_profile AS p
LEFT JOIN msdb.dbo.sysmail_principalprofile AS pp ON pp.profile_id = p.profile_id AND pp.is_default = 1
WHERE EXISTS (SELECT 1 FROM msdb.dbo.sysmail_profileaccount AS pa                    -- a profile only counts if it has
              JOIN msdb.dbo.sysmail_server AS s ON s.account_id = pa.account_id      -- an account with an SMTP server
              WHERE pa.profile_id = p.profile_id AND LTRIM(RTRIM(ISNULL(s.servername, ''))) <> '')
ORDER BY CASE WHEN p.name = @pref THEN 0 WHEN pp.profile_id IS NOT NULL THEN 1 ELSE 2 END, p.profile_id;
"@
    $r = Invoke-Scalar $Connection $q @{ '@pref' = $Config.MailProfile }
    if ($null -eq $r -or $r -is [DBNull]) { return $null }
    return [string]$r
}

function Get-DbMailState($Connection) {
    # XpsOn = 'Database Mail XPs' value_in_use = 1; Profiles = profiles in msdb;
    # Usable = profiles that have an account with an SMTP server (a profile without one can't send)
    $q = @"
SELECT CAST(ISNULL((SELECT value_in_use FROM sys.configurations WHERE name = N'Database Mail XPs'), 0) AS int) AS xps,
       (SELECT COUNT(*) FROM msdb.dbo.sysmail_profile) AS profiles,
       (SELECT COUNT(DISTINCT pa.profile_id) FROM msdb.dbo.sysmail_profileaccount AS pa
          JOIN msdb.dbo.sysmail_server AS s ON s.account_id = pa.account_id
         WHERE LTRIM(RTRIM(ISNULL(s.servername, ''))) <> '') AS usable;
"@
    $cmd = $Connection.CreateCommand(); $cmd.CommandText = $q; $cmd.CommandTimeout = 60
    $r = $cmd.ExecuteReader()
    try { [void]$r.Read(); return [pscustomobject]@{ XpsOn = ([int]$r.GetValue(0) -eq 1); Profiles = [int]$r.GetValue(1); Usable = [int]$r.GetValue(2) } }
    finally { $r.Close() }
}

function Enable-DbMailXps($Connection, [string]$Instance) {
    # sp_configure 'Database Mail XPs', 1 + RECONFIGURE. 'show advanced options' is put back the way it was.
    Write-Step "Database Mail XPs is disabled on $Instance - enabling it..." 'Yellow'
    $q = @"
SET NOCOUNT ON;
DECLARE @adv int = CAST((SELECT value_in_use FROM sys.configurations WHERE name = N'show advanced options') AS int);
IF @adv = 0 BEGIN EXEC sys.sp_configure N'show advanced options', 1; RECONFIGURE; END;
EXEC sys.sp_configure N'Database Mail XPs', 1; RECONFIGURE;
IF @adv = 0 BEGIN EXEC sys.sp_configure N'show advanced options', 0; RECONFIGURE; END;
"@
    try {
        $cmd = $Connection.CreateCommand(); $cmd.CommandText = $q; $cmd.CommandTimeout = 120; [void]$cmd.ExecuteNonQuery()
        Write-Step "  Database Mail XPs enabled on $Instance." 'Green'; return $true
    }
    catch {
        $msg = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
        Write-Step "  Could not enable Database Mail XPs on $Instance (needs sysadmin / ALTER SETTINGS): $msg" 'Red'
        $script:DbMailNotes[$Instance] = "could not enable Database Mail XPs: $msg"; return $false
    }
}

function Invoke-DbMailSetup($Connection, [string]$Instance) {
    # Runs $Config.DbMailSetupFile on this instance (batches split on GO). Returns $true if it ran without errors.
    $file = $Config.DbMailSetupFile
    if (-not $file -or -not (Test-Path -LiteralPath $file)) {
        Write-Step "Database Mail setup script not found ($file) - skipping auto-setup on $Instance." 'Yellow'
        $script:DbMailNotes[$Instance] = "setup script not found: $file"; return $false
    }
    Write-Step "No Database Mail profile with an SMTP account on $Instance - running $(Split-Path $file -Leaf)..." 'Yellow'
    $text = Get-Content -LiteralPath $file -Raw
    $batches = [regex]::Split($text, '(?im)^[ \t]*GO[ \t]*(?:--.*)?\r?$') | Where-Object { $_ -match '\S' }
    $handler = [System.Data.SqlClient.SqlInfoMessageEventHandler] {
        param($sender, $e)
        foreach ($m in ($e.Message -split "`r?`n")) { if ($m.Trim()) { Write-Step "  [dbmail] $m" 'DarkGray' } }
    }
    $Connection.add_InfoMessage($handler)
    $ok = $true; $n = 0
    try {
        foreach ($b in $batches) {
            $n++
            if ($b -match '(?im)^[ \t]*:(setvar|connect|r)\b') {
                Write-Step "  Batch $n uses SQLCMD-mode commands (:setvar / :connect / :r), which can't run from PowerShell - remove them from the script." 'Red'
                $script:DbMailNotes[$Instance] = "setup script batch $n uses SQLCMD-mode commands (:setvar / :r / :connect)"
                $ok = $false; break
            }
            $cmd = $Connection.CreateCommand(); $cmd.CommandText = $b; $cmd.CommandTimeout = 300
            try { [void]$cmd.ExecuteNonQuery() }
            catch {
                $msg = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
                Write-Step "  Batch $n failed: $msg" 'Red'; $ok = $false
                $script:DbMailNotes[$Instance] = "setup script batch $n failed: $msg"; break
            }
        }
    }
    finally {
        $Connection.remove_InfoMessage($handler)
        try { $Connection.ChangeDatabase('master') } catch { }   # the script may have switched database
    }
    if ($ok) { Write-Step "  Database Mail setup script completed on $Instance ($n batch(es))." 'Green' }
    else     { Write-Step "  Database Mail setup did not complete on $Instance (needs sysadmin). Continuing without it." 'Yellow' }
    return $ok
}

function Get-Snapshot($Connection, [string]$SqlText) {
    # Runs HC_Snapshot.sql; returns @{ sections = @{ name = ArrayList of hashtables }; columns = @{ name = string[] } }
    $sections = @{}; $columns = @{}
    $cmd = $Connection.CreateCommand()
    $cmd.CommandText = $SqlText
    $cmd.CommandTimeout = $Config.QueryTimeoutSec
    $reader = $cmd.ExecuteReader()
    try {
    do {
        if ($reader.FieldCount -gt 0 -and $reader.GetName(0) -eq '_section') {
            $names = @(); for ($i = 1; $i -lt $reader.FieldCount; $i++) { $names += $reader.GetName($i) }
            while ($reader.Read()) {
                $sec = [string]$reader.GetValue(0)
                if (-not $sections.ContainsKey($sec)) { $sections[$sec] = New-Object System.Collections.ArrayList; $columns[$sec] = $names }
                $row = @{}
                for ($i = 1; $i -lt $reader.FieldCount; $i++) {
                    $row[$reader.GetName($i)] = if ($reader.IsDBNull($i)) { $null } else { [string]$reader.GetValue($i) }
                }
                [void]$sections[$sec].Add($row)
            }
        }
        else { while ($reader.Read()) { } }
    } while ($reader.NextResult())
    }
    finally { $reader.Close() }      # never leave an open reader on the connection
    return @{ sections = $sections; columns = $columns }
}

function Get-MachineBiSnapshot {
    # SSIS / SSRS / SSAS Windows services on THIS VM (not visible from T-SQL) and SSAS databases via the MSOLAP provider.
    $sections = @{}; $columns = @{}
    $issues = New-Object System.Collections.ArrayList
    $pattern = '^(MsDtsServer\d*|SSISScaleOutMaster\d*|SSISScaleOutWorker\d*|ReportServer(\$.+)?|SQLServerReportingServices|PowerBIReportServer|MSSQLServerOLAPService|MSOLAP\$.+|SQLBrowser)$'
    $svcs = @(Get-CimInstance -ClassName Win32_Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -match $pattern } | Sort-Object Name)

    $svcRows = New-Object System.Collections.ArrayList
    foreach ($s in $svcs) {
        [void]$svcRows.Add(@{ name = [string]$s.Name; display_name = [string]$s.DisplayName; state = [string]$s.State; start_mode = [string]$s.StartMode; account = [string]$s.StartName })
        if ($s.StartMode -eq 'Auto' -and $s.State -ne 'Running') {
            [void]$issues.Add(@{ severity = 'CRITICAL'; area = 'BI service'; item = [string]$s.Name; detail = "Startup type Automatic but service is $($s.State)" })
        }
    }
    if ($svcRows.Count -gt 0) { $sections['bi_services'] = $svcRows; $columns['bi_services'] = @('name', 'display_name', 'state', 'start_mode', 'account') }

    $srvRows = New-Object System.Collections.ArrayList
    $dbRows  = New-Object System.Collections.ArrayList
    foreach ($s in @($svcs | Where-Object { $_.Name -eq 'MSSQLServerOLAPService' -or $_.Name -like 'MSOLAP$*' })) {
        $inst = if ($s.Name -eq 'MSSQLServerOLAPService') { $env:COMPUTERNAME } else { $env:COMPUTERNAME + '\' + $s.Name.Substring(7) }
        $row = @{ ssas_instance = $inst; service_state = [string]$s.State; connected = '0'; version = ''; error = '' }
        if ($s.State -eq 'Running') {
            $c = $null
            try {
                $c = New-Object System.Data.OleDb.OleDbConnection "Provider=MSOLAP;Data Source=$inst;Integrated Security=SSPI;Connect Timeout=15"
                $c.Open()
                $row.connected = '1'; $row.version = [string]$c.ServerVersion
                $cmd = $c.CreateCommand(); $cmd.CommandText = 'SELECT * FROM $SYSTEM.DBSCHEMA_CATALOGS'
                $r = $cmd.ExecuteReader()
                while ($r.Read()) {
                    $vals = @{}
                    for ($i = 0; $i -lt $r.FieldCount; $i++) { $vals[$r.GetName($i).ToUpperInvariant()] = if ($r.IsDBNull($i)) { '' } else { [string]$r.GetValue($i) } }
                    [void]$dbRows.Add(@{ ssas_instance = $inst; database = [string]$vals['CATALOG_NAME']; compatibility_level = [string]$vals['COMPATIBILITY_LEVEL']
                                         type = [string]$vals['TYPE']; date_modified = [string]$vals['DATE_MODIFIED'] })
                }
                $r.Close()
            }
            catch {
                $row.error = $_.Exception.Message
                [void]$issues.Add(@{ severity = 'WARNING'; area = 'SSAS'; item = $inst; detail = 'Could not query SSAS (MSOLAP provider missing or no SSAS admin rights?): ' + $_.Exception.Message })
            }
            finally { if ($c) { $c.Dispose() } }
        }
        [void]$srvRows.Add($row)
    }
    if ($srvRows.Count -gt 0) { $sections['ssas_server'] = $srvRows; $columns['ssas_server'] = @('ssas_instance', 'service_state', 'connected', 'version', 'error') }
    if ($dbRows.Count -gt 0)  { $sections['ssas_databases'] = $dbRows; $columns['ssas_databases'] = @('ssas_instance', 'database', 'compatibility_level', 'type', 'date_modified') }
    return @{ sections = $sections; columns = $columns; issues = $issues }
}

function Get-Rows($Snap, [string]$Section) {
    if ($null -eq $Snap) { return @() }
    $s = $Snap['sections']
    if ($s -and $s.ContainsKey($Section) -and $null -ne $s[$Section]) { return @($s[$Section]) }
    return @()
}

function Get-RowKey($Row, [string[]]$KeyCols) { return (($KeyCols | ForEach-Object { Get-Val $Row $_ }) -join ' | ') }

function ConvertTo-Number([string]$Value) {
    $d = 0.0
    if ([double]::TryParse($Value, [System.Globalization.NumberStyles]::Any, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$d)) { return $d }
    return $null
}

function Compare-Snapshots($Pre, $Post) {
    $unexpected = New-Object System.Collections.ArrayList
    $expected   = New-Object System.Collections.ArrayList
    foreach ($section in $Spec.Keys) {
        $sp = $Spec[$section]
        $preMap = @{}; foreach ($r in @(Get-Rows $Pre $section))  { $preMap[(Get-RowKey $r $sp.Key)]  = $r }
        $postMap = @{}; foreach ($r in @(Get-Rows $Post $section)) { $postMap[(Get-RowKey $r $sp.Key)] = $r }

        foreach ($k in $preMap.Keys) {
            if (-not $postMap.ContainsKey($k)) {
                [void]$unexpected.Add([pscustomobject]@{ Section = $sp.Title; Item = $k; Attribute = '(row)'; Before = 'present'; After = 'MISSING'; Note = 'Existed before the change, gone after' })
            }
        }
        foreach ($k in $postMap.Keys) {
            if (-not $preMap.ContainsKey($k)) {
                [void]$unexpected.Add([pscustomobject]@{ Section = $sp.Title; Item = $k; Attribute = '(row)'; Before = 'not present'; After = 'NEW'; Note = 'Appeared after the change' })
            }
        }
        foreach ($k in $preMap.Keys) {
            if (-not $postMap.ContainsKey($k)) { continue }
            if ($sp.IgnoreKeys -and ($sp.IgnoreKeys -contains $k)) { continue }
            $a = $preMap[$k]; $b = $postMap[$k]
            foreach ($col in $sp.Compare) {
                $va = Get-Val $a $col; $vb = Get-Val $b $col
                if ($va -ne $vb) {
                    $d = [pscustomobject]@{ Section = $sp.Title; Item = $k; Attribute = $col; Before = $va; After = $vb; Note = '' }
                    if ($sp.ExpectedKeys -and ($sp.ExpectedKeys -contains $k)) { $d.Note = 'Expected (patch / upgrade)'; [void]$expected.Add($d) }
                    else { [void]$unexpected.Add($d) }
                }
            }
            foreach ($col in @($sp.Expected)) {
                if (-not $col) { continue }
                $va = Get-Val $a $col; $vb = Get-Val $b $col
                if ($va -ne $vb) { [void]$expected.Add([pscustomobject]@{ Section = $sp.Title; Item = $k; Attribute = $col; Before = $va; After = $vb; Note = 'Expected' }) }
            }
            if ($sp.Drift) {
                foreach ($col in $sp.Drift.Keys) {
                    $na = ConvertTo-Number (Get-Val $a $col); $nb = ConvertTo-Number (Get-Val $b $col)
                    if ($null -eq $na -or $null -eq $nb) { continue }
                    $diff = [math]::Abs($nb - $na)
                    $flag = $false; $note = ''
                    switch ($sp.Drift[$col]) {
                        'pct' {
                            $pct = if ($na -gt 0) { 100.0 * $diff / $na } else { 100.0 }
                            if ($pct -gt $Config.FileSizeDriftPct -and $diff -gt $Config.FileSizeDriftMinMB) {
                                $flag = $true; $note = ('Size changed {0:N1}% ({1:N0} MB)' -f $pct, $diff)
                            }
                        }
                        'disk' {
                            $total = ConvertTo-Number (Get-Val $b 'total_gb')
                            if ($total -and (100.0 * $diff / $total) -gt $Config.DiskFreeDriftPct) {
                                $flag = $true; $note = ('Free space changed {0:N1} GB ({1:N1}% of disk)' -f ($nb - $na), (100.0 * $diff / $total))
                            }
                        }
                    }
                    if ($flag) { [void]$unexpected.Add([pscustomobject]@{ Section = $sp.Title; Item = $k; Attribute = $col; Before = (Get-Val $a $col); After = (Get-Val $b $col); Note = $note }) }
                }
            }
        }
    }
    # Problems: new after the change vs. already there before
    $preIssues = @{}; foreach ($r in @(Get-Rows $Pre 'issues')) { $preIssues[(Get-RowKey $r @('area', 'item'))] = $r }
    $newProblems = New-Object System.Collections.ArrayList
    $oldProblems = New-Object System.Collections.ArrayList
    foreach ($r in @(Get-Rows $Post 'issues')) {
        if ($preIssues.ContainsKey((Get-RowKey $r @('area', 'item')))) { [void]$oldProblems.Add($r) } else { [void]$newProblems.Add($r) }
    }
    return @{ Unexpected = $unexpected; Expected = $expected; NewProblems = $newProblems; OldProblems = $oldProblems }
}

function ConvertTo-HtmlTable($Rows, [string[]]$Columns, [string]$RowStyle = '', [string]$StatusColumn = '') {
    $rowsArr = @($Rows)
    if ($rowsArr.Count -eq 0) { return '<div style="color:#2e7d32">None</div>' }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('<table><tr>')
    foreach ($c in $Columns) { [void]$sb.Append('<th>' + (Enc $c) + '</th>') }
    [void]$sb.Append('</tr>')
    foreach ($r in $rowsArr) {
        $style = $RowStyle
        if ($StatusColumn) {
            switch (Get-Val $r $StatusColumn) { 'CRITICAL' { $style = 'background-color:#f8d7da' } 'WARNING' { $style = 'background-color:#fff3cd' } }
        }
        if ($style) { [void]$sb.Append('<tr style="' + $style + '">') } else { [void]$sb.Append('<tr>') }
        foreach ($c in $Columns) { [void]$sb.Append('<td>' + (Enc (Get-Val $r $c)) + '</td>') }
        [void]$sb.Append('</tr>')
    }
    [void]$sb.Append('</table>')
    return $sb.ToString()
}

function Format-AgText([string]$Value) {
    # SYNCHRONOUS_COMMIT -> Synchronous commit (as the SSMS AG dashboard shows it)
    if (-not $Value) { return '' }
    $t = ($Value -replace '_', ' ').ToLowerInvariant()
    return $t.Substring(0, 1).ToUpperInvariant() + $t.Substring(1)
}

function ConvertTo-AgDashboardHtml($Snap) {
    # Always On view like the SSMS AG dashboard: one overview line per AG, then its replicas with the primary first.
    # The role comes from the AG's current primary, so it is filled in even when this instance is a secondary
    # (a secondary only sees its own replica's role in the DMVs). Report only - the snapshot data is unchanged.
    $reps = @(Get-Rows $Snap 'ag_replicas')
    $dbs  = @(Get-Rows $Snap 'ag_databases')
    $here = Get-Val (@(Get-Rows $Snap 'instance') | Where-Object { (Get-Val $_ 'property_code') -eq 'server_name' } | Select-Object -First 1) 'value'
    $sb = New-Object System.Text.StringBuilder
    $ags = @($reps | ForEach-Object { Get-Val $_ 'ag_name' } | Sort-Object -Unique)

    # overview: one row per AG
    $over = foreach ($ag in $ags) {
        $r = @($reps | Where-Object { (Get-Val $_ 'ag_name') -eq $ag })
        $prim = Get-Val ($r | Where-Object { Get-Val $_ 'primary_replica' } | Select-Object -First 1) 'primary_replica'
        $secs = @($r | Where-Object { (Get-Val $_ 'replica_node') -ne $prim } | ForEach-Object { Get-Val $_ 'replica_node' })
        $bad  = @($r | Where-Object { (Get-Val $_ 'status') -eq 'CRITICAL' }).Count
        $warn = @($r | Where-Object { (Get-Val $_ 'status') -eq 'WARNING' }).Count
        $badDb = @($dbs | Where-Object { (Get-Val $_ 'ag_name') -eq $ag -and (Get-Val $_ 'status') -eq 'CRITICAL' }).Count
        [pscustomobject][ordered]@{
            'Availability group' = $ag
            'Primary replica'    = $(if ($prim) { $prim + $(if ($here -and $prim -eq $here) { '  (this instance)' }) } else { 'unknown' })
            'Secondary replicas' = ($secs | ForEach-Object { $_ + $(if ($here -and $_ -eq $here) { '  (this instance)' }) }) -join ', '
            'This instance is'   = $(if (-not $here) { '' } elseif ($prim -eq $here) { 'PRIMARY' } elseif ($secs -contains $here) { 'SECONDARY' } else { '' })
            'Listener'           = Get-Val ($r | Select-Object -First 1) 'listeners'
            'Health'             = $(if ($bad + $badDb -gt 0) { 'Not healthy' } elseif ($warn -gt 0) { 'Partly visible from this replica' } else { 'Healthy' })
            status               = $(if ($bad + $badDb -gt 0) { 'CRITICAL' } elseif ($warn -gt 0) { 'WARNING' } else { '' })
        }
    }
    [void]$sb.Append((ConvertTo-HtmlTable @($over) @('Availability group', 'Primary replica', 'Secondary replicas', 'This instance is', 'Listener', 'Health') '' 'status'))

    # replicas per AG, primary first
    foreach ($ag in $ags) {
        $r = @($reps | Where-Object { (Get-Val $_ 'ag_name') -eq $ag })
        $prim = Get-Val ($r | Where-Object { Get-Val $_ 'primary_replica' } | Select-Object -First 1) 'primary_replica'
        [void]$sb.Append("<div style='margin:12px 0 4px 0;font-weight:600;color:#1f4e79'>$(Enc $ag) &nbsp;-&nbsp; primary: $(Enc $(if ($prim) { $prim } else { 'unknown' }))</div>")
        $rows = foreach ($x in @($r | Sort-Object @{ Expression = { (Get-Val $_ 'replica_node') -ne $prim } }, @{ Expression = { Get-Val $_ 'replica_node' } })) {
            $node = Get-Val $x 'replica_node'
            $role = if (-not $prim) { Format-AgText (Get-Val $x 'role') } elseif ($node -eq $prim) { 'PRIMARY' } else { 'SECONDARY' }
            # synchronization state of this replica's databases (only what this instance can see)
            $st = @($dbs | Where-Object { (Get-Val $_ 'ag_name') -eq $ag -and (Get-Val $_ 'replica_node') -eq $node } | ForEach-Object { Get-Val $_ 'sync_state' })
            $groups = @($st | Group-Object | Sort-Object Name)
            $sync = if ($st.Count -eq 0) { 'not visible from this replica' }
                    elseif ($st.Count -eq 1) { "$(Format-AgText $groups[0].Name) (1 DB)" }
                    elseif ($groups.Count -eq 1) { "$(Format-AgText $groups[0].Name) (all $($st.Count) DBs)" }
                    else { ($groups | ForEach-Object { "$(Format-AgText $_.Name) ($($_.Count) DB$(if ($_.Count -ne 1) { 's' }))" }) -join ', ' }
            $conn = Get-Val $x 'connected_state'
            [pscustomobject][ordered]@{
                'Server instance'       = $node + $(if ($here -and $node -eq $here) { '  (this instance)' })
                'Role'                  = $role
                'Availability mode'     = Format-AgText (Get-Val $x 'availability_mode')
                'Failover mode'         = Format-AgText (Get-Val $x 'failover_mode')
                'Synchronization state' = $sync
                'Connected state'       = $(if ($conn) { Format-AgText $conn } else { 'not visible from this replica' })
                'Health'                = $(if (Get-Val $x 'sync_health') { Format-AgText (Get-Val $x 'sync_health') } else { 'not visible from this replica' })
                'Readable secondary'    = Format-AgText (Get-Val $x 'readable')
                'Backup priority'       = Get-Val $x 'backup_priority'
                'Endpoint'              = Get-Val $x 'endpoint_url'
                status                  = $(if ((Get-Val $x 'status') -eq 'CRITICAL') { 'CRITICAL' } else { '' })
                isPrimary               = ($role -eq 'PRIMARY')
            }
        }
        # same table style, primary row highlighted blue (unless it has a problem)
        $html = [string](ConvertTo-HtmlTable @($rows) @('Server instance', 'Role', 'Availability mode', 'Failover mode', 'Synchronization state', 'Connected state', 'Health', 'Readable secondary', 'Backup priority', 'Endpoint') '' 'status')
        # the primary is the first data row (header rows use <th>)
        $first = @($rows)[0]
        if ($first -and $first.isPrimary -and -not $first.status) { $html = ([regex]'<tr><td>').Replace($html, '<tr style="background-color:#dbe9f7;font-weight:600"><td>', 1) }
        [void]$sb.Append($html)
    }
    [void]$sb.Append("<div style='color:#666;font-size:11px;margin-top:4px'>Role is shown from each AG's current primary. A secondary only sees its own replica's details, so some values say <i>not visible from this replica</i>; the report from the primary has them all.</div>")
    return $sb.ToString()
}

function Get-FullReportHtml($Snap, [string[]]$Exclude = @()) {
    $sb = New-Object System.Text.StringBuilder
    foreach ($sec in $ReportSections.Keys) {
        if ($Exclude -contains $sec) { continue }
        $rows = @(Get-Rows $Snap $sec)
        $cols = $null
        if ($Snap['columns'] -and $Snap['columns'].ContainsKey($sec)) { $cols = @($Snap['columns'][$sec]) }
        if ($sec -ne 'issues' -and $rows.Count -eq 0) { continue }       # skip empty sections (e.g. no AG)
        [void]$sb.Append('<h3>' + (Enc $ReportSections[$sec]) + '</h3>')
        if ($sec -eq 'ag_replicas') {
            # SSMS-style AG view; if it can't be built, fall back to the plain table
            try { [void]$sb.Append((ConvertTo-AgDashboardHtml $Snap)); continue }
            catch { Write-Step "WARNING: AG view not built ($($_.Exception.Message)) - plain table used." 'Yellow' }
        }
        if (-not $cols) { [void]$sb.Append('<div style="color:#2e7d32">None</div>'); continue }
        $statusCol = if ($cols -contains 'status') { 'status' } elseif ($cols -contains 'severity') { 'severity' } else { '' }
        [void]$sb.Append((ConvertTo-HtmlTable $rows $cols '' $statusCol))
    }
    return $sb.ToString()
}

$HtmlHead = @'
<html><head><style>
body{font-family:Segoe UI,Arial,sans-serif;font-size:12px;color:#222}
h1{color:#fff;background:#1f4e79;padding:6px 10px;font-size:18px;margin:24px 0 6px 0} h2{color:#1f4e79;margin-bottom:2px} h3{color:#1f4e79;margin:18px 0 4px 0;border-bottom:1px solid #1f4e79}
table{border-collapse:collapse;margin-bottom:8px} th{background:#1f4e79;color:#fff;padding:4px 6px;text-align:left;font-weight:600}
td{border:1px solid #d0d0d0;padding:3px 6px;vertical-align:top}
.banner{padding:10px 14px;font-size:14px;font-weight:600;margin:8px 0}
</style></head><body>
'@

function Find-QueuedMail($Connection, [string]$Subject) {
    # mailitem_id of an email with this subject already queued / sent since this run started (any window), else $null.
    # Uses the server's own clock (seconds since the run started), so a time difference with the VM doesn't matter.
    $age = [int][math]::Ceiling(((Get-Date) - $script:RunStart).TotalSeconds) + 60
    $q = @"
SELECT TOP (1) mailitem_id FROM msdb.dbo.sysmail_allitems
WHERE subject = @subject AND sent_status IN ('unsent', 'sent', 'retrying')
  AND send_request_date >= DATEADD(second, -@age, GETDATE())
ORDER BY mailitem_id DESC;
"@
    try {
        $r = Invoke-Scalar $Connection $q @{ '@subject' = $Subject; '@age' = $age }
        if ($null -eq $r -or $r -is [DBNull]) { return $null }
        return [int]$r
    }
    catch { return $null }
}

function Send-DbMail($Connection, [string]$MailProfileName, [string]$Subject, [string]$Html, [string]$Importance, [string]$Attachment = '') {
    $cmd = $Connection.CreateCommand()
    $cmd.CommandText = 'msdb.dbo.sp_send_dbmail'
    $cmd.CommandType = [System.Data.CommandType]::StoredProcedure
    $cmd.CommandTimeout = 120
    [void]$cmd.Parameters.AddWithValue('@profile_name', $MailProfileName)
    [void]$cmd.Parameters.AddWithValue('@recipients', $Config.Recipients)
    if ($Config.CopyRecipients) { [void]$cmd.Parameters.AddWithValue('@copy_recipients', $Config.CopyRecipients) }
    $from = if ([string]$Config.FromAddress) { [string]$Config.FromAddress } else { 'noreply@company.com' }   # never the profile's default address
    [void]$cmd.Parameters.AddWithValue('@from_address', $from)
    if ($Config.ReplyTo)     { [void]$cmd.Parameters.AddWithValue('@reply_to', $Config.ReplyTo) }
    [void]$cmd.Parameters.AddWithValue('@subject', $Subject)
    $pBody = $cmd.Parameters.Add('@body', [System.Data.SqlDbType]::NVarChar, -1); $pBody.Value = $Html
    [void]$cmd.Parameters.AddWithValue('@body_format', 'HTML')
    [void]$cmd.Parameters.AddWithValue('@importance', $Importance)
    if ($Attachment) { [void]$cmd.Parameters.AddWithValue('@file_attachments', $Attachment) }
    $pMailItemId = $cmd.Parameters.Add('@mailitem_id', [System.Data.SqlDbType]::Int); $pMailItemId.Direction = [System.Data.ParameterDirection]::Output
    [void]$cmd.ExecuteNonQuery()
    if ($pMailItemId.Value -is [DBNull] -or $null -eq $pMailItemId.Value) { return (Find-QueuedMail $Connection $Subject) }
    return [int]$pMailItemId.Value
}

# =============================================================================
#  OUTER: prompts + log on as your account (used for SQL connections)
# =============================================================================
if (-not $Inner) {
  $launched = $false; $proc = $null
  try {
    Write-Step "=== SQL Server PRE / POST change check  (v$ToolVersion) ===" 'Green'
    if ($script:SettingsUsed) { Write-Step "Settings   : $($script:SettingsUsed)" 'DarkGray' }
    else { Write-Step "Settings   : built-in defaults (no settings.psd1 - copy settings.example.psd1 to settings.psd1 and set your values)" 'Yellow' }
    if ($Config.Recipients -like '*@yourcompany.com') { Write-Step "WARNING: Recipients is still the example address ($($Config.Recipients)) - set it in settings.psd1." 'Yellow' }
    while ($Phase -notin @('PRE', 'POST', 'HEALTH')) {
        Write-Host '  1 = PRE      snapshot before a change'
        Write-Host '  2 = POST     compare after the change with PRE'
        Write-Host '  3 = HEALTH   health check report only'
        $Phase = (Read-Host 'Choose 1-3 (or type PRE / POST / HEALTH)').Trim().ToUpperInvariant()
        $Phase = switch ($Phase) { '1' { 'PRE' } '2' { 'POST' } '3' { 'HEALTH' } 'HC' { 'HEALTH' } default { $Phase } }
    }
    if (-not $PSBoundParameters.ContainsKey('Ticket')) {
        $Ticket = if ($Phase -eq 'HEALTH') { Read-Host 'Ticket / label (optional, Enter = DAILY)' }
                  else { Read-Host 'Change ticket (used to pair PRE and POST, e.g. CHG0012345)' }
    }
    $Ticket = ([string]$Ticket).Trim() -replace '[^A-Za-z0-9_-]', ''
    if (-not $Ticket) { $Ticket = if ($Phase -eq 'HEALTH') { 'DAILY' } else { 'NO-TICKET' } }

    # POST: instances without a PRE for this ticket - ask ONCE, now, whether to compare with their latest PRE
    # (the check itself runs in a hidden window and must not stop to ask)
    if ($Phase -eq 'POST' -and $BaselineFallback -eq 'Ask') {
        $other = @()
        foreach ($t in @(Get-TargetInstances)) {
            $p = Find-PreSnapshot $t.Instance
            if ($p -and -not $p.SameTicket) {
                $m = Get-SnapshotMeta $p.File
                $other += [pscustomobject]@{ Instance = $t.Instance; 'Latest PRE ticket' = $m['ticket']; Taken = $m['taken_at']; By = $m['taken_by'] }
            }
        }
        $BaselineFallback = 'No'
        if ($other.Count) {
            Write-Step "No PRE snapshot for ticket $Ticket on $($other.Count) instance(s). Their latest PRE is:" 'Yellow'
            $other | Format-Table -AutoSize | Out-String | Write-Host
            $ans = Read-Host 'Use these as the baseline? (Y = compare with them, N = report these instances as NO BASELINE)'
            if ($ans -match '^[Yy]') { $BaselineFallback = 'Yes' }
        }
    }

    $rdpUser = "$env:USERDOMAIN\$env:USERNAME"
    $cred = $null
    if (-not $UseCurrentUser) {
        # FIRST PRIORITY: your own Windows account (same as SSMS "Run as different user")
        while (-not $cred) {
            try   { $cred = Get-Credential -Message "Enter YOUR Windows account (DOMAIN\user) that has access to SQL Server - same as SSMS 'Run as different user'." }
            catch { $cred = $null }
            if ($cred -and $cred.UserName -notmatch '\\|@') {
                Write-Step "Enter the account with its domain, e.g. $env:USERDOMAIN\$($cred.UserName.TrimStart('\'))  (same as in SSMS 'Run as different user')." 'Red'
                $cred = $null; continue
            }
            if ($cred) {
                Write-Step "Checking the password for $($cred.UserName)..." 'DarkGray'
                if (-not (Connect-AsUser $cred)) { $cred = $null }
                else { Write-Step "  OK - $($script:ImpUser) (logon type $script:ImpLogonType)" 'DarkGray' }
            }
            if (-not $cred) {
                $ans = Read-Host "No credentials entered. R = retry, C = continue as $rdpUser only"
                if ($ans -notmatch '^[Rr]') { break }
            }
        }
    }
    # POST: start the services PRE saw running - as this (RDP, local admin) account, before any SQL work
    if ($Phase -eq 'POST' -and $Config.StartServices) {
        try { $script:ServiceStartResults = @(Invoke-ServiceStart @(Get-TargetInstances)) }
        catch { Write-Step "WARNING: starting services stopped: $($_.Exception.Message)" 'Yellow'
                $script:ServiceStartResults = @([pscustomobject][ordered]@{ Service = '(all)'; Instance = ''; 'At PRE' = ''; Before = ''; Result = 'FAILED'; Detail = $_.Exception.Message; status = 'CRITICAL' }) }
    }
    if ($cred) {
        $launched = $false
        Grant-FolderAccess @($rdpUser, $cred.UserName)
        if (-not (Test-Path $Config.LogsFolder)) { try { New-Item -ItemType Directory -Path $Config.LogsFolder -Force | Out-Null } catch { } }
        $handOffFile = Join-Path $Config.LogsFolder ("handoff_{0}_{1}.json" -f (Get-Date -Format 'yyyyMMddHHmmss'), $PID)
        # POST: the generic admin (RDP) account fails back the AGs whose PRE it captured - now, before the
        # hidden window takes any snapshot. Your account (hidden window) then does every other AG.
        $failbackFile = $null
        if ($Phase -eq 'POST' -and ($Config.FailbackAGs -or $Config.RestoreAgModes) -and (Test-SharedAdmin $rdpUser)) {
            try {
                $own = @((Get-PreAgPrimaries @(Get-TargetInstances)).Values | Where-Object { $_.TakenBy -eq $rdpUser } | ForEach-Object { $_.AG })
                if ($own.Count) { $script:FailbackResults = @(Invoke-AgFailback @(Get-TargetInstances) $own) }
            }
            catch { Write-Step "WARNING: AG failback as $rdpUser stopped: $($_.Exception.Message) - $($cred.UserName) will try every AG" 'Yellow' }
        }
        if (@($script:FailbackResults).Count -or @($script:ServiceStartResults).Count) {
            # results of this window (failback as the RDP account, services started) for the hidden window's report
            $failbackFile = Join-Path $Config.LogsFolder ("failback_{0}_{1}.json" -f (Get-Date -Format 'yyyyMMddHHmmss'), $PID)
            $toPlain = { param($o) $h = @{}; foreach ($pp in $o.PSObject.Properties) { $h[$pp.Name] = [string]$pp.Value }; $h }
            $prep = @{ failback = @($script:FailbackResults | ForEach-Object { & $toPlain $_ }); services = @($script:ServiceStartResults | ForEach-Object { & $toPlain $_ }) }
            try { [System.IO.File]::WriteAllText($failbackFile, (ConvertTo-Json -InputObject $prep -Depth 5 -Compress), [System.Text.Encoding]::UTF8) }
            catch { Write-Step "WARNING: could not write $($failbackFile): $($_.Exception.Message)" 'Yellow'; $failbackFile = $null }
        }
        if (Start-SecondaryLogonService) {
            $consoleFile = Join-Path $Config.LogsFolder ("console_{0}_{1}.txt" -f (Get-Date -Format 'yyyyMMddHHmmss'), $PID)
            $argList = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-WindowStyle', 'Hidden', '-File', "`"$PSCommandPath`"", '-Inner', '-Phase', $Phase, '-Ticket', $Ticket,
                         '-HandOff', "`"$handOffFile`"", '-ConsoleFile', "`"$consoleFile`"", '-BaselineFallback', $BaselineFallback)
            if ($SqlFile)   { $argList += @('-SqlFile', "`"$((Resolve-Path $SqlFile).Path)`"") }
            if ($script:SettingsUsed) { $argList += @('-SettingsFile', "`"$($script:SettingsUsed)`"") }
            if ($Instances) { $argList += @('-Instances', ($Instances -join ',')) }
            if ($failbackFile) { $argList += @('-FailbackFile', "`"$failbackFile`"") }
            Write-Step "Starting the check as $($cred.UserName) (hidden window - its progress is shown here)..." 'Green'
            # No -Wait: with -Credential, Windows PowerShell's -Wait can fail with "Access is denied" AFTER the new
            # window has started. This window then ran the whole check too (two runs, two emails). Wait on the process instead.
            $proc = $null
            try {
                $proc = Start-Process -FilePath "$PSHOME\powershell.exe" -Credential $cred -ArgumentList $argList -WorkingDirectory $PSScriptRoot -LoadUserProfile -PassThru -ErrorAction Stop
            }
            catch {
                $code = 0; $ex = $_.Exception
                while ($ex) { if ($ex -is [System.ComponentModel.Win32Exception]) { $code = $ex.NativeErrorCode; break }; $ex = $ex.InnerException }
                Write-Step "Could not start the new window as $($cred.UserName): $($_.Exception.Message)$(if ($code) { " (Windows error $code)" })" 'Red'
                $hint = Get-LogonErrorHint $code
                if ($hint) { Write-Step "  Reason: $hint" 'Yellow' }
                else { Write-Step '  (wrong password / locked account, no "log on locally" right, or the account cannot read this folder)' 'DarkGray' }
            }
            if ($proc) {
                $launched = $true
                Write-Step "Running as $($cred.UserName) (PID $($proc.Id))`n" 'DarkGray'
                $pos = [long]0
                while ($true) {
                    $done = try { $proc.HasExited } catch { -not (Get-Process -Id $proc.Id -ErrorAction SilentlyContinue) }
                    Show-ConsoleFile $consoleFile ([ref]$pos) -Final:$done
                    if ($done) { break }
                    Start-Sleep -Milliseconds 500
                }
                if ($pos -eq 0) { Write-Step "The check as $($cred.UserName) showed no progress (it could not write to $($Config.LogsFolder)?)." 'Yellow' }
                Remove-Item -LiteralPath $consoleFile -Force -ErrorAction SilentlyContinue
            }
        }
        if ($failbackFile -and $launched) { Remove-Item -LiteralPath $failbackFile -Force -ErrorAction SilentlyContinue }
        if ($launched) {
            $ho = $null
            if (Test-Path -LiteralPath $handOffFile) {
                try { $ho = $Json.DeserializeObject([System.IO.File]::ReadAllText($handOffFile)) } catch { }
                Remove-Item -LiteralPath $handOffFile -Force -ErrorAction SilentlyContinue
            }
            if ($ho -and $ho['status'] -eq 'done') {
                # No email sent: open the combined report here (as the RDP user, in this session)
                $rep = [string]$ho['report']
                if ($rep -and [string]$ho['mail'] -notlike 'Queued*' -and (Test-Path -LiteralPath $rep)) {
                    Write-Step 'Opening the combined report...' 'Yellow'
                    try { Invoke-Item -LiteralPath $rep } catch { Write-Step "Could not open it: $($_.Exception.Message)" 'Yellow' }
                }
                Read-Host "`nPress Enter to close"
                exit 0
            }
            if ($ho -and $ho['status'] -eq 'retry') {
                # FAIL-SAFE: re-check only the instances your account could not use, as the RDP user
                $script:HandOffRows = @($ho['rows'] | ForEach-Object { New-Object psobject -Property $_ })
                $script:HandOffMail = @($ho['mail'] | ForEach-Object { New-Object psobject -Property $_ })
                if ($ho['failback']) { $script:FailbackResults = @($ho['failback'] | ForEach-Object { New-Object psobject -Property $_ }) }
                $script:RetryErrors = @{}
                foreach ($r in $ho['retry']) { $script:RetryErrors[[string]$r['Instance']] = [string]$r['Error'] }
                $script:KeyedUser = [string]$ho['user']
                Write-Step "`n$($script:KeyedUser) could not check $($script:RetryErrors.Count) instance(s) - retrying them as $rdpUser (fail-safe):" 'Yellow'
                $script:RetryErrors.Keys | ForEach-Object { Write-Step "  $_" 'Yellow'; Write-Step "    reason: $($script:RetryErrors[$_])" 'DarkGray' }
                [void](Connect-AsUser $cred)      # lets the email still be sent as your account
            }
            else {
                Write-Step "The check as $($cred.UserName) ended without handing back a result (see the newest PrePostCheck_*.log in $($Config.LogsFolder)). If it already emailed the report, running again here won't send a second copy." 'Yellow'
                $ans = Read-Host "Run it from this window instead ($($cred.UserName) first, then $rdpUser)? (Y/N)"
                if ($ans -notmatch '^[Yy]') { exit 1 }
                [void](Connect-AsUser $cred)
            }
        }
        else {
            # FAIL-SAFE: run-as not possible - use your account from this window, then the RDP user per instance
            Write-Step "Fail-safe: using $($cred.UserName) from this window (no new window), $rdpUser for instances it can't use." 'Yellow'
            if (-not (Connect-AsUser $cred)) {
                $ans = Read-Host "Continue with $rdpUser only? (Y/N)"
                if ($ans -notmatch '^[Yy]') { exit 1 }
            }
        }
    }
  }
  catch {
    # FAIL-SAFE: an unexpected error in the start-up steps never stops the check
    Write-Step "ERROR in the start-up steps: $($_.Exception.Message)" 'Red'
    if ($proc) {
        # the hidden window was started: let it finish, never run the check twice
        try { while (-not $proc.HasExited) { Start-Sleep -Seconds 2 } } catch { }
        Write-Step "The check as your account has finished - see its report / email and the newest PrePostCheck_*.log in $($Config.LogsFolder)." 'Yellow'
        Read-Host "`nPress Enter to close"; exit 1
    }
    if ($Phase -notin @('PRE', 'POST', 'HEALTH')) { Read-Host 'Press Enter to close'; exit 1 }
    if (-not $Ticket) { $Ticket = if ($Phase -eq 'HEALTH') { 'DAILY' } else { 'NO-TICKET' } }
    if ($BaselineFallback -eq 'Ask') { $BaselineFallback = 'No' }
    Write-Step "Fail-safe: continuing in this window as $(if ($script:ImpUser) { "$($script:ImpUser), then " })$env:USERDOMAIN\$env:USERNAME." 'Yellow'
  }
}

# =============================================================================
#  INNER: collect / store / compare / email
# =============================================================================
$stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
foreach ($key in @('SnapshotRoot', 'ReportsFolder', 'LogsFolder')) {
    try {
        if (-not (Test-Path $Config[$key])) { New-Item -ItemType Directory -Path $Config[$key] -Force | Out-Null }
        $probe = Join-Path $Config[$key] ('.write_test_' + $stamp); [System.IO.File]::WriteAllText($probe, 'x'); Remove-Item $probe -Force
    }
    catch {
        if ($key -eq 'SnapshotRoot' -and -not $script:RetryErrors) { Write-Step "ERROR: no write access to $($Config[$key]). Snapshots must be stored there - fix folder permissions." 'Red'; if (-not $Inner) { Read-Host 'Press Enter to close' }; exit 1 }
        $fallback = Join-Path $env:TEMP ('DBA_PrePostCheck\' + (Split-Path $Config[$key] -Leaf))
        try { New-Item -ItemType Directory -Path $fallback -Force | Out-Null } catch { }
        Write-Step "WARNING: no write access to $($Config[$key]) - using $fallback" 'Yellow'; $Config[$key] = $fallback
    }
}
$logFile = Join-Path $Config.LogsFolder "PrePostCheck_${Phase}_${Ticket}_$stamp.log"
try { Start-Transcript -Path $logFile -Append | Out-Null } catch { }
if (-not $script:RetryErrors) { try { Invoke-Cleanup } catch { Write-Step "Cleanup skipped: $($_.Exception.Message)" 'DarkGray' } }

$summary = @()
if ($script:HandOffRows) { $summary = @($script:HandOffRows) }
$handedOff = $false
$combinedFile = $null
$mailStatus = 'Not sent'
try {
    $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    Write-Step "Running as : $me"
    Write-Step "Phase      : $Phase    Ticket: $Ticket"
    $sqlText = [System.IO.File]::ReadAllText((Get-SqlFilePath))
    $sqlVersion = if ($sqlText -match '(?m)^--@version\s+(\S+)') { $Matches[1] } else { '(none)' }
    Write-Step "Version    : Invoke-PrePostCheck.ps1 $ToolVersion, HC_Snapshot.sql $sqlVersion"
    if ($sqlVersion -ne $ToolVersion) { Write-Step "WARNING: HC_Snapshot.sql is version $sqlVersion but Invoke-PrePostCheck.ps1 is $ToolVersion - copy both files together." 'Yellow' }
    $targets = Get-TargetInstances
    if (-not $targets) { throw 'No SQL Server instances found on this VM and ExtraInstances is empty.' }
    $allTargets = @($targets)
    if ($script:RetryErrors) { $targets = @($targets | Where-Object { $script:RetryErrors.ContainsKey([string]$_.Instance) }) }
    Write-Step (($targets | Format-Table Instance, Service, Status -AutoSize | Out-String).TrimEnd()) 'Gray'
    $ticketDir = Join-Path $Config.SnapshotRoot $Ticket
    if ($Phase -ne 'HEALTH' -and -not (Test-Path $ticketDir)) { New-Item -ItemType Directory -Path $ticketDir -Force | Out-Null }
    if ($Phase -eq 'HEALTH') { $Config.ReportTitle = $Config.HealthReportTitle }

    # Machine-level SSIS / SSRS / SSAS data (services + SSAS databases), added to every LOCAL instance's snapshot
    $machineBi = $null
    if (@($targets | Where-Object { $_.Service }).Count -gt 0) {
        try {
            Write-Step 'Collecting SSIS / SSRS / SSAS service and SSAS database info...'
            $ctx = $null
            try { if ($script:ImpIdentity -and -not $script:RetryErrors) { $ctx = $script:ImpIdentity.Impersonate() }; $machineBi = Get-MachineBiSnapshot }
            finally { if ($ctx) { $ctx.Undo() } }
        }
        catch { Write-Step "WARNING: SSIS/SSRS/SSAS collection failed: $($_.Exception.Message)" 'Yellow' }
    }

    $diffCols  = @('Section', 'Item', 'Attribute', 'Before', 'After', 'Note')
    $issueCols = @('severity', 'area', 'item', 'detail')
    $mailCandidates = @()      # instances with a usable Database Mail profile (local ones first)
    if ($script:HandOffMail) { $mailCandidates = @($script:HandOffMail) }

    # results of the original (RDP) window: services it started, AGs it failed back
    if ($Inner -and $FailbackFile -and (Test-Path -LiteralPath $FailbackFile)) {
        try {
            $prep = $Json.DeserializeObject([System.IO.File]::ReadAllText($FailbackFile))
            $toObj = { param($list) @($list | Where-Object { $_ } | ForEach-Object { New-Object psobject -Property $_ }) }
            if ($prep -is [System.Collections.IDictionary]) {
                $script:FailbackResults = & $toObj $prep['failback']; $script:ServiceStartResults = & $toObj $prep['services']
            }
            else { $script:FailbackResults = & $toObj $prep }
        }
        catch { Write-Step "WARNING: could not read the results of the original window: $($_.Exception.Message)" 'Yellow' }
    }

    # POST: fail the AGs back to the primaries recorded in this ticket's PRE and restore the replica modes,
    # BEFORE the POST snapshot. (A generic admin RDP account already did its own AGs before this window started.)
    if ($Phase -eq 'POST' -and ($Config.FailbackAGs -or $Config.RestoreAgModes) -and -not $script:RetryErrors) {
        try {
            $prior = @($script:FailbackResults)
            $todo = @(Get-FailbackTodo $allTargets $prior)
            $new = @()
            # hidden window: your account. Visible window running the whole check: the keyed-in account if there
            # is one (fail-safe), else this window's account - the generic-admin rule is applied inside.
            if ($todo.Count) { $new = @(Invoke-AgFailback $allTargets $todo -Impersonate:([bool]($script:ImpIdentity -and -not $Inner))) }
            $script:FailbackResults = @(Merge-FailbackResults $prior $new)
        }
        catch {
            Write-Step "WARNING: AG failback stopped: $($_.Exception.Message)" 'Yellow'
            $script:FailbackResults = @(Merge-FailbackResults $script:FailbackResults @([pscustomobject]@{ AG = '(all)'; 'PRE primary' = ''; 'PRE taken by' = ''; 'Run as' = $me; 'Primary before' = ''; Result = 'FAILED'; Detail = $_.Exception.Message; status = 'CRITICAL' }))
        }
    }

    foreach ($t in $targets) {
        $row = [ordered]@{ Instance = $t.Instance; ConnectedAs = ''; Outcome = ''; State = ''; Unexpected = ''; NewProblems = ''; Expected = ''; Baseline = ''; ShortHtml = ''; FullHtml = ''; BodyHtml = '' }
        Write-Step "`n--- $($t.Instance) ---" 'Green'
        if ($t.Status -notin @('Running', 'Listed')) {
            $row.Outcome = "SKIPPED - service $($t.Service) is $($t.Status)"; $row.State = 'FAILED'
            $row.ShortHtml = "<h1>$(Enc $t.Instance)</h1><div class='banner' style='background:#f8d7da'>$(Enc $row.Outcome)</div>"
            $row.FullHtml = $row.ShortHtml; $row.BodyHtml = $row.ShortHtml
            Write-Step $row.Outcome 'Red'; $summary += [pscustomobject]$row; continue
        }
        $conn = $null; $stage = 'connect'
        try {
            $oc = Open-SqlConnection $t.Instance -RequirePerms:([bool]$HandOff) -NoImpersonation:([bool]$script:RetryErrors)
            $conn = $oc.Connection; $row.ConnectedAs = $oc.As; $stage = 'collect'
            if ($script:RetryErrors -and $script:RetryErrors.ContainsKey([string]$t.Instance)) {
                $row.ConnectedAs = "$($oc.As) (fallback: $($script:KeyedUser) - $($script:RetryErrors[[string]$t.Instance]))"
            }
            Write-Step "Connected as   : $($oc.As)  [$($script:LastAccessInfo)]"
            $profileName = $null
            try { $profileName = Get-MailProfileName $conn }
            catch { Write-Step "WARNING: could not read Database Mail profiles on $($t.Instance): $($_.Exception.Message)" 'Yellow' }
            if (-not $profileName -and $Config.AutoSetupDbMail) {
                try {
                    $st = Get-DbMailState $conn
                    Write-Step "Database Mail on $($t.Instance): XPs $(if ($st.XpsOn) { 'enabled' } else { 'disabled' }), $($st.Profiles) profile(s), $($st.Usable) with an SMTP account" 'Yellow'
                    # 1) XPs off -> enable them (sp_configure + RECONFIGURE)
                    if (-not $st.XpsOn) { [void](Enable-DbMailXps $conn $t.Instance) }
                    # 2) no profile with an SMTP account -> run the Database Mail setup script
                    if ($st.Usable -eq 0) { [void](Invoke-DbMailSetup $conn $t.Instance) }
                    $profileName = Get-MailProfileName $conn
                    if ($profileName) { Write-Step "Database Mail profile now available: $profileName" 'Green' }
                    elseif (-not $script:DbMailNotes.Contains($t.Instance)) {
                        $st2 = Get-DbMailState $conn
                        $script:DbMailNotes[$t.Instance] = "still not usable after auto-setup (Database Mail XPs = $(if ($st2.XpsOn) { 1 } else { 0 }), profiles = $($st2.Profiles), with an SMTP account = $($st2.Usable))"
                        Write-Step "  $($script:DbMailNotes[$t.Instance])" 'Yellow'
                    }
                }
                catch {
                    Write-Step "WARNING: Database Mail auto-setup failed on $($t.Instance): $($_.Exception.Message)" 'Yellow'
                    $script:DbMailNotes[$t.Instance] = "auto-setup error: $($_.Exception.Message)"
                }
            }
            if ($profileName) { Write-Step "Database Mail  : profile '$profileName' ready on $($t.Instance)" 'DarkGray' }
            elseif (-not $Config.AutoSetupDbMail) { Write-Step "Database Mail  : not usable on $($t.Instance) and AutoSetupDbMail is off - db_mail_setup.sql not run." 'Yellow' }
            if ($profileName) { $mailCandidates += [pscustomobject]@{ Instance = $t.Instance; Profile = $profileName; Local = [bool]$t.Service } }
            else { Write-Step "Database Mail is not configured / enabled on $($t.Instance) - another instance will be used to send, if any." 'Yellow' }

            Write-Step 'Collecting snapshot...'
            try { $data = Get-Snapshot $conn $sqlText }
            catch {
                # FAIL-SAFE: a dropped connection / deadlock gets one more try on a new connection
                $firstErr = $_.Exception.Message
                if ($firstErr -match 'Timeout') { throw }
                Write-Step "Snapshot failed ($firstErr) - retrying once on a new connection..." 'Yellow'
                try { $conn.Dispose() } catch { }; $conn = $null
                Start-Sleep -Seconds 5
                $conn = (Open-SqlConnection $t.Instance -NoImpersonation:([bool]$script:RetryErrors)).Connection
                $data = Get-Snapshot $conn $sqlText
            }
            if ($machineBi -and $t.Service) {
                foreach ($k in @($machineBi.sections.Keys)) { $data.sections[$k] = $machineBi.sections[$k]; $data.columns[$k] = $machineBi.columns[$k] }
                if ($machineBi.issues.Count -gt 0) {
                    if (-not $data.sections.ContainsKey('issues')) {
                        $data.sections['issues'] = New-Object System.Collections.ArrayList
                        $data.columns['issues'] = @('severity', 'area', 'item', 'detail')
                    }
                    foreach ($i in $machineBi.issues) { [void]$data.sections['issues'].Add($i) }
                }
            }
            $snap = @{
                meta     = @{ instance = $t.Instance; phase = $Phase; ticket = $Ticket; taken_at = (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'); taken_by = $row.ConnectedAs; machine = $env:COMPUTERNAME
                              build = (Get-Val (@(Get-Rows $data 'instance') | Where-Object { (Get-Val $_ 'property_code') -eq 'build' } | Select-Object -First 1) 'value') }
                sections = $data.sections
                columns  = $data.columns
            }
            $safe = Get-SafeFileName $t.Instance
            $snapFile = Join-Path $ticketDir ("{0}_{1}_{2}.json" -f $safe, $Phase, $stamp)
            $snapNotSaved = $null
            if ($Phase -ne 'HEALTH') {
                $jsonText = ConvertTo-Json -InputObject (ConvertTo-PlainObject $snap) -Depth 20 -Compress
                try { [System.IO.File]::WriteAllText($snapFile, $jsonText, [System.Text.Encoding]::UTF8); Write-Step "Snapshot saved : $snapFile" }
                catch {
                    # Don't lose the check: save to this account's TEMP folder and say so in the report
                    $firstErr = $_.Exception.Message
                    try {
                        $tmpDir = Join-Path $env:TEMP ("DBA_PrePostCheck\Snapshots\" + $Ticket)
                        New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
                        $snapFile2 = Join-Path $tmpDir (Split-Path $snapFile -Leaf)
                        [System.IO.File]::WriteAllText($snapFile2, $jsonText, [System.Text.Encoding]::UTF8)
                        Write-Step "WARNING: no write access to $ticketDir as $($row.ConnectedAs) - snapshot saved to $snapFile2 instead. Copy it into $ticketDir before the POST run." 'Yellow'
                        $snapFile = "$snapFile2 (NOT in $ticketDir - copy it there before POST)"
                    }
                    catch {
                        $snapNotSaved = "snapshot could not be saved ($firstErr; TEMP: $($_.Exception.Message))"
                        Write-Step "ERROR: $snapNotSaved" 'Red'
                        $snapFile = "NOT SAVED - $snapNotSaved"
                    }
                }
            }
            $issues = @(Get-Rows $snap 'issues')
            $crit = @($issues | Where-Object { (Get-Val $_ 'severity') -eq 'CRITICAL' }).Count
            $warn = @($issues | Where-Object { (Get-Val $_ 'severity') -eq 'WARNING' }).Count
            $fullReport = [string](Get-FullReportHtml $snap)
            $bodyReport = [string](Get-FullReportHtml $snap -Exclude @('files'))   # email body: no data/log file list (it is in the report file)

            if ($Phase -eq 'HEALTH') {
                $color = if ($crit -gt 0) { '#f8d7da' } elseif ($warn -gt 0) { '#fff3cd' } else { '#d4edda' }
                $row.State = if ($crit -gt 0) { 'CRIT' } elseif ($warn -gt 0) { 'WARN' } else { 'OK' }
                $row.Outcome = if ($crit + $warn -gt 0) { "$crit critical, $warn warning(s)" } else { 'OK - no issues' }
                $row.ShortHtml = (@(
                    "<h1>$(Enc $t.Instance)</h1>"
                    "<div class='banner' style='background:$color'>$(Enc $row.Outcome)</div>"
                    "<div>Build: $(Enc $snap.meta.build)</div>"
                    "<h3>Needs attention ($($issues.Count))</h3>"
                    [string](ConvertTo-HtmlTable $issues $issueCols '' 'severity')
                ) -join '')
                $row.FullHtml = $row.ShortHtml + ($fullReport -replace '^<h3>Needs attention</h3>.*?(?=<h3>)', '')
                $row.BodyHtml = $row.ShortHtml + ($bodyReport -replace '^<h3>Needs attention</h3>.*?(?=<h3>)', '')
                Write-Step $row.Outcome $(if ($row.State -eq 'OK') { 'Green' } else { 'Yellow' })
            }
            elseif ($Phase -eq 'PRE') {
                $color = if ($crit -gt 0) { '#f8d7da' } elseif ($warn -gt 0) { '#fff3cd' } else { '#d4edda' }
                $row.Outcome = 'PRE CAPTURED'; $row.State = 'PRE'
                if ($snapNotSaved) { $row.Outcome = "FAILED: PRE checked but $snapNotSaved - run PRE again"; $row.State = 'FAILED'; $color = '#f8d7da' }
                $row.Expected = "$crit critical, $warn warning(s)"
                $row.ShortHtml = (@(
                    "<h1>$(Enc $t.Instance)</h1>"
                    $(if ($snapNotSaved) { "<div class='banner' style='background:#f8d7da'>$(Enc $row.Outcome)</div>" })
                    "<div class='banner' style='background:$color'>PRE snapshot captured. Current state: $crit critical, $warn warning(s) - these will NOT count as new problems in the POST check.</div>"
                    "<div>Build: $(Enc $snap.meta.build) &nbsp;|&nbsp; Snapshot: $(Enc $snapFile)</div>"
                    "<h3>Needs attention now ($($issues.Count))</h3>"
                    [string](ConvertTo-HtmlTable $issues $issueCols '' 'severity')
                ) -join '')
                $row.FullHtml = $row.ShortHtml + $fullReport
                $row.BodyHtml = $row.ShortHtml + $bodyReport
                Write-Step $row.Outcome $(if ($snapNotSaved) { 'Red' } else { 'Green' })
            }
            else {
                # ---- find the PRE baseline -------------------------------------------------
                # No PRE for this ticket: the latest PRE is used only if that was agreed before the run
                # (-BaselineFallback; asked in the visible window). Run directly (no -Inner): asked here.
                $preFile = $null
                $found = Find-PreSnapshot $t.Instance
                if ($found -and $found.SameTicket) { $preFile = $found.File }
                elseif ($found) {
                    $cm = Get-SnapshotMeta $found.File
                    $use = $BaselineFallback
                    if ($use -eq 'Ask') {
                        if ($Inner) { $use = 'No' }
                        else {
                            Write-Step "No PRE snapshot for ticket $Ticket on this instance." 'Yellow'
                            $ans = Read-Host ("Latest PRE is ticket {0}, taken {1} by {2}. Use it as the baseline? (Y/N)" -f $cm['ticket'], $cm['taken_at'], $cm['taken_by'])
                            $use = if ($ans -match '^[Yy]') { 'Yes' } else { 'No' }
                        }
                    }
                    if ($use -eq 'Yes') { $preFile = $found.File; Write-Step ("No PRE for ticket {0} - using the latest PRE (ticket {1}, taken {2} by {3}) as agreed." -f $Ticket, $cm['ticket'], $cm['taken_at'], $cm['taken_by']) 'Yellow' }
                    else { Write-Step ("No PRE for ticket {0} - the latest PRE (ticket {1}, taken {2}) is not used." -f $Ticket, $cm['ticket'], $cm['taken_at']) 'Yellow' }
                }
                $pre = $null; $preErr = ''
                if ($preFile) {
                    try {
                        $pre = $Json.DeserializeObject([System.IO.File]::ReadAllText($preFile.FullName))
                        if (-not $pre -or -not $pre['meta'] -or -not $pre['sections']) { throw 'the file is incomplete' }
                        $row.Baseline = "$($pre['meta']['ticket']) @ $($pre['meta']['taken_at'])"
                        Write-Step "Baseline (PRE) : $($preFile.FullName)"
                    }
                    catch {
                        $pre = $null
                        $preErr = "PRE file $($preFile.FullName) could not be read ($($_.Exception.Message))"
                        $row.Baseline = 'unreadable PRE file'
                        Write-Step "WARNING: $preErr - reported as NO BASELINE." 'Yellow'
                    }
                }

                if ($pre) {
                    $cmp = Compare-Snapshots $pre $snap
                    $nU = $cmp.Unexpected.Count; $nN = $cmp.NewProblems.Count; $nE = $cmp.Expected.Count
                    $row.Unexpected = $nU; $row.NewProblems = $nN; $row.Expected = $nE
                    $ok = ($nU + $nN) -eq 0
                    $row.Outcome = if ($ok) { 'SUCCESS - no differences' } else { 'DIFFERENCES FOUND' }
                    $row.State = if ($ok) { 'SUCCESS' } else { 'DIFF' }
                    $color = if ($ok) { '#d4edda' } else { '#f8d7da' }
                    $bannerText = if ($ok) { 'SUCCESS - no unexpected differences between PRE and POST, and no new problems.' }
                                  else { "DIFFERENCES FOUND - $nU unexpected difference(s), $nN new problem(s) after the change." }
                    $row.ShortHtml = (@(
                        "<h1>$(Enc $t.Instance)</h1>"
                        "<div class='banner' style='background:$color'>$(Enc $bannerText)</div>"
                        "<table><tr><th></th><th>PRE (before)</th><th>POST (after)</th></tr>"
                        "<tr><td>Ticket</td><td>$(Enc $pre['meta']['ticket'])</td><td>$(Enc $Ticket)</td></tr>"
                        "<tr><td>Taken</td><td>$(Enc $pre['meta']['taken_at'])</td><td>$(Enc $snap.meta.taken_at)</td></tr>"
                        "<tr><td>By</td><td>$(Enc $pre['meta']['taken_by'])</td><td>$(Enc $me)</td></tr>"
                        "<tr><td>Build</td><td>$(Enc $pre['meta']['build'])</td><td>$(Enc $snap.meta.build)</td></tr></table>"
                        "<h3>Unexpected differences ($nU)</h3>"
                        [string](ConvertTo-HtmlTable $cmp.Unexpected $diffCols 'background-color:#f8d7da')
                        "<h3>New problems after the change ($nN)</h3>"
                        [string](ConvertTo-HtmlTable $cmp.NewProblems $issueCols 'background-color:#f8d7da')
                        "<h3>Expected changes ($nE)</h3>"
                        [string](ConvertTo-HtmlTable $cmp.Expected $diffCols 'background-color:#eef3f8')
                        "<h3>Problems that already existed before the change ($($cmp.OldProblems.Count))</h3>"
                        [string](ConvertTo-HtmlTable $cmp.OldProblems $issueCols 'background-color:#fff3cd')
                    ) -join '')
                    $row.FullHtml = $row.ShortHtml + '<h2>Full POST report</h2>' + $fullReport
                    $row.BodyHtml = $row.ShortHtml + '<h2>Full POST report</h2>' + $bodyReport
                    Write-Step $row.Outcome $(if ($ok) { 'Green' } else { 'Red' })
                    if (-not $ok) { Write-Step (($cmp.Unexpected | Select-Object -First 25 | Format-Table Section, Item, Attribute, Before, After -AutoSize | Out-String -Width 220).TrimEnd()) 'Gray' }
                }
                else {
                    $row.Outcome = 'NO BASELINE - POST report only'; $row.State = 'NOBASE'
                    $row.ShortHtml = (@(
                        "<h1>$(Enc $t.Instance)</h1>"
                        "<div class='banner' style='background:#fff3cd'>NO BASELINE - $(if ($preErr) { Enc $preErr } else { 'no PRE snapshot found for this instance' }), so nothing could be compared. Current state: $crit critical, $warn warning(s).</div>"
                        "<h3>Needs attention now ($($issues.Count))</h3>"
                        [string](ConvertTo-HtmlTable $issues $issueCols '' 'severity')
                    ) -join '')
                    $row.FullHtml = $row.ShortHtml + $fullReport
                    $row.BodyHtml = $row.ShortHtml + $bodyReport
                    Write-Step $row.Outcome 'Yellow'
                }
            }
        }
        catch {
            $row.Outcome = 'FAILED: ' + $_.Exception.Message; $row.State = 'FAILED'
            if ($HandOff -and $stage -eq 'connect') {
                $row.State = 'RETRY'; $row.Outcome = $_.Exception.Message
                Write-Step "  Handing $($t.Instance) back to the RDP window - reason: $($_.Exception.Message)" 'Yellow'
            }
            if ($script:RetryErrors -and $stage -eq 'connect') { $row.Outcome = "FAILED: $($script:KeyedUser): $($script:RetryErrors[[string]$t.Instance]) | $($me): $($_.Exception.Message)" }
            $row.ShortHtml = "<h1>$(Enc $t.Instance)</h1><div class='banner' style='background:#f8d7da'>$(Enc $row.Outcome)</div>"
            $row.FullHtml = $row.ShortHtml; $row.BodyHtml = $row.ShortHtml
            if ($row.State -eq 'RETRY') { Write-Step "$($row.Outcome) -> will be retried as the RDP user" 'Yellow' } else { Write-Step $row.Outcome 'Red' }
            if ($row.State -ne 'RETRY' -and $_.Exception.Message -match 'Login failed') { Write-Step "  -> $me has no login on $($t.Instance). Use the account you use for SSMS." 'Yellow' }
        }
        finally { if ($conn) { $conn.Dispose() } }
        $summary += [pscustomobject]$row
    }

    # Run as your account (new window) and some instances failed: hand them to the original window
    $retryRows = @($summary | Where-Object { $_.State -eq 'RETRY' })
    if ($HandOff -and $retryRows.Count -gt 0) {
        $plain = { param($o) $h = @{}; foreach ($p in $o.PSObject.Properties) { $h[$p.Name] = if ($p.Value -is [bool]) { $p.Value } else { [string]$p.Value } }; $h }
        $payload = @{
            status = 'retry'; user = $me
            rows   = @($summary | Where-Object { $_.State -ne 'RETRY' } | ForEach-Object { & $plain $_ })
            retry  = @($retryRows | ForEach-Object { @{ Instance = [string]$_.Instance; Error = [string]$_.Outcome } })
            mail   = @($mailCandidates | ForEach-Object { & $plain $_ })
            failback = @($script:FailbackResults | ForEach-Object { & $plain $_ })
        }
        try {
            [System.IO.File]::WriteAllText($HandOff, (ConvertTo-Json -InputObject $payload -Depth 6 -Compress), [System.Text.Encoding]::UTF8)
            $handedOff = $true
            $summary = @($summary | Where-Object { $_.State -ne 'RETRY' })
            Write-Step "`n$($retryRows.Count) instance(s) could not be checked as $me - the original window retries them as the RDP user and sends the combined report." 'Yellow'
        }
        catch {
            # FAIL-SAFE: can't hand back - report those instances as failed and finish here
            Write-Step "WARNING: could not hand the instances back to the original window ($($_.Exception.Message)) - finishing the report here." 'Yellow'
            foreach ($r in $retryRows) { $r.State = 'FAILED'; $r.Outcome = "FAILED: $($r.Outcome)" }
        }
    }

    if (-not $handedOff) {
    # =========================================================================
    #  ONE COMBINED REPORT + ONE EMAIL FOR THE WHOLE VM
    # =========================================================================
    $states = @($summary | ForEach-Object { $_.State })
    $nFail  = @($states | Where-Object { $_ -eq 'FAILED' }).Count
    if ($Phase -eq 'HEALTH') {
        $nCrit = @($states | Where-Object { $_ -eq 'CRIT' }).Count; $nWarn = @($states | Where-Object { $_ -eq 'WARN' }).Count
        $tag = if ($nCrit + $nFail -gt 0) { 'CRITICAL' } elseif ($nWarn -gt 0) { 'WARNING' } else { 'OK' }
        $overall = "$tag - $($summary.Count) instance(s): $nCrit critical, $nWarn with warnings, $nFail failed"
        $overallColor = switch ($tag) { 'CRITICAL' { '#f8d7da' } 'WARNING' { '#fff3cd' } default { '#d4edda' } }
        $importance = if ($tag -eq 'CRITICAL') { 'High' } else { 'Normal' }
    }
    elseif ($Phase -eq 'PRE') {
        $overall = if ($nFail -gt 0) { "PRE CAPTURED - $nFail instance(s) FAILED" } else { 'PRE CAPTURED' }
        $overallColor = if ($nFail -gt 0) { '#f8d7da' } else { '#d4edda' }
        $tag = 'PRE CAPTURED'; $importance = if ($nFail -gt 0) { 'High' } else { 'Normal' }
    }
    elseif ($states -contains 'DIFF')   { $overall = 'DIFFERENCES FOUND - review before closing the change'; $overallColor = '#f8d7da'; $tag = 'POST DIFFERENCES'; $importance = 'High' }
    elseif ($states -contains 'NOBASE') { $overall = 'NO BASELINE for some instances - nothing to compare';  $overallColor = '#fff3cd'; $tag = 'POST NO BASELINE'; $importance = 'High' }
    elseif ($nFail -gt 0)               { $overall = "INCOMPLETE - $nFail instance(s) FAILED";               $overallColor = '#f8d7da'; $tag = 'POST INCOMPLETE';  $importance = 'High' }
    else                                { $overall = 'SUCCESS - no differences on any instance';             $overallColor = '#d4edda'; $tag = 'POST SUCCESS';     $importance = 'Normal' }

    $summaryCols = if ($Phase -in @('PRE', 'HEALTH')) { @('Instance', 'ConnectedAs', 'Outcome') } else { @('Instance', 'ConnectedAs', 'Outcome', 'Unexpected', 'NewProblems', 'Expected', 'Baseline') }
    $summaryRows = @($summary | ForEach-Object {
        $st = switch ($_.State) { 'DIFF' { 'CRITICAL' } 'FAILED' { 'CRITICAL' } 'CRIT' { 'CRITICAL' } 'NOBASE' { 'WARNING' } 'WARN' { 'WARNING' } default { '' } }
        $o = [ordered]@{ status = $st }; foreach ($c in $summaryCols) { $o[$c] = [string]$_.$c }; [pscustomobject]$o })
    $header = (@(
        "<h2>$(Enc $Config.ReportTitle) - $Phase - $(Enc $env:COMPUTERNAME)</h2>"
        "<div class='banner' style='background:$overallColor'>$(Enc $overall)</div>"
        "<div>Ticket: <b>$(Enc $Ticket)</b> &nbsp;|&nbsp; Run by: $(Enc $me) &nbsp;|&nbsp; $(Get-Date -Format 'yyyy-MM-dd HH:mm') &nbsp;|&nbsp; Instances: $($summary.Count)</div>"
        '<h3>Summary</h3>'
        [string](ConvertTo-HtmlTable $summaryRows $summaryCols '' 'status')
        $(if (@($script:ServiceStartResults).Count) { '<h3>Services started (running at PRE, stopped before the POST check)</h3>' + [string](ConvertTo-HtmlTable $script:ServiceStartResults @('Service', 'Instance', 'Before', 'Result', 'Detail') '' 'status') })
        $(if (@($script:FailbackResults | Where-Object { [string]$_.Action -ne 'Mode' }).Count) { '<h3>AG failback to the PRE primaries (before the POST snapshot)</h3>' + [string](ConvertTo-HtmlTable @($script:FailbackResults | Where-Object { [string]$_.Action -ne 'Mode' }) @('AG', 'PRE primary', 'Primary before', 'Result', 'Run as', 'PRE taken by', 'Detail') '' 'status') })
        $(if (@($script:FailbackResults | Where-Object { [string]$_.Action -eq 'Mode' }).Count) { '<h3>AG replica modes set back to PRE (commit mode / failover mode)</h3>' + [string](ConvertTo-HtmlTable @($script:FailbackResults | Where-Object { [string]$_.Action -eq 'Mode' }) @('AG', 'Replica', 'PRE setting', 'Before', 'Result', 'Run as', 'Detail') '' 'status') })
    ) -join '')
    $footer = "<p style='color:#888;font-size:11px;margin-top:24px'>Invoke-PrePostCheck.ps1 $(Enc $ToolVersion) &nbsp;|&nbsp; HC_Snapshot.sql $(Enc $sqlVersion) &nbsp;|&nbsp; $(Enc $env:COMPUTERNAME) &nbsp;|&nbsp; settings: $(Enc $(if ($script:SettingsUsed) { 'settings.psd1' } else { 'built-in defaults' }))</p>"
    $combinedHtml = [string]$HtmlHead + $header + (($summary | ForEach-Object { $_.FullHtml }) -join "<hr style='margin:30px 0'>") + $footer + '</body></html>'
    $combinedFile = Join-Path $Config.ReportsFolder ("{0}_{1}_{2}_{3}.html" -f (Get-SafeFileName $env:COMPUTERNAME), $Phase, $Ticket, (Get-Date -Format 'yyyyMMdd_HHmm'))
    try { [System.IO.File]::WriteAllText($combinedFile, $combinedHtml, [System.Text.Encoding]::UTF8) }
    catch {
        # FAIL-SAFE: never lose the report
        $alt = Join-Path $env:TEMP ('DBA_PrePostCheck\Reports\' + (Split-Path $combinedFile -Leaf))
        Write-Step "WARNING: could not write $combinedFile ($($_.Exception.Message)) - writing it to $alt" 'Yellow'
        try { New-Item -ItemType Directory -Path (Split-Path $alt) -Force | Out-Null } catch { }
        [System.IO.File]::WriteAllText($alt, $combinedHtml, [System.Text.Encoding]::UTF8)
        $combinedFile = $alt
    }
    Write-Step "`nCombined report: $combinedFile" 'Green'

    $subject = "[$tag] $($Config.ReportTitle) [$Ticket] - $env:COMPUTERNAME - $($summary.Count) instance(s)"
    # local instances first; each instance once
    $senders = @(); $seenSender = @{}
    foreach ($m in @($mailCandidates | Sort-Object @{ Expression = { -not ($_.Local -eq $true -or [string]$_.Local -eq 'True') } })) {
        if ($m -and $m.Instance -and -not $seenSender.ContainsKey([string]$m.Instance)) { $seenSender[[string]$m.Instance] = $true; $senders += $m }
    }
    if (-not $senders) {
        $mailStatus = 'Not sent - no instance with Database Mail'
        if (-not $Config.AutoSetupDbMail) { $mailStatus += ' (auto-setup is off: AutoSetupDbMail = $false)' }
        elseif ($script:DbMailNotes.Count -gt 0) { $mailStatus += ' (auto-setup: ' + (($script:DbMailNotes.Keys | ForEach-Object { "$_ - $($script:DbMailNotes[$_])" }) -join '; ') + ')' }
        Write-Step 'No instance has Database Mail configured/enabled - email not sent. Open the combined report instead.' 'Yellow'
    }
    else {
        $sendErrors = @(); $mailId = $null
        $shortHtml = [string]$HtmlHead + $header + (($summary | ForEach-Object { $_.ShortHtml }) -join "<hr style='margin:30px 0'>")
        foreach ($sender in $senders) {
            $c = $null; $mailId = $null
            try {
                $c = (Open-SqlConnection $sender.Instance).Connection
                $sizeBytes = (Get-Item -LiteralPath $combinedFile).Length
                $maxBytes = 0
                try { $maxBytes = [int64](Invoke-Scalar $c "SELECT CAST(paramvalue AS bigint) FROM msdb.dbo.sysmail_configuration WHERE paramname = N'MaxFileSize';") } catch { }
                $attach = $Config.AttachReport -and ($maxBytes -le 0 -or $sizeBytes -le $maxBytes)
                if ($Config.AttachReport -and -not $attach) { Write-Step ("Report is {0:N0} KB, above Database Mail MaxFileSize ({1:N0} KB) - sending it in the email body instead." -f ($sizeBytes / 1KB), ($maxBytes / 1KB)) 'Yellow' }
                $mailId = Find-QueuedMail $c $subject
                if ($mailId) {
                    $mailStatus = 'Queued already by this run (not sent again)'
                    Write-Step "This report was already queued (mailitem_id $mailId) - not sending it again." 'Yellow'
                }
                if ($attach -and -not $mailId) {
                    try {
                        $body = $shortHtml + "<p style='color:#555'>The full report for every instance is attached: $(Enc (Split-Path $combinedFile -Leaf))</p>" + $footer + '</body></html>'
                        $mailId = Send-DbMail $c $sender.Profile $subject $body $importance $combinedFile
                        $mailStatus = 'Queued with attachment'
                    }
                    catch {
                        # sp_send_dbmail can queue the email and still return an error - don't send a second copy then
                        $mailId = Find-QueuedMail $c $subject
                        if ($mailId) {
                            $mailStatus = 'Queued with attachment'
                            Write-Step "sp_send_dbmail reported: $($_.Exception.Message) - but the email was queued (mailitem_id $mailId), so it is not sent again." 'Yellow'
                        }
                        else {
                            Write-Step "Attachment not possible ($($_.Exception.Message)) - sending the full report in the email body instead." 'Yellow'
                            Write-Step '  (the SQL Server service account must be able to read the Reports folder on a local disk)' 'DarkGray'
                        }
                    }
                }
                if (-not $mailId) {
                    # report in the body - without the data/log file list, which stays in the report file on the VM
                    $bodyHtml = [string]$HtmlHead + $header + (($summary | ForEach-Object { if ($_.BodyHtml) { $_.BodyHtml } else { $_.ShortHtml } }) -join "<hr style='margin:30px 0'>") `
                              + "<p style='color:#555'>Data &amp; log file details are in the report file on $(Enc $env:COMPUTERNAME): $(Enc $combinedFile)</p>" + $footer + '</body></html>'
                    try { $mailId = Send-DbMail $c $sender.Profile $subject $bodyHtml $importance }
                    catch { $mailId = Find-QueuedMail $c $subject; if (-not $mailId) { throw } }
                    $mailStatus = 'Queued (report in body, file list in the report file)'
                }
            }
            catch {
                $msg = if ($_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
                $sendErrors += "$($sender.Instance): $msg"
                Write-Step "WARNING: email could not be sent via $($sender.Instance) - $msg$(if ($senders.Count -gt 1) { ' - trying the next instance with Database Mail' })" 'Yellow'
                if ($c) { try { $c.Dispose() } catch { } }
                $mailId = $null; continue
            }
            Write-Step "Email queued   : mailitem_id $mailId via $($sender.Instance) / profile '$($sender.Profile)'" 'Green'
            # delivery check: information only - a failure here never re-sends the email
            try {
                Write-Step "Waiting $($Config.MailCheckDelaySec)s to check Database Mail delivery..."
                Start-Sleep -Seconds $Config.MailCheckDelaySec
                $q = @"
SELECT a.sent_status + CASE WHEN a.sent_status = 'failed'
       THEN ' - ' + ISNULL((SELECT TOP (1) LEFT(l.description, 200) FROM msdb.dbo.sysmail_event_log l WHERE l.mailitem_id = a.mailitem_id ORDER BY l.log_id DESC), '') ELSE '' END
FROM msdb.dbo.sysmail_allitems AS a WHERE a.mailitem_id = @id;
"@
                $st = Invoke-Scalar $c $q @{ '@id' = $mailId }
                $mailStatus = "$mailStatus - " + $(if ($null -eq $st -or $st -is [DBNull]) { 'status not found' } else { [string]$st })
            }
            catch { $mailStatus = "$mailStatus - delivery status not checked ($($_.Exception.Message))" }
            finally { if ($c) { try { $c.Dispose() } catch { } } }
            break
        }
        if (-not $mailId) { $mailStatus = 'Send failed: ' + ($sendErrors -join ' | ') }
    }
    }   # end if (-not $handedOff)
}
catch { Write-Step ('ERROR: ' + $_.Exception.Message) 'Red' }
finally {
    if ($HandOff -and -not $handedOff) {
        $donePayload = @{ status = 'done'; report = [string]$combinedFile; mail = [string]$mailStatus }
        try { [System.IO.File]::WriteAllText($HandOff, (ConvertTo-Json -InputObject $donePayload -Compress), [System.Text.Encoding]::UTF8) } catch { }
    }
    if ($handedOff) {
        Write-Step 'Handing over to the original window...' 'Yellow'
        try { Stop-Transcript | Out-Null } catch { }
        Start-Sleep -Seconds 3
    }
    else {
    Write-Step "`n=== SUMMARY ($Phase / $Ticket) ===" 'Green'
    if ($summary) { Write-Step (($summary | Format-Table Instance, ConnectedAs, Outcome, Unexpected, NewProblems, Expected, Baseline -AutoSize -Wrap | Out-String -Width 250).TrimEnd()) 'Gray' }
    Write-Step "Email     : $mailStatus"
    Write-Step "Snapshots : $(Join-Path $Config.SnapshotRoot $Ticket)"
    Write-Step "Reports   : $($Config.ReportsFolder)"
    Write-Step "Report    : $combinedFile"
    # No email sent: open the combined report in the browser (the hidden run-as window leaves this to the visible one)
    if (-not $HandOff -and $combinedFile -and ($mailStatus -notlike 'Queued*') -and (Test-Path -LiteralPath $combinedFile)) {
        Write-Step 'Opening the combined report...' 'Yellow'
        try { Invoke-Item -LiteralPath $combinedFile } catch { Write-Step "Could not open it: $($_.Exception.Message)" 'Yellow' }
    }
    Write-Step "Log       : $logFile"
    try { Stop-Transcript | Out-Null } catch { }
    if (-not $Inner) { Read-Host "`nPress Enter to close" }
    }
}
