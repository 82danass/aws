#Requires -Version 7.2
<#
.SYNOPSIS
    Delmoment 6: en hel zon faller bort, zonen där databasens primär ligger. Sidan ska svara från den andra zonen.
.DESCRIPTION
    AWS kan inte stänga av en zon åt oss, så skriptet gör med varje nivå det som ett zonbortfall gör:
      1. datanivån: zonens datasubnät skärs av med tillfälliga regler först i båda nätverks-ACL:erna som nekar all
         trafik till och från dess adresser (ACL:ernas egna regler och kopplingar lämnas orörda)
      2. webbnivån: gruppen får bara den andra zonens subnät; servrarna i zonen avslutas, nya startar i den andra
      3. databasen: reboot-db-instance --force-failover, standbyn i den andra zonen tar över
    Lastbalanserarens egen nod i zonen lämnas orörd; det kräver Fault Injection Service eller ARC zonal shift.
    Allt återställs efteråt, även om skriptet avbryts: ACL-reglerna, gruppens subnät och balansen över två zoner.
    Kör sedan mov plan och se att miljön stämmer med repot igen.
#>
param(
    [string]$Company = 'nordvik',
    [string]$AwsProfile = 'mov-workspace',
    [string]$Region = 'eu-north-1',
    [int]$TimeoutMinutes = 30
)

Import-Module (Join-Path $PSScriptRoot 'nordvik.psm1') -Force
Initialize-Nordvik -Title 'En zon faller bort' -Company $Company -AwsProfile $AwsProfile -Region $Region
$n = Get-Names
$probe = $null
$restoreProbe = $null
$changed = [ordered]@{ Entries = [System.Collections.Generic.List[object]]::new(); Subnets = $null }
$timeline = [System.Collections.Generic.List[object]]::new()
function Add-Event([string]$Text) { $timeline.Add([pscustomobject]@{ Time = Get-Date; Text = $Text }); Write-Step $Text }
function Get-Db { return (Invoke-Aws rds describe-db-instances --db-instance-identifier $n.Db).DBInstances[0] }
function Get-TagName($o) {
    if ($o.PSObject.Properties['Tags']) { $t = $o.Tags | Where-Object Key -eq 'Name' | Select-Object -First 1; if ($t) { return $t.Value } }
    return ''
}

try {
    $url = Get-SiteUrl
    $tgArn = (Get-TargetGroup).TargetGroupArn
    $db = Get-Db
    if ($db.DBInstanceStatus -ne 'available' -or -not $db.MultiAZ) { throw "Databasen måste vara available och Multi-AZ, nu $($db.DBInstanceStatus)." }
    $lost = $db.AvailabilityZone
    $vpc = @((Invoke-Aws ec2 describe-vpcs --filters "Name=tag:Name,Values=$($n.Vpc)").Vpcs)[0]
    $subnets = @((Invoke-Aws ec2 describe-subnets --filters "Name=vpc-id,Values=$($vpc.VpcId)").Subnets | ForEach-Object {
            [pscustomobject]@{ Name = Get-TagName $_; Id = $_.SubnetId; Zone = $_.AvailabilityZone } })
    $webNames = @($n.Subnets.web1, $n.Subnets.web2); $dataNames = @($n.Subnets.data1, $n.Subnets.data2)
    $webLost = $subnets | Where-Object { $_.Name -in $webNames -and $_.Zone -eq $lost } | Select-Object -First 1
    $webKept = $subnets | Where-Object { $_.Name -in $webNames -and $_.Zone -ne $lost } | Select-Object -First 1
    $dataLost = $subnets | Where-Object { $_.Name -in $dataNames -and $_.Zone -eq $lost } | Select-Object -First 1
    if (-not $webLost -or -not $webKept -or -not $dataLost) { throw 'Subnäten per zon hittas inte.' }
    $kept = $webKept.Zone
    $g = Get-Group
    $origSubnets = $g.VPCZoneIdentifier
    $acls = @((Invoke-Aws ec2 describe-network-acls --filters "Name=vpc-id,Values=$($vpc.VpcId)").NetworkAcls)
    $cutAcls = @($n.Acls.public, $n.Acls.private | ForEach-Object { $name = $_; $acls | Where-Object { @($_.Tags | Where-Object { $_.Key -eq 'Name' -and $_.Value -eq $name }).Count } })
    if ($cutAcls.Count -ne 2) { throw 'Nätverks-ACL:erna hittas inte.' }
    $dataLostCidr = @((Invoke-Aws ec2 describe-subnets --subnet-ids $dataLost.Id).Subnets)[0].CidrBlock
    $healthy = @(Get-HealthyTargets -TargetGroupArn $tgArn)

    Write-Section 'Före'
    Write-Row 'Zonen som faller bort' "$lost (där databasens primär ligger)"
    Write-Row 'Zonen som är kvar' $kept
    Write-Row 'Databasen' "primär $($db.AvailabilityZone), standby $($db.SecondaryAvailabilityZone)"
    Write-Row 'Friska mål' (($healthy | ForEach-Object { "$($_.Id) ($($_.Zone))" }) -join ', ')
    Write-Row 'Gruppens subnät' ((@($origSubnets -split ',') | ForEach-Object { $id = $_; ($subnets | Where-Object Id -eq $id).Name }) -join ', ')
    Write-Row 'Skärs av' "$($dataLost.Name) $dataLostCidr, i $(($cutAcls | ForEach-Object { Get-TagName $_ }) -join ' och ')"
    if ($healthy.Count -lt 2) { throw "Det behövs två friska mål före provet, nu $($healthy.Count)." }

    Write-Section 'Zonen faller bort'
    $probe = Start-Probe -Url $url
    Start-Sleep -Seconds 10
    $t0 = Get-Date

    # 1. Datanivån: en nekande regel först i varje riktning, i båda ACL:erna, för datasubnätets adresser.
    #    Webbsubnäten och den andra zonens datasubnät når det då inte. Det når inte dem heller.
    foreach ($a in $cutAcls) {
        foreach ($egress in @($false, $true)) {
            $used = @($a.Entries | Where-Object { $_.Egress -eq $egress } | ForEach-Object RuleNumber)
            $num = 1; while ($used -contains $num) { $num++ }
            $dir = if ($egress) { '--egress' } else { '--ingress' }
            $null = Invoke-Aws ec2 create-network-acl-entry --network-acl-id $a.NetworkAclId --rule-number "$num" --protocol=-1 --rule-action deny $dir --cidr-block $dataLostCidr
            $changed.Entries.Add([pscustomobject]@{ Acl = $a.NetworkAclId; Name = Get-TagName $a; Number = $num; Egress = $egress })
        }
    }
    Add-Event "$($dataLost.Name) i $lost avskuret: regel $(($changed.Entries | ForEach-Object Number | Sort-Object -Unique) -join ', ') nekar all trafik till och från $dataLostCidr"

    # 2. Webbnivån: gruppen får bara den andra zonens subnät.
    $null = Invoke-Aws autoscaling update-auto-scaling-group --auto-scaling-group-name $n.Group --vpc-zone-identifier $webKept.Id
    $changed.Subnets = $origSubnets
    Add-Event "gruppen har bara $($webKept.Name) kvar: servrarna i $lost avslutas, nya startar i $kept"

    # 3. Databasen: standbyn i den andra zonen tar över.
    $null = Invoke-Aws rds reboot-db-instance --db-instance-identifier $n.Db --force-failover
    Add-Event 'reboot-db-instance --force-failover skickat'

    $script:dbDone = $false; $script:firstHealthy = $false; $script:dbSeenReboot = $false; $script:dbAvail = $false
    $waited = Wait-Until -TimeoutSec ($TimeoutMinutes * 60) -IntervalSec 15 -Check {
        $d = Get-Db
        $srv = @(Get-Servers -TargetGroupArn $tgArn)
        $h = @($srv | Where-Object Target -eq 'healthy')
        $inLost = @($srv | Where-Object Zone -eq $lost)
        # RDS API visar den nya zonen först några minuter efter att databasen är tillgänglig igen.
        if ($d.DBInstanceStatus -ne 'available') { $script:dbSeenReboot = $true }
        if (-not $script:dbAvail -and $script:dbSeenReboot -and $d.DBInstanceStatus -eq 'available') { $script:dbAvail = $true; Add-Event 'databasen available igen efter failovern' }
        if (-not $script:dbDone -and $d.AvailabilityZone -eq $kept) { $script:dbDone = $true; Add-Event "RDS API visar primären i $kept" }
        $newHealthy = @($h | Where-Object { $_.Zone -eq $kept -and $_.Id -notin $healthy.Id })
        if (-not $script:firstHealthy -and $newHealthy.Count -ge 1) { $script:firstHealthy = $true; Add-Event "första nya servern i $kept frisk: $($newHealthy[0].Id)" }
        $recent = @($probe.State.Log.ToArray() | Where-Object { $_.Time -gt (Get-Date).AddSeconds(-20) })
        $pageOk = $recent.Count -ge 10 -and @($recent | Where-Object { -not $_.Ok }).Count -eq 0
        $done = $script:dbDone -and $h.Count -ge 2 -and @($h | Where-Object Zone -ne $kept).Count -eq 0 -and $inLost.Count -eq 0 -and $pageOk
        $status = "databasen $($d.DBInstanceStatus) i $($d.AvailabilityZone); friska mål $($h.Count) ($((@($h | ForEach-Object Zone | Sort-Object -Unique)) -join ', ')); servrar kvar i $lost $($inLost.Count); sidan $(if ($pageOk) { 'svarar' } else { 'svarar inte stabilt' })"
        [pscustomobject]@{ Done = $done; Status = $status }
    }
    if ($null -ne $waited) { Add-Event "sidan svarar från $kept med två friska mål" }
    Start-Sleep -Seconds 20
    $result = Stop-Probe -Probe $probe
    $alb = Wait-AlbStats -From $result.Started -To $result.Stopped
    $dbAfter = Get-Db
    $after = @(Get-Servers -TargetGroupArn $tgArn)
    $hAfter = @($after | Where-Object Target -eq 'healthy')

    Write-Section 'Resultat under bortfallet'
    foreach ($e in $timeline) { Write-Row "$($e.Time.ToString('HH:mm:ss')) (+$(Format-Seconds ($e.Time - $t0).TotalSeconds))" $e.Text }
    Write-Row 'Databasens primär' "$($dbAfter.AvailabilityZone) (var $lost)"
    Write-Row 'Friska mål' (($hAfter | ForEach-Object { "$($_.Id) ($($_.Zone))" }) -join ', ')
    Write-Probe $result
    Write-AlbStats $alb

    Add-Claim ($dbAfter.AvailabilityZone -eq $kept) "Databasens primär flyttade till $kept när $lost föll bort"
    Add-Claim ($hAfter.Count -ge 2 -and @($hAfter | Where-Object Zone -ne $kept).Count -eq 0) "Gruppen ersatte zonens servrar i $($kept): $($hAfter.Count) friska mål, alla i $kept"
    Add-Claim ($null -ne $waited) "Sidan svarar från en zon: $(if ($null -ne $waited) { "stabil efter $(Format-Seconds $waited)" } else { "inte stabil inom $TimeoutMinutes min" })"
    Add-Claim ($result.LongestGap -lt 600) "Sidans längsta avbrott $(Format-Seconds $result.LongestGap) ($($result.Failures) av $($result.Requests) anrop misslyckades)"
}
catch {
    Write-Host ''
    Write-Note "Avbrutet: $($_.Exception.Message)"
    Add-Claim $false "Skriptet kunde inte gå igenom allt: $($_.Exception.Message)"
}
finally {
    if ($probe -and -not $probe.Result) { $null = Stop-Probe -Probe $probe }
    Write-Section 'Återställt'
    $restored = $true
    if ($changed.Entries.Count -or $changed.Subnets) {
        try { $restoreProbe = Start-Probe -Url (Get-SiteUrl) } catch { $restoreProbe = $null }
    }
    foreach ($e in $changed.Entries) {
        try {
            $dir = if ($e.Egress) { '--egress' } else { '--ingress' }
            $null = Invoke-Aws ec2 delete-network-acl-entry --network-acl-id $e.Acl --rule-number "$($e.Number)" $dir
            Write-Step "regel $($e.Number) $(if ($e.Egress) { 'ut' } else { 'in' }) borttagen ur $($e.Name)"
        }
        catch { $restored = $false; Write-Step "regel $($e.Number) i $($e.Name) kunde inte tas bort: $($_.Exception.Message)" }
    }
    if ($changed.Subnets) {
        try {
            $null = Invoke-Aws autoscaling update-auto-scaling-group --auto-scaling-group-name $n.Group --vpc-zone-identifier $changed.Subnets
            Write-Step 'gruppen har båda zonernas subnät igen, den balanserar själv'
            $tgArn2 = (Get-TargetGroup).TargetGroupArn
            $back = Wait-Until -TimeoutSec ($TimeoutMinutes * 60) -IntervalSec 15 -Check {
                $g2 = Get-Group
                $srv = @(Get-Servers -TargetGroupArn $tgArn2)
                $h = @($srv | Where-Object Target -eq 'healthy')
                $zonesH = @($h | ForEach-Object Zone | Sort-Object -Unique)
                $done = $zonesH.Count -ge 2 -and $srv.Count -eq $g2.DesiredCapacity -and @($srv | Where-Object { $_.Lifecycle -ne 'InService' -or $_.Target -ne 'healthy' }).Count -eq 0
                [pscustomobject]@{ Done = $done; Status = "friska mål $($h.Count) i $($zonesH -join ', '); servrar i gruppen $($srv.Count) av $($g2.DesiredCapacity)" }
            }
            if ($null -ne $back) { Write-Step "balanserat över två zoner efter $(Format-Seconds $back)" }
            else { $restored = $false; Write-Step "gruppen är inte balanserad över två zoner inom $TimeoutMinutes min" }
        }
        catch { $restored = $false; Write-Step "gruppens subnät kunde inte sättas tillbaka: $($_.Exception.Message)" }
    }
    if ($restoreProbe) {
        $rp = Stop-Probe -Probe $restoreProbe
        Write-Row 'Sidan under återställningen' "$($rp.Requests) anrop, $($rp.Failures) fel, längsta avbrott $(Format-Seconds $rp.LongestGap)"
    }
    # Läs tillbaka det som ändrades.
    try {
        if ($changed.Entries.Count) {
            $left = @((Invoke-Aws ec2 describe-network-acls --filters "Name=vpc-id,Values=$($vpc.VpcId)").NetworkAcls | ForEach-Object { $_.Entries } |
                Where-Object { $_.CidrBlock -eq $dataLostCidr -and $_.RuleAction -eq 'deny' })
            Add-Claim ($left.Count -eq 0) "Återställt: inga nekande regler för $($dataLost.Name) kvar, ACL:erna är som i mallen"
        }
        if ($changed.Subnets) {
            $gNow = Get-Group
            $hNow = @(Get-HealthyTargets)
            Add-Claim ($gNow.VPCZoneIdentifier -eq $changed.Subnets -and @($hNow | ForEach-Object Zone | Sort-Object -Unique).Count -ge 2) `
                "Återställt: gruppen har båda subnäten igen, friska mål i $((@($hNow | ForEach-Object Zone | Sort-Object -Unique)) -join ' och ')"
        }
    }
    catch { $restored = $false; Write-Step "återställningen kunde inte läsas tillbaka: $($_.Exception.Message)" }
    if (-not $restored) { Add-Claim $false 'Återställningen gick igenom' }
    if ($changed.Entries.Count -or $changed.Subnets) { Write-Note 'Kör nu mov plan: den ska inte visa några ändringar.' }
}

exit (Complete-Nordvik)
