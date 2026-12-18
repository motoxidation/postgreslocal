import json
import re
import subprocess
from pathlib import Path

import psycopg

ROOT = Path(__file__).resolve().parent.parent
NO_WINDOW = 0x08000000


def read_env(path):
    env = {}
    if path.exists():
        for line in path.read_text(encoding="utf-8").splitlines():
            m = re.match(r"^\s*([A-Za-z_]\w*)\s*=\s*(.*?)\s*$", line)
            if m:
                env[m[1]] = m[2].strip('"')
    return env


def pg_versions():
    """Listed postgres versions, newest first."""
    listed = json.loads((ROOT / "config" / "versions.json").read_text(encoding="utf-8"))["postgres"]
    return sorted(listed, key=lambda v: [int(x) for x in v.split(".")], reverse=True)


def resolve_version(want):
    """'18' means the newest 18.x listed, like pg.ps1."""
    listed = pg_versions()
    if want in listed:
        return want
    return next((v for v in listed if v.split(".")[0] == want), want)


def version_rows():
    rows = []
    for v in pg_versions():
        major = v.split(".")[0]
        rows.append({
            "version": v,
            "installed": (ROOT / "runtime" / "postgres" / v / "bin" / "postgres.exe").exists(),
            "cluster": (ROOT / "data" / major / "PG_VERSION").exists(),
            "selected": v == cfg.version,
        })
    return rows


class Config:
    def __init__(self):
        self.load()

    def load(self):
        e = read_env(ROOT / ".env")
        self.version = resolve_version(e.get("PG_VERSION") or "14.12")
        self.major = self.version.split(".")[0]
        self.port = int(e.get("PG_PORT") or 5432)
        self.superuser = e.get("PG_SUPERUSER") or "postgres"
        self.password = e.get("PG_PASSWORD") or "postgres"
        self.app_db = e.get("APP_DB") or "app"
        self.panel_port = int(e.get("PANEL_PORT") or 8432)
        self.bin = ROOT / "runtime" / "postgres" / self.version / "bin"
        self.data = ROOT / "data" / self.major
        self.log = ROOT / "logs" / f"postgres-{self.major}.log"
        self.hba = self.data / "pg_hba.conf"
        self.has_preprod = bool(read_env(ROOT / ".env.preprod").get("DATABASE_URL"))


cfg = Config()


def is_running():
    if not (cfg.data / "PG_VERSION").exists():
        return False
    r = subprocess.run(
        [str(cfg.bin / "pg_ctl.exe"), "status", "-D", str(cfg.data)],
        stdin=subprocess.DEVNULL, capture_output=True, creationflags=NO_WINDOW,
    )
    return r.returncode == 0


def run_pg(*args, timeout=900):
    r = subprocess.run(
        ["powershell.exe", "-NoProfile", "-ExecutionPolicy", "Bypass",
         "-File", str(ROOT / "scripts" / "pg.ps1"), *args],
        stdin=subprocess.DEVNULL, capture_output=True, text=True, encoding="utf-8",
        errors="replace", timeout=timeout, creationflags=NO_WINDOW,
    )
    return r.returncode == 0, (r.stdout + r.stderr).strip()


def connect(db="postgres"):
    return psycopg.connect(
        host="127.0.0.1", port=cfg.port, user=cfg.superuser, password=cfg.password,
        dbname=db, autocommit=True, connect_timeout=3,
    )


def query(sql, params=None, db="postgres"):
    with connect(db) as conn:
        cur = conn.execute(sql, params)
        return cur.fetchall() if cur.description else []


def tail(path, lines=80):
    if not path.exists():
        return ""
    with open(path, "rb") as f:
        f.seek(0, 2)
        f.seek(max(0, f.tell() - 64 * 1024))
        text = f.read().decode("utf-8", "replace")
    return "\n".join(text.splitlines()[-lines:])
