#!/usr/bin/env bash
set -Eeuo pipefail
cd "$(dirname "$0")"
set -a
source ./.env
set +a
BACKUP_DIR="${BACKUP_DIR:-$HOME/motocenter-backups}"
mkdir -p "$BACKUP_DIR"
chmod 700 "$BACKUP_DIR"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
TMP="$BACKUP_DIR/.motocenter-$STAMP.sql.gz.tmp"
FINAL="$BACKUP_DIR/motocenter-$STAMP.sql.gz"
docker compose exec -T db pg_dump -U "$POSTGRES_USER" -d "$POSTGRES_DB" --no-owner --no-acl | gzip -9 > "$TMP"
gzip -t "$TMP"
mv "$TMP" "$FINAL"
chmod 600 "$FINAL"
find "$BACKUP_DIR" -type f -name 'motocenter-*.sql.gz' -mtime +14 -delete
echo "Backup created: $FINAL"
