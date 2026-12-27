#!/usr/bin/env bash
set -Eeuo pipefail
if [[ $# -ne 1 || ! -f "$1" ]]; then
  echo "Usage: $0 /absolute/path/to/motocenter-YYYYMMDDTHHMMSSZ.sql.gz" >&2
  exit 2
fi
cd "$(dirname "$0")"
set -a
source ./.env
set +a
echo "WARNING: this irreversibly replaces all current MotoCenter database contents."
read -r -p "Type RESTORE to continue: " CONFIRM
[[ "$CONFIRM" == "RESTORE" ]] || { echo "Cancelled."; exit 1; }
gzip -t "$1"
docker compose stop api
docker compose exec -T db psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d "$POSTGRES_DB" -c "DROP SCHEMA public CASCADE; CREATE SCHEMA public; GRANT ALL ON SCHEMA public TO $POSTGRES_USER; GRANT ALL ON SCHEMA public TO public;"
gzip -dc "$1" | docker compose exec -T db psql -v ON_ERROR_STOP=1 --single-transaction -U "$POSTGRES_USER" -d "$POSTGRES_DB"
docker compose start api
echo "Restore command completed. Verify /health and application data."
