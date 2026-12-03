#Requires -Version 7.2
<#
.SYNOPSIS
    Delmoment 4 och 6: en fil som skrivs på en server läses på den andra och genom lastbalanseraren, via EFS.
.DESCRIPTION
    Skriver en testfil i wp-content/uploads på servern i den ena zonen, läser den på servern i den andra
    zonen och genom lastbalanseraren. Sedan körs backupen så att filen syns under files/ i bucketen.
    Testfilen ligger kvar: server.ps1 visar att den finns kvar när en server byts ut.
#>
param(
    [string]$Company = 'nordvik',
    [string]$AwsProfile = 'mov-workspace',
    [string]$Region = 'eu-north-1'
)

Import-Module (Join-Path $PSScriptRoot 'nordvik.psm1') -Force
Initialize-Nordvik -Title 'Delade filer' -Company $Company -AwsProfile $AwsProfile -Region $Region
$n = Get-Names

try {
    $servers = @(Get-Servers | Where-Object { $_.Lifecycle -eq 'InService' -and $_.Target -eq 'healthy' -and $_.PublicIp } | Sort-Object Zone, Id)
    $a = $servers | Select-Object -First 1
    $b = $servers | Where-Object { $_.Zone -ne $a.Zone } | Select-Object -First 1
    if (-not $b) { $b = $servers | Where-Object { $_.Id -ne $a.Id } | Select-Object -First 1 }
    if (-not $a -or -not $b) { throw 'Det behövs två friska servrar.' }
    $fs = @((Invoke-Aws efs describe-file-systems).FileSystems | Where-Object { $_.Name -eq $n.Files })[0]
    $name = "$($n.Company)-test.txt"
    $path = "/var/www/html/wp-content/uploads/$name"
    $content = "$($n.Company) testfil, skriven av $($a.Id) i $($a.Zone) $((Get-Date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'))"

    Write-Section 'Servrarna'
    Write-Row 'Skriver' "$($a.Id) i $($a.Zone)"
    Write-Row 'Läser' "$($b.Id) i $($b.Zone)"
    Write-Row 'Filen' $path

    $write = Invoke-Ssh -Ip $a.PublicIp -Sudo -Script @"
set -e
install -d -o apache -g apache /var/www/html/wp-content/uploads
printf '%s\n' '$content' > $path
chown apache:apache $path
echo "MOUNT=`$(findmnt -n -o SOURCE,FSTYPE --target /var/www/html)"
echo "SHA=`$(sha256sum $path | cut -c1-16)"
"@
    $read = Invoke-Ssh -Ip $b.PublicIp -Script @"
echo "MOUNT=`$(findmnt -n -o SOURCE,FSTYPE --target /var/www/html)"
echo "SHA=`$(sha256sum $path | cut -c1-16)"
echo "TEXT=`$(cat $path)"
"@
    function Get-Val($r, $k) { $l = @($r.Output | Where-Object { $_ -like "$k=*" })[0]; if ($l) { return $l.Substring($k.Length + 1) }; return '' }
    Write-Section "Skrivet på $($a.Id)"
    Write-Row 'Monterat' (Get-Val $write 'MOUNT')
    Write-Row 'Kontrollsumma' (Get-Val $write 'SHA')
    Write-Section "Läst på $($b.Id)"
    Write-Row 'Monterat' (Get-Val $read 'MOUNT')
    Write-Row 'Kontrollsumma' (Get-Val $read 'SHA')
    Write-Row 'Innehåll' (Get-Val $read 'TEXT')

    $mountA = Get-Val $write 'MOUNT'; $mountB = Get-Val $read 'MOUNT'
    Add-Claim ($write.ExitCode -eq 0 -and (Get-Val $write 'SHA')) "Filen skrevs på $($a.Id) i $($a.Zone)"
    Add-Claim ($mountA -like "$($fs.FileSystemId)*nfs4" -and $mountB -like "$($fs.FileSystemId)*nfs4") "Båda servrarna har webbroten på samma EFS ($($fs.FileSystemId), nfs4)"
    Add-Claim ((Get-Val $read 'TEXT') -eq $content -and (Get-Val $read 'SHA') -eq (Get-Val $write 'SHA')) "Samma fil lästes på $($b.Id) i $($b.Zone), samma innehåll"

    # --- genom lastbalanseraren ---------------------------------------------------
    Write-Section 'Genom lastbalanseraren'
    $url = (Get-SiteUrl) + "wp-content/uploads/$name"
    $answers = foreach ($i in 1..6) { Get-Page -Url $url; Start-Sleep -Milliseconds 300 }
    $good = @($answers | Where-Object { $_.Code -eq 200 -and $_.Body.Trim() -eq $content })
    Write-Row 'Adress' "/wp-content/uploads/$name på lastbalanseraren"
    Write-Row 'Svar' "$($good.Count) av $(@($answers).Count) gav HTTP 200 med filens innehåll"
    Add-Claim ($good.Count -eq @($answers).Count) "Filen svarar genom lastbalanseraren varje gång ($($good.Count) av $(@($answers).Count)), vilken server som än tar anropet"

    # --- i backupen ---------------------------------------------------------------
    Write-Section 'I backupen'
    $bucket = @((Invoke-Aws s3api list-buckets --query "Buckets[?starts_with(Name, '$($n.BucketPrefix)')].Name"))[0]
    Write-Step "backupen startas på $($a.Id)"
    $null = Invoke-Ssh -Ip $a.PublicIp -Sudo -Script 'systemctl start wordpress-backup.service'
    $key = "files/uploads/$name"
    $head = Invoke-AwsRaw -Arguments @('s3api', 'head-object', '--bucket', $bucket, '--key', $key)
    $obj = if ($head.ExitCode -eq 0) { $head.Text | ConvertFrom-Json } else { $null }
    Write-Row 'Objekt' "s3://$bucket/$key"
    Write-Row 'Finns' $(if ($obj) { "ja, $($obj.ContentLength) byte, version $($obj.VersionId)" } else { 'nej' })
    Add-Claim ([bool]$obj) "Backupen har filen under files/ ($key)"
    Write-Note "Testfilen ligger kvar på EFS för server.ps1."
}
catch {
    Write-Host ''
    Write-Note "Avbrutet: $($_.Exception.Message)"
    Add-Claim $false "Skriptet kunde inte gå igenom allt: $($_.Exception.Message)"
}
finally {
    Close-SshKey
}

exit (Complete-Nordvik)
