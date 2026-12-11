# =====================================================================
#  01 - Prepare the Hyper-V host
#  Enables Hyper-V (reboot needed the first time), creates the lab
#  folders, an internal switch and a NAT so the VMs can reach the internet.
#  Safe to re-run.
# =====================================================================
. "$PSScriptRoot\LabCommon.ps1"
Assert-LabAdmin
Start-LabLog '01-Prepare-Host'
try {
    Write-LabStep 'Checking Hyper-V'
    $hv = Get-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All
    if ($hv.State -ne 'Enabled') {
        Enable-WindowsOptionalFeature -Online -FeatureName Microsoft-Hyper-V-All -All -NoRestart | Out-Null
        Write-Warning 'Hyper-V was just enabled. Reboot the PC, then run this script again.'
        return
    }
    Write-Host '    Hyper-V is enabled.'

    Write-LabStep 'Checking input files'
    foreach ($f in @($Lab.WindowsIso, $Lab.SqlIso)) {
        if (-not (Test-Path $f)) { throw "File not found: $f  (fix the path in LabConfig.ps1)" }
        Write-Host "    found $f"
    }

    Write-LabStep 'Creating lab folders'
    foreach ($d in @($Lab.LabRoot, $Lab.VMPath, $Lab.DiskPath, $Lab.LogPath)) {
        New-Item -ItemType Directory -Path $d -Force | Out-Null
        Write-Host "    $d"
    }

    Write-LabStep "Creating internal switch '$($Lab.SwitchName)'"
    if (-not (Get-VMSwitch -Name $Lab.SwitchName -ErrorAction SilentlyContinue)) {
        New-VMSwitch -Name $Lab.SwitchName -SwitchType Internal | Out-Null
        Write-Host '    created.'
    } else { Write-Host '    already exists.' }

    Write-LabStep "Assigning gateway IP $($Lab.Gateway) to the host adapter"
    $alias = "vEthernet ($($Lab.SwitchName))"
    if (-not (Get-NetIPAddress -IPAddress $Lab.Gateway -ErrorAction SilentlyContinue)) {
        New-NetIPAddress -IPAddress $Lab.Gateway -PrefixLength $Lab.PrefixLength -InterfaceAlias $alias | Out-Null
        Write-Host '    assigned.'
    } else { Write-Host '    already assigned.' }

    Write-LabStep "Creating NAT '$($Lab.NatName)' for $($Lab.NatPrefix)"
    if (-not (Get-NetNat -Name $Lab.NatName -ErrorAction SilentlyContinue)) {
        $other = Get-NetNat -ErrorAction SilentlyContinue
        if ($other) {
            Write-Warning "Another NAT already exists ($($other.Name)). Windows usually allows only one NetNat; if the next command fails, remove it or reuse its prefix."
        }
        New-NetNat -Name $Lab.NatName -InternalIPInterfaceAddressPrefix $Lab.NatPrefix | Out-Null
        Write-Host '    created.'
    } else { Write-Host '    already exists.' }

    Write-LabStep 'Host is ready. Next: 02-Build-BaseImage.ps1'
} finally { Stop-Transcript | Out-Null }
