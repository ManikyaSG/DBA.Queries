# =====================================================================
#  05 - Join the SQL nodes to the domain and open firewall ports
#  Safe to re-run: nodes already in the domain are skipped.
# =====================================================================
. "$PSScriptRoot\LabCommon.ps1"
Assert-LabAdmin
Start-LabLog '05-Join-Domain'
try {
    $localCred  = Get-LabLocalCred
    $domainCred = Get-LabDomainCred

    foreach ($vm in (Get-LabVM 'SQL')) {
        $name = $vm.Name
        Write-LabStep "Joining $name to $($Lab.DomainName)"

        $joined = $false
        try {
            $joined = Invoke-Command -VMName $name -Credential $domainCred -ErrorAction Stop -ScriptBlock {
                (Get-CimInstance Win32_ComputerSystem).PartOfDomain
            }
        } catch { $joined = $false }

        if ($joined) {
            Write-Host '    already joined.'
        } else {
            Invoke-Command -VMName $name -Credential $localCred -ArgumentList $Lab.DomainName, $domainCred -ScriptBlock {
                param($domain, $cred)
                Add-Computer -DomainName $domain -Credential $cred -Force -WarningAction SilentlyContinue
            }
            Restart-LabVM -VMName $name -Credential $domainCred
        }

        Write-Host '    opening firewall ports (SQL 1433, AG endpoint)'
        Invoke-Command -VMName $name -Credential $domainCred -ArgumentList $Lab.ListenerPort, $Lab.EndpointPort -ScriptBlock {
            param($sqlPort, $epPort)
            $rules = @{ 'SQLLab - SQL Server' = $sqlPort; 'SQLLab - AG Endpoint' = $epPort }
            foreach ($r in $rules.GetEnumerator()) {
                if (-not (Get-NetFirewallRule -DisplayName $r.Key -ErrorAction SilentlyContinue)) {
                    New-NetFirewallRule -DisplayName $r.Key -Direction Inbound -Protocol TCP `
                        -LocalPort $r.Value -Action Allow -Profile Any | Out-Null
                }
            }
        }
    }

    Write-LabStep 'Nodes joined. Next: 06-Create-Cluster.ps1'
} finally { Stop-Transcript | Out-Null }
