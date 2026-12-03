#Requires -Version 7.2
<#
.SYNOPSIS
    Delmoment 7: disk- och minneslarmen. En server fylls över 80 % disk och sedan över 80 % minne. Larmen ska gå
    till ALARM och tillbaka till OK. Varje byte skickas till SNS-ämnet som mejlar driften.
.DESCRIPTION
    Över SSH på en server: en fil skapas med fallocate tills disken är fylld till -DiskPercent, sedan tas den bort.
    Därefter håller python3 minnet uppe till -MemoryPercent tills larmet har gått och släpper det sedan.
    Larmen läser gruppens högsta värde (Maximum) per minut i fem minuter, så en enda server räcker.
    Filen och minnet tas bort även om skriptet avbryts.
#>
param(
    [string]$Company = 'nordvik',
    [string]$AwsProfile = 'mov-workspace',
    [string]$Region = 'eu-north-1',
    [int]$DiskPercent = 90,
    [int]$MemoryPercent = 85,
    [int]$AlarmTimeoutMinutes = 12
)

Import-Module (Join-Path $PSScriptRoot 'nordvik.psm1') -Force
Initialize-Nordvik -Title 'Disk- och minneslarm' -Company $Company -AwsProfile $AwsProfile -Region $Region
$n = Get-Names
$srv = $null
$fill = "/var/tmp/$($n.Company)-diskfill"
$unit = "$($n.Company)-memtest"
$start = Get-Date

function Get-GroupMetric([string]$Name, [datetime]$From) {
    $r = Invoke-Aws cloudwatch get-metric-statistics --namespace CWAgent --metric-name $Name --dimensions "Name=AutoScalingGroupName,Value=$($n.Group)" `
        --start-time (Get-AwsTime $From) --end-time (Get-AwsTime (Get-Date)) --period 60 --statistics Maximum
    return @(@($r.Datapoints) | Where-Object { $_ } | Sort-Object Timestamp)
}

function Wait-Alarm([string]$Name, [string]$Want, [string]$Metric) {
    $since = Get-Date
    return Wait-Until -TimeoutSec ($AlarmTimeoutMinutes * 60) -IntervalSec 30 -Check {
        $a = Get-AlarmState $Name
        $pts = @(Get-GroupMetric $Metric $since.AddMinutes(-6))
        $last = if ($pts.Count) { "$(Format-Number $pts[-1].Maximum 1) %" } else { 'inget värde än' }
        [pscustomobject]@{ Done = ($a.StateValue -eq $Want); Status = "$Name $($a.StateValue), gruppens högsta $Metric $last" }
    }
}

function Write-Alarm([string]$Name) {
    $a = Get-AlarmState $Name
    $dims = (@($a.Dimensions | ForEach-Object { "$($_.Name)=$($_.Value)" })) -join ', '
    $m = if ($a.PSObject.Properties['DatapointsToAlarm'] -and $a.DatapointsToAlarm) { $a.DatapointsToAlarm } else { $a.EvaluationPeriods }
    Write-Row $Name "$($a.StateValue): $($a.Statistic) av $($a.Namespace)/$($a.MetricName) ($dims) över $($a.Threshold) % i $m av $($a.EvaluationPeriods) perioder om $($a.Period) s"
}

try {
    $servers = @(Get-Servers | Where-Object { $_.Lifecycle -eq 'InService' -and $_.Target -eq 'healthy' -and $_.PublicIp } | Sort-Object Zone, Id)
    if (-not $servers) { throw 'Ingen frisk server att prova på.' }
    $srv = $servers[0]
    Write-Section 'Före'
    Write-Row 'Servern' "$($srv.Id) i $($srv.Zone)"
    Write-Alarm $n.DiskAlarm
    Write-Alarm $n.MemoryAlarm
    foreach ($name in @($n.DiskAlarm, $n.MemoryAlarm)) {
        if ((Get-AlarmState $name).StateValue -ne 'OK') {
            $null = Wait-Until -TimeoutSec 600 -IntervalSec 30 -Check { $s = (Get-AlarmState $name).StateValue; [pscustomobject]@{ Done = ($s -eq 'OK'); Status = "$name $s, väntar på OK före provet" } }
        }
    }

    # --- disken ---------------------------------------------------------------
    Write-Section "Disken fylls till $DiskPercent %"
    $r = Invoke-Ssh -Ip $srv.PublicIp -Sudo -Script @"
set -e
read size used avail <<< "`$(df -B1 --output=size,used,avail / | tail -1)"
want=`$(( size * $DiskPercent / 100 - used ))
[ "`$want" -gt 0 ] || want=1
fallocate -l "`$want" $fill
echo "FILE=`$(( want / 1048576 ))"
echo "DF=`$(df -h --output=size,used,pcent / | tail -1 | tr -s ' ')"
"@
    function Get-Val($r, $k) { $l = @($r.Output | Where-Object { $_ -like "$k=*" })[0]; if ($l) { return $l.Substring($k.Length + 1).Trim() }; return '' }
    if ($r.ExitCode -ne 0) { throw "disken kunde inte fyllas: $($r.Error)" }
    $tDisk = Get-Date
    Write-Step "$fill skapad, $(Get-Val $r 'FILE') MB; df: $(Get-Val $r 'DF')"
    $diskAlarm = Wait-Alarm $n.DiskAlarm 'ALARM' 'disk_used_percent'
    $r = Invoke-Ssh -Ip $srv.PublicIp -Sudo -Script "rm -f $fill; echo `"DF=`$(df -h --output=size,used,pcent / | tail -1 | tr -s ' ')`""
    Write-Step "$fill borttagen; df: $(Get-Val $r 'DF')"
    $diskOk = Wait-Alarm $n.DiskAlarm 'OK' 'disk_used_percent'

    # --- minnet ---------------------------------------------------------------
    Write-Section "Minnet hålls på $MemoryPercent %"
    $hold = ($AlarmTimeoutMinutes + 3) * 60
    # CloudWatch-agentens mem_used_percent räknar inte fritt minne, buffertar, sidcache och slab som går att
    # frigöra: (MemTotal - MemFree - Buffers - Cached - SReclaimable) / MemTotal. Python tar så mycket att just
    # det värdet når -MemoryPercent, men lämnar alltid 100 MB fritt eller cache kvar så att servern inte går under.
    $r = Invoke-Ssh -Ip $srv.PublicIp -Sudo -Script @"
set -e
m() { awk -v k="`$1:" '`$1 == k {print `$2}' /proc/meminfo; }
total=`$(m MemTotal); free=`$(m MemFree); buf=`$(m Buffers); cache=`$(m Cached); srec=`$(m SReclaimable)
used=`$(( total - free - buf - cache - srec ))
want=`$(( (total * $MemoryPercent / 100 - used) * 1024 ))
room=`$(( (free + buf + cache + srec - 102400) * 1024 ))
echo "BEFORE=`$(( used * 1000 / total ))"
[ "`$want" -gt 0 ] || { echo "WANT=0"; exit 0; }
[ "`$want" -le "`$room" ] || { echo "WANT=0"; echo "ROOM=`$(( room / 1048576 ))"; exit 0; }
systemctl stop $unit 2>/dev/null || true
systemd-run --quiet --unit=$unit --collect python3 -c "import time; n=`$want; b=bytearray(n); b[::4096]=b'\x01'*len(range(0,n,4096)); time.sleep($hold)"
sleep 8
free=`$(m MemFree); buf=`$(m Buffers); cache=`$(m Cached); srec=`$(m SReclaimable)
echo "WANT=`$(( want / 1048576 ))"
echo "ACTIVE=`$(systemctl is-active $unit)"
echo "USED=`$(( (total - free - buf - cache - srec) * 1000 / total ))"
"@
    if ($r.ExitCode -ne 0) { throw "minnet kunde inte hållas: $($r.Error)" }
    $tMem = Get-Date
    if ((Get-Val $r 'WANT') -eq '0') { throw "minnet går inte att fylla till $MemoryPercent % utan att servern riskerar att gå under (plats $(Get-Val $r 'ROOM') MB)" }
    function Format-Permille([string]$v) { if ($v -match '^\d+$') { return Format-Number ([double]$v / 10) 1 }; return $v }
    Write-Step "python3 håller $(Get-Val $r 'WANT') MB ($(Get-Val $r 'ACTIVE')); använt minne enligt agentens mått $(Format-Permille (Get-Val $r 'BEFORE')) % före, $(Format-Permille (Get-Val $r 'USED')) % nu"
    $memAlarm = Wait-Alarm $n.MemoryAlarm 'ALARM' 'mem_used_percent'
    $r = Invoke-Ssh -Ip $srv.PublicIp -Sudo -Script "echo `"ACTIVE=`$(systemctl is-active $unit)`"; systemctl stop $unit 2>/dev/null || true; sleep 2; echo `"USED=`$(awk '/^MemTotal:/ {t=`$2} /^MemFree:/ {f=`$2} /^Buffers:/ {b=`$2} /^Cached:/ {c=`$2} /^SReclaimable:/ {s=`$2} END {printf `"%d`", (t-f-b-c-s)*1000/t}' /proc/meminfo)`""
    Write-Step "minnet släppt (python3 var $(Get-Val $r 'ACTIVE')); använt minne enligt agentens mått $(Format-Permille (Get-Val $r 'USED')) %"
    $memOk = Wait-Alarm $n.MemoryAlarm 'OK' 'mem_used_percent'

    # --- historiken -------------------------------------------------------------
    Write-Section 'Larmens historik'
    $dT = @(Get-AlarmTransitions -Name $n.DiskAlarm -Since $start)
    $mT = @(Get-AlarmTransitions -Name $n.MemoryAlarm -Since $start)
    $dA = @(Get-AlarmActions -Name $n.DiskAlarm -Since $start)
    $mA = @(Get-AlarmActions -Name $n.MemoryAlarm -Since $start)
    foreach ($t in @($dT | ForEach-Object { [pscustomobject]@{ Time = $_.Time; Text = "$($n.DiskAlarm): $($_.From) till $($_.To)" } }) + @($mT | ForEach-Object { [pscustomobject]@{ Time = $_.Time; Text = "$($n.MemoryAlarm): $($_.From) till $($_.To)" } }) +
        @($dA | ForEach-Object { [pscustomobject]@{ Time = $_.Time; Text = "$($n.DiskAlarm): $($_.Summary -replace 'arn:aws:sns:[^:]+:\d+:', 'SNS ')" } }) +
        @($mA | ForEach-Object { [pscustomobject]@{ Time = $_.Time; Text = "$($n.MemoryAlarm): $($_.Summary -replace 'arn:aws:sns:[^:]+:\d+:', 'SNS ')" } }) | Sort-Object Time) {
        Write-Row $t.Time.ToString('HH:mm:ss') $t.Text
    }
    $healthyNow = @(Get-Servers | Where-Object { $_.Id -eq $srv.Id -and $_.Target -eq 'healthy' })

    $dAlarm = @($dT | Where-Object To -eq 'ALARM')[0]; $dOk = @($dT | Where-Object { $_.To -eq 'OK' -and $dAlarm -and $_.Time -gt $dAlarm.Time })[0]
    $mAlarm = @($mT | Where-Object To -eq 'ALARM')[0]; $mOk = @($mT | Where-Object { $_.To -eq 'OK' -and $mAlarm -and $_.Time -gt $mAlarm.Time })[0]
    Add-Claim ([bool]$dAlarm) "Disklarmet gick till ALARM$(if ($dAlarm) { " $($dAlarm.Time.ToString('HH:mm:ss')), $(Format-Seconds ($dAlarm.Time - $tDisk).TotalSeconds) efter att disken fylldes" })"
    Add-Claim ([bool]$dOk) "Disklarmet gick tillbaka till OK när filen var borta$(if ($dOk) { " ($($dOk.Time.ToString('HH:mm:ss')))" })"
    Add-Claim ([bool]$mAlarm) "Minneslarmet gick till ALARM$(if ($mAlarm) { " $($mAlarm.Time.ToString('HH:mm:ss')), $(Format-Seconds ($mAlarm.Time - $tMem).TotalSeconds) efter att minnet togs" })"
    Add-Claim ([bool]$mOk) "Minneslarmet gick tillbaka till OK när minnet släpptes$(if ($mOk) { " ($($mOk.Time.ToString('HH:mm:ss')))" })"
    $sent = @($dA + $mA | Where-Object { $_.Summary -match 'Successfully executed action arn:aws:sns' })
    Add-Claim ($sent.Count -ge 4) "Varje byte skickades till SNS-ämnet $($n.Topic), som mejlar driften ($($sent.Count) utskick)"
    Add-Claim ($healthyNow.Count -eq 1) "Servern $($srv.Id) klarade provet: målet är friskt efteråt"
    $defs = @(Get-AlarmState $n.DiskAlarm; Get-AlarmState $n.MemoryAlarm)
    $maxOk = @($defs | Where-Object { $_.Statistic -eq 'Maximum' -and @($_.Dimensions).Count -eq 1 -and $_.Dimensions[0].Name -eq 'AutoScalingGroupName' }).Count -eq 2
    Add-Claim $maxOk 'Larmen läser gruppens högsta värde (Maximum över gruppen), så en enda full server räcker för larm'
}
catch {
    Write-Host ''
    Write-Note "Avbrutet: $($_.Exception.Message)"
    Add-Claim $false "Skriptet kunde inte gå igenom allt: $($_.Exception.Message)"
}
finally {
    if ($srv) {
        Write-Section 'Återställt'
        try {
            $r = Invoke-Ssh -Ip $srv.PublicIp -Sudo -Script "rm -f $fill; systemctl stop $unit 2>/dev/null || true; echo `"FILL=`$([ -e $fill ] && echo kvar || echo borta)`"; echo `"MEM=`$(systemctl is-active $unit 2>/dev/null || true)`""
            $fillLeft = @($r.Output | Where-Object { $_ -like 'FILL=*' })[0]
            $memLeft = @($r.Output | Where-Object { $_ -like 'MEM=*' })[0]
            Write-Step "$fill $(if ($fillLeft -eq 'FILL=borta') { 'borta' } else { 'kunde inte kontrolleras' }), $unit $(if ($memLeft -match 'active$' -and $memLeft -notmatch 'inactive') { 'kör fortfarande' } else { 'stoppad' })"
        }
        catch { Write-Step "servern kunde inte städas: $($_.Exception.Message)" }
    }
    Close-SshKey
}

exit (Complete-Nordvik)
