#Requires -Version 7.2
<#
.SYNOPSIS
    Delmoment 3: nätet och dess försvar i flera lager, läst ur AWS och provat härifrån. Ändrar ingenting.
.DESCRIPTION
    Subnät per nivå och zon, routetabellerna (datasubnäten utan väg ut), säkerhetsgruppernas kedja
    alb -> web -> db och files, nätverks-ACL:erna, databasen utan publik adress, en servers egen adress
    stängd på port 80 och SSH bara från administratörsnätet. Administratörsnätet läses ur AWS, så skriptet
    visar det som gäller just nu: din egen adress under arbetet, kontorsnätet efter driftsättningen.
#>
param(
    [string]$Company = 'nordvik',
    [string]$AwsProfile = 'mov-workspace',
    [string]$Region = 'eu-north-1'
)

Import-Module (Join-Path $PSScriptRoot 'nordvik.psm1') -Force
Initialize-Nordvik -Title 'Nätet' -Company $Company -AwsProfile $AwsProfile -Region $Region
$n = Get-Names

function Get-TagName($o) {
    if ($o.PSObject.Properties['Tags']) { $t = $o.Tags | Where-Object Key -eq 'Name' | Select-Object -First 1; if ($t) { return $t.Value } }
    return ''
}

try {
    # --- VPC och subnät ---------------------------------------------------------
    $vpc = @((Invoke-Aws ec2 describe-vpcs --filters "Name=tag:Name,Values=$($n.Vpc)").Vpcs)[0]
    if (-not $vpc) { throw "VPC:t $($n.Vpc) finns inte." }
    $vpcFilter = "Name=vpc-id,Values=$($vpc.VpcId)"
    $subnets = @((Invoke-Aws ec2 describe-subnets --filters $vpcFilter).Subnets | ForEach-Object {
            [pscustomobject]@{ Name = Get-TagName $_; Id = $_.SubnetId; Cidr = $_.CidrBlock; Zone = $_.AvailabilityZone; PublicIp = $_.MapPublicIpOnLaunch }
        } | Sort-Object Name)
    $byId = @{}; foreach ($s in $subnets) { $byId[$s.Id] = $s }
    $cidrName = @{}; foreach ($s in $subnets) { $cidrName[$s.Cidr] = $s.Name }
    function Format-Cidr([string]$c) { if ($cidrName.ContainsKey($c)) { return "$c ($($cidrName[$c]))" }; return $c }

    $rts = @((Invoke-Aws ec2 describe-route-tables --filters $vpcFilter).RouteTables)
    $mainRt = $rts | Where-Object { @($_.Associations | Where-Object { $_.Main }).Count -gt 0 } | Select-Object -First 1
    function Get-SubnetRt($id) {
        $rt = $rts | Where-Object { @($_.Associations | Where-Object { $_.PSObject.Properties['SubnetId'] -and $_.SubnetId -eq $id }).Count -gt 0 } | Select-Object -First 1
        if ($rt) { return $rt }; return $mainRt
    }
    function Format-Routes($rt) {
        @($rt.Routes | ForEach-Object {
                $dest = if ($_.PSObject.Properties['DestinationCidrBlock']) { $_.DestinationCidrBlock } elseif ($_.PSObject.Properties['DestinationIpv6CidrBlock']) { $_.DestinationIpv6CidrBlock } else { $_.DestinationPrefixListId }
                $target = if ($_.PSObject.Properties['GatewayId']) { ($_.GatewayId -split '-')[0] } elseif ($_.PSObject.Properties['NatGatewayId']) { 'nat' } else { 'annat' }
                "$dest $target" }) -join ', '
    }

    Write-Section "VPC $($n.Vpc) $($vpc.CidrBlock)"
    $rows = foreach ($s in $subnets) {
        $rt = Get-SubnetRt $s.Id
        $tier = if ($s.Name -in @($n.Subnets.web1, $n.Subnets.web2)) { 'webb' } elseif ($s.Name -in @($n.Subnets.data1, $n.Subnets.data2)) { 'data' } else { '' }
        [pscustomobject]@{ Subnät = $s.Name; Nivå = $tier; Zon = $s.Zone; Adresser = $s.Cidr; Routetabell = Get-TagName $rt; Vägar = Format-Routes $rt }
    }
    Write-Table -Rows @($rows) -Columns 'Subnät', 'Nivå', 'Zon', 'Adresser', 'Routetabell', 'Vägar' -Widths 14, 5, 12, 14, 19, 40

    $web = @($subnets | Where-Object { $_.Name -in @($n.Subnets.web1, $n.Subnets.web2) })
    $data = @($subnets | Where-Object { $_.Name -in @($n.Subnets.data1, $n.Subnets.data2) })
    Add-Claim ($web.Count -eq 2 -and @($web.Zone | Sort-Object -Unique).Count -eq 2) "Webbnivån har ett subnät i varje zon: $(($web | ForEach-Object { "$($_.Name) $($_.Zone)" }) -join ', ')"
    Add-Claim ($data.Count -eq 2 -and @($data.Zone | Sort-Object -Unique).Count -eq 2) "Datanivån har ett subnät i varje zon: $(($data | ForEach-Object { "$($_.Name) $($_.Zone)" }) -join ', ')"
    $webOut = @($web | Where-Object { @((Get-SubnetRt $_.Id).Routes | Where-Object { $_.PSObject.Properties['DestinationCidrBlock'] -and $_.DestinationCidrBlock -eq '0.0.0.0/0' -and $_.PSObject.Properties['GatewayId'] -and $_.GatewayId -like 'igw-*' }).Count -eq 1 })
    Add-Claim ($webOut.Count -eq 2) 'Webbsubnäten når internet genom internet gateway (0.0.0.0/0 -> igw)'
    $dataOut = @($data | Where-Object { @((Get-SubnetRt $_.Id).Routes | Where-Object { -not ($_.PSObject.Properties['GatewayId'] -and $_.GatewayId -eq 'local') }).Count -gt 0 })
    Add-Claim ($data.Count -eq 2 -and $dataOut.Count -eq 0) 'Datasubnäten har ingen väg ut: bara VPC:ts egen väg (local), ingen 0.0.0.0/0'

    # --- administratörsnätet, ur rollens förtroende --------------------------------
    $trust = (Invoke-Aws iam get-role --role-name $n.AdminRole).Role.AssumeRolePolicyDocument
    $adminSources = @($trust.Statement | ForEach-Object {
            if ($_.PSObject.Properties['Condition'] -and $_.Condition.PSObject.Properties['IpAddress']) { $_.Condition.IpAddress.'aws:SourceIp' } } | ForEach-Object { $_ })
    $adminSource = if ($adminSources.Count -eq 1) { [string]$adminSources[0] } else { $adminSources -join ', ' }
    $me = Get-CallerIp

    # --- säkerhetsgrupperna ------------------------------------------------------
    $sgs = @((Invoke-Aws ec2 describe-security-groups --filters $vpcFilter).SecurityGroups)
    $sgName = @{}; foreach ($g in $sgs) { $sgName[$g.GroupId] = $(if (Get-TagName $g) { Get-TagName $g } else { $g.GroupName }) }
    function Get-Rules($name) {
        $g = $sgs | Where-Object { $sgName[$_.GroupId] -eq $name } | Select-Object -First 1
        if (-not $g) { return @() }
        $out = foreach ($p in @($g.IpPermissions)) {
            $port = if ($p.IpProtocol -eq '-1') { 'alla' } elseif ($p.FromPort -eq $p.ToPort) { "$($p.FromPort)" } else { "$($p.FromPort)-$($p.ToPort)" }
            foreach ($r in @($p.IpRanges)) { [pscustomobject]@{ Port = $port; Source = $r.CidrIp } }
            foreach ($r in @($p.Ipv6Ranges)) { [pscustomobject]@{ Port = $port; Source = $r.CidrIpv6 } }
            foreach ($r in @($p.UserIdGroupPairs)) { [pscustomobject]@{ Port = $port; Source = $sgName[$r.GroupId] } }
        }
        return @($out)
    }
    Write-Section 'Säkerhetsgrupperna (inkommande)'
    $chain = [ordered]@{}
    foreach ($k in $n.SecurityGroups.Keys) {
        $rules = Get-Rules $n.SecurityGroups[$k]
        $chain[$k] = $rules
        Write-Row $n.SecurityGroups[$k] ((@($rules | ForEach-Object { "$($_.Port) från $($_.Source)" })) -join ', ')
    }
    function Test-Only($rules, [string[]]$expect) {
        $got = @($rules | ForEach-Object { "$($_.Port)|$($_.Source)" } | Sort-Object)
        $want = @($expect | Sort-Object)
        return (($got -join ';') -eq ($want -join ';'))
    }
    Add-Claim (Test-Only $chain.alb @('80|0.0.0.0/0')) "$($n.SecurityGroups.alb) tar bara emot port 80 från internet"
    Add-Claim (Test-Only $chain.web @("80|$($n.SecurityGroups.alb)", "22|$adminSource")) "$($n.SecurityGroups.web) tar emot 80 bara från $($n.SecurityGroups.alb) och 22 bara från $adminSource"
    Add-Claim (Test-Only $chain.db @("3306|$($n.SecurityGroups.web)")) "$($n.SecurityGroups.db) tar emot 3306 bara från $($n.SecurityGroups.web)"
    Add-Claim (Test-Only $chain.files @("2049|$($n.SecurityGroups.web)")) "$($n.SecurityGroups.files) tar emot 2049 (NFS) bara från $($n.SecurityGroups.web)"

    # --- nätverks-ACL:erna -------------------------------------------------------
    $acls = @((Invoke-Aws ec2 describe-network-acls --filters $vpcFilter).NetworkAcls)
    Write-Section 'Nätverks-ACL:erna'
    $aclRules = @{}
    foreach ($k in $n.Acls.Keys) {
        $acl = $acls | Where-Object { (Get-TagName $_) -eq $n.Acls[$k] } | Select-Object -First 1
        if (-not $acl) { Add-Claim $false "Nätverks-ACL:en $($n.Acls[$k]) finns"; continue }
        $assoc = @($acl.Associations | ForEach-Object { $byId[$_.SubnetId].Name } | Sort-Object)
        Write-Row "$($n.Acls[$k])" "gäller $($assoc -join ', ')"
        $entries = @($acl.Entries | Sort-Object Egress, RuleNumber | ForEach-Object {
                $proto = switch ($_.Protocol) { '6' { 'tcp' } '17' { 'udp' } '-1' { 'alla' } default { $_.Protocol } }
                $ports = if ($_.PSObject.Properties['PortRange'] -and $_.PortRange) { if ($_.PortRange.From -eq $_.PortRange.To) { "$($_.PortRange.From)" } else { "$($_.PortRange.From)-$($_.PortRange.To)" } } else { 'alla' }
                [pscustomobject]@{
                    Riktning = $(if ($_.Egress) { 'ut' } else { 'in' }); Regel = $(if ($_.RuleNumber -eq 32767) { '*' } else { "$($_.RuleNumber)" })
                    Beslut = $(if ($_.RuleAction -eq 'allow') { 'tillåt' } else { 'neka' }); Protokoll = $proto; Portar = $ports
                    Adresser = Format-Cidr $_.CidrBlock; Cidr = $_.CidrBlock; Allow = ($_.RuleAction -eq 'allow'); Egress = $_.Egress; From = $(if ($ports -eq 'alla') { 0 } else { $_.PortRange.From }); To = $(if ($ports -eq 'alla') { 65535 } else { $_.PortRange.To })
                } })
        $aclRules[$k] = [pscustomobject]@{ Assoc = $assoc; Entries = $entries }
        Write-Table -Rows $entries -Columns 'Riktning', 'Regel', 'Beslut', 'Protokoll', 'Portar', 'Adresser' -Widths 9, 6, 7, 10, 11, 40
        Write-Host ''
    }
    if ($aclRules.ContainsKey('public') -and $aclRules.ContainsKey('private')) {
        $pub = $aclRules.public; $prv = $aclRules.private
        $wantPub = (@($n.Subnets.web1, $n.Subnets.web2) | Sort-Object) -join ','
        $wantPrv = (@($n.Subnets.data1, $n.Subnets.data2) | Sort-Object) -join ','
        $assocOk = (($pub.Assoc -join ',') -eq $wantPub) -and (($prv.Assoc -join ',') -eq $wantPrv)
        Add-Claim $assocOk "$($n.Acls.public) gäller webbsubnäten och $($n.Acls.private) datasubnäten"
        $webCidrs = @($web | ForEach-Object Cidr); $dataCidrs = @($data | ForEach-Object Cidr)
        $prvIn = @($prv.Entries | Where-Object { $_.Allow -and -not $_.Egress })
        $prvBad = @($prvIn | Where-Object { $_.Cidr -notin ($webCidrs + $dataCidrs) })
        Add-Claim ($prvIn.Count -gt 0 -and $prvBad.Count -eq 0) "$($n.Acls.private) släpper bara in trafik från VPC:ts egna subnät, inget från internet"
        $prvWeb = @($prvIn | Where-Object { $_.Cidr -in $webCidrs } | ForEach-Object { $_.Portar } | Sort-Object -Unique)
        Add-Claim ((($prvWeb -join ',') -eq '2049,3306')) "Från webbsubnäten släpper $($n.Acls.private) bara in 3306 (databasen) och 2049 (EFS)"
        $ssh = @($pub.Entries | Where-Object { $_.Allow -and -not $_.Egress -and $_.From -le 22 -and $_.To -ge 22 })
        Add-Claim ($ssh.Count -ge 1 -and @($ssh | Where-Object { $_.Cidr -ne $adminSource }).Count -eq 0) "$($n.Acls.public) släpper in port 22 bara från $adminSource"
    }

    # --- administratörsnätet på tre ställen ----------------------------------------
    Write-Section 'Administratörsnätet'
    $sgSsh = @($chain.web | Where-Object Port -eq '22' | ForEach-Object Source)
    $aclSsh = @($aclRules.public.Entries | Where-Object { $_.Allow -and -not $_.Egress -and $_.From -le 22 -and $_.To -ge 22 } | ForEach-Object Cidr)
    Write-Row "Rollen $($n.AdminRole)" "aws:SourceIp $adminSource"
    Write-Row "$($n.SecurityGroups.web) port 22" ($sgSsh -join ', ')
    Write-Row "$($n.Acls.public) port 22" ($aclSsh -join ', ')
    Write-Row 'Den här datorns adress' $(if ($me) { $me } else { 'okänd' })
    $same = $adminSource -and ($sgSsh -join ',') -eq $adminSource -and ($aclSsh -join ',') -eq $adminSource
    Add-Claim $same "Samma administratörsnät på alla tre ställen: säkerhetsgruppen, ACL:en och rollens förtroende ($adminSource)"
    Add-Claim ($adminSource -and $adminSource -ne '0.0.0.0/0') 'Ingen administrativ regel är öppen mot hela internet'

    # --- databasen -----------------------------------------------------------
    Write-Section "Databasen $($n.Db)"
    $db = (Invoke-Aws rds describe-db-instances --db-instance-identifier $n.Db).DBInstances[0]
    $addrs = @()
    try { $addrs = @([System.Net.Dns]::GetHostAddresses($db.Endpoint.Address) | ForEach-Object { $_.IPAddressToString }) } catch { $addrs = @() }
    $dbPort = Test-TcpPort -HostName $db.Endpoint.Address -Port $db.Endpoint.Port -TimeoutMs 4000
    Write-Row 'PubliclyAccessible' ("$($db.PubliclyAccessible)".ToLowerInvariant())
    Write-Row 'Adressen slås upp till' ($addrs -join ', ')
    Write-Row "Port $($db.Endpoint.Port) härifrån" (Format-Port $dbPort)
    Add-Claim ($db.PubliclyAccessible -eq $false) 'Databasen har ingen publik adress (PubliclyAccessible false)'
    $private = @($addrs | Where-Object { Test-IpInCidr -Ip $_ -Cidr $vpc.CidrBlock })
    Add-Claim ($addrs.Count -gt 0 -and $private.Count -eq $addrs.Count) "Databasens namn pekar bara på privata adresser i $($vpc.CidrBlock) ($($addrs -join ', '))"
    Add-Claim ($dbPort -ne 'Open') "Databasens port $($db.Endpoint.Port) går inte att nå härifrån ($(Format-Port $dbPort))"

    # --- servrarnas egna adresser ----------------------------------------------------
    Write-Section 'Servrarna och lastbalanseraren härifrån'
    $servers = @(Get-Servers | Where-Object { $_.Lifecycle -eq 'InService' -and $_.PublicIp })
    $url = Get-SiteUrl
    $page = Get-Page -Url $url
    Write-Row 'Lastbalanseraren, port 80' "HTTP $($page.Code)"
    $inside = $me -and $adminSource -and (@($adminSource -split ',\s*' | Where-Object { Test-IpInCidr -Ip $me -Cidr $_ }).Count -gt 0)
    foreach ($s in $servers) {
        $p80 = Test-TcpPort -HostName $s.PublicIp -Port 80 -TimeoutMs 4000
        $p22 = Test-TcpPort -HostName $s.PublicIp -Port 22 -TimeoutMs 4000
        Write-Row "$($s.Id) ($($s.Zone))" "port 80 $(Format-Port $p80), port 22 $(Format-Port $p22)"
        Add-Claim ($p80 -ne 'Open') "Servern $($s.Id) svarar inte på sin egen adress, port 80 ($(Format-Port $p80)): bara genom lastbalanseraren"
        if ($inside) { Add-Claim ($p22 -eq 'Open') "SSH till $($s.Id) når fram härifrån, som väntat: den här datorn ligger i $adminSource" }
        else { Add-Claim ($p22 -ne 'Open') "SSH till $($s.Id) stängd härifrån ($(Format-Port $p22)), som väntat: den här datorn ligger utanför $adminSource" }
    }
    Add-Claim ($page.Code -eq 200) "Sidan svarar genom lastbalanseraren (HTTP $($page.Code))"
    if ($servers.Count -eq 0) { Add-Claim $false 'Det finns servrar i drift att prova' }
}
catch {
    Write-Host ''
    Write-Note "Avbrutet: $($_.Exception.Message)"
    Add-Claim $false "Skriptet kunde inte läsa allt: $($_.Exception.Message)"
}

exit (Complete-Nordvik)
