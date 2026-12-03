#Requires -Version 7.2
<#
.SYNOPSIS
    Delmoment 1 och 6: värdmiljön, läst ur AWS. Ändrar ingenting.
.DESCRIPTION
    Launch template (Amazon Linux 2023, IMDSv2, krypterad disk, rollen), Auto Scaling-gruppen över två zoner,
    friska mål per zon, skalningspolicyn och månadsskiftets två schemalagda åtgärder.
#>
param(
    [string]$Company = 'nordvik',
    [string]$AwsProfile = 'mov-workspace',
    [string]$Region = 'eu-north-1'
)

# Designens siffror, från Nordviks underlag.
$Design = @{
    InstanceType = 't3.micro'
    MinSize      = 2
    MaxSize      = 6
    CpuTarget    = 60
    MonthEnd     = @{ MinSize = 4; Recurrence = '0 6 25 * *' }
    MonthStart   = @{ MinSize = 2; Recurrence = '0 6 3 * *' }
    TimeZone     = 'Europe/Stockholm'
}

Import-Module (Join-Path $PSScriptRoot 'nordvik.psm1') -Force
Initialize-Nordvik -Title 'Compute' -Company $Company -AwsProfile $AwsProfile -Region $Region
$n = Get-Names

try {
    # --- launch template ---------------------------------------------------
    $g = Get-Group
    $ltRef = $g.LaunchTemplate
    $ver = (Invoke-Aws ec2 describe-launch-template-versions --launch-template-id $ltRef.LaunchTemplateId --versions $ltRef.Version).LaunchTemplateVersions[0]
    $d = $ver.LaunchTemplateData
    $img = (Invoke-Aws ec2 describe-images --image-ids $d.ImageId).Images[0]
    $ebs = $d.BlockDeviceMappings[0].Ebs
    $profileName = ($d.IamInstanceProfile.Arn -split '/')[-1]
    $roles = @((Invoke-Aws iam get-instance-profile --instance-profile-name $profileName).InstanceProfile.Roles | ForEach-Object { $_.RoleName })
    $sgIds = @($d.NetworkInterfaces[0].Groups)
    $sgNames = @((Invoke-Aws ec2 describe-security-groups --group-ids @sgIds).SecurityGroups | ForEach-Object {
            ($_.Tags | Where-Object Key -eq 'Name').Value })
    $userData = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($d.UserData))
    $runcmd = ($userData -split "`n" | Where-Object { $_ -match 'wordpress\.sh' -and $_ -match '^\s*-\s*\[' } | Select-Object -First 1)

    Write-Section "Launch template $($ltRef.LaunchTemplateName), version $($ltRef.Version)"
    Write-Row 'Avbild (AMI)' "$($img.Name)"
    Write-Row 'Avbildens källa' "$($img.ImageId) från $($img.ImageOwnerAlias), skapad $(([datetime]$img.CreationDate).ToString('yyyy-MM-dd'))"
    Write-Row 'Storlek' $d.InstanceType
    Write-Row 'Metadata (IMDS)' "HttpTokens $($d.MetadataOptions.HttpTokens)"
    Write-Row 'Rotdisk' "$($ebs.VolumeType), $($ebs.VolumeSize) GB, $(if ($ebs.Encrypted) { 'krypterad' } else { 'okrypterad' })"
    Write-Row 'Instansprofil och roll' "$profileName med $($roles -join ', ')"
    Write-Row 'Säkerhetsgrupp' ($sgNames -join ', ')
    Write-Row 'Publik adress' $(if ($d.NetworkInterfaces[0].AssociatePublicIpAddress) { 'ja' } else { 'nej' })
    Write-Row 'Detaljerad övervakning' $(if ($d.Monitoring.Enabled) { 'på' } else { 'av' })
    Write-Row 'Startskript (cloud-init)' "$(if ($runcmd) { $runcmd.Trim() } else { 'saknas' })"

    Add-Claim ($img.Name -like 'al2023-ami-*' -and $img.ImageOwnerAlias -eq 'amazon') "Launch template: Amazon Linux 2023 från Amazon ($($img.Name))"
    Add-Claim ($d.InstanceType -eq $Design.InstanceType) "Storleken är $($Design.InstanceType), kapacitetsenheten på 30 samtidiga besökare"
    Add-Claim ($d.MetadataOptions.HttpTokens -eq 'required') 'Launch template kräver IMDSv2 (HttpTokens required)'
    Add-Claim ($ebs.Encrypted -eq $true -and $ebs.VolumeType -eq 'gp3') "Rotdisken är gp3 och krypterad ($($ebs.VolumeSize) GB)"
    Add-Claim ($roles -contains $n.WebRole) "Servrarna får rollen $($n.WebRole) genom $profileName, inga nycklar"
    Add-Claim ($d.Monitoring.Enabled -eq $false) 'Detaljerad övervakning är avstängd i launch template (grundövervakning, budgetens val)'
    Add-Claim ([bool]$runcmd) 'Varje ny server kör samma startskript (v49/wordpress.sh via cloud-init)'

    # --- gruppen -----------------------------------------------------------
    $subnetIds = @($g.VPCZoneIdentifier -split ',' | Where-Object { $_ })
    $subnets = @((Invoke-Aws ec2 describe-subnets --subnet-ids @subnetIds).Subnets | ForEach-Object {
            [pscustomobject]@{ Name = ($_.Tags | Where-Object Key -eq 'Name').Value; Zone = $_.AvailabilityZone; Cidr = $_.CidrBlock } } | Sort-Object Zone)
    $tgNames = @($g.TargetGroupARNs | ForEach-Object { ($_ -split '/')[1] })

    Write-Section "Auto Scaling-gruppen $($g.AutoScalingGroupName)"
    Write-Row 'Min, önskat, max' "$($g.MinSize), $($g.DesiredCapacity), $($g.MaxSize)"
    Write-Row 'Zoner' (($g.AvailabilityZones | Sort-Object) -join ', ')
    Write-Row 'Subnät' (($subnets | ForEach-Object { "$($_.Name) ($($_.Zone), $($_.Cidr))" }) -join ', ')
    Write-Row 'Hälsokontroll' "$($g.HealthCheckType), respit $($g.HealthCheckGracePeriod) s"
    Write-Row 'Målgrupp' ($tgNames -join ', ')
    Write-Row 'Launch template i gruppen' "$($ltRef.LaunchTemplateName) version $($ltRef.Version)"

    Add-Claim ($g.MinSize -eq $Design.MinSize -and $g.MaxSize -eq $Design.MaxSize) "Gruppen har min $($Design.MinSize) och max $($Design.MaxSize) servrar (nu önskat $($g.DesiredCapacity))"
    $zones = @($subnets | ForEach-Object Zone | Sort-Object -Unique)
    Add-Claim ($zones.Count -ge 2) "Gruppen sträcker sig över $($zones.Count) zoner: $($zones -join ' och ')"
    Add-Claim ($g.HealthCheckType -eq 'ELB') 'Gruppen byter ut en server som lastbalanseraren bedömer som sjuk (hälsokontroll ELB)'
    Add-Claim ($tgNames -contains $n.TargetGroup) "Gruppens servrar registreras i målgruppen $($n.TargetGroup)"

    # --- servrarna och målen ----------------------------------------------------
    $servers = @(Get-Servers)
    $ids = @($servers | ForEach-Object Id)
    $inst = @{}
    if ($ids.Count) {
        foreach ($r in @((Invoke-Aws ec2 describe-instances --instance-ids @ids).Reservations)) { foreach ($i in @($r.Instances)) { $inst[$i.InstanceId] = $i } }
    }
    $volIds = @($inst.Values | ForEach-Object { $_.BlockDeviceMappings | ForEach-Object { $_.Ebs.VolumeId } })
    $vols = @{}
    if ($volIds.Count) { foreach ($v in @((Invoke-Aws ec2 describe-volumes --volume-ids @volIds).Volumes)) { $vols[$v.VolumeId] = $v } }
    $rows = foreach ($s in $servers) {
        $i = $inst[$s.Id]
        $vol = $vols[$i.BlockDeviceMappings[0].Ebs.VolumeId]
        [pscustomobject]@{
            Server     = $s.Id
            Zon        = $s.Zone
            Livscykel  = $s.Lifecycle
            Mål        = $s.Target
            IMDS       = $i.MetadataOptions.HttpTokens
            Disk       = "$($vol.VolumeType) $($vol.Size) GB $(if ($vol.Encrypted) { 'krypterad' } else { 'okrypterad' })"
            Krypterad  = [bool]$vol.Encrypted
            Övervakning = $i.Monitoring.State
            Startad    = $s.Launched.ToString('yyyy-MM-dd HH:mm')
        }
    }
    Write-Section 'Servrarna i gruppen och målgruppens bedömning'
    Write-Table -Rows @($rows) -Columns 'Server', 'Zon', 'Livscykel', 'Mål', 'IMDS', 'Disk', 'Övervakning', 'Startad' -Widths 20, 12, 10, 9, 9, 21, 12, 16

    $healthy = @($servers | Where-Object { $_.Target -eq 'healthy' })
    $perZone = foreach ($z in $zones) { [pscustomobject]@{ Zone = $z; Healthy = @($healthy | Where-Object Zone -eq $z).Count } }
    Write-Row 'Friska mål per zon' (($perZone | ForEach-Object { "$($_.Zone) $($_.Healthy)" }) -join ', ')
    Add-Claim (@($perZone | Where-Object { $_.Healthy -lt 1 }).Count -eq 0 -and $perZone.Count -ge 2) "Minst ett friskt mål i varje zon ($((($perZone | ForEach-Object { "$($_.Zone) $($_.Healthy)" }) -join ', ')))"
    Add-Claim (@($rows | Where-Object { $_.IMDS -ne 'required' }).Count -eq 0 -and $rows.Count -gt 0) "Varje server i gruppen kräver IMDSv2 ($($rows.Count) av $($rows.Count))"
    Add-Claim (@($rows | Where-Object { -not $_.Krypterad }).Count -eq 0 -and $rows.Count -gt 0) 'Varje servers rotdisk är krypterad'
    Add-Claim (@($rows | Where-Object { $_.Övervakning -ne 'disabled' }).Count -eq 0 -and $rows.Count -gt 0) 'Ingen server har detaljerad övervakning påslagen'
    $fromLt = @($g.Instances | Where-Object { $_.LaunchTemplate.LaunchTemplateId -eq $ltRef.LaunchTemplateId -and $_.LaunchTemplate.Version -eq $ltRef.Version })
    Add-Claim ($fromLt.Count -eq $g.Instances.Count -and $fromLt.Count -gt 0) "Gruppens $($g.Instances.Count) servrar är startade från $($ltRef.LaunchTemplateName) version $($ltRef.Version), alltså identiska"

    # --- skalning --------------------------------------------------------------
    Write-Section 'Skalning'
    $policies = @((Invoke-Aws autoscaling describe-policies --auto-scaling-group-name $g.AutoScalingGroupName).ScalingPolicies)
    $tt = @($policies | Where-Object { $_.PolicyType -eq 'TargetTrackingScaling' })
    foreach ($p in $policies) {
        $what = if ($p.PolicyType -eq 'TargetTrackingScaling') {
            "$($p.TargetTrackingConfiguration.PredefinedMetricSpecification.PredefinedMetricType) mot $($p.TargetTrackingConfiguration.TargetValue) %"
        }
        else { $p.PolicyType }
        Write-Row 'Policy' "$($p.PolicyType): $what"
    }
    $ttOk = $tt.Count -ge 1 -and $tt[0].TargetTrackingConfiguration.PredefinedMetricSpecification.PredefinedMetricType -eq 'ASGAverageCPUUtilization' -and
        [double]$tt[0].TargetTrackingConfiguration.TargetValue -eq $Design.CpuTarget
    Add-Claim $ttOk "Target tracking håller gruppens medel-CPU kring $($Design.CpuTarget) % mellan topparna"

    $actions = @((Invoke-Aws autoscaling describe-scheduled-actions --auto-scaling-group-name $g.AutoScalingGroupName).ScheduledUpdateGroupActions)
    $tz = $null
    try { $tz = [System.TimeZoneInfo]::FindSystemTimeZoneById($Design.TimeZone) } catch { $tz = $null }
    foreach ($a in $actions) {
        $next = ''
        if ($a.PSObject.Properties['StartTime'] -and $a.StartTime) {
            $utc = ([datetime]$a.StartTime).ToUniversalTime()
            $zoneName = if ($a.PSObject.Properties['TimeZone'] -and $a.TimeZone) { $a.TimeZone } else { 'UTC' }
            $local = if ($tz -and $zoneName -eq $Design.TimeZone) { [System.TimeZoneInfo]::ConvertTimeFromUtc($utc, $tz) } else { $utc }
            $next = ", nästa gång $($local.ToString('yyyy-MM-dd HH:mm')) $zoneName"
        }
        $minText = if ($a.PSObject.Properties['MinSize'] -and $null -ne $a.MinSize) { "min $($a.MinSize)" } else { 'min oförändrat' }
        $tzText = if ($a.PSObject.Properties['TimeZone']) { $a.TimeZone } else { '' }
        Write-Row 'Schemalagd åtgärd' "'$($a.Recurrence)' $tzText, $minText$next"
    }
    foreach ($want in @(@{ Name = 'Månadsskiftet'; Spec = $Design.MonthEnd; Text = 'den 25:e kl 06:00' }, @{ Name = 'Månadens början'; Spec = $Design.MonthStart; Text = 'den 3:e kl 06:00' })) {
        $hit = @($actions | Where-Object {
                $_.PSObject.Properties['Recurrence'] -and $_.Recurrence -eq $want.Spec.Recurrence -and $_.PSObject.Properties['MinSize'] -and
                $_.MinSize -eq $want.Spec.MinSize -and $_.PSObject.Properties['TimeZone'] -and $_.TimeZone -eq $Design.TimeZone })
        Add-Claim ($hit.Count -eq 1) "$($want.Name): min $($want.Spec.MinSize) servrar $($want.Text) svensk tid ('$($want.Spec.Recurrence)' $($Design.TimeZone))"
    }
}
catch {
    Write-Host ''
    Write-Note "Avbrutet: $($_.Exception.Message)"
    Add-Claim $false "Skriptet kunde inte läsa allt: $($_.Exception.Message)"
}

exit (Complete-Nordvik)
