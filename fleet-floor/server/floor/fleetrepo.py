"""A fleet's one repository (#1014): `FLEET_REPO=owner/name` in its fleet.conf.

It replaced `repos.txt`, the work list a fleet definition used to carry, and
Scope with it (the per-member narrowing, `repos.d/<box>.txt`). Every reader of
a fleet's repository on the floor comes here, and reads it the way the CLI's
`fleet_repo_raw` does — the same parser, line for line (`value` is
`fleet_repo_value`), READ and never sourced: another fleet's fleet.conf is
data here, not code. The file is read as bytes and split at \\n alone; bytes
that are not UTF-8 decode to U+FFFD, which no repository contains, so they
come out invalid, as the CLI's byte-wise match does.

An invalid value names no repository: it is never handed to `gh` or staged.
`problem()` is the sentence the CLI's `fleet_repo_problem` says for the same
definition, so the floor and the CLI refuse one fleet the same way.
"""

import contextlib
import fcntl
import os
import re
import tempfile
import time

# The CLI's FLEET_REPO_RE; `valid` adds its not-only-dots name.
RE_REPO = re.compile(r"^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$")
_ASSIGN = re.compile(r"^[ \t]*(?:export[ \t]+)?FLEET_REPO=(.*)$", re.S)
_ONLY_DOTS = re.compile(r"^\.+$")
# What `[[:space:]]` is to the CLI's sed under LC_ALL=C (read_repo_list).
_C_SPACE = " \t\n\v\f\r"


def valid(v):
    """True when V is one owner/name repository (the CLI's fleet_repo_valid)."""
    return bool(v) and bool(RE_REPO.match(v)) and not _ONLY_DOTS.match(v.split("/", 1)[1])


def value(rhs):
    """What the shell would assign from `FLEET_REPO=RHS`, as far as a
    repository can be spelled, or RHS itself when the shell would read it
    otherwise (never valid). The CLI's fleet_repo_value."""
    rhs = rhs.rstrip(" \t\r")
    if not rhs:
        return ""
    if rhs[0] in " \t":
        return rhs
    out, i, n = [], 0, len(rhs)
    while i < n:
        c = rhs[i]
        if c in " \t":
            if not rhs[i:].lstrip(" \t").startswith("#"):
                return rhs
            break
        if c == "'":
            j = rhs.find("'", i + 1)
            if j < 0:
                return rhs
            out.append(rhs[i + 1:j])
            i = j + 1
        elif c == '"':
            j, closed = i + 1, False
            while j < n:
                c = rhs[j]
                if c == "\\":
                    c2 = rhs[j + 1:j + 2]
                    if c2 in ('"', "\\", "$", "`") and c2:
                        out.append(c2)
                        j += 2
                    else:
                        out.append(c)
                        j += 1
                elif c == '"':
                    closed = True
                    break
                elif c in "$`":
                    return rhs
                else:
                    out.append(c)
                    j += 1
            if not closed:
                return rhs
            i = j + 1
        elif c == "\\":
            if i + 1 >= n:
                return rhs
            out.append(rhs[i + 1])
            i += 2
        elif c in "$`;&|<>()":
            return rhs
        else:
            out.append(c)
            i += 1
    return "".join(out)


def _lines(path):
    with open(path, "rb") as f:
        data = f.read()
    return data.decode("utf-8", errors="replace").split("\n")


def raw(conf):
    """The last FLEET_REPO value in one fleet.conf as the CLI reads it, or ""."""
    val = ""
    try:
        lines = _lines(conf)
    except OSError:
        return ""
    for line in lines:
        m = _ASSIGN.match(line)
        if m:
            val = value(m.group(1))
    return val


def of(config_dir):
    """The fleet's repository, or None when it names no valid one."""
    v = raw(os.path.join(config_dir, "fleet.conf"))
    return v if valid(v) else None


def legacy_entries(path):
    """A pre-#1014 repos.txt or repos.d/<box>.txt as the box read it
    (read_repo_list): a comment cut wherever it starts, every blank gone,
    empty lines dropped; each once, in file order."""
    out = []
    try:
        lines = _lines(path)
    except OSError:
        return out
    for line in lines:
        s = "".join(ch for ch in line.split("#", 1)[0] if ch not in _C_SPACE)
        if s and s not in out:
            out.append(s)
    return out


def legacy(config_dir):
    """The entries a pre-#1014 repos.txt still names, in file order."""
    return legacy_entries(os.path.join(config_dir, "repos.txt"))


def scope_leftovers(config_dir):
    """The per-member scope directories a definition still holds."""
    return [d for d in ("repos.d", "notify-repos.d") if os.path.isdir(os.path.join(config_dir, d))]


def _flag(config_dir):
    """` --fleet <id>` for a fleet in the index (the CLI's fleet_flag)."""
    try:
        from floor.fleets import list_fleets
        want = os.path.abspath(config_dir)
        for fid, d in list_fleets():
            if d == want:
                return " --fleet %s" % fid
    except Exception:  # noqa: BLE001 — a message's hint, never a failure
        pass
    return ""


def problem(config_dir, flag=None):
    """Why this definition does not run under #1014, or "". FLAG is the
    ` --fleet <id>` the CLI's sentence carries (looked up when not given)."""
    if flag is None:
        flag = _flag(config_dir)
    conf = os.path.join(config_dir, "fleet.conf")
    v = raw(conf)
    if v and not valid(v):
        return ("FLEET_REPO=%s in %s is not one owner/name repository — one fleet, "
                "one repository (#1014)" % (v, conf))
    old = legacy(config_dir)
    if v:
        if old and old != [v]:
            return ("%s works %s (FLEET_REPO), but its repos.txt still names %s — one fleet, "
                    "one repository (#1014): it does not run until they agree. Put repos.txt "
                    "aside with: crew%s fleet migrate-repo --keep %s"
                    % (config_dir, v, " ".join(old), flag, v))
    elif len(old) == 1:
        return ("%s still names its repository in repos.txt, which is no longer read: "
                "one fleet, one repository, named by FLEET_REPO in fleet.conf (#1014) — "
                "move it there with: crew%s fleet migrate-repo" % (config_dir, flag))
    elif len(old) > 1:
        return ("%s works %d repositories (%s) in repos.txt — one fleet, one repository "
                "(#1014): it does not run until it is split. Keep one with: crew%s fleet "
                "migrate-repo --keep <owner/name>; and make a fleet for each of the others: "
                "crew init --fleet <id> --repo <owner/name>"
                % (config_dir, len(old), " ".join(old), flag))
    scope = scope_leftovers(config_dir)
    if scope:
        return ("%s still holds per-member scope (%s), which is no longer read: every member "
                "works the fleet's one repository (#1014) — put it aside with: crew%s fleet "
                "migrate-repo" % (config_dir, " and ".join(scope), flag))
    return ""


def unmigrated(config_dir, flag=None):
    """problem() unless it is only an invalid FLEET_REPO, which a write of a
    valid one settles: the definition still carries pre-#1014 state."""
    p = problem(config_dir, flag)
    if p.startswith("FLEET_REPO="):
        return ""
    return p


class Busy(Exception):
    """Another writer held the fleet's .config.lock past the wait."""


def _wait_s():
    try:
        return max(0.0, float(os.environ.get("CREW_CONFIG_LOCK_WAIT_S", "10")))
    except ValueError:
        return 10.0


@contextlib.contextmanager
def config_lock(config_dir):
    """Hold `<config_dir>/.config.lock` — the flock the CLI's writers
    (fleet_repo_locked) and #1015's config command take — or raise Busy. The
    descriptor is not inheritable (PEP 446), so no child keeps the lock."""
    path = os.path.join(config_dir, ".config.lock")
    fd = os.open(path, os.O_RDONLY | os.O_CREAT | os.O_CLOEXEC, 0o644)
    try:
        deadline = time.monotonic() + _wait_s()
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise Busy("another change to this fleet's definition holds %s — nothing "
                               "written; try again" % path)
                time.sleep(0.05)
        yield
    finally:
        os.close(fd)


# The managed block the config command (#1015/#1022) keeps at the end of
# fleet.conf begins at this line; nothing is written by hand below it.
# (Spelled in two parts: the floor names no verb its CLI does not have yet.)
MANAGED_MARK = b"# --- managed by crew " b"config (do not edit below) ---"


class Managed(ValueError):
    """FLEET_REPO is set inside the config command's managed block."""


def write_locked(config_dir, repo, note="the fleet's one repository"):
    """Set FLEET_REPO in config_dir/fleet.conf (the caller holds the lock):
    every FLEET_REPO line above the managed block, an `export` one too,
    replaced by one in the place of the first, every other line kept byte for
    byte; when there is none, inserted under NOTE just above the managed
    block's mark, or at the end of a file without one. A FLEET_REPO inside
    the managed block raises Managed: it is the config command's to change. The
    CLI's fleet_repo_write_locked."""
    if repo and not valid(repo):
        raise ValueError("FLEET_REPO is one owner/name repository, not %r" % repo)
    path = os.path.join(config_dir, "fleet.conf")
    try:
        with open(path, "rb") as f:
            data = f.read()
    except FileNotFoundError:
        data = b""
    assign = re.compile(rb"^[ \t]*(?:export[ \t]+)?FLEET_REPO=")
    line = ("FLEET_REPO=%s" % repo).encode()
    parts = data.split(b"\n")
    trailing = parts and parts[-1] == b""
    if trailing:
        parts = parts[:-1]
    out, done, below = [], False, False
    put = [("# %s (#1014)." % note).encode(), line]
    for p in parts:
        if p == MANAGED_MARK and not below:
            if not done:
                out.extend(put)
                done = True
            below = True
            out.append(p)
            continue
        if assign.match(p):
            if below:
                raise Managed("FLEET_REPO in %s is set inside the managed block (#1015) — change it "
                              "there, with the config command, not here; nothing written" % path)
            if not done:
                out.append(line)
            done = True
            continue
        out.append(p)
    if not done:
        out.extend(put)
    d = os.path.dirname(path) or "."
    fd, tmp = tempfile.mkstemp(dir=d, prefix=".fleet.conf.")
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(b"\n".join(out) + b"\n")
        try:
            os.chmod(tmp, os.stat(path).st_mode & 0o777)
        except OSError:
            os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
