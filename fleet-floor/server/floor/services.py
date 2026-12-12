"""Role services on the bus (#994 part 2): whose outbox the floor reads, as whom.

A judgment role run as a service (shared/docs/role-services.md) is a unix user
in a box, `crew-svc-<role>-<fleet>`, with its own folder
`/var/lib/crew-services/<fleet>/<role>` (shared/lib/services.sh). Its MCP
server writes each accepted call to that folder's `outbox/new/`. This module
says which of those outboxes the floor collects, and how:

    box exec --user crew-svc-mechanic-host BOX -- \
      /usr/bin/env -i PATH=/usr/bin:/bin /usr/bin/python3 -I \
      /opt/crew/shared/bin/crew-service-outbox-watch.py --dir /var/lib/crew-services/host/mechanic

THE SENDER IS THE UNIX USER, NEVER THE BOX. The stream is entered as the
role's own user, and reads that user's own `outbox/new/` (a 0700 folder of
that user's, inside a folder of root's that only the role's group may enter).
Its sender in the event log is "<box>/<user>", and its one role is the role
this module configured for that user, whatever the box's roster says. The bus
takes a service type (`remedy`) from such a stream only (bus.py, `via`), so
another role in the same box — an injected sentinel — cannot post one: it can
write neither the mechanic's outbox nor anything the host reads as the
mechanic's.

THE SWITCH IS PER HOST AND EXPLICIT. The mechanic's chair fleet's fleet.conf
names the box its service runs in:

    MECHANIC_SERVICE_BOX=crew-host

and the sentinel's, SENTINEL_SERVICE_BOX (#994: the sentinel as a service;
its bus type is `diagnosis`, floor/diagnosis.py).

Unset (the default), no service is collected and nothing here runs: the
mechanic box works as before. `crew mechanic init --service` sets it (#994
part 2, PR B).

The watcher runs from a root-owned tree of crew's files in the box (SERVICE_TREE), never
from anything the role can write: before every stream the host reads, as
root over the same door, that every folder on the watcher's path and the
watcher itself are root's, not group- or other-writable, and no link
(check_tree), and starts nothing otherwise; it needs box 0.11.0 or later (`box exec
--user`), and in the older stamp mode no service is collected.

Stdlib only, like the rest of the floor.
"""

import os
import re

from floor import boxentry
from floor.roster import CONFIG_DIR

# The roles that run as a service, each with the fleet its user is named for.
# The host chairs are host-wide: their fleet is "host" (crew-svc-mechanic-host,
# crew-svc-sentinel-host). Each one's switch lives in its own chair fleet's
# fleet.conf, so that fleet's floor alone collects it.
ROLES = {"mechanic": "host", "sentinel": "host"}
SWITCH = {"mechanic": "MECHANIC_SERVICE_BOX", "sentinel": "SENTINEL_SERVICE_BOX"}
SERVICES_DIR = "/var/lib/crew-services"
# The tree of crew's files in a service's box: root's, never the role's to change.
SERVICE_TREE = "/opt/crew"
WATCHER = "shared/bin/crew-service-outbox-watch.py"
BOX_RE = re.compile(r"\A[a-z0-9][a-z0-9-]{0,62}\Z")
ROLE_RE = re.compile(r"\A[a-z][a-z0-9]{0,15}\Z")
FLEET_RE = re.compile(r"\A[a-z0-9][a-z0-9-]{0,62}\Z")


def user_of(role, fleet):
    """The role's unix user, as shared/lib/services.sh names it."""
    return "crew-svc-%s-%s" % (role, fleet)


def dir_of(role, fleet):
    return "%s/%s/%s" % (SERVICES_DIR, fleet, role)


def conf_value(key, config_dir=None):
    """KEY's value in this fleet's fleet.conf (the last assignment, quotes
    off), or ""."""
    path = os.path.join(config_dir or CONFIG_DIR or "", "fleet.conf")
    val = ""
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                s = line.strip()
                if s.startswith("export "):
                    s = s[len("export "):].lstrip()
                if s.startswith(key + "="):
                    v = s.split("=", 1)[1].strip()
                    if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
                        v = v[1:-1]
                    val = v
    except OSError:
        return ""
    return val


def configured(config_dir=None):
    """[(box, role, fleet)]: every service this fleet's floor collects. A
    role's switch is read from THIS fleet's fleet.conf, so only the
    mechanic's chair fleet (whose fleet.conf sets MECHANIC_SERVICE_BOX)
    collects the mechanic. A value that is not a box name is ignored."""
    out = []
    for role, fleet in sorted(ROLES.items()):
        box = conf_value(SWITCH[role], config_dir)
        if box and BOX_RE.match(box):
            out.append((box, role, fleet))
    return out


def key_of(box, role, fleet):
    """The sender a service stream is stored under: "<box>/<user>"."""
    return "%s/%s" % (box, user_of(role, fleet))


def parse_key(key):
    """(box, role, fleet) from a key this module made, or None."""
    box, sep, user = (key or "").partition("/")
    if not sep or not BOX_RE.match(box) or not user.startswith("crew-svc-"):
        return None
    role, sep, fleet = user[len("crew-svc-"):].partition("-")
    if not sep or not ROLE_RE.match(role) or not FLEET_RE.match(fleet):
        return None
    return box, role, fleet


def keys(config_dir=None):
    """The service streams to run, by key. Nothing in box's older stamp mode,
    where `box exec` cannot enter as a named user."""
    want = configured(config_dir)
    if not want:
        return []
    from floor.boxentry import entry_mode
    if entry_mode() != "user":
        return []
    return [key_of(*w) for w in want]


def roles_for(key, config_dir=None):
    """A service stream's one role: the one this floor configured for the
    user the host entered as, in the box its switch names. Never the box's
    roster, and never a role this floor did not switch on for that box: the
    mechanic's floor gives a sentinel stream no role, and the reverse."""
    parsed = parse_key(key)
    if parsed is None or ROLES.get(parsed[1]) != parsed[2]:
        return []
    if parsed not in configured(config_dir):
        return []
    return [parsed[1]]


def tree_paths():
    """Every path the watcher runs from, folder by folder: each must be
    root's and writable by nobody else. The watcher imports nothing from its
    own folder (`python3 -I` leaves it off sys.path), only the stdlib."""
    parts = ("%s/%s" % (SERVICE_TREE, WATCHER)).strip("/").split("/")
    return ["/"] + ["/" + "/".join(parts[:i]) for i in range(1, len(parts) + 1)]


class Untrusted(Exception):
    pass


def check_tree(box, run=None):
    """Refuse (Untrusted) unless every path of the watcher in BOX is root's
    (uid 0), not group- or other-writable, and a real folder or, last, a
    regular file: no link anywhere. Read as root over the same door, with
    the box's own stat, before every service stream starts."""
    if run is None:
        from floor.ping import run
    paths = tree_paths()
    rc, out, err = run(boxentry.box_exec_root(box, "/usr/bin/stat", "-c", "%u %a %F|%n", *paths), 15)
    if rc != 0:
        raise Untrusted("%s: the tree of crew's files could not be read (%s)" % (box, (err or out or "rc %s" % rc).strip()[:200]))
    seen = {}
    for ln in (out or "").splitlines():
        head, sep, name = ln.partition("|")
        bits = head.split(" ", 2)
        if sep and len(bits) == 3:
            seen[name] = bits
    for i, p in enumerate(paths):
        if p not in seen:
            raise Untrusted("%s: %s was not read" % (box, p))
        uid, mode, kind = seen[p]
        want = "regular file" if i == len(paths) - 1 else "directory"
        if kind != want:
            raise Untrusted("%s: %s is a %s, not a %s" % (box, p, kind, want))
        if uid != "0":
            raise Untrusted("%s: %s is not root's (uid %s)" % (box, p, uid))
        try:
            m = int(mode, 8)
        except ValueError:
            raise Untrusted("%s: %s has no readable mode" % (box, p))
        # The sticky /tmp-style folder is never on this path; any group or
        # other write bit is a tree the role (or anyone) could change.
        if m & 0o022:
            raise Untrusted("%s: %s is writable by its group or others (mode %s)" % (box, p, mode))


def watch_command(key, run=None):
    """The argv that runs the service watcher in its box, as the role's user,
    from a clean environment and the box's root-owned tree of crew's files.
    The tree is checked first (check_tree): a stream never starts from one
    the role, or anyone but root, could have changed."""
    parsed = parse_key(key)
    if parsed is None:
        raise ValueError("not a service stream: %r" % (key,))
    box, role, fleet = parsed
    check_tree(box, run)
    return boxentry.box_exec_as(box, user_of(role, fleet),
                                "/usr/bin/env", "-i", "PATH=/usr/bin:/bin", "/usr/bin/python3", "-I",
                                "%s/%s" % (SERVICE_TREE, WATCHER), "--dir", dir_of(role, fleet))


def staged_path(role="mechanic", config_dir=None):
    """The host's own copy of what it last staged for ROLE's wake (the
    diagnoses.json the service reads): the engine checks a message against
    this, never against anything the box holds. Written by the host tick
    beside the copy it stages into the box (#994 part 2, PR B)."""
    return os.path.join(config_dir or CONFIG_DIR or "", "service", "%s-staged.json" % role)


KEY_LINE_RE = re.compile(r"\A[^\x00-\x1f\x7f]{1,400}\Z")


def mark_handed(role, key, config_dir=None):
    """The ledger's one writer of `handed` (shared/lib/host/rolesvc.sh, THE
    LEDGER): KEY, a staged item whose answer the engine accepted, recorded so
    the host stages it no more. Under service/.failures.lock, as the host
    reads it, and written whole by a rename, never appended in place. True
    when it is on record; False when it could not be written (the host then
    stages the item again: an answer twice, never none)."""
    import fcntl
    import tempfile
    if role not in ROLES or not isinstance(key, str) or not KEY_LINE_RE.match(key):
        return False
    sd = os.path.dirname(staged_path(role, config_dir))
    try:
        with open(os.path.join(sd, ".failures.lock"), "a") as lk:
            fcntl.flock(lk, fcntl.LOCK_EX)
            path = os.path.join(sd, "handed")
            try:
                with open(path, encoding="utf-8") as f:
                    have = [ln.rstrip("\n") for ln in f if ln.strip()]
            except FileNotFoundError:
                have = []
            if key in have:
                return True
            fd, tmp = tempfile.mkstemp(prefix="handed.", dir=sd)
            try:
                with os.fdopen(fd, "w", encoding="utf-8") as f:
                    f.write("".join(k + "\n" for k in have + [key]))
                os.replace(tmp, path)
            except BaseException:
                os.unlink(tmp)
                raise
            return True
    except OSError:
        return False


def bus(on_accept, path=None, config_dir=None):
    """The floor's service collector: a bus.Bus over the configured service
    streams. Started only when a service is configured."""
    from floor import bus as floor_bus
    return floor_bus.Bus(members=lambda: keys(config_dir), command=watch_command,
                         roles_for=lambda key: roles_for(key, config_dir),
                         path=path, on_accept=on_accept, via="service")


def poker(service_bus, config_dir=None):
    """A fleet.on_box_up callback: a box seen to come up drains its services
    at once."""
    def poke(box):
        for key in keys(config_dir):
            if key.split("/", 1)[0] == box:
                service_bus.poke(key)
    return poke
