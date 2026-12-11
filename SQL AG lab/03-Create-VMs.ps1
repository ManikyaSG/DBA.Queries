# =====================================================================
#  03 - Create the VMs (DC01, SQL01, SQL02)
#  Copies the base disk per VM, injects an unattend.xml (computer name,
#  Administrator password, time zone), creates and starts the VM, then
#  sets a static IP, DNS and Remote Desktop through PowerShell Direct.
#  Existing VMs are skipped.
# =====================================================================
. "$PSScriptRoot\LabCommon.ps1"
Assert-LabAdmin
Start-LabLog '03-Create-VMs'

function New-LabUnattend([string]$ComputerName) {
    $pw = [System.Security.SecurityElement]::Escape($Lab.AdminPassword)
    $tz = [System.Security.SecurityElement]::Escape($Lab.TimeZone)
    $c  = 'processorArchitecture="amd64" publicKeyToken="31bf3856ad364e35" language="neutral" versionScope="nonSxS" xmlns:wcm="http://schemas.microsoft.com/WMIConfig/2002/State"'
@"
<?xml version="1.0" encoding="utf-8"?>
<unattend xmlns="urn:schemas-microsoft-com:unattend">
  <settings pass="specialize">
    <component name="Microsoft-Windows-Shell-Setup" $c>
      <ComputerName>$ComputerName</ComputerName>
      <TimeZone>$tz</TimeZone>
    </component>
  </settings>
  <settings pass="oobeSystem">
    <component name="Microsoft-Windows-International-Core" $c>
      <InputLocale>en-US</InputLocale>
      <SystemLocale>en-US</SystemLocale>
      <UILanguage>en-US</UILanguage>
      <UserLocale>en-US</UserLocale>
    </component>
    <component name="Microsoft-Windows-Shell-Setup" $c>
      <UserAccounts>
        <AdministratorPassword>
          <Value>$pw</Value>
          <PlainText>true</PlainText>
        </AdministratorPassword>
      </UserAccounts>
      <OOBE>
        <HideEULAPage>true</HideEULAPage>
      </OOBE>
    </component>
  </settings>
</unattend>
"@
}

try {
    if (-not (Test-Path $Lab.BaseVhdx)) { throw 'Base image not found. Run 02-Build-BaseImage.ps1 first.' }
    $dc = Get-LabVM 'DC' | Select-Object -First 1
    $localCred = Get-LabLocalCred

    foreach ($vm in $Lab.VMs) {
        $name = $vm.Name
        Write-LabStep "VM $name"
        if (Get-VM -Name $name -ErrorAction SilentlyContinue) {
            Write-Host '    already exists, skipping creation.'
            continue
        }

        $vhd = Join-Path $Lab.DiskPath "$name-OS.vhdx"
        Write-Host '    copying base disk'
        Copy-Item -Path $Lab.BaseVhdx -Destination $vhd -Force

        Write-Host '    injecting unattend.xml'
        $disk = Mount-VHD -Path $vhd -Passthru | Get-Disk
        try {
            $part = Get-Partition -DiskNumber $disk.Number |
                    Where-Object { $_.GptType -eq '{ebd0a0a2-b9e5-4433-87c0-68b6b72699c7}' } |
                    Sort-Object Size -Descending | Select-Object -First 1
            if (-not $part.DriveLetter) {
                $part | Add-PartitionAccessPath -AssignDriveLetter
                $part = Get-Partition -DiskNumber $disk.Number -PartitionNumber $part.PartitionNumber
            }
            $panther = "$($part.DriveLetter):\Windows\Panther"
            New-Item -ItemType Directory -Path $panther -Force | Out-Null
            New-LabUnattend $name | Set-Content -Path (Join-Path $panther 'unattend.xml') -Encoding UTF8
        } finally {
            Dismount-VHD -Path $vhd
        }

        Write-Host "    creating VM ($($vm.CPU) vCPU, $($vm.MemoryGB) GB)"
        New-VM -Name $name -Generation 2 -MemoryStartupBytes ([int64]$vm.MemoryGB * 1GB) `
               -VHDPath $vhd -SwitchName $Lab.SwitchName -Path $Lab.VMPath | Out-Null
        Set-VMProcessor -VMName $name -Count $vm.CPU
        Set-VMMemory -VMName $name -DynamicMemoryEnabled $false
        Set-VM -Name $name -AutomaticCheckpointsEnabled $false -AutomaticStartAction Nothing
        Add-VMDvdDrive -VMName $name                       # empty; SQL ISO is attached later
        Set-VMFirmware -VMName $name -FirstBootDevice (Get-VMHardDiskDrive -VMName $name)
        Enable-VMIntegrationService -VMName $name -Name 'Guest Service Interface'
        Start-VM -Name $name
    }

    foreach ($vm in $Lab.VMs) {
        $name = $vm.Name
        Write-LabStep "Configuring network on $name ($($vm.IP))"
        Wait-LabVM -VMName $name -Credential $localCred -TimeoutMinutes 30

        # The DC points at public DNS until it is promoted; the SQL nodes point at the DC.
        $dns = if ($vm.Role -eq 'DC') { $Lab.DnsForwarder } else { $dc.IP }
        Invoke-Command -VMName $name -Credential $localCred -ArgumentList $vm.IP, $Lab.PrefixLength, $Lab.Gateway, $dns -ScriptBlock {
            param($ip, $prefix, $gw, $dns)
            $nic = Get-NetAdapter | Where-Object Status -eq 'Up' | Select-Object -First 1
            if (-not (Get-NetIPAddress -IPAddress $ip -ErrorAction SilentlyContinue)) {
                Set-NetIPInterface -InterfaceIndex $nic.ifIndex -Dhcp Disabled
                Get-NetIPAddress -InterfaceIndex $nic.ifIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
                    Remove-NetIPAddress -Confirm:$false -ErrorAction SilentlyContinue
                New-NetIPAddress -InterfaceIndex $nic.ifIndex -IPAddress $ip -PrefixLength $prefix -DefaultGateway $gw | Out-Null
            }
            Set-DnsClientServerAddress -InterfaceIndex $nic.ifIndex -ServerAddresses $dns
            # Remote Desktop, and ping between nodes (handy for troubleshooting)
            Set-ItemProperty 'HKLM:\System\CurrentControlSet\Control\Terminal Server' -Name fDenyTSConnections -Value 0
            Enable-NetFirewallRule -DisplayGroup 'Remote Desktop'
            Enable-NetFirewallRule -Name 'FPS-ICMP4-ERQ-In' -ErrorAction SilentlyContinue
            "    $env:COMPUTERNAME -> $ip, DNS $dns"
        }
    }

    Write-LabStep 'VMs are up. Next: 04-Configure-Domain.ps1'
} finally { Stop-Transcript | Out-Null }
