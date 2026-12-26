# Settings for Invoke-PrePostCheck.ps1
# 1. Copy this file to settings.psd1 in the same folder (next to Invoke-PrePostCheck.ps1).
# 2. Change the values you need. You can delete the lines you don't change: they use the
#    default shown here.
# settings.psd1 is not in the repo, so copying in a newer version of the script keeps your values.
# Paths can be relative to this folder. A setting name the script doesn't know is reported.
@{
    # --- Email -----------------------------------------------------------------------
    Recipients             = 'dba-team@yourcompany.com'   # ; separated
    CopyRecipients         = ''
    FromAddress            = 'noreply@company.com'        # always the sender of the email
    ReplyTo                = ''
    MailProfile            = 'DBA_Mail'         # preferred; else the default / only profile on the instance
    AttachReport           = $true              # attach the combined HTML report (falls back to the email body)
    MailCheckDelaySec      = 20
    AutoSetupDbMail        = $true              # XPs off -> enable them; no profile with an SMTP account -> run DbMailSetupFile
    DbMailSetupFile        = 'db_mail_setup.sql'
    ReportTitle            = 'SQL Server Change Check'
    HealthReportTitle      = 'SQL Server Health Check'

    # --- Which instances ---------------------------------------------------------------
    IncludeLocalInstances  = $true
    ExtraInstances         = @()                # e.g. @('SQLVM2', 'SQLVM3\INST2', 'SQLVM4,14330')

    # --- Comparison tolerances ---------------------------------------------------------
    FileSizeDriftPct       = 10                 # flag file / DB size change above this % ...
    FileSizeDriftMinMB     = 512                # ... and above this many MB
    DiskFreeDriftPct       = 5                  # flag disk free-space change above this % of the disk size

    # --- Connections -------------------------------------------------------------------
    ConnectTimeoutSec      = 15
    QueryTimeoutSec        = 900
    Encrypt                = $false

    # --- Files on this VM --------------------------------------------------------------
    SnapshotRoot           = 'Snapshots'
    ReportsFolder          = 'Reports'
    LogsFolder             = 'Logs'
    CleanupHours           = 48                 # every run deletes Reports / Logs / finished Snapshots older than this (0 = off)
    KeepPreWithoutPostDays = 7                  # a PRE still waiting for its POST is kept this long

    # --- AG failback in POST -----------------------------------------------------------
    FailbackAGs            = $true              # before the POST snapshot, fail each AG back to the primary in this ticket's PRE
    FailbackDryRun         = $false             # $true = only show which AGs would be failed back, change nothing
    FailbackSyncWaitMin    = 10                 # wait up to this long for the PRE primary to be SYNCHRONIZED
    FailbackResyncWaitMin  = 10                 # after the failover, wait up to this long for the AG to resynchronize
    SharedAdminAccounts    = @('admin.partner.db', 'partner.admin.db')   # generic (shared RDP) accounts: fail back only AGs whose PRE they captured
    RestoreAgModes         = $true              # after the failback, set each replica's commit / failover mode back to PRE (FailbackDryRun applies)

    # --- Start services in POST --------------------------------------------------------
    StartServices          = $true              # start this VM's SQL / Agent / SSIS / SSRS / SSAS services that were running at PRE and are stopped
    StartServicesDryRun    = $false             # $true = only show which services would be started
    StartServicesWaitSec   = 120                # wait up to this long for each service to reach Running
}
