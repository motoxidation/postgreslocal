# postgreslocal

Portable PostgreSQL (14, 18 or 19) for local development on Windows, with no installer and no admin rights.

- **PostgreSQL** runs from a plain folder as your user (no service, no registry)
- **Pick your version**: `pg use 18` switches between PostgreSQL 14.12, 18.4 and 19.0; each keeps its own data
- **Control Panel**, a local web UI: start/stop, users and access, network rules, migrations, backups
- **pgAdmin 4**, portable, the same version for every PostgreSQL (its settings live inside the folder)
- **Migrations**: drop plain `.sql` files in a folder; each runs once, in order, verified locally and packaged for preprod

## Quick start

```bat
git clone <this repo> C:\dev\postgreslocal
cd C:\dev\postgreslocal
pg setup        :: downloads ~350 MB once, checks SHA256, creates the cluster
pg start
pg ui           :: Control Panel at http://127.0.0.1:8432
```

Or download a prebuilt bundle from Releases, unzip it, and run `pg setup` (nothing to download):

| Bundle | Contents | Size |
|---|---|---|
| `postgreslocal-<version>-win-x64-lite.zip` | PostgreSQL, Control Panel | ~60 MB |
| `postgreslocal-<version>-win-x64.zip` | the same plus pgAdmin 4 | ~320 MB |

There is one pair per PostgreSQL version.

Unzip to a short path like `C:\dev\`. Very long paths can hit the Windows 260-character limit.

Connect with `postgresql://postgres:postgres@127.0.0.1:5432/app`.

## Configuration

`.env` is created from `.env.example` on first run:

| Key | Default | |
|---|---|---|
| `PG_VERSION` | `14.12` | must be listed in `config/versions.json`. A major alone (`18`) means the newest 18.x listed. `pg use` sets it for you |
| `PG_PORT` | `5432` | change it to run next to another Postgres |
| `PG_SUPERUSER` / `PG_PASSWORD` | `postgres` / `postgres` | used by `pg init` and the Control Panel login |
| `APP_DB` | `app` | created on start, the target for migrations |
| `PANEL_PORT` | `8432` | |
| `PGADMIN_PORT` | `8433` | where pgAdmin listens, on 127.0.0.1 only |

## Commands

```
pg setup [--lite]          download, verify, extract, init (--lite skips pgAdmin)
pg start | stop | restart | status
pg versions                list versions, which are installed, which have data
pg use <version>           switch version (pg use 18), downloads and inits it if needed
pg psql [db]
pg ui [--no-browser]       Control Panel
pg pgadmin [--no-browser]  start pgAdmin (local server pre-registered) and open it
pg pgadmin stop            stop pgAdmin
pg migrate up              run pending db/migrations/*.sql, each once, in filename order
pg migrate status          applied / pending files
pg migrate new <name>      new empty db/migrations/<timestamp>_<name>.sql
pg migrate verify          apply everything to a fresh db, check schema drift
pg migrate status | up --target preprod
pg release                 verify + package for preprod in dist/
pg dump [--db x] | restore <file> [--db x]
pg reset [--force]         delete and re-create the cluster
pg env                     print PATH/PG* lines for your shell
pg bundle [--lite]         build a portable zip in dist/
```

From PowerShell, use `.\pg`.

## Switching versions

```
pg versions
pg use 18
```

- `pg use` stops the server, saves the choice in `.env`, downloads and unpacks the version if needed, and creates its cluster. If the server was running, the new one starts
- Each major has its own data folder (`data/14`, `data/18`, `data/19`). Switching never touches the other folders, so you can switch back any time
- Data doesn't move by itself. To carry it over: `pg dump` on the old version, `pg use 18`, then `pg restore <file>`. Or just `pg migrate up` on the new one
- Only one version runs at a time, on `PG_PORT`
- The Control Panel's Server page has the same switch as a dropdown
- pgAdmin doesn't change: it's a separate download that works with every version (see below)
- To add a version, add its EDB zip URL and SHA256 to `config/versions.json`

## Control Panel

Sign in with `PG_PASSWORD`. The panel only listens on `127.0.0.1`.

- **Server**: start/stop/restart, switch PostgreSQL version, uptime, server log
- **Access**:
  - create users, reset passwords, set expiry and connection limits, drop users
  - grant a user `readonly`, `readwrite`, `owner` or `admin` on a database. The first three are group roles (`<db>_readonly`, …) with default privileges, so tables created later are covered
  - every change shows its SQL for review before it runs
  - **Network**: allow other machines by IP/CIDR (needs a restart; Windows Firewall rules still need admin)
  - **Export** writes `db/access/roles.sql`, an idempotent file without passwords, for preprod
- **Migrations**: pending/applied list, apply, verify, build a release, check preprod status
- **Tools**: open pgAdmin, back up and restore, reset

## pgAdmin

pgAdmin 9.20 is downloaded on its own (the official Python package from PyPI, pinned by SHA256 in `config/versions.json`), not taken from the PostgreSQL zip. So every PostgreSQL version uses the same pgAdmin, and it can be updated without touching PostgreSQL.

- `pg pgadmin` starts it in the background on `127.0.0.1:8433` and opens it in an Edge app window (or your default browser). `pg pgadmin stop` stops it
- It runs in desktop mode: no login, no master password. The local server is registered with a password file, so it connects straight away
- Backup, restore and psql inside pgAdmin use the tools that match each server's version
- Settings live in `pgadmin-data/<pgAdmin version>/`. Settings from the old pgAdmin 8.6 stay where they were and aren't carried over
- pgAdmin's deepest files need about 185 characters of path, so keep this folder's path under about 75 characters (`C:\dev\postgreslocal` is fine). Setup stops with a clear message if it's too long

## Migrations → preprod

```
db/
  migrations/   your .sql files, used as-is
  access/       roles.sql from the Control Panel
  schema.sql    generated after each migrate; commit it
```

1. Put your `.sql` files in `db/migrations`. Nothing in them needs to change, and no headers are required
2. `pg migrate up` runs each file not yet applied through `psql`, in natural filename order (`2_x` before `10_x`, so name files to sort in the order they should run), and records it in a `sql_migrations` table so it never runs twice. Each file runs in its own transaction, except files using `CONCURRENTLY`, `CREATE DATABASE` or `VACUUM`. If a file fails, the earlier ones stay applied; fix it and run `up` again
3. Add new changes as new files (`pg migrate new add_orders` gives you a timestamped empty file). `pg migrate status` flags any file edited after it was applied, since edits are not re-run
4. `pg migrate verify` applies every file to a scratch database from zero and fails if `db/schema.sql` differs from that fresh build (catches hand edits)
5. `pg release` produces `dist/release-<timestamp>.zip` with the files, schema, roles, `apply.sh` (the same runner for Linux/psql), `SHA256SUMS` and `APPLY.md`
6. Put `DATABASE_URL` in `.env.preprod` to compare with `pg migrate status --target preprod`. Writing to preprod always asks for confirmation and never happens automatically

There is no automatic rollback: restore a backup (`pg dump` / `pg restore`) or add a file that undoes the change.

pgAdmin's **Schema Diff** (Tools menu) can also compare local with preprod.

## Portability

- Everything lives in this folder: binaries in `runtime/`, data in `data/<major>/`, pgAdmin settings in `pgadmin-data/<pgAdmin version>/`
- Stop the server before copying or moving the folder
- Clusters use the `C` locale and UTF-8, so a data folder works on any Windows machine
- Keep it out of OneDrive/Dropbox folders, which can lock database files

## Troubleshooting

| Problem | Fix |
|---|---|
| `Port 5432 is already in use by 'postgres'` | another Postgres is running; set `PG_PORT=5433` |
| Scripts are blocked | `pg.cmd` runs PowerShell with `-ExecutionPolicy Bypass` for that process only; run it through `pg.cmd`, not `pg.ps1` |
| Checksum mismatch | the download was corrupted or intercepted; it is deleted, run `pg setup` again |
| Behind a proxy | download the files listed in `config/versions.json` into `downloads/` by hand, or use a release bundle |
| Server won't start | see `logs/postgres-<major>.log` |
| pgAdmin won't start | see `pgadmin-data/<pgAdmin version>/pgadmin4.log` |

## Licenses

MIT, see [LICENSE](LICENSE). Bundled third-party software (PostgreSQL, pgAdmin, Python, psycopg, Flask) keeps its own license; see [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) and `licenses/`.
