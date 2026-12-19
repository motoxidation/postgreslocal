"""Run pgAdmin from runtime/pgadmin/<ver> on the bundled Python.

usage: python pgadmin.py <pgadmin home> <pgAdmin4.py | setup.py> [args...]

The embeddable Python ignores PYTHONPATH, so pgAdmin's folders go on sys.path here,
ahead of the Control Panel's packages (pgAdmin pins its own Flask and psycopg).
"""
import os
import runpy
import sys

home = sys.argv[1]
web = os.path.join(home, "web")
sys.path[0:0] = [web, os.path.join(home, "lib")]
script = os.path.join(web, sys.argv[2])
sys.argv = [script] + sys.argv[3:]
os.chdir(web)
runpy.run_path(script, run_name="__main__")
