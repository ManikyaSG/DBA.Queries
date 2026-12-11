# =====================================================================
#  99 - Tear down the lab
#  Removes the lab VMs, their disks, the NAT and the switch.
#  Keeps the base image unless -IncludeBaseImage is given.
#  Asks you to type DELETE before doing anything.
# =====================================================================
param([switch]$IncludeBaseImage)
. "$PSScriptRoot\LabCommon.ps1"
Assert-LabAdmin

$names = ($Lab.VMs | ForEach-Object { $_.Name }) -join ', '
Write-Host "This removes VMs [$names], their disks under $($Lab.DiskPath), NAT '$($Lab.NatName)' and switch '$($Lab.SwitchName)'." -ForegroundColor Yellow
if ($IncludeBaseImage) { Write-Host "It also removes the base image $($Lab.BaseVhdx)." -ForegroundColor Yellow }
if ((Read-Host 'Type DELETE to continue') -cne 'DELETE') { Write-Host 'Cancelled.'; return }

foreach ($vm in $Lab.VMs) {
    $v = Get-VM -Name $vm.Name -ErrorAction SilentlyContinue
    if ($v) {
        Write-LabStep "Removing $($vm.Name)"
        Stop-VM -Name $vm.Name -TurnOff -Force -ErrorAction SilentlyContinue
        Remove-VM -Name $vm.Name -Force
    }
    $vhd = Join-Path $Lab.DiskPath "$($vm.Name)-OS.vhdx"
    if (Test-Path $vhd) { Remove-Item $vhd -Force }
    $vmFolder = Join-Path $Lab.VMPath $vm.Name
    if (Test-Path $vmFolder) { Remove-Item $vmFolder -Recurse -Force }
}

if ($IncludeBaseImage -and (Test-Path $Lab.BaseVhdx)) { Remove-Item $Lab.BaseVhdx -Force }

Write-LabStep 'Removing NAT and switch'
Get-NetNat -Name $Lab.NatName -ErrorAction SilentlyContinue | Remove-NetNat -Confirm:$false
Get-VMSwitch -Name $Lab.SwitchName -ErrorAction SilentlyContinue | Remove-VMSwitch -Force
Write-Host 'Done. The domain, cluster and AG lived only inside these VMs, so nothing else needs cleaning.'
