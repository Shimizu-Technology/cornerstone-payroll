"""The one way a process gets the local production copy's generated settings.

1. Reads an env file once, with a strict grammar.
2. Checks it against a process profile (common, maint, staff, worker,
   employee): every generated key the profile needs is present with its
   expected value; reserved keys (PATH, HOME, RBENV_VERSION, the Ruby and
   loader settings, LOCAL_PROD_PROBE_*) are absent; every database setting is the mirror's own.
3. Builds the process environment from scratch: the file's values plus a
   fixed HOME, USER, LANG, TMPDIR and PATH (the Ruby bin directory up.sh
   chose, then system directories), nothing from the caller.
4. Asks Rails (rails_probe.rb: Rails' own database_configuration under
   exactly that environment, with no initializer and no database connection)
   what every connection would resolve to, and refuses
   on any difference from the profile. Cached per run by a hash of the
   environment, the profile and the checkout.
5. Execs the command with that environment, unless whoever launched it has
   gone: a watchdog stops the probe and exits once the original parent or
   --supervisor PID disappears, and the parent is checked again just before
   exec. The file is never sourced and never read again; secrets travel in
   execve's environment, never argv.

usage:
  validated_env.py --check LABEL PROFILE=FILE [PROFILE=FILE ...]
  validated_env.py --profile PROFILE [--ruby-bin DIR] [--cache DIR] [--pidfile PATH] [--probe-timeout SECONDS]
                   [--supervisor PID] FILE -- COMMAND [ARG ...]

Grammar, one per line: blank, "# comment", KEY=value, KEY='value' or
KEY="value", where KEY is [A-Z_][A-Z0-9_]*, an unquoted value has no space,
quote, $, backtick or backslash, a single-quoted value has no single quote
and a double-quoted value has no double quote, $, backtick or backslash.
Anything else (export, substitutions, continuations) and any repeated key is
refused.
"""

import hashlib
import json
import os
import pwd
import re
import signal
import subprocess
import sys
import threading
import time
import urllib.parse

HOST, PORT, DATABASE = "127.0.0.1", 55432, "cornerstone_payroll"
OWNER, RUNTIME = "cornerstone_owner", "payroll_app"
REDIS = "redis://127.0.0.1:56379/0"
REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
PROBE = os.path.join(REPO, "ops", "local-prod", "rails_probe.rb")
SYSTEM_PATH = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"]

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
# Set by this script, never by an env file.
RESERVED = re.compile(r"\A(PATH|HOME|USER|LOGNAME|SHELL|LANG|LC_[A-Z]+|TMPDIR|RBENV_[A-Z_]+|RUBY[A-Z_]*|GEM_[A-Z_]+"
                      r"|BUNDLE_[A-Z_]+|BUNDLER_[A-Z_]+|BOOTSNAP_[A-Z_]+|DYLD_[A-Z_]+|LD_[A-Z_]+|NODE_OPTIONS|SPRING_[A-Z_]+"
                      # The probe's launcher pid and its test-only readiness file (rails_probe.rb writes that path).
                      r"|LOCAL_PROD_PROBE_[A-Z_]+)\Z")
LINE = re.compile(r"""\A([A-Z_][A-Z0-9_]*)=(?:'([^']*)'|"([^"$`\\]*)"|([^\s'"$`\\]*))\Z""")
# The only KEY=VALUE arguments a command may carry (env assignments for
# bootstrap, rake's BATCH_PAUSE): anything else could change what the probe
# approved, as could Rails' environment option.
ASSIGNABLE = {"LP_CLERK_JSON", "LP_TENANT_ORIGIN_SUFFIX", "BATCH_PAUSE"}
ASSIGNMENT = re.compile(r"\A([A-Za-z_][A-Za-z0-9_]*)=")
# The probe never outlives this; up.sh waits longer for a server's pid file.
PROBE_TIMEOUT = 120
# The probe's environment names this process, so the probe exits if it is
# orphaned (rails_probe.rb); macOS has no parent-death signal.
PROBE_PARENT = "LOCAL_PROD_PROBE_PARENT"
WATCH_INTERVAL = 0.25
PROBE_CHILD = None

BASE = {"RAILS_ENV": "production", "DEPLOYMENT_ENV": "local"}
URLS = ["DATABASE_URL", "CACHE_DATABASE_URL", "QUEUE_DATABASE_URL", "CABLE_DATABASE_URL", "RLS_DATABASE_URL"]
# Per profile: keys that must have exactly this value (a set: one of them),
# keys that must be present, keys that must be absent, and the role the
# primary connection must use.
PROFILES = {
    "common": {"equal": BASE, "present": URLS, "absent": ["MIGRATION_DATABASE_URL", "RLS_CONTEXT_GUARD_MODE", "APP_PROCESS_ROLE"]},
    "maint": {"equal": {**BASE, "RLS_CONTEXT_GUARD_MODE": "off"}, "present": URLS + ["MIGRATION_DATABASE_URL"],
              "absent": ["APP_PROCESS_ROLE", "PORT"], "primary": OWNER},
    "staff": {"equal": {**BASE, "RLS_CONTEXT_GUARD_MODE": {"raise", "log"}, "PORT": "3110"}, "present": URLS,
              "absent": ["MIGRATION_DATABASE_URL", "APP_PROCESS_ROLE"], "primary": RUNTIME},
    "worker": {"equal": {**BASE, "RLS_CONTEXT_GUARD_MODE": {"raise", "log"}}, "present": URLS,
               "absent": ["MIGRATION_DATABASE_URL", "APP_PROCESS_ROLE", "PORT"], "primary": RUNTIME},
    "employee": {"equal": {**BASE, "RLS_CONTEXT_GUARD_MODE": "raise", "APP_PROCESS_ROLE": "employee_web", "PORT": "3111"},
                 "present": URLS, "absent": ["MIGRATION_DATABASE_URL"], "primary": RUNTIME},
}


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
        if RESERVED.match(key):
            refuse(f"{path}:{number} sets {key}, which only validated_env.py sets")
        values[key] = next(group for group in match.groups()[1:] if group is not None)
    return values


def validate(path, profile, values):
    rules = PROFILES.get(profile) or refuse(f"unknown process profile {profile}")
    for key, want in rules["equal"].items():
        have = values.get(key)
        if have is None:
            refuse(f"{path} is missing {key} (required for {profile})")
        if have not in (want if isinstance(want, set) else {want}):
            refuse(f"{path} sets {key}={have}, not {' or '.join(sorted(want)) if isinstance(want, set) else want} ({profile})")
    for key in rules["present"]:
        if not values.get(key):
            refuse(f"{path} is missing {key} (required for {profile})")
    for key in rules["absent"]:
        if key in values:
            refuse(f"{path} sets {key}, which the {profile} profile must not have")
    for key in values:
        if DATABASE_RELATED.search(key) and key not in DATABASE_URLS and key not in DATABASE_OTHER:
            refuse(f"{path} sets {key}, a database setting local-prod doesn't generate")
    for key, role in DATABASE_URLS.items():
        if key not in values:
            continue
        try:
            url = urllib.parse.urlsplit(values[key])
            url.port  # noqa: B018 -- raises for a malformed port
        except ValueError:
            refuse(f"{key} in {path} is not a valid URL")
        if url.scheme not in ("postgres", "postgresql"):
            refuse(f"{key} in {path} is not a postgres URL")
        if url.username != role or not url.password:
            refuse(f"{key} in {path} connects as {url.username}, not {role} with a password")
        if url.hostname != HOST:
            refuse(f"{key} in {path} targets host {url.hostname}, not {HOST}")
        if url.port != PORT:
            refuse(f"{key} in {path} targets port {url.port}, not {PORT}")
        if url.netloc.rsplit("@", 1)[-1] != f"{HOST}:{PORT}":
            refuse(f"{key} in {path} names its server as {url.netloc.rsplit('@', 1)[-1]}, not exactly {HOST}:{PORT}")
        if url.path != f"/{DATABASE}":
            refuse(f"{key} in {path} targets database path {url.path}, not /{DATABASE}")
        if url.query or url.fragment:
            refuse(f"{key} in {path} carries connection parameters")
    if "RACK_ATTACK_REDIS_URL" in values and values["RACK_ATTACK_REDIS_URL"] != REDIS:
        refuse(f"RACK_ATTACK_REDIS_URL in {path} is not the mirror's Redis")


def environment(values, ruby_bin):
    account = pwd.getpwuid(os.getuid())
    env = {"HOME": account.pw_dir, "USER": account.pw_name, "LANG": "en_US.UTF-8", "TMPDIR": "/tmp",
           "PATH": os.pathsep.join([ruby_bin] + SYSTEM_PATH)}
    env.update(values)
    return env


def expected(profile, values):
    rules = PROFILES[profile]
    want = []
    for name in ("cable", "cache", "primary", "queue"):
        user = rules["primary"] if name == "primary" else OWNER
        want.append({"name": name, "database": DATABASE, "host": HOST, "port": PORT, "username": user})
    return {"rails_env": "production", "deployment_env": "local", "guard_mode": values["RLS_CONTEXT_GUARD_MODE"],
            "runtime_url_selected": rules["primary"] == RUNTIME, "connections": want}


def check_command(command):
    for arg in command[1:]:
        match = ASSIGNMENT.match(arg)
        if match and match.group(1) not in ASSIGNABLE:
            refuse(f"the command sets {match.group(1)}, which only the env file may set")
    if any(os.path.basename(arg) == "rails" for arg in command):
        for arg in command[1:]:
            if arg == "-e" or arg.startswith(("-e", "--environment", "--env")):
                refuse(f"the command passes {arg.split('=', 1)[0]} to Rails, which would change its environment")


def checkout_fingerprint():
    digest = hashlib.sha256()
    for command in (["git", "rev-parse", "HEAD"], ["git", "status", "--porcelain=v1", "-uall"], ["git", "diff", "HEAD"]):
        digest.update(subprocess.run(command, cwd=REPO, capture_output=True, check=False).stdout)
    return digest.hexdigest()


def probe(profile, values, env, cache, timeout=PROBE_TIMEOUT):
    key = hashlib.sha256(json.dumps([profile, sorted(env.items()), checkout_fingerprint()]).encode()).hexdigest()
    marker = os.path.join(cache, key) if cache else None
    if marker and os.path.isfile(marker):
        return
    # Its own process group, so a stop (TERM, INT, HUP) or the timeout takes
    # the whole probe down before this process exits; nothing runs after.
    global PROBE_CHILD
    child = subprocess.Popen(["bundle", "exec", "ruby", PROBE], env={**env, PROBE_PARENT: str(os.getpid())},
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
    PROBE_CHILD = child

    def stop(*_):
        stop_group(child)
        sys.exit(143)

    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, stop)
    try:
        stdout, stderr = child.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        stop_group(child)
        refuse(f"Rails did not report what the {profile} process would connect to within {timeout}s")
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, signal.SIG_DFL)
    lines = [line for line in stdout.splitlines() if line.startswith("LOCAL_PROD_PROBE ")]
    if child.returncode != 0 or len(lines) != 1:
        refuse(f"Rails could not report what the {profile} process would connect to: {(stderr or stdout).strip()[-300:]}")
    resolved = json.loads(lines[0][len("LOCAL_PROD_PROBE "):])
    want = expected(profile, values)
    if resolved != want:
        refuse(f"Rails resolves the {profile} settings to {json.dumps(resolved, sort_keys=True)}, "
               f"not {json.dumps(want, sort_keys=True)}")
    if marker:
        os.makedirs(cache, mode=0o700, exist_ok=True)
        with open(marker, "w", encoding="utf-8") as handle:
            handle.write("ok\n")


def stop_group(child):
    try:
        os.killpg(child.pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    child.wait()


def orphaned(parent, supervisor):
    """Whether whoever launched this is gone: the original parent (a new
    parent means it died), or the top-level script that asked for it."""
    if os.getppid() != parent:
        return True
    if supervisor:
        try:
            os.kill(supervisor, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            pass
    return False


def watch(parent, supervisor):
    """Parent-death watchdog: once the launcher is orphaned, stop the probe's
    whole process group (TERM, then KILL) and exit without running anything."""
    while not orphaned(parent, supervisor):
        time.sleep(WATCH_INTERVAL)
    child = PROBE_CHILD
    if child is not None and child.poll() is None:
        try:
            os.killpg(child.pid, signal.SIGTERM)
            time.sleep(WATCH_INTERVAL)
            os.killpg(child.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
    os._exit(1)


def main(argv):
    if argv[:1] == ["--check"]:
        if len(argv) < 3:
            refuse("usage: validated_env.py --check LABEL PROFILE=FILE [PROFILE=FILE ...]")
        for pair in argv[2:]:
            profile, _, path = pair.partition("=")
            validate(path, profile, parse(path))
        print(f"[local-prod] target: database {DATABASE} on {HOST} port {PORT} ({argv[1]})")
        return
    options = {}
    parent = os.getppid()
    while argv and argv[0] in ("--profile", "--ruby-bin", "--cache", "--pidfile", "--probe-timeout", "--supervisor"):
        options[argv[0]] = argv[1]
        argv = argv[2:]
    if "--profile" not in options or len(argv) < 3 or argv[1] != "--":
        refuse("usage: validated_env.py --profile PROFILE [--ruby-bin DIR] [--cache DIR] [--pidfile PATH] FILE -- COMMAND [ARG ...]")
    profile, path, command = options["--profile"], argv[0], argv[2:]
    supervisor = int(options["--supervisor"]) if options.get("--supervisor") else None
    threading.Thread(target=watch, args=(parent, supervisor), daemon=True).start()
    if profile == "common":
        refuse("the common profile is for --check only")
    values = parse(path)
    validate(path, profile, values)
    check_command(command)
    # The Ruby bin directory: rbenv's shims under the account's home unless
    # up.sh passes LOCAL_PROD_RUBY_BIN (refused in audit mode).
    ruby_bin = options.get("--ruby-bin") or os.path.join(pwd.getpwuid(os.getuid()).pw_dir, ".rbenv", "shims")
    env = environment(values, ruby_bin)
    probe(profile, values, env, options.get("--cache"), int(options.get("--probe-timeout", PROBE_TIMEOUT)))
    if orphaned(parent, supervisor):
        refuse("whoever launched this is gone; not starting the command")
    if "--pidfile" in options:
        # The command keeps this pid through exec.
        with open(options["--pidfile"], "w", encoding="utf-8") as handle:
            handle.write(f"{os.getpid()}\n")
    os.execvpe(command[0], command, env)


if __name__ == "__main__":
    main(sys.argv[1:])
