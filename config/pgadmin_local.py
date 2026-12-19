# Copied to runtime/pgadmin/<ver>/web/config_local.py by pg setup.
# pg.ps1 sets the PGL_* variables when it starts pgAdmin.
# Helpers start with _ so pgAdmin doesn't read them as settings.
import glob as _glob
import os as _os

# desktop mode: one built-in user, no login page
SERVER_MODE = False

# keep settings inside the folder instead of %APPDATA%
DATA_DIR = _os.environ.get("PGL_PGADMIN_DATA") or _os.path.join(_os.path.dirname(__file__), "..", "data")

# backup/restore/psql need the tools that match the server's major version,
# so point pgAdmin at every installed version (newest patch wins), plus the selected one as the default
_runtime = _os.path.abspath(_os.path.join(_os.path.dirname(__file__), "..", "..", ".."))
DEFAULT_BINARY_PATHS = {"pg": _os.environ.get("PGL_PG_BIN", "")}
for _d in sorted(_glob.glob(_os.path.join(_runtime, "postgres", "*")),
                 key=lambda p: [int(x) for x in _os.path.basename(p).split(".") if x.isdigit()]):
    if _os.path.exists(_os.path.join(_d, "bin", "pg_dump.exe")):
        DEFAULT_BINARY_PATHS["pg-" + _os.path.basename(_d).split(".")[0]] = _os.path.join(_d, "bin")

# passwords come from the pgpass file, so no master password and nothing in Windows Credential Manager
MASTER_PASSWORD_REQUIRED = False
USE_OS_SECRET_STORAGE = False

# the version is pinned in config/versions.json
UPGRADE_CHECK_ENABLED = False
