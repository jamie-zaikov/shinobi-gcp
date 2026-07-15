#!/bin/bash
# migration/export-local-config.sh
#
# One-time export of the LIVE Shinobi config + SQLite DB from the currently-local
# deployment, for migration to shinobi-vm on GCP (FR-8.1, FR-8.4).
#
# Why from inside the container: the host bind-mount (~/shinobi/config) is EMPTY
# (D1) — the real super.json/conf.json and the SQLite DB live inside the
# container's writable layer. So we start the container and copy from inside it.
#
# Output: sanitized artifacts under $OUT_DIR, ready for import-to-gcp.sh.
set -euo pipefail

LOCAL_SHINOBI_DIR="${LOCAL_SHINOBI_DIR:-$HOME/shinobi}"
CONTAINER="${SHINOBI_CONTAINER:-shinobi}"
OUT_DIR="${OUT_DIR:-$(pwd)/migration/export}"

# Local admin password to strip so it is never carried into GCP / committed.
# Provide it at runtime — never hardcode a real secret here:
#   export LOCAL_ADMIN_PASSWORD='<the local deployment admin password>'
LOCAL_ADMIN_PASSWORD="${LOCAL_ADMIN_PASSWORD:?set LOCAL_ADMIN_PASSWORD to the local admin password to strip}"

log() { echo "[export] $*"; }

# 1. Start the local container (config lives inside it, not the empty host mount).
log "starting local Shinobi from $LOCAL_SHINOBI_DIR"
(cd "$LOCAL_SHINOBI_DIR" && docker compose up -d shinobi)

# Give Shinobi a moment to initialize its config/DB on first start.
log "waiting for container to settle"
for _ in 1 2 3 4 5 6; do
  if docker exec "$CONTAINER" true 2>/dev/null; then break; fi
  sleep 2
done

mkdir -p "$OUT_DIR"

# 2. Discover the ACTUAL in-container config paths (Risk R3 — not assumed).
log "discovering in-container config paths"
CONF_PATH=$(docker exec "$CONTAINER" sh -c "find / -maxdepth 6 -name conf.json 2>/dev/null | head -1" || true)
SUPER_PATH=$(docker exec "$CONTAINER" sh -c "find / -maxdepth 6 -name super.json 2>/dev/null | head -1" || true)
DB_PATH=$(docker exec "$CONTAINER" sh -c "find / -maxdepth 6 \\( -name '*.sqlite3' -o -name '*.sqlite' \\) 2>/dev/null | head -1" || true)
log "conf.json=$CONF_PATH  super.json=$SUPER_PATH  db=$DB_PATH"

# 3. Copy them OUT of the RUNNING container (never the empty host ./config, per D1).
if [ -n "$CONF_PATH" ]; then docker cp "$CONTAINER:$CONF_PATH" "$OUT_DIR/conf.json"; else log "WARN: conf.json not found"; fi
if [ -n "$SUPER_PATH" ]; then docker cp "$CONTAINER:$SUPER_PATH" "$OUT_DIR/super.json"; else log "WARN: super.json not found"; fi
if [ -n "$DB_PATH" ]; then docker cp "$CONTAINER:$DB_PATH" "$OUT_DIR/$(basename "$DB_PATH")"; else log "WARN: SQLite DB not found"; fi

# 4. Sanitize credentials (FR-8.4): strip the local hardcoded admin password and
#    the changeme CRON/PLUGINS keys from the JSON artifacts so no plaintext
#    credential is ever committed or carried into GCP. The operational admin
#    password is the distinct Secret Manager value, applied post-import (R2).
log "sanitizing exported artifacts"
for f in "$OUT_DIR/conf.json" "$OUT_DIR/super.json"; do
  [ -f "$f" ] || continue
  sed -i.bak \
    -e "s/$LOCAL_ADMIN_PASSWORD//g" \
    -e "s/changeme//g" \
    "$f"
  rm -f "$f.bak"
done

# 5. Verify sanitization actually removed the known secrets (fail closed).
if grep -rq "$LOCAL_ADMIN_PASSWORD" "$OUT_DIR" 2>/dev/null; then
  echo "[export] ERROR: local admin password still present after sanitize" >&2
  exit 1
fi

log "export complete -> $OUT_DIR"
log "next: run migration/import-to-gcp.sh (sets PROJECT_ID) to import into shinobi-vm"
