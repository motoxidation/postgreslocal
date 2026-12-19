# Third-party notices

The scripts and Control Panel in this repository are MIT licensed (see `LICENSE`).
`pg setup` downloads, and release bundles include, the following unmodified third-party software:

| Component | Version | License | Source | License text |
|---|---|---|---|---|
| PostgreSQL (EDB Windows binaries) | 14.12, 18.4, 19.0 | PostgreSQL License | https://www.postgresql.org | `licenses/PostgreSQL.txt` |
| pgAdmin 4 (full bundle only) | 9.20 | PostgreSQL License | https://www.pgadmin.org | `licenses/pgAdmin.txt` |
| pgAdmin's Python dependencies (full bundle only) | see `runtime/pgadmin/<ver>/requirements.txt` | various (BSD, MIT, Apache-2.0 and others) | https://pypi.org | `*.dist-info/` in `runtime/pgadmin/<ver>/lib` |
| Python (embeddable) | 3.14.8 | PSF License | https://www.python.org | `runtime/python/<ver>/LICENSE.txt` |
| Flask, Werkzeug, Jinja2, MarkupSafe, click, itsdangerous | see `panel/requirements.txt` | BSD-3-Clause | https://palletsprojects.com | `*.dist-info/` in `runtime/python/<ver>/Lib/site-packages` |
| blinker | | MIT | https://github.com/pallets-eco/blinker | same as above |
| psycopg, psycopg-binary | 3.3.10 | LGPL-3.0 | https://github.com/psycopg/psycopg | same as above |

PostgreSQL and pgAdmin also contain third-party libraries (OpenSSL, ICU, libxml2, zlib and others) under their own licenses, which come with those distributions.

psycopg is used as an unmodified, separately installed library and can be replaced with any compatible build. Its source is available at the link above.
