# =====================================================================
#  02 - Build a bootable, generalized Windows Server base VHDX
#  Applies install.wim from the ISO straight to a new VHDX (no manual
#  Windows install, no Sysprep). Each VM gets its own copy in script 03,
#  and Windows specializes it on first boot, so every VM gets a unique SID.
#  Re-running skips the build if the base disk exists (use -Force to rebuild).
# =====================================================================
param([switch]$Force)
. "$PSScriptRoot\LabCommon.ps1"
Assert-LabAdmin
Start-LabLog '02-Build-BaseImage'

function Get-FreeDriveLetter([int]$Count) {
    $used = (Get-PSDrive -PSProvider FileSystem).Name
    $free = [char[]](70..90) | Where-Object { $used -notcontains [string]$_ }   # F..Z
    if ($free.Count -lt $Count) { throw 'Not enough free drive letters.' }
    $free | Select-Object -First $Count
}

$isoMounted = $false
$vhdMounted = $false
try {
    if ((Test-Path $Lab.BaseVhdx) -and -not $Force) {
        Write-LabStep "Base image already exists: $($Lab.BaseVhdx) (use -Force to rebuild). Next: 03-Create-VMs.ps1"
        return
    }
    if (Test-Path $Lab.BaseVhdx) { Remove-Item $Lab.BaseVhdx -Force }

    Write-LabStep 'Mounting the Windows Server ISO'
    $iso = Mount-DiskImage -ImagePath $Lab.WindowsIso -PassThru
    $isoMounted = $true
    $isoLetter = ($iso | Get-Volume).DriveLetter
    $wim = "$($isoLetter):\sources\install.wim"
    if (-not (Test-Path $wim)) { $wim = "$($isoLetter):\sources\install.esd" }
    if (-not (Test-Path $wim)) { throw 'No install.wim or install.esd found in the ISO.' }

    $images = Get-WindowsImage -ImagePath $wim
    $image = $images | Where-Object { $_.ImageName -like $Lab.WindowsImageName } | Select-Object -First 1
    if (-not $image) {
        Write-Host 'Images in this ISO:'
        $images | ForEach-Object { Write-Host ("    [{0}] {1}" -f $_.ImageIndex, $_.ImageName) }
        throw "No image matches '$($Lab.WindowsImageName)'. Edit WindowsImageName in LabConfig.ps1."
    }
    Write-Host "    using [$($image.ImageIndex)] $($image.ImageName)"

    Write-LabStep "Creating $($Lab.OsDiskGB) GB dynamic VHDX"
    New-VHD -Path $Lab.BaseVhdx -SizeBytes ([int64]$Lab.OsDiskGB * 1GB) -Dynamic | Out-Null
    $disk = Mount-VHD -Path $Lab.BaseVhdx -Passthru | Get-Disk
    $vhdMounted = $true
    # Safety check: diskpart will CLEAN this disk, so make sure it is the new VHDX.
    if ($disk.BusType -ne 'File Backed Virtual' -or $disk.Location -notlike "*$(Split-Path $Lab.BaseVhdx -Leaf)") {
        throw "Refusing to partition disk $($disk.Number) ($($disk.BusType), $($disk.Location)): it is not $($Lab.BaseVhdx)."
    }

    Write-LabStep 'Partitioning for UEFI (EFI + MSR + Windows) with diskpart'
    $sysL, $winL = Get-FreeDriveLetter 2
    $dpScript = Join-Path $env:TEMP 'sqllab-diskpart.txt'
    @"
select disk $($disk.Number)
clean
convert gpt
create partition efi size=260
format quick fs=fat32 label="System"
assign letter=$sysL
create partition msr size=16
create partition primary
format quick fs=ntfs label="Windows"
assign letter=$winL
"@ | Set-Content -Path $dpScript -Encoding ASCII
    $dp = Start-Process diskpart.exe -ArgumentList "/s `"$dpScript`"" -Wait -PassThru -NoNewWindow
    if ($dp.ExitCode -ne 0) { throw "diskpart failed with exit code $($dp.ExitCode)" }

    Write-LabStep 'Applying the Windows image (takes several minutes)'
    Expand-WindowsImage -ImagePath $wim -Index $image.ImageIndex -ApplyPath "$($winL):\" | Out-Null

    Write-LabStep 'Making the disk bootable'
    & bcdboot.exe "$($winL):\Windows" /s "$($sysL):" /f UEFI
    if ($LASTEXITCODE -ne 0) { throw "bcdboot failed with exit code $LASTEXITCODE" }

    Write-LabStep "Base image ready: $($Lab.BaseVhdx). Next: 03-Create-VMs.ps1"
} finally {
    if ($vhdMounted) { Dismount-VHD -Path $Lab.BaseVhdx -ErrorAction SilentlyContinue }
    if ($isoMounted) { Dismount-DiskImage -ImagePath $Lab.WindowsIso -ErrorAction SilentlyContinue | Out-Null }
    Stop-Transcript | Out-Null
}
