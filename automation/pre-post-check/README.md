# One-click PRE / POST change check

> **Files:** `Run-PrePostCheck.bat` (double-click), `Invoke-PrePostCheck.ps1`, `HC_Snapshot.sql`, and your own `settings.psd1` (recipients, mail profile, ...; start from `settings.example.psd1`). Keep them together in a folder on the VM, for example `C:\DBA\PrePostCheck`. Always copy `Invoke-PrePostCheck.ps1` and `HC_Snapshot.sql` together: both carry a version number, shown in the report and email footer, and the run warns if they differ.

More documents in [`docs/`](docs/):

- [Leadership overview](docs/Leadership-Overview.md): what the tool does and why, what leadership gets, controls, benefits and next steps.
- [SOP and technical guide](docs/SOP-Technical-Guide.md): the team's standard procedure, KT and how-to, with prompts, results, troubleshooting and a code map.

Double-click `Run-PrePostCheck.bat` and choose:

| # | Choice | What it does |
|---|---|---|
| 1 | **PRE** | Snapshot before a change, stored on the VM and emailed |
| 2 | **POST** | Snapshot after the change, compared with PRE, emailed as SUCCESS or DIFFERENCES |
| 3 | **HEALTH** | Health check only: one combined report with a `[CRITICAL]`, `[WARNING]` or `[OK]` subject. Nothing is stored for comparison |

Every run also deletes old snapshots, reports and logs (see [Cleanup](#cleanup)).

Before a change (patching, CU, in-place upgrade, failover test, config change), run it with **PRE**. After the change, run it with **POST**. It checks **every SQL instance on the VM**:

- **PRE** collects a full health-check snapshot, **stores it on the VM** as JSON, and emails a *PRE captured* report, which gives the team a baseline.
- **POST** collects the same snapshot, **compares it with the stored PRE**, and emails one of:
  - 🟢 **`[POST SUCCESS]`**: no unexpected differences and no new problems. Expected changes such as the new build/CU are listed for the record.
  - 🔴 **`[POST DIFFERENCES]`**: a *before → after* table of every unexpected difference, plus any problems that are new since PRE. Sent with high importance.
  - 🟡 **`[POST NO BASELINE]`**: no PRE snapshot was found, so it sends the POST report only.

**One report and one email per VM.** All instances on the VM go into a single HTML file, `Reports\<VM>_<PRE|POST>_<ticket>_<time>.html`. It opens with a summary table (one row per instance), followed by each instance's section. A single email is sent through the first instance that has working Database Mail, local instances first:
- The email is always sent **from `noreply@company.com`** (`FromAddress` in `settings.psd1`), never from the Database Mail profile's own address.
- The **email body** has the summary plus each instance's differences / new problems.
- The **full combined report is attached**. If it can't be attached, because it's bigger than Database Mail's `MaxFileSize` or the SQL Server service account can't read the `Reports` folder, the report goes in the email body instead, **without the data / log file list**, which stays in the report file on the VM (its path is given in the email).
- If Database Mail isn't usable on an instance, the script fixes it there and checks again:
  1. **Database Mail XPs off** → it runs `sp_configure 'Database Mail XPs', 1` + `RECONFIGURE`. `show advanced options` is turned on only for this step and put back afterwards if it was off.
  2. **No mail profile with an SMTP account** (none at all, or a profile with no account / no SMTP server) → it runs **`db_mail_setup.sql`** (your setup script, kept next to the `.ps1`). Its batches are split on `GO` and its `PRINT` messages go to the console and log. SQLCMD-mode lines (`:setvar`, `:r`, `:connect`) aren't supported.

  Both steps need sysadmin. If either one fails, the run carries on and the reason is shown on the `Email :` line of the summary. Turn this off with `AutoSetupDbMail = $false` in `settings.psd1`.
- If no instance has Database Mail, no email is sent and the combined report opens in your browser.

Snapshots (JSON) and reports stay on the VM as evidence. The report and email don't list **Agent jobs, logins or server role members**, to keep them short. These are still **compared**, so a job left disabled or a login change still shows up under *Unexpected differences*. Set `AttachReport = $false` in `settings.psd1` to always put the report in the body.

## Files

| File | Purpose |
|---|---|
| `Run-PrePostCheck.bat` | Double-click this. Starts the Secondary Logon service if needed, then runs the PowerShell script. |
| `Invoke-PrePostCheck.ps1` | Menu, credentials, run-as with fail-safe, snapshots, PRE/POST comparison, combined report, Database Mail and cleanup. Holds the default settings. |
| `settings.psd1` | *Your settings* for this VM (recipients, mail profile, extra instances, tolerances). Overrides the defaults in the script. Not in the repo, so copying in a newer script never overwrites it. |
| `settings.example.psd1` | Every setting with its default and a short note. Copy it to `settings.psd1` to start. |
| `HC_Snapshot.sql` | All the checks, run on every instance. |
| `db_mail_setup.sql` | *Optional, your own file.* Run automatically on an instance where Database Mail is disabled or not configured. |

Folders that are created automatically: `Snapshots\<ticket>\` (JSON), `Reports\` (HTML) and `Logs\`.

## Set up once per VM

1. Copy the folder to a place **your own account can read and write**, for example `C:\DBA\PrePostCheck`. Snapshots must be writable there.
2. Copy `settings.example.psd1` to `settings.psd1` and set `Recipients` and your usual `MailProfile`. Optionally adjust the tolerances (below), and list instances on other VMs (for example AG replicas) in `ExtraInstances = @('SQLVM2', 'SQLVM3\INST2')`. You can delete the lines you don't change; they use the defaults. The window shows which settings file was used, and warns while `Recipients` is still the example address.

**Updating a VM to a newer version:** copy the new `Invoke-PrePostCheck.ps1` and `HC_Snapshot.sql` over the old ones. Leave `settings.psd1` as it is.

**First time with `settings.psd1`** (the old script had the settings in its `$Config` block): before replacing the script, open the old one and copy the values you changed (`Recipients`, `MailProfile`, `ExtraInstances`, ...) into `settings.psd1`. Don't edit `$Config` in the script any more: a change there is lost with the next update.

## Run it

1. RDP in with the generic admin account and double-click `Run-PrePostCheck.bat`.
2. Choose `1` PRE, `2` POST or `3` HEALTH, then enter the **change ticket**. The ticket is how PRE and POST get paired, so use the same one for both runs.
3. Enter **your** Windows account at the credential prompt, the same one you use for SSMS "Run as different user". **This is always the first choice.**
   - The `.bat` (and the script) start the **Secondary Logon** service if it's stopped or disabled (UAC prompt if the window isn't elevated). The check then runs **as your account** in a **hidden** window, and its progress, summary and result are shown in the window you started from, so you only work in **one window**. A console window may flash for a moment when it starts.
   - **Fail-safe, per instance:** if your account can't log in to an instance, or has no `VIEW SERVER STATE` there, that instance is handed back to the original window and retried as the **logged-in RDP account**. Everything still ends up in one combined report and one email. If both accounts fail, the instance shows *FAILED* with both errors.
   - **Fail-safe, run-as:** if the new window can't start at all (Secondary Logon won't start, or the logon is refused), the script uses your account from the original window instead, still before the RDP account.
   - The summary, report and email have a **ConnectedAs** column, so you can see which account checked each instance.
   - Cancel at the prompt runs it as the RDP account only.
4. Read the summary in the window and check your mailbox.

**When to run POST:** after services are up and the **AG databases are SYNCHRONIZED** again. If they're still catching up, the check will rightly report it as a difference. Also resume any jobs you paused, otherwise jobs left disabled will show up as differences.

If POST finds no PRE for that ticket on some instances, it asks you **once, right after you enter the ticket** (before the check starts): it lists those instances with their **latest PRE** (ticket, time, user) and asks whether to use them as the baseline. *N*, or no older PRE at all, sends those instances' POST report as *NO BASELINE*. Nothing else asks for input once the check has started.

## AG failback in POST

When the PRE of the same ticket recorded Always On AGs, **POST first fails every AG back to the replica that was primary at PRE**, then takes the POST snapshot. Nothing happens when there are no AGs, or when every AG is already on its PRE primary. That makes it safe to run POST on every VM of the cluster.

- **Account:**
  - **Individual accounts** (yours through Secondary Logon, or a colleague's) fail back **every AG** in this ticket's PRE, whoever took the PRE.
  - **The generic admin account** (listed in `SharedAdminAccounts`, default `admin.partner.db`) fails back **only the AGs whose PRE it captured itself**. The PRE file records who took it. It does this in the visible window **before** the hidden window starts, so every failover happens before any POST snapshot. Your account then handles the remaining AGs, including any the admin account couldn't do.
  - If the hidden window can't start, the fail-safe uses the account you keyed in, so every AG is still allowed. If no account was keyed in, only the admin rule applies. Other AGs are *SKIPPED* with the reason.
- **The failover:** for each AG it connects to the **PRE primary** and runs a **planned failover without data loss** there (`ALTER AVAILABILITY GROUP … FAILOVER`), never a forced one. The PRE primary must be in synchronous-commit mode. The script waits up to `FailbackSyncWaitMin` (10 min) for it to be SYNCHRONIZED. After the failover, it confirms the replica is primary and waits up to `FailbackResyncWaitMin` (10 min) for every database copy to resynchronize.
- **Skipped and reported:**
  - the PRE primary is asynchronous-commit, not synchronized in time, or can't be reached
  - distributed and read-scale AGs
  - no PRE taken under this ticket: the "latest PRE" fallback is never used for a failover
- **Report:** an *AG failback* table at the top of the report and email lists each AG, its PRE primary, the primary before, and the result (*FAILED BACK*, *ALREADY ON PRE PRIMARY*, *SKIPPED*, *FAILED* or *DRY RUN*). If an AG couldn't be failed back, the POST comparison shows it as a difference.
- **Settings:** `FailbackAGs = $false` in `settings.psd1` turns it off. `FailbackDryRun = $true` only shows what would be failed back.

The account that fails over needs `ALTER AVAILABILITY GROUP` (or sysadmin) on every replica, and must be able to connect from this VM to the other replicas' SQL instances.

### Replica modes back to PRE

Right after the failback, POST sets every replica's **commit mode** (synchronous / asynchronous) and **failover mode** (automatic / manual) back to what this ticket's PRE recorded. A typical case: a DR replica switched to synchronous commit so it could take over during the change goes back to asynchronous.

- It runs on the PRE primary, and only once the AG is back on it. If the AG is still on another replica (failback skipped or failed), the modes are left alone and the report says so. Setting a replica that is still primary to asynchronous would make every secondary asynchronous and block the failback. Run POST again after failing back.
- The changes are made in a valid order: automatic to manual failover first, then the commit mode, then manual to automatic failover.
- Same account rules as the failback. `FailbackDryRun = $true` shows what would change. `RestoreAgModes = $false` turns it off.
- The report gets an *AG replica modes set back to PRE* table: replica, PRE setting, setting before, result (*RESTORED*, *SKIPPED*, *FAILED* or *DRY RUN*).

## Starting services in POST

Before anything else, POST starts the SQL-related Windows services **of this VM** that this ticket's PRE saw **running** and that are stopped now: SQL Server, SQL Server Agent, Full-Text, SSIS, SSRS / Power BI Report Server, SSAS and SQL Browser. SQL Server engines start first and SQL Agent last.

- A service that was already stopped at PRE stays stopped.
- Skipped with the reason: startup type *Disabled*, failover cluster instances (the cluster manages them), services not found on the VM.
- It runs in the visible window as the RDP account, because starting services needs local admin on the VM. Services on other VMs (`ExtraInstances`) are not touched.
- Each service gets up to `StartServicesWaitSec` (120 s) to reach *Running*.
- The report gets a *Services started* table. `StartServicesDryRun = $true` shows what would be started. `StartServices = $false` turns it off.

## What is compared

| Area | Compared | Treated as expected (listed, not a failure) |
|---|---|---|
| Instance | edition, collation, FCI/HADR, active node, CPUs, memory, memory model. **SQL Server uptime and Windows uptime** are shown side by side (not compared) | build, CU, KB, product level, SQL start time, Windows boot time |
| Services | status, startup type, service account, IFI | last start time |
| sp_configure / trace flags | every value, global flags added or removed | |
| Databases | state, user access, recovery model, compat level, owner, read-only, page verify, RCSI, snapshot isolation, TDE, broker, trustworthy, Query Store, AG name/role/sync state | size changes within tolerance |
| Always On | each replica's role, **primary replica**, commit/failover mode, connected, health, readable, endpoint, backup priority, listeners; **listener IPs**: static or **DHCP**, subnet mask, network subnet, IP state, port (DNN listeners don't appear here); each DB's role, sync state, health and suspended flag on every replica. The report shows the AGs like the SSMS AG dashboard: one line per AG with its primary and secondary replicas and which one this instance is, then each AG's replicas with the primary first (highlighted), role, commit and failover mode, synchronization and connected state. | |
| Cluster | quorum type/state, member type/state, votes | |
| Disks / files | disk size, file paths, type, state, growth, max size | free space and size changes within tolerance |
| Jobs / security / objects | job enabled/owner/category; logins (type, disabled, default DB); server role members; linked servers; endpoints; certificates; XE sessions | |
| SSIS | SSIS service state; SSISDB catalog settings; projects (package count, version, deployed by); environments (variable count). Failed package executions in the last 24 h are reported as problems | catalog `SCHEMA_BUILD` / `SCHEMA_VERSION` |
| SSRS | Reporting Services / Power BI Report Server service; for each report server database on the instance: counts of folders, reports, data sources, datasets and schedules; each subscription (report, owner, enabled, failing). Failing subscriptions and failed report executions (24 h) are reported as problems | |
| SSAS | Analysis Services service; whether the instance can be queried; each database (compatibility level, type) | SSAS version, database `date_modified` |
| Problems | issues that exist **after but not before** = new problems | issues already present at PRE are listed separately |

**Tolerances**, set in `settings.psd1`:
- File/DB size changes are flagged only above **10 % and 512 MB** (`FileSizeDriftPct`, `FileSizeDriftMinMB`).
- Disk free-space changes are flagged only above **5 % of the disk** (`DiskFreeDriftPct`).

Last-backup *times*, log usage %, queue sizes and CPU are not compared, because they always move. A change of AG primary is **flagged on purpose**, so you'll notice if a failback was missed.

## Command line (optional)

```bat
Run-PrePostCheck.bat -Phase HEALTH
```

```powershell
.\Invoke-PrePostCheck.ps1 -Phase PRE  -Ticket CHG0012345
.\Invoke-PrePostCheck.ps1 -Phase POST -Ticket CHG0012345 -UseCurrentUser
.\Invoke-PrePostCheck.ps1 -Phase POST -Ticket CHG0012345 -Instances 'SQLVM1','SQLVM1\INST2'
```

## Permissions and troubleshooting

Your account needs `VIEW SERVER STATE`, read access to `msdb`, and `DatabaseMailUserRole` (or sysadmin) on every instance. Both your account and the RDP account need write access to the folder (snapshots, reports and logs are written by whichever account checks the instance). The script grants both accounts Modify on the folder at the start of each run (`icacls`, inherited by all subfolders). If that isn't allowed, a snapshot it can't save goes to that account's `%TEMP%\DBA_PrePostCheck\Snapshots\<ticket>` and the report says so; copy it into `Snapshots\<ticket>` before the POST run.
For the SSIS / SSRS / SSAS sections it also needs:
- **SSIS:** read access to `SSISDB` (sysadmin, or `ssis_admin`). Otherwise the section is skipped and a warning is added.
- **SSRS:** read access to the report server database (for example `ReportServer`). It must be on the same instance; a remote report server catalog isn't seen.
- **SSAS:** SSAS server administrator rights, and the **MSOLAP OLE DB provider** on the VM (installed with SSAS / SSMS). If either is missing, the SSAS service state is still captured and a warning explains why the databases couldn't be read.
- SSIS/SSRS/SSAS **services** are read from the VM itself, so they're only captured for instances discovered on this VM, not for `ExtraInstances` entries.

### Troubleshooting

| Symptom | Fix |
|---|---|
| "Could not start … directory name is invalid" | Your account can't read the folder. Move the files to a folder your account can read and write, for example `C:\DBA\PrePostCheck`. |
| "The user name or password is incorrect" / "logon failure" | Wrong password, a locked account, or the account isn't allowed to log on to the VM. Enter it as `DOMAIN\user`. |
| `Login failed for user …` | That account has no SQL login on the instance. Use the account you use for SSMS. |
| "No Database Mail profile" | See the Database Mail notes above (`db_mail_setup.sql`), or set `MailProfile`. |
| Email status `unsent` | Still in the queue. Check later with `SELECT TOP 5 * FROM msdb.dbo.sysmail_allitems ORDER BY mailitem_id DESC`. |
| Email status `failed` | The reason is shown in the summary. The full detail is in `msdb.dbo.sysmail_event_log`, usually an SMTP or relay problem. |
| Execution policy error despite `-ExecutionPolicy Bypass` | Group Policy enforces signing. Sign the script, or ask for an exception for the folder. If the files were downloaded, run `Unblock-File .\*.ps1` once. |
| Window closes immediately | Run `Run-PrePostCheck.bat` from a `cmd` window to see the error. The log is in `Logs\`. |

## Fail-safes

The run is built so that a problem is reported, not fatal. Nothing is ever forced or run twice.

| If this fails | The run does this |
|---|---|
| A start-up step in the visible window (prompts, run-as launch) | Continues in the same window with your keyed-in account, then the RDP account. If the hidden window already started, it waits for it and never runs the check a second time. |
| One part of `HC_Snapshot.sql` (no permission on error log, msdb, disks, AG / cluster DMVs, trace flags, services, certificates) | That part is skipped and a *not checked* warning with the SQL error is added. The rest of the snapshot is kept. |
| The snapshot query as a whole (dropped connection, deadlock) | Retried once on a new connection (not after a timeout). If it fails again, that instance is reported as FAILED and the others continue. |
| Saving a snapshot to `Snapshots\` | Saved to `%TEMP%\DBA_PrePostCheck\Snapshots\<ticket>`. If that also fails, a PRE is reported as FAILED (so nobody relies on it) and the report is still sent. |
| Reading the PRE file in POST (damaged or incomplete) | That instance is reported as NO BASELINE with the reason, not as a failure. |
| Writing the combined report to `Reports\` | Written to `%TEMP%\DBA_PrePostCheck\Reports\`. |
| Sending the email from one instance | Tries every other instance with Database Mail on this VM, local ones first. An email that was queued is never sent again. A failed delivery check doesn't count as a failed send. |
| Handing instances back from the hidden window | Those instances are reported as FAILED and the hidden window finishes and sends the report itself. |
| AG failback | Each AG is handled on its own. Anything not safe is SKIPPED with the reason (see *AG failback in POST*). |

Things the script cannot fix by itself are listed in the report and the email: a server that is down, an account without a login, no Database Mail anywhere on the VM, or a Group Policy that blocks PowerShell.

## Cleanup

Every run first deletes files older than **48 hours** from `Reports\` and `Logs\`, and from `Snapshots\` once a ticket has its **POST**. A PRE still waiting for its POST is kept for **7 days**, so a change done later can still be compared. Change this with `CleanupHours` (`0` turns it off) and `KeepPreWithoutPostDays` in `settings.psd1`.

There is no separate CLEANUP option. If a Task Scheduler job runs `Run-PrePostCheck.bat -Phase CLEANUP`, remove it: it now stops with a message.
