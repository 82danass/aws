#Requires -Version 7.2
<#
.SYNOPSIS
    Delmoment 6 och 7: last mot portalen. CPU över 70 % ger larm och mejl, target tracking lägger till servrar och
    Logs Insights visar loggarna från alla servrar.
.DESCRIPTION
    -Workers trådar hämtar sidan genom lastbalanseraren om och om igen i -Minutes minuter. Skriptet skriver en
    rad per minut, väntar sedan på att CPU-larmet går tillbaka till OK och visar gruppens CPU per femminutersperiod,
    larmets historik, gruppens aktiviteter och två Logs Insights-frågor över åtkomstloggen.
    Gruppen skalar in själv när lasten är borta.
#>
param(
    [string]$Company = 'nordvik',
    [string]$AwsProfile = 'mov-workspace',
    [string]$Region = 'eu-north-1',
    [int]$Workers = 20,
    [double]$Minutes = 12,
    [int]$SettleMinutes = 15
)

Import-Module (Join-Path $PSScriptRoot 'nordvik.psm1') -Force
Initialize-Nordvik -Title 'Last' -Company $Company -AwsProfile $AwsProfile -Region $Region
$n = Get-Names
$load = $null

try {
    $url = Get-SiteUrl
    $g = Get-Group
    $alarm = Get-AlarmState $n.CpuAlarm
    Write-Section 'Före'
    Write-Row 'Gruppen' "min $($g.MinSize), önskat $($g.DesiredCapacity), max $($g.MaxSize)"
    Write-Row 'Friska mål' "$(@(Get-HealthyTargets).Count)"
    Write-Row "Larmet $($n.CpuAlarm)" "$($alarm.StateValue): $($alarm.Statistic) $($alarm.MetricName) över $($alarm.Threshold) % i $($alarm.Period / 60) min"
    $desiredBefore = $g.DesiredCapacity

    Write-Section "Lasten: $Workers trådar i $(Format-Number $Minutes) minuter"
    $start = Get-Date
    $load = Start-Load -Url $url -Workers $Workers -Minutes $Minutes
    $rows = @(Watch-Load -Load $load)
    $loadEnd = Get-Date
    $total = ($rows | Measure-Object Ok -Sum).Sum; $bad = ($rows | Measure-Object Bad -Sum).Sum
    Write-Row 'Summa' "$(Format-Number $total) lyckade anrop, $bad fel"

    # Vänta på att larmet går tillbaka och att sista perioden finns i CloudWatch.
    Write-Section 'Efter lasten'
    $settled = Wait-Until -TimeoutSec ($SettleMinutes * 60) -IntervalSec 30 -Check {
        $a = Get-AlarmState $n.CpuAlarm
        $cpu = @(Get-GroupCpu -From $start.AddMinutes(-10) -To (Get-Date))
        $covered = $cpu.Count -gt 0 -and $cpu[-1].Time -ge $loadEnd.AddMinutes(-5)
        [pscustomobject]@{ Done = ($a.StateValue -eq 'OK' -and $covered); Status = "CPU-larmet $($a.StateValue), senaste CPU-period $(if ($cpu.Count) { $cpu[-1].Time.ToString('HH:mm') } else { 'saknas' })" }
    }

    $cpu = @(Get-GroupCpu -From $start.AddMinutes(-10) -To $loadEnd.AddMinutes(10))
    Write-Section 'Gruppens CPU per femminutersperiod'
    Write-Table -Rows @($cpu | ForEach-Object { [pscustomobject]@{ Period = $_.Time.ToString('HH:mm'); Medel = "$(Format-Number $_.Average 1) %"; Max = "$(Format-Number $_.Maximum 1) %" } }) -Columns 'Period', 'Medel', 'Max' -Widths 10, 12, 12
    $peak = ($cpu | Measure-Object Average -Maximum).Maximum

    Write-Section "Larmet $($n.CpuAlarm)"
    $trans = @(Get-AlarmTransitions -Name $n.CpuAlarm -Since $start)
    foreach ($t in $trans) { Write-Row $t.Time.ToString('HH:mm:ss') "$($t.From) till $($t.To)" }
    $acts = @(Get-AlarmActions -Name $n.CpuAlarm -Since $start)
    foreach ($a in $acts) { Write-Row $a.Time.ToString('HH:mm:ss') ($a.Summary -replace 'arn:aws:sns:[^:]+:\d+:', 'SNS ') }

    Write-Section 'Gruppens aktiviteter'
    $ga = @(Get-GroupActivities -Since $start)
    foreach ($a in $ga) { Write-Row $a.Time.ToString('HH:mm:ss') "$($a.Description) ($($a.Status))" }
    if (-not $ga) { Write-Note 'inga' }
    $scaleOut = @($ga | Where-Object { $_.Description -like 'Launching*' -and $_.Cause -match 'TargetTracking|policy' })
    foreach ($a in @($scaleOut | Select-Object -First 1)) {
        $m = [regex]::Match($a.Cause, 'changing the desired capacity from (\d+) to (\d+)')
        if ($m.Success) { Write-Row 'Orsak' "target tracking ändrade önskat antal från $($m.Groups[1].Value) till $($m.Groups[2].Value)" }
    }

    Write-Section "Logs Insights över $($n.AccessLog)"
    $to = Get-Date
    $perServer = @(Invoke-LogsQuery -LogGroup $n.AccessLog -From $start -To $to -Query 'stats count(*) as anrop by @logStream | sort anrop desc')
    Write-Note 'stats count(*) as anrop by @logStream | sort anrop desc'
    Write-Table -Rows $perServer -Columns '@logStream', 'anrop' -Widths 24, 10
    $errors = @(Invoke-LogsQuery -LogGroup $n.AccessLog -From $start -To $to -Query 'filter @message like /" 5\d\d / | stats count(*) as fel by @logStream')
    Write-Note ''
    Write-Note 'filter @message like /" 5\d\d / | stats count(*) as fel by @logStream'
    if ($errors.Count) { Write-Table -Rows $errors -Columns '@logStream', 'fel' -Widths 24, 10 } else { Write-Note 'inga rader med 5xx' }

    $minHealthy = ($rows | Measure-Object Healthy -Minimum).Minimum
    Add-Claim ($total -gt 0 -and $bad -le [Math]::Max(5, $total * 0.01)) "Lasten: $(Format-Number $total) lyckade anrop och $bad fel på $(Format-Number $Minutes) minuter"
    Add-Claim ($peak -gt 70) "Gruppens CPU gick över 70 % i medel under en femminutersperiod (högst $(Format-Number $peak 1) %)"
    $toAlarm = @($trans | Where-Object To -eq 'ALARM')
    $toOk = @($trans | Where-Object { $_.To -eq 'OK' -and $toAlarm.Count -and $_.Time -gt $toAlarm[0].Time })
    Add-Claim ($toAlarm.Count -ge 1) "CPU-larmet gick till ALARM$(if ($toAlarm.Count) { " $($toAlarm[0].Time.ToString('HH:mm:ss')), $(Format-Seconds ($toAlarm[0].Time - $start).TotalSeconds) efter start" })"
    Add-Claim ($toOk.Count -ge 1) "CPU-larmet gick tillbaka till OK när lasten var borta$(if ($toOk.Count) { " ($($toOk[0].Time.ToString('HH:mm:ss')))" })"
    Add-Claim (@($acts | Where-Object { $_.Summary -match 'Successfully executed action arn:aws:sns' }).Count -ge 1) "Larmet skickade till SNS-ämnet $($n.Topic), som mejlar driften"
    Add-Claim ($scaleOut.Count -ge 1) "Target tracking lade till servrar under lasten ($($scaleOut.Count) start$(if ($scaleOut.Count -ne 1) { 'er' }))"
    Add-Claim ($minHealthy -ge 2) "Ingen server föll ur under lasten: minst $minHealthy friska mål varje minut"
    Add-Claim ($perServer.Count -ge 2) "Logs Insights läser åtkomstloggen från $($perServer.Count) servrar i en fråga"
}
catch {
    Write-Host ''
    Write-Note "Avbrutet: $($_.Exception.Message)"
    Add-Claim $false "Skriptet kunde inte gå igenom allt: $($_.Exception.Message)"
}
finally {
    Stop-Load -Load $load
}

exit (Complete-Nordvik)
