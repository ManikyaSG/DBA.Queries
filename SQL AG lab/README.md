# SQL Server Always On AG lab on Hyper-V

Builds a 3-VM lab on one Windows 11 Pro PC:

| VM    | Role                                   | IP (default)   |
|-------|----------------------------------------|----------------|
| DC01  | Domain controller and DNS for `lab.local`, file share witness | 192.168.50.10 |
| SQL01 | Cluster node, SQL Server, AG primary   | 192.168.50.11  |
| SQL02 | Cluster node, SQL Server, AG secondary | 192.168.50.12  |

Cluster `LABCLU` (192.168.50.15), AG `LabAG` with database `AGTestDB`, and listener `LabAGL` (192.168.50.20, port 1433).
Script 10 adds `LabAG2`–`LabAG4` (databases `AG2DB`–`AG4DB`, listeners on .21–.23), with `LabAG3` primary on SQL02.

Built and tested with Windows Server 2025 Datacenter Evaluation and SQL Server 2025 Enterprise Developer.

## Before you start

1. Download the **Windows Server evaluation ISO** (2022 or 2025).
2. Download **SQL Server Developer edition**. Run the small installer, choose **Download Media**, then **ISO**.
3. Edit `LabConfig.ps1`: ISO paths, `LabRoot`, passwords, and anything else you want to change.
4. Open **PowerShell as administrator** in this folder and run:
   ```powershell
   Get-ChildItem *.ps1 | Unblock-File
   Set-ExecutionPolicy -Scope Process -ExecutionPolicy Bypass -Force
   ```
   Repeat the second line in every new PowerShell window. Run each script on its own line (pasting several lines at once can leave PowerShell waiting at a `>>` prompt).

## Run order

| Script | What it does | Time (rough) |
|---|---|---|
| `01-Prepare-Host.ps1` | Enables Hyper-V (reboot, then run it again), creates the folders, switch and NAT | 1 min |
| `02-Build-BaseImage.ps1` | Applies Windows Server from the ISO to a bootable base VHDX | 5–10 min |
| `03-Create-VMs.ps1` | Creates and boots the 3 VMs, sets their IPs and DNS | 10–15 min |
| `04-Configure-Domain.ps1` | Promotes DC01 and creates the `LAB\sqlsvc` account | 10 min |
| `05-Join-Domain.ps1` | Joins SQL01 and SQL02 to the domain and opens ports 1433/5022 | 5 min |
| `06-Create-Cluster.ps1` | Installs Failover Clustering, validates, creates the cluster and the file share witness | 5 min |
| `07-Install-SQL.ps1` | Silent SQL Server install on both nodes | 20–40 min |
| `08-Configure-AG.ps1` | Enables Always On, creates endpoints, the AG and the listener, and seeds the DB | 5–10 min |
| `09-Validate-Lab.ps1` | Shows cluster groups and `LabAG` health. Add `-TestFailover` to test a planned failover of `LabAG` | 1 min |
| `10-Add-AGs.ps1` | Optional: adds three more AGs, each with one database and a listener | 2–5 min |
| `99-Remove-Lab.ps1` | Tears the lab down (asks you to type DELETE first) | 1 min |

Every script can be run again. It checks what already exists and skips it, so if one fails, fix the cause and run the same script again. Logs are written to `<LabRoot>\Logs`.

## How it works

- The host is **not** joined to the domain. All work inside the VMs goes through **PowerShell Direct** (`Invoke-Command -VMName`) over the Hyper-V VMBus, so no WinRM, TrustedHosts or domain membership is needed on the PC.
- No manual Windows install and no Sysprep: `install.wim` is applied directly to a VHDX, and each VM's copy specializes on first boot with its own `unattend.xml`.
- T-SQL runs inside each VM through `System.Data.SqlClient`, so `sqlcmd` isn't needed.

## Troubleshooting

- **`New-VMSwitch` fails with 0x800700B7:** check `Get-VMSwitch`. The switch may exist anyway, so re-run script 01. If not, run `Restart-Service vmms` or reboot.
- **`New-ADUser` password complexity error:** the password must not contain the account name. Change `SqlServicePassword` and re-run script 04, which resets and enables the account.
- **SQL setup exit code `-2061762559`:** the Agent or Engine service credentials are invalid. Check the `sqlsvc` password, then re-run script 04 and script 07.
- **SQL setup log:** `C:\Program Files\Microsoft SQL Server\170\Setup Bootstrap\Log\Summary.txt` on the node (170 = SQL Server 2025).
- **Login failed for `SQL01\Administrator`:** you're signed in with the local account. Sign in as `LAB\Administrator`, or start SSMS with *Run as different user*.
- **Double hop:** `New-Cluster` runs inside SQL01 through PowerShell Direct and worked in testing. If it fails with access denied, script 06 prints the commands to run on SQL01's console.
- **VMware Workstation** runs alongside Hyper-V from version 15.5.5 onwards, a bit slower.

## Logins

| What | Account | Password |
|---|---|---|
| VMs (console or RDP) and SQL sysadmin | `LAB\Administrator` | `AdminPassword` from the config |
| SQL Engine and Agent service | `LAB\sqlsvc` | `SqlServicePassword` from the config |

SQL Server uses Windows Authentication only. `sqlsvc` is a service account, not a login.

## Connecting from the host

The host isn't domain-joined. Start SSMS with domain credentials used for network access only:

```
runas /netonly /user:LAB\Administrator "C:\Program Files\Microsoft SQL Server Management Studio 21\Release\Common7\IDE\Ssms.exe"
```

Then connect to `192.168.50.20,1433`. (The SSMS path above is an example. Check where it's installed on your PC.)

## Ideas for later

- Add a third node by adding it to `VMs` in the config (it joins as another synchronous replica; change it to async in 08 if you want).
- Practise patching: patch the secondary, fail over, then patch the old primary.
- Build an FCI variant with an iSCSI target on DC01 as shared storage.
