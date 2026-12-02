/*******************************************************************************
 File    : HealthPerfCheck_SSMS.sql   (automation/perf-check-reports)
 Purpose : The same health & performance check as the email reports, shown as
           result grids in SSMS: one grid per report section, in report order,
           each grid's first column naming the section. The last grid (RESULT)
           is the instance's status: OK / WARNING / CRITICAL / SKIPPED.

 Run     : in SSMS, on one instance or on a Registered Servers group (each
           instance's grids are returned separately; for a group, set
           Tools > Options > Query Results > SQL Server > Multiserver Results >
           Merge results = False).
           Results to Grid (Ctrl+D). With the defaults it runs about 6-7 minutes
           (health check + a 5-minute performance window); @NoPerf = 1 for the
           health check only (seconds).
 Needs   : HealthPerfCheck_AgentJob.sql PART 1 on the instance (the procedure in
           DBAdmin), sysadmin. Nothing is saved, no email is sent, no job is
           touched. During the window 'blocked process threshold' and the XE
           session DBA_PerfCheckJob are set and put back at the end, exactly as
           in the scheduled run.
*******************************************************************************/
SET NOCOUNT ON;

DECLARE @SampleSec    int = 30,     -- seconds between samples
        @DurationMin  int = 5,      -- length of the performance window
        @NoPerf       bit = 0,      -- 1 = health check only, no performance window
        @PrimaryOnly  bit = 1;      -- 1 = as in the email: secondary-only instances are skipped,
                                    --     and only the AGs this instance is primary for are shown
                                    -- 0 = check this instance in full whatever its AG role

-- grid mode: the procedure returns every report table as a result grid
IF OBJECT_ID('tempdb..#DBA_PerfCheck_Grid') IS NOT NULL DROP TABLE #DBA_PerfCheck_Grid;
CREATE TABLE #DBA_PerfCheck_Grid (on_ bit);

EXEC DBAdmin.dbo.usp_DBA_HealthPerfCheck
     @SampleSec   = @SampleSec,
     @DurationMin = @DurationMin,
     @NoPerf      = @NoPerf,
     @PrimaryOnly = @PrimaryOnly,
     @SendEmail   = 0,
     @SaveToTable = 0,
     @Label       = N'SSMS';

DROP TABLE #DBA_PerfCheck_Grid;
