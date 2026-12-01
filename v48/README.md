# v48 - Monitorering och cloud native

**Daniel Assarélius** · MOV25 · Amazon Web Services · Novatrix AB

Repo: [github.com/82danass/aws](https://github.com/82danass/aws) · Vecka: [v48](https://github.com/82danass/aws/tree/master/v48)

- [x] Skapa avsnitt för v48 och uppdatera README
- [x] Sätt upp CloudWatch för att övervaka CPU, minne, disk och loggning i lösningen och konfigurera larm för relevanta tröskelvärden
- [x] Samla loggar centralt så att de går att söka och följa upp
- [x] Kör en del av lösningen som container eller serverless alternativt redogör för en strategi för hur Novatrix skulle kunna ta steg mot cloud native och vilka tjänster som då är relevanta
- [x] Förklara varför central monitorering av CPU, minne, disk och loggning är väsentlig i en skalbar molnmiljö och dokumentera monitoreringen och cloud native-strategin

## Lösningen

WordPress-stacken från v47 med central monitorering av CPU, minne, disk och loggar, byggd som kod i samma stack. Lastbalanseraren, Auto Scaling-gruppen med två till fyra servrar, databasen i RDS, filerna på EFS och backupen i S3 är v47:s. Nytt i v48:

| Del | Tjänst | Namn |
| --- | --- | --- |
| Agenten | CloudWatch-agenten på varje server: minne och disk varje minut, tre loggfiler | `amazon-cloudwatch-agent`, installerad av [`v48/wordpress.sh`](wordpress.sh) |
| Agentens behörighet | AWS-policyn `CloudWatchAgentServerPolicy` på servrarnas roll | `rol-novatrix-v48-web` |
| Gruppens egna mätvärden | Auto Scaling: gruppens storlek och servrar i drift varje minut | `asg-novatrix-v48-web` |
| Loggarna | CloudWatch Logs, en stream per server, 30 dagar | `/novatrix/v48/httpd-access`, `/novatrix/v48/httpd-error`, `/novatrix/v48/boot` |
| Larmen | CloudWatch alarms för CPU, minne, disk och servrar som inte svarar | `novatrix-v48-cpu`, `novatrix-v48-memory`, `novatrix-v48-disk`, `novatrix-v48-unhealthy` |
| Aviseringen | SNS-ämne med två e-postprenumerationer | `novatrix-v48-alerts` |
| Översikten | CloudWatch dashboard | `novatrix-v48` |

```mermaid
flowchart TB
    subgraph ASG["asg-novatrix-v48-web &middot; 2 till 4 servrar"]
        subgraph S1["ec2-novatrix-v48-web &middot; eu-north-1a"]
            A1("CloudWatch-agenten")
        end
        subgraph S2["ec2-novatrix-v48-web &middot; eu-north-1b"]
            A2("CloudWatch-agenten")
        end
        GM("Gruppens mätvärden<br/>varje minut")
    end

    EC2[["EC2<br/>CPU för varje server"]]
    ALB{{"alb-novatrix-v48<br/>health check på /wp-login.php"}}

    subgraph CW["CloudWatch &middot; eu-north-1"]
        MET[("Mätvärden<br/>per server och för gruppen")]
        LOG[("Loggrupper &middot; 30 dagar &middot; en stream per server<br/>/novatrix/v48/httpd-access<br/>/novatrix/v48/httpd-error<br/>/novatrix/v48/boot")]
        ALARM["Larmen<br/>novatrix-v48-cpu &middot; över 70 %<br/>novatrix-v48-memory &middot; över 80 %<br/>novatrix-v48-disk &middot; över 80 %<br/>novatrix-v48-unhealthy &middot; över 0"]
        DASH[/"Dashboard novatrix-v48"/]
        LI("Logs Insights")
    end

    SNS[["novatrix-v48-alerts<br/>SNS"]]
    MAIL(["Driftens e-post<br/>två adresser"])

    A1 -->|"minne och disk"| MET
    A2 --> MET
    A1 -->|"access_log, error_log<br/>cloud-init-output.log"| LOG
    A2 --> LOG
    GM -->|"servrar i drift"| MET
    EC2 -->|"CPU"| MET
    ALB -->|"sjuka mål"| MET
    MET --> ALARM
    ALARM -->|"ALARM och OK"| SNS
    SNS -->|"e-post"| MAIL
    MET --> DASH
    LOG --> DASH
    LOG --> LI
```

## CloudWatch-agenten

CPU mäter EC2 för varje server utan agent. Minne och disk syns bara inifrån servern. [`v48/wordpress.sh`](wordpress.sh) installerar därför paketet `amazon-cloudwatch-agent` på varje server som gruppen startar, skriver konfigurationen nedan till `/opt/aws/amazon-cloudwatch-agent/etc/mov.json` och startar agenten. Rollen `rol-novatrix-v48-web` har AWS-policyn `CloudWatchAgentServerPolicy`, som låter agenten skicka mätvärden och loggar.

`__LOG_GROUPS__` byts vid start mot `LOG_GROUPS` ur `/etc/mov/deploy.env`, som cloud-init skriver ur profilen: `/novatrix/v48`.

```json
{
  "agent": { "metrics_collection_interval": 60, "run_as_user": "root" },
  "metrics": {
    "namespace": "CWAgent",
    "append_dimensions": {
      "AutoScalingGroupName": "${aws:AutoScalingGroupName}",
      "InstanceId": "${aws:InstanceId}"
    },
    "aggregation_dimensions": [["AutoScalingGroupName"]],
    "metrics_collected": {
      "mem": { "measurement": ["mem_used_percent"] },
      "disk": { "measurement": ["used_percent"], "resources": ["/"], "drop_device": true }
    }
  },
  "logs": {
    "logs_collected": {
      "files": {
        "collect_list": [
          { "file_path": "/var/log/httpd/access_log", "log_group_name": "__LOG_GROUPS__/httpd-access", "log_stream_name": "{instance_id}" },
          { "file_path": "/var/log/httpd/error_log", "log_group_name": "__LOG_GROUPS__/httpd-error", "log_stream_name": "{instance_id}" },
          { "file_path": "/var/log/cloud-init-output.log", "log_group_name": "__LOG_GROUPS__/boot", "log_stream_name": "{instance_id}" }
        ]
      }
    }
  }
}
```

| Inställning | Värde | Varför |
| --- | --- | --- |
| Intervall | var 60:e sekund | en mätpunkt i minuten till dashboardens grafer och larmens femminutersperioder |
| Dimensioner | gruppens namn och serverns instance id på varje mätvärde | minne och disk går att följa per server |
| Aggregering | `AutoScalingGroupName` | Agenten skickar också varje mätvärde med bara gruppens namn. CloudWatch räknar då medlet över alla servrar i gruppen. Det är det medlet larmen bevakar. |
| Minne | `mem_used_percent` | använt minne i procent av serverns 1 GiB |
| Disk | `used_percent` på `/`, utan enhetens namn | rotdisken på 8 GB med systemet, paketen och loggarna. WordPress-filerna ligger på EFS. |
| Användare | `root` | `/var/log/httpd` kan bara läsas av root |
| Loggar | tre filer, en stream per server med serverns instance id som namn | se [Central loggning](#central-loggning) |

## Larmen

Fyra larm i CloudWatch bevakar gruppen och målgruppen, aldrig en enskild server. Alla fyra kräver att tröskeln är passerad i fem minuter, så en kort topp larmar inte. Vart och ett skickar till SNS-ämnet `novatrix-v48-alerts` både när det slår till (`ALARM`) och när det går tillbaka (`OK`). Ämnet skickar vidare till två e-postadresser.

| Larm | Mätvärde | Slår till | Varför tröskeln |
| --- | --- | --- | --- |
| `novatrix-v48-cpu` | `AWS/EC2` `CPUUtilization`, medel över gruppen | över 70 % i en femminutersperiod | Gruppen skalar redan när medlet går över 50 %. Ligger det över 70 % i fem minuter har skalningen inte hunnit ikapp eller så står gruppen på sitt tak om fyra servrar. EC2 skickar CPU var femte minut, så perioden är fem minuter. |
| `novatrix-v48-memory` | `CWAgent` `mem_used_percent`, medel över gruppen | över 80 % i en femminutersperiod | En t3.micro har 1 GiB minne. Över 80 % finns lite kvar för fler httpd- och PHP-processer när trafiken ökar. Skalningen läser inte minnet, så det här larmet är det enda som ser det. |
| `novatrix-v48-disk` | `CWAgent` `disk_used_percent` på `/`, medel över gruppen | över 80 % i en femminutersperiod | Rotdisken är 8 GB. Vid 80 % återstår en femtedel innan httpd inte kan skriva sina loggar och `dnf` inte kan installera uppdateringar. |
| `novatrix-v48-unhealthy` | `AWS/ApplicationELB` `UnHealthyHostCount` i `tg-novatrix-v48-web`, högsta värdet per minut | över 0 fem minuter i rad | Gruppen byter själv ut en server som inte klarar sin health check. Larmet slår till när det ändå har funnits en sjuk server i fem minuter i rad. Varför den blev sjuk står i dess loggar i CloudWatch, också när gruppen redan har avslutat den. |

## Dashboarden

`novatrix-v48` visar gruppen på ett ställe. Graferna pekar på gruppens, målgruppens och lastbalanserarens namn ur stacken och följer därför de servrar som kör just nu.

| Graf | Vad den visar |
| --- | --- |
| CPU, medel över gruppen (%) | `CPUUtilization` med larmgränsen 70 % inritad |
| Minne och disk, medel över gruppen (%) | `mem_used_percent` och `disk_used_percent` med larmgränsen 80 % inritad |
| Servrar i gruppen och friska mål | `GroupInServiceInstances` från gruppen och `HealthyHostCount` från lastbalanseraren |
| Anrop och svar med fel genom lastbalanseraren | `RequestCount` och `HTTPCode_Target_5XX_Count` per minut |
| Webbserverns fel, alla servrar | de 50 senaste raderna i `/novatrix/v48/httpd-error` med serverns stream |

## Central loggning

Agenten skickar tre loggfiler från varje server till tre loggrupper som stacken skapar. Varje server skriver till en egen stream med sitt instance id som namn, så varje rad går att spåra till sin server och en sökning i loggruppen täcker alla servrar.

| Loggrupp | Fil på servern | Innehåll |
| --- | --- | --- |
| `/novatrix/v48/httpd-access` | `/var/log/httpd/access_log` | varje anrop med statuskod: besökarnas sidor och lastbalanserarens health checks |
| `/novatrix/v48/httpd-error` | `/var/log/httpd/error_log` | webbserverns fel |
| `/novatrix/v48/boot` | `/var/log/cloud-init-output.log` | serverns första start: cloud-init och `wordpress.sh` steg för steg |

| Inställning | Värde | Varför |
| --- | --- | --- |
| Lagringstid | 30 dagar, `RetentionInDays: 30` | Samma tid som dumparna i S3. En månad bakåt räcker för att följa upp ett fel. Äldre loggar kostar lagring utan att användas. |
| Grupperna | skapade av stacken, inte av agenten | Lagringstiden står i koden. Grupperna rivs med stacken. |

### Söka i loggarna

En fråga i CloudWatch Logs Insights söker i hela loggruppen, alltså i alla servrars streams på en gång. Anrop per server i `/novatrix/v48/httpd-access`:

```text
stats count(*) as requests by @logStream
```

Svar med statuskod 5xx från alla servrar, nyast först, i samma loggrupp. Raderna har httpd:s format `combined`, där statuskoden står direkt efter anropets citattecken:

```text
fields @timestamp, @logStream, @message
| filter @message like /" 5[0-9][0-9] /
| sort @timestamp desc
| limit 50
```

## Monitoreringen som kod

Agenten, larmen, SNS-ämnet, loggrupperna och dashboarden står i repot. `mov up v48` skapar dem i samma CloudFormation-stack som servrarna och `mov down v48` tar bort dem med stacken. Inget av det är skapat i konsolen.

| Fil | Vad den håller |
| --- | --- |
| [`mov-workspace/profiles/v48.json`](../mov-workspace/profiles/v48.json) | veckans profil: v47:s resurser med agentens behörighet på rollen, gruppens mätvärden, loggrupperna, SNS-ämnet, larmen och dashboarden |
| [`v48/wordpress.sh`](wordpress.sh) | WordPress och CloudWatch-agenten på varje server i gruppen |
| [`mov-workspace/profiles/v47.json`](../mov-workspace/profiles/v47.json) | nätverket, budgeten och stegen som v48 ärver |

Profilen ärver v47. Listan med resurser äger v48 själv, eftersom en lista ärvs hel eller inte alls. Servrarnas cloud-init i launch template kör `v48/wordpress.sh` och skriver `LOG_GROUPS=/novatrix/v48` i `/etc/mov/deploy.env`.

Larmen i [`mov-workspace/profiles/v48.json`](../mov-workspace/profiles/v48.json). `@resourceId:webgroup` blir gruppens namn, `@resourceId:alerts` ämnets ARN och de två `@attribute:` målgruppens och lastbalanserarens namn i CloudWatch när mov bygger mallen.

```json
{
  "type": "AWS::CloudWatch::Alarm",
  "purpose": "cpualarm",
  "name": "novatrix-${env}-cpu",
  "properties": {
    "AlarmName": "novatrix-${env}-cpu",
    "AlarmDescription": "CPU över 70 % i medel över gruppen i 5 minuter.",
    "Namespace": "AWS/EC2",
    "MetricName": "CPUUtilization",
    "Dimensions": [
      {
        "Name": "AutoScalingGroupName",
        "Value": "@resourceId:webgroup"
      }
    ],
    "Statistic": "Average",
    "Period": 300,
    "EvaluationPeriods": 1,
    "Threshold": 70,
    "ComparisonOperator": "GreaterThanThreshold",
    "AlarmActions": [
      "@resourceId:alerts"
    ],
    "OKActions": [
      "@resourceId:alerts"
    ]
  }
}
```

```json
{
  "type": "AWS::CloudWatch::Alarm",
  "purpose": "memalarm",
  "name": "novatrix-${env}-memory",
  "properties": {
    "AlarmName": "novatrix-${env}-memory",
    "AlarmDescription": "Minnet över 80 % i medel över gruppen i 5 minuter.",
    "Namespace": "CWAgent",
    "MetricName": "mem_used_percent",
    "Dimensions": [
      {
        "Name": "AutoScalingGroupName",
        "Value": "@resourceId:webgroup"
      }
    ],
    "Statistic": "Average",
    "Period": 300,
    "EvaluationPeriods": 1,
    "Threshold": 80,
    "ComparisonOperator": "GreaterThanThreshold",
    "AlarmActions": [
      "@resourceId:alerts"
    ],
    "OKActions": [
      "@resourceId:alerts"
    ]
  }
}
```

```json
{
  "type": "AWS::CloudWatch::Alarm",
  "purpose": "diskalarm",
  "name": "novatrix-${env}-disk",
  "properties": {
    "AlarmName": "novatrix-${env}-disk",
    "AlarmDescription": "Disken över 80 % i medel över gruppen i 5 minuter.",
    "Namespace": "CWAgent",
    "MetricName": "disk_used_percent",
    "Dimensions": [
      {
        "Name": "AutoScalingGroupName",
        "Value": "@resourceId:webgroup"
      }
    ],
    "Statistic": "Average",
    "Period": 300,
    "EvaluationPeriods": 1,
    "Threshold": 80,
    "ComparisonOperator": "GreaterThanThreshold",
    "AlarmActions": [
      "@resourceId:alerts"
    ],
    "OKActions": [
      "@resourceId:alerts"
    ]
  }
}
```

```json
{
  "type": "AWS::CloudWatch::Alarm",
  "purpose": "unhealthyalarm",
  "name": "novatrix-${env}-unhealthy",
  "properties": {
    "AlarmName": "novatrix-${env}-unhealthy",
    "AlarmDescription": "Minst en server har inte klarat lastbalanserarens health check på 5 minuter.",
    "Namespace": "AWS/ApplicationELB",
    "MetricName": "UnHealthyHostCount",
    "Dimensions": [
      {
        "Name": "TargetGroup",
        "Value": "@attribute:webtargets.TargetGroupFullName"
      },
      {
        "Name": "LoadBalancer",
        "Value": "@attribute:alb.LoadBalancerFullName"
      }
    ],
    "Statistic": "Maximum",
    "Period": 60,
    "EvaluationPeriods": 5,
    "Threshold": 0,
    "ComparisonOperator": "GreaterThanThreshold",
    "AlarmActions": [
      "@resourceId:alerts"
    ],
    "OKActions": [
      "@resourceId:alerts"
    ]
  }
}
```

## Deploya från kod

![mov up v48: preflight, budgeten och stacken med v47:s nät, lastbalanserare, databas, EFS och Auto Scaling-grupp samt veckans tre loggrupper, SNS-ämnet, de fyra larmen och dashboarden](img/mov_up_v48.svg)

`mov up v48` bygger stacken `stk-novatrix-v48` med 67 resurser: v47:s 58 och veckans nio. SNS skickar ett bekräftelsemejl till var och en av de två adresserna. Larmen når en adress först när den har bekräftat.

## Verifiering

Allt läst ur AWS efter `mov up v48`, när båda servrarna svarade på sin health check och agenten hade skickat i tre minuter.

| Kontroll | Vad den visar | Svar |
| --- | --- | --- |
| sidan | WordPress svarar på lastbalanserarens adress | `200` |
| health check | servrarna i `tg-novatrix-v48-web` | båda `healthy` |
| agentens mätvärden | `CWAgent` med gruppens namn | `mem_used_percent` och `disk_used_percent`, båda per server och för hela gruppen |
| minnet | medel över gruppen de senaste fem minuterna | 31,3-31,4 % |
| disken | medel över gruppen de senaste fem minuterna | 25,7 % |
| loggarna | streams i var och en av de tre loggrupperna | två, en per server, med serverns instance id som namn |
| larmen | tillstånd och tröskel | alla fyra `OK`, trösklarna 70, 80, 80 och 0 |
| dashboarden | dashboards med veckans namn | `novatrix-v48` |

```powershell
aws cloudwatch describe-alarms --profile mov-workspace --alarm-name-prefix novatrix-v48- --query 'MetricAlarms[].[AlarmName,StateValue,Threshold]' --output text
aws logs describe-log-streams --profile mov-workspace --log-group-name /novatrix/v48/httpd-access --query 'logStreams[].logStreamName' --output text
aws cloudwatch describe-alarm-history --profile mov-workspace --alarm-name novatrix-v48-cpu --history-item-type StateUpdate --query 'AlarmHistoryItems[].[Timestamp,HistorySummary]' --output text
```

### Larmet under last

Jag lade last på lastbalanserarens adress från 20 trådar i 12 minuter: 33 031 anrop, alla besvarade med `200`. Sedan läste jag gruppens CPU, larmens historik och gruppens aktiviteter ur AWS.

| Steg | Vad som hände |
| --- | --- |
| Efter 4 minuter | `novatrix-v48-cpu` går från `OK` till `ALARM`. Samma minut startar gruppen en tredje server genom sin skalning på medel-CPU 50 % |
| Efter 6 minuter | gruppen startar en fjärde server och är vid sitt max |
| Den högsta femminutersperioden | gruppens medel-CPU 87,9 % |
| När lasten slutar efter 12 minuter | larmet går tillbaka till `OK` en minut senare |
| Hela tiden | ingen server föll ur sin health check: `novatrix-v48-unhealthy` stod kvar på `OK` |

Efter lasten sökte jag i `/novatrix/v48/httpd-access` med de två frågorna under [Söka i loggarna](#söka-i-loggarna):

| Fråga | Svar |
| --- | --- |
| anrop per server | 12 214 och 12 206 från de två första servrarna, 6 079 och 3 792 från den tredje och den fjärde som gruppen startade under lasten |
| svar med statuskod 5xx | inga av 34 165 rader |

### Larmet som mejl

Under den första lasten hade ingen av de två adresserna bekräftat sin prenumeration. SNS tog emot larmen men skickade dem inte vidare till någon. När båda adresserna var bekräftade lade jag samma last i 9 minuter till:

| Steg | Vad som hände |
| --- | --- |
| Efter 4,5 minuter | `novatrix-v48-cpu` går från `OK` till `ALARM` på gruppens medel-CPU 96,3 %. Samma minut levererar SNS mejlet till båda adresserna, inget misslyckas |
| Efter 7,5 minuter | gruppen startar två servrar till på en gång |
| När lasten slutar efter 9 minuter | 18 559 anrop, ett av dem utan svar |
| 2,5 minuter senare | larmet går tillbaka till `OK` och SNS skickar ett andra mejl till båda adresserna |

Ur larmmejlet:

```text
- Name: novatrix-v48-cpu
- Description: CPU över 70 % i medel över gruppen i 5 minuter.
- State Change: OK -> ALARM
- Reason for State Change: Threshold Crossed: 1 datapoint [96.33429837629573 (01/12/26 14:46:00)] was greater than the threshold (70.0).
- Dimensions: [AutoScalingGroupName = asg-novatrix-v48-web]
```

## Cloud native för Novatrix

### Strategin

Novatrix kör WordPress på servrar som gruppen startar och byter ut. Varje server installerar paket, WordPress och agenten när den startar och är en hel maskin att hålla uppdaterad. Steget mot cloud native är att låta AWS köra maskinerna: containrar på Fargate för det som körs hela tiden och schemalagda tasks för det som körs ibland. Delarna flyttas en i taget, den minsta och mest fristående först.

| Steg | Del | Tjänst | Varför |
| --- | --- | --- | --- |
| 1 | Den dagliga dumpen | schemalagd task på ECS Fargate, startad av EventBridge Scheduler | Fristående, körs en gång om dygnet och rör inte sidan. Bygger ECR, ECS-klustret och taskrollerna som steg 2 behöver. |
| 2 | WordPress | ECS-tjänst på Fargate bakom samma lastbalanserare, filerna på samma EFS | Inga servrar att patcha. Imagen med httpd, PHP och WordPress byggs en gång i stället för att varje server installerar paketen vid start. Tjänsten skalar på CPU som gruppen gör idag. |
| 3 | Uppladdade bilder och filer | S3 med CloudFront framför. Ett tillägg i WordPress lägger uppladdningarna i S3. | Bilderna levereras från CloudFront nära besökaren utan att gå genom servrarna och EFS. |
| 4 | Databasen | RDS för MariaDB kvar, Aurora Serverless v2 när lasten kräver det | Lastbalanserarens health check frågar `/wp-login.php` var 15:e sekund och sidan läser databasen varje gång, så databasen vilar aldrig. Aurora Serverless v2 skulle hela tiden kosta minst sin lägsta kapacitet, mer än en db.t4g.micro för 11,68 USD i månaden (v47). Bytet lönar sig först när lasten växer förbi en fast instans. |

WordPress är en PHP-applikation som körs hela tiden under httpd och läser sina filer från disk. Det passar en container. Lambda kör kod per anrop i högst 15 minuter och passar jobb som startar och slutar. Fargate kör containrarna utan servrar att patcha och utan ett kluster att sköta. EKS ger Kubernetes och ett kontrollplan som kostar varje timme. Novatrix behöver inget av det.

Monitoreringen följer med: ECS skickar CPU och minne per tjänst till CloudWatch utan agent, containrarnas loggar går med loggdrivern `awslogs` till loggrupper som i v48 och larmen bevakar tjänstens namn i stället för gruppens. SNS-ämnet och dashboarden är desamma.

### Första steget: den dagliga dumpen som schemalagd task

Idag har varje server timern `wordpress-backup.timer`, som kör skriptet `wordpress-backup` en gång om dygnet. Med fyra servrar startar fyra timers. Låset på EFS och kontrollen av dagens dump i bucketen gör att bara den första dumpar. De andra tar låset efter den och hoppar över när dagens dump redan finns. I v47:s verifiering hoppade den andra servern över sin. Dumpen körs på en server som samtidigt tar emot besökare.

Som schemalagd task flyttar skriptet ut ur servrarna. Profilen får de här resurserna:

| Resurs | Vad den gör |
| --- | --- |
| `AWS::ECR::Repository` | håller imagen: Amazon Linux 2023 med `mariadb105`, AWS CLI och `wordpress-backup` utan låset och kontrollen av dagens dump |
| `AWS::ECS::Cluster` | klustret som tasken körs i, utan servrar |
| `AWS::ECS::TaskDefinition` | Fargate med 0,25 vCPU och 0,5 GB minne. Regionen och `DB_HOST`, `DB_NAME`, `DB_SECRET` och `BACKUP_BUCKET` ur stacken kommer som miljövariabler i stället för ur `deploy.env`. Utskriften går med loggdrivern `awslogs` till `/novatrix/v48/backup`. |
| `AWS::Logs::LogGroup` | `/novatrix/v48/backup`, 30 dagar som de andra loggrupperna |
| `AWS::IAM::Role`, taskens roll | läser databasens lösenord och lägger dumpar under `db/` i bucketen |
| `AWS::IAM::Role`, execution role | AWS-policyn `AmazonECSTaskExecutionRolePolicy`: hämtar imagen ur ECR och skriver loggarna |
| `AWS::EC2::SecurityGroup` | taskens security group utan regler in. `sgr-novatrix-v48-db` får en regel för MySQL 3306 från den. |
| `AWS::Scheduler::Schedule` | `cron(0 3 * * ? *)` startar tasken i subnäten `web` och `web2` med publik adress. Schemats roll får `ecs:RunTask` och `iam:PassRole` för taskens två roller. |
| `AWS::Events::Rule` och `AWS::SNS::TopicPolicy` | fångar en task som stannar med en annan kod än 0 och skickar den till `novatrix-v48-alerts` |

Tasken kör i samma publika subnät som servrarna och når ECR, Secrets Manager och S3 samma väg ut. NACL:en för dataskiktet släpper redan in MySQL från de två publika subnäten.

Ur den befintliga koden försvinner avsnittet om backup i `wordpress.sh`: skriptet, timern och den första dumpen vid start. Servrarnas policy `pol-novatrix-v48-web` behåller bara `ReadDbSecret`. `WriteDumps` och `ListDumps` tas bort, eftersom servrarna inte längre dumpar och ingen behöver leta efter dagens dump.

En task på Fargate och inte en Lambda: `mysqldump` finns inte i Lambdas miljö och skulle behöva packas med funktionen. En Lambda i VPC:t får ingen publik adress. För att nå Secrets Manager behöver den en NAT gateway eller en interface endpoint. Båda kostar per timme. En task på Fargate kör samma skript som idag i en container och når allt som servrarna når.

### Vad flytten ger

| | Idag, en timer på varje server | Schemalagd task |
| --- | --- | --- |
| Skalbarhet | En timer per server, två till fyra som alla startar skriptet. Dumpen tar CPU från en server som tar emot besökare och räknas in i gruppens medel-CPU, som skalningen och CPU-larmet läser. | En dump om dygnet oavsett antal servrar. Tasken har egen CPU och eget minne, som kan ökas när databasen växer utan att servrarna ändras. |
| Kostnad | Ingen egen rad, men dumpen förbrukar CPU-krediter på en t3.micro som annars betjänar besökare. | Fargate debiteras per sekund medan tasken kör, minst en minut. EventBridge Scheduler har 14 miljoner anrop i månaden utan kostnad. Mellan dumparna körs ingenting. |
| Drift | Utskriften hamnar i journalen på den server som körde. En dump som misslyckas larmar inte. Gruppen kan avsluta servern mitt i en dump. Servrarna får skriva i backup-bucketen. | Schemat, imagen och behörigheterna står i profilen. Utskriften ligger i `/novatrix/v48/backup`. En misslyckad dump går till samma SNS-ämne som larmen. Bara tasken får skriva i bucketen. |

## Varför central monitorering

I en skalbar miljö är servrarna inte fasta. Det som övervakas är tjänsten och gruppen, inte en maskin.

| | I den här lösningen |
| --- | --- |
| Servrarna kommer och går | Gruppen bytte ut en server på två minuter i v47 och startade en tredje och en fjärde under lasten ovan. Ett larm på en servers instance id bevakar en server som snart inte finns. Agenten skickar minne och disk också för hela gruppen och larmen bevakar gruppens namn, så en ny server räknas in så snart dess agent kör. |
| CPU räcker inte | EC2 mäter CPU utifrån men ser inte minnet eller disken inne i servern. Skalningen läser bara CPU. En server utan minne eller disk kvar kan sluta svara utan att CPU stiger och utan att gruppen skalar. Därför skickar agenten minne och disk och därför har de egna larm. |
| Loggarna överlever servern | En servers disk raderas med servern. När gruppen avslutar en server som inte svarar försvinner orsaken med disken, om loggarna inte redan ligger i CloudWatch. Servrarna går inte heller att logga in på: de har varken SSH-nyckel eller regel för SSH. Loggarna läses i CloudWatch. En fråga i Logs Insights söker i alla servrars loggar på en gång. |
| Larm i stället för att titta | Skalningen sköter det väntade. Larmen säger till när den inte räcker: CPU över 70 % trots skalningen, minne eller disk som skalningen inte ser och en server som förblir sjuk. De skickar till SNS-ämnet både när de slår till och när de går tillbaka, så ingen behöver bevaka dashboarden. Dashboarden är till för när ett larm kommer: CPU, servrarna, felen och de senaste felraderna på ett ställe. |

## Riva miljön när jag är klar

```powershell
mov -w D:\MOV25\GitHub\aws\mov-workspace down v48 -y --wait
```

Bucketen töms först eftersom CloudFormation inte raderar en bucket som innehåller något. Sedan går budgeten och stacken: lastbalanseraren, gruppen med sina servrar, databasen, larmen, SNS-ämnet, loggrupperna med sina loggar, dashboarden och resten. Databasens sista snapshot raderar mov när stacken är borta.
