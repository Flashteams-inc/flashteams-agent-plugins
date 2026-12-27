#!/usr/bin/env python3
"""flashteams-prove.py: check code against one written rule.

The rule is one sentence a person approved, such as "a price is never below
zero" or "only an active member of an organization reads that organization's
rows". Each piece of code the rule is about gets one answer:

  holds        nothing breaks the rule, as far as the answer says it reaches
  disproved    an input, or a sequence of actions, that breaks the rule
  not settled  the answer waits on something, which is named

There are two routes.

check reads every read policy from a catalogue of a PostgreSQL database and
turns each into a question for a solver, without anyone translating it by
hand. A policy it cannot read is never called "holds". Each break is then
tried on a scratch PostgreSQL made from the catalogue, when PostgreSQL is on
this computer.

model takes any code that can be run, with a model of it that an agent
wrote. It picks the inputs itself, runs the real code and the model on each,
and claims nothing if they ever differ. It then asks the solver whether
anything breaks the rule in the model (for a sequence of actions: whether
the rule is true at the start and no single action can make it false), or
has Lean check a written proof. Every break is run on the real code before
it is called a break.

examples lists cases a rule allows and cases it forbids, taken from the rule
alone, so a person can see what it means before approving it. steps writes
the results as the steps of an analysis, each carrying its own data.

  python3 flashteams-prove.py doctor
  python3 flashteams-prove.py setup [--lean]
  python3 flashteams-prove.py query [--schema public]... [--role authenticated]
  python3 flashteams-prove.py check --rule rule.json --catalogue catalogue.json --out <folder> [--no-scratch]
  python3 flashteams-prove.py model --case <folder>... --out <folder>
  python3 flashteams-prove.py examples (--case <folder>... | --rule rule.json [--catalogue catalogue.json]) --out <folder>
  python3 flashteams-prove.py steps --out <folder> [--examples examples.json]
  python3 flashteams-prove.py send --out <folder> --rule-id <id> [--organization-id <id>]
  python3 flashteams-prove.py folder [name]
  python3 flashteams-prove.py stale --pieces <file> [--send --rule-id <id>]

setup downloads into FLASHTEAMS_PROVE_DIR (default ~/.flashteams/prove),
each from its maker's own release page and each checked against the checksum
pinned below before it is used: the cvc5 solver and the sqlglot SQL parser,
and with --lean the Lean proof checker (an 860 MB download, 3 GB on disk),
which only rules the solver cannot decide need. Nothing else is installed and
nothing is added to Python.

folder makes a work folder under FLASHTEAMS_PROVE_DIR/runs, the one place
Flash Console lets every analysis read. stale compares the files each piece
was checked against with the files here now, and says which answers a change
has put out of date.

Exit codes: 0 done, 1 a mistake in what was asked, 2 something needed is not
installed (doctor says what), 3 the flashteams command is not here, 4 stale
found answers that are out of date.
"""

import argparse
import hashlib
import json
import os
import platform
import re
import secrets
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import time
import urllib.request
import zipfile

PINS = {
    "sqlglot": {
        "version": "30.35.0",
        "page": "https://pypi.org/project/sqlglot/30.35.0/",
        "url": "https://files.pythonhosted.org/packages/13/4e/71e145862b2925aea5020d19fcf47a4a2683cf6a3ff5cdd1e296aad7e552/sqlglot-30.35.0-py3-none-any.whl",
        "sha256": "136757a9845f4225f25613b26fc4e778e679c7a40b15bcc9b84e61bfc50c6dd8",
    },
    "cvc5": {
        "version": "1.4.2",
        "page": "https://github.com/cvc5/cvc5/releases/tag/cvc5-1.4.2",
        "base": "https://github.com/cvc5/cvc5/releases/download/cvc5-1.4.2/",
        "assets": {
            "darwin-arm64": ("cvc5-macOS-arm64-static.zip", "24397f7d022e755876ca836193d4c5f9c1d4326f0f6c01f7d7fc1ddd6bc5096c"),
            "darwin-x64": ("cvc5-macOS-x86_64-static.zip", "f2bbbfe089c77c4a676dd05f262eee86b9718c32374c424138c416024ff42477"),
            "linux-x64": ("cvc5-Linux-x86_64-static.zip", "7eb18f8c814c36a46c5a7d003983e9cfbc4b0a9828d6dd596239291bd4cc61d8"),
            "linux-arm64": ("cvc5-Linux-arm64-static.zip", "765ebee59d9e5efccb60a445fa66fbddfb07a8de9fe7a5b6d128e5c2aafec974"),
            "windows-x64": ("cvc5-Win64-x86_64-static.zip", "9055de9b724724890ba5a19cfdc98f68a8c0653284afa843096dec432a0f88c3"),
            "windows-arm64": ("cvc5-Win64-arm64-static.zip", "5f1e2b09403f4085893bb85b524ff957be2f177edbe66c6c64f581cbd8578156"),
        },
    },
    # Lean is only for rules the solver cannot decide. It is large (an 860 MB
    # download, 3 GB unpacked), so setup leaves it out unless asked: setup --lean
    "lean": {
        "version": "4.36.0",
        "page": "https://github.com/leanprover/lean4/releases/tag/v4.36.0",
        "base": "https://github.com/leanprover/lean4/releases/download/v4.36.0/",
        "assets": {
            "darwin-arm64": ("lean-4.36.0-darwin_aarch64.zip", "35ea8a8eba3d014feb16414610454322f6aad7679f8f0d9f09fb63754bb16e39"),
            "darwin-x64": ("lean-4.36.0-darwin.zip", "39d519550cc574ff8814f5a7d3da9bcc8fd8e27c37ac79ef75a23b66b18fa5e2"),
            "linux-x64": ("lean-4.36.0-linux.zip", "92a996be487b48e1c2f2985be6b150490475c94d02f5a5e26665a9dab780902a"),
            "linux-arm64": ("lean-4.36.0-linux_aarch64.zip", "3f738f79418929e215b69661c7cc34dba193ee1db648cb9b5020efbd9118bab6"),
            "windows-x64": ("lean-4.36.0-windows.zip", "5af5f955df6cfe37082d71c56c7d47fe620faa9f59e14b917b43976c08dc676b"),
        },
    },
}
MAX_DOWNLOAD = 200 * 1024 * 1024
LEAN_DOWNLOAD = 1024 * 1024 * 1024
LEAN_NEEDS_FREE = 5 * 1024 * 1024 * 1024
MAX_PIECES_A_CALL = 500


def file_sha256(path):
    """The SHA-256 of a file's contents with Windows line endings read as plain ones.

    A checkout on Windows may hold the same file with CRLF where the
    repository and a Mac hold LF. Fingerprinting what they share lets an
    answer checked on one computer be recognised as current on another, and
    on the pull request.
    """
    with open(path, "rb") as file:
        return hashlib.sha256(file.read().replace(b"\r\n", b"\n")).hexdigest()


class Refusal(Exception):
    """Something the person asked for cannot be done; the message says why."""

    def __init__(self, message, code=1):
        super().__init__(message)
        self.code = code


def prove_dir():
    return os.environ.get("FLASHTEAMS_PROVE_DIR") or os.path.join(os.path.expanduser("~"), ".flashteams", "prove")


# A sealed box: a machine whose tools were installed when it was made, from which
# nothing is downloaded and nothing is sent to FlashTeams (a Flash Agent deep
# analysis marks its machine so). There setup, send and stale --send refuse, and
# doctor offers no download.
SEALED_TOOLS = "This machine is a sealed box: its solver and SQL parser came with it, nothing is downloaded here, and Lean is not in this box."
SEALED_SEND = "This machine is a sealed box: nothing is recorded in FlashTeams from it. Keep the results with the analysis instead."


def sealed():
    return os.environ.get("FLASHTEAMS_PROVE_SEALED") == "1"


def platform_key():
    system = {"Darwin": "darwin", "Linux": "linux", "Windows": "windows"}.get(platform.system())
    machine = platform.machine().lower()
    arch = "arm64" if machine in ("arm64", "aarch64") else "x64" if machine in ("x86_64", "amd64") else None
    return f"{system}-{arch}" if system and arch else None


def sqlglot_dir():
    return os.path.join(prove_dir(), "lib", "sqlglot-" + PINS["sqlglot"]["version"])


def cvc5_path():
    given = os.environ.get("FLASHTEAMS_CVC5")
    if given:
        return given if os.path.isfile(given) else None
    name = "cvc5.exe" if platform.system() == "Windows" else "cvc5"
    path = os.path.join(prove_dir(), "tools", "cvc5-" + PINS["cvc5"]["version"], name)
    return path if os.path.isfile(path) else None


def load_sqlglot():
    path = sqlglot_dir()
    if not os.path.isdir(os.path.join(path, "sqlglot")):
        raise Refusal("The SQL parser is not installed. " + (SEALED_TOOLS if sealed() else "Run: python3 flashteams-prove.py setup"), 2)
    if path not in sys.path:
        sys.path.insert(0, path)
    import sqlglot  # noqa: F401  (the pinned copy, from the folder above)
    from sqlglot import exp

    return sqlglot, exp


# ---------------------------------------------------------------------------
# setup: the two pinned downloads.


def download(url, sha256, to, largest=MAX_DOWNLOAD):
    """The file at url, saved at `to` only when its checksum is the pinned one.

    curl does the fetching where it is installed, since it uses the
    computer's own certificates, which a Python from python.org on a Mac
    does not find by itself. Either way the connection is checked, and the
    file is kept only if its checksum matches.
    """
    if not url.startswith("https://"):
        raise Refusal(f"Refusing a download that is not https: {url}")
    part = to + ".part"
    curl = shutil.which("curl")
    try:
        if curl:
            done = subprocess.run(
                [curl, "--fail", "--silent", "--show-error", "--location", "--proto", "=https", "--max-filesize", str(largest), "--output", part, url],
                capture_output=True, text=True, timeout=3600,
            )
            if done.returncode:
                raise Refusal(f"{url} could not be downloaded: {done.stderr.strip()[:300]}", 2)
        else:
            with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "flashteams-prove"}), timeout=120) as response, open(part, "wb") as out:
                size = 0
                while True:
                    block = response.read(1024 * 1024)
                    if not block:
                        break
                    size += len(block)
                    if size > largest:
                        raise Refusal(f"{url} is larger than expected; stopped.")
                    out.write(block)
        digest = hashlib.sha256()
        with open(part, "rb") as file:
            for block in iter(lambda: file.read(1024 * 1024), b""):
                digest.update(block)
        if digest.hexdigest() != sha256:
            raise Refusal(f"The checksum of {url} is not the pinned one, so it was thrown away.\n  expected {sha256}\n  got      {digest.hexdigest()}")
        os.replace(part, to)
    except OSError as error:
        raise Refusal(f"{url} could not be downloaded: {error}", 2)
    finally:
        if os.path.exists(part):
            os.remove(part)


def unzip_safely(archive, into):
    """Unpack a zip, refusing any member that would land outside `into`."""
    root = os.path.realpath(into)

    def inside(path):
        return path == root or path.startswith(root + os.sep)

    links = []
    with zipfile.ZipFile(archive) as bundle:
        for member in bundle.infolist():
            if not inside(os.path.realpath(os.path.join(root, member.filename))):
                raise Refusal(f"{os.path.basename(archive)} holds a path outside its folder: {member.filename}")
        for member in bundle.infolist():
            mode = member.external_attr >> 16
            target = os.path.join(root, member.filename)
            if stat.S_ISLNK(mode):
                links.append((target, bundle.read(member).decode("utf-8")))
                continue
            bundle.extract(member, root)
            if mode & 0o111 and not member.is_dir():
                os.chmod(target, 0o755)  # a zip made on a Mac or Linux records which files run
    for target, to in links:
        if not inside(os.path.realpath(os.path.join(os.path.dirname(target), to))):
            raise Refusal(f"{os.path.basename(archive)} holds a link that leads outside its folder: {to}")
        os.makedirs(os.path.dirname(target), exist_ok=True)
        os.symlink(to, target)


def setup_lean(root):
    pin = PINS["lean"]
    if lean_home():
        print(f"Lean {pin['version']}: already here")
        return
    key = platform_key()
    if key not in pin["assets"]:
        raise Refusal(f"Lean has no pinned build for this computer ({platform.system()} {platform.machine()}). Install Lean {pin['version']} yourself and set FLASHTEAMS_LEAN to its folder, the one holding bin.", 2)
    free = shutil.disk_usage(root).free
    if free < LEAN_NEEDS_FREE:
        raise Refusal(f"Lean needs about 5 GB free while it installs (3 GB once done). This disk has {free / 1024 ** 3:.1f} GB free.", 2)
    asset, sha256 = pin["assets"][key]
    name = "lean.exe" if key.startswith("windows") else "lean"
    print(f"Lean {pin['version']}: downloading {asset} (about 860 MB) from {pin['page']}")
    with tempfile.TemporaryDirectory(dir=root) as work:
        archive = os.path.join(work, asset)
        download(pin["base"] + asset, sha256, archive, LEAN_DOWNLOAD)
        unzip_safely(archive, os.path.join(work, "unpacked"))
        os.remove(archive)
        found = [os.path.dirname(folder) for folder, _dirs, files in os.walk(os.path.join(work, "unpacked")) if name in files and os.path.basename(folder) == "bin"]
        if not found:
            raise Refusal(f"{asset} does not hold bin/{name}.")
        os.replace(min(found, key=len), os.path.join(root, "tools", "lean-" + pin["version"]))
    print(f"Lean {pin['version']}: installed, checksum matched")


# A setup holds this file while it installs, so two at once (Flash Console
# installing in the background as an agent starts a check) do not collide,
# and doctor waits for one rather than calling its tools missing. One left
# by a setup that died is ignored once this old, in seconds.
SETUP_LOCK_OLD = 30 * 60
DOCTOR_WAITS = 180


def setup_lock():
    return os.path.join(prove_dir(), "setup.lock")


def setup_running():
    try:
        return time.time() - os.path.getmtime(setup_lock()) < SETUP_LOCK_OLD
    except OSError:
        return False


def wait_for_setup(limit):
    """Waits while another setup installs here, up to `limit` seconds. True when none is running."""
    end = time.monotonic() + limit
    while setup_running():
        if time.monotonic() >= end:
            return False
        time.sleep(1)
    return True


def setup(args):
    if sealed():
        raise Refusal(SEALED_TOOLS, 2)
    root = prove_dir()
    os.makedirs(os.path.join(root, "lib"), exist_ok=True)
    os.makedirs(os.path.join(root, "tools"), exist_ok=True)
    lock = setup_lock()
    while True:
        if not wait_for_setup(SETUP_LOCK_OLD):
            raise Refusal("Another setup has been installing here for a long time. Try again shortly.", 2)
        try:
            os.close(os.open(lock, os.O_CREAT | os.O_EXCL | os.O_WRONLY))
            break
        except FileExistsError:
            if not setup_running():
                # Left by a setup that died.
                try:
                    os.remove(lock)
                except OSError:
                    pass
    try:
        return install(args, root)
    finally:
        try:
            os.remove(lock)
        except OSError:
            pass


def install(args, root):
    pin = PINS["sqlglot"]
    if os.path.isdir(os.path.join(sqlglot_dir(), "sqlglot")):
        print(f"sqlglot {pin['version']}: already here")
    else:
        with tempfile.TemporaryDirectory(dir=root) as work:
            wheel = os.path.join(work, "sqlglot.whl")
            download(pin["url"], pin["sha256"], wheel)
            unzip_safely(wheel, os.path.join(work, "unpacked"))
            os.replace(os.path.join(work, "unpacked"), sqlglot_dir())
        print(f"sqlglot {pin['version']}: installed, checksum matched ({pin['page']})")
    pin = PINS["cvc5"]
    if cvc5_path():
        print(f"cvc5 {pin['version']}: already here")
        if args.lean:
            setup_lean(root)
        return 0
    key = platform_key()
    if key not in pin["assets"]:
        raise Refusal(f"cvc5 has no pinned build for this computer ({platform.system()} {platform.machine()}). Install cvc5 {pin['version']} yourself and set FLASHTEAMS_CVC5 to its path.", 2)
    asset, sha256 = pin["assets"][key]
    name = "cvc5.exe" if key.startswith("windows") else "cvc5"
    with tempfile.TemporaryDirectory(dir=root) as work:
        archive = os.path.join(work, asset)
        download(pin["base"] + asset, sha256, archive)
        unzip_safely(archive, os.path.join(work, "unpacked"))
        found = [os.path.join(folder, name) for folder, _dirs, files in os.walk(os.path.join(work, "unpacked")) if name in files and os.path.basename(folder) == "bin"]
        if not found:
            raise Refusal(f"{asset} does not hold bin/{name}.")
        home = os.path.join(root, "tools", "cvc5-" + pin["version"])
        os.makedirs(home, exist_ok=True)
        shutil.copy2(found[0], os.path.join(home, name))
        os.chmod(os.path.join(home, name), 0o755)
    print(f"cvc5 {pin['version']}: installed, checksum matched ({pin['page']})")
    if args.lean:
        setup_lean(root)
    return 0


def find_postgres():
    """The folder holding initdb, pg_ctl and psql, or None."""
    need = ["initdb", "pg_ctl", "psql"]
    suffix = ".exe" if platform.system() == "Windows" else ""
    places = []
    if os.environ.get("FLASHTEAMS_PG_BIN"):
        places.append(os.environ["FLASHTEAMS_PG_BIN"])
    on_path = shutil.which("initdb")
    if on_path:
        places.append(os.path.dirname(os.path.realpath(on_path)))
    for pattern_root, sub in (("/opt/homebrew/opt", "bin"), ("/usr/local/opt", "bin"), ("/usr/lib/postgresql", "bin"), ("/Applications/Postgres.app/Contents/Versions", "bin"), ("C:\\Program Files\\PostgreSQL", "bin")):
        if os.path.isdir(pattern_root):
            for entry in sorted(os.listdir(pattern_root), reverse=True):
                if "postgres" in entry.lower() or entry[:1].isdigit() or entry == "latest":
                    places.append(os.path.join(pattern_root, entry, sub))
    for place in places:
        if all(os.path.isfile(os.path.join(place, tool + suffix)) for tool in need):
            return place
    return None


def doctor(_args):
    if not wait_for_setup(DOCTOR_WAITS):
        print("A setup is still installing here. What follows is what is here so far: run doctor again shortly.\n")
    pin = PINS["sqlglot"]
    have_parser = os.path.isdir(os.path.join(sqlglot_dir(), "sqlglot"))
    print(f"sqlglot {pin['version']} (reads the SQL): {'installed' if have_parser else 'missing'}")
    pin = PINS["cvc5"]
    have_solver = cvc5_path()
    print(f"cvc5 {pin['version']} (the solver): {'installed' if have_solver else 'missing'}")
    lean = "installed" if lean_home() else "not in this box" if sealed() else "not installed; add it with setup --lean (860 MB download, 3 GB on disk)"
    print(f"Lean {PINS['lean']['version']} (checks a written proof, for rules the solver cannot decide): {lean}")
    postgres = find_postgres()
    print(f"PostgreSQL (tries each break on a scratch database): {postgres or 'not found; breaks will be reported as not yet seen on a real database'}")
    if not (have_parser and have_solver):
        if sealed():
            print("\n" + SEALED_TOOLS + " What is missing cannot be added here.")
        else:
            print("\nTo install what is missing, pinned and checked against a pinned checksum:\n  python3 flashteams-prove.py setup")
        return 2
    return 0


# ---------------------------------------------------------------------------
# query: the one statement that reads the catalogue.

CATALOGUE_SQL = """select json_build_object(
  'taken_at', now(),
  'database', current_database(),
  'server', current_setting('server_version'),
  'role', {role},
  'policies', coalesce((select json_agg(p) from (
      select schemaname as schema, tablename as "table", policyname as name, permissive = 'PERMISSIVE' as permissive,
             roles::text[] as roles, cmd, qual
        from pg_policies where schemaname = any({schemas}) order by 1, 2, 3) p), '[]'::json),
  'tables', coalesce((select json_agg(t) from (
      select n.nspname as schema, c.relname as name, c.relrowsecurity as row_security,
             has_table_privilege({role}, c.oid, 'select') as readable,
             (select json_agg(json_build_array(a.attname, format_type(a.atttypid, a.atttypmod)) order by a.attnum)
                from pg_attribute a where a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped) as columns
        from pg_class c join pg_namespace n on n.oid = c.relnamespace
       where c.relkind in ('r', 'p') and n.nspname = any({schemas}) order by 1, 2) t), '[]'::json),
  'enums', coalesce((select json_agg(e) from (
      select n.nspname as schema, t.typname as name, array_agg(e.enumlabel order by e.enumsortorder) as labels
        from pg_type t join pg_enum e on e.enumtypid = t.oid join pg_namespace n on n.oid = t.typnamespace
       where n.nspname = any({schemas}) group by 1, 2 order by 1, 2) e), '[]'::json),
  'functions', coalesce((select json_agg(f) from (
      with named as (
        select p.oid from pg_proc p join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = any({schemas}) and p.prokind = 'f'
           and exists (select 1 from pg_policies pp where pp.schemaname = any({schemas}) and pp.qual ~ ('\\m' || p.proname || '\\('))),
      called as (
        select p.oid from pg_proc p join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = any({schemas}) and p.prokind = 'f'
           and exists (select 1 from pg_proc q join named on named.oid = q.oid where q.prosrc ~ ('\\m' || p.proname || '\\(')))
      select n.nspname as schema, p.proname as name, pg_get_function_identity_arguments(p.oid) as arguments,
             pg_get_function_result(p.oid) as returns, l.lanname as language, p.prosecdef as definer,
             pg_get_functiondef(p.oid) as definition
        from pg_proc p join pg_namespace n on n.oid = p.pronamespace join pg_language l on l.oid = p.prolang
       where p.oid in (select oid from named union select oid from called) order by 1, 2, 3) f), '[]'::json)
) as catalogue;"""


def sql_text(value):
    return "'" + value.replace("'", "''") + "'"


def query(args):
    schemas = args.schema or ["public"]
    for name in schemas + [args.role]:
        if not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_$]*", name):
            raise Refusal(f"{name!r} is not a schema or role name.")
    print(CATALOGUE_SQL.format(schemas="array[" + ", ".join(sql_text(s) for s in schemas) + "]", role=sql_text(args.role)))
    return 0


# ---------------------------------------------------------------------------
# The rule, as the program reads it.


class Rule:
    """rule.json: the approved exact form, written so a program can read it.

    {"family": "postgres-read-policies",
     "person": "auth.uid()",
     "role": "authenticated",
     "membership": {"table": "organization_members", "person": "user_id", "group": "organization_id",
                    "status": "status", "role": "role"},
     "group_column": "organization_id",
     "allow": {"statuses": ["active"], "own_row": true, "own_columns": ["user_id"], "rows_without_group": true,
               "rows_where": ["scope = 'system'"]}}

    allow says who may read a row that belongs to a group: a member whose
    status is listed; with own_row, the person the row is about (by any
    column, or only those in own_columns); with rows_without_group, anyone,
    when the row has no group; and anyone, for rows meeting a condition in
    rows_where, written as the policy writes it, for rows shared on purpose.
    """

    def __init__(self, data):
        if data.get("family") != "postgres-read-policies":
            raise Refusal('rule.json: family must be "postgres-read-policies", the one kind of rule this program checks so far.')
        member = data.get("membership") or {}
        for key in ("table", "person", "group", "status"):
            if not isinstance(member.get(key), str) or not member[key]:
                raise Refusal(f"rule.json: membership.{key} is required.")
        self.person = re.sub(r"\s+", "", str(data.get("person") or "auth.uid()")).lower()
        self.role = str(data.get("role") or "authenticated")
        self.member_schema, _, self.member_table = member["table"].rpartition(".")
        self.member_schema = self.member_schema or "public"
        self.member_person = member["person"]
        self.member_group = member["group"]
        self.member_status = member["status"]
        self.member_role = member.get("role") or None
        self.group_column = str(data.get("group_column") or member["group"])
        allow = data.get("allow") or {}
        self.allowed_statuses = [str(s) for s in allow.get("statuses") or []]
        if not self.allowed_statuses:
            raise Refusal("rule.json: allow.statuses names at least one membership status that may read.")
        self.own_row = allow.get("own_row", False) is True
        columns = allow.get("own_columns")
        self.own_columns = None if columns in (None, ["*"]) else [str(c) for c in columns]
        self.rows_without_group = allow.get("rows_without_group", False) is True
        self.rows_where = [same_condition(str(c)) for c in allow.get("rows_where") or []]


# ---------------------------------------------------------------------------
# Formulas. A small tree, written out as SMT-LIB for the solver.

TRUE = ("true",)
FALSE = ("false",)


def f_and(parts):
    flat = []
    for part in parts:
        if part == FALSE:
            return FALSE
        if part == TRUE:
            continue
        flat.extend(part[1] if part[0] == "and" else [part])
    return TRUE if not flat else flat[0] if len(flat) == 1 else ("and", flat)


def f_or(parts):
    flat = []
    for part in parts:
        if part == TRUE:
            return TRUE
        if part == FALSE:
            continue
        flat.extend(part[1] if part[0] == "or" else [part])
    return FALSE if not flat else flat[0] if len(flat) == 1 else ("or", flat)


def f_not(part):
    return FALSE if part == TRUE else TRUE if part == FALSE else part[1] if part[0] == "not" else ("not", part)


def smt(formula):
    kind = formula[0]
    if kind in ("true", "false"):
        return kind
    if kind in ("and", "or"):
        return f"({kind} " + " ".join(smt(part) for part in formula[1]) + ")"
    if kind == "not":
        return f"(not {smt(formula[1])})"
    if kind == "var":
        return formula[1]
    if kind == "eq":
        return f"(= {formula[1]} {formula[2]})"
    raise ValueError(kind)


def settle(formula, unknown_is):
    """The formula with every part the program could not read taken as granting nothing, or everything.

    A part under an odd number of NOTs is taken the other way, so "nothing"
    always means the fewest rows read and "everything" the most.
    """

    def walk(node, positive):
        kind = node[0]
        if kind == "unknown":
            return TRUE if unknown_is == positive else FALSE
        if kind in ("and", "or"):
            parts = [walk(part, positive) for part in node[1]]
            return f_and(parts) if kind == "and" else f_or(parts)
        if kind == "not":
            return f_not(walk(node[1], not positive))
        return node

    return walk(formula, True)


def unknowns(formula, found=None):
    found = [] if found is None else found
    if formula[0] == "unknown":
        if formula[1:] not in found:
            found.append(formula[1:])
    elif formula[0] in ("and", "or"):
        for part in formula[1]:
            unknowns(part, found)
    elif formula[0] == "not":
        unknowns(formula[1], found)
    return found


# ---------------------------------------------------------------------------
# Reading one policy.


class Translator:
    """Turns one policy's condition into a formula about one person and one row.

    The person has at most one membership in the row's group, with a status
    and a role (or none). The row may have no group, may be the person's own
    by some column, and has whatever other properties its columns give it.
    """

    def __init__(self, rule, catalogue, sqlglot, exp):
        self.rule = rule
        self.sqlglot = sqlglot
        self.exp = exp
        self.functions = {}
        for fn in catalogue.get("functions") or []:
            self.functions.setdefault(fn["name"], []).append(fn)
        enums = {(e["schema"], e["name"]): e["labels"] for e in catalogue.get("enums") or []}
        member = next(
            (t for t in catalogue.get("tables") or [] if t["name"] == rule.member_table and t["schema"] == rule.member_schema),
            None,
        )
        if member is None:
            raise Refusal(f"The catalogue has no table {rule.member_schema}.{rule.member_table}, the membership table rule.json names.")
        types = {name: kind for name, kind in member.get("columns") or []}
        for column in (rule.member_person, rule.member_group, rule.member_status):
            if column not in types:
                raise Refusal(f"{rule.member_table} has no column {column}, which rule.json names.")

        def labels(column):
            kind = types.get(column, "")
            schema, _, name = kind.rpartition(".")
            return enums.get((schema or rule.member_schema, name)) or enums.get(("public", name))

        self.statuses = list(labels(rule.member_status) or rule.allowed_statuses)
        for status in rule.allowed_statuses:
            if status not in self.statuses:
                raise Refusal(f'rule.json allows the status "{status}", which {rule.member_table}.{rule.member_status} cannot hold ({", ".join(self.statuses)}).')
        self.roles = list(labels(rule.member_role) or []) if rule.member_role else []
        self.reset()

    def reset(self):
        self.own = {}
        self.facts = {}
        self.inlined = []
        self.extra_roles = []

    # -- names ------------------------------------------------------------

    def status(self, label):
        return ("eq", "status", str(self.statuses.index(label) + 1))

    def role(self, label):
        if label not in self.roles and label not in self.extra_roles:
            self.extra_roles.append(label)
        names = self.roles + self.extra_roles
        return ("eq", "role", str(names.index(label)))

    def other_role(self):
        return len(self.roles) + len(self.extra_roles)

    def own_var(self, column):
        return self.own.setdefault(column, ("var", f"own_{len(self.own)}"))

    def fact_var(self, text):
        return self.facts.setdefault(text, ("var", f"fact_{len(self.facts)}"))

    # -- the tree ---------------------------------------------------------

    def bare(self, node):
        exp = self.exp
        while isinstance(node, (exp.Paren, exp.Cast, exp.Alias)) or (isinstance(node, exp.Subquery) and self.scalar(node) is not None):
            node = self.scalar(node) if isinstance(node, exp.Subquery) else node.this
        return node

    def scalar(self, node):
        """( SELECT x ) with nothing else in it is x."""
        select = node.this
        if isinstance(select, self.exp.Select) and len(select.expressions) == 1 and not select.args.get("from_") and not select.args.get("where"):
            return select.expressions[0]
        return None

    def text(self, node):
        """The condition as SQL on one line, with a constant's type left off: 'system', not CAST('system' AS TEXT)."""
        return re.sub(r"CAST\(('(?:[^']|'')*') AS [A-Za-z_][A-Za-z0-9_. ]*\)", r"\1", re.sub(r"\s+", " ", node.sql(dialect="postgres")))

    def call(self, node):
        """(name, arguments) of a function call, or None."""
        exp = self.exp
        node = self.bare(node)
        if isinstance(node, exp.Dot) and isinstance(node.expression, (exp.Anonymous, exp.Func)):
            node = node.expression
        if isinstance(node, exp.Anonymous):
            return str(node.this).lower(), list(node.expressions)
        return None

    def is_person(self, node, scope):
        node = self.bare(node)
        if re.sub(r"\s+", "", self.text(node)).lower() == self.rule.person:
            return True
        column = self.column(node)
        return bool(column and column[0] is None and scope.bound.get(column[1]) == "PERSON")

    def column(self, node):
        """(qualifier or None, name) of a column reference, or None."""
        node = self.bare(node)
        if isinstance(node, self.exp.Column):
            return (node.table or None, node.name)
        return None

    def row_column(self, node, scope):
        """The name of the row's own column this is, or None."""
        column = self.column(node)
        if not column:
            return None
        qualifier, name = column
        if qualifier is None:
            return None if scope.inner or name in scope.bound else name
        return name if qualifier == scope.table and qualifier not in scope.inner else None

    def is_row_group(self, node, scope):
        column = self.column(node)
        if column and column[0] is None and scope.bound.get(column[1]) == "GROUP":
            return True
        return self.row_column(node, scope) == self.rule.group_column

    def literal(self, node):
        node = self.bare(node)
        if isinstance(node, self.exp.Literal) and node.is_string:
            return node.this
        return None

    def literal_list(self, node):
        exp = self.exp
        node = self.bare(node)
        if isinstance(node, exp.Any):
            node = self.bare(node.this)
        items = node.expressions if isinstance(node, (exp.Array, exp.Tuple)) else None
        if not items:
            return None
        values = [self.literal(item) for item in items]
        return values if all(value is not None for value in values) else None

    def is_fact(self, node, scope):
        """True when the condition is only about the row's own columns and constants."""
        exp = self.exp
        if scope.inner:
            return False
        for part in node.walk():
            if isinstance(part, (exp.Select, exp.Subquery, exp.Exists, exp.Anonymous, exp.Dot)):
                return False
            if isinstance(part, exp.Column) and self.row_column(part, scope) is None:
                return False
        return any(isinstance(part, exp.Column) for part in node.walk())

    def unknown(self, kind, name):
        return ("unknown", kind, name)

    # -- memberships ------------------------------------------------------

    def membership(self, select, correlated, scope, exact):
        """A sub-query over the membership table as "the person's membership in the row's group matches", or None."""
        exp, rule = self.exp, self.rule
        source = select.args.get("from_")
        table = source.this if source is not None else None
        if not isinstance(table, exp.Table) or select.args.get("joins") or table.args.get("joins"):
            return None
        if table.name != rule.member_table or (table.db and table.db != rule.member_schema):
            return None
        names = {table.name} | ({table.alias} if table.alias else set())
        if scope.table in names and not scope.bound:
            return None  # the membership table's own policy: its columns and the row's cannot be told apart

        def member_column(node):
            column = self.column(node)
            if not column:
                return None
            qualifier, name = column
            if qualifier is None:
                return None if name in scope.bound else name
            return name if qualifier in names else None

        inner = scope.inside(names)
        conditions = []
        person_bound = False
        where = select.args.get("where")
        pending = [where.this] if where is not None else []
        while pending:
            node = pending.pop()
            while isinstance(node, exp.Paren):
                node = node.this
            if isinstance(node, exp.And):
                pending += [node.this, node.expression]
                continue
            if isinstance(node, exp.EQ) and not isinstance(self.bare(node.expression), exp.Any):
                matched = False
                for a, b in ((node.this, node.expression), (node.expression, node.this)):
                    name = member_column(a)
                    if name == rule.member_person and self.is_person(b, inner):
                        person_bound = matched = True
                    elif name == rule.member_group and self.is_row_group(b, inner):
                        correlated = matched = True
                    elif name == rule.member_status and self.literal(b) in self.statuses:
                        conditions.append(self.status(self.literal(b)))
                        matched = True
                    elif rule.member_role and name == rule.member_role and self.literal(b) is not None:
                        conditions.append(self.role(self.literal(b)))
                        matched = True
                    if matched:
                        break
                if matched:
                    continue
                return None
            if isinstance(node, (exp.In, exp.EQ)):
                name = member_column(node.this)
                values = self.literal_list(node.expression) if isinstance(node, exp.EQ) else ([self.literal(item) for item in node.expressions] if node.expressions else None)
                if values and all(value is not None for value in values):
                    if name == rule.member_status and all(value in self.statuses for value in values):
                        conditions.append(f_or([self.status(value) for value in values]))
                        continue
                    if rule.member_role and name == rule.member_role:
                        conditions.append(f_or([self.role(value) for value in values]))
                        continue
            return None
        if not (person_bound and correlated):
            return None
        return f_and([f_not(("var", "no_group")), f_not(("eq", "status", "0"))] + conditions), exact

    # -- helper functions -------------------------------------------------

    def body(self, fn):
        """What a helper function returns, as (parameters, expression or select, null guards), or None."""
        definition = fn.get("definition") or ""
        quoted = re.search(r"\bAS\s+(\$[A-Za-z_0-9]*\$)(.*)\1", definition, re.S)
        language = (fn.get("language") or "").lower()
        if quoted:
            source = quoted.group(2).strip()
        else:
            standard = re.search(r"\n\s*RETURN\s+(.*)\Z", definition, re.S)
            if not standard or language != "sql":
                return None
            source = "SELECT " + standard.group(1).strip().rstrip(";")
        params = []
        for argument in split_top(fn.get("arguments") or "", ","):
            words = argument.split()
            if words and words[0].upper() in ("IN", "INOUT", "VARIADIC"):
                words = words[1:]
            if len(words) < 2:
                return None
            params.append(words[0])
        guards = []
        if language == "plpgsql":
            inner = re.fullmatch(r"(?is)\s*BEGIN\b(.*)\bEND\s*;?\s*", source)
            if not inner:
                return None
            statements = [s.strip() for s in split_top(inner.group(1), ";") if s.strip()]
            while statements:
                guard = re.fullmatch(r"(?is)IF\s+([A-Za-z_][A-Za-z0-9_]*)\s+IS\s+NULL\s+THEN\s+RETURN\s+false", statements[0])
                if not guard or len(statements) < 2 or not re.fullmatch(r"(?is)END\s+IF", statements[1]):
                    break
                guards.append(guard.group(1))
                statements = statements[2:]
            if len(statements) != 1 or not re.match(r"(?is)RETURN\b", statements[0]):
                return None
            source = "SELECT " + statements[0][6:].strip()
        elif language != "sql":
            return None
        source = source.strip().rstrip(";")
        if ";" in strip_strings(source):
            return None
        try:
            parsed = self.sqlglot.parse_one(source, read="postgres")
        except Exception:
            return None
        if not isinstance(parsed, self.exp.Select):
            return None
        return params, parsed, guards

    def inline(self, name, arguments, scope, exact, depth, want_rows):
        """A helper function read from its definition, or None when it cannot be."""
        if depth > 4:
            return None
        matches = [fn for fn in self.functions.get(name, []) if len(split_top(fn.get("arguments") or "", ",")) == len(arguments)]
        if len(matches) != 1:
            return None
        fn = matches[0]
        read = self.body(fn)
        if read is None:
            return None
        params, select, guards = read
        bound = {}
        for param, argument in zip(params, arguments):
            if self.is_row_group(argument, scope):
                bound[param] = "GROUP"
            elif self.is_person(argument, scope):
                bound[param] = "PERSON"
            else:
                return None
        inner = Scope(scope.table, bound=bound)
        exact = bool(fn.get("definer"))
        note = f"{fn['schema']}.{fn['name']}"
        if want_rows:
            if len(select.expressions) != 1:
                return None
            picked = self.column(select.expressions[0])
            made = self.membership(select, bool(picked and picked[1] == self.rule.member_group), inner, exact)
            if made is None:
                return None
            formula = made[0]
        else:
            if select.args.get("from_") is not None or len(select.expressions) != 1:
                return None
            formula = self.read(select.expressions[0], inner, exact, depth + 1)
            if unknowns(formula):
                return None
        for guard in guards:
            if bound.get(guard) == "GROUP":
                formula = f_and([f_not(("var", "no_group")), formula])
        if note not in self.inlined:
            self.inlined.append(note)
        return formula, exact

    # -- conditions -------------------------------------------------------

    def read(self, node, scope, exact=False, depth=0):
        exp = self.exp
        while isinstance(node, (exp.Paren, exp.Alias)) or (isinstance(node, exp.Cast) and isinstance(self.bare(node), (exp.Boolean, exp.Anonymous, exp.Dot))):
            node = node.this
        if isinstance(node, exp.And):
            return f_and([self.read(node.this, scope, exact, depth), self.read(node.expression, scope, exact, depth)])
        if isinstance(node, exp.Or):
            return f_or([self.read(node.this, scope, exact, depth), self.read(node.expression, scope, exact, depth)])
        if isinstance(node, exp.Not):
            return f_not(self.read(node.this, scope, exact, depth))
        if isinstance(node, exp.Boolean):
            return TRUE if node.this else FALSE
        if isinstance(node, exp.Is) and isinstance(self.bare(node.expression), exp.Null):
            is_null = not node.args.get("negate")
            if self.is_person(node.this, scope):
                return FALSE if is_null else TRUE  # the person is signed in
            if self.is_row_group(node.this, scope):
                return ("var", "no_group") if is_null else f_not(("var", "no_group"))
        if isinstance(node, (exp.EQ, exp.NEQ)):
            equal = isinstance(node, exp.EQ)
            for a, b in ((node.this, node.expression), (node.expression, node.this)):
                if self.is_person(a, scope):
                    target = self.bare(b)
                    column = self.row_column(target.this if isinstance(target, exp.Any) else target, scope)
                    if column and (not isinstance(target, exp.Any) or equal):
                        return self.own_var(column) if equal else f_not(self.own_var(column))
                if self.session_role(a) and self.literal(b) is not None:
                    same = self.literal(b) == self.rule.role
                    return TRUE if same == equal else FALSE
        if isinstance(node, exp.Exists) and isinstance(node.this, exp.Select):
            return self.rows(node.this, False, scope, exact, node)
        if isinstance(node, exp.In) and node.args.get("query") is not None:
            select = node.args["query"].this
            if isinstance(select, exp.Select) and len(select.expressions) == 1:
                called = self.call(select.expressions[0]) if select.args.get("from_") is None else None
                if called and self.is_row_group(node.this, scope):
                    made = self.inline(called[0], called[1], scope, exact, depth, want_rows=True)
                    if made is not None:
                        return made[0]
                    return self.unknown("function", self.function_name(called[0]))
                picked = self.column(select.expressions[0])
                correlated = self.is_row_group(node.this, scope) and bool(picked and picked[1] == self.rule.member_group)
                return self.rows(select, correlated, scope, exact, node)
        called = self.call(node)
        if called:
            made = self.inline(called[0], called[1], scope, exact, depth, want_rows=False)
            if made is not None:
                return made[0]
            if self.functions.get(called[0]) or not self.is_fact(node, scope):
                return self.unknown("function", self.function_name(called[0]))
        if self.is_fact(node, scope):
            return self.fact_var(self.text(node))
        return self.blocker(node)

    def rows(self, select, correlated, scope, exact, whole):
        made = self.membership(select, correlated, scope, exact)
        if made is not None:
            formula, is_exact = made
            # Read in the policy itself, the membership table is seen through
            # its own policies. This program takes a person to see their own
            # membership whatever its status, which can only add rows read.
            return formula if is_exact else ("guess_up", formula)
        return self.blocker(whole)

    def blocker(self, node):
        """What stands in the way of reading this condition: a table, a helper function, or the condition itself."""
        exp = self.exp
        tables = sorted({table.name for table in node.find_all(exp.Table)})
        other = [name for name in tables if name != self.rule.member_table] or tables
        if other:
            return self.unknown("table", other[0])
        names = sorted({str(part.this).lower() for part in node.find_all(exp.Anonymous)} - {"uid", "jwt", "role"})
        if names:
            return self.unknown("function", self.function_name(names[0]))
        return self.unknown("expression", self.text(node)[:300])

    def session_role(self, node):
        """True for the ways a policy asks which database role the session has."""
        exp = self.exp
        node = self.bare(node)
        if isinstance(node, exp.JSONExtractScalar):
            source = re.sub(r"\s+", "", self.text(self.bare(node.this))).lower()
            return source == "auth.jwt()" and self.literal(node.expression) == "role"
        return re.sub(r"\s+", "", self.text(node)).lower() in ("auth.role()", "current_user", "current_role")

    def function_name(self, name):
        known = self.functions.get(name)
        return f"{known[0]['schema']}.{name}" if known else name


class Scope:
    """Where a column reference is read: in the policy itself, or inside a sub-query over other tables."""

    def __init__(self, table, inner=frozenset(), bound=None):
        self.table = table
        self.inner = inner
        self.bound = bound or {}

    def inside(self, names):
        return Scope(self.table, frozenset(self.inner | set(names)), self.bound)


def same_condition(text):
    """A row condition written the same way however it was spaced, cased or bracketed."""
    return re.sub(r"[\s()]+", "", text).lower().replace("::text", "")


def split_top(text, separator):
    """Split on a separator that is outside brackets and quoted strings."""
    parts, depth, current, quote = [], 0, [], None
    i = 0
    while i < len(text):
        ch = text[i]
        if quote:
            current.append(ch)
            if ch == quote:
                if i + 1 < len(text) and text[i + 1] == quote:
                    current.append(quote)
                    i += 1
                else:
                    quote = None
        elif ch in ("'", '"'):
            quote = ch
            current.append(ch)
        elif ch in "([":
            depth += 1
            current.append(ch)
        elif ch in ")]":
            depth -= 1
            current.append(ch)
        elif ch == separator and depth == 0:
            parts.append("".join(current).strip())
            current = []
        else:
            current.append(ch)
        i += 1
    last = "".join(current).strip()
    if last:
        parts.append(last)
    return parts


def strip_strings(text):
    return re.sub(r"'(?:[^']|'')*'", "''", text)


def resolve_guesses(formula, positive=True):
    """A membership read through the membership table's own policies stands only where reading more rows grants more.

    Under a NOT it would hide a break, so there it becomes a part this program cannot read.
    """
    kind = formula[0]
    if kind == "guess_up":
        return formula[1] if positive else ("unknown", "expression", "a membership read under NOT, which depends on the membership table's own policies")
    if kind in ("and", "or"):
        parts = [resolve_guesses(part, positive) for part in formula[1]]
        return f_and(parts) if kind == "and" else f_or(parts)
    if kind == "not":
        return f_not(resolve_guesses(formula[1], not positive))
    return formula


# ---------------------------------------------------------------------------
# Asking the solver.


class Solver:
    def __init__(self, path, keep_in):
        self.path = path
        self.keep_in = keep_in
        self.cache = {}
        self.asked = 0

    def ask(self, script, name):
        """("sat", model) or ("unsat", None) for one SMT-LIB script; anything else raises."""
        if script in self.cache:
            return self.cache[script]
        file = os.path.join(self.keep_in, name + ".smt2")
        with open(file, "w", encoding="utf-8") as out:
            out.write(script)
        done = subprocess.run([self.path, "--lang=smt2", "--tlimit=20000", file], capture_output=True, text=True, timeout=60)
        self.asked += 1
        lines = done.stdout.strip().splitlines()
        answer = lines[0].strip() if lines else ""
        if answer == "unsat":
            result = ("unsat", None)
        elif answer == "sat":
            model = {}
            for match in re.finditer(r"\(define-fun\s+(\S+)\s+\(\)\s+(?:Int|Bool)\s+([^\s()]+)\)", done.stdout):
                model[match.group(1)] = match.group(2)
            result = ("sat", model)
        else:
            raise RuntimeError(f"the solver answered {answer or done.stderr.strip()[:200] or 'nothing'}")
        self.cache[script] = result
        return result


def question(translator, rule, can_read, with_model, no_membership=False):
    declared = ["(declare-const status Int)", "(declare-const role Int)", "(declare-const no_group Bool)"]
    declared += [f"(declare-const {var[1]} Bool)" for var in list(translator.own.values()) + list(translator.facts.values())]
    other = translator.other_role()
    world = [
        f"(assert (and (>= status 0) (<= status {len(translator.statuses)}) (>= role 0) (<= role {other})))",
        "(assert (=> no_group (= status 0)))",
        f"(assert (=> (= status 0) (= role {other})))",
    ]
    allowed = [translator.status(label) for label in rule.allowed_statuses]
    if rule.rows_without_group:
        allowed.append(("var", "no_group"))
    if rule.own_row:
        allowed += [var for column, var in translator.own.items() if rule.own_columns is None or column in rule.own_columns]
    allowed += [var for text, var in translator.facts.items() if same_condition(text) in rule.rows_where]
    lines = ["(set-logic QF_LIA)"] + (["(set-option :produce-models true)"] if with_model else []) + declared + world
    if no_membership:
        lines.append("(assert (= status 0))")
    lines += [f"(assert {smt(can_read)})", f"(assert (not {smt(f_or(allowed))}))", "(check-sat)"] + (["(get-model)"] if with_model else [])
    return "\n".join(lines) + "\n"


def fingerprint(*parts):
    return hashlib.sha256("\x1f".join(re.sub(r"\s+", " ", str(part)).strip() for part in parts).encode("utf-8")).hexdigest()[:32]


def piece_name(schema, table, policy=None):
    name = table if schema == "public" else f"{schema}.{table}"
    return f"{name} / {policy}" if policy else name


def describe_break(translator, rule, table, model):
    status = int(model.get("status", "0"))
    group = rule.group_column.replace("_id", "").replace("_", " ")
    if status == 0:
        who = f"A signed-in person with no membership in the row's {group}"
    else:
        who = f"A person whose membership in the row's {group} is {translator.statuses[status - 1]}"
        role = int(model.get("role", str(translator.other_role())))
        names = translator.roles + translator.extra_roles
        if rule.member_role and role < len(names):
            who += f", with the role {names[role]},"
    facts = [text for text, var in translator.facts.items() if model.get(var[1]) == "true"]
    owns = [column for column, var in translator.own.items() if model.get(var[1]) == "true"]
    where = facts + [f"{column} is that person" for column in owns]
    return f"{who} reads rows of {table}" + (" where " + " and ".join(where) if where else "") + "."


def judge(translator, rule, solver, policy, sqlglot):
    """One policy's verdict: a piece ready to record, with what is needed to try a break."""
    table, schema = policy["table"], policy["schema"]
    piece = {
        "target_kind": "policy",
        "target_name": piece_name(schema, table, policy["name"]),
        "fingerprint": fingerprint(policy["cmd"], ",".join(policy.get("roles") or []), policy.get("qual") or ""),
    }
    translator.reset()
    try:
        parsed = sqlglot.parse_one("SELECT " + (policy.get("qual") or "true"), read="postgres").expressions[0]
        formula = resolve_guesses(translator.read(parsed, Scope(table)))
        fewest, most = settle(formula, False), settle(formula, True)
        if solver.ask(question(translator, rule, most, False), piece["fingerprint"] + "-most")[0] == "unsat":
            reach = "Holds in a model of the policy's text, for every membership status (" + ", ".join(translator.statuses) + ", or none), every role and every row."
            reach += read_from(translator.inlined)
            return {**piece, "result": "holds", "method": "solver", "reach": reach}, None
        # The plainest break first: someone with no membership at all.
        answer, model = solver.ask(question(translator, rule, fewest, True, no_membership=True), piece["fingerprint"] + "-outsider")
        if answer != "sat":
            answer, model = solver.ask(question(translator, rule, fewest, True), piece["fingerprint"] + "-fewest")
        if answer == "sat":
            witness = {
                "status": translator.statuses[int(model.get("status", "0")) - 1] if int(model.get("status", "0")) else None,
                "role": (translator.roles + translator.extra_roles + [None])[int(model.get("role", "0"))] if rule.member_role else None,
                "facts": [text for text, var in translator.facts.items() if model.get(var[1]) == "true"],
                "own": [column for column, var in translator.own.items() if model.get(var[1]) == "true"],
                "named_roles": translator.roles + translator.extra_roles,
            }
            return {**piece, "result": "disproved", "method": "solver", "breaking_input": describe_break(translator, rule, table, model)}, witness
        waits = unknowns(formula)
        kind, name = next(((k, n) for k, n in waits if k == "function"), None) or next(((k, n) for k, n in waits if k == "table"), None) or waits[0]
        return {**piece, "result": "not_settled", "waits_on": {"kind": kind, "name": name}}, None
    except Refusal:
        raise
    except Exception as error:  # a policy this program cannot read is never "holds"
        return {**piece, "result": "not_settled", "waits_on": {"kind": "expression", "name": f"could not be read ({type(error).__name__}: {str(error)[:200]})"}}, None


def read_from(names):
    """Which helper functions a verdict leans on, as a sentence."""
    if not names:
        return ""
    if len(names) == 1:
        return f" {names[0]} was read from its definition."
    return " " + ", ".join(names[:-1]) + " and " + names[-1] + " were read from their definitions."


# ---------------------------------------------------------------------------
# Trying a break on a scratch PostgreSQL made from the catalogue.

PLAIN_TYPE = re.compile(
    r"(?:uuid|text|boolean|smallint|integer|bigint|real|double precision|date|json|jsonb|bytea|inet|citext|interval|"
    r"numeric(?:\(\d+(?:,\d+)?\))?|character varying(?:\(\d+\))?|character(?:\(\d+\))?|"
    r"time(?:\(\d\))? with(?:out)? time zone|timestamp(?:\(\d\))? with(?:out)? time zone)(?:\[\])*"
)
ORG = "0a000000-0000-4000-8000-000000000001"
PERSON = "0b000000-0000-4000-8000-000000000001"


def ident(name):
    return '"' + name.replace('"', '""') + '"'


# What the catalogue's helper functions may be written in: neither language can
# reach the computer the scratch server runs on.
SCRATCH_LANGUAGES = ("sql", "plpgsql")


def server_only(statement):
    """A statement whose words came from the catalogue, for the server to read
    and psql not to: psql runs a backslash command wherever it meets one
    outside a quote, and \\! is a shell. The quote cannot be guessed, so the
    statement cannot end it."""
    outer, inner = f"$o{secrets.token_hex(16)}$", f"$i{secrets.token_hex(16)}$"
    return f"do language plpgsql {outer} begin execute {inner}{statement}{inner}; end {outer};"


class Scratch:
    """A throwaway PostgreSQL holding the catalogue's tables, types and helper functions, with no rows.

    Whoever can write a policy or a function in the database that is checked
    chose the words run here, so they run as an ordinary role that owns the
    tables, on a connection of its own. The superuser, which can start
    programs, only makes the roles and the empty schemas."""

    def __init__(self, bin_dir, catalogue, rule, work):
        self.bin = bin_dir
        self.catalogue = catalogue
        self.rule = rule
        self.data = os.path.join(work, "scratch-postgres")
        self.port = None
        self.notes = []
        # Names no catalogue can hold, so a policy to postgres is an ordinary role's.
        self.superuser = "scratch_admin_" + secrets.token_hex(8)
        self.owner = "scratch_owner_" + secrets.token_hex(8)
        self.passwords = {self.superuser: secrets.token_hex(24), self.owner: secrets.token_hex(24)}

    def tool(self, name):
        return os.path.join(self.bin, name + (".exe" if platform.system() == "Windows" else ""))

    def psql(self, sql, stop=True, user=None):
        user = user or self.owner
        return subprocess.run(
            [self.tool("psql"), "-X", "-h", "127.0.0.1", "-p", str(self.port), "-U", user, "-d", "postgres", "-At", "-q", "-v", f"ON_ERROR_STOP={1 if stop else 0}", "-f", "-"],
            input=sql, capture_output=True, text=True, timeout=120, env={**os.environ, "PGPASSWORD": self.passwords[user]},
        )

    def start(self):
        shutil.rmtree(self.data, ignore_errors=True)
        handle, password_file = tempfile.mkstemp()
        try:
            with os.fdopen(handle, "w") as file:
                file.write(self.passwords[self.superuser] + "\n")
            made = subprocess.run([self.tool("initdb"), "-D", self.data, "-U", self.superuser, "-A", "scram-sha-256", f"--pwfile={password_file}", "-E", "UTF8", "--no-sync"], capture_output=True, text=True, timeout=120)
        finally:
            os.unlink(password_file)
        if made.returncode:
            raise RuntimeError("initdb failed: " + made.stderr.strip()[-300:])
        with socket.socket() as probe:
            probe.bind(("127.0.0.1", 0))
            self.port = probe.getsockname()[1]
        options = f"-p {self.port} -c listen_addresses=127.0.0.1 -c unix_socket_directories='' -c fsync=off"
        started = subprocess.run([self.tool("pg_ctl"), "-D", self.data, "-o", options, "-l", os.path.join(self.data, "server.log"), "-w", "start"], capture_output=True, text=True, timeout=120)
        if started.returncode:
            raise RuntimeError("PostgreSQL did not start: " + (started.stdout + started.stderr).strip()[-300:])
        self.build()

    def stop(self):
        if self.port:
            subprocess.run([self.tool("pg_ctl"), "-D", self.data, "-m", "immediate", "-w", "stop"], capture_output=True, text=True, timeout=60)
        shutil.rmtree(self.data, ignore_errors=True)

    def build(self):
        catalogue = self.catalogue
        roles = {self.rule.role, "anon", "authenticated", "service_role"}
        for policy in catalogue.get("policies") or []:
            roles |= {role for role in policy.get("roles") or [] if role != "public"}
        schemas = {t["schema"] for t in catalogue.get("tables") or []} | {e["schema"] for e in catalogue.get("enums") or []} | {"auth"}
        enums = {(e["schema"], e["name"]) for e in catalogue.get("enums") or []}
        owner = ident(self.owner)
        sql = [f"create role {ident(role)};" for role in sorted(roles)]
        sql += [f"create role {owner} login nosuperuser nocreatedb nocreaterole noreplication password {sql_text(self.passwords[self.owner])};"]
        # The owner may act as the roles it tries, and as nothing else.
        sql += [f"grant {ident(role)} to {owner};" for role in sorted(roles)]
        sql += [f"create schema if not exists {ident(schema)};\nalter schema {ident(schema)} owner to {owner};" for schema in sorted(schemas)]
        made = self.psql("\n".join(sql), user=self.superuser)
        if made.returncode:
            raise RuntimeError("the scratch database could not be made: " + made.stderr.strip()[-400:])
        sql = [
            "create function auth.jwt() returns jsonb language sql stable as $$ select coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb $$;",
            "create function auth.uid() returns uuid language sql stable as $$ select nullif(auth.jwt() ->> 'sub', '')::uuid $$;",
            "create function auth.role() returns text language sql stable as $$ select auth.jwt() ->> 'role' $$;",
            "create function auth.email() returns text language sql stable as $$ select auth.jwt() ->> 'email' $$;",
        ]
        for enum in catalogue.get("enums") or []:
            labels = ", ".join(sql_text(label) for label in enum["labels"])
            sql.append(server_only(f"create type {ident(enum['schema'])}.{ident(enum['name'])} as enum ({labels})"))

        def column_type(kind):
            base = kind.rstrip("[]")
            schema, _, name = base.rpartition(".")
            if (schema.strip('"') or "public", name.strip('"')) in enums or PLAIN_TYPE.fullmatch(kind):
                return kind
            return "text" + ("[]" if kind.endswith("[]") else "")

        for table in catalogue.get("tables") or []:
            columns = ", ".join(f"{ident(name)} {column_type(kind)}" for name, kind in table.get("columns") or [])
            sql.append(server_only(f"create table {ident(table['schema'])}.{ident(table['name'])} ({columns})"))
        for schema in sorted(schemas):
            sql.append(f"grant usage on schema {ident(schema)} to public;")
            sql.append(f"grant select on all tables in schema {ident(schema)} to public;")
        done = self.psql("\n".join(sql))
        if done.returncode:
            raise RuntimeError("the scratch database could not be made: " + done.stderr.strip()[-400:])
        functions = [server_only(fn["definition"].rstrip().rstrip(";")) for fn in catalogue.get("functions") or []
                     if fn.get("definition") and fn.get("language") in SCRATCH_LANGUAGES]
        self.psql("set check_function_bodies = off;\n" + "\n".join(functions), stop=False)

    def try_break(self, policy, witness):
        """True when the person the solver found reads the row; False when not; a string when it could not be tried."""
        rule = self.rule
        table = f"{ident(policy['schema'])}.{ident(policy['table'])}"
        member = f"{ident(rule.member_schema)}.{ident(rule.member_table)}"
        columns = {name: kind for t in self.catalogue.get("tables") or [] if t["schema"] == policy["schema"] and t["name"] == policy["table"] for name, kind in t.get("columns") or []}
        if rule.group_column not in columns:
            return f"{policy['table']} has no {rule.group_column} column in the catalogue"
        row = {rule.group_column: sql_text(ORG)}
        for column in witness["own"]:
            if columns.get(column, "").endswith("[]"):
                row[column] = f"array[{sql_text(PERSON)}]::uuid[]"
            else:
                row[column] = sql_text(PERSON)
        for fact in witness["facts"]:
            simple = re.fullmatch(r"\(?\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.+?)\s*\)?", fact)
            if simple and simple.group(1) in columns and not re.search(r"\b(?:SELECT|FROM)\b|\(", strip_strings(simple.group(2)), re.I):
                row.setdefault(simple.group(1), re.sub(r"\bCAST\((.+?) AS .+?\)", r"\1", simple.group(2)))
            elif re.fullmatch(r"\(?\s*[A-Za-z_][A-Za-z0-9_]*\s*\)?", fact) and fact.strip("() ") in columns:
                row.setdefault(fact.strip("() "), "true")
        # A table whose row security is off is tried as it is: no policies apply.
        setup = [f"alter table {table} enable row level security"] if policy["name"] is not None else []
        for other in self.catalogue.get("policies") or []:
            if policy["name"] is None:
                break
            if (other["schema"], other["table"]) != (policy["schema"], policy["table"]) or other["cmd"] not in ("SELECT", "ALL"):
                continue
            if other["name"] != policy["name"] and other.get("permissive", True):
                continue  # another permissive policy can only let more be read
            kind = "permissive" if other.get("permissive", True) else "restrictive"
            to = ", ".join("public" if role == "public" else ident(role) for role in other.get("roles") or ["public"])
            setup.append(f"create policy {ident(other['name'])} on {table} as {kind} for select to {to} using ({other.get('qual') or 'true'})")
        if witness["status"] is not None:
            fields = [rule.member_person, rule.member_group, rule.member_status]
            values = [sql_text(PERSON), sql_text(ORG), sql_text(witness["status"])]
            if rule.member_role and witness["role"] is not None:
                fields.append(rule.member_role)
                values.append(sql_text(witness["role"]))
            setup.append(f"insert into {member} ({', '.join(ident(f) for f in fields)}) values ({', '.join(values)})")
        setup.append(f"insert into {table} ({', '.join(ident(c) for c in row)}) values ({', '.join(row.values())})")
        claims = json.dumps({"sub": PERSON, "role": rule.role})
        script = "begin;\n" + "\n".join(server_only(statement) for statement in setup) + f"\nset local role {ident(rule.role)};\nselect set_config('request.jwt.claims', {sql_text(claims)}, true);\n"
        script += f"select 'ROWS_READ=' || count(*) from {table} where {ident(rule.group_column)} = {sql_text(ORG)};\nrollback;\n"
        done = self.psql(script)
        seen = re.search(r"ROWS_READ=(\d+)", done.stdout)
        if done.returncode or not seen:
            return (done.stderr.strip().splitlines() or ["no answer"])[0][:300]
        return int(seen.group(1)) > 0


# ---------------------------------------------------------------------------
# check


def read_json(path, what):
    try:
        with open(path, encoding="utf-8") as file:
            data = json.load(file)
    except (OSError, ValueError) as error:
        raise Refusal(f"{what} could not be read: {error}")
    # A database tool may hand the catalogue back wrapped: [{"catalogue": {...}}]
    while isinstance(data, list) and len(data) == 1:
        data = data[0]
    if isinstance(data, dict) and set(data) == {"catalogue"}:
        data = data["catalogue"]
    if isinstance(data, str):
        data = json.loads(data)
    if not isinstance(data, dict):
        raise Refusal(f"{what} is not a JSON object.")
    return data


def check(args):
    sqlglot, exp = load_sqlglot()
    solver_path = cvc5_path()
    if not solver_path:
        raise Refusal("The cvc5 solver is not installed. Run: python3 flashteams-prove.py setup", 2)
    rule = Rule(read_json(args.rule, "rule.json"))
    catalogue = read_json(args.catalogue, "The catalogue")
    for key in ("policies", "tables"):
        if not isinstance(catalogue.get(key), list):
            raise Refusal(f"The catalogue has no {key}. Make it with the statement `query` prints.")
    os.makedirs(os.path.join(args.out, "questions"), exist_ok=True)
    translator = Translator(rule, catalogue, sqlglot, exp)
    solver = Solver(solver_path, os.path.join(args.out, "questions"))
    grouped = {(t["schema"], t["name"]): t for t in catalogue["tables"] if any(name == rule.group_column for name, _kind in t.get("columns") or [])}
    grouped.pop((rule.member_schema, rule.member_table), None)

    pieces, to_try = [], []
    for table in grouped.values():
        if not table.get("row_security") and table.get("readable"):
            piece = {
                "target_kind": "table",
                "target_name": piece_name(table["schema"], table["name"]),
                "fingerprint": fingerprint("no row security", table["schema"], table["name"]),
                "result": "disproved",
                "method": "solver",
                "breaking_input": f"Row security is off on {table['name']} and the {rule.role} role may read it, so any signed-in person reads every row.",
            }
            pieces.append(piece)
            to_try.append((piece, {"schema": table["schema"], "table": table["name"], "name": None, "cmd": "SELECT", "roles": [rule.role], "qual": "true", "permissive": True}, {"status": None, "role": None, "facts": [], "own": []}))
    for policy in catalogue["policies"]:
        if (policy["schema"], policy["table"]) not in grouped or policy["cmd"] not in ("SELECT", "ALL") or not policy.get("permissive", True):
            continue
        if not ({"public", rule.role} & set(policy.get("roles") or ["public"])):
            continue
        if not grouped[(policy["schema"], policy["table"])].get("row_security"):
            continue  # with row security off the policy does nothing; the table itself is the piece
        piece, witness = judge(translator, rule, solver, policy, sqlglot)
        pieces.append(piece)
        if witness is not None:
            to_try.append((piece, policy, witness))

    scratch_note = None
    if to_try and not args.no_scratch:
        bin_dir = find_postgres()
        if not bin_dir:
            scratch_note = "PostgreSQL is not on this computer, so no break was tried on a real database."
        else:
            scratch = Scratch(bin_dir, catalogue, rule, args.out)
            try:
                scratch.start()
                for piece, policy, witness in to_try:
                    seen = scratch.try_break(policy, witness)
                    if seen is True:
                        piece["method"] = "real_code_run"
                        piece["breaking_input"] += " Seen on a scratch copy of the database made from its catalogue."
                        piece["seen"] = True
                    elif seen is False:
                        piece["seen"] = False
                        piece["not_seen_because"] = "the person the solver found read no row on the scratch database"
                    else:
                        piece["seen"] = None
                        piece["not_seen_because"] = seen
            except Exception as error:
                scratch_note = f"The scratch PostgreSQL could not be used ({str(error)[:300]}), so no break was tried on a real database."
            finally:
                scratch.stop()
    elif to_try:
        scratch_note = "Breaks were not tried on a real database (--no-scratch)."

    # A break the scratch database did not show is not reported as a break:
    # it waits on the table, named, for a person to look at.
    for piece in pieces:
        if piece["result"] == "disproved" and piece.get("seen") is False:
            piece.update(result="not_settled", waits_on={"kind": "table", "name": piece["target_name"].split(" / ")[0]})
            piece["note"] = "The solver found a break that did not show on the scratch database: " + piece.pop("breaking_input")
            piece.pop("method", None)

    counts = {"holds": 0, "disproved": 0, "not_settled": 0}
    for piece in pieces:
        counts[piece["result"]] += 1
    summary = {
        "rule": os.path.abspath(args.rule),
        "catalogue": {"taken_at": catalogue.get("taken_at"), "database": catalogue.get("database"), "server": catalogue.get("server")},
        "tables_with_the_group_column": len(grouped),
        "pieces": len(pieces),
        "counts": counts,
        "solver": {"name": "cvc5", "version": PINS["cvc5"]["version"], "questions_asked": solver.asked},
        "breaks_seen_on_scratch": sum(1 for piece in pieces if piece.get("seen") is True),
        "breaks_not_tried": sum(1 for piece in pieces if piece["result"] == "disproved" and piece.get("seen") is not True),
        "scratch": scratch_note,
        "waits_on": tally(piece["waits_on"]["kind"] + " " + piece["waits_on"]["name"] for piece in pieces if piece["result"] == "not_settled"),
    }
    with open(os.path.join(args.out, "results.json"), "w", encoding="utf-8") as out:
        json.dump({"summary": summary, "pieces": pieces}, out, indent=1)
    print(json.dumps(summary, indent=1))
    print(f"\nEvery piece is in {os.path.join(args.out, 'results.json')}; each question asked of the solver is in {os.path.join(args.out, 'questions')}.")
    return 0


def tally(items):
    counts = {}
    for item in items:
        counts[item] = counts.get(item, 0) + 1
    return dict(sorted(counts.items(), key=lambda pair: (-pair[1], pair[0])))


# ---------------------------------------------------------------------------
# send: record the results in FlashTeams, through the flashteams command.

RECORDED = ("target_kind", "target_name", "path", "code_node_id", "fingerprint", "files", "result", "method", "reach", "breaking_input", "waits_on")


def record_pieces(pieces, rule_id, organization_id):
    command = shutil.which("flashteams")
    if not command:
        raise Refusal("The flashteams command is not here. With the FlashTeams MCP tools, pass the pieces to record_rule_results yourself.", 3)
    commit = subprocess.run(["git", "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
    sent = 0
    for start in range(0, len(pieces), MAX_PIECES_A_CALL):
        batch = pieces[start : start + MAX_PIECES_A_CALL]
        call = [command, "record_rule_results", "--rule_id", rule_id, "--pieces", "-"]
        if re.fullmatch(r"[0-9a-f]{40}", commit):
            call += ["--commit", commit]
        if organization_id:
            call += ["--organization_id", organization_id]
        done = subprocess.run(call, input=json.dumps(batch), capture_output=True, text=True, timeout=180)
        print(done.stdout.strip() or done.stderr.strip())
        if done.returncode:
            raise Refusal(f"FlashTeams did not take pieces {start + 1} to {start + len(batch)}; {sent} were recorded before that.")
        sent += len(batch)
    print(f"Recorded {sent} piece(s).")


def send(args):
    if sealed():
        raise Refusal(SEALED_SEND)
    results = read_json(os.path.join(args.out, "results.json"), "results.json")
    pieces = [{key: piece[key] for key in RECORDED if key in piece} for piece in results.get("pieces") or []]
    if not args.unseen:
        held_back = [p for p, whole in zip(pieces, results["pieces"]) if whole["result"] == "disproved" and whole.get("seen") is not True]
        pieces = [p for p in pieces if p not in held_back]
        if held_back:
            print(f"{len(held_back)} break(s) were not seen on a real database and were not sent. Send them too with --unseen once the person agrees.")
    record_pieces(pieces, args.rule_id, args.organization_id)
    return 0


# ---------------------------------------------------------------------------
# model: any code, checked through a model of it that is compared with the
# code itself.
#
# The agent writes the model; this program is what makes it trustworthy:
#   1. it picks the inputs (the agent only states their ranges), runs the real
#      code and the model on each, and stops at the first disagreement;
#   2. it asks the solver whether any input breaks the rule in the model, or
#      has Lean check a written proof that none does;
#   3. it runs every break on the real code before calling it a break.

FIELD_NAME = re.compile(r"[a-z][a-z0-9_]{0,40}\Z")
CHOICE_TEXT = re.compile(r"[A-Za-z0-9_ .:/@-]{0,80}\Z")
SMT_TYPE = {"int": "Int", "bool": "Bool", "choice": "String"}
SMT_WORDS = {"and", "or", "not", "ite", "let", "true", "false", "div", "mod", "abs", "distinct", "forall", "exists", "assert", "push", "pop"}
MODEL_FORMS = ("define-fun", "define-sort", "declare-datatype", "declare-datatypes")
TOKEN = re.compile(r'\s+|;[^\n]*|(\(|\)|"(?:[^"]|"")*"|\|[^|]*\||[^\s()";|]+)')
LEAN_AXIOMS = {"propext", "Classical.choice", "Quot.sound"}
# Words that let a file change what the goal's own words mean, or make the
# model run differently from what the proof is about.
LEAN_REFUSED = {
    "axiom", "sorry", "unsafe", "opaque", "instance", "notation", "infix", "infixl", "infixr", "prefix", "postfix", "macro",
    "macro_rules", "syntax", "elab", "elab_rules", "declare_syntax_cat", "set_option", "implemented_by", "extern", "csimp",
    "native_decide", "initialize", "builtin_initialize", "run_cmd", "run_elab", "run_meta", "attribute", "export",
}
KINDS_OF_TARGET = ("function", "route", "table", "policy")


def smt_tokens(text):
    found, at = [], 0
    while at < len(text):
        match = TOKEN.match(text, at)
        if not match or match.end() == at:
            raise Refusal(f"The model holds text the solver's language does not allow, near: {text[at:at + 40]!r}")
        if match.group(1):
            found.append(match.group(1))
        at = match.end()
    return found


def smt_forms(text):
    """The text as nested lists, one per top-level form."""
    stack = [[]]
    for token in smt_tokens(text):
        if token == "(":
            stack.append([])
        elif token == ")":
            if len(stack) == 1:
                raise Refusal("The solver's text has a closing bracket with no opening one.")
            done = stack.pop()
            stack[-1].append(done)
        else:
            stack[-1].append(token)
    if len(stack) != 1:
        raise Refusal("The solver's text has an opening bracket that is never closed.")
    return stack[0]


class Field:
    """One named value: a whole number, a yes or no, or one of a list of words."""

    def __init__(self, name, spec, what):
        if not FIELD_NAME.match(name) or name in SMT_WORDS:
            raise Refusal(f"{what} {name!r}: a name is lower-case letters, digits and _, starting with a letter, and not a word of the solver's language.")
        if not isinstance(spec, dict) or spec.get("type") not in SMT_TYPE:
            raise Refusal(f"{what} {name}: its type must be int, bool or choice.")
        self.name, self.type = name, spec["type"]
        self.min, self.max = spec.get("min"), spec.get("max")
        self.of = spec.get("of") or []
        if self.type == "int":
            for bound in (self.min, self.max):
                if bound is not None and (isinstance(bound, bool) or not isinstance(bound, int)):
                    raise Refusal(f"{what} {name}: min and max must be whole numbers.")
            if self.min is not None and self.max is not None and self.min > self.max:
                raise Refusal(f"{what} {name}: min is above max.")
        if self.type == "choice" and (not self.of or not all(isinstance(word, str) and CHOICE_TEXT.match(word) for word in self.of)):
            raise Refusal(f"{what} {name}: a choice needs `of`, a list of plain words.")

    def smt_value(self, value):
        if self.type == "int":
            return str(value) if value >= 0 else f"(- {-value})"
        if self.type == "bool":
            return "true" if value else "false"
        return '"' + value + '"'

    def lean_value(self, value):
        if self.type == "int":
            return f"({value} : Int)"
        if self.type == "bool":
            return "true" if value else "false"
        return '"' + value + '"'

    def domain(self, name=None):
        """The solver's text for "this value is in its stated range", or None."""
        name = name or self.name
        if self.type == "int":
            parts = ([f"(>= {name} {self.smt_value(self.min)})"] if self.min is not None else []) + ([f"(<= {name} {self.smt_value(self.max)})"] if self.max is not None else [])
            return None if not parts else parts[0] if len(parts) == 1 else "(and " + " ".join(parts) + ")"
        if self.type == "choice":
            parts = [f'(= {name} "{word}")' for word in self.of]
            return parts[0] if len(parts) == 1 else "(or " + " ".join(parts) + ")"
        return None

    def from_solver(self, form):
        if self.type == "int":
            if isinstance(form, list) and len(form) == 2 and form[0] == "-":
                return -int(form[1])
            return int(form)
        if self.type == "bool":
            return form == "true"
        return form[1:-1]

    def from_code(self, value, where):
        """A value the real code gave, checked to be of this field's type."""
        good = (
            (self.type == "int" and isinstance(value, int) and not isinstance(value, bool))
            or (self.type == "bool" and isinstance(value, bool))
            or (self.type == "choice" and isinstance(value, str) and bool(CHOICE_TEXT.match(value)))
        )
        if not good:
            raise Refusal(f"{where}: the code gave {self.name} = {value!r}, which is not {'a whole number' if self.type == 'int' else 'true or false' if self.type == 'bool' else 'a plain word'}.")
        return value

    def says(self):
        if self.type == "bool":
            return f"{self.name} true or false"
        if self.type == "choice":
            return f"{self.name} one of " + ", ".join(self.of)
        if self.min is not None and self.max is not None:
            return f"{self.name} from {self.min} to {self.max}"
        if self.min is not None:
            return f"{self.name} from {self.min} up"
        if self.max is not None:
            return f"{self.name} up to {self.max}"
        return f"{self.name} any whole number"

    def edges(self, numbers):
        """The values most likely to show a difference: the ends of the range and every number the model names."""
        if self.type == "bool":
            return [False, True]
        if self.type == "choice":
            return list(self.of)
        low = self.min if self.min is not None else (self.max - 2000 if self.max is not None else -1000)
        high = self.max if self.max is not None else low + 2000
        near = {low, low + 1, high - 1, high, -1, 0, 1}
        for number in numbers:
            near.update((number - 1, number, number + 1, -number))
        return sorted(value for value in near if low <= value <= high)

    def any(self, rng):
        if self.type == "bool":
            return rng.random() < 0.5
        if self.type == "choice":
            return rng.choice(self.of)
        low = self.min if self.min is not None else (self.max - 2000 if self.max is not None else -1000)
        high = self.max if self.max is not None else low + 2000
        return rng.randint(low, high)


def fields(spec, what):
    if not isinstance(spec, dict) or not spec:
        raise Refusal(f"case.json needs {what}: a name and a type for each.")
    return {name: Field(name, one, what) for name, one in spec.items()}


def lean_words(text):
    """The words of a Lean file, without its comments and its quoted text."""
    out, at, depth = [], 0, 0
    while at < len(text):
        if text.startswith("/-", at):
            depth, at = depth + 1, at + 2
        elif depth and text.startswith("-/", at):
            depth, at = depth - 1, at + 2
        elif depth:
            at += 1
        elif text.startswith("--", at):
            at = text.find("\n", at) if "\n" in text[at:] else len(text)
        elif text[at] == '"':
            at += 1
            while at < len(text) and text[at] != '"':
                at += 2 if text[at] == "\\" else 1
            at += 1
        else:
            out.append(text[at])
            at += 1
    return re.findall(r"#?[A-Za-z_][A-Za-z0-9_']*", "".join(out))


class Case:
    """One piece of code, its model, and how to run the real thing: a folder with case.json."""

    def __init__(self, folder, rule_only=False):
        self.folder = folder
        data = read_json(os.path.join(folder, "case.json"), f"{folder}/case.json")
        piece = data.get("piece") or {}
        if piece.get("target_kind") not in KINDS_OF_TARGET or not isinstance(piece.get("target_name"), str) or not piece["target_name"].strip():
            raise Refusal("case.json needs piece: {target_kind: function, route, table or policy, target_name}.")
        self.piece = {key: piece[key] for key in ("target_kind", "target_name", "path", "code_node_id") if piece.get(key)}
        self.sequence = data.get("kind") == "sequence"
        if data.get("kind") not in (None, "single", "sequence"):
            raise Refusal("case.json: kind is single or sequence.")
        self.inputs = fields(data.get("inputs"), "inputs")
        if self.sequence:
            self.state = fields(data.get("state"), "state")
            self.outputs = {"next_" + name: field for name, field in self.state.items()}
            self.given = {**self.state, **self.inputs}
        else:
            self.state = {}
            self.outputs = fields(data.get("outputs"), "outputs")
            self.given = dict(self.inputs)
        clash = (set(self.state) & set(self.inputs)) | (set(self.outputs) & set(self.given))
        if clash:
            raise Refusal(f"case.json uses one name twice: {', '.join(sorted(clash))}.")
        self.rule = self.text(data, "rule")
        self.assume = self.text(data, "assume")
        if rule_only:  # the examples need only what the rule is about, before there is a model or a runner
            return
        self.runner = data.get("runner")
        if not isinstance(self.runner, list) or not self.runner or not all(isinstance(part, str) for part in self.runner):
            raise Refusal("case.json needs runner: the command that runs the real code, as a list of words.")
        files = data.get("files")
        if not isinstance(files, list) or not files:
            raise Refusal("case.json needs files: the files of the real code this piece is about.")
        parts, self.file_hashes = [], []
        for path in files:
            try:
                # Recorded as git writes paths, so a path noted on Windows matches everywhere.
                self.file_hashes.append({"path": path.replace("\\", "/"), "sha256": file_sha256(path)})
                parts.append(self.file_hashes[-1]["path"] + ":" + self.file_hashes[-1]["sha256"])
            except OSError as error:
                raise Refusal(f"case.json names a file that could not be read: {path} ({error}). Run this from the repository's top folder.")
        self.fingerprint = fingerprint(*parts)
        self.files = files
        self.init = self.text(data, "init")
        supporting = data.get("supporting") or []
        if not isinstance(supporting, list) or not all(isinstance(one, str) and one.strip() for one in supporting):
            raise Refusal("case.json: supporting is a list of facts in the solver's language.")
        self.supporting = supporting
        for text in [self.rule, self.assume, self.init] + supporting:
            if text and len(smt_forms(text)) != 1:
                raise Refusal(f"case.json: each of rule, assume, init and supporting is one expression. This is not: {text[:80]}")
        self.lean = data.get("lean")
        self.model_text, self.numbers = None, set()
        if self.lean is not None:
            self.read_lean()
        else:
            self.read_model(data.get("model") or "model.smt2")
        if not self.lean and not self.rule:
            raise Refusal("case.json needs rule: the rule in the solver's language, over the names of the inputs and outputs.")
        if self.sequence and not self.lean and not self.init:
            raise Refusal("case.json needs init for a sequence: what is true of the state at the start.")
        self.seed = fingerprint(self.fingerprint, json.dumps(data, sort_keys=True), self.model_text or "", self.lean_model if self.lean else "")

    @staticmethod
    def text(data, key):
        value = data.get(key)
        if value is not None and (not isinstance(value, str) or not value.strip()):
            raise Refusal(f"case.json: {key} must be text.")
        return value

    def read_model(self, name):
        try:
            with open(os.path.join(self.folder, name), encoding="utf-8") as file:
                self.model_text = file.read()
        except OSError as error:
            raise Refusal(f"The model could not be read: {error}")
        defined = {}
        for form in smt_forms(self.model_text):
            # Only definitions: a model that could state a fact could state a
            # false one, and every rule holds once something false is assumed.
            if not isinstance(form, list) or not form or form[0] not in MODEL_FORMS:
                raise Refusal(f"The model may hold only definitions ({', '.join(MODEL_FORMS)}). It holds: {form[0] if isinstance(form, list) and form else form}")
            if form[0] == "define-fun":
                if len(form) != 5 or not isinstance(form[1], str) or not isinstance(form[2], list):
                    raise Refusal(f"A definition in the model is not whole: {form[1] if len(form) > 1 else ''}")
                if form[1] in self.given or form[1] in defined:
                    raise Refusal(f"The model defines {form[1]}, a name already taken.")
                defined[form[1]] = form
        for name, field in self.outputs.items():
            form = defined.get(name)
            if form is None or form[2] or form[3] != SMT_TYPE[field.type]:
                raise Refusal(f"The model must define {name} with no arguments, as {SMT_TYPE[field.type]}: (define-fun {name} () {SMT_TYPE[field.type]} ...)")
        self.defined = list(defined)
        self.numbers = {int(token) for token in smt_tokens(self.model_text) if token.isdigit() and len(token) < 16}

    def read_lean(self):
        lean = self.lean
        if not isinstance(lean, dict) or not isinstance(lean.get("statement"), str) or not lean["statement"].strip():
            raise Refusal("case.json: lean needs statement, the rule as a Lean proposition.")
        calls = lean.get("outputs")
        if not isinstance(calls, dict) or set(calls) != set(self.outputs):
            raise Refusal(f"case.json: lean.outputs needs one Lean expression for each of: {', '.join(self.outputs)}.")
        for name, call in calls.items():
            for hole in re.findall(r"\{(\w+)\}", call):
                if hole not in self.given:
                    raise Refusal(f"case.json: lean.outputs.{name} uses {{{hole}}}, which is not an input{' or a part of the state' if self.sequence else ''}.")
        self.lean_files = {}
        for name, must_import in (("Model.lean", None), ("Proof.lean", "Goal")):
            try:
                with open(os.path.join(self.folder, name), encoding="utf-8") as file:
                    text = file.read()
            except OSError as error:
                raise Refusal(f"{name} could not be read: {error}")
            words = lean_words(text)
            refused = sorted(set(words) & LEAN_REFUSED | {word for word in words if word.startswith("#")})
            if refused:
                raise Refusal(f"{name} uses {', '.join(refused)}, which this check does not allow: it could change what the rule's words mean, or leave a step unproved.")
            imports = re.findall(r"^\s*import\s+(\S+)", text, re.M)
            for module in imports:
                if module != must_import and not re.match(r"(Init|Std)(\.|\Z)", module):
                    raise Refusal(f"{name} imports {module}. Only Lean's own Init and Std{' and Goal' if must_import else ''} may be imported.")
            if must_import and must_import not in imports:
                raise Refusal(f"{name} must start with: import {must_import}")
            self.lean_files[name] = text
        self.lean_model = self.lean_files["Model.lean"] + self.lean_files["Proof.lean"] + lean["statement"]
        self.numbers = {int(number) for number in re.findall(r"(?<![\w.])\d{1,15}(?![\w.])", self.lean_files["Model.lean"])}

    def declare(self, names=None):
        return [f"(declare-const {name} {SMT_TYPE[field.type]})" for name, field in (names or self.given).items()]

    def in_range(self, names):
        return [f"(assert {field.domain()})" for field in names.values() if field.domain()]

    def ranges(self):
        return "; ".join(field.says() for field in self.inputs.values())


def generate(case, count):
    """`count` rows of inputs, chosen here and the same on every run for the same case."""
    import random

    rng = random.Random(case.seed)
    edges = {name: field.edges(case.numbers) for name, field in case.inputs.items()}
    rows = []
    for name, values in edges.items():  # every edge of every input, at least once
        for value in values:
            row = {other: field.any(rng) for other, field in case.inputs.items()}
            row[name] = value
            rows.append(row)
    while len(rows) < count:
        rows.append({name: rng.choice(edges[name]) if rng.random() < 0.5 else field.any(rng) for name, field in case.inputs.items()})
    return rows[: max(count, 1)]


def run_code(case, lines):
    """One answer from the real code for each line, through the case's runner."""
    try:
        done = subprocess.run(case.runner, input="".join(json.dumps(line) + "\n" for line in lines), capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=1800)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise Refusal(f"The runner could not be run: {error}")
    if done.returncode:
        raise Refusal(f"The runner stopped with an error:\n{done.stderr.strip()[-600:]}")
    try:
        answers = [json.loads(line) for line in done.stdout.splitlines() if line.strip()]
    except ValueError as error:
        raise Refusal(f"The runner printed something that is not JSON: {error}")
    if len(answers) != len(lines) or not all(isinstance(answer, dict) for answer in answers):
        raise Refusal(f"The runner was given {len(lines)} line(s) and printed {len(answers)}. It must print one JSON object for each.")
    return answers


class Checker:
    """The solver, asked many questions in one file."""

    def __init__(self, path, keep_in):
        self.path, self.keep_in, self.asked = path, keep_in, 0

    def run(self, head, questions, name, seconds=30):
        """One list of answers per question: its lines are sent between a push and a pop."""
        file = os.path.join(self.keep_in, name + ".smt2")
        lines = ["(set-logic ALL)", "(set-option :produce-models true)"] + head
        for question in questions:
            lines += ["(push 1)"] + question + ["(pop 1)", '(echo "next")']
        with open(file, "w", encoding="utf-8") as out:
            out.write("\n".join(lines) + "\n")
        try:
            done = subprocess.run([self.path, "--lang=smt2", "--incremental", f"--tlimit-per={seconds * 1000}", file], capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=seconds * len(questions) + 120)
        except subprocess.TimeoutExpired:
            raise Refusal(f"The solver ran out of time on {file}.")
        self.asked += len(questions)
        # Asking for the values after "no such input" is refused by the solver; that is the expected answer, not a fault.
        printed = re.sub(r'\(error "cannot get value unless after a SAT or UNKNOWN response\."\)', "", done.stdout)
        if "(error" in printed or (done.returncode and not printed.strip()):
            message = re.search(r'\(error\s+"((?:[^"]|"")*)"', printed)
            raise Refusal(f"The solver could not read {file}: {(message.group(1) if message else done.stderr.strip() or done.stdout.strip())[:500]}")
        answers, current = [], []
        for form in smt_forms(printed):
            if form in ("next", '"next"'):
                answers.append(current)
                current = []
            else:
                current.append(form)
        if len(answers) != len(questions):
            raise Refusal(f"The solver stopped part way through {file}.")
        return answers


def values_of(form, known):
    """A get-value answer as a plain dictionary."""
    return {pair[0]: known[pair[0]].from_solver(pair[1]) for pair in form if pair[0] in known}


def equal_to(row, known, rename=None):
    return [f"(assert (= {(rename or {}).get(name, name)} {known[name].smt_value(value)}))" for name, value in row.items() if name in known]


def model_answers_smt(case, checker, rows):
    names = " ".join(case.outputs)
    questions = [equal_to(row, case.given) + ["(check-sat)", f"(get-value ({names}))"] for row in rows]
    answers = checker.run(case.declare() + [case.model_text], questions, "compare")
    out = []
    for answer in answers:
        if not answer or answer[0] != "sat" or len(answer) < 2:
            raise Refusal("The model gave no answer for an input. Each output must be defined for every input.")
        out.append(values_of(answer[1], case.outputs))
    return out


def lean_home():
    given = os.environ.get("FLASHTEAMS_LEAN")
    home = given or os.path.join(prove_dir(), "tools", "lean-" + PINS["lean"]["version"])
    name = "lean.exe" if platform.system() == "Windows" else "lean"
    return home if os.path.isfile(os.path.join(home, "bin", name)) else None


def lean_run(home, folder, arguments, tool="lean", seconds=900):
    suffix = ".exe" if platform.system() == "Windows" else ""
    env = dict(os.environ, LEAN_PATH=folder, PATH=os.path.join(home, "bin") + os.pathsep + os.environ.get("PATH", ""))
    try:
        return subprocess.run([os.path.join(home, "bin", tool + suffix)] + arguments, cwd=folder, env=env, capture_output=True, text=True, encoding="utf-8", errors="replace", timeout=seconds)
    except subprocess.TimeoutExpired:
        raise Refusal(f"Lean ran out of time ({seconds} seconds) on {' '.join(arguments)}.")


def lean_build(case, home, folder):
    """Model.lean, then the goal this program writes, in `folder`. The proof is built later."""
    os.makedirs(folder, exist_ok=True)
    goal = "import Model\n\n/-- The rule, as case.json states it. Written by flashteams-prove, never by the agent. -/\ndef Goal : Prop :=\n  " + case.lean["statement"].strip().replace("\n", "\n  ") + "\n"
    for name, text in (("Model.lean", case.lean_files["Model.lean"]), ("Goal.lean", goal)):
        with open(os.path.join(folder, name), "w", encoding="utf-8") as out:
            out.write(text)
        done = lean_run(home, folder, ["-o", name[:-5] + ".olean", name])
        if done.returncode:
            raise Refusal(f"Lean did not accept {name}:\n{(done.stdout + done.stderr).strip()[:1200]}")


def model_answers_lean(case, home, folder, rows):
    lines = ["import Model"]
    for row in rows:
        parts = []
        for name in case.outputs:
            call = re.sub(r"\{(\w+)\}", lambda hole: case.given[hole.group(1)].lean_value(row[hole.group(1)]), case.lean["outputs"][name])
            parts.append(f"toString ({call})")
        lines.append('#eval IO.println (String.intercalate "\\t" [' + ", ".join(parts) + "])")
    with open(os.path.join(folder, "Compare.lean"), "w", encoding="utf-8") as out:
        out.write("\n".join(lines) + "\n")
    done = lean_run(home, folder, ["Compare.lean"])
    printed = done.stdout.splitlines()
    if done.returncode or len(printed) != len(rows):
        raise Refusal(f"Lean could not run the model on the generated inputs:\n{(done.stdout[-600:] + done.stderr).strip()[:1200]}")
    out = []
    for line in printed:
        row = {}
        for (name, field), text in zip(case.outputs.items(), line.split("\t")):
            row[name] = int(text) if field.type == "int" else text == "true" if field.type == "bool" else text
        out.append(row)
    return out


def lean_proof(case, home, folder):
    """None when Lean accepts the proof of the goal with nothing left unproved, else why not."""
    with open(os.path.join(folder, "Proof.lean"), "w", encoding="utf-8") as out:
        out.write(case.lean_files["Proof.lean"])
    done = lean_run(home, folder, ["-o", "Proof.olean", "Proof.lean"])
    if done.returncode:
        return "Lean did not accept the proof: " + (done.stdout + done.stderr).strip()[:900]
    with open(os.path.join(folder, "Check.lean"), "w", encoding="utf-8") as out:
        out.write("import Proof\n\nexample : Goal := rule_holds\n#print axioms rule_holds\n")
    done = lean_run(home, folder, ["Check.lean"])
    if done.returncode:
        return "rule_holds in Proof.lean does not prove the goal: " + (done.stdout + done.stderr).strip()[:900]
    named = re.search(r"depends on axioms:\s*\[([^\]]*)\]", done.stdout)
    used = {name.strip() for name in named.group(1).split(",")} if named else set()
    if not named and "does not depend on any axioms" not in done.stdout:
        return "Lean did not say what the proof rests on."
    if used - LEAN_AXIOMS:
        return "The proof rests on something unproved: " + ", ".join(sorted(used - LEAN_AXIOMS))
    suffix = ".exe" if platform.system() == "Windows" else ""
    if os.path.isfile(os.path.join(home, "bin", "leanchecker" + suffix)):
        done = lean_run(home, folder, ["Proof"], tool="leanchecker")
        if done.returncode:
            return "Lean's second checker did not accept the proof: " + (done.stdout + done.stderr).strip()[:600]
    return None


def show(row):
    return ", ".join(f"{name} = {json.dumps(value)}" for name, value in row.items())


def differs(case, given, real, modelled):
    for name in case.outputs:
        if real[name] != modelled[name]:
            return {"given": given, "name": name, "code": real[name], "model": modelled[name]}
    return None


def replay(case, checker, tries):
    """Each list of actions run on the real code: (start, states, the first state that breaks the rule or None)."""
    answers = run_code(case, [{"actions": actions} for actions in tries])
    read = []
    for answer in answers:
        start = {name: field.from_code((answer.get("start") or {}).get(name), "The start") for name, field in case.state.items()}
        states = [{name: field.from_code((one or {}).get(name), "A replay") for name, field in case.state.items()} for one in answer.get("states") or []]
        read.append((start, states))
    flat = [state for _start, states in read for state in states]
    checks = iter(checker.run(case.declare(case.state), [equal_to(state, case.state) + [f"(assert (not {case.rule}))", "(check-sat)"] for state in flat], "replay") if flat else [])
    out = []
    for start, states in read:
        broke = [bool(answer) and answer[0] == "sat" for answer in (next(checks) for _ in states)]
        out.append((start, states, broke.index(True) if True in broke else None))
    return out


def shown_break(case, checker, actions, found_by):
    """The break as a sentence, after taking out every action the real code does not need to show it. None if the code does not break."""
    start, states, at = replay(case, checker, [actions])[0]
    if at is None:
        return None
    actions = actions[: at + 1]
    while len(actions) > 1:
        shorter = [actions[:i] + actions[i + 1 :] for i in range(len(actions))]
        still = next((i for i, (_start, _states, broke) in enumerate(replay(case, checker, shorter)) if broke is not None), None)
        if still is None:
            break
        actions = shorter[still]
        actions = actions[: replay(case, checker, [actions])[0][2] + 1]
    start, states, at = replay(case, checker, [actions])[0]
    return f"Starting from {show(start)}, these actions in order: " + "; then ".join(show(action) for action in actions) + f". The code then held {show(states[at])}. {found_by}"


def judge_case(case, args, out):
    piece = {**case.piece, "fingerprint": case.fingerprint, "files": case.file_hashes}

    def waits(name, note=None):
        return {**piece, "result": "not_settled", "waits_on": {"kind": "expression", "name": name}, **({"note": note} if note else {})}

    safe = re.sub(r"[^A-Za-z0-9_.-]+", "-", case.piece["target_name"])[:60] + "-" + case.fingerprint[:8]
    work = os.path.join(out, "cases", safe)
    os.makedirs(work, exist_ok=True)
    checker, home, build = None, None, os.path.join(work, "lean")
    if case.rule or not case.lean:
        path = cvc5_path()
        if not path:
            raise Refusal("The cvc5 solver is not installed. Run: python3 flashteams-prove.py setup", 2)
        checker = Checker(path, work)
    if case.lean:
        home = lean_home()
        if not home:
            raise Refusal("Lean is not installed. Run: python3 flashteams-prove.py setup --lean", 2)
        lean_build(case, home, build)

    # 1. The real code and the model, on inputs chosen here.
    if case.sequence:
        actions = generate(case, args.runs * args.length)
        runs = [actions[at : at + args.length] for at in range(0, len(actions), args.length)]
        answers = run_code(case, [{"actions": run} for run in runs])
        rows, real, trail, starts = [], [], [], []
        for number, (run, answer) in enumerate(zip(runs, answers)):
            where = f"Sequence {number + 1}"
            states = answer.get("states")
            if not isinstance(answer.get("start"), dict) or not isinstance(states, list) or len(states) != len(run):
                raise Refusal(f"{where}: the runner must print start, the state before any action, and states, the state after each action.")
            before = {name: field.from_code(answer["start"].get(name), where) for name, field in case.state.items()}
            starts.append(before)
            for step, (action, state) in enumerate(zip(run, states)):
                after = {name: field.from_code((state or {}).get(name), where) for name, field in case.state.items()}
                rows.append({**before, **action})
                real.append({"next_" + name: value for name, value in after.items()})
                trail.append((number, step))
                before = after
        start = starts[0]
        compared = f"{len(rows):,} steps of {len(runs):,} generated sequences"
    else:
        rows = generate(case, args.inputs)
        answers = run_code(case, rows)
        real = [{name: field.from_code(answer.get(name), "Input " + show(row)) for name, field in case.outputs.items()} for row, answer in zip(rows, answers)]
        compared = f"{len(rows):,} generated inputs"
    modelled = model_answers_lean(case, home, build, rows) if case.lean else model_answers_smt(case, checker, rows)
    piece["work"] = work
    gaps = [i for i in range(len(rows)) if differs(case, rows[i], real[i], modelled[i])]
    chart = next((name for name, field in case.outputs.items() if field.type == "int"), None)
    kept = gaps[:50] + [i for i in range(len(rows)) if i not in set(gaps[:50])][: 400 - len(gaps[:50])]
    with open(os.path.join(work, "compared.json"), "w", encoding="utf-8") as file:
        json.dump(
            {
                "compared": len(rows),
                "differences": len(gaps),
                "unit": "steps" if case.sequence else "inputs",
                "chart": chart,
                "label": (chart[5:] + " after the action" if case.sequence else chart) if chart else None,
                "rows": [{**rows[i], **{f"code: {name}": real[i][name] for name in case.outputs}, **{f"model: {name}": modelled[i][name] for name in case.outputs}, "differs": i in set(gaps)} for i in sorted(kept)],
            },
            file,
        )
    for given, one_real, one_model in zip(rows, real, modelled):
        gap = differs(case, given, one_real, one_model)
        if gap:
            note = f"With {show(given)}, the code gave {gap['name']} = {json.dumps(gap['code'])} and the model gave {json.dumps(gap['model'])}."
            return {**waits("the model: it does not match the code", note), "disagreement": gap}
    agreed = f" The model agreed with the code on {compared}."

    # 2. Does anything the real code just did break the rule?
    if case.rule:
        seen = case.state if case.sequence else {**case.inputs, **case.outputs}
        head = case.declare(seen)
        tail = ([f"(assert {case.assume})"] if case.assume and not case.sequence else []) + [f"(assert (not {case.rule}))", "(check-sat)"]
        if case.sequence:
            facts = [{name[5:]: value for name, value in one.items()} for one in real]
        else:
            facts = [{**row, **one} for row, one in zip(rows, real)]
        broke = next((i for i, answer in enumerate(checker.run(head, [equal_to(fact, seen) + tail for fact in facts], "rule-on-the-code")) if answer and answer[0] == "sat"), None)
        if broke is not None:
            if case.sequence:
                number, step = trail[broke]
                said = shown_break(case, checker, runs[number][: step + 1], "Seen by running the code itself.")
            else:
                said = f"With {show(rows[broke])}, the code gave {show(real[broke])}. Seen by running the code itself."
            if said:
                return {**piece, "result": "disproved", "method": "real_code_run", "breaking_input": said, "seen": True}
            return waits("the runner: the code did not do the same thing twice", "A sequence broke the rule in one run and not when run again. The runner must start the code fresh for every line.")

    # 3. A written proof, checked by Lean.
    if case.lean:
        problem = lean_proof(case, home, build)
        if problem:
            return waits("the written proof: Lean did not accept it", problem)
        version = PINS["lean"]["version"]
        return {**piece, "result": "holds", "method": "written_proof", "reach": f"Holds for a model of the code, by a written proof that Lean {version} checked and its second checker replayed. The rule as Lean read it is in Goal.lean." + agreed}

    # 4. The solver, on the model.
    if case.sequence:
        return settle_sequence(case, checker, piece, waits, agreed, start, args)
    return settle_single(case, checker, piece, waits, agreed)


def settle_single(case, checker, piece, waits, agreed):
    head = case.declare() + case.in_range(case.inputs) + [case.model_text] + ([f"(assert {case.assume})"] if case.assume else [])
    names = " ".join(list(case.inputs) + list(case.outputs))
    possible, answer = checker.run(head, [["(check-sat)"], [f"(assert (not {case.rule}))", "(check-sat)", f"(get-value ({names}))"]], "rule")
    if not possible or possible[0] != "sat":
        return waits("the conditions: no input meets the stated ranges and assumptions, so the rule would say nothing")
    verdict = answer[0] if answer else ""
    if verdict == "unsat":
        return {**piece, "result": "holds", "method": "solver", "reach": f"Holds in a model of the code, for every input in the stated ranges ({case.ranges()})." + agreed}
    if verdict != "sat" or len(answer) < 2:
        return waits("the solver could not decide; a written proof can settle it")
    found = values_of(answer[1], {**case.inputs, **case.outputs})
    given = {name: found[name] for name in case.inputs}
    real = run_code(case, [given])[0]
    real = {name: field.from_code(real.get(name), "The solver's input") for name, field in case.outputs.items()}
    seen = {**case.inputs, **case.outputs}
    again = checker.run(case.declare(seen), [equal_to({**given, **real}, seen) + ([f"(assert {case.assume})"] if case.assume else []) + [f"(assert (not {case.rule}))", "(check-sat)"]], "break-on-the-code")[0]
    if again and again[0] == "sat":
        return {**piece, "result": "disproved", "method": "real_code_run", "breaking_input": f"With {show(given)}, the code gave {show(real)}. Found by the solver, then seen by running the code itself.", "seen": True}
    return waits("the model: it does not match the code", f"The solver found a break in the model at {show(given)}, where the code gave {show(real)} and does not break the rule.")


def settle_sequence(case, checker, piece, waits, agreed, start, args):
    state = list(case.state)
    params = " ".join(f"({name} {SMT_TYPE[field.type]})" for name, field in case.state.items())
    kept = [case.rule] + case.supporting + [field.domain() for field in case.state.values() if field.domain()]
    define = [f"(define-fun ft_rule ({params}) Bool {case.rule})", f"(define-fun ft_kept ({params}) Bool (and {' '.join(kept)} true))"]
    now, after = " ".join(state), " ".join("next_" + name for name in state)
    head = case.declare()
    at_start = [f"(assert {case.init})"]
    step = case.in_range(case.inputs) + ([f"(assert {case.assume})"] if case.assume else []) + [f"(assert (ft_kept {now}))"]
    begins, first, possible, carries = checker.run(
        head + define + [case.model_text],
        [
            at_start + ["(check-sat)"],
            at_start + [f"(assert (not (ft_kept {now})))", "(check-sat)", f"(get-value ({now}))"],
            step + ["(check-sat)"],
            step + [f"(assert (not (ft_kept {after})))", "(check-sat)", f"(get-value ({' '.join(case.given)}))"],
        ],
        "rule",
    )
    if not begins or begins[0] != "sat":
        return waits("the conditions: no state meets init, so the rule would say nothing")
    here = checker.run(case.declare(case.state) + define, [equal_to(start, case.state) + [f"(assert (not {case.init}))", "(check-sat)"]], "start-on-the-code")[0]
    if not here or here[0] != "unsat":
        return waits("the model: the code starts outside init", f"The code starts at {show(start)}, which init does not allow.")
    if first and first[0] == "unsat" and possible and possible[0] == "sat" and carries and carries[0] == "unsat":
        facts = f" It rests on {len(case.supporting)} supporting fact(s), each checked the same way." if case.supporting else ""
        return {**piece, "result": "holds", "method": "solver", "reach": f"Holds in a model of the code after any number of actions in any order ({case.ranges()}): it is true at the start, and no single action can make it false." + facts + agreed}

    # Not carried by one step. Look for a real sequence from the code's own start that breaks it.
    lines = list(define)
    lines += [f"(declare-const {name}__0 {SMT_TYPE[field.type]})" for name, field in case.state.items()] + equal_to(start, case.state, {name: name + "__0" for name in state})
    for k in range(args.steps):
        rename = {name: f"{name}__{k}" for name in list(case.given) + case.defined}
        copy = lambda text: " ".join(rename.get(token, token) for token in smt_tokens(text))  # noqa: E731
        lines += [f"(declare-const {name}__{k} {SMT_TYPE[field.type]})" for name, field in case.inputs.items()]
        lines += [copy(line) for line in case.in_range(case.inputs) + ([f"(assert {case.assume})"] if case.assume else [])]
        lines += [form for form in split_forms(case.model_text) if not form.startswith("(define-fun")] if k == 0 else []
        lines += [copy(form) for form in split_forms(case.model_text) if form.startswith("(define-fun")]
        lines += [f"(declare-const {name}__{k + 1} {SMT_TYPE[field.type]})" for name, field in case.state.items()]
        lines += [f"(assert (= {name}__{k + 1} next_{name}__{k}))" for name in state]
    broken = [f"(not (ft_rule {' '.join(f'{name}__{k}' for name in state)}))" for k in range(1, args.steps + 1)]
    wanted = " ".join([f"{name}__{k}" for k in range(args.steps) for name in case.inputs] + [f"(ft_rule {' '.join(f'{name}__{k}' for name in state)})" for k in range(1, args.steps + 1)])
    found = checker.run(lines, [[f"(assert (or {' '.join(broken)} false))", "(check-sat)", f"(get-value ({wanted}))"]], "sequences", seconds=120)[0]
    if found and found[0] == "sat" and len(found) > 1:
        got = found[1]
        count = len(case.inputs)
        length = next(k for k in range(args.steps) if got[args.steps * count + k][1] == "false") + 1
        actions = [{name: field.from_solver(got[k * count + i][1]) for i, (name, field) in enumerate(case.inputs.items())} for k in range(length)]
        said = shown_break(case, checker, actions, "Found by the solver, then seen by running the code itself.")
        if said:
            return {**piece, "result": "disproved", "method": "real_code_run", "breaking_input": said, "seen": True}
        return waits("the model: it does not match the code", "The solver found a breaking sequence in the model that does not break the rule on the code: " + "; then ".join(show(action) for action in actions) + ".")
    if first and first[0] == "sat" and len(first) > 1:
        return waits("the start: a state init allows breaks the rule or a supporting fact", f"Such a state: {show(values_of(first[1], case.state))}.")
    if carries and carries[0] == "sat" and len(carries) > 1:
        before = values_of(carries[1], case.given)
        return waits(
            "a supporting fact: the rule alone is not carried from one action to the next",
            f"The solver found no break within {args.steps} actions of the start. It did find a state the rule allows from which one action breaks it: {show(before)}. If the code can never reach that state, add the fact that rules it out to supporting.",
        )
    return waits("the solver could not decide; a written proof can settle it")


def split_forms(text):
    """The top-level forms of the solver's text, each as its own text."""
    forms, depth, current = [], 0, []
    for token in smt_tokens(text):
        current.append(token)
        depth += token == "("
        depth -= token == ")"
        if depth == 0:
            forms.append(" ".join(current).replace("( ", "(").replace(" )", ")"))
            current = []
    return forms


def model(args):
    os.makedirs(args.out, exist_ok=True)
    pieces = [judge_case(Case(folder), args, args.out) for folder in args.case]
    counts = {"holds": 0, "disproved": 0, "not_settled": 0}
    for piece in pieces:
        counts[piece["result"]] += 1
    summary = {
        "pieces": len(pieces),
        "counts": counts,
        "waits_on": tally(piece["waits_on"]["name"] for piece in pieces if piece["result"] == "not_settled"),
        "notes": {piece["target_name"]: piece["note"] for piece in pieces if piece.get("note")},
    }
    with open(os.path.join(args.out, "results.json"), "w", encoding="utf-8") as out:
        json.dump({"summary": summary, "pieces": pieces}, out, indent=1)
    print(json.dumps(summary, indent=1))
    print(f"\nEvery piece is in {os.path.join(args.out, 'results.json')}; what the solver and Lean were asked is in {os.path.join(args.out, 'cases')}.")
    return 0



# ---------------------------------------------------------------------------
# examples: what a rule allows and forbids, as cases a person can read.
#
# They come from the rule alone, before any code is checked, so a rule that
# says the wrong thing shows at approval and not after a confusing answer.

NEAR = (20, 200, 2000, 10**6, None)


def case_examples(case, checker, count):
    names = case.state if case.sequence else {**case.inputs, **case.outputs}
    ranged = case.state if case.sequence else case.inputs
    other = {name: name + "__b" for name in names}
    again = lambda text: " ".join(other.get(token, token) for token in smt_tokens(text))  # noqa: E731
    world = [f"(assert {field.domain()})" for field in ranged.values() if field.domain()]
    assumed = [f"(assert {case.assume})"] if case.assume and not case.sequence else []
    head = case.declare(names) + [f"(declare-const {other[name]} {SMT_TYPE[field.type]})" for name, field in names.items()]
    listed = " ".join(names)

    def near(limit, also=False):
        if limit is None:
            return []
        ints = [name for name, field in names.items() if field.type == "int"]
        return [f"(assert (and (<= (- {limit}) {n}) (<= {n} {limit})))" for name in ints for n in ([name, other[name]] if also else [name])]

    def first(questions_for):
        """The answer at the smallest numbers that have one."""
        answers = checker.run(head, [questions_for(limit) for limit in NEAR], "examples")
        return next((answer[1] for answer in answers if answer and answer[0] == "sat" and len(answer) > 1), None)

    found = []  # (case, "allowed" or "forbidden", the edge it shows or None, its pair's number or None)
    pairs = []

    def add(row, says, edge=None, pair=None):
        if pair is not None or not any(row == had and says == said for had, said, _edge, _pair in found):
            found.append((row, says, edge, pair))

    # The edges of the rule: a case it allows, and the same case with one value changed, which it forbids.
    for name, field in names.items():
        moves = [f"(= {other[name]} (+ {name} 1))", f"(= {other[name]} (- {name} 1))"] if field.type == "int" else [f"(not (= {other[name]} {name}))"]
        same = [f"(assert (= {other[n]} {n}))" for n in names if n != name]
        for moved in moves:
            both = world + assumed + [again(line) for line in world + assumed] + same + [f"(assert {moved})", f"(assert {case.rule})", f"(assert (not {again(case.rule)}))"]
            got = first(lambda limit: both + near(limit, True) + ["(check-sat)", f"(get-value ({listed} {' '.join(other.values())}))"])
            if not got:
                continue
            allowed = values_of(got, names)
            forbidden = {name_: names[name_].from_solver(pair[1]) for pair in got for name_ in names if pair[0] == other[name_]}
            if (allowed, forbidden) not in pairs:
                pairs.append((allowed, forbidden))
                add(allowed, "allowed", name, len(pairs))
                add(forbidden, "forbidden", name, len(pairs))

    # More of each, different from those already found, up to `count` a side.
    for says, wanted in (("allowed", f"(assert {case.rule})"), ("forbidden", f"(assert (not {case.rule}))")):
        for _ in range(count):
            if len({json.dumps(row, sort_keys=True) for row, said, _edge, _pair in found if said == says}) >= count:
                break
            differ = ["(assert (not (and " + " ".join(f"(= {n} {names[n].smt_value(v)})" for n, v in row.items()) + ")))" for row, said, _edge, _pair in found if said == says]
            got = first(lambda limit: world + assumed + differ + [wanted] + near(limit) + ["(check-sat)", f"(get-value ({listed}))"])
            if not got:
                break
            add(values_of(got, names), says)

    outside = None
    if assumed:
        got = first(lambda limit: world + [f"(assert (not {case.assume}))"] + near(limit) + ["(check-sat)", f"(get-value ({listed}))"])
        outside = values_of(got, names) if got else None
    sides = {said for _row, said, _edge, _pair in found}
    notes = []
    if "forbidden" not in sides:
        notes.append("The rule forbids nothing: every case in the stated ranges is allowed. It would hold for any code.")
    if "allowed" not in sides:
        notes.append("The rule allows nothing: no case in the stated ranges meets it. No code could follow it.")
    free = [name for name in names if not any(edge == name for _row, _said, edge, _pair in found)]
    if free and len(sides) == 2:
        notes.append(f"Changing {' or '.join(free)} alone never turns an allowed case into a forbidden one: the rule must hold whatever {'it is' if len(free) == 1 else 'they are'}.")
    return {
        "piece": case.piece["target_name"],
        "about": "the state after any number of actions" if case.sequence else "one call",
        "given": [] if case.sequence else list(case.inputs),
        "results": list(names) if case.sequence else list(case.outputs),
        "ranges": [field.says() for field in ranged.values()],
        "rule": case.rule,
        "assume": case.assume if assumed else None,
        "cases": [{"values": row, "says": says, **({"edge": edge, "pair": pair} if edge else {})} for row, says, edge, pair in found],
        "says_nothing_about": outside,
        "notes": notes,
    }


def policy_examples(rule, statuses):
    group = rule.group_column.replace("_id", "").replace("_", " ")
    cases = [{"case": f"A member of the row's {group} whose membership is {status}", "says": "allowed" if status in rule.allowed_statuses else "forbidden"} for status in statuses]
    if set(statuses) <= set(rule.allowed_statuses):
        cases.append({"case": f"A member of the row's {group} whose membership has any other status", "says": "forbidden"})
    cases.append({"case": f"A signed-in person with no membership in the row's {group}", "says": "forbidden"})
    own = "the row is about them" + (f" (by {', '.join(rule.own_columns)})" if rule.own_columns else "")
    cases.append({"case": f"A signed-in person with no membership in the row's {group}, when {own}", "says": "allowed" if rule.own_row else "forbidden"})
    cases.append({"case": f"Any signed-in person, when the row has no {group}", "says": "allowed" if rule.rows_without_group else "forbidden"})
    cases += [{"case": f"Any signed-in person, for rows where {condition}", "says": "allowed"} for condition in rule.rows_where]
    return {"piece": f"every table that has {rule.group_column}", "about": "who reads a row", "cases": cases, "notes": []}


def print_examples(one):
    print(f"\n{one['piece']}: {one['about']}")
    for line in one.get("ranges") or []:
        print(f"  {line}")
    if one.get("assume"):
        print(f"  only when {one['assume']}")
    for item in one["cases"]:
        what = item.get("case") or show(item["values"])
        print(f"  {item['says']:<10} {what}" + (f"   (pair {item['pair']}: only {item['edge']} differs)" if item.get("edge") else ""))
    if one.get("says_nothing_about"):
        print(f"  {'says nothing':<10} {show(one['says_nothing_about'])}")
    for note in one["notes"]:
        print(f"  NOTE: {note}")


def examples(args):
    if not args.case and not args.rule:
        raise Refusal("Give --case <folder> for code, or --rule rule.json for database read policies.")
    os.makedirs(args.out, exist_ok=True)
    out = []
    if args.rule:
        rule = Rule(read_json(args.rule, "rule.json"))
        statuses = Translator(rule, read_json(args.catalogue, "The catalogue"), None, None).statuses if args.catalogue else list(rule.allowed_statuses)
        out.append(policy_examples(rule, statuses))
    if args.case:
        path = cvc5_path()
        if not path:
            raise Refusal("The cvc5 solver is not installed. Run: python3 flashteams-prove.py setup", 2)
        work = os.path.join(args.out, "questions")
        os.makedirs(work, exist_ok=True)
        for folder in args.case:
            case = Case(folder, rule_only=True)
            if not case.rule:
                raise Refusal(f"{folder}/case.json has no rule in the solver's language, which the examples are made from.")
            out.append(case_examples(case, Checker(path, work), args.count))
    with open(os.path.join(args.out, "examples.json"), "w", encoding="utf-8") as file:
        json.dump(out, file, indent=1)
    for one in out:
        print_examples(one)
    print(f"\nThe same cases are in {os.path.join(args.out, 'examples.json')}.")
    return 0


# ---------------------------------------------------------------------------
# steps: the same results as the steps of an analysis a person can read.
#
# Each step is a few lines of Python that read one data file written beside
# it and show one table or one chart. An agent with analysis tools runs them
# in order; the answers are the ones already in results.json, and nothing
# here can change one.

SAID = {"holds": "holds", "disproved": "disproved", "not_settled": "not settled"}


def step(topic, title, finding, data, body):
    return {"topic": topic, "title": title, "finding": finding, "data": data, "body": body}


def steps(args):
    results = read_json(os.path.join(args.out, "results.json"), "results.json")
    pieces = results.get("pieces") or []
    made = []
    if args.examples:
        with open(args.examples, encoding="utf-8") as file:
            shown = json.load(file)
        for number, one in enumerate(shown, 1):
            rows = [{**(item.get("values") or {"case": item["case"]}), "the rule says": item["says"], "pair": f"{item['pair']}: only {item['edge']} differs" if item.get("edge") else ""} for item in one["cases"]]
            if one.get("says_nothing_about"):
                rows.append({**one["says_nothing_about"], "the rule says": "nothing (outside what it covers)", "pair": ""})
            allowed = sum(1 for item in one["cases"] if item["says"] == "allowed")
            finding = f"{allowed} cases the rule allows and {len(one['cases']) - allowed} it forbids, for {one['piece']}." + "".join(" " + note for note in one["notes"])
            body = f"examples_{number} = pd.DataFrame(data)\nallowed_{number} = int((examples_{number}['the rule says'] == 'allowed').sum())\nforbidden_{number} = int((examples_{number}['the rule says'] == 'forbidden').sum())\nprint(allowed_{number}, 'allowed,', forbidden_{number}, 'forbidden')\nexamples_{number}\n"
            made.append(step("The rule", f"What the rule allows and forbids: {one['piece']}", finding, rows, body))
    table = [
        {
            "piece": piece["target_name"],
            "answer": SAID[piece["result"]],
            "settled by": {"solver": "the solver", "written_proof": "a written proof, checked by Lean", "real_code_run": "running the code"}.get(piece.get("method"), ""),
            "what it says": piece.get("reach") or piece.get("breaking_input") or (piece["waits_on"]["name"] + (". " + piece["note"] if piece.get("note") else "")),
        }
        for piece in pieces
    ]
    counts = {key: sum(1 for piece in pieces if piece["result"] == key) for key in SAID}
    body = "pieces = pd.DataFrame(data)\nholds = int((pieces['answer'] == 'holds').sum())\ndisproved = int((pieces['answer'] == 'disproved').sum())\nnot_settled = int((pieces['answer'] == 'not settled').sum())\nprint(holds, 'hold,', disproved, 'disproved,', not_settled, 'not settled, of', len(pieces), 'pieces')\npieces\n"
    # What the analysis concludes, each as words and as a test over the steps' variables, so a rerun after a new check says when one stops holding.
    concluded = [{"says": f"{piece['target_name']} holds", "holds": f"(pieces.loc[pieces['piece'] == {piece['target_name']!r}, 'answer'] == 'holds').all()"} for piece in pieces if piece["result"] == "holds"]
    made.append(step("The answers", "Every piece and its answer", f"{counts['holds']} hold, {counts['disproved']} disproved, {counts['not_settled']} not settled, of {len(pieces)} pieces.", table, body))
    for number, piece in enumerate(pieces, 1):
        path = os.path.join(piece.get("work") or "", "compared.json")
        if not piece.get("work") or not os.path.isfile(path):
            continue
        with open(path, encoding="utf-8") as file:
            compared = json.load(file)
        name = compared["chart"]
        differ = sum(1 for row in compared["rows"] if row["differs"])
        finding = f"The code and the model gave the same answer on {compared['compared'] - compared['differences']:,} of {compared['compared']:,} generated {compared['unit']} for {piece['target_name']}."
        if compared["differences"]:
            finding += " They differ, so nothing is claimed for this piece."
        body = (
            f"compared_{number} = pd.DataFrame(data['rows'])\ntotal_{number} = data['compared']\nagreed_{number} = total_{number} - data['differences']\nprint(agreed_{number}, 'of', total_{number}, 'the same;', data['differences'], 'differ')\n"
            + (
                f"import matplotlib.pyplot as plt\nfig, ax = plt.subplots(figsize=(7, 5))\nsame = compared_{number}[~compared_{number}['differs']]\noff = compared_{number}[compared_{number}['differs']]\n"
                f"ax.scatter(same['code: {name}'], same['model: {name}'], s=14, label='the same answer')\n"
                f"if len(off):\n    ax.scatter(off['code: {name}'], off['model: {name}'], s=40, marker='x', label='different answers')\n"
                f"ax.set_xlabel('{compared.get('label') or name}, from the code')\nax.set_ylabel('{compared.get('label') or name}, from the model')\nax.set_title('The model against the code, input by input')\nax.legend()\nplt.show()\n"
                if name
                else f"compared_{number}.head(50)\n"
            )
        )
        if not compared["differences"]:
            concluded.append({"says": f"The model of {piece['target_name']} gives the same answers as the code", "holds": f"agreed_{number} == total_{number}"})
        made.append(step(piece["target_name"], "The model against the code", finding, {"rows": compared["rows"], "compared": compared["compared"], "differences": max(compared["differences"], differ)}, body))
    folder = os.path.abspath(os.path.join(args.out, "analysis"))
    if os.path.isdir(folder):
        shutil.rmtree(folder)
    os.makedirs(folder)
    for number, one in enumerate(made, 1):
        data = os.path.join(folder, f"{number:02d}.json")
        with open(data, "w", encoding="utf-8") as file:
            json.dump(one.pop("data"), file)
        one["code"] = f"import json\nimport pandas as pd\n\nwith open({data!r}, encoding='utf-8') as file:\n    data = json.load(file)\n" + one.pop("body")
        with open(os.path.join(folder, f"{number:02d}.py"), "w", encoding="utf-8") as file:
            file.write(one["code"])
        print(f"{number:02d}.py  [{one['topic']}] {one['title']}\n       {one['finding']}")
    with open(os.path.join(folder, "steps.json"), "w", encoding="utf-8") as file:
        json.dump({"steps": made, "conclusions": concluded}, file, indent=1)
    print(f"\n{len(made)} step(s) in {folder}: steps.json lists each with its topic, title, finding and code, and the conclusions to give with the answer. The analysis must be allowed to read that folder.")
    return 0



# ---------------------------------------------------------------------------
# folder and stale: where a check keeps its work, and which answers a change
# to the code has put out of date.


def folder(args):
    """A new work folder, in the one place Flash Console lets every analysis read."""
    name = re.sub(r"[^A-Za-z0-9_.-]+", "-", args.name or os.path.basename(os.getcwd()) or "check").strip("-.") or "check"
    import datetime

    made = os.path.join(prove_dir(), "runs", f"{name}-{datetime.datetime.now().strftime('%Y%m%d-%H%M%S')}")
    os.makedirs(made, exist_ok=True)
    print(made)
    return 0


def pieces_in(data):
    """The list of pieces, wherever a results file or a rule read from FlashTeams keeps it."""
    if isinstance(data, dict):
        for key in ("pieces", "piece_list"):
            if isinstance(data.get(key), list):
                return data[key]
        for value in data.values():
            found = pieces_in(value)
            if found is not None:
                return found
    return None


def stale(args):
    if args.send and sealed():
        raise Refusal(SEALED_SEND)
    pieces = pieces_in(read_json(args.pieces, args.pieces))
    if pieces is None:
        raise Refusal(f"{args.pieces} holds no pieces. Give results.json, or what `flashteams list_code_rules --rule_id <id>` answers.")
    current, changed, unknown = [], [], []
    for piece in pieces:
        files = piece.get("files") or []
        if not files:
            unknown.append(piece)
            continue
        differ = []
        for one in files:
            try:
                if file_sha256(one["path"]) != one["sha256"]:
                    differ.append(one["path"])
            except OSError:
                differ.append(one["path"] + " (not here any more)")
        (changed if differ else current).append((piece, differ) if differ else piece)
    report = {
        "current": len(current),
        "out_of_date": [{"piece": piece["target_name"], "answer": piece["result"], "changed": differ} for piece, differ in changed],
        "not_in_files": len(unknown),
    }
    print(json.dumps(report, indent=1))
    if unknown:
        print(f"\n{len(unknown)} piece(s) are not in files (database policies, for one): check them again to know whether they still stand.")
    if args.send and changed:
        if not args.rule_id:
            raise Refusal("--send needs --rule-id.")
        waiting = [
            {
                **{key: piece[key] for key in ("target_kind", "target_name", "path", "code_node_id", "fingerprint", "files") if piece.get(key)},
                "result": "not_settled",
                "waits_on": {"kind": "recheck", "name": ("changed since it was checked: " + ", ".join(differ))[:300]},
            }
            for piece, differ in changed
            if (piece.get("waits_on") or {}).get("kind") != "recheck"
        ]
        if waiting:
            record_pieces(waiting, args.rule_id, args.organization_id)
    return 4 if changed else 0


def main(argv=None):
    parser = argparse.ArgumentParser(prog="flashteams-prove.py", description="Check code against one written rule.")
    commands = parser.add_subparsers(dest="command", required=True)
    commands.add_parser("doctor", help="say what is installed").set_defaults(run=doctor)
    sub = commands.add_parser("setup", help="install the pinned solver and SQL parser, each checked against its checksum")
    sub.add_argument("--lean", action="store_true", help="also install Lean, for rules the solver cannot decide (860 MB download, 3 GB on disk)")
    sub.set_defaults(run=setup)
    sub = commands.add_parser("query", help="print the statement that reads the catalogue")
    sub.add_argument("--schema", action="append", help="a schema to read (default public); give it again for more")
    sub.add_argument("--role", default="authenticated", help="the database role signed-in people act as (default authenticated)")
    sub.set_defaults(run=query)
    sub = commands.add_parser("check", help="check every read policy against the rule")
    sub.add_argument("--rule", required=True)
    sub.add_argument("--catalogue", required=True)
    sub.add_argument("--out", required=True)
    sub.add_argument("--no-scratch", action="store_true", help="do not try breaks on a scratch PostgreSQL")
    sub.set_defaults(run=check)
    sub = commands.add_parser("model", help="check any code against the rule, through a model compared with the code itself")
    sub.add_argument("--case", action="append", required=True, help="a folder holding case.json; give it again for more pieces")
    sub.add_argument("--out", required=True)
    sub.add_argument("--inputs", type=int, default=2000, help="how many generated inputs the model and the code are compared on (default 2000)")
    sub.add_argument("--runs", type=int, default=200, help="for a sequence: how many generated sequences (default 200)")
    sub.add_argument("--length", type=int, default=12, help="for a sequence: actions in each (default 12)")
    sub.add_argument("--steps", type=int, default=6, help="for a sequence: how many actions deep the solver looks for a real break (default 6)")
    sub.set_defaults(run=model)
    sub = commands.add_parser("examples", help="what a rule allows and forbids, as cases a person can read, before anything is checked")
    sub.add_argument("--case", action="append", help="a folder holding case.json; only its rule, ranges and names are read")
    sub.add_argument("--rule", help="rule.json, for database read policies")
    sub.add_argument("--catalogue", help="with --rule: the catalogue, so every membership status is listed")
    sub.add_argument("--out", required=True)
    sub.add_argument("--count", type=int, default=3, help="at least this many cases on each side, when the rule has them (default 3)")
    sub.set_defaults(run=examples)
    sub = commands.add_parser("steps", help="the results as the steps of an analysis a person can read")
    sub.add_argument("--out", required=True, help="the folder check or model wrote results.json to")
    sub.add_argument("--examples", help="examples.json, to show what the rule allows and forbids first")
    sub.set_defaults(run=steps)
    sub = commands.add_parser("folder", help="make a work folder for a check and print its path")
    sub.add_argument("name", nargs="?", help="a name for it, such as the repository's (default: this folder's name)")
    sub.set_defaults(run=folder)
    sub = commands.add_parser("stale", help="say which answers a change to the code has put out of date")
    sub.add_argument("--pieces", required=True, help="results.json, or a file holding what `flashteams list_code_rules --rule_id <id>` answers")
    sub.add_argument("--send", action="store_true", help="mark each out-of-date piece in FlashTeams as waiting on a new check")
    sub.add_argument("--rule-id")
    sub.add_argument("--organization-id")
    sub.set_defaults(run=stale)
    sub = commands.add_parser("send", help="record the results in FlashTeams")
    sub.add_argument("--out", required=True)
    sub.add_argument("--rule-id", required=True)
    sub.add_argument("--organization-id")
    sub.add_argument("--unseen", action="store_true", help="also send breaks that were not seen on a real database")
    sub.set_defaults(run=send)
    args = parser.parse_args(argv)
    try:
        return args.run(args)
    except Refusal as refusal:
        print(str(refusal), file=sys.stderr)
        return refusal.code


if __name__ == "__main__":
    sys.exit(main())
