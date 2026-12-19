# postgreslocal — Plan

A portable, no-admin PostgreSQL dev environment for Windows, made of four parts:

1. **PostgreSQL 14.12, 18.4 or 19.0** (switch with `pg use`), run from a plain folder (no installer, no service)
2. **Control Panel**: a small local web UI to start and stop the server, manage access (users, roles, grants, network rules) and run migrations
3. **pgAdmin 4**, bundled and portable, for browsing data, running queries, ERDs and Schema Diff
4. **A migrations workflow** that checks SQL locally and packages a release for **preprod**

The whole thing ships as a single folder or zip. You can copy it anywhere and run it without admin.

## Status

| Phase | State |
|---|---|
| 1. Spike | Done. Postgres, pgAdmin, embeddable Python and dbmate all run as a standard user from any path |
| 2. Core CLI | Done |
| 3. pgAdmin | Done. Now its own download (PyPI package, run on the bundled Python in a browser/Edge app window), separate from the PostgreSQL zips |
| 4. Migrations | Done. verify catches drift and broken rollbacks |
| 5. Control Panel | Done |
| 6. Bundle and release | Done. CI smoke test on push, bundles attached on `v*` tags |
| 7. Version upgrades | Partly done. `pg use` switches between listed versions, each with its own data dir. Moving data across majors is still dump/restore by hand |

Spike findings:
- The EDB zip doesn't ship the VC++ runtime DLLs. The embeddable Python and pgAdmin each ship their own copies, but Postgres relies on the system copy, which Windows 10/11 normally has. Check this on a clean VM before rollout.
- `pg_ctl start` must not inherit the caller's stdout/stderr, or the caller hangs. The script launches it through ShellExecute.
- pgAdmin's NW.js shell ignores `LOCALAPPDATA` for its profile, so `--user-data-dir` is required.
- Embeddable Python ignores the script's folder on `sys.path`, so the panel adds it itself.
- Windows PowerShell's `ZipFile` writes backslash entry names, so zips are written entry by entry with `/`.

---

## How it works

| Piece | How it runs without admin |
|---|---|
| PostgreSQL | EDB's **binaries zip** (not the installer). `initdb` + `pg_ctl` run it as a normal user process. Verified: the 14.12 zip URL works (HTTP 200, ~334 MB) |
| pgAdmin 4 | The `pgadmin4` wheel from PyPI, unpacked into `runtime/pgadmin/<ver>/web` (tests skipped for path length) with its dependencies in `lib/`, run on the bundled Python in desktop mode. `config/pgadmin_local.py` keeps its data in the bundle and points it at every installed version's tools |
| Control Panel | A Flask app on the **Windows embeddable Python** (a ~15 MB zip that needs no install), with its dependencies shipped alongside. Listens on `127.0.0.1` only |
| Migrations | A small runner on top of `psql` that runs plain `.sql` files as-is, once each, in filename order (see decision D1) |
| Entry point | `pg.cmd` runs `powershell -NoProfile -ExecutionPolicy Bypass -File scripts\pg.ps1`. Bypass at process scope needs no admin |

Nothing writes to Program Files, HKLM or the service manager, and no machine-wide env vars are set. All paths are resolved from the bundle root.

---

## What you get

### `pg.cmd` (CLI)
```
pg.cmd setup            download/verify/extract everything, init the cluster
pg.cmd start | stop | restart | status
pg.cmd ui               start the Control Panel and open it in your browser
pg.cmd pgadmin          launch portable pgAdmin (local server pre-registered)
pg.cmd psql [db]        psql into the local instance
pg.cmd migrate new <name> | up | down | status | verify
pg.cmd release          build a preprod release package (see below)
pg.cmd dump | restore   pg_dump -Fc / pg_restore
pg.cmd reset            wipe and re-init the local cluster (asks for confirmation)
pg.cmd bundle [--full]  build the portable zip
```

### Control Panel (http://127.0.0.1:8432)
Log in with the local superuser password. The pages are:

**Server**
- Running/stopped, plus a start/stop/restart button
- Version, port, data dir size, uptime
- Tail of the server log
- Buttons that open pgAdmin and psql

**Access** (the main reason the panel exists)
- **Users and roles**: list them, create one, reset a password, set an expiry (`VALID UNTIL`), set a connection limit, disable, drop
- **Role templates** for one-click access per database:
  - `readonly`: CONNECT, USAGE, SELECT, plus default privileges so future tables are included
  - `readwrite`: readonly plus INSERT, UPDATE, DELETE and sequences
  - `owner`: owns the schema, can run migrations
  - `admin`: CREATEDB, CREATEROLE, but not superuser
- **Databases**: create or drop, and set the owner
- **Network access** (`pg_hba.conf`): default is "this machine only". A toggle allows specific LAN IPs or a CIDR range, which also switches `listen_addresses`. Changes apply with a reload or restart
- **Connection strings**: copy buttons for each user and database (URI, JDBC, .NET, psql)
- **Every change shows its SQL before it's applied.** "Export access as SQL" writes `db/access/roles.sql`, an idempotent file without passwords that you can review and run against preprod

**Migrations**
- Lists applied and pending migrations
- Buttons: apply pending, roll back the last one, run **verify**, build a **release**
- Shows a drift warning when the local schema doesn't match the migrations (for example, someone edited a table by hand in pgAdmin)

**Tools**
- Backup/restore with `pg_dump` / `pg_restore`
- Reset the cluster
- Open the data folder and the logs

Security: the panel binds to `127.0.0.1` only. It requires the superuser password, uses a session cookie and CSRF tokens on every write, and never stores passwords on disk. The superuser password stays in `.env`, which is gitignored.

### pgAdmin 4 (portable)
- Data (saved servers, query history, preferences) goes to `pgadmin-data/` inside the bundle
- The local server is pre-registered through `servers.json`, so it's one click to connect
- Useful for deployment prep:
  - **Query Tool**: try out SQL before turning it into a migration
  - **ERD tool**: check the schema design
  - **Schema Diff**: compare local with preprod and generate a diff script, as a second check on a release

---

## Migrations → preprod workflow

```
db/
├─ migrations/   20261210120000_create_orders.sql   (up + down in one file)
├─ access/       roles.sql      exported from the Control Panel, idempotent
├─ seeds/        local-only dev data (never shipped)
└─ schema.sql    generated snapshot, committed, reviewed in PRs
```

1. **Write**: `pg.cmd migrate new create_orders`, then fill in the up and down SQL. Draft it in the pgAdmin Query Tool if that's easier.
2. **Apply locally**: `pg.cmd migrate up`. Check it in pgAdmin and your app.
3. **Verify** (`pg.cmd migrate verify`, also a button in the panel):
   - Creates a throwaway `_verify` database and applies **all** migrations from zero, which catches migrations that only work on your hand-modified DB.
   - Runs down then up on the latest migration to check that rollback works.
   - Dumps the schema and compares it with the committed `schema.sql`. A mismatch means drift, so it fails.
   - Drops `_verify`.
4. **Release**: `pg.cmd release` writes `dist/release-<timestamp>/`, which contains:
   - the migration files not yet in preprod (or all of them, with a status check)
   - `roles.sql`, `schema.sql` and `SHA256SUMS`
   - `APPLY.md` and `apply.sh`: `DATABASE_URL=... ./apply.sh`
5. **Pre-flight against preprod** (optional, read-only): `pg.cmd migrate status --target preprod` shows what's pending there. Connection details come from `.env.preprod`, which is gitignored. Optionally, run pgAdmin Schema Diff local ↔ preprod.
6. **Apply to preprod** with the release package. The tool **never** writes to preprod unless you run `up` against it yourself; nothing does it automatically.

**Version parity:** test locally on the **same major version preprod runs**. If preprod is on 16, the local dev DB should be on 16 too (see Phase 7).

---

## Repo layout

```
postgreslocal/
├─ pg.cmd
├─ scripts/pg.ps1             # CLI logic, PowerShell 5.1 compatible
├─ panel/                     # Control Panel (Flask)
│  ├─ app.py  access.py  server.py  migrations.py
│  ├─ templates/  static/
│  └─ requirements.txt
├─ config/
│  ├─ versions.json           # postgres / pgadmin / python / dbmate: url + sha256
│  ├─ postgresql.local.conf   # included from postgresql.conf
│  ├─ pg_hba.template.conf
│  └─ pgadmin/  config_local.py  servers.json
├─ db/  migrations/  access/  seeds/  schema.sql
├─ tools/bundle.ps1
├─ .env.example  .env.preprod.example
├─ README.md  PLAN.md  .gitignore
│
│  (runtime, gitignored)
├─ runtime/postgres/14.12/  runtime/pgadmin/<ver>/  runtime/python/<ver>/  runtime/dbmate/<ver>/
├─ data/14/                   # one data dir per PG major
├─ pgadmin-data/  logs/  downloads/  backups/  dist/
```

Binaries aren't committed because GitHub rejects files over 100 MB. `setup` downloads them and checks the SHA256 against `versions.json`. A **prebuilt bundle** goes on **GitHub Releases** (2 GB per-file limit) for offline or locked-down machines:
- **lite**: Postgres + Panel, ~60 MB measured
- **full**: lite + pgAdmin, 319 MB measured

---

## Key decisions

| # | Topic | Decision | Why |
|---|---|---|---|
| D1 | Migration tool | **Plain SQL via psql**, tracked in `sql_migrations` (replaced dbmate) | Existing schema files have to run unchanged: no renaming, no `migrate:up` headers. psql also allows `\i`/`\copy`. No automatic rollback; use backups or a new file |
| D2 | Panel stack | Flask + psycopg on embeddable Python | Portable, no install, easy to maintain. Fallback: reuse pgAdmin's bundled Python to save ~30 MB, at the cost of coupling to pgAdmin's library versions |
| D3 | pgAdmin version | The PyPI wheel, pinned in `versions.json`, independent of the PostgreSQL version | EDB dropped pgAdmin from the 19 zips, and innoextract can't unpack current pgAdmin installers. Trade-off: it runs in a browser window instead of the old desktop shell |
| D4 | Locale | `--locale=C`, `UTF8` | Windows locale names differ between machines, and the data dir has to work on all of them |
| D5 | Auth | `scram-sha-256`, localhost only by default | Safe default. LAN access only when turned on in the Panel |
| D6 | Service | None. Manual start, optional per-user logon task | A Windows service needs admin |
| D7 | Access as code | The Panel exports `roles.sql` (no passwords) | Preprod access can be reproduced and reviewed |

---

## Phases

### Phase 1: Spike (prove that none of it needs admin)
1. PG 14.12 zip: extract, then as a **standard user** run `initdb`, `start`, `psql`, `stop`. Record the SHA256. Check whether a clean machine needs the VC++ runtime DLLs (if so, ship them in `bin/`).
2. pgAdmin from the zip: launch it with `config_local.py` setting `DATA_DIR` to the bundle. Confirm `servers.json` preloading works and see what still ends up in `%APPDATA%` (Electron window state is expected and harmless).
3. Embeddable Python: install Flask and psycopg into a vendored folder, then run a hello-world on 127.0.0.1.
4. dbmate: apply a sample migration and run `dbmate dump`. dbmate shells out to `pg_dump`, so put our `bin` on `PATH` for the process.
5. Copy the folder to another path or drive letter and check that everything still runs.
6. Measure the stripped sizes for the lite and full bundles.

**Exit criteria:** every piece runs from an arbitrary folder with no UAC prompt.

### Phase 2: Core CLI
`pg.ps1`: setup, init, start, stop, status, psql, reset, dump, restore. Idempotent, with clear errors for a port in use (name the process), a stale `postmaster.pid`, a checksum mismatch, or the wrong major version in the data dir.

### Phase 3: pgAdmin integration
`pg.cmd pgadmin`, the portable `config_local.py`, the generated `servers.json` (uses the current port), and docs for Schema Diff against preprod.

### Phase 4: Migrations workflow
`migrate new | up | down | status | verify`, `release`, `.env.preprod` support, and `schema.sql` drift detection.

### Phase 5: Control Panel
Build in this order: auth and Server page → **Access** (roles, templates, grants, default privileges, pg_hba, SQL preview, export) → Migrations page → Tools. Test it against a real cluster, including the "future tables" grant case, which is where hand-written grants usually go wrong.

### Phase 6: Bundle and release
`tools/bundle.ps1` builds the lite and full zips. A GitHub Actions workflow on `windows-latest` builds them and attaches them to a Release. A smoke test runs setup, start, migrate verify and stop inside CI.

### Phase 7: Version upgrades
Done so far:
- `pg use <version>` / `pg versions`, plus a dropdown on the Panel's Server page. 18.4 and 19.0 are listed next to 14.12
- 19.0's EDB zip has no pgAdmin, so pgAdmin is now its own download: the PyPI wheel, the same for every PostgreSQL version. The official pgAdmin installer was ruled out because it's Inno Setup 6.6, which innoextract (6.0.5 max) can't unpack, and running it installs software. pgAdmin settings are kept per pgAdmin version because pgAdmin upgrades its settings db in place
- Two of pgAdmin's dependencies only ship as source. The embeddable Python can't build them in pip's isolated env (it ignores PYTHONPATH), so setup puts setuptools next to the panel packages and builds with `--no-build-isolation`
- pg_dump 17.6+/18+ writes a random `\restrict` key into every dump. `schema.sql` drops it, and the "Dumped from/by version" lines, so verify only flags real schema changes, even across versions
- 18+ `initdb` turns data checksums on by default. Fine for new clusters, but `pg_upgrade` from 14 would need `--no-data-checksums` on the new cluster

Still open:
- **Minor** (14.12 → 14.x): add the new version to `versions.json`, stop, run `setup` (downloads only the binaries), start. Same `data/14/`.
- **Major** (14 → 16/17/18): `pg.cmd upgrade --to <ver>` runs `initdb` for a new `data/<major>/` with the same settings, then `pg_upgrade --copy` (keeps the old cluster for rollback), then `vacuumdb --analyze-in-stages`. `pg_dumpall` is the fallback.
- **Match whatever preprod runs.** Each Release can be built per PG major.
- ⚠️ **PostgreSQL 14 went end-of-life on 2026-11-12** and gets no more security fixes. That's acceptable on localhost, but it's another reason to match preprod's major version soon.
- ⚠️ 14.12 isn't the last 14.x release. Use the latest 14.x unless 14.12 is required exactly.
- ⚠️ Confirm that EDB still publishes binary zips for the target major. If not, use the installer's `--extract-only` mode (no admin).

---

## Risks and mitigations

| Risk | Mitigation |
|---|---|
| Corporate proxy blocks downloads | Prebuilt bundle on GitHub Releases. `downloads/` accepts manually placed files |
| AV quarantines or slows binaries in a user folder | The EDB binaries are signed. Document an exclusion request. Avoid Temp folders |
| PowerShell blocked by GPO | Process-scoped Bypass in `pg.cmd`. Most of the logic is in the Panel (Python), which doesn't depend on PowerShell |
| Panel reachable by others | Binds to 127.0.0.1 only, login required, CSRF tokens |
| Local DB edited by hand drifts from migrations | `migrate verify` builds from zero and compares the schema |
| Local and preprod PG versions differ | Version parity check in `migrate status --target preprod` (warns when majors differ) |
| Copying the folder while the server runs | `bundle` and `reset` refuse to run while it's up. README: stop before copying |
| Synced folders (OneDrive) locking files | Setup warns if the path is inside a synced folder |
