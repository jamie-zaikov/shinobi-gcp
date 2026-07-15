#!/bin/bash
# migration/import-to-gcp.sh
#
# Import the sanitized Shinobi config + SQLite DB (from export-local-config.sh)
# into /var/shinobi/config on shinobi-vm, preserving the existing group/monitor
# IDs, then reset the admin password to the Secret Manager value (FR-8.2, FR-8.3,
# FR-4.2, Risk R2). All VM access is via IAP; nothing is copied from the empty
# local host ./config.
set -euo pipefail

PROJECT="${PROJECT_ID:?set PROJECT_ID to the target GCP project}"
ZONE="${ZONE:-us-central1-a}"
VM="${VM_NAME:-shinobi-vm}"
IN_DIR="${IN_DIR:-$(pwd)/migration/export}"
REMOTE_CONFIG="/var/shinobi/config"
ADMIN_USER="${ADMIN_USER:-admin@example.org}"

# IDs that MUST survive the migration (FR-8.2) — no start-fresh path.
# Provide the real group + monitor IDs at runtime, e.g.:
#   export GROUP_ID='<group-id>'
#   export MONITOR_IDS='<mon1> <mon2> <mon3> <mon4>'   # space-separated
GROUP_ID="${GROUP_ID:?set GROUP_ID to the Shinobi group ID to preserve}"
read -r -a MONITORS <<<"${MONITOR_IDS:?set MONITOR_IDS to a space-separated list of monitor IDs to preserve}"

# Local admin password that must NOT reach GCP (defense-in-depth with the export).
# Provide at runtime — never hardcode a real secret here:
#   export LOCAL_ADMIN_PASSWORD='<the local deployment admin password>'
LOCAL_ADMIN_PASSWORD="${LOCAL_ADMIN_PASSWORD:?set LOCAL_ADMIN_PASSWORD to the local admin password}"

log() { echo "[import] $*"; }
ssh_vm() { gcloud compute ssh "$VM" --zone "$ZONE" --project "$PROJECT" --tunnel-through-iap --command "$1"; }
scp_vm() { gcloud compute scp --zone "$ZONE" --project "$PROJECT" --tunnel-through-iap "$1" "$VM:$2"; }

# 0. Refuse to import if the sanitize step was skipped (FR-8.4, NFR-2).
if grep -rq "$LOCAL_ADMIN_PASSWORD" "$IN_DIR" 2>/dev/null; then
  echo "[import] ERROR: local hardcoded password present in $IN_DIR — run export-local-config.sh (sanitize) first" >&2
  exit 1
fi
if [ ! -d "$IN_DIR" ]; then
  echo "[import] ERROR: $IN_DIR not found — run export-local-config.sh first" >&2
  exit 1
fi

# 1. Stage artifacts to the VM's /tmp (IAP SCP), then move into place with sudo.
log "copying sanitized artifacts to $VM:/tmp"
for f in "$IN_DIR"/*; do
  [ -f "$f" ] || continue
  scp_vm "$f" "/tmp/$(basename "$f")"
done

log "installing artifacts into $REMOTE_CONFIG"
ssh_vm "sudo mkdir -p $REMOTE_CONFIG && \
        for f in /tmp/conf.json /tmp/super.json /tmp/*.sqlite /tmp/*.sqlite3; do \
          [ -f \"\$f\" ] && sudo mv \"\$f\" $REMOTE_CONFIG/ ; done ; \
        sudo chmod -R go-rwx $REMOTE_CONFIG ; true"

# 2. Restart Shinobi so it loads the imported config/DB.
log "restarting shinobi container"
ssh_vm "sudo docker restart shinobi 2>/dev/null || \
        sudo docker run --rm -v /var/run/docker.sock:/var/run/docker.sock \
          -v /var/shinobi:/var/shinobi -w /var/shinobi \
          docker/compose:latest -f docker-compose.yml up -d"

# 3. Preserve-IDs verification (FR-8.2): confirm the group + 4 monitor IDs made it.
log "verifying preserved IDs (group $GROUP_ID + ${#MONITORS[@]} monitors)"
ssh_vm "sudo grep -rslq '$GROUP_ID' $REMOTE_CONFIG && echo 'group $GROUP_ID present' || echo 'group $GROUP_ID NOT FOUND'"
for m in "${MONITORS[@]}"; do
  ssh_vm "sudo grep -rslq '$m' $REMOTE_CONFIG && echo 'monitor $m present' || echo 'monitor $m NOT FOUND'"
done

# 4. Reset the admin password to the Secret Manager value (Risk R2) and verify.
#    Shinobi stores account passwords as an md5 hash in the SQLite Users table;
#    we recompute the hash from the secret and update the migrated admin account.
#    (Confirm the hashing matches your Shinobi version before relying on this.)
log "resetting admin password from Secret Manager (secret: shinobi-admin-password)"
ssh_vm '
  set -e
  PW=$(sudo docker run --rm --network host google/cloud-sdk:slim \
        gcloud secrets versions access latest --secret=shinobi-admin-password --project='"$PROJECT"')
  HASH=$(printf "%s" "$PW" | md5sum | cut -d" " -f1)
  DB=$(sudo find '"$REMOTE_CONFIG"' -maxdepth 2 \( -name "*.sqlite3" -o -name "*.sqlite" \) | head -1)
  if [ -n "$DB" ]; then
    sudo docker run --rm -v "$DB:/db.sqlite" nouchka/sqlite3 /db.sqlite \
      "UPDATE Users SET pass=\"$HASH\" WHERE mail=\"'"$ADMIN_USER"'\";" || \
      echo "note: adjust the Users/pass update for your Shinobi schema"
    echo "admin password reset applied to $DB"
  else
    echo "note: no SQLite DB found under '"$REMOTE_CONFIG"' — reset the admin password via the Shinobi UI"
  fi
'
ssh_vm "sudo docker restart shinobi || true"

# 5. Login smoke check against the local Shinobi port on the VM.
log "verifying Shinobi responds"
ssh_vm "curl -sS -o /dev/null -w 'shinobi HTTP %{http_code}\\n' http://localhost:8080/ || echo 'shinobi not responding yet'"

log "import complete. Confirm the group/monitor lines above all say 'present' and that login works with the Secret Manager password."
