#!/bin/bash
log() { echo "[uos-entrypoint][$(date -Iseconds)] $*"; }

ensure_dir() {
  local dir="$1" owner="$2"
  if [ ! -d "$dir" ]; then
    log "Initializing $dir"
    mkdir -p "$dir"
    chown "$owner" "$dir"
    chmod 755 "$dir"
  fi
}

# --- UOS_SYSTEM_IP (required) ---
if [ -z "${UOS_SYSTEM_IP}" ]; then
  log "ERROR: UOS_SYSTEM_IP is required but not set"
  exit 1
fi

# Expected by /usr/sbin/bootup-invoker
mkdir -p /persistent/.config

# --- UUID ---
if [ ! -f /data/uos_uuid ]; then
  if [ -n "${UOS_UUID+1}" ]; then
    echo "$UOS_UUID" > /data/uos_uuid
  else
    UUID=$(cat /proc/sys/kernel/random/uuid)
    UOS_UUID=$(echo $UUID | sed s/./5/15)
    log "Setting UUID to $UOS_UUID"
    echo "$UOS_UUID" > /data/uos_uuid
  fi
fi

# --- Version / platform metadata ---
case "$(dpkg --print-architecture)" in
  amd64) FIRMWARE_PLATFORM=linux-x64 ;;
  arm64) FIRMWARE_PLATFORM=linux-arm64 ;;
  *) log "ERROR: unsupported architecture $(dpkg --print-architecture)"; exit 1 ;;
esac
log "Setting UOS_SERVER_VERSION to $UOS_SERVER_VERSION ($FIRMWARE_PLATFORM)"
echo "UOSSERVER.0000000.v$UOS_SERVER_VERSION.0000000.000000.0000" > /usr/lib/version
echo "$FIRMWARE_PLATFORM" > /usr/lib/platform
echo "${PRODUCT_NAME:-UniFi OS Server}" > /usr/lib/product_name
echo "${APP_MODEL:-UOSSERVER}" > /usr/lib/app_model

# --- v5 -> v6: move UniFi Network data from /var/lib/unifi to /data/unifi/data ---
# Network 11 (UOS 6) keeps its data in /data/unifi/data and replaces MongoDB
# with Postgres; it converts the old database itself on first start.
UNIFI_DATA_DIR="/data/unifi/data"
MIGRATE_V5=0
if [ -d /var/lib/unifi/db ] && [ ! -e "$UNIFI_DATA_DIR" ]; then
  log "Moving UniFi Network data to $UNIFI_DATA_DIR"
  mkdir -p /data/unifi
  rm -rf "$UNIFI_DATA_DIR.migrating"
  # Copy to a temporary dir first so an interrupted copy is retried on next start
  if cp -a /var/lib/unifi/. "$UNIFI_DATA_DIR.migrating/" && sync; then
    mv "$UNIFI_DATA_DIR.migrating" "$UNIFI_DATA_DIR"
    find /var/lib/unifi -mindepth 1 -delete
    log "UniFi Network data moved"
    MIGRATE_V5=1
  else
    # Stop here: starting would create an empty $UNIFI_DATA_DIR and skip the move for good
    log "ERROR: moving UniFi Network data failed (disk full?), not starting"
    rm -rf "$UNIFI_DATA_DIR.migrating"
    exit 1
  fi
fi

# A persisted /persistent from v5 also needs the Debian 11 -> 13 steps
major=$(cut -d. -f3 /persistent/.config/version 2>/dev/null)
major="${major#v}"
if [ ! -f /persistent/.migrated60 ] && [ -n "$major" ] && [ "$major" -lt 6 ]; then
  MIGRATE_V5=1
fi

if [ "$MIGRATE_V5" -eq 1 ]; then
  log "Migrating v5 data to UniFi OS Server 6 (Debian 13)"
  migration_ok=1
  # User/group ids differ between the Debian 11 and Debian 13 images
  [ -d "$UNIFI_DATA_DIR" ] && chown -hR unifi:unifi /data/unifi
  [ -d /data/postgresql ] && find /data/postgresql -mindepth 2 -maxdepth 2 -type d -exec chown -hR postgres:postgres {} +
  # Restore java memory limit; copy as unifi so a planted symlink is not followed as root
  if [ -f "$UNIFI_DATA_DIR/env-overrides" ]; then
    runuser -u unifi -- cp "$UNIFI_DATA_DIR/env-overrides" /var/lib/unifi/env-overrides
  fi
  if [ -d /data/unifi-core/firmware ]; then
    mkdir -p /persistent/unifi-core
    if cp -a /data/unifi-core/firmware/. /persistent/unifi-core/ && sync; then
      rm -rf /data/unifi-core/firmware
    else
      log "ERROR: copying unifi-core firmware failed"
      migration_ok=0
    fi
  fi
  # Record installed apps the image doesn't ship, to reinstall once UniFi OS runs
  if [ -d /persistent/dpkg/bullseye/actions ]; then
    rm -f /persistent/.migrated60-apps
    for action in /persistent/dpkg/bullseye/actions/*; do
      app=$(basename "$action")
      if [ "$(cat "$action" 2>/dev/null)" = "unpack" ] \
        && [ "$(dpkg-query -W -f '${Status}' "$app" 2>/dev/null)" != "install ok installed" ]; then
        echo "$app" >> /persistent/.migrated60-apps
      fi
    done
    rm -rf /persistent/dpkg/bullseye
  fi
  # Only mark done when every step succeeded, so a partial migration is retried
  [ "$migration_ok" -eq 1 ] && touch /persistent/.migrated60 && log "Migration done"
fi

if mountpoint -q /var/lib/unifi && [ -d "$UNIFI_DATA_DIR" ] && [ -z "$(ls -A /var/lib/unifi | grep -v '^env-overrides$')" ]; then
  log "/var/lib/unifi is no longer used, its mount can be removed after a successful upgrade"
fi

# Reinstall apps recorded during the migration; failed ones are retried on next boot
if [ -s /persistent/.migrated60-apps ]; then
  log "Reinstalling apps after start: $(tr '\n' ' ' < /persistent/.migrated60-apps)"
  cat > /etc/systemd/system/uos-reinstall-apps.service <<'EOF'
[Unit]
Description=Reinstall UniFi OS apps after migration to Debian 13
ConditionPathExists=/persistent/.migrated60-apps
After=unifi-core.service uos-agent.service
Wants=network-online.target

[Service]
Type=oneshot
TimeoutStartSec=30min
ExecStart=/bin/bash -c 'rm -f /persistent/.migrated60-apps.failed; while read -r app; do uos runnable install "$$app" || echo "$$app" >> /persistent/.migrated60-apps.failed; done < /persistent/.migrated60-apps; if [ -f /persistent/.migrated60-apps.failed ]; then mv -f /persistent/.migrated60-apps.failed /persistent/.migrated60-apps; exit 1; fi; rm -f /persistent/.migrated60-apps'

[Install]
WantedBy=multi-user.target
EOF
  mkdir -p /etc/systemd/system/multi-user.target.wants
  ln -sf ../uos-reinstall-apps.service /etc/systemd/system/multi-user.target.wants/uos-reinstall-apps.service
fi

# --- Postgres permissions: bind mounts can come up owned by another user ---
for PG_CLUSTER_DIR in /data/postgresql/*/*/; do
  PG_CLUSTER_DIR="${PG_CLUSTER_DIR%/}"
  PG_DATA_DIR="$PG_CLUSTER_DIR/data"
  # Never follow symlinks as root: the cluster dirs belong to postgres
  { [ -L "${PG_CLUSTER_DIR%/*}" ] || [ -L "$PG_CLUSTER_DIR" ] || [ -L "$PG_DATA_DIR" ]; } && continue
  [ -d "$PG_DATA_DIR" ] || continue
  PG_MODE=$(stat -c %a "$PG_DATA_DIR")
  if [[ "$PG_MODE" != "700" && "$PG_MODE" != "750" ]] \
    || [ -n "$(find "$PG_CLUSTER_DIR" -path "$PG_CLUSTER_DIR/.configured" -prune -o ! -user postgres -print -quit)" ]; then
    log "Fixing PostgreSQL permissions for $PG_CLUSTER_DIR"
    chown -h postgres:postgres "$PG_CLUSTER_DIR"
    find "$PG_CLUSTER_DIR" -mindepth 1 -maxdepth 1 ! -name .configured -exec chown -hR postgres:postgres {} +
    chmod 700 "$PG_DATA_DIR"
  fi
done

# --- Service dirs ---
ensure_dir "/var/log/nginx" "nginx:nginx"
ensure_dir "/var/log/rabbitmq" "rabbitmq:rabbitmq"

# --- system_ip for UniFi Network ---
UNIFI_SYSTEM_PROPERTIES="$UNIFI_DATA_DIR/system.properties"
[ -d "$UNIFI_DATA_DIR" ] || install -d -o unifi -g unifi /data/unifi "$UNIFI_DATA_DIR"
# The directory belongs to unifi: write as unifi so a planted symlink is not followed as root
runuser -u unifi -- env F="$UNIFI_SYSTEM_PROPERTIES" IP="$UOS_SYSTEM_IP" sh -c '
  if grep -q "^system_ip=" "$F" 2>/dev/null; then
    grep -v "^system_ip=" "$F" > "$F.tmp"; echo "system_ip=$IP" >> "$F.tmp"; mv -f "$F.tmp" "$F"
  else
    echo "system_ip=$IP" >> "$F"
  fi' || { log "ERROR: cannot write $UNIFI_SYSTEM_PROPERTIES"; exit 1; }

# --- Journal ins Docker-Log weiterleiten ---
exec 3>&1
(
  while journalctl -n 0 2>&1 | grep -q "No journal files were found"; do sleep 1; done
  exec journalctl -f --no-hostname -o short >&3 2>&3
) &

log "Starting systemd init"
exec /sbin/init
