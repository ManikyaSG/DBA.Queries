# =====================================================================
#  Shared helpers. Dot-sourced by every numbered script.
# =====================================================================
$ErrorActionPreference = 'Stop'
. "$PSScriptRoot\LabConfig.ps1"

$Lab.VMPath   = Join-Path $Lab.LabRoot 'VMs'
$Lab.DiskPath = Join-Path $Lab.LabRoot 'Disks'
$Lab.LogPath  = Join-Path $Lab.LabRoot 'Logs'
$Lab.BaseVhdx = Join-Path $Lab.DiskPath 'WS-Base.vhdx'
$Lab.DomainFqdnAdmin = "$($Lab.DomainNetbios)\Administrator"
$Lab.SqlServiceUpn   = "$($Lab.DomainNetbios)\$($Lab.SqlServiceAccount)"

function Assert-LabAdmin {
    $p = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
    if (-not $p.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
        throw 'Run this script from an elevated PowerShell window (Run as administrator).'
    }
}

function Start-LabLog([string]$ScriptName) {
    New-Item -ItemType Directory -Path $Lab.LogPath -Force | Out-Null
    $log = Join-Path $Lab.LogPath ("{0}_{1:yyyyMMdd_HHmmss}.log" -f $ScriptName, (Get-Date))
    Start-Transcript -Path $log -Append | Out-Null
}

function Write-LabStep([string]$Message) {
    Write-Host ("`n[{0:HH:mm:ss}] ==> {1}" -f (Get-Date), $Message) -ForegroundColor Cyan
}

function Get-LabSecure([string]$Plain) { ConvertTo-SecureString $Plain -AsPlainText -Force }

function Get-LabLocalCred {
    New-Object System.Management.Automation.PSCredential('Administrator', (Get-LabSecure $Lab.AdminPassword))
}

function Get-LabDomainCred {
    New-Object System.Management.Automation.PSCredential($Lab.DomainFqdnAdmin, (Get-LabSecure $Lab.AdminPassword))
}

function Get-LabVM([string]$Role) {
    if ($Role) { $Lab.VMs | Where-Object { $_.Role -eq $Role } } else { $Lab.VMs }
}

# Waits until PowerShell Direct can log on to the VM with the given credential.
function Wait-LabVM {
    param([string]$VMName, [pscredential]$Credential, [int]$TimeoutMinutes = 30)
    $deadline = (Get-Date).AddMinutes($TimeoutMinutes)
    Write-Host "    waiting for $VMName to accept PowerShell Direct as $($Credential.UserName) ..." -NoNewline
    while ((Get-Date) -lt $deadline) {
        try {
            $null = Invoke-Command -VMName $VMName -Credential $Credential -ScriptBlock { $env:COMPUTERNAME } -ErrorAction Stop
            Write-Host ' ready.' -ForegroundColor Green
            return
        } catch {
            Write-Host '.' -NoNewline
            Start-Sleep -Seconds 15
        }
    }
    throw "$VMName did not become reachable within $TimeoutMinutes minutes."
}

# Graceful shutdown through the Hyper-V shutdown integration service, then start.
function Restart-LabVM {
    param([string]$VMName, [pscredential]$Credential)
    Write-Host "    restarting $VMName"
    Stop-VM -Name $VMName -Force
    Start-VM -Name $VMName
    Start-Sleep -Seconds 20
    Wait-LabVM -VMName $VMName -Credential $Credential
}

# T-SQL helper that runs INSIDE a VM. It uses System.Data.SqlClient from
# .NET Framework, so it needs no extra modules. Use it in a remote block as:
#   . ([scriptblock]::Create($using:LabTsqlHelper))
$LabTsqlHelper = @'
function Invoke-LabTsql {
    param([string]$Query, [string]$Server = 'localhost', [switch]$Scalar, [switch]$Table)
    $cs = "Server=$Server;Database=master;Integrated Security=SSPI;TrustServerCertificate=True;Connect Timeout=30"
    $conn = New-Object System.Data.SqlClient.SqlConnection $cs
    $conn.Open()
    try {
        $cmd = $conn.CreateCommand()
        $cmd.CommandText = $Query
        $cmd.CommandTimeout = 600
        if ($Scalar) { return $cmd.ExecuteScalar() }
        if ($Table) {
            $dt = New-Object System.Data.DataTable
            (New-Object System.Data.SqlClient.SqlDataAdapter $cmd).Fill($dt) | Out-Null
            return ,$dt
        }
        $null = $cmd.ExecuteNonQuery()
    } finally { $conn.Close() }
}
'@
