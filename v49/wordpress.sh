#!/usr/bin/env bash
#
# Nordvik's tenant portal: WordPress on Amazon Linux 2023, on each server the
# Auto Scaling group starts behind the load balancer, with the database in RDS
# (two zones), the uploaded files on EFS, a daily backup of the database and the
# files in S3 that the server may write but never delete, and the CloudWatch
# agent sending the server's memory, disk and logs to CloudWatch.
#
# The launch template's cloud-init clones the repository to $MOV_APP_DIR on
# first boot and runs this as root. Nothing is hardcoded here; everything comes
# from /etc/mov/deploy.env, which cloud-init writes from the profile:
#
#   MOV_ENV        the environment that produced this server
#   MOV_APP_DIR    where the repository was cloned
#   DB_HOST        the RDS instance's address, private to the VPC
#   DB_NAME        the database WordPress uses
#   DB_SECRET      the Secrets Manager secret RDS keeps the master user in
#   EFS_ID         the EFS file system WordPress's files live on
#   BACKUP_BUCKET  the S3 bucket the database dumps go to
#   SITE_URL       the load balancer's address, which is WordPress's own
#   ACCESS_LOG     the log group for the web server's access log
#   ERROR_LOG      the log group for the web server's error log
#   BOOT_LOG       the log group for the boot log
#
# The region comes from the instance's metadata. The instance's role may read
# the secret and write the dumps, nothing else.
#
# Every server runs this, often two at the same moment. WordPress is
# downloaded and installed under a lock on EFS by the first; the others wait
# for the lock and find it there. One dump a day is made, by whichever server
# comes first.

set -euo pipefail

readonly ENV_FILE=/etc/mov/deploy.env
readonly DOCROOT=/var/www/html
readonly STAMP=/etc/mov/deployed.json
readonly WP=/usr/local/bin/wp

log() { printf '[wordpress] %s\n' "$*"; }
fail() { printf '[wordpress] error: %s\n' "$*" >&2; exit 1; }

# --- configuration ----------------------------------------------------------

[[ -r $ENV_FILE ]] || fail "$ENV_FILE is missing. cloud-init writes it; this script cannot run standalone."
# shellcheck disable=SC1090
source "$ENV_FILE"

for var in MOV_ENV MOV_REPO MOV_REF MOV_APP_DIR DB_HOST DB_NAME DB_SECRET EFS_ID BACKUP_BUCKET SITE_URL ACCESS_LOG ERROR_LOG BOOT_LOG; do
    [[ -n ${!var:-} ]] || fail "$var is not set in $ENV_FILE"
done

TOKEN=$(curl -sf -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 300')
meta() { curl -sf -H "X-aws-ec2-metadata-token: $TOKEN" "http://169.254.169.254/latest/meta-data/$1"; }
REGION=$(meta placement/region)
ZONE=$(meta placement/availability-zone)
PRIVATE_IP=$(meta local-ipv4)
export AWS_DEFAULT_REGION=$REGION

log "env=$MOV_ENV zone=$ZONE server=$PRIVATE_IP db=$DB_HOST efs=$EFS_ID bucket=$BACKUP_BUCKET site=$SITE_URL"

# --- packages ---------------------------------------------------------------

# The packages AWS's own WordPress tutorial for Amazon Linux 2023 uses, with
# the MariaDB client for the dumps and nfs-utils for EFS. php-zip lets wp-cli
# unpack the Swedish WordPress, which comes as a zip.
log "installing httpd, php, the mariadb client and nfs-utils"
dnf install -y -q httpd php php-fpm php-mysqli php-mysqlnd php-json php-zip mariadb105 nfs-utils

# --- shared storage ---------------------------------------------------------

# EFS over NFS 4.1 with the options AWS gives. noresvport takes the client's
# port from 1024-65535, the range the NACLs let the replies back on. Each
# server reaches the mount target in its own zone.
readonly EFS_DNS="$EFS_ID.efs.$REGION.amazonaws.com"
readonly MOUNT_OPTIONS=nfsvers=4.1,rsize=1048576,wsize=1048576,hard,timeo=600,retrans=2,noresvport,_netdev
install -d -m 0755 "$DOCROOT"
grep -q " $DOCROOT nfs4 " /etc/fstab || echo "$EFS_DNS:/ $DOCROOT nfs4 $MOUNT_OPTIONS 0 0" >> /etc/fstab
for attempt in $(seq 1 30); do
    mountpoint -q "$DOCROOT" && break
    mount "$DOCROOT" && break
    log "EFS does not answer yet ($attempt/30)"
    sleep 10
done
mountpoint -q "$DOCROOT" || fail "could not mount $EFS_DNS on $DOCROOT"
log "EFS $EFS_ID mounted on $DOCROOT"

# --- the database's user ----------------------------------------------------

# RDS keeps the master user and its password in Secrets Manager.
SECRET=""
for attempt in $(seq 1 30); do
    SECRET=$(aws secretsmanager get-secret-value --secret-id "$DB_SECRET" --query SecretString --output text 2>/dev/null) && break
    log "the secret cannot be read yet ($attempt/30)"
    sleep 10
done
[[ -n $SECRET ]] || fail "could not read $DB_SECRET"
DB_USER=$(python3 -c 'import json, sys; print(json.load(sys.stdin)["username"])' <<<"$SECRET")
DB_PASSWORD=$(python3 -c 'import json, sys; print(json.load(sys.stdin)["password"])' <<<"$SECRET")

# --- WordPress --------------------------------------------------------------

if [[ ! -x $WP ]]; then
    log "installing wp-cli"
    curl -sfL -o "$WP" https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar
    chmod 0755 "$WP"
fi
# Unpacking WordPress takes more than PHP's 128 MB default.
wp() { php -d memory_limit=512M "$WP" --path="$DOCROOT" --allow-root "$@"; }

# The servers share EFS and start together: the first takes the lock and
# installs, the others wait for it and find WordPress there.
exec 9>"$DOCROOT/.mov-install.lock"
log "waiting for the install lock on EFS"
flock 9
if [[ ! -f $DOCROOT/wp-includes/version.php ]]; then
    log "downloading WordPress to $DOCROOT"
    wp core download --locale=sv_SE
fi
if [[ ! -f $DOCROOT/wp-config.php ]]; then
    wp config create --dbname="$DB_NAME" --dbuser="$DB_USER" --dbpass="$DB_PASSWORD" --dbhost="$DB_HOST" --skip-check
fi
# RDS for MariaDB refuses a connection without TLS (require_secure_transport).
wp config set MYSQL_CLIENT_FLAGS MYSQLI_CLIENT_SSL --raw --type=constant
if ! wp core is-installed 2>/dev/null; then
    log "installing WordPress against $DB_HOST"
    ADMIN_PASSWORD=$(openssl rand -base64 18)
    wp core install --url="$SITE_URL" --title="Nordvik Fastigheter AB" --admin_user=nordvik \
        --admin_password="$ADMIN_PASSWORD" --admin_email=admin@nordvik.example --skip-email
    install -m 0600 /dev/null /root/wordpress-admin
    printf 'user nordvik\npassword %s\n' "$ADMIN_PASSWORD" > /root/wordpress-admin
fi
# The site's address is the load balancer's, the servers' own addresses never.
wp option update home "$SITE_URL"
wp option update siteurl "$SITE_URL"
chown -R apache:apache "$DOCROOT"
flock -u 9
exec 9>&-

systemctl enable --now php-fpm httpd
systemctl restart php-fpm httpd

# --- CloudWatch -------------------------------------------------------------

# CPU comes from EC2 itself. Memory and disk need the agent: it sends both per
# server and summed up for the whole Auto Scaling group, which the alarms
# watch, since servers come and go and the group stays. It also sends the web
# server's logs and the boot log to the log groups the stack made, one stream
# per server. The role's CloudWatchAgentServerPolicy lets it.
readonly CW_DIR=/opt/aws/amazon-cloudwatch-agent
log "installing the CloudWatch agent"
dnf install -y -q amazon-cloudwatch-agent
install -d -m 0755 "$CW_DIR/etc"
cat > "$CW_DIR/etc/mov.json" <<'AGENT'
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
          { "file_path": "/var/log/httpd/access_log", "log_group_name": "__ACCESS__", "log_stream_name": "{instance_id}" },
          { "file_path": "/var/log/httpd/error_log", "log_group_name": "__ERROR__", "log_stream_name": "{instance_id}" },
          { "file_path": "/var/log/cloud-init-output.log", "log_group_name": "__BOOT__", "log_stream_name": "{instance_id}" }
        ]
      }
    }
  }
}
AGENT
sed -i -e "s#__ACCESS__#$ACCESS_LOG#" -e "s#__ERROR__#$ERROR_LOG#" -e "s#__BOOT__#$BOOT_LOG#" "$CW_DIR/etc/mov.json"
"$CW_DIR/bin/amazon-cloudwatch-agent-ctl" -a fetch-config -m ec2 -s -c "file:$CW_DIR/etc/mov.json"
log "CloudWatch agent running: memory, disk and logs to $ACCESS_LOG, $ERROR_LOG and $BOOT_LOG"

# --- backup to S3 -----------------------------------------------------------

# Once a day and once now: a gzipped dump of the database under db/ and the
# uploaded files synced under files/ in the bucket. Every server has the timer;
# the lock on EFS and the check for a dump from today make one dump a day. The
# sync never deletes: the role may not, and a file deleted in WordPress stays
# in the backup. The bucket keeps every overwritten version, and its lifecycle
# rules remove a dump and an old version after 30 days.
cat > /usr/local/bin/wordpress-backup <<'BACKUP'
#!/usr/bin/env bash
set -euo pipefail
source /etc/mov/deploy.env
exec 9>/var/www/html/.mov-backup.lock
flock -w 900 9
TOKEN=$(curl -sf -X PUT http://169.254.169.254/latest/api/token -H 'X-aws-ec2-metadata-token-ttl-seconds: 60')
export AWS_DEFAULT_REGION=$(curl -sf -H "X-aws-ec2-metadata-token: $TOKEN" http://169.254.169.254/latest/meta-data/placement/region)
NOW=$(date -u +%Y%m%dT%H%M%SZ)
if aws s3 ls "s3://$BACKUP_BUCKET/db/$DB_NAME-${NOW%%T*}" >/dev/null 2>&1; then
    echo "a dump from today is in s3://$BACKUP_BUCKET/db/ already"
else
    SECRET=$(aws secretsmanager get-secret-value --secret-id "$DB_SECRET" --query SecretString --output text)
    DB_USER=$(python3 -c 'import json, sys; print(json.load(sys.stdin)["username"])' <<<"$SECRET")
    export MYSQL_PWD=$(python3 -c 'import json, sys; print(json.load(sys.stdin)["password"])' <<<"$SECRET")
    mysqldump --ssl --single-transaction -h "$DB_HOST" -u "$DB_USER" "$DB_NAME" | gzip \
        | aws s3 cp - "s3://$BACKUP_BUCKET/db/$DB_NAME-$NOW.sql.gz"
fi
if [[ -d /var/www/html/wp-content/uploads ]]; then
    aws s3 sync /var/www/html/wp-content/uploads "s3://$BACKUP_BUCKET/files/uploads/" --only-show-errors
fi
BACKUP
chmod 0755 /usr/local/bin/wordpress-backup

cat > /etc/systemd/system/wordpress-backup.service <<'UNIT'
[Unit]
Description=WordPress database dump to S3
After=network-online.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/wordpress-backup
UNIT

cat > /etc/systemd/system/wordpress-backup.timer <<'UNIT'
[Unit]
Description=WordPress database dump to S3, daily

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
UNIT

systemctl daemon-reload
systemctl enable --now wordpress-backup.timer
/usr/local/bin/wordpress-backup
log "today's backup in s3://$BACKUP_BUCKET/db/ and files/"

# --- record what is actually running ----------------------------------------

install -d -m 0755 "$(dirname "$STAMP")"
cat > "$STAMP" <<JSON
{
  "env": "$MOV_ENV",
  "repo": "$MOV_REPO",
  "ref": "$MOV_REF",
  "commit": "$(git -C "$MOV_APP_DIR" rev-parse HEAD 2>/dev/null || echo unknown)",
  "zone": "$ZONE",
  "deployedAt": "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}
JSON

log "done. $SITE_URL"
