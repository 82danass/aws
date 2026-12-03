#Requires -Version 7.2
<#
.SYNOPSIS
    Delmoment 4: databasen, de delade filerna och backupen, lästa ur AWS. På en server, som serverns egen roll:
    att skriva backup går, att radera nekas.
.DESCRIPTION
    RDS Multi-AZ (primär och standby i var sin zon), EFS i båda zonerna, bucketen (versionering, Block Public
    Access, kryptering, 30-dagarsreglerna) och dagens dump i den. Saknas dagens dump startas backupen på en server.
    Testobjektet som servern skriver tas bort igen av dig, eftersom servern inte får radera.
#>
param(
    [string]$Company = 'nordvik',
    [string]$AwsProfile = 'mov-workspace',
    [string]$Region = 'eu-north-1'
)

Import-Module (Join-Path $PSScriptRoot 'nordvik.psm1') -Force
Initialize-Nordvik -Title 'Databas, filer och backup' -Company $Company -AwsProfile $AwsProfile -Region $Region
$n = Get-Names
$testKey = $null
$testVersion = $null
$bucket = $null

function Get-TagName($o) {
    if ($o.PSObject.Properties['Tags']) { $t = $o.Tags | Where-Object Key -eq 'Name' | Select-Object -First 1; if ($t) { return $t.Value } }
    return ''
}

try {
    # --- databasen -------------------------------------------------------------
    $db = (Invoke-Aws rds describe-db-instances --db-instance-identifier $n.Db).DBInstances[0]
    $dbSubnets = @($db.DBSubnetGroup.Subnets | ForEach-Object { $_.SubnetAvailabilityZone.Name } | Sort-Object)
    Write-Section "Databasen $($n.Db)"
    Write-Row 'Motor och storlek' "$($db.Engine) $($db.EngineVersion), $($db.DBInstanceClass)"
    Write-Row 'Status' $db.DBInstanceStatus
    Write-Row 'Multi-AZ' "$(if ($db.MultiAZ) { 'ja' } else { 'nej' }): primär i $($db.AvailabilityZone), standby i $($db.SecondaryAvailabilityZone)"
    Write-Row 'Lagring' "$($db.StorageType) $($db.AllocatedStorage) GB, $(if ($db.StorageEncrypted) { 'krypterad' } else { 'okrypterad' })"
    Write-Row 'Automatisk backup i RDS' "$($db.BackupRetentionPeriod) dag(ar)"
    Write-Row 'Subnätgrupp' "$($db.DBSubnetGroup.DBSubnetGroupName) i $($dbSubnets -join ', ')"
    Write-Row 'Lösenordet' "i Secrets Manager (ManageMasterUserPassword), status $($db.MasterUserSecret.SecretStatus)"
    Add-Claim ($db.MultiAZ -and $db.SecondaryAvailabilityZone -and $db.AvailabilityZone -ne $db.SecondaryAvailabilityZone) `
        "Databasen är Multi-AZ: primär i $($db.AvailabilityZone), standby i $($db.SecondaryAvailabilityZone)"
    Add-Claim ($db.StorageEncrypted -eq $true) 'Databasens lagring är krypterad'
    Add-Claim ($db.BackupRetentionPeriod -ge 1) "RDS sparar automatisk backup $($db.BackupRetentionPeriod) dag (Free-planens gräns), de 30 dagarna ligger i S3"
    Add-Claim ($db.PSObject.Properties['MasterUserSecret'] -and $db.MasterUserSecret.SecretStatus -eq 'active') 'Databasens lösenord hanteras av RDS i Secrets Manager'

    # --- filerna -------------------------------------------------------------
    $fs = @((Invoke-Aws efs describe-file-systems).FileSystems | Where-Object { $_.Name -eq $n.Files })[0]
    if (-not $fs) { throw "EFS $($n.Files) finns inte." }
    $life = @((Invoke-Aws efs describe-lifecycle-configuration --file-system-id $fs.FileSystemId).LifecyclePolicies)
    $mts = @((Invoke-Aws efs describe-mount-targets --file-system-id $fs.FileSystemId).MountTargets)
    $subs = @{}
    if ($mts.Count) { foreach ($s in @((Invoke-Aws ec2 describe-subnets --subnet-ids @($mts | ForEach-Object SubnetId)).Subnets)) { $subs[$s.SubnetId] = Get-TagName $s } }
    Write-Section "Filerna $($n.Files)"
    Write-Row 'Filsystem' "$($fs.FileSystemId), $(if ($fs.Encrypted) { 'krypterat' } else { 'okrypterat' }), $($fs.PerformanceMode), $($fs.ThroughputMode)"
    Write-Row 'Livscykel' ((@($life | ForEach-Object { if ($_.PSObject.Properties['TransitionToIA']) { "till IA $($_.TransitionToIA)" } elseif ($_.PSObject.Properties['TransitionToPrimaryStorageClass']) { "tillbaka $($_.TransitionToPrimaryStorageClass)" } })) -join ', ')
    Write-Row 'Storlek nu' "$(Format-Number ($fs.SizeInBytes.Value / 1MB) 1) MB"
    $mtRows = foreach ($m in $mts | Sort-Object AvailabilityZoneName) {
        [pscustomobject]@{ Monteringspunkt = $m.MountTargetId; Zon = $m.AvailabilityZoneName; Subnät = $subs[$m.SubnetId]; Adress = $m.IpAddress; Läge = $m.LifeCycleState }
    }
    Write-Table -Rows @($mtRows) -Columns 'Monteringspunkt', 'Zon', 'Subnät', 'Adress', 'Läge' -Widths 24, 12, 14, 14, 10
    $mtZones = @($mts | Where-Object LifeCycleState -eq 'available' | ForEach-Object AvailabilityZoneName | Sort-Object -Unique)
    Add-Claim ($mtZones.Count -ge 2) "EFS har en monteringspunkt i varje zon ($($mtZones -join ', ')), i datasubnäten"
    Add-Claim ($fs.Encrypted -eq $true) 'EFS är krypterat'
    Add-Claim (@($life | Where-Object { $_.PSObject.Properties['TransitionToIA'] -and $_.TransitionToIA -eq 'AFTER_30_DAYS' }).Count -eq 1) 'Filer som inte rörts på 30 dagar flyttas till Infrequent Access'

    # --- bucketen ------------------------------------------------------------------
    $bucket = @((Invoke-Aws s3api list-buckets --query "Buckets[?starts_with(Name, '$($n.BucketPrefix)')].Name"))[0]
    if (-not $bucket) { throw "Ingen bucket som börjar med $($n.BucketPrefix)." }
    $loc = (Invoke-Aws s3api get-bucket-location --bucket $bucket).LocationConstraint
    $ver = Invoke-Aws s3api get-bucket-versioning --bucket $bucket
    $pab = (Invoke-Aws s3api get-public-access-block --bucket $bucket).PublicAccessBlockConfiguration
    $enc = (Invoke-Aws s3api get-bucket-encryption --bucket $bucket).ServerSideEncryptionConfiguration.Rules[0].ApplyServerSideEncryptionByDefault.SSEAlgorithm
    $rules = @((Invoke-Aws s3api get-bucket-lifecycle-configuration --bucket $bucket).Rules)
    Write-Section "Backupen $bucket"
    Write-Row 'Region' $loc
    Write-Row 'Versionering' $(if ($ver -and $ver.PSObject.Properties['Status']) { $ver.Status } else { 'av' })
    Write-Row 'Block Public Access' ("BlockPublicAcls $($pab.BlockPublicAcls), IgnorePublicAcls $($pab.IgnorePublicAcls), BlockPublicPolicy $($pab.BlockPublicPolicy), RestrictPublicBuckets $($pab.RestrictPublicBuckets)".ToLowerInvariant() -replace 'blockpublicacls', 'BlockPublicAcls' -replace 'ignorepublicacls', 'IgnorePublicAcls' -replace 'blockpublicpolicy', 'BlockPublicPolicy' -replace 'restrictpublicbuckets', 'RestrictPublicBuckets')
    Write-Row 'Kryptering' $enc
    foreach ($r in $rules) {
        $prefix = if ($r.PSObject.Properties['Filter'] -and $r.Filter.PSObject.Properties['Prefix']) { $r.Filter.Prefix } elseif ($r.PSObject.Properties['Prefix']) { $r.Prefix } else { '' }
        $what = @()
        if ($r.PSObject.Properties['Expiration'] -and $r.Expiration.PSObject.Properties['Days']) { $what += "tas bort efter $($r.Expiration.Days) dagar" }
        if ($r.PSObject.Properties['NoncurrentVersionExpiration']) { $what += "gamla versioner efter $($r.NoncurrentVersionExpiration.NoncurrentDays) dag(ar)" }
        if ($r.PSObject.Properties['AbortIncompleteMultipartUpload']) { $what += "halva uppladdningar efter $($r.AbortIncompleteMultipartUpload.DaysAfterInitiation) dag" }
        Write-Row "Regel $($r.ID)" "$(if ($prefix) { $prefix } else { 'hela bucketen' }): $($what -join ', ') ($($r.Status))"
    }
    function Get-Rule([string]$p) {
        return @($rules | Where-Object { $_.Status -eq 'Enabled' -and (($_.PSObject.Properties['Filter'] -and $_.Filter.PSObject.Properties['Prefix'] -and $_.Filter.Prefix -eq $p) -or ($_.PSObject.Properties['Prefix'] -and $_.Prefix -eq $p)) })[0]
    }
    $dbRule = Get-Rule 'db/'; $fileRule = Get-Rule 'files/'
    Add-Claim ($loc -eq 'eu-north-1') "Backupen ligger i Sverige ($loc)"
    Add-Claim ($ver -and $ver.PSObject.Properties['Status'] -and $ver.Status -eq 'Enabled') 'Versionering är på: en överskriven fil finns kvar som äldre version'
    Add-Claim ($pab.BlockPublicAcls -and $pab.IgnorePublicAcls -and $pab.BlockPublicPolicy -and $pab.RestrictPublicBuckets) 'Block Public Access är på i alla fyra delarna'
    Add-Claim ($enc -in @('AES256', 'aws:kms', 'aws:kms:dsse')) "Backupen krypteras i vila ($enc)"
    Add-Claim ($dbRule -and $dbRule.PSObject.Properties['Expiration'] -and $dbRule.Expiration.Days -eq 30) 'Dumparna under db/ sparas i 30 dagar'
    Add-Claim ($fileRule -and $fileRule.PSObject.Properties['NoncurrentVersionExpiration'] -and $fileRule.NoncurrentVersionExpiration.NoncurrentDays -eq 30) 'Filerna under files/ behåller ändrade och borttagna versioner i 30 dagar'

    # --- innehållet ------------------------------------------------------------------
    $servers = @(Get-Servers | Where-Object { $_.Lifecycle -eq 'InService' -and $_.Target -eq 'healthy' -and $_.PublicIp } | Sort-Object Zone)
    if ($servers.Count -eq 0) { throw 'Ingen frisk server att prova på.' }
    $srv = $servers[0]
    $today = (Get-Date).ToUniversalTime().ToString('yyyyMMdd')
    function Get-Dumps { return @(@((Invoke-Aws s3api list-objects-v2 --bucket $bucket --prefix 'db/').Contents) | Where-Object { $_ } | Sort-Object LastModified) }
    $dumps = Get-Dumps
    $todays = @($dumps | Where-Object { $_.Key -like "*$today*" })
    Write-Section 'Innehållet i backupen'
    if ($todays.Count -eq 0) {
        Write-Step "ingen dump från i dag ($today, UTC), backupen startas på $($srv.Id)"
        $r = Invoke-Ssh -Ip $srv.PublicIp -Sudo -Script 'systemctl start wordpress-backup.service; echo "exit=$?"; journalctl -u wordpress-backup.service -n 3 --no-pager -o cat'
        foreach ($l in $r.Output) { Write-Note "  $l" }
        $dumps = Get-Dumps
        $todays = @($dumps | Where-Object { $_.Key -like "*$today*" })
    }
    foreach ($d in @($dumps | Select-Object -Last 3)) {
        Write-Row 'Dump' "$($d.Key), $(Format-Number ($d.Size / 1KB) 1) kB, $(([datetime]$d.LastModified).ToLocalTime().ToString('yyyy-MM-dd HH:mm'))"
    }
    $files = @(@((Invoke-Aws s3api list-objects-v2 --bucket $bucket --prefix 'files/').Contents) | Where-Object { $_ })
    Write-Row 'Filer under files/' "$($files.Count)"
    foreach ($f in @($files | Sort-Object LastModified | Select-Object -Last 3)) { Write-Row 'Fil' "$($f.Key), $($f.Size) byte" }
    if ($files.Count -eq 0) { Write-Note 'files/ fylls när WordPress har uppladdade filer; filer.ps1 lägger dit en och visar den i backupen.' }
    Add-Claim ($todays.Count -ge 1) "Dagens dump av databasen finns i backupen ($(if ($todays.Count) { $todays[-1].Key } else { "ingen med $today" }))"

    # --- på servern, som serverns roll -----------------------------------------------------
    Write-Section "På servern $($srv.Id) ($($srv.Zone)), som serverns egen roll"
    $testKey = "test/$($n.Company)-data-test-$((Get-Date).ToString('yyyyMMddHHmmss')).txt"
    $remote = @"
set -u
export AWS_DEFAULT_REGION=$Region
echo "CALLER=`$(aws sts get-caller-identity --query Arn --output text 2>&1)"
keys=none
for f in /root/.aws/credentials /home/ec2-user/.aws/credentials /root/.aws/config /home/ec2-user/.aws/config; do [ -e "`$f" ] && keys="`$keys `$f"; done
env | grep -q '^AWS_ACCESS_KEY_ID=' && keys="`$keys env"
echo "KEYS=`$keys"
echo "skrivet av `$(hostname) `$(date -u +%FT%TZ)" > /tmp/backup-test.txt
one() { tr '\n' ' ' | tr -s ' '; }
out=`$(aws s3api put-object --bucket $bucket --key $testKey --body /tmp/backup-test.txt --query VersionId --output text 2>&1); rc=`$?; echo "PUT=`$rc `$(echo "`$out" | one)"
out=`$(aws s3 rm s3://$bucket/$testKey 2>&1); rc=`$?; echo "RM=`$rc `$(echo "`$out" | one)"
v=`$(aws s3api head-object --bucket $bucket --key $testKey --query VersionId --output text 2>/dev/null)
out=`$(aws s3api delete-object --bucket $bucket --key $testKey --version-id "`$v" 2>&1); rc=`$?; echo "RMV=`$rc `$(echo "`$out" | one)"
rm -f /tmp/backup-test.txt
"@
    $r = Invoke-Ssh -Ip $srv.PublicIp -Script $remote
    if ($r.ExitCode -ne 0 -and -not $r.Output) { throw "SSH till $($srv.Id) misslyckades: $($r.Error)" }
    $val = @{}
    foreach ($l in $r.Output) { if ($l -match '^(CALLER|KEYS|PUT|RM|RMV)=(.*)$') { $val[$Matches[1]] = $Matches[2].Trim() } }
    $caller = $val['CALLER']
    $put = $val['PUT']; $rm = $val['RM']; $rmv = $val['RMV']
    $putOk = $put -match '^0 (\S+)'
    if ($putOk) { $testVersion = ($put -split ' ')[1] }
    function Get-Short([string]$t) { if ($t -match '\((AccessDenied)\)') { return 'AccessDenied' }; if ($t.Length -gt 70) { return $t.Substring(0, 70) }; return $t }
    Write-Row 'Servern är' $caller
    Write-Row 'Nycklar på disken' $(if ($val['KEYS'] -eq 'none') { 'inga (~/.aws saknas, inga nyckelvariabler)' } else { $val['KEYS'] })
    Write-Row 'Testobjekt' "s3://$bucket/$testKey"
    Write-Row 'Skriva (put-object)' $(if ($putOk) { "gick, version $testVersion" } else { "gick inte: $put" })
    Write-Row 'Radera (aws s3 rm)' $(if ($rm -match '^0') { 'gick' } else { "nekas: $(Get-Short $rm)" })
    Write-Row 'Radera versionen' $(if ($rmv -match '^0') { 'gick' } else { "nekas: $(Get-Short $rmv)" })
    Add-Claim ($caller -like "*assumed-role/$($n.WebRole)/*") "Servern arbetar som rollen $($n.WebRole), tillfälliga nycklar från instansprofilen"
    Add-Claim ($val['KEYS'] -eq 'none') 'Inga nycklar ligger lagrade på servern'
    Add-Claim $putOk 'Servern skriver till backupen'
    Add-Claim ($rm -match '^[1-9]' -and $rm -match 'AccessDenied') 'Servern får inte radera i backupen: aws s3 rm nekas (AccessDenied)'
    Add-Claim ($rmv -match '^[1-9]' -and $rmv -match 'AccessDenied') 'Servern får inte radera en version heller: delete-object med versions-id nekas (AccessDenied)'
}
catch {
    Write-Host ''
    Write-Note "Avbrutet: $($_.Exception.Message)"
    Add-Claim $false "Skriptet kunde inte läsa allt: $($_.Exception.Message)"
}
finally {
    if ($bucket -and $testKey) {
        Write-Section 'Återställt'
        try {
            $versions = @(@((Invoke-Aws s3api list-object-versions --bucket $bucket --prefix $testKey).Versions) + @((Invoke-Aws s3api list-object-versions --bucket $bucket --prefix $testKey).DeleteMarkers) | Where-Object { $_ })
            foreach ($v in $versions) { $null = Invoke-Aws s3api delete-object --bucket $bucket --key $v.Key --version-id $v.VersionId }
            Write-Step "testobjektet $testKey borttaget av dig, inte av servern ($($versions.Count) version)"
        }
        catch { Write-Step "testobjektet kunde inte tas bort: $($_.Exception.Message)" }
    }
    Close-SshKey
}

exit (Complete-Nordvik)
