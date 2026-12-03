#Requires -Version 7.2
<#
.SYNOPSIS
    Delmoment 6: en server faller bort. Sidan ska svara hela tiden och gruppen ska ersätta servern själv.
.DESCRIPTION
    Proben hämtar sidan varje sekund. En server avslutas med terminate-instance-in-auto-scaling-group utan att
    gruppens önskade antal minskas. Skriptet väntar tills två mål är friska igen och visar probens siffror, när
    ersättaren var frisk och att testfilen från filer.ps1 finns kvar. Gruppen återställer sig själv.
#>
param(
    [string]$Company = 'nordvik',
    [string]$AwsProfile = 'mov-workspace',
    [string]$Region = 'eu-north-1',
    [int]$TimeoutMinutes = 25
)

Import-Module (Join-Path $PSScriptRoot 'nordvik.psm1') -Force
Initialize-Nordvik -Title 'En server faller bort' -Company $Company -AwsProfile $AwsProfile -Region $Region
$n = Get-Names
$probe = $null

try {
    $url = Get-SiteUrl
    $tgArn = (Get-TargetGroup).TargetGroupArn
    $fileUrl = $url + "wp-content/uploads/$($n.Company)-test.txt"
    $before = @(Get-Servers -TargetGroupArn $tgArn | Sort-Object Zone, Id)
    $healthyBefore = @($before | Where-Object Target -eq 'healthy')
    $fileBefore = Get-Page -Url $fileUrl
    Write-Section 'Före'
    foreach ($s in $before) { Write-Row $s.Id "$($s.Zone), $($s.Lifecycle), målet $($s.Target)" }
    Write-Row 'Testfilen' "HTTP $($fileBefore.Code)"
    if ($healthyBefore.Count -lt 2) { throw "Det behövs två friska mål före provet, nu $($healthyBefore.Count)." }
    $victim = $healthyBefore[0]
    $desired = (Get-Group).DesiredCapacity

    Write-Section 'Provet'
    $probe = Start-Probe -Url $url
    Start-Sleep -Seconds 10
    $t0 = Get-Date
    $act = (Invoke-Aws autoscaling terminate-instance-in-auto-scaling-group --instance-id $victim.Id --no-should-decrement-desired-capacity).Activity
    Write-Step "avslutar $($victim.Id) i $($victim.Zone): $($act.Description)"
    $replacement = $null
    $healthyAfter = $null
    $waited = Wait-Until -TimeoutSec ($TimeoutMinutes * 60) -IntervalSec 15 -Check {
        $now = @(Get-Servers -TargetGroupArn $tgArn)
        $new = @($now | Where-Object { $_.Id -notin $before.Id })
        $h = @($now | Where-Object { $_.Target -eq 'healthy' -and $_.Id -ne $victim.Id })
        $script:replacement = $new | Select-Object -First 1
        $status = "friska mål $($h.Count)" + $(if ($new.Count) { ", ersättaren $($new[0].Id) i $($new[0].Zone): $($new[0].Lifecycle), målet $($new[0].Target)" } else { ', ingen ersättare än' })
        [pscustomobject]@{ Done = ($h.Count -ge 2 -and $new.Count -ge 1 -and @($h | Where-Object { $_.Id -in $new.Id }).Count -ge 1); Status = $status }
    }
    $replacement = $script:replacement
    Start-Sleep -Seconds 10
    $result = Stop-Probe -Probe $probe
    $fileAfter = Get-Page -Url $fileUrl
    $alb = Wait-AlbStats -From $result.Started -To $result.Stopped

    Write-Section 'Resultat'
    Write-Probe $result
    Write-AlbStats $alb
    Write-Row 'Avslutad server' "$($victim.Id) i $($victim.Zone), $($t0.ToString('HH:mm:ss'))"
    if ($replacement) { Write-Row 'Ersättare' "$($replacement.Id) i $($replacement.Zone), startad $($replacement.Launched.ToString('HH:mm:ss'))" }
    Write-Row 'Två friska mål igen efter' $(if ($null -ne $waited) { Format-Seconds $waited } else { "inte inom $TimeoutMinutes min" })
    Write-Row 'Testfilen efteråt' "HTTP $($fileAfter.Code)"
    $acts = @(Get-GroupActivities -Since $t0.AddSeconds(-30))
    foreach ($a in $acts) { Write-Row "Aktivitet $($a.Time.ToString('HH:mm:ss'))" "$($a.Description) ($($a.Status))" }

    Add-Claim ($result.Failures -eq 0) $(if ($result.Failures -eq 0) { "Sidan svarade hela tiden: $($result.Requests) anrop, 0 fel" } else {
            "Sidan svarade inte på allt: $($result.Failures) av $($result.Requests) anrop misslyckades ($($result.FailureCodes)), längsta avbrott $(Format-Seconds $result.LongestGap)" })
    Add-Claim ([bool]$replacement) "Gruppen startade en ersättare själv$(if ($replacement) { ": $($replacement.Id) i $($replacement.Zone)" })"
    Add-Claim ($null -ne $waited) "Två friska mål igen $(if ($null -ne $waited) { "efter $(Format-Seconds $waited)" } else { "saknas efter $TimeoutMinutes min" })"
    Add-Claim ($replacement -and $replacement.Zone -eq $victim.Zone) "Ersättaren startade i samma zon som den avslutade ($($victim.Zone)), gruppen håller zonerna i balans"
    Add-Claim ((Get-Group).DesiredCapacity -eq $desired) "Gruppens önskade antal är oförändrat ($desired)"
    Add-Claim ($fileBefore.Code -eq 200 -and $fileAfter.Code -eq 200) 'Testfilen finns kvar efter bytet: filerna ligger på EFS, inte på servern'
}
catch {
    Write-Host ''
    Write-Note "Avbrutet: $($_.Exception.Message)"
    Add-Claim $false "Skriptet kunde inte gå igenom allt: $($_.Exception.Message)"
}
finally {
    if ($probe -and -not $probe.Result) { $null = Stop-Probe -Probe $probe }
}

exit (Complete-Nordvik)
