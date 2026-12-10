#!/usr/bin/env bash
set -euo pipefail
: "${DATABASE_URL:?set DATABASE_URL}"
cd "$(dirname "$0")/db/migrations"

q() { psql -X -q -v ON_ERROR_STOP=1 -d "$DATABASE_URL" "$@"; }

q -c "create table if not exists sql_migrations (filename text primary key, checksum text not null, applied_at timestamptz not null default now())"
applied=$(q -At -c "select filename from sql_migrations")
count=0

while IFS= read -r f; do
  grep -qxF -- "$f" <<<"$applied" && continue
  sum=$(sha256sum -- "$f" | cut -d' ' -f1)
  single=(--single-transaction)
  grep -qiE 'concurrently|create[[:space:]]+database|vacuum' -- "$f" && single=()
  echo "applying $f"
  q "${single[@]}" -f "$f" -c "insert into sql_migrations (filename, checksum) values ('${f//\'/\'\'}', '$sum')"
  count=$((count + 1))
done < <(ls -1 -- *.sql | sort -V)

echo "applied $count file(s)"
