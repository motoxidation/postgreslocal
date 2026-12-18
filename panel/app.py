import hmac
import re
import secrets
import sys
import threading
import time
import webbrowser
from functools import wraps
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

from flask import Flask, abort, redirect, render_template, request, session, url_for  # noqa: E402

import access  # noqa: E402
from core import ROOT, cfg, is_running, pg_versions, query, run_pg, tail, version_rows  # noqa: E402

app = Flask(__name__)
app.secret_key = secrets.token_bytes(32)
app.config.update(SESSION_COOKIE_HTTPONLY=True, SESSION_COOKIE_SAMESITE="Strict")

RESULTS = {}
PENDING = {}
ALLOWED_HOSTS = {f"127.0.0.1:{cfg.panel_port}", f"localhost:{cfg.panel_port}"}


@app.before_request
def guard():
    if request.host not in ALLOWED_HOSTS:
        abort(400)
    if request.method == "POST":
        token, expected = request.form.get("csrf", ""), session.get("csrf", "")
        if not expected or not hmac.compare_digest(token, expected):
            abort(403)


@app.context_processor
def globals_():
    if "csrf" not in session:
        session["csrf"] = secrets.token_urlsafe(32)
    return {"csrf": session["csrf"], "cfg": cfg, "running": is_running(), "result": pop_result()}


def login_required(fn):
    @wraps(fn)
    def wrapper(*a, **kw):
        if not session.get("auth"):
            return redirect(url_for("login"))
        return fn(*a, **kw)
    return wrapper


def sid():
    if "sid" not in session:
        session["sid"] = secrets.token_hex(16)
    return session["sid"]


def set_result(ok, title, text=""):
    RESULTS[sid()] = {"ok": ok, "title": title, "text": text}


def pop_result():
    return RESULTS.pop(session.get("sid"), None)


def back(endpoint):
    return redirect(url_for(endpoint))


@app.route("/login", methods=["GET", "POST"])
def login():
    error = None
    if request.method == "POST":
        if hmac.compare_digest(request.form.get("password", ""), cfg.password):
            session.clear()
            session["auth"] = True
            session["csrf"] = secrets.token_urlsafe(32)
            return back("server")
        error = "Wrong password"
        time.sleep(1)
    return render_template("login.html", error=error)


@app.post("/logout")
def logout():
    session.clear()
    return back("login")


@app.get("/")
@login_required
def server():
    info = None
    if is_running():
        try:
            row = query("select version(), pg_postmaster_start_time(), now() - pg_postmaster_start_time()")[0]
            info = {"version": row[0], "started": row[1], "uptime": str(row[2]).split(".")[0]}
        except Exception as e:
            info = {"error": str(e)}
    return render_template("server.html", info=info, log=tail(cfg.log), versions=version_rows())


@app.post("/server/use")
@login_required
def server_use():
    version = request.form.get("version", "")
    if version not in pg_versions():
        abort(400)
    ok, out = run_pg("use", version)
    cfg.load()
    set_result(ok, f"switch to {version}: {'ok' if ok else 'failed'}", out)
    return back("server")


@app.post("/server/<action>")
@login_required
def server_action(action):
    if action not in ("start", "stop", "restart"):
        abort(404)
    ok, out = run_pg(action)
    set_result(ok, f"{action}: {'ok' if ok else 'failed'}", out)
    return back("server")


@app.get("/access")
@login_required
def access_page():
    if not is_running():
        return render_template("access.html", down=True)
    pending = PENDING.get(sid())
    return render_template(
        "access.html", down=False,
        users=access.list_users(), dbs=access.list_databases(),
        groups=access.existing_groups(), networks=access.hba_entries(),
        restart=access.restart_pending(), templates=access.TEMPLATES, pending=pending)


@app.post("/access/preview")
@login_required
def access_preview():
    form = request.form.to_dict()
    op = form.pop("op")
    try:
        steps = access.render(access.build(op, form, mask=True))
    except access.AccessError as e:
        set_result(False, str(e))
        return back("access_page")
    PENDING[sid()] = {"op": op, "params": form, "sql": steps}
    return back("access_page")


@app.post("/access/apply")
@login_required
def access_apply():
    pending = PENDING.pop(sid(), None)
    if not pending:
        set_result(False, "Nothing to apply")
        return back("access_page")
    try:
        n = access.execute(access.build(pending["op"], pending["params"]))
        set_result(True, f"Applied {n} statement(s)", "\n".join(s for _, s in pending["sql"]))
    except Exception as e:
        set_result(False, "Failed", str(e))
    return back("access_page")


@app.post("/access/cancel")
@login_required
def access_cancel():
    PENDING.pop(sid(), None)
    return back("access_page")


@app.post("/access/export")
@login_required
def access_export():
    path = ROOT / "db" / "access" / "roles.sql"
    path.parent.mkdir(parents=True, exist_ok=True)
    text = access.export_sql()
    path.write_text(text, encoding="utf-8")
    set_result(True, "Wrote db/access/roles.sql", text)
    return back("access_page")


@app.post("/access/network")
@login_required
def access_network():
    try:
        if request.form.get("remove"):
            access.remove_network(request.form["remove"])
            set_result(True, f"Removed {request.form['remove']}")
        else:
            net = access.add_network(request.form.get("cidr", ""))
            set_result(True, f"Allowed {net}",
                       "Restart the server to start listening on the network. "
                       "Windows Firewall may still block inbound connections; adding a rule needs admin.")
    except access.AccessError as e:
        set_result(False, str(e))
    return back("access_page")


def natural(name):
    return re.sub(r"\d+", lambda m: m.group().zfill(20), name)


def migration_files():
    d = ROOT / "db" / "migrations"
    files = sorted((p.name for p in d.glob("*.sql")), key=natural) if d.exists() else []
    applied = set()
    if is_running():
        try:
            applied = {r[0] for r in query("select filename from sql_migrations", db=cfg.app_db)}
        except Exception:
            pass
    return [(f, f in applied) for f in files]


@app.get("/migrations")
@login_required
def migrations():
    releases = sorted((p.name for p in (ROOT / "dist").glob("release-*.zip")), reverse=True) \
        if (ROOT / "dist").exists() else []
    return render_template("migrations.html", files=migration_files(), releases=releases[:10])


@app.post("/migrations/<action>")
@login_required
def migrations_action(action):
    if action == "new":
        name = request.form.get("name", "").strip()
        if not access.NAME_RE.match(name):
            set_result(False, "Use lowercase letters, digits and _ for the name")
            return back("migrations")
        ok, out = run_pg("migrate", "new", name)
    elif action in ("up", "status", "verify"):
        ok, out = run_pg("migrate", action)
        if ok and action == "up" and access.existing_groups():
            access.execute(access.build("resync", {}))
            out += "\nRe-synced template grants."
    elif action == "preprod-status":
        ok, out = run_pg("migrate", "status", "--target", "preprod")
    elif action == "release":
        ok, out = run_pg("release")
    else:
        abort(404)
    set_result(ok, f"migrate {action}: {'ok' if ok else 'failed'}", out)
    return back("migrations")


@app.get("/tools")
@login_required
def tools():
    backups = sorted((p.name for p in (ROOT / "backups").glob("*.dump")), reverse=True) \
        if (ROOT / "backups").exists() else []
    dbs = access.databases() if is_running() else []
    return render_template("tools.html", backups=backups, dbs=dbs)


@app.post("/tools/<action>")
@login_required
def tools_action(action):
    f = request.form
    if action == "dump":
        ok, out = run_pg("dump", "--db", f.get("db") or cfg.app_db)
    elif action == "restore":
        ok, out = run_pg("restore", f.get("file", ""), "--db", f.get("db") or cfg.app_db)
    elif action == "reset":
        if f.get("confirm") != "reset":
            set_result(False, "Type 'reset' to confirm")
            return back("tools")
        ok, out = run_pg("reset", "--force")
    elif action == "pgadmin":
        ok, out = run_pg("pgadmin")
    else:
        abort(404)
    set_result(ok, f"{action}: {'ok' if ok else 'failed'}", out)
    return back("tools")


if __name__ == "__main__":
    url = f"http://127.0.0.1:{cfg.panel_port}"
    if "--open" in sys.argv:
        threading.Timer(1.0, webbrowser.open, (url,)).start()
    app.run(host="127.0.0.1", port=cfg.panel_port, debug=False, threaded=True)
