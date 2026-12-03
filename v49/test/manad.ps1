#Requires -Version 7.2
<#
.SYNOPSIS
    Delmoment 6: månadsskiftet. En schemalagd åtgärd höjer gruppen till fyra servrar vid en bestämd tid. Samma
    last som i last.ps1 håller sig då under 70 % CPU.
.DESCRIPTION
    Skriptet lägger en engångsåtgärd <företag>-monthend-test två minuter fram med min 4, samma sorts åtgärd som
    månadsskiftets den 25:e. När fyra mål är friska körs lasten. Till sist tas åtgärden bort och gruppen
    sätts tillbaka till min 2 och önskat 2, även om skriptet avbryts.
    Lasten har en fast takt, -RatePerSecond: ungefär det som last.ps1:s 20 trådar fick ut av två servrar
    (cirka 2 000 anrop i minuten) när de gick över 70 %. Trådar utan paus skulle i stället pressa fyra servrar
    lika hårt som två, eftersom de skickar nästa anrop så fort svaret kommit.
#>
param(
    [string]$Company = 'nordvik',
    [string]$AwsProfile = 'mov-workspace',
    [string]$Region = 'eu-north-1',
    [int]$Workers = 20,
    [double]$Minutes = 8,
    [double]$RatePerSecond = 30,
    [int]$MinSize = 4,
    [int]$TimeoutMinutes = 25
)

Import-Module (Join-Path $PSScriptRoot 'nordvik.psm1') -Force
Initialize-Nordvik -Title 'Månadsskiftet' -Company $Company -AwsProfile $AwsProfile -Region $Region
$n = Get-Names
$load = $null
$actionName = "$($n.Company)-monthend-test"
$created = $false
$origMin = $null

try {
    $url = Get-SiteUrl
    $g = Get-Group
    $origMin = $g.MinSize
    $monthEnd = @((Invoke-Aws autoscaling describe-scheduled-actions --auto-scaling-group-name $n.Group).ScheduledUpdateGroupActions |
        Where-Object { $_.PSObject.Properties['Recurrence'] -and $_.Recurrence -eq '0 6 25 * *' })[0]
    Write-Section 'Före'
    Write-Row 'Gruppen' "min $($g.MinSize), önskat $($g.DesiredCapacity), max $($g.MaxSize)"
    Write-Row 'Friska mål' "$(@(Get-HealthyTargets).Count)"
    if ($monthEnd) { Write-Row 'Månadsskiftets åtgärd' "'$($monthEnd.Recurrence)' $($monthEnd.TimeZone), min $($monthEnd.MinSize)" }

    Write-Section 'Den schemalagda åtgärden'
    $at = (Get-Date).AddMinutes(2)
    $at = $at.AddSeconds(-$at.Second)
    if (($at - (Get-Date)).TotalSeconds -lt 90) { $at = $at.AddMinutes(1) }
    $null = Invoke-Aws autoscaling put-scheduled-update-group-action --auto-scaling-group-name $n.Group --scheduled-action-name $actionName `
        --start-time (Get-AwsTime $at) --min-size $MinSize
    $created = $true
    Write-Step "$actionName lagd till $($at.ToString('HH:mm:ss')) med min $MinSize"

    $script:fired = $null
    $waited = Wait-Until -TimeoutSec ($TimeoutMinutes * 60) -IntervalSec 15 -Check {
        $acts = @(Get-GroupActivities -Since $at.AddMinutes(-1) | Where-Object { $_.Cause -match 'scheduled action' })
        if (-not $script:fired -and $acts.Count) { $script:fired = $acts[0] }
        $srv = @(Get-Servers)
        $h = @($srv | Where-Object Target -eq 'healthy')
        $g2 = Get-Group
        [pscustomobject]@{ Done = ($h.Count -ge $MinSize -and $script:fired); Status = "min $($g2.MinSize), önskat $($g2.DesiredCapacity), friska mål $($h.Count)$(if ($script:fired) { ', åtgärden har körts' })" }
    }
    $fourAt = Get-Date
    $fired = $script:fired
    if ($null -eq $waited) { throw "Gruppen nådde inte $MinSize friska mål inom $TimeoutMinutes min." }
    $hNow = @(Get-HealthyTargets)
    Write-Row 'Åtgärden kördes' $(if ($fired) { "$($fired.Time.ToString('HH:mm:ss')): $($fired.Description)" } else { 'syns inte' })
    Write-Row "$MinSize friska mål" "$($fourAt.ToString('HH:mm:ss')), $(Format-Seconds ($fourAt - $at).TotalSeconds) efter åtgärdens tid"
    Write-Row 'Per zon' ((@($hNow | Group-Object Zone | Sort-Object Name | ForEach-Object { "$($_.Name) $($_.Count)" })) -join ', ')

    # De nya servrarna får en stund på sig efter starten innan lasten börjar.
    Start-Sleep -Seconds 120
    Write-Section "Lasten på $MinSize servrar: $(Format-Number $RatePerSecond) anrop per sekund i $(Format-Number $Minutes) minuter"
    $load = Start-Load -Url $url -Workers $Workers -Minutes $Minutes -RatePerSecond $RatePerSecond
    $rows = @(Watch-Load -Load $load)
    $loadStart = $load.Start; $loadEnd = Get-Date
    $total = ($rows | Measure-Object Ok -Sum).Sum; $bad = ($rows | Measure-Object Bad -Sum).Sum
    Write-Row 'Summa' "$(Format-Number $total) lyckade anrop, $bad fel, i snitt $(Format-Number ($total / ($loadEnd - $loadStart).TotalSeconds) 1) per sekund"

    $null = Wait-Until -TimeoutSec 900 -IntervalSec 30 -Check {
        $cpu = @(Get-GroupCpu -From $loadStart.AddMinutes(-5) -To (Get-Date))
        $covered = $cpu.Count -gt 0 -and $cpu[-1].Time -ge $loadEnd.AddMinutes(-5)
        [pscustomobject]@{ Done = $covered; Status = "senaste CPU-period $(if ($cpu.Count) { $cpu[-1].Time.ToString('HH:mm') } else { 'saknas' })" }
    }
    $cpu = @(Get-GroupCpu -From $loadStart.AddMinutes(-5) -To $loadEnd)
    $inLoad = @($cpu | Where-Object { $_.Time -ge $loadStart.AddMinutes(-4) -and $_.Time -le $loadEnd })
    Write-Section 'Gruppens CPU per femminutersperiod'
    Write-Table -Rows @($cpu | ForEach-Object { [pscustomobject]@{ Period = $_.Time.ToString('HH:mm'); Medel = "$(Format-Number $_.Average 1) %"; Max = "$(Format-Number $_.Maximum 1) %" } }) -Columns 'Period', 'Medel', 'Max' -Widths 10, 12, 12
    $peak = ($inLoad | Measure-Object Average -Maximum).Maximum
    $cpuAlarm = @(Get-AlarmTransitions -Name $n.CpuAlarm -Since $loadStart | Where-Object To -eq 'ALARM')

    Add-Claim ([bool]$fired) "Den schemalagda åtgärden kördes på utsatt tid ($($at.ToString('HH:mm'))) och höjde gruppen till min $MinSize"
    Add-Claim ($hNow.Count -ge $MinSize) "$($hNow.Count) friska mål $(Format-Seconds ($fourAt - $at).TotalSeconds) efter åtgärdens tid"
    Add-Claim (@($hNow | ForEach-Object Zone | Sort-Object -Unique).Count -ge 2) "Servrarna delas över zonerna: $((@($hNow | Group-Object Zone | Sort-Object Name | ForEach-Object { "$($_.Name) $($_.Count)" })) -join ', ')"
    Add-Claim ($inLoad.Count -gt 0 -and $peak -lt 70) "$(Format-Number $RatePerSecond) anrop per sekund, ungefär takten som tog två servrar över 70 % i last.ps1, håller $MinSize servrar under 70 % (högst $(if ($inLoad.Count) { Format-Number $peak 1 } else { '?' }) % i medel per femminutersperiod)"
    Add-Claim ($cpuAlarm.Count -eq 0) 'CPU-larmet gick inte till ALARM under lasten'
}
catch {
    Write-Host ''
    Write-Note "Avbrutet: $($_.Exception.Message)"
    Add-Claim $false "Skriptet kunde inte gå igenom allt: $($_.Exception.Message)"
}
finally {
    Stop-Load -Load $load
    Write-Section 'Återställt'
    if ($created) {
        $left = @((Invoke-Aws autoscaling describe-scheduled-actions --auto-scaling-group-name $n.Group --scheduled-action-names $actionName).ScheduledUpdateGroupActions)
        if ($left.Count) {
            try { $null = Invoke-Aws autoscaling delete-scheduled-action --auto-scaling-group-name $n.Group --scheduled-action-name $actionName; Write-Step "$actionName borttagen" }
            catch { Write-Step "$actionName kunde inte tas bort: $($_.Exception.Message)" }
        }
        else { Write-Step "$actionName finns inte kvar: en engångsåtgärd tas bort när den har körts" }
    }
    if ($null -ne $origMin) {
        try {
            $null = Invoke-Aws autoscaling update-auto-scaling-group --auto-scaling-group-name $n.Group --min-size $origMin --desired-capacity $origMin
            Write-Step "gruppen tillbaka till min $origMin och önskat $origMin"
            $gEnd = Get-Group
            $leftEnd = @((Invoke-Aws autoscaling describe-scheduled-actions --auto-scaling-group-name $n.Group --scheduled-action-names $actionName).ScheduledUpdateGroupActions)
            Add-Claim ($gEnd.MinSize -eq $origMin -and $gEnd.DesiredCapacity -eq $origMin -and $leftEnd.Count -eq 0) "Återställt: min $($gEnd.MinSize), önskat $($gEnd.DesiredCapacity), ingen teståtgärd kvar"
        }
        catch { Add-Claim $false "Återställningen: $($_.Exception.Message)" }
    }
}

exit (Complete-Nordvik)
