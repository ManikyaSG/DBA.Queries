# =====================================================================
#  SQL Server Always On AG lab - configuration
#  Edit the values in this file before running any script.
#  Every other script dot-sources this file through LabCommon.ps1.
# =====================================================================
# NOTE: The passwords are stored in plain text here. This is for a
# private Hyper-V lab only. Do not reuse real passwords.

$Lab = @{
    # ---------- Paths on the Hyper-V host (your Windows 11 Pro PC) ----------
    LabRoot          = 'D:\SQLLab'                       # VMs, disks and logs go here
    WindowsIso       = 'D:\ISO\WindowsServer2022_Eval.iso'
    # Wildcard match against the image names inside install.wim.
    # 02-Build-BaseImage.ps1 prints every name in the ISO if this matches nothing.
    WindowsImageName = '*Datacenter*Desktop*'
    SqlIso           = 'D:\ISO\SQLServer2022-Developer.iso'

    # SQL Server product key. Leave '' to use the key built into the ISO
    # (x64\DefaultSetup.ini), which is the simplest choice for Developer media.
    # Enterprise Developer uses 22222-00000-00000-00000-00000. Standard Developer
    # (SQL Server 2025) uses a different key: copy it from DefaultSetup.ini.
    SqlProductKey    = ''

    # ---------- Accounts ----------
    AdminPassword      = 'LabP@ssw0rd!2026'   # local Administrator, then LAB\Administrator and DSRM
    DomainName         = 'lab.local'
    DomainNetbios      = 'LAB'
    SqlServiceAccount  = 'sqlsvc'             # domain user that runs the SQL Engine and Agent
    # Must NOT contain the account name (AD complexity rule) or a double quote.
    SqlServicePassword = 'Lab#Service2026!'
    TimeZone           = 'India Standard Time'

    # ---------- Network ----------
    SwitchName   = 'SQLLabSwitch'
    NatName      = 'SQLLabNAT'
    NatPrefix    = '192.168.50.0/24'
    PrefixLength = 24
    SubnetMask   = '255.255.255.0'
    Gateway      = '192.168.50.1'      # assigned to the host's vEthernet adapter
    DnsForwarder = '8.8.8.8'           # DC forwards internet lookups here

    # ---------- VMs ----------
    VMs = @(
        @{ Name = 'DC01';  Role = 'DC';  IP = '192.168.50.10'; CPU = 2; MemoryGB = 4  }
        @{ Name = 'SQL01'; Role = 'SQL'; IP = '192.168.50.11'; CPU = 4; MemoryGB = 12 }
        @{ Name = 'SQL02'; Role = 'SQL'; IP = '192.168.50.12'; CPU = 4; MemoryGB = 12 }
    )
    OsDiskGB = 127

    # ---------- Cluster and AG ----------
    ClusterName  = 'LABCLU'
    ClusterIP    = '192.168.50.15'
    WitnessShare = 'ClusterWitness'    # file share witness, created on DC01
    AGName       = 'LabAG'
    ListenerName = 'LabAGL'
    ListenerIP   = '192.168.50.20'
    ListenerPort = 1433
    EndpointPort = 5022
    TestDatabase = 'AGTestDB'
}
