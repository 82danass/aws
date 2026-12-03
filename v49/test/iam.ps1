#Requires -Version 7.2
<#
.SYNOPSIS
    Delmoment 2: behörigheterna, prövade i IAM:s policysimulator. Ändrar ingenting.
.DESCRIPTION
    Serverns roll skriver backup men kan inte radera. Konsultens roll läser instanser, larm och loggar men
    ändrar inget och läser varken backupen eller databasens lösenord. IT-drift tar på sig administratörsrollen
    bara med MFA och från administratörsnätet. Konsulten når läsrollen men inte administratörsrollen.
    Policyerna läses ur AWS. Simulatorn prövar inte en rolls förtroendepolicy som resurspolicy, så
    förtroendets villkor prövas för sig och användarens egen policy för sig: AWS kräver att båda tillåter.
#>
param(
    [string]$Company = 'nordvik',
    [string]$AwsProfile = 'mov-workspace',
    [string]$Region = 'eu-north-1'
)

Import-Module (Join-Path $PSScriptRoot 'nordvik.psm1') -Force
Initialize-Nordvik -Title 'IAM' -Company $Company -AwsProfile $AwsProfile -Region $Region
$n = Get-Names

$Decision = @{ allowed = 'tillåts'; explicitDeny = 'nekas uttryckligen'; implicitDeny = 'nekas, inget tillåter' }

function Invoke-Simulation {
    # simulate-principal-policy: identitetens egna policyer mot åtgärder och resurser.
    param([string]$Source, [string[]]$Actions, [string[]]$Resources, [string[]]$Context)
    $a = @('iam', 'simulate-principal-policy', '--policy-source-arn', $Source, '--action-names') + $Actions + @('--resource-arns') + $Resources
    if ($Context) { $a += '--context-entries'; $a += $Context }
    foreach ($r in @((Invoke-Aws @a).EvaluationResults)) {
        [pscustomobject]@{
            Vem      = ($Source -split '/')[-1]
            Åtgärd   = $r.EvalActionName
            Resurs   = ($r.EvalResourceName -replace '^arn:aws:s3:::', '' -replace '^arn:aws:secretsmanager:[^:]+:\d+:secret:', 'secret:' -replace '^arn:aws:iam::\d+:', '' -replace '^arn:aws:logs:[^:]+:\d+:log-group:', 'log-group:')
            Beslut   = $Decision[$r.EvalDecision]
            Raw      = $r.EvalDecision
            Policy   = (@($r.MatchedStatements | ForEach-Object { ($_.SourcePolicyId -split '/')[-1] } | Select-Object -Unique) | Select-Object -First 1)
        }
    }
}

function Invoke-TrustSimulation {
    # Förtroendepolicyns villkor, prövade med simulate-custom-policy. Satsen utan Principal och med rollen som resurs.
    param([object]$Trust, [string]$RoleArn, [string]$Caller, [string[]]$Context)
    $statements = @($Trust.Statement | Where-Object { $_.Effect -eq 'Allow' } | ForEach-Object {
            $s = [ordered]@{ Effect = 'Allow'; Action = 'sts:AssumeRole'; Resource = $RoleArn }
            if ($_.PSObject.Properties['Condition']) { $s.Condition = $_.Condition }
            $s })
    $doc = @{ Version = '2012-10-17'; Statement = $statements } | ConvertTo-Json -Depth 20 -Compress
    $a = @('iam', 'simulate-custom-policy', '--policy-input-list', $doc, '--action-names', 'sts:AssumeRole', '--resource-arns', $RoleArn, '--caller-arn', $Caller)
    if ($Context) { $a += '--context-entries'; $a += $Context }
    return @((Invoke-Aws @a).EvaluationResults)[0].EvalDecision
}

function Get-Ctx([bool]$Mfa, [string]$Ip) {
    $c = @("ContextKeyName=aws:MultiFactorAuthPresent,ContextKeyValues=$($Mfa.ToString().ToLower()),ContextKeyType=boolean")
    if ($Ip) { $c += "ContextKeyName=aws:SourceIp,ContextKeyValues=$Ip,ContextKeyType=ip" }
    return $c
}

function Get-HostIn([string]$Cidr) {
    # En adress inne i nätet: adressen själv för /32, annars den första värdadressen.
    $parts = $Cidr -split '/'
    if ($parts.Count -eq 1 -or $parts[1] -eq '32') { return $parts[0] }
    $b = [System.Net.IPAddress]::Parse($parts[0]).GetAddressBytes()
    $b[3] = [byte]($b[3] + 1)
    return ([System.Net.IPAddress]::new($b)).ToString()
}

function Test-Decisions($rows, [string[]]$Actions, [string]$Want) {
    $hit = @($rows | Where-Object { $_.Åtgärd -in $Actions })
    return ($hit.Count -ge $Actions.Count -and @($hit | Where-Object { $_.Raw -ne $Want }).Count -eq 0)
}

try {
    $acct = Get-AccountId
    $bucket = @((Invoke-Aws s3api list-buckets --query "Buckets[?starts_with(Name, '$($n.BucketPrefix)')].Name"))[0]
    if (-not $bucket) { throw "Ingen bucket som börjar med $($n.BucketPrefix)." }
    $db = (Invoke-Aws rds describe-db-instances --db-instance-identifier $n.Db).DBInstances[0]
    $secretArn = $db.MasterUserSecret.SecretArn
    $webRole = (Invoke-Aws iam get-role --role-name $n.WebRole).Role
    $roRole = (Invoke-Aws iam get-role --role-name $n.ReadonlyRole).Role
    $adminRole = (Invoke-Aws iam get-role --role-name $n.AdminRole).Role
    $logArn = "arn:aws:logs:$($Region):$($acct):log-group:$($n.AccessLog):*"
    $cols = 'Åtgärd', 'Resurs', 'Beslut', 'Policy'
    $widths = 29, 41, 21, 24
    $ucols = 'Vem', 'Åtgärd', 'Resurs', 'Beslut', 'Policy'
    $uwidths = 15, 23, 22, 21, 20

    # --- vem som finns ---------------------------------------------------------------
    Write-Section 'Roller och grupper'
    foreach ($r in @($webRole, $roRole, $adminRole)) {
        $att = @((Invoke-Aws iam list-attached-role-policies --role-name $r.RoleName).AttachedPolicies | ForEach-Object PolicyName)
        Write-Row "Roll $($r.RoleName)" ($att -join ', ')
    }
    foreach ($gName in @($n.DriftGroup, $n.KonsultGroup)) {
        $grp = Invoke-Aws iam get-group --group-name $gName
        $att = @((Invoke-Aws iam list-attached-group-policies --group-name $gName).AttachedPolicies | ForEach-Object PolicyName)
        Write-Row "Grupp $gName" "medlemmar $(@($grp.Users | ForEach-Object UserName | Sort-Object) -join ', '); policyer $($att -join ', ')"
    }
    $driftMembers = @((Invoke-Aws iam get-group --group-name $n.DriftGroup).Users | ForEach-Object UserName | Sort-Object)
    Add-Claim ((($driftMembers -join ',') -eq (($n.DriftUsers | Sort-Object) -join ','))) "IT-drift är tre personer i gruppen $($n.DriftGroup): $($driftMembers -join ', ')"

    # --- serverns roll -----------------------------------------------------------------
    Write-Section "Serverns roll $($n.WebRole)"
    $obj = "arn:aws:s3:::$bucket/db/dump.sql.gz"
    $rows = @()
    $rows += Invoke-Simulation -Source $webRole.Arn -Actions 's3:PutObject', 's3:GetObject', 's3:DeleteObject', 's3:DeleteObjectVersion' -Resources $obj
    $rows += Invoke-Simulation -Source $webRole.Arn -Actions 's3:ListBucket', 's3:DeleteBucket', 's3:PutLifecycleConfiguration', 's3:PutBucketVersioning' -Resources "arn:aws:s3:::$bucket"
    $rows += Invoke-Simulation -Source $webRole.Arn -Actions 'secretsmanager:GetSecretValue' -Resources $secretArn
    $rows += Invoke-Simulation -Source $webRole.Arn -Actions 'ec2:TerminateInstances', 'iam:CreateAccessKey' -Resources '*'
    Write-Table -Rows $rows -Columns $cols -Widths $widths
    Add-Claim (Test-Decisions $rows @('s3:PutObject', 's3:GetObject', 's3:ListBucket') 'allowed') 'Servern skriver, läser och listar backupen (PutObject, GetObject, ListBucket)'
    Add-Claim (Test-Decisions $rows @('s3:DeleteObject', 's3:DeleteObjectVersion', 's3:DeleteBucket', 's3:PutLifecycleConfiguration', 's3:PutBucketVersioning') 'explicitDeny') `
        'Servern kan aldrig radera backup: DeleteObject, DeleteObjectVersion, DeleteBucket, PutLifecycleConfiguration och PutBucketVersioning nekas uttryckligen'
    Add-Claim (Test-Decisions $rows @('secretsmanager:GetSecretValue') 'allowed') 'Servern läser databasens lösenord ur Secrets Manager, inget lösenord ligger på servern'
    Add-Claim (Test-Decisions $rows @('ec2:TerminateInstances', 'iam:CreateAccessKey') 'implicitDeny') 'Servern kan inget utöver det: att avsluta servrar och skapa nycklar nekas'

    # --- konsultens roll ----------------------------------------------------------------
    Write-Section "Konsultens roll $($n.ReadonlyRole)"
    $rows = @()
    $rows += Invoke-Simulation -Source $roRole.Arn -Actions 'ec2:DescribeInstances', 'cloudwatch:DescribeAlarms', 'cloudwatch:GetMetricData', 'ec2:TerminateInstances', 'ec2:StopInstances', 'cloudwatch:DeleteAlarms' -Resources '*'
    $rows += Invoke-Simulation -Source $roRole.Arn -Actions 'logs:FilterLogEvents', 'logs:StartQuery', 'logs:DeleteLogGroup' -Resources $logArn
    $rows += Invoke-Simulation -Source $roRole.Arn -Actions 's3:GetObject' -Resources $obj
    $rows += Invoke-Simulation -Source $roRole.Arn -Actions 's3:ListBucket' -Resources "arn:aws:s3:::$bucket"
    $rows += Invoke-Simulation -Source $roRole.Arn -Actions 'secretsmanager:GetSecretValue' -Resources $secretArn
    Write-Table -Rows $rows -Columns $cols -Widths $widths
    Add-Claim (Test-Decisions $rows @('ec2:DescribeInstances', 'cloudwatch:DescribeAlarms', 'cloudwatch:GetMetricData', 'logs:FilterLogEvents', 'logs:StartQuery') 'allowed') `
        'Konsulten läser instanser, larm, mätvärden och loggar'
    Add-Claim (Test-Decisions $rows @('ec2:TerminateInstances', 'ec2:StopInstances', 'cloudwatch:DeleteAlarms', 'logs:DeleteLogGroup') 'implicitDeny') 'Konsulten ändrar ingenting: avsluta, stoppa, ta bort larm och loggar nekas'
    Add-Claim (Test-Decisions $rows @('s3:GetObject', 's3:ListBucket', 'secretsmanager:GetSecretValue') 'implicitDeny') 'Konsulten läser varken backupen eller databasens lösenord'

    # --- IT-drift och administratörsrollen ------------------------------------------------
    $adminSource = @($adminRole.AssumeRolePolicyDocument.Statement | ForEach-Object {
            if ($_.PSObject.Properties['Condition'] -and $_.Condition.PSObject.Properties['IpAddress']) { $_.Condition.IpAddress.'aws:SourceIp' } } | ForEach-Object { $_ })[0]
    $inside = Get-HostIn $adminSource
    $outside = '203.0.113.5'
    Write-Section "IT-drift och rollen $($n.AdminRole)"
    Write-Row 'Förtroendets villkor' "MFA krävs, källadress $adminSource"
    $driftRows = @()
    foreach ($u in $n.DriftUsers) {
        $uArn = "arn:aws:iam::$($acct):user/$u"
        $driftRows += Invoke-Simulation -Source $uArn -Actions 'sts:AssumeRole' -Resources $adminRole.Arn
    }
    $direct = @(Invoke-Simulation -Source "arn:aws:iam::$($acct):user/$($n.DriftUsers[0])" -Actions 'ec2:TerminateInstances', 'ec2:DescribeInstances' -Resources '*')
    Write-Note 'Användarnas egna policyer:'
    Write-Table -Rows @($driftRows + $direct) -Columns $ucols -Widths $uwidths
    $caller1 = "arn:aws:iam::$($acct):user/$($n.DriftUsers[0])"
    $cases = @(
        [pscustomobject]@{ Fall = "utan MFA, från $inside"; Raw = Invoke-TrustSimulation -Trust $adminRole.AssumeRolePolicyDocument -RoleArn $adminRole.Arn -Caller $caller1 -Context (Get-Ctx $false $inside); Want = 'implicitDeny' }
        [pscustomobject]@{ Fall = "med MFA, från $outside"; Raw = Invoke-TrustSimulation -Trust $adminRole.AssumeRolePolicyDocument -RoleArn $adminRole.Arn -Caller $caller1 -Context (Get-Ctx $true $outside); Want = 'implicitDeny' }
        [pscustomobject]@{ Fall = "med MFA, från $inside"; Raw = Invoke-TrustSimulation -Trust $adminRole.AssumeRolePolicyDocument -RoleArn $adminRole.Arn -Caller $caller1 -Context (Get-Ctx $true $inside); Want = 'allowed' }
    )
    foreach ($c in $cases) { $c | Add-Member -NotePropertyName Beslut -NotePropertyValue $Decision[$c.Raw] }
    Write-Note "Rollens förtroende, för $($n.DriftUsers[0]):"
    Write-Table -Rows $cases -Columns 'Fall', 'Beslut' -Widths 44, 24
    Add-Claim (@($driftRows | Where-Object Raw -ne 'allowed').Count -eq 0 -and $driftRows.Count -eq 3) "Alla tre i IT-drift får begära $($n.AdminRole) (gruppens policy $($n.DriftPolicy))"
    Add-Claim (Test-Decisions $direct @('ec2:TerminateInstances', 'ec2:DescribeInstances') 'implicitDeny') 'IT-drift har inga rättigheter utan rollen: allt går genom rollen'
    Add-Claim ($cases[0].Raw -eq 'implicitDeny') "$($n.AdminRole) nekas utan MFA, även från $adminSource"
    Add-Claim ($cases[1].Raw -eq 'implicitDeny') "$($n.AdminRole) nekas från en annan adress ($outside), även med MFA"
    Add-Claim ($cases[2].Raw -eq 'allowed') "$($n.AdminRole) tillåts med MFA från $adminSource"

    # --- konsulten ---------------------------------------------------------------------
    Write-Section "Konsulten $($n.KonsultUser)"
    $kArn = "arn:aws:iam::$($acct):user/$($n.KonsultUser)"
    $kRows = @()
    $kRows += Invoke-Simulation -Source $kArn -Actions 'sts:AssumeRole' -Resources $roRole.Arn
    $kRows += Invoke-Simulation -Source $kArn -Actions 'sts:AssumeRole' -Resources $adminRole.Arn
    $kRows += Invoke-Simulation -Source $kArn -Actions 'ec2:DescribeInstances' -Resources '*'
    Write-Note 'Konsultens egen policy:'
    Write-Table -Rows $kRows -Columns $ucols -Widths $uwidths
    $roCases = @(
        [pscustomobject]@{ Fall = 'utan MFA'; Raw = Invoke-TrustSimulation -Trust $roRole.AssumeRolePolicyDocument -RoleArn $roRole.Arn -Caller $kArn -Context (Get-Ctx $false $null); Want = 'implicitDeny' }
        [pscustomobject]@{ Fall = 'med MFA'; Raw = Invoke-TrustSimulation -Trust $roRole.AssumeRolePolicyDocument -RoleArn $roRole.Arn -Caller $kArn -Context (Get-Ctx $true $null); Want = 'allowed' }
    )
    foreach ($c in $roCases) { $c | Add-Member -NotePropertyName Beslut -NotePropertyValue $Decision[$c.Raw] }
    Write-Note "Förtroendet för $($n.ReadonlyRole):"
    Write-Table -Rows $roCases -Columns 'Fall', 'Beslut' -Widths 44, 24
    $toRo = @($kRows | Where-Object { $_.Åtgärd -eq 'sts:AssumeRole' -and $_.Resurs -like "*$($n.ReadonlyRole)" })[0]
    $toAdmin = @($kRows | Where-Object { $_.Åtgärd -eq 'sts:AssumeRole' -and $_.Resurs -like "*$($n.AdminRole)" })[0]
    Add-Claim ($toRo.Raw -eq 'allowed' -and $roCases[1].Raw -eq 'allowed' -and $roCases[0].Raw -eq 'implicitDeny') "Konsulten når $($n.ReadonlyRole), bara med MFA"
    Add-Claim ($toAdmin.Raw -eq 'implicitDeny') "Konsulten når inte $($n.AdminRole)"
    Add-Claim (@($kRows | Where-Object { $_.Åtgärd -eq 'ec2:DescribeInstances' })[0].Raw -eq 'implicitDeny') 'Konsulten läser ingenting utan rollen'
}
catch {
    Write-Host ''
    Write-Note "Avbrutet: $($_.Exception.Message)"
    Add-Claim $false "Skriptet kunde inte pröva allt: $($_.Exception.Message)"
}

exit (Complete-Nordvik)
