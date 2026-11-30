#!/usr/bin/env bash
# Local end-to-end run against the docker-compose SQL Server (same steps as CI).
set -euo pipefail
cd "$(dirname "$0")/.."
for b in batch_01 batch_02; do python3 ingest/prepare.py "data/sample/raw/$b" "data/load/$b"; done
SA_PASSWORD=${SA_PASSWORD:-Local_Dev_Str0ng!}
docker exec -e SA_PASSWORD="$SA_PASSWORD" commerce-dwh-mssql bash /repo/scripts/ci_run.sh
