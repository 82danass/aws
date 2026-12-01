# AWS

**Daniel Assarélius** · MOV25 · Amazon Web Services · Novatrix AB

Repo: [github.com/82danass/aws](https://github.com/82danass/aws)

## Uppgifter

### [v42 — Compute och kom igång](v42/README.md)
- [x] Sätt upp kursrepo på GitHub (README med namn, kurs, veckorubrik)
- [x] Provisionera en EC2-instans med Amazon Linux, key pair och security group
- [x] Konfigurera värdmiljön: anslut via SSH och installera en webbserver
- [x] Driftsätt webbsidan om Novatrix på instansens publika IP
- [x] Verifiera och dokumentera
- [x] Kostnadskontroll: månadsbudget i AWS Budgets med larm på faktisk och prognostiserad kostnad

### [v43 — IAM och identitet](v43/README.md)
- [x] Skapa avsnitt för v43 och uppdatera README
- [x] Skapa IAM-användare och grupper för Novatrix roller, t.ex. drift och utveckling
- [x] Skapa och koppla policies enligt least privilege
- [x] Skapa en IAM-roll som låter en AWS-tjänst nå en annan
- [x] Verifiera och dokumentera

### [v44 — Nätverk och säkerhet](v44/README.md)
- [x] Skapa avsnitt för v44 och uppdatera README
- [x] Bygg ett VPC med publika och privata subnät, route tables och internet gateway
- [x] Säkra trafiken med security groups och NACL:er
- [x] Placera webbservern i ett publikt subnät och förbered ett privat subnät för databasen
- [x] Verifiera och dokumentera nätverket med en skiss

### [v45 — Storage och databas](v45/README.md)
- [x] Skapa avsnitt för v45 och uppdatera README
- [x] Provisionera en databas i RDS med MariaDB/MySQL i ett privat subnät
- [x] Sätt upp delad lagring i EFS för WordPress-filerna
- [x] Skapa en S3-bucket för databasens backup, med livscykelregel på 14 dagar och automatisk backup i RDS
- [x] Installera WordPress och koppla den mot databasen och den delade lagringen
- [x] Säkra åtkomsten i lager
- [x] Verifiera och dokumentera

### [v46 — IaC med CloudFormation](v46/README.md)
- [x] Skapa avsnitt för v46 med templates versionshanterade i repot
- [x] Skriv CloudFormation-template(s) för centrala delar av stacken
- [x] Deploya stacken från kod
- [x] Visa versionshantering (ändring och historik)
- [x] Dokumentera hur stacken återskapas

### [v47 — Skalbarhet och tillgänglighet](v47/README.md)
- [x] Skapa avsnitt för v47 och uppdatera README
- [x] Skapa ett launch template för WordPress-instansen
- [x] Sätt upp en Auto Scaling-grupp över flera Availability Zones
- [x] Placera en Application Load Balancer med health checks framför gruppen
- [x] Beräkna månadskostnaden med AWS Pricing Calculator
- [x] Verifiera och dokumentera

### [v48 — Monitorering och cloud native](v48/README.md)
- [x] Skapa avsnitt för v48 och uppdatera README
- [x] Sätt upp CloudWatch för att övervaka CPU, minne, disk och loggning i lösningen och konfigurera larm för relevanta tröskelvärden
- [x] Samla loggar centralt så att de går att söka och följa upp
- [x] Kör en del av lösningen som container eller serverless alternativt redogör för en strategi för hur Novatrix skulle kunna ta steg mot cloud native och vilka tjänster som då är relevanta
- [x] Förklara varför central monitorering av CPU, minne, disk och loggning är väsentlig i en skalbar molnmiljö och dokumentera monitoreringen och cloud native-strategin
