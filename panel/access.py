import ipaddress
import re
from datetime import datetime

from psycopg import sql

from core import cfg, connect, query

NAME_RE = re.compile(r"^[a-z_][a-z0-9_]{0,62}$")
TEMPLATES = ("readonly", "readwrite", "owner")
TABLE_PRIVS = {"readonly": "SELECT", "readwrite": "SELECT, INSERT, UPDATE, DELETE", "owner": "ALL"}
SEQ_PRIVS = {"readonly": "SELECT", "readwrite": "USAGE, SELECT, UPDATE", "owner": "ALL"}
HBA_BEGIN, HBA_END = "# BEGIN network", "# END network"
MASK = "********"


class AccessError(Exception):
    pass


def check_name(name, what="name"):
    if not NAME_RE.match(name or ""):
        raise AccessError(f"Invalid {what} '{name}': use lowercase letters, digits and _")
    if name.startswith("pg_") or name == cfg.superuser:
        raise AccessError(f"'{name}' is reserved")
    return name


def group_name(db, tpl):
    return f"{db}_{tpl}"


def lit(v):
    return sql.Literal(v)


def ident(v):
    return sql.Identifier(v)


def user_schemas(db):
    rows = query(
        "select nspname from pg_namespace where nspname !~ '^pg_' "
        "and nspname <> 'information_schema' order by 1", db=db)
    return [r[0] for r in rows]


def databases():
    return [r[0] for r in query(
        "select datname from pg_database where datallowconn and not datistemplate order by 1")]


def create_role_sql(name, login):
    kind = "LOGIN" if login else "NOLOGIN"
    return sql.SQL(
        "DO $$BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = {}) "
        "THEN CREATE ROLE {} " + kind + "; END IF; END$$").format(lit(name), ident(name))


def group_steps(db, tpl):
    g = ident(group_name(db, tpl))
    steps = [("postgres", create_role_sql(group_name(db, tpl), False)),
             ("postgres", sql.SQL("GRANT CONNECT ON DATABASE {} TO {}").format(ident(db), g))]
    if tpl == "owner":
        steps.append(("postgres", sql.SQL("GRANT CREATE, TEMPORARY ON DATABASE {} TO {}").format(ident(db), g)))
    tp, sp = sql.SQL(TABLE_PRIVS[tpl]), sql.SQL(SEQ_PRIVS[tpl])
    for s in user_schemas(db):
        schema_priv = sql.SQL("USAGE, CREATE" if tpl == "owner" else "USAGE")
        for stmt in (
            sql.SQL("GRANT {} ON SCHEMA {} TO {}").format(schema_priv, ident(s), g),
            sql.SQL("GRANT {} ON ALL TABLES IN SCHEMA {} TO {}").format(tp, ident(s), g),
            sql.SQL("GRANT {} ON ALL SEQUENCES IN SCHEMA {} TO {}").format(sp, ident(s), g),
            sql.SQL("ALTER DEFAULT PRIVILEGES IN SCHEMA {} GRANT {} ON TABLES TO {}").format(ident(s), tp, g),
            sql.SQL("ALTER DEFAULT PRIVILEGES IN SCHEMA {} GRANT {} ON SEQUENCES TO {}").format(ident(s), sp, g),
        ):
            steps.append((db, stmt))
    return steps


def options_sql(name, valid_until, connlimit):
    parts = [sql.SQL("ALTER ROLE {}").format(ident(name))]
    parts.append(sql.SQL("VALID UNTIL {}").format(lit(valid_until or "infinity")))
    parts.append(sql.SQL("CONNECTION LIMIT {}").format(lit(int(connlimit) if str(connlimit).strip() else -1)))
    return sql.SQL(" ").join(parts)


def grant_steps(name, tpl, db):
    if tpl == "admin":
        return [("postgres", sql.SQL("ALTER ROLE {} CREATEDB CREATEROLE").format(ident(name)))]
    if tpl not in TEMPLATES:
        raise AccessError(f"Unknown template '{tpl}'")
    if db not in databases():
        raise AccessError(f"Database '{db}' does not exist")
    return group_steps(db, tpl) + [
        ("postgres", sql.SQL("GRANT {} TO {}").format(ident(group_name(db, tpl)), ident(name)))]


def build(op, p, mask=False):
    """Return [(db, Composable)] for an access operation."""
    pw = lambda: lit(MASK if mask else p["password"])
    if op == "create_user":
        name = check_name(p["name"], "user name")
        if not p.get("password"):
            raise AccessError("Password is required")
        steps = [("postgres", sql.SQL("CREATE ROLE {} LOGIN PASSWORD {}").format(ident(name), pw()))]
        if p.get("valid_until") or p.get("connlimit"):
            steps.append(("postgres", options_sql(name, p.get("valid_until"), p.get("connlimit"))))
        if p.get("template"):
            steps += grant_steps(name, p["template"], p.get("database") or cfg.app_db)
        return steps
    if op == "grant":
        return grant_steps(check_name(p["name"]), p["template"], p.get("database"))
    if op == "revoke":
        name, db = check_name(p["name"]), p["database"]
        groups = [r[0] for r in query(
            "select g.rolname from pg_auth_members m join pg_roles g on g.oid = m.roleid "
            "join pg_roles u on u.oid = m.member where u.rolname = %s and g.rolname = any(%s)",
            (name, [group_name(db, t) for t in TEMPLATES]))]
        if not groups:
            raise AccessError(f"'{name}' has no template access on '{db}'")
        return [("postgres", sql.SQL("REVOKE {} FROM {}").format(
            sql.SQL(", ").join(map(ident, groups)), ident(name)))]
    if op == "set_password":
        if not p.get("password"):
            raise AccessError("Password is required")
        return [("postgres", sql.SQL("ALTER ROLE {} PASSWORD {}").format(ident(check_name(p["name"])), pw()))]
    if op == "set_options":
        name = check_name(p["name"])
        login = sql.SQL("LOGIN" if p.get("login") == "on" else "NOLOGIN")
        return [("postgres", options_sql(name, p.get("valid_until"), p.get("connlimit"))),
                ("postgres", sql.SQL("ALTER ROLE {} {}").format(ident(name), login))]
    if op == "drop_user":
        name = check_name(p["name"])
        steps = []
        for db in databases():
            steps.append((db, sql.SQL("REASSIGN OWNED BY {} TO {}").format(ident(name), ident(cfg.superuser))))
            steps.append((db, sql.SQL("DROP OWNED BY {}").format(ident(name))))
        return steps + [("postgres", sql.SQL("DROP ROLE {}").format(ident(name)))]
    if op == "create_db":
        name = check_name(p["name"], "database name")
        owner = p.get("owner") or cfg.superuser
        return [("postgres", sql.SQL("CREATE DATABASE {} OWNER {}").format(ident(name), ident(owner)))]
    if op == "drop_db":
        name = check_name(p["name"], "database name")
        if p.get("confirm") != name:
            raise AccessError("Type the database name to confirm")
        return [("postgres", sql.SQL("DROP DATABASE {} WITH (FORCE)").format(ident(name)))]
    if op == "resync":
        steps = []
        for db, tpl in existing_groups():
            steps += group_steps(db, tpl)
        if not steps:
            raise AccessError("No template groups yet")
        return steps
    raise AccessError(f"Unknown operation '{op}'")


def render(steps):
    with connect() as conn:
        return [(db, s.as_string(conn)) for db, s in steps]


def execute(steps):
    done = []
    conns = {}
    try:
        for db, stmt in steps:
            if db not in conns:
                conns[db] = connect(db)
            conns[db].execute(stmt)
            done.append(db)
    finally:
        for c in conns.values():
            c.close()
    return len(done)


def existing_groups():
    names = {r[0] for r in query("select rolname from pg_roles where not rolcanlogin")}
    return [(db, t) for db in databases() for t in TEMPLATES if group_name(db, t) in names]


def list_users():
    return query("""
        select r.rolname, r.rolcanlogin, r.rolsuper, r.rolcreatedb, r.rolcreaterole,
               r.rolvaliduntil, r.rolconnlimit,
               coalesce(array_agg(distinct g.rolname order by g.rolname) filter (where g.rolname is not null), '{}')
        from pg_roles r
        left join pg_auth_members m on m.member = r.oid
        left join pg_roles g on g.oid = m.roleid
        where r.rolname !~ '^pg_' and (r.rolcanlogin or r.rolsuper)
        group by 1, 2, 3, 4, 5, 6, 7 order by r.rolsuper desc, r.rolname""")


def list_databases():
    return query("""
        select d.datname, pg_get_userbyid(d.datdba), pg_size_pretty(pg_database_size(d.oid))
        from pg_database d where not d.datistemplate order by 1""")


def export_sql():
    groups = existing_groups()
    users = [u for u in list_users() if not u[2]]
    out = [f"-- postgreslocal access export {datetime.now():%Y-%m-%d %H:%M}",
           "-- Run with psql as a superuser after migrations. Passwords are not included.",
           "\\set ON_ERROR_STOP on", ""]
    with connect() as conn:
        s = lambda c: c.as_string(conn) + ";"
        for u in users:
            name = u[0]
            out.append(s(create_role_sql(name, True)))
            flags = ("CREATEDB" if u[3] else "NOCREATEDB") + " " + ("CREATEROLE" if u[4] else "NOCREATEROLE")
            out.append(s(sql.SQL("ALTER ROLE {} " + flags).format(ident(name))))
            out.append(s(options_sql(name, u[5].isoformat() if u[5] else None, u[6])))
        by_db = {}
        for db, tpl in groups:
            by_db.setdefault(db, []).append(tpl)
        for db, tpls in by_db.items():
            out += ["", f"\\connect {db}"]
            for tpl in tpls:
                out += [s(stmt) for _, stmt in group_steps(db, tpl)]
        out.append("")
        group_set = {group_name(d, t) for d, t in groups}
        for u in users:
            for g in u[7]:
                if g in group_set:
                    out.append(s(sql.SQL("GRANT {} TO {}").format(ident(g), ident(u[0]))))
        out += ["", "-- Set passwords per environment:"]
        out += [f"-- ALTER ROLE {u[0]} PASSWORD '...';" for u in users]
    return "\n".join(out) + "\n"


def hba_entries():
    lines = cfg.hba.read_text(encoding="utf-8").splitlines()
    inside, entries = False, []
    for line in lines:
        if line.strip() == HBA_BEGIN:
            inside = True
        elif line.strip() == HBA_END:
            inside = False
        elif inside and line.strip() and not line.startswith("#"):
            entries.append(line.split()[3])
    return entries


def write_hba(entries):
    lines = cfg.hba.read_text(encoding="utf-8").splitlines()
    if HBA_BEGIN not in [l.strip() for l in lines]:
        lines += [HBA_BEGIN, HBA_END]
    out, skip = [], False
    for line in lines:
        if line.strip() == HBA_BEGIN:
            out.append(line)
            out += [f"host    all       all   {cidr:<14} scram-sha-256" for cidr in entries]
            skip = True
        elif line.strip() == HBA_END:
            out.append(line)
            skip = False
        elif not skip:
            out.append(line)
    cfg.hba.write_text("\n".join(out) + "\n", encoding="utf-8")
    with connect() as conn:
        if entries:
            conn.execute("ALTER SYSTEM SET listen_addresses = '*'")
        else:
            conn.execute("ALTER SYSTEM RESET listen_addresses")
        conn.execute("select pg_reload_conf()")


def add_network(cidr):
    try:
        net = str(ipaddress.ip_network(cidr.strip(), strict=False))
    except ValueError:
        raise AccessError(f"'{cidr}' is not a valid IP or CIDR")
    if net in ("0.0.0.0/0", "::/0"):
        raise AccessError("Refusing to open to every address")
    entries = hba_entries()
    if net not in entries:
        write_hba(entries + [net])
    return net


def remove_network(cidr):
    write_hba([e for e in hba_entries() if e != cidr])


def restart_pending():
    names = {r[0] for r in query("select name from pg_settings where pending_restart")}
    wanted = "*" if hba_entries() else "localhost"
    if query("show listen_addresses")[0][0] != wanted:
        names.add("listen_addresses")
    return sorted(names)
