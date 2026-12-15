"""The one way a process gets the local production copy's generated settings.

Reads an env file once, with a strict grammar, validates its database
settings against the mirror's own cluster, then (unless --check) execs the
command with exactly those settings plus HOME, USER, PATH, LANG, TMPDIR and
RBENV_VERSION. The file is never sourced and never read again, so what runs
is what was checked. Secrets travel in the environment of execve, never argv.

usage:
  validated_env.py --check LABEL FILE [FILE ...]          # validate, print the target
  validated_env.py [--pidfile PATH] FILE -- COMMAND [ARG ...]

Grammar, one per line: blank, "# comment", KEY=value, KEY='value' or
KEY="value", where KEY is [A-Z_][A-Z0-9_]*, an unquoted value has no space,
quote, $, backtick or backslash, a single-quoted value has no single quote
and a double-quoted value has no double quote, $, backtick or backslash.
Anything else (export, substitutions, continuations) and any repeated key is
refused.
"""

import os
import re
import sys
import urllib.parse

HOST, PORT, DATABASE = "127.0.0.1", 55432, "cornerstone_payroll"
OWNER, RUNTIME = "cornerstone_owner", "payroll_app"
REDIS = "redis://127.0.0.1:56379/0"
# Each database setting and the role it must connect as.
DATABASE_URLS = {
    "DATABASE_URL": OWNER,
    "CACHE_DATABASE_URL": OWNER,
    "QUEUE_DATABASE_URL": OWNER,
    "CABLE_DATABASE_URL": OWNER,
    "MIGRATION_DATABASE_URL": OWNER,
    "RLS_DATABASE_URL": RUNTIME,
}
# Database-related settings with no route of their own.
DATABASE_OTHER = {"DB_POOL_MAX", "RACK_ATTACK_REDIS_URL"}
DATABASE_RELATED = re.compile(r"DATABASE|\APG|\ADB_|POSTGRES|SQL|REDIS")
LINE = re.compile(r"""\A([A-Z_][A-Z0-9_]*)=(?:'([^']*)'|"([^"$`\\]*)"|([^\s'"$`\\]*))\Z""")
PASSED_THROUGH = ("HOME", "USER", "PATH", "LANG", "TMPDIR", "RBENV_VERSION")


def refuse(message):
    sys.exit(f"[local-prod] FAIL {message}")


def parse(path):
    try:
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
    except OSError as error:
        refuse(f"can't read {path}: {error.strerror}")
    values = {}
    for number, line in enumerate(text.split("\n"), 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        match = LINE.match(line)
        if not match:
            refuse(f"{path}:{number} is not KEY=value, KEY='value' or KEY=\"value\"")
        key = match.group(1)
        if key in values:
            refuse(f"{path}:{number} sets {key} a second time")
        values[key] = next(group for group in match.groups()[1:] if group is not None)
    return values


def validate(path, values):
    for key in values:
        if DATABASE_RELATED.search(key) and key not in DATABASE_URLS and key not in DATABASE_OTHER:
            refuse(f"{path} sets {key}, a database setting local-prod doesn't generate")
    if "DATABASE_URL" not in values:
        refuse(f"{path} has no DATABASE_URL")
    for key, role in DATABASE_URLS.items():
        if key not in values:
            continue
        url = urllib.parse.urlsplit(values[key])
        if url.scheme not in ("postgres", "postgresql"):
            refuse(f"{key} in {path} is not a postgres URL")
        if url.username != role:
            refuse(f"{key} in {path} connects as {url.username}, not {role}")
        if url.hostname != HOST:
            refuse(f"{key} in {path} targets host {url.hostname}, not {HOST}")
        if url.port != PORT:
            refuse(f"{key} in {path} targets port {url.port}, not {PORT}")
        if url.path.lstrip("/") != DATABASE:
            refuse(f"{key} in {path} targets database {url.path.lstrip('/')}, not {DATABASE}")
        if url.query or url.fragment:
            refuse(f"{key} in {path} carries connection parameters")
    if "RACK_ATTACK_REDIS_URL" in values and values["RACK_ATTACK_REDIS_URL"] != REDIS:
        refuse(f"RACK_ATTACK_REDIS_URL in {path} is not the mirror's Redis")


def main(argv):
    if argv[:1] == ["--check"]:
        if len(argv) < 3:
            refuse("usage: validated_env.py --check LABEL FILE [FILE ...]")
        for path in argv[2:]:
            validate(path, parse(path))
        print(f"[local-prod] target: database {DATABASE} on {HOST} port {PORT} ({argv[1]})")
        return
    pidfile = None
    if argv[:1] == ["--pidfile"]:
        pidfile, argv = argv[1], argv[2:]
    if len(argv) < 3 or argv[1] != "--":
        refuse("usage: validated_env.py [--pidfile PATH] FILE -- COMMAND [ARG ...]")
    path, command = argv[0], argv[2:]
    values = parse(path)
    validate(path, values)
    environment = {key: os.environ[key] for key in PASSED_THROUGH if key in os.environ}
    environment.update(values)
    if pidfile:
        # The command keeps this pid through exec.
        with open(pidfile, "w", encoding="utf-8") as handle:
            handle.write(f"{os.getpid()}\n")
    os.execvpe(command[0], command, environment)


if __name__ == "__main__":
    main(sys.argv[1:])
