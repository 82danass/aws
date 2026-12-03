#Requires -Version 7.2
# nordvik.psm1: det som bevisskripten i v49/test delar.
#   - namnen från -Company, enligt mönstret <företag>-<syfte>
#   - aws-anrop med profil och region, svaret tolkat som JSON
#   - kontonumret maskerat i allt som skrivs ut (utskriften hamnar i ett publikt repo)
#   - utskriften: rubrik, avsnitt, rader och till sist blocket Bevisat med OK eller FEL per påstående
#   - proben: en bakgrundstråd som hämtar sidan genom lastbalanseraren varje sekund
#   - SSH till en server med nyckeln som CloudFormation lade i Parameter Store
#   - lastgeneratorn som last.ps1 och manad.ps1 delar

Set-StrictMode -Version 3.0
$ErrorActionPreference = 'Stop'

$script:Company = 'nordvik'
$script:AwsProfile = 'mov-workspace'
$script:Region = 'eu-north-1'
$script:AwsExe = $null
$script:Claims = [System.Collections.Generic.List[object]]::new()
$script:Mask = [string]::new([char]0x2588, 12)
$script:CallerIp = $null
$script:Names = $null
$script:SshKey = $null
$script:Sv = [cultureinfo]::GetCultureInfo('sv-SE')
$script:AccountId = $null

# --- start och namn ----------------------------------------------------------

function Initialize-Nordvik {
    # Sätter företag, profil och region, kontrollerar inloggningen och skriver rubriken.
    param(
        [Parameter(Mandatory)][string]$Title,
        [string]$Company = 'nordvik',
        [string]$AwsProfile = 'mov-workspace',
        [string]$Region = 'eu-north-1'
    )
    try { [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false) } catch { }
    # Datorn får inte somna av sig själv medan ett prov pågår (en last eller en väntan på larm). Gäller bara
    # så länge skriptet kör; locket stängt eller viloläge som du väljer själv stoppar det ändå.
    if ($IsWindows) {
        try {
            if (-not ('NordvikPower' -as [type])) {
                Add-Type -Namespace '' -Name 'NordvikPower' -MemberDefinition '[DllImport("kernel32.dll")] public static extern uint SetThreadExecutionState(uint esFlags);'
            }
            $null = [NordvikPower]::SetThreadExecutionState([uint32]'0x80000001')
        }
        catch { }
    }
    $script:Company = $Company.ToLowerInvariant()
    $script:AwsProfile = $AwsProfile
    $script:Region = $Region
    $script:Claims.Clear()
    $script:Names = $null
    $cmd = Get-Command aws -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $script:AwsExe = $cmd.Source }
    elseif (Test-Path 'C:\Program Files\Amazon\AWSCLIV2\aws.exe') { $script:AwsExe = 'C:\Program Files\Amazon\AWSCLIV2\aws.exe' }
    else { throw 'aws CLI hittas inte: installera AWS CLI v2 först.' }

    $line = "Bevis: $Title | $($script:Company) i $Region | $((Get-Date).ToString('yyyy-MM-dd HH:mm'))"
    Write-Host ''
    Write-Host $line
    Write-Host ('=' * [Math]::Min(118, $line.Length))
    $who = Invoke-Aws sts get-caller-identity
    try { $script:CallerIp = (Invoke-RestMethod -Uri 'https://checkip.amazonaws.com' -TimeoutSec 10).ToString().Trim() } catch { $script:CallerIp = $null }
    Write-Row 'Inloggad som' $who.Arn
    Write-Row 'Profil och region' "$AwsProfile, $Region"
}

function Get-Names {
    # Varje namn i miljön, byggt från företaget som profilen och naming.json gör det.
    if ($script:Names) { return $script:Names }
    $c = $script:Company
    $script:Names = [pscustomobject]@{
        Company        = $c
        Stack          = "$c-portal"
        Vpc            = "$c-vpc"
        Subnets        = [ordered]@{ web1 = "$c-web1"; web2 = "$c-web2"; data1 = "$c-data1"; data2 = "$c-data2" }
        SecurityGroups = [ordered]@{ alb = "$c-alb-sg"; web = "$c-web-sg"; db = "$c-db-sg"; files = "$c-files-sg" }
        Acls           = [ordered]@{ public = "$c-public-acl"; private = "$c-private-acl" }
        RouteTables    = [ordered]@{ public = "$c-public-rt"; private = "$c-private-rt" }
        Alb            = "$c-alb"
        TargetGroup    = "$c-tg"
        LaunchTemplate = "$c-lt"
        Group          = "$c-web"
        Db             = "$c-db"
        Files          = "$c-files"
        BucketPrefix   = "$c-backup-"
        WebRole        = "$c-webrole"
        WebProfile     = "$c-webprofile"
        WebPolicy      = "$c-webpolicy"
        AdminRole      = "$c-admin"
        ReadonlyRole   = "$c-readonly"
        KeyPair        = "$c-sshkey"
        AccessLog      = "$c-webaccess"
        ErrorLog       = "$c-weberror"
        BootLog        = "$c-webboot"
        Topic          = "$c-alerts"
        CpuAlarm       = "$c-cpu"
        MemoryAlarm    = "$c-memory"
        DiskAlarm      = "$c-disk"
        UnhealthyAlarm = "$c-unhealthy"
        DriftGroup     = "$c-drift"
        DriftUsers     = @("$c-drift1", "$c-drift2", "$c-drift3")
        KonsultGroup   = "$c-konsult"
        KonsultUser    = "$c-konsult"
        DriftPolicy    = "$c-driftroll"
        KonsultPolicy  = "$c-konsultroll"
    }
    return $script:Names
}

# --- aws ---------------------------------------------------------------------

function Invoke-AwsRaw {
    # Kör aws med profil och region. Kastar inte: ger utdata, felutdata och slutkod.
    param([Parameter(Mandatory)][string[]]$Arguments)
    $errFile = [System.IO.Path]::GetTempFileName()
    try {
        $out = & $script:AwsExe @Arguments --profile $script:AwsProfile --region $script:Region --output json 2>$errFile
        $code = $LASTEXITCODE
        $err = [System.IO.File]::ReadAllText($errFile)
    }
    finally { Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue }
    [pscustomobject]@{ ExitCode = $code; Text = (@($out) -join "`n"); Error = $err.Trim() }
}

function Invoke-Aws {
    # Kör aws och ger svaret som objekt. Ett fel avbryter med AWS:s eget felmeddelande.
    # En lista som argument blir ett argument per värde, som --instance-ids i-1 i-2.
    $flat = foreach ($a in $args) {
        if ($a -is [System.Collections.IEnumerable] -and $a -isnot [string]) { foreach ($x in $a) { [string]$x } } else { [string]$a }
    }
    $r = Invoke-AwsRaw -Arguments ([string[]]@($flat))
    if ($r.ExitCode -ne 0) {
        $first = ($r.Error -split "`n" | Where-Object { $_.Trim() } | Select-Object -Last 1)
        throw "aws $($args[0]) $($args[1]): $(Protect-Text $first)"
    }
    if ([string]::IsNullOrWhiteSpace($r.Text)) { return $null }
    return ($r.Text | ConvertFrom-Json -Depth 100)
}

function Get-AccountId {
    if (-not $script:AccountId) { $script:AccountId = (Invoke-Aws sts get-caller-identity).Account }
    return $script:AccountId
}

function Get-AwsTime {
    # En tid som aws vill ha den: UTC i ISO 8601.
    param([datetime]$Time)
    return $Time.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ')
}

# --- maskering och utskrift --------------------------------------------------

function Protect-Text {
    # Byter kontonumret (12 siffror) mot block och döljer slutet av den egna adressen.
    param([AllowNull()][object]$Text)
    if ($null -eq $Text) { return '' }
    $s = [regex]::Replace([string]$Text, '(?<!\d)\d{12}(?!\d)', $script:Mask)
    if ($script:CallerIp -and $script:CallerIp -match '^(\d+)\.(\d+)\.(\d+)\.(\d+)$') {
        $three = [string]::new([char]0x2588, 3)
        $masked = "$($Matches[1]).$($Matches[2]).$three.$three"
        $s = $s.Replace($script:CallerIp, $masked)
    }
    return $s
}

function Write-Section {
    param([Parameter(Mandatory)][string]$Name)
    Write-Host ''
    Write-Host (Protect-Text $Name)
    Write-Host ('-' * [Math]::Min(118, $Name.Length))
}

function Write-Row {
    # En rad: etikett och värde. Långa värden bryts med indrag så att raden håller 120 tecken.
    param([Parameter(Mandatory)][string]$Label, [AllowNull()][AllowEmptyString()][object]$Value = '')
    $text = Protect-Text $Value
    $head = '  ' + $Label.PadRight(30) + ' '
    $width = 118 - $head.Length
    if ($text.Length -le $width) { Write-Host ($head + $text); return }
    $words = $text -split ' '
    $lineText = ''
    $first = $true
    foreach ($w in $words) {
        if (($lineText.Length + $w.Length + 1) -gt $width -and $lineText) {
            Write-Host ($(if ($first) { $head } else { ' ' * $head.Length }) + $lineText)
            $first = $false
            $lineText = $w
        }
        else { $lineText = if ($lineText) { "$lineText $w" } else { $w } }
    }
    if ($lineText) { Write-Host ($(if ($first) { $head } else { ' ' * $head.Length }) + $lineText) }
}

function Write-Note {
    param([AllowEmptyString()][string]$Text = '')
    Write-Host ('  ' + (Protect-Text $Text))
}

function Write-Table {
    # Skriver objekt som en enkel tabell med de givna kolumnerna och bredderna.
    param([Parameter(Mandatory)][object[]]$Rows, [Parameter(Mandatory)][string[]]$Columns, [int[]]$Widths)
    if (-not $Widths) { $Widths = $Columns | ForEach-Object { 16 } }
    $head = ''
    for ($i = 0; $i -lt $Columns.Count; $i++) { $head += $Columns[$i].PadRight($Widths[$i]) + ' ' }
    Write-Host ('  ' + $head.TrimEnd())
    foreach ($r in $Rows) {
        $line = ''
        for ($i = 0; $i -lt $Columns.Count; $i++) {
            $v = Protect-Text $r.($Columns[$i])
            if ($v.Length -gt $Widths[$i]) { $v = $v.Substring(0, $Widths[$i] - 1) + '~' }
            $line += $v.PadRight($Widths[$i]) + ' '
        }
        Write-Host ('  ' + $line.TrimEnd())
    }
}

function Write-Step {
    # En händelse med klockslag, för det som skripten gör och väntar på.
    param([Parameter(Mandatory)][string]$Text)
    $head = '  ' + (Get-Date).ToString('HH:mm:ss') + '  '
    $lineText = ''; $first = $true
    foreach ($w in ((Protect-Text $Text) -split ' ')) {
        if (($head.Length + $lineText.Length + $w.Length + 1) -gt 118 -and $lineText) {
            Write-Host ($(if ($first) { $head } else { ' ' * $head.Length }) + $lineText); $first = $false; $lineText = $w
        }
        else { $lineText = if ($lineText) { "$lineText $w" } else { $w } }
    }
    if ($lineText) { Write-Host ($(if ($first) { $head } else { ' ' * $head.Length }) + $lineText) }
}

function Add-Claim {
    # Ett påstående som skriptet har kontrollerat mot AWS. Skrivs ut sist som OK eller FEL.
    param([Parameter(Mandatory)][bool]$Ok, [Parameter(Mandatory)][string]$Text)
    $script:Claims.Add([pscustomobject]@{ Ok = $Ok; Text = $Text })
}

function Complete-Nordvik {
    # Skriver blocket Bevisat och ger slutkoden: 1 om något påstående är FEL.
    Write-Host ''
    Write-Host 'Bevisat'
    Write-Host '-------'
    if ($script:Claims.Count -eq 0) { Write-Host '  FEL  inget kunde kontrolleras'; return 1 }
    foreach ($c in $script:Claims) {
        $tag = if ($c.Ok) { 'OK ' } else { 'FEL' }
        $text = Protect-Text $c.Text
        $max = 112
        if ($text.Length -le $max) { Write-Host "  $tag  $text"; continue }
        $words = $text -split ' '; $lineText = ''; $first = $true
        foreach ($w in $words) {
            if (($lineText.Length + $w.Length + 1) -gt $max -and $lineText) {
                Write-Host ($(if ($first) { "  $tag  " } else { '       ' }) + $lineText); $first = $false; $lineText = $w
            }
            else { $lineText = if ($lineText) { "$lineText $w" } else { $w } }
        }
        if ($lineText) { Write-Host ($(if ($first) { "  $tag  " } else { '       ' }) + $lineText) }
    }
    $bad = @($script:Claims | Where-Object { -not $_.Ok }).Count
    Write-Host ''
    if ($bad -eq 0) { Write-Host "  Alla $($script:Claims.Count) påståenden håller." ; return 0 }
    Write-Host "  $bad av $($script:Claims.Count) påståenden håller inte."
    return 1
}

function Format-Seconds {
    # Sekunder som text: 45 s, 3 min 20 s.
    param([double]$Seconds)
    $s = [int][Math]::Round($Seconds)
    if ($s -lt 60) { return "$s s" }
    $m = [Math]::Floor($s / 60); $r = $s % 60
    if ($r -eq 0) { return "$m min" }
    return "$m min $r s"
}

function Format-Number {
    param([double]$Value, [int]$Decimals = 0)
    if ($Decimals -eq 0 -and $Value -ne [Math]::Floor($Value)) { $Decimals = 1 }
    return $Value.ToString("N$Decimals", $script:Sv)
}

# --- väntan ------------------------------------------------------------------

function Wait-Until {
    # Kör $Check tills den ger Done = $true eller tiden tar slut. Skriver en rad varje gång läget ändras.
    # $Check ger [pscustomobject]@{ Done = <bool>; Status = <text> }. Svarar med väntetiden eller $null.
    param(
        [Parameter(Mandatory)][scriptblock]$Check,
        [int]$TimeoutSec = 900,
        [int]$IntervalSec = 15
    )
    $start = Get-Date
    $last = ''
    while ($true) {
        $r = & $Check
        if ($r.Status -and $r.Status -ne $last) { Write-Step $r.Status; $last = $r.Status }
        if ($r.Done) { return ((Get-Date) - $start).TotalSeconds }
        if (((Get-Date) - $start).TotalSeconds -ge $TimeoutSec) { return $null }
        Start-Sleep -Seconds $IntervalSec
    }
}

# --- gruppen, målen och sidan -------------------------------------------------

function Get-LoadBalancer {
    $n = Get-Names
    return (Invoke-Aws elbv2 describe-load-balancers --names $n.Alb).LoadBalancers[0]
}

function Get-SiteUrl {
    return "http://$((Get-LoadBalancer).DNSName)/"
}

function Get-TargetGroup {
    $n = Get-Names
    return (Invoke-Aws elbv2 describe-target-groups --names $n.TargetGroup).TargetGroups[0]
}

function Get-Group {
    $n = Get-Names
    $g = (Invoke-Aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names $n.Group).AutoScalingGroups
    if (-not $g) { throw "Auto Scaling-gruppen $($n.Group) finns inte." }
    return $g[0]
}

function Get-Prop {
    # Ett fält ur AWS:s svar. Saknas det blir det tom text (en avslutad server har till exempel ingen adress).
    param([object]$Object, [string]$Name)
    if ($null -ne $Object -and $Object.PSObject.Properties[$Name]) { return $Object.$Name }
    return ''
}

function Get-Servers {
    # Gruppens servrar med zon, adresser, livscykel och lastbalanserarens bedömning.
    param([object]$TargetGroupArn)
    $g = Get-Group
    if (-not $TargetGroupArn) { $TargetGroupArn = (Get-TargetGroup).TargetGroupArn }
    $ids = @($g.Instances | ForEach-Object { $_.InstanceId })
    $health = @{}
    foreach ($t in @((Invoke-Aws elbv2 describe-target-health --target-group-arn $TargetGroupArn).TargetHealthDescriptions)) {
        $health[$t.Target.Id] = $t.TargetHealth.State
    }
    $info = @{}
    if ($ids.Count -gt 0) {
        $args2 = @('ec2', 'describe-instances', '--instance-ids') + $ids
        foreach ($res in @((Invoke-Aws @args2).Reservations)) {
            foreach ($i in @($res.Instances)) { $info[$i.InstanceId] = $i }
        }
    }
    foreach ($inst in @($g.Instances)) {
        $i = $info[$inst.InstanceId]
        [pscustomobject]@{
            Id        = $inst.InstanceId
            Zone      = $inst.AvailabilityZone
            Lifecycle = $inst.LifecycleState
            Health    = $inst.HealthStatus
            Target    = $(if ($health.ContainsKey($inst.InstanceId)) { $health[$inst.InstanceId] } else { '-' })
            PublicIp  = Get-Prop $i 'PublicIpAddress'
            PrivateIp = Get-Prop $i 'PrivateIpAddress'
            Launched  = $(if ($i -and $i.PSObject.Properties['LaunchTime']) { ([datetime]$i.LaunchTime).ToLocalTime() } else { $null })
            Subnet    = Get-Prop $i 'SubnetId'
        }
    }
}

function Get-HealthyTargets {
    # Friska mål i målgruppen, med zonen för varje server.
    param([string]$TargetGroupArn)
    if (-not $TargetGroupArn) { $TargetGroupArn = (Get-TargetGroup).TargetGroupArn }
    $healthy = @(@((Invoke-Aws elbv2 describe-target-health --target-group-arn $TargetGroupArn).TargetHealthDescriptions) |
            Where-Object { $_.TargetHealth.State -eq 'healthy' } | ForEach-Object { $_.Target.Id })
    if ($healthy.Count -eq 0) { return @() }
    $args2 = @('ec2', 'describe-instances', '--instance-ids') + $healthy
    $out = foreach ($res in @((Invoke-Aws @args2).Reservations)) {
        foreach ($i in @($res.Instances)) { [pscustomobject]@{ Id = $i.InstanceId; Zone = $i.Placement.AvailabilityZone } }
    }
    return @($out)
}

function Get-Page {
    # Hämtar en adress. Ger statuskod och text. Kod 0 betyder att inget svar kom.
    param([Parameter(Mandatory)][string]$Url, [int]$TimeoutSec = 10)
    try {
        $r = Invoke-WebRequest -Uri $Url -TimeoutSec $TimeoutSec -MaximumRedirection 0 -SkipHttpErrorCheck -ErrorAction Stop
        return [pscustomobject]@{ Code = [int]$r.StatusCode; Body = [string]$r.Content }
    }
    catch { return [pscustomobject]@{ Code = 0; Body = $_.Exception.Message } }
}

function Test-TcpPort {
    # Försöker öppna en TCP-förbindelse. Ger Open, Refused eller Timeout.
    param([Parameter(Mandatory)][string]$HostName, [Parameter(Mandatory)][int]$Port, [int]$TimeoutMs = 4000)
    $client = [System.Net.Sockets.TcpClient]::new()
    try {
        $task = $client.ConnectAsync($HostName, $Port)
        if (-not $task.Wait($TimeoutMs)) { return 'Timeout' }
        if ($client.Connected) { return 'Open' }
        return 'Refused'
    }
    catch {
        $inner = $_.Exception
        while ($inner.InnerException) { $inner = $inner.InnerException }
        if ($inner -is [System.Net.Sockets.SocketException] -and $inner.SocketErrorCode -eq 'ConnectionRefused') { return 'Refused' }
        if ($inner -is [System.Net.Sockets.SocketException]) { return "Unreachable ($($inner.SocketErrorCode))" }
        return 'Refused'
    }
    finally { $client.Dispose() }
}

function Format-Port {
    # Resultatet från Test-TcpPort på svenska.
    param([string]$Result)
    switch -Wildcard ($Result) {
        'Open' { return 'öppen' }
        'Refused' { return 'nekad' }
        'Timeout' { return 'inget svar inom 4 s' }
        'Unreachable*' { return "går inte att nå $($Result.Substring(11).Trim())" }
        default { return $Result }
    }
}

function Get-CallerIp { return $script:CallerIp }

function Test-IpInCidr {
    param([Parameter(Mandatory)][string]$Ip, [Parameter(Mandatory)][string]$Cidr)
    $parts = $Cidr -split '/'
    $bits = if ($parts.Count -gt 1) { [int]$parts[1] } else { 32 }
    $a = [System.Net.IPAddress]::Parse($Ip).GetAddressBytes()
    $b = [System.Net.IPAddress]::Parse($parts[0]).GetAddressBytes()
    [Array]::Reverse($a); [Array]::Reverse($b)
    $ai = [BitConverter]::ToUInt32($a, 0); $bi = [BitConverter]::ToUInt32($b, 0)
    if ($bits -eq 0) { return $true }
    $all = [uint64]4294967295
    $maskBits = [uint32](($all -shl (32 - $bits)) -band $all)
    return (($ai -band $maskBits) -eq ($bi -band $maskBits))
}

# --- proben ------------------------------------------------------------------

function Start-Probe {
    # Hämtar sidan varje sekund i en bakgrundstråd, 3 sekunders timeout, ny förbindelse varje gång.
    param([Parameter(Mandatory)][string]$Url)
    $state = [hashtable]::Synchronized(@{
            Stop = $false
            Url  = $Url
            Log  = [System.Collections.Concurrent.ConcurrentQueue[object]]::new()
        })
    $job = Start-ThreadJob -ThrottleLimit 50 -ArgumentList $state -ScriptBlock {
        param($s)
        $handler = [System.Net.Http.SocketsHttpHandler]::new()
        $handler.AllowAutoRedirect = $false
        $handler.PooledConnectionLifetime = [TimeSpan]::Zero
        $client = [System.Net.Http.HttpClient]::new($handler)
        $client.Timeout = [TimeSpan]::FromSeconds(3)
        $client.DefaultRequestHeaders.ConnectionClose = $true
        while (-not $s.Stop) {
            $t0 = [DateTime]::Now
            $code = 0
            try {
                $resp = $client.GetAsync($s.Url).GetAwaiter().GetResult()
                $code = [int]$resp.StatusCode
                $resp.Dispose()
            }
            catch { $code = 0 }
            $s.Log.Enqueue([pscustomobject]@{ Time = $t0; Ok = ($code -ge 200 -and $code -lt 400); Code = $code })
            $wait = 1000 - ([DateTime]::Now - $t0).TotalMilliseconds
            if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]$wait) }
        }
        $client.Dispose()
    }
    Write-Step "proben startad mot $Url"
    return [pscustomobject]@{ State = $state; Job = $job; Started = Get-Date; Url = $Url; Result = $null }
}

function Stop-Probe {
    # Stoppar proben och räknar: anrop, fel, längsta avbrott, första och sista fel.
    param([Parameter(Mandatory)][object]$Probe)
    if ($Probe.Result) { return $Probe.Result }
    $Probe.State.Stop = $true
    $null = Wait-Job -Job $Probe.Job -Timeout 10
    Remove-Job -Job $Probe.Job -Force -ErrorAction SilentlyContinue
    $stopped = Get-Date
    $items = @($Probe.State.Log.ToArray() | Sort-Object Time)
    $fails = @($items | Where-Object { -not $_.Ok })
    $longest = 0.0
    $runStart = $null
    foreach ($i in $items) {
        if (-not $i.Ok) { if (-not $runStart) { $runStart = $i.Time } }
        elseif ($runStart) {
            $gap = ($i.Time - $runStart).TotalSeconds
            if ($gap -gt $longest) { $longest = $gap }
            $runStart = $null
        }
    }
    if ($runStart) { $gap = ($stopped - $runStart).TotalSeconds; if ($gap -gt $longest) { $longest = $gap } }
    $codes = ($fails | Group-Object Code | Sort-Object Count -Descending | ForEach-Object {
            $(if ($_.Name -eq '0') { "inget svar: $($_.Count)" } else { "HTTP $($_.Name): $($_.Count)" }) }) -join ', '
    $Probe.Result = [pscustomobject]@{
        Requests     = $items.Count
        Failures     = $fails.Count
        HttpFailures = @($fails | Where-Object { $_.Code -gt 0 }).Count
        NoAnswer     = @($fails | Where-Object { $_.Code -eq 0 }).Count
        LongestGap   = $longest
        FirstFailure = $(if ($fails.Count) { $fails[0].Time } else { $null })
        LastFailure  = $(if ($fails.Count) { $fails[-1].Time } else { $null })
        FailureCodes = $codes
        Started      = $Probe.Started
        Stopped      = $stopped
        StillFailing = [bool]$runStart
    }
    Write-Step 'proben stoppad'
    return $Probe.Result
}

function Write-Probe {
    param([Parameter(Mandatory)][object]$Result)
    Write-Row 'Probens tid' "$($Result.Started.ToString('HH:mm:ss')) till $($Result.Stopped.ToString('HH:mm:ss')) ($(Format-Seconds ($Result.Stopped - $Result.Started).TotalSeconds))"
    Write-Row 'Anrop mot sidan' (Format-Number $Result.Requests)
    Write-Row 'Misslyckade anrop' $(if ($Result.Failures) { "$($Result.Failures) ($($Result.FailureCodes))" } else { '0' })
    Write-Row 'Längsta avbrott' (Format-Seconds $Result.LongestGap)
    if ($Result.Failures) {
        Write-Row 'Första och sista fel' "$($Result.FirstFailure.ToString('HH:mm:ss')) och $($Result.LastFailure.ToString('HH:mm:ss'))"
    }
}

# --- lastbalanserarens egna siffror ---------------------------------------------

function Get-AlbStats {
    # Lastbalanserarens mätvärden per minut mellan två tider: anrop, 5xx från den själv och från servrarna,
    # 4xx från den själv och längsta svarstid från servrarna. Ett anrop som proben ger upp efter 3 s räknar
    # lastbalanseraren som 460 (klienten stängde), alltså som 4xx: då nådde anropet AWS men svaret dröjde.
    param([Parameter(Mandatory)][datetime]$From, [Parameter(Mandatory)][datetime]$To)
    $lb = (Get-LoadBalancer).LoadBalancerArn -replace '^.*:loadbalancer/', ''
    $f = $From.AddSeconds(-$From.Second); $t = $To.AddSeconds(60 - $To.Second)
    $get = {
        param($name, $stat)
        $r = Invoke-Aws cloudwatch get-metric-statistics --namespace AWS/ApplicationELB --metric-name $name --dimensions "Name=LoadBalancer,Value=$lb" `
            --start-time (Get-AwsTime $f) --end-time (Get-AwsTime $t) --period 60 --statistics $stat
        return @(@($r.Datapoints) | Where-Object { $_ })
    }
    # Ett mätvärde utan händelser (inga 5xx) har inga datapunkter alls, så summan börjar på noll.
    $req = @(& $get 'RequestCount' 'Sum')
    $elb = @(& $get 'HTTPCode_ELB_5XX_Count' 'Sum')
    $e4 = @(& $get 'HTTPCode_ELB_4XX_Count' 'Sum')
    $tgt = @(& $get 'HTTPCode_Target_5XX_Count' 'Sum')
    $rt = @(& $get 'TargetResponseTime' 'Maximum')
    $sum = { param($points) $total = 0.0; foreach ($p in $points) { $total += [double]$p.Sum }; $total }
    $max = 0.0; foreach ($p in $rt) { if ([double]$p.Maximum -gt $max) { $max = [double]$p.Maximum } }
    [pscustomobject]@{
        Requests    = [long](& $sum $req)
        Elb5xx      = [long](& $sum $elb)
        Elb4xx      = [long](& $sum $e4)
        Target5xx   = [long](& $sum $tgt)
        MaxResponse = $max
        LastMinute  = $(if ($req.Count) { (@($req | Sort-Object Timestamp)[-1].Timestamp) } else { $null })
    }
}

function Wait-AlbStats {
    # Väntar tills lastbalanserarens siffror för sista minuten har kommit (oftast 1-2 minuter), högst 4 minuter.
    param([Parameter(Mandatory)][datetime]$From, [Parameter(Mandatory)][datetime]$To)
    $want = [datetime]::new($To.Year, $To.Month, $To.Day, $To.Hour, $To.Minute, 0, $To.Kind)
    $deadline = (Get-Date).AddMinutes(4)
    do {
        $s = Get-AlbStats -From $From -To $To
        if ($s.LastMinute -and ([datetime]$s.LastMinute).ToLocalTime() -ge $want) { return $s }
        Start-Sleep -Seconds 20
    } while ((Get-Date) -lt $deadline)
    return $s
}

function Write-AlbStats {
    param([Parameter(Mandatory)][object]$Stats)
    Write-Row 'Lastbalanseraren räknade' "$(Format-Number $Stats.Requests) anrop; 5xx från lastbalanseraren $($Stats.Elb5xx), från servrarna $($Stats.Target5xx); 4xx från lastbalanseraren $($Stats.Elb4xx) (460: klienten gav upp)"
    Write-Row 'Längsta svarstid, servrarna' "$(Format-Number $Stats.MaxResponse 2) s"
}

# --- SSH ---------------------------------------------------------------------

function Open-SshKey {
    # Hämtar nyckelparets privata nyckel ur Parameter Store till en fil som bara du kan läsa.
    if ($script:SshKey) { return $script:SshKey }
    $n = Get-Names
    $kp = (Invoke-Aws ec2 describe-key-pairs --key-names $n.KeyPair).KeyPairs[0]
    $value = Invoke-Aws ssm get-parameter --name "/ec2/keypair/$($kp.KeyPairId)" --with-decryption --query Parameter.Value
    $dir = Join-Path ([System.IO.Path]::GetTempPath()) ("$($n.Company)-ssh-" + [guid]::NewGuid().ToString('N').Substring(0, 8))
    $null = New-Item -ItemType Directory -Path $dir
    $key = Join-Path $dir 'id'
    [System.IO.File]::WriteAllText($key, (($value -replace "`r`n", "`n").TrimEnd() + "`n"))
    $null = & icacls $key /inheritance:r /grant:r "$($env:USERNAME):R"
    if ($LASTEXITCODE -ne 0) { throw "icacls kunde inte låsa $key" }
    $script:SshKey = [pscustomobject]@{ Dir = $dir; Path = $key; KnownHosts = (Join-Path $dir 'known_hosts'); KeyPair = $n.KeyPair; KeyPairId = $kp.KeyPairId }
    Write-Step "nyckeln för $($n.KeyPair) hämtad ur Parameter Store (/ec2/keypair/$($kp.KeyPairId))"
    return $script:SshKey
}

function Close-SshKey {
    # Tar bort nyckelfilen igen.
    if (-not $script:SshKey) { return }
    $dir = $script:SshKey.Dir
    $null = & icacls $script:SshKey.Path /grant:r "$($env:USERNAME):F" 2>$null
    Remove-Item -LiteralPath $dir -Recurse -Force -ErrorAction SilentlyContinue
    $gone = -not (Test-Path -LiteralPath $dir)
    $script:SshKey = $null
    Write-Step $(if ($gone) { 'nyckelfilen borttagen' } else { "nyckelfilen kunde inte tas bort: $dir" })
}

function Invoke-Ssh {
    # Kör ett bash-skript på servern som ec2-user, med -Sudo som root. Ger slutkod och utdata.
    param(
        [Parameter(Mandatory)][string]$Ip,
        [Parameter(Mandatory)][string]$Script,
        [switch]$Sudo,
        [int]$ConnectTimeout = 10
    )
    $key = Open-SshKey
    $body = ($Script -replace "`r`n", "`n")
    $b64 = [Convert]::ToBase64String([System.Text.Encoding]::UTF8.GetBytes($body))
    $shell = if ($Sudo) { 'sudo bash' } else { 'bash' }
    $remote = "echo $b64 | base64 -d | $shell"
    $errFile = [System.IO.Path]::GetTempFileName()
    try {
        $out = & ssh -n -i $key.Path -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=$($key.KnownHosts)" `
            -o "ConnectTimeout=$ConnectTimeout" -o BatchMode=yes -o LogLevel=ERROR "ec2-user@$Ip" $remote 2>$errFile
        $code = $LASTEXITCODE
        $err = [System.IO.File]::ReadAllText($errFile).Trim()
    }
    finally { Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue }
    [pscustomobject]@{ ExitCode = $code; Output = @($out | ForEach-Object { [string]$_ }); Error = $err }
}

# --- larm och mätvärden ---------------------------------------------------------

function Get-AlarmState {
    param([Parameter(Mandatory)][string]$Name)
    $a = (Invoke-Aws cloudwatch describe-alarms --alarm-names $Name).MetricAlarms
    if (-not $a) { return $null }
    return $a[0]
}

function Get-AlarmTransitions {
    # Larmets tillståndsbyten sedan $Since, äldst först.
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][datetime]$Since)
    $h = Invoke-Aws cloudwatch describe-alarm-history --alarm-name $Name --history-item-type StateUpdate --start-date (Get-AwsTime $Since) --max-records 50
    $out = foreach ($i in @($h.AlarmHistoryItems)) {
        $d = $i.HistoryData | ConvertFrom-Json
        [pscustomobject]@{
            Time   = ([datetime]$i.Timestamp).ToLocalTime()
            From   = $d.oldState.stateValue
            To     = $d.newState.stateValue
            Reason = $d.newState.stateReason
        }
    }
    return @($out | Sort-Object Time)
}

function Get-AlarmActions {
    # Larmets åtgärder (SNS) sedan $Since, äldst först.
    param([Parameter(Mandatory)][string]$Name, [Parameter(Mandatory)][datetime]$Since)
    $h = Invoke-Aws cloudwatch describe-alarm-history --alarm-name $Name --history-item-type Action --start-date (Get-AwsTime $Since) --max-records 50
    $out = foreach ($i in @($h.AlarmHistoryItems)) {
        [pscustomobject]@{ Time = ([datetime]$i.Timestamp).ToLocalTime(); Summary = $i.HistorySummary }
    }
    return @($out | Sort-Object Time)
}

function Get-GroupCpu {
    # Gruppens CPU per femminutersperiod: medel och max.
    param([Parameter(Mandatory)][datetime]$From, [Parameter(Mandatory)][datetime]$To)
    $n = Get-Names
    $r = Invoke-Aws cloudwatch get-metric-statistics --namespace AWS/EC2 --metric-name CPUUtilization `
        --dimensions "Name=AutoScalingGroupName,Value=$($n.Group)" --start-time (Get-AwsTime $From) --end-time (Get-AwsTime $To) `
        --period 300 --statistics Average Maximum
    $out = foreach ($d in @($r.Datapoints)) {
        [pscustomobject]@{ Time = ([datetime]$d.Timestamp).ToLocalTime(); Average = [double]$d.Average; Maximum = [double]$d.Maximum }
    }
    return @($out | Sort-Object Time)
}

function Get-GroupActivities {
    # Gruppens aktiviteter (start och avslut av servrar) sedan $Since, äldst först.
    param([Parameter(Mandatory)][datetime]$Since)
    $n = Get-Names
    $r = Invoke-Aws autoscaling describe-scaling-activities --auto-scaling-group-name $n.Group --max-items 50
    $out = foreach ($a in @($r.Activities)) {
        $t = ([datetime]$a.StartTime).ToLocalTime()
        if ($t -lt $Since) { continue }
        [pscustomobject]@{ Time = $t; Status = $a.StatusCode; Description = $a.Description; Cause = $a.Cause }
    }
    return @($out | Sort-Object Time)
}

function Invoke-LogsQuery {
    # Kör en Logs Insights-fråga och väntar tills den är klar. Ger raderna som objekt.
    param(
        [Parameter(Mandatory)][string]$LogGroup,
        [Parameter(Mandatory)][string]$Query,
        [Parameter(Mandatory)][datetime]$From,
        [Parameter(Mandatory)][datetime]$To
    )
    $startEpoch = [DateTimeOffset]::new($From).ToUnixTimeSeconds()
    $endEpoch = [DateTimeOffset]::new($To).ToUnixTimeSeconds()
    $q = Invoke-Aws logs start-query --log-group-name $LogGroup --start-time "$startEpoch" --end-time "$endEpoch" --query-string $Query
    $deadline = (Get-Date).AddMinutes(5)
    do {
        Start-Sleep -Seconds 2
        $res = Invoke-Aws logs get-query-results --query-id $q.queryId
    } while ($res.status -in @('Scheduled', 'Running') -and (Get-Date) -lt $deadline)
    if ($res.status -ne 'Complete') { throw "Logs Insights-frågan blev inte klar: $($res.status)" }
    $rows = foreach ($row in @($res.results)) {
        $o = [ordered]@{}
        foreach ($f in @($row)) { if ($f.field -ne '@ptr') { $o[$f.field] = $f.value } }
        [pscustomobject]$o
    }
    return @($rows)
}

# --- last ----------------------------------------------------------------------

function Start-Load {
    # Startar $Workers trådar som hämtar sidan om och om igen i $Minutes minuter. Räknar per minut.
    # Utan -RatePerSecond skickar varje tråd nästa anrop så fort svaret kommit, så lasten växer med
    # kapaciteten. Med -RatePerSecond delar trådarna på en fast takt, samma mängd anrop hur många servrar
    # som än svarar; hinner servrarna inte med blir takten lägre.
    param([Parameter(Mandatory)][string]$Url, [int]$Workers = 20, [double]$Minutes = 12, [double]$RatePerSecond = 0)
    $slots = [int][Math]::Ceiling($Minutes) + 2
    $start = Get-Date
    $deadline = $start.AddMinutes($Minutes)
    $ok = @(); $bad = @()
    for ($w = 0; $w -lt $Workers; $w++) { $ok += , ([long[]]::new($slots)); $bad += , ([long[]]::new($slots)) }
    $interval = if ($RatePerSecond -gt 0) { $Workers / $RatePerSecond } else { 0.0 }
    $jobs = for ($w = 0; $w -lt $Workers; $w++) {
        $offset = if ($interval -gt 0) { $interval * $w / $Workers } else { 0.0 }
        Start-ThreadJob -ThrottleLimit ($Workers + 10) -ArgumentList $Url, $start, $deadline, $ok[$w], $bad[$w], $interval, $offset -ScriptBlock {
            param($url, $start, $deadline, $okSlots, $badSlots, $interval, $offset)
            $handler = [System.Net.Http.SocketsHttpHandler]::new()
            $handler.AllowAutoRedirect = $false
            $handler.PooledConnectionLifetime = [TimeSpan]::FromSeconds(30)
            $client = [System.Net.Http.HttpClient]::new($handler)
            $client.Timeout = [TimeSpan]::FromSeconds(15)
            $next = $start.AddSeconds($offset)
            while ([DateTime]::Now -lt $deadline) {
                if ($interval -gt 0) {
                    $wait = ($next - [DateTime]::Now).TotalMilliseconds
                    if ($wait -gt 0) { Start-Sleep -Milliseconds ([int]$wait) }
                    $next = $next.AddSeconds($interval)
                    if ($next -lt [DateTime]::Now) { $next = [DateTime]::Now }
                    if ([DateTime]::Now -ge $deadline) { break }
                }
                $code = 0
                try {
                    $resp = $client.GetAsync($url).GetAwaiter().GetResult()
                    $code = [int]$resp.StatusCode
                    $null = $resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
                    $resp.Dispose()
                }
                catch { $code = 0 }
                $slot = [int][Math]::Floor(([DateTime]::Now - $start).TotalMinutes)
                if ($slot -ge $okSlots.Length) { $slot = $okSlots.Length - 1 }
                if ($code -ge 200 -and $code -lt 400) { $okSlots[$slot]++ } else { $badSlots[$slot]++ }
            }
            $client.Dispose()
        }
    }
    $how = if ($RatePerSecond -gt 0) { "$(Format-Number $RatePerSecond) anrop per sekund fördelat på $Workers trådar" } else { "$Workers trådar utan paus" }
    Write-Step "lasten startad: $how i $(Format-Number $Minutes) minuter"
    return [pscustomobject]@{ Jobs = @($jobs); Ok = $ok; Bad = $bad; Start = $start; Deadline = $deadline; Workers = $Workers; Minutes = $Minutes }
}

function Get-LoadMinute {
    # Antal lyckade och misslyckade anrop i en given minut (0 är den första).
    param([Parameter(Mandatory)][object]$Load, [Parameter(Mandatory)][int]$Minute)
    $o = 0L; $b = 0L
    foreach ($a in $Load.Ok) { if ($Minute -lt $a.Length) { $o += $a[$Minute] } }
    foreach ($a in $Load.Bad) { if ($Minute -lt $a.Length) { $b += $a[$Minute] } }
    return [pscustomobject]@{ Ok = $o; Bad = $b }
}

function Watch-Load {
    # Skriver en rad per minut medan lasten pågår: anrop, fel, servrar i gruppen, friska mål och CPU-larmet.
    param([Parameter(Mandatory)][object]$Load)
    $n = Get-Names
    $tgArn = (Get-TargetGroup).TargetGroupArn
    $rows = [System.Collections.Generic.List[object]]::new()
    Write-Host ('  ' + 'Minut'.PadRight(7) + 'Klockan'.PadRight(10) + 'Lyckade'.PadRight(10) + 'Fel'.PadRight(7) + 'I gruppen'.PadRight(11) + 'Friska mål'.PadRight(12) + 'CPU-larmet')
    $minute = 0
    while ($true) {
        $boundary = $Load.Start.AddMinutes($minute + 1)
        $wait = ($boundary - (Get-Date)).TotalSeconds
        if ($wait -gt 0) { Start-Sleep -Seconds ([Math]::Ceiling($wait)) }
        if ($boundary -gt $Load.Deadline.AddSeconds(30)) { break }
        $m = Get-LoadMinute -Load $Load -Minute $minute
        $g = Get-Group
        $inService = @($g.Instances | Where-Object { $_.LifecycleState -eq 'InService' }).Count
        $healthy = @(@((Invoke-Aws elbv2 describe-target-health --target-group-arn $tgArn).TargetHealthDescriptions) | Where-Object { $_.TargetHealth.State -eq 'healthy' }).Count
        $alarm = (Get-AlarmState $n.CpuAlarm).StateValue
        $row = [pscustomobject]@{ Minute = $minute + 1; Time = (Get-Date); Ok = $m.Ok; Bad = $m.Bad; InService = $inService; Desired = $g.DesiredCapacity; Healthy = $healthy; Alarm = $alarm }
        $rows.Add($row)
        Write-Host ('  ' + "$($minute + 1)".PadRight(7) + $row.Time.ToString('HH:mm').PadRight(10) + (Format-Number $m.Ok).PadRight(10) + "$($m.Bad)".PadRight(7) +
            "$inService av $($g.DesiredCapacity)".PadRight(11) + "$healthy".PadRight(12) + $alarm)
        $minute++
        if ((Get-Date) -ge $Load.Deadline) { break }
    }
    $null = Wait-Job -Job $Load.Jobs -Timeout 60
    Remove-Job -Job $Load.Jobs -Force -ErrorAction SilentlyContinue
    return $rows
}

function Stop-Load {
    # Stoppar lasttrådarna om de fortfarande går (vid fel eller Ctrl+C).
    param([object]$Load)
    if (-not $Load) { return }
    $running = @($Load.Jobs | Where-Object { $_.State -eq 'Running' })
    if ($running.Count) {
        Stop-Job -Job $running -ErrorAction SilentlyContinue
        Write-Step "lasten stoppad ($($running.Count) trådar)"
    }
    Remove-Job -Job $Load.Jobs -Force -ErrorAction SilentlyContinue
}

Export-ModuleMember -Function *
