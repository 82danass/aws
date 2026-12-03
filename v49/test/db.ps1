#Requires -Version 7.2
<#
.SYNOPSIS
    Delmoment 4 och 6: databasen byter zon. RDS tvingas till failover medan proben hämtar sidan varje sekund.
.DESCRIPTION
    reboot-db-instance --force-failover gör standbyn i den andra zonen till primär. Skriptet visar primärens zon
    före och efter, RDS egna händelser och hur länge sidan inte svarade. Zonen läses på två sätt: vart databasens
    namn pekar inifrån VPC:t (över SSH på en server) och vad RDS API visar, som kan dröja flera minuter efter
    failovern. Databasen stannar i den nya zonen; mallen anger ingen zon, så miljön stämmer fortfarande med repot.
#>
param(
    [string]$Company = 'nordvik',
    [string]$AwsProfile = 'mov-workspace',
    [string]$Region = 'eu-north-1',
    [int]$TimeoutMinutes = 20,
    [int]$ZoneMinutes = 15
)

Import-Module (Join-Path $PSScriptRoot 'nordvik.psm1') -Force
Initialize-Nordvik -Title 'Databasen byter zon' -Company $Company -AwsProfile $AwsProfile -Region $Region
$n = Get-Names
$probe = $null

function Get-Db { return (Invoke-Aws rds describe-db-instances --db-instance-identifier $n.Db).DBInstances[0] }
function Get-DbTarget([string]$Ip, [string]$Endpoint) {
    # Vart databasens namn pekar inifrån VPC:t: adressen och zonen för nätverksgränssnittet som har den.
    $r = Invoke-Ssh -Ip $Ip -Script "getent hosts $Endpoint | awk '{print `$1}'"
    $addr = @($r.Output | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' })[0]
    if (-not $addr) { return [pscustomobject]@{ Address = 'okänd'; Zone = 'okänd' } }
    $eni = @((Invoke-Aws ec2 describe-network-interfaces --filters "Name=addresses.private-ip-address,Values=$addr").NetworkInterfaces)[0]
    [pscustomobject]@{ Address = $addr; Zone = $(if ($eni) { $eni.AvailabilityZone } else { 'okänd' }) }
}

try {
    $url = Get-SiteUrl
    $db = Get-Db
    Write-Section 'Före'
    Write-Row 'Status' $db.DBInstanceStatus
    Write-Row 'Primär' $db.AvailabilityZone
    Write-Row 'Standby' $db.SecondaryAvailabilityZone
    if ($db.DBInstanceStatus -ne 'available' -or -not $db.MultiAZ) { throw "Databasen måste vara available och Multi-AZ, nu $($db.DBInstanceStatus)." }
    $zoneBefore = $db.AvailabilityZone
    $srv = @(Get-Servers | Where-Object { $_.Target -eq 'healthy' -and $_.PublicIp } | Sort-Object Zone)[0]
    if (-not $srv) { throw 'Ingen frisk server att fråga inifrån VPC:t.' }
    $dnsBefore = Get-DbTarget $srv.PublicIp $db.Endpoint.Address
    Write-Row 'Namnet pekar på' "$($dnsBefore.Address) i $($dnsBefore.Zone) (inifrån VPC:t, på $($srv.Id))"

    Write-Section 'Provet'
    $probe = Start-Probe -Url $url
    Start-Sleep -Seconds 10
    $t0 = Get-Date
    $null = Invoke-Aws rds reboot-db-instance --db-instance-identifier $n.Db --force-failover
    Write-Step "reboot-db-instance --force-failover skickat"
    $seenReboot = $false
    $waited = Wait-Until -TimeoutSec ($TimeoutMinutes * 60) -IntervalSec 5 -Check {
        $d = Get-Db
        if ($d.DBInstanceStatus -ne 'available') { $script:seenReboot = $true }
        [pscustomobject]@{ Done = ($script:seenReboot -and $d.DBInstanceStatus -eq 'available'); Status = "databasen $($d.DBInstanceStatus), primär i $($d.AvailabilityZone)" }
    }
    $tAvailable = Get-Date
    # Sidan får en minut på sig efter att databasen är tillgänglig igen.
    $null = Wait-Until -TimeoutSec 180 -IntervalSec 5 -Check {
        $recent = @($probe.State.Log.ToArray() | Where-Object { $_.Time -gt (Get-Date).AddSeconds(-20) })
        $okNow = $recent.Count -ge 10 -and @($recent | Where-Object { -not $_.Ok }).Count -eq 0
        [pscustomobject]@{ Done = $okNow; Status = $(if ($okNow) { 'sidan svarar igen' } else { 'sidan svarar inte stabilt än' }) }
    }
    Start-Sleep -Seconds 30
    $result = Stop-Probe -Probe $probe
    $recent = @($probe.State.Log.ToArray() | Sort-Object Time | Select-Object -Last 20)

    # RDS API visar den nya zonen först efter en stund. Namnet inifrån VPC:t visar vart anropen går.
    $script:tDns = $null; $script:tApi = $null; $script:dnsAfter = $null
    $zoneWait = Wait-Until -TimeoutSec ($ZoneMinutes * 60) -IntervalSec 15 -Check {
        $d = Get-Db
        $t = Get-DbTarget $srv.PublicIp $d.Endpoint.Address
        $script:dnsAfter = $t
        if (-not $script:tDns -and $t.Zone -ne $zoneBefore -and $t.Zone -ne 'okänd') { $script:tDns = Get-Date }
        if (-not $script:tApi -and $d.AvailabilityZone -ne $zoneBefore) { $script:tApi = Get-Date }
        [pscustomobject]@{ Done = ($script:tDns -and $script:tApi); Status = "namnet pekar på $($t.Address) i $($t.Zone); RDS API visar primären i $($d.AvailabilityZone)" }
    }
    $dnsAfter = $script:dnsAfter
    $alb = Wait-AlbStats -From $result.Started -To $result.Stopped
    $after = Get-Db

    $events = @((Invoke-Aws rds describe-events --source-identifier $n.Db --source-type db-instance --start-time (Get-AwsTime $t0.AddMinutes(-1))).Events |
        Sort-Object Date)
    Write-Section 'RDS händelser'
    foreach ($e in $events) { Write-Row (([datetime]$e.Date).ToLocalTime().ToString('HH:mm:ss')) $e.Message }
    $started = @($events | Where-Object { $_.Message -match 'failover started' })[0]
    $done = @($events | Where-Object { $_.Message -match 'failover completed' })[-1]

    Write-Section 'Resultat'
    Write-Row 'Primär före' "$zoneBefore, namnet pekade på $($dnsBefore.Address) i $($dnsBefore.Zone)"
    Write-Row 'Primär efter' "$($after.AvailabilityZone) (standby nu i $($after.SecondaryAvailabilityZone)), namnet pekar på $($dnsAfter.Address) i $($dnsAfter.Zone)"
    Write-Row 'Tillgänglig igen efter' $(if ($null -ne $waited) { Format-Seconds ($tAvailable - $t0).TotalSeconds } else { "inte inom $TimeoutMinutes min" })
    if ($script:tApi) { Write-Row 'RDS API visade ny zon efter' (Format-Seconds ($script:tApi - $t0).TotalSeconds) }
    if ($started -and $done) { Write-Row 'Failover enligt RDS' (Format-Seconds (([datetime]$done.Date) - ([datetime]$started.Date)).TotalSeconds) }
    Write-Probe $result
    Write-AlbStats $alb

    Add-Claim ($dnsAfter.Zone -ne $zoneBefore -and $dnsAfter.Zone -ne 'okänd' -and $dnsBefore.Zone -eq $zoneBefore) "Databasens namn pekar nu på den andra zonen: $($dnsBefore.Address) i $($dnsBefore.Zone) före, $($dnsAfter.Address) i $($dnsAfter.Zone) efter"
    Add-Claim ($after.AvailabilityZone -ne $zoneBefore -and $after.SecondaryAvailabilityZone -eq $zoneBefore) "RDS API: primären flyttade från $zoneBefore till $($after.AvailabilityZone), standbyn finns nu i $($after.SecondaryAvailabilityZone)"
    Add-Claim ([bool]$started -and [bool]$done) "RDS bekräftar failovern$(if ($started -and $done) { ": startad $(([datetime]$started.Date).ToLocalTime().ToString('HH:mm:ss')), klar $(([datetime]$done.Date).ToLocalTime().ToString('HH:mm:ss'))" })"
    Add-Claim (@($recent | Where-Object { -not $_.Ok }).Count -eq 0 -and $recent.Count -ge 10) "Sidan svarar igen efter failovern: längsta avbrott $(Format-Seconds $result.LongestGap), $($result.Failures) av $($result.Requests) anrop misslyckades"
}
catch {
    Write-Host ''
    Write-Note "Avbrutet: $($_.Exception.Message)"
    Add-Claim $false "Skriptet kunde inte gå igenom allt: $($_.Exception.Message)"
}
finally {
    if ($probe -and -not $probe.Result) { $null = Stop-Probe -Probe $probe }
    Close-SshKey
}

exit (Complete-Nordvik)
