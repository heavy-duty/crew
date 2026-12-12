"""The outbox bus, host half (#984): collect, judge, store, ack, reply.

WHAT IT IS. Every member box has two maildirs under its duty dir, `outbox/`
and `inbox/`, each `tmp/ new/ cur/`. An agent asks the host by posting one
JSON file (`shared/bin/crew-post.sh`: written to outbox/tmp/, renamed into
outbox/new/). This module keeps one long-lived watcher per member,
`shared/bin/crew-outbox-watch.sh`, run through the one door into a box
(boxentry.box_exec, as the agent), and reads its stream:

    box --MSG <id> <b64>-->  host   judge, append to the event log, then ACK
    box --BIG <id> <n>---->  host   past the cap: rejected, stored sizeless, ACK
    host --ACK <id>------->  box    the message moves outbox/new/ -> cur/
    host --REPLY <id> <b64>> box    written to inbox/tmp/, renamed into new/
    box --REPLIED <id>---->  host   the reply is marked delivered

The box opens nothing: the connection is the host's exec, as the engine-tools
security model requires.

THE SENDER is the box whose stream the message came up, and nothing else. A
field in the message that names a sender (`sender`, `from`, `box`, …) is
ignored: it is kept in the stored payload, as everything the box sent is, and
never read.

TWO KINDS OF STREAM (#994). A BOX stream is the one above: a member's agent,
its roles off the roster line. A SERVICE stream is a role run as a service
(shared/docs/role-services.md): the host enters the box as that role's own
unix user and reads that user's own outbox (floor/services.py), so its
sender is "<box>/<user>" and its one role is the one the host configured,
never the box's. A type says which stream it is taken from (`via`): a box
type from a box stream only, a service type (`remedy`) from a service stream
only. So no member of a box — an injected sentinel sharing the host box, the
mechanic box's own agent — can post a `remedy`: only the mechanic user's own
outbox carries one.

JUDGING. The engine defines every message type: TYPES maps a type to the
roles that may send it and the fields it requires. A message is rejected when
it is not a JSON object, has no type, names a type TYPES does not hold, or
comes from a member none of whose roles may send it. Phase 1 ships TYPES
empty — the bus delivers, nothing acts — so today every message is rejected
as unknown, and that is the correct, logged, replied answer. Phase 2 adds the
first acting types (`rerun`, `merge-approved`). An accepted message is handed
to the Bus's `on_accept` hooks after its ack, once (#985: the floor runs the
engine's ceremony-maintain pass for the item a message names).

EXACTLY ONCE. The event row and any reply it owes are written in ONE
transaction, keyed UNIQUE on (kind, box, message id); the ack is sent after
the commit. A host that dies between the two leaves the message in new/; the
watcher sends it again on its next pass (or its restart), the store finds the
row already there, inserts nothing, and the host acks. A rejected message is
acked too — it is stored, with the reason, and the reply says why.

SUPERVISION. `Bus.start()` runs one thread per roster member, each running
the watcher and restarting it whenever it ends (a box asleep fails at once;
the retry backs off from BACKOFF_MIN_S to BACKOFF_MAX_S and resets after a
stream that lived). Whatever ends a stream — the exec exiting, a store error,
no line for READ_DEADLINE_S (the watcher TICKs every 5 s, so silence is a
wedged exec or a connection a sleep left half-open), a line past MAX_LINE —
costs that stream and never the member's collector. The roster is re-read
every ROSTER_EVERY_S: a hired member gets a watcher, a retired one loses it,
and a thread that died anyway is started again. `poke(box)` — called when
the floor's ping tier sees a box come up — ends the backoff at once, so a
woken box is drained before anything else. CREW_BUS=0 turns it all off.

SIZE. A file past MAX_BYTES comes up as `BIG <id> <bytes>`, never its bytes;
it is rejected and stored without a payload, because the log keeps forever
what lands in it.

Stdlib only, like the rest of the floor.
"""

import base64
import json
import os
import re
import select
import selectors
import subprocess
import threading
import time

from floor import store as fleet_store

# A name in a maildir: at most 128 characters. A message id leaves room for
# the `.reply` its answer is named with, so every reply name is a name.
NAME_RE = re.compile(r"\A[A-Za-z0-9][A-Za-z0-9._-]{0,127}\Z")
MSG_ID_RE = re.compile(r"\A[A-Za-z0-9][A-Za-z0-9._-]{0,120}\Z")
# A BIG line's size: ASCII digits only, bounded (str.isdigit takes '²', and an
# int() of thousands of digits raises).
SIZE_RE = re.compile(r"\A[0-9]{1,20}\Z")
MAX_BYTES = 65536
# The longest line a stream may carry: a MAX_BYTES message in base64, plus
# its verb and id. A longer one is a broken stream, dropped and restarted.
MAX_LINE = (MAX_BYTES * 4) // 3 + 512


def _env_float(name, default):
    try:
        return float(os.environ.get(name, "") or default)
    except ValueError:
        return float(default)


BACKOFF_MIN_S = _env_float("CREW_BUS_BACKOFF_MIN_S", 2)
BACKOFF_MAX_S = _env_float("CREW_BUS_BACKOFF_MAX_S", 30)
# The watcher TICKs every 5 s (CREW_BUS_RESCAN_S); three missed is a stream
# that is not coming back on its own.
READ_DEADLINE_S = _env_float("CREW_BUS_READ_DEADLINE_S", 15)
POKE_STALE_S = _env_float("CREW_BUS_POKE_STALE_S", 7)
# Replies offered and not yet answered REPLIED, at most, on one stream.
REPLIES_IN_FLIGHT = 16
# A reply's most bytes. With the in-flight cap this bounds what the host can
# have written and the box not yet read (16 × ~2.9 KB of base64 < the 64 KiB
# a pipe holds), so a write never waits on a box that is waiting on us.
REPLY_MAX_BYTES = 2048
ROSTER_EVERY_S = 10
LIVED_S = 60
WATCH_SCRIPT = "exec ${DUTY_DIR:-$HOME/duty}/bin/crew-outbox-watch.sh"

# Fields a message may carry that claim an identity. The sender is the box;
# these are ignored (never read), so a message cannot speak for another member.
SENDER_FIELDS = ("sender", "from", "box", "member", "agent", "role", "roles")

# The message type registry: type -> {"roles": set of roles that may send it,
# "required": tuple of fields it must carry, "via": the stream it is taken
# from, "box" or "service"}. Engine-defined; empty in phase 1.
TYPES = {}
VIAS = ("box", "service")


def register_type(name, roles, required=(), via="box", check=None, payload=True):
    """Add a type to the registry (phase 2's acting types; tests' fixtures).
    VIA "service": taken only from a role service's own outbox (#994); a
    tuple of both ("box", "service"): from either stream (#1016, `ask`).
    CHECK(msg): the type's own validation, run after the required fields:
    None or True passes the message; anything else rejects it (a str is the
    reason), and an exception it raises is a rejection too, never a judge
    that crashes.
    PAYLOAD False: an accepted message of this type is logged without its
    body — a high-volume ask the log need only count (#1024's gh-read)."""
    vias = (via,) if isinstance(via, str) else tuple(via)
    if not vias or any(v not in VIAS for v in vias):
        raise ValueError("via must be one of %s" % ", ".join(VIAS))
    TYPES[name] = {"roles": set(roles), "required": tuple(required), "via": via, "check": check,
                   "payload": bool(payload)}


def vias_of(spec):
    """The streams a registered type is taken from, as a tuple."""
    via = spec.get("via", "box")
    return (via,) if isinstance(via, str) else tuple(via)


def _log(msg):
    try:
        from floor.ping import log
    except Exception:                                   # noqa: BLE001
        return
    log("bus: %s" % msg)


def roles_of(box):
    """The member's roles off the roster line (its role column, comma-joined)."""
    from floor.roster import read_roster
    for u in read_roster():
        if u.get("box") == box:
            return [r.strip() for r in (u.get("room") or "").split(",") if r.strip()]
    return []


# --------------------------------------------------------------------------
# judging
# --------------------------------------------------------------------------

def judge(raw, roles, big_size=None, via="box"):
    """(type, verdict, reason) for one message's bytes from a member with
    `roles`, read from a VIA stream ("box" or "service"). The sender is not
    an input: it is never read from the message.
    `big_size` is set when the watcher sent only a file's size (`BIG`): that
    is oversize whatever the number, since the box's word is that it would
    not fit. Never raises on what the message holds: a body this cannot read
    is a rejection, or one poisoned file would be re-sent first forever."""
    if big_size is not None or len(raw) > MAX_BYTES:
        return None, "rejected", "too large: %d bytes, the bus takes at most %d" % (
            len(raw) if big_size is None else big_size, MAX_BYTES)
    try:
        msg = json.loads(raw.decode("utf-8"))
    except Exception:                                   # noqa: BLE001
        # UnicodeDecodeError, ValueError, and RecursionError on deep nesting.
        return None, "rejected", "not JSON"
    if not isinstance(msg, dict):
        return None, "rejected", "not a JSON object"
    mtype = msg.get("type")
    if not isinstance(mtype, str) or not mtype:
        return None, "rejected", "no type"
    try:
        mtype.encode("utf-8")
    except UnicodeEncodeError:
        # A lone surrogate (`"\ud800"`, what a truncated emoji from JS's
        # JSON.stringify gives) is a str that no store or reply can encode.
        return None, "rejected", "type is not valid Unicode"
    for f in ("repo", "ref", "body"):
        if f in msg and not isinstance(msg[f], str):
            return mtype, "rejected", "%s must be a string" % f
    spec = TYPES.get(mtype)
    if spec is None:
        return mtype, "rejected", "unknown type %a" % mtype
    if via not in vias_of(spec):
        if via == "box":
            return mtype, "rejected", "%a is taken only from a role service's own outbox, never from a box" % mtype
        return mtype, "rejected", "a role service may not send %a" % mtype
    if not set(roles) & spec["roles"]:
        return mtype, "rejected", "role %s may not send %a (allowed: %s)" % (
            ",".join(roles) or "(none)", mtype, ",".join(sorted(spec["roles"])) or "nobody")
    missing = [f for f in spec["required"] if f not in msg]
    if missing:
        return mtype, "rejected", "%a requires %s" % (mtype, ", ".join(missing))
    check = spec.get("check")
    if check is not None:
        try:
            why = check(msg)
        except Exception as e:                          # noqa: BLE001
            why = "%a could not be checked: %s" % (mtype, type(e).__name__)
        if why is not None and why is not True:
            return mtype, "rejected", why if isinstance(why, str) and why else "%a failed its check" % mtype
    return mtype, "accepted", ""


# --------------------------------------------------------------------------
# the store side: append, owe a reply, deliver
# --------------------------------------------------------------------------

def _clip(text, n):
    return text if text is None or len(text) <= n else text[:n] + "..."


def reply_fits(body):
    """THE size guard on a reply, in bytes of the encoded body — what the
    stream carries (base64 of these bytes), so what the in-flight bound is
    computed over. reply() refuses past it; reply_body() clips to it."""
    return len(body.encode("utf-8")) <= REPLY_MAX_BYTES


def reply_body(msg_id, mtype, outcome, reason):
    """The JSON a rejection's reply carries, always within reply_fits: a type
    or reason a message made long (an unknown type is quoted back, and JSON
    spells a non-ASCII character as up to 12 bytes) is clipped until it fits."""
    t, r = mtype, reason
    n_t, n_r = 128, 512
    while True:
        body = json.dumps({"re": msg_id, "type": _clip(t, n_t), "outcome": outcome,
                           "reason": _clip(r, n_r), "at": fleet_store.now_iso()},
                          sort_keys=True)
        if reply_fits(body) or (n_t == 0 and n_r == 0):
            return body
        n_t, n_r = n_t // 2, n_r // 2


class _Conn:
    """The caller's connection when it holds one (a stream keeps one for its
    life), else a fresh one closed on exit — a writer's connect() refreshes
    the rates table, which is not a cost to pay on every line of a stream."""

    def __init__(self, conn, path):
        self.given, self.path, self.conn = conn, path, None

    def __enter__(self):
        self.conn = self.given or fleet_store.connect(self.path)
        return self.conn

    def __exit__(self, *exc):
        if self.given is None and self.conn is not None:
            self.conn.close()


def _storable(*values):
    """Every str among `values` encodes as UTF-8 (sqlite's own requirement)."""
    for v in values:
        if isinstance(v, str):
            try:
                v.encode("utf-8")
            except UnicodeEncodeError:
                return False
    return True


def collect(box, msg_id, raw, roles=None, path=None, now=None, conn=None, big_size=None, via="box"):
    """Judge one message and append it to the event log, with the reply it
    owes, in one transaction. Returns (verdict, reason, new) — `new` False
    when (box, msg_id) was already stored, which is a duplicate to ack, not
    a second event. Raises on a bad id: nothing is stored or acked for it.
    A message past MAX_BYTES is stored WITHOUT its payload: the log is
    append-only, so what lands in it is what it keeps forever."""
    if not MSG_ID_RE.match(msg_id or ""):
        raise ValueError("bad message id %r" % (msg_id,))
    roles = roles_of(box) if roles is None else list(roles)
    try:
        mtype, verdict, reason = judge(raw, roles, big_size, via)
    except Exception as e:                              # noqa: BLE001
        # Whatever a message's content does to the judge is that message's
        # rejection, stored and acked — never a stream that dies on it and
        # re-sends it first, forever. Store and roster errors are not here:
        # they are the host's, and cost the stream (it is retried).
        mtype, verdict, reason = None, "rejected", "unreadable: %s" % type(e).__name__
    oversize = big_size is not None or len(raw) > MAX_BYTES
    at = fleet_store.now_iso(now)
    payload = None if oversize else raw.decode("utf-8", errors="replace")
    if verdict == "accepted" and not TYPES.get(mtype, {}).get("payload", True):
        payload = None
    row = (mtype, verdict, reason or None, payload)
    reply_text = reply_body(msg_id, mtype, "rejected", reason) if verdict == "rejected" else None
    # THE LINE between a message's fault and the host's: everything a message
    # puts in the row is checked HERE, before the store is touched. A value no
    # store can encode is that message's rejection (stored, acked, answered);
    # an error from the store itself (locked, full, newer) still raises, and
    # costs the stream, which retries. The payload is decoded with replacement
    # and the reply is ASCII JSON, so the type and reason are what can fail.
    if not _storable(*row):
        mtype, verdict, reason = None, "rejected", "not storable: a field is not valid Unicode"
        row = (None, verdict, reason, payload)
        reply_text = reply_body(msg_id, None, "rejected", reason)
    with _Conn(conn, path) as conn:
        conn.execute("BEGIN IMMEDIATE")
        try:
            have = conn.execute(
                "SELECT verdict, reason FROM events WHERE kind='bus-message' AND box=? AND msg_id=?",
                (box, msg_id)).fetchone()
            if have is not None:
                conn.execute("COMMIT")
                return have["verdict"], have["reason"] or "", False
            conn.execute(
                "INSERT INTO events(at, kind, box, roles, msg_id, type, verdict, reason, payload)"
                " VALUES(?, 'bus-message', ?, ?, ?, ?, ?, ?, ?)",
                (at, box, ",".join(roles), msg_id) + row)
            if reply_text is not None:
                conn.execute(
                    "INSERT OR IGNORE INTO bus_replies(box, name, body, created_at) VALUES(?,?,?,?)",
                    (box, msg_id + ".reply", reply_text, at))
            conn.execute("COMMIT")
        except Exception:
            conn.execute("ROLLBACK")
            raise
    return verdict, reason, True


def reply(box, name, body, path=None, now=None, conn=None):
    """Owe `box` a reply: `body` (a str) lands in its inbox/new/<name> the
    next time its watcher is up. Idempotent on (box, name)."""
    if not NAME_RE.match(name or ""):
        raise ValueError("bad reply name %r" % (name,))
    if not reply_fits(body):
        raise ValueError("a reply is at most %d bytes" % REPLY_MAX_BYTES)
    with _Conn(conn, path) as c:
        c.execute("INSERT OR IGNORE INTO bus_replies(box, name, body, created_at) VALUES(?,?,?,?)",
                  (box, name, body, fleet_store.now_iso(now)))


def owed_replies(box, path=None, conn=None):
    with _Conn(conn, path) as c:
        return [(r["name"], r["body"]) for r in c.execute(
            "SELECT name, body FROM bus_replies WHERE box=? AND delivered_at IS NULL ORDER BY created_at, name",
            (box,))]


def mark_delivered(box, name, path=None, now=None, conn=None):
    with _Conn(conn, path) as c:
        c.execute("UPDATE bus_replies SET delivered_at=? WHERE box=? AND name=? AND delivered_at IS NULL",
                  (fleet_store.now_iso(now), box, name))


# --------------------------------------------------------------------------
# one stream
# --------------------------------------------------------------------------

def watch_command(box):
    """The argv that runs the watcher in `box`, through the one door."""
    from floor.boxentry import box_exec
    return box_exec(box, "bash", "-lc", WATCH_SCRIPT)


def _readlines(proc, deadline_s, max_line):
    """Yield the stream's lines (str, no newline). Raises StreamDead when no
    line arrives for `deadline_s` — the watcher TICKs every RESCAN_S, so a
    silent stream is a wedged exec, a frozen box or a connection left half-open
    by a sleep — or when a line outgrows `max_line` bytes. Either way the
    caller drops the stream and starts another."""
    fd = proc.stdout.fileno()
    buf = b""
    with selectors.DefaultSelector() as sel:
        sel.register(fd, selectors.EVENT_READ)
        while True:
            if not sel.select(deadline_s):
                raise StreamDead("silent for %ss" % deadline_s)
            chunk = os.read(fd, 65536)
            if not chunk:
                return
            buf += chunk
            while b"\n" in buf:
                line, buf = buf.split(b"\n", 1)
                if len(line) > max_line:
                    raise StreamDead("a line of %d bytes" % len(line))
                yield line.decode("utf-8", errors="replace")
            if len(buf) > max_line:
                raise StreamDead("a line past %d bytes" % max_line)


class StreamDead(Exception):
    pass


def _accepted(box, raw, hooks, msg_id=None):
    """Hand an accepted, newly stored message to each hook (#985: the
    engine's pass for the item it names; a rerun ask), with its id, the
    name a hook's reply goes under. After the commit and never before:
    a hook acts on what the log holds. A hook's failure is logged and costs
    nothing else, never the stream."""
    if not hooks:
        return
    try:
        msg = json.loads(raw.decode("utf-8"))
    except Exception:                                   # noqa: BLE001
        return
    for hook in hooks:
        try:
            hook(box, msg.get("type"), msg, msg_id)
        except Exception as e:                          # noqa: BLE001
            _log("%s: an accept hook failed: %s: %s" % (box, type(e).__name__, e))


def serve_stream(box, proc, roles_for=None, path=None, deadline_s=None, on_accept=None, via="box"):
    """Read one watcher's stream until it ends. Returns the number of
    messages stored. Every line is answered before the next is read, and the
    owed replies are offered after each, so a reply waits at most one TICK.
    A store or roster error propagates: the supervisor logs it and restarts.
    ON_ACCEPT: callables (box, type, message, message id) run for each
    accepted message the first time it is stored."""
    stored = 0
    offered = set()
    inflight = {}
    deadline_s = READ_DEADLINE_S if deadline_s is None else deadline_s

    wfd = proc.stdin.fileno()
    os.set_blocking(wfd, False)

    def send(line):
        # Straight to the fd, never through proc.stdin's buffer: a box that
        # stops reading must cost this stream a deadline, not a thread stuck
        # in flush() holding the lock _kill's close() would then wait on.
        data = (line + "\n").encode("ascii")
        end = time.time() + deadline_s
        while data:
            left = end - time.time()
            if left <= 0:
                raise StreamDead("the box stopped reading for %ss" % deadline_s)
            _, ready, _ = select.select([], [wfd], [], left)
            if not ready:
                continue
            try:
                data = data[os.write(wfd, data):]
            except BlockingIOError:
                continue

    conn = fleet_store.connect(path)
    try:
        def offer():
            # At most REPLIES_IN_FLIGHT unanswered at once, more only as
            # REPLIED lines come back: a backlog written in one burst fills the
            # box's stdin while the box waits to say REPLIED on a stdout this
            # thread is not reading, and neither side ever moves again. One
            # that is never answered (its write failed in the box) stops
            # counting after the deadline, and waits for the next stream.
            now = time.time()
            for name in [n for n, at in inflight.items() if now - at > deadline_s]:
                del inflight[name]
            if len(inflight) >= REPLIES_IN_FLIGHT:
                return
            for name, body in owed_replies(box, conn=conn):
                if name in offered:
                    continue
                send("REPLY %s %s" % (name, base64.b64encode(body.encode("utf-8")).decode("ascii")))
                offered.add(name)
                inflight[name] = time.time()
                if len(inflight) >= REPLIES_IN_FLIGHT:
                    return

        offer()
        proc.bus_last_line = time.time()
        for line in _readlines(proc, deadline_s, MAX_LINE):
            proc.bus_last_line = time.time()
            if line.startswith("MSG "):
                parts = line.split(" ", 2)
                if len(parts) != 3 or not MSG_ID_RE.match(parts[1]):
                    _log("%s: a malformed MSG line was ignored" % box)
                    continue
                msg_id = parts[1]
                try:
                    raw = base64.b64decode(parts[2], validate=True)
                except ValueError:
                    _log("%s: %s did not decode; not acked, it will be sent again" % (box, msg_id))
                    continue
                big = None
            elif line.startswith("BIG "):
                # The watcher's word for a file past the cap: its size, not
                # its bytes. Rejected, stored without a payload, acked.
                parts = line.split(" ")
                if len(parts) != 3 or not MSG_ID_RE.match(parts[1]) or not SIZE_RE.match(parts[2]):
                    _log("%s: a malformed BIG line was ignored" % box)
                    continue
                msg_id, raw, big = parts[1], b"", int(parts[2])
            elif line.startswith("REPLIED "):
                name = line[len("REPLIED "):]
                if NAME_RE.match(name):
                    mark_delivered(box, name, conn=conn)
                    inflight.pop(name, None)
                offer()
                continue
            else:
                offer()
                continue
            roles = roles_for(box) if roles_for else None
            verdict, reason, new = collect(box, msg_id, raw, roles=roles, conn=conn, big_size=big, via=via)
            if new:
                stored += 1
                _log("%s: %s %s%s" % (box, msg_id, verdict, (" — " + reason) if reason else ""))
            send("ACK %s" % msg_id)
            if new and verdict == "accepted":
                _accepted(box, raw, on_accept, msg_id)
            offer()
    except (BrokenPipeError, StreamDead) as e:
        _log("%s: stream dropped: %s" % (box, e))
    finally:
        conn.close()
    return stored


# --------------------------------------------------------------------------
# supervision
# --------------------------------------------------------------------------

class Bus:
    """One watcher per member, each restarted whenever it exits."""

    def __init__(self, members=None, command=None, roles_for=None, path=None, on_accept=None, via="box"):
        self._members = members      # callable -> list of box names; default the roster
        self._via = via              # "service": every stream is a role service's (floor/services.py)
        self._on_accept = list(on_accept or ())
        self._command = command or watch_command
        self._roles_for = roles_for
        self._path = path
        self._threads = {}
        self._stop = {}
        self._nudge = {}
        self._procs = {}
        self._lock = threading.Lock()
        self._halt = threading.Event()

    def members(self):
        if self._members:
            return list(self._members())
        from floor.roster import read_roster
        return [u["box"] for u in read_roster() if u.get("box")]

    def _run(self, box, stop, nudge):
        backoff = BACKOFF_MIN_S
        while not stop.is_set() and not self._halt.is_set():
            t0 = time.time()
            nudge.clear()
            proc = None
            try:
                proc = subprocess.Popen(self._command(box), stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                        start_new_session=True)
                with self._lock:
                    self._procs[box] = proc
                serve_stream(box, proc, self._roles_for, self._path, on_accept=self._on_accept, via=self._via)
            except (Exception, SystemExit) as e:            # noqa: BLE001
                # Anything — a locked or full store, a store newer than this
                # crew (connect's SystemExit), a roster that would not read —
                # costs this stream, never the member's collector.
                _log("%s: watcher stream failed: %s: %s" % (box, type(e).__name__, e))
            finally:
                if proc is not None:
                    with self._lock:
                        if self._procs.get(box) is proc:
                            self._procs.pop(box, None)
                    _kill(proc)
            if time.time() - t0 >= LIVED_S:
                backoff = BACKOFF_MIN_S
            # A nudge (the box was just seen to come up) ends the wait early,
            # so a woken box is drained first, not after the backoff.
            nudge.wait(backoff)
            if stop.is_set() or self._halt.is_set():
                break
            backoff = BACKOFF_MIN_S if nudge.is_set() else min(backoff * 2, BACKOFF_MAX_S)

    def poke(self, box):
        """The box is up (the floor saw it answer after it did not): start its
        watcher now. A stream already running but silent past RESCAN-ish is a
        leftover from before the sleep, so it is dropped and started again."""
        with self._lock:
            nudge = self._nudge.get(box)
            proc = self._procs.get(box)
        if nudge is not None:
            nudge.set()
        if proc is not None and nudge is not None:
            last = getattr(proc, "bus_last_line", None)
            if last is not None and time.time() - last > POKE_STALE_S:
                _kill(proc, wait=False)

    def reconcile(self):
        want = set(self.members())
        with self._lock:
            for box in want:
                t = self._threads.get(box)
                if t is not None and t.is_alive():
                    continue
                if t is not None:
                    _log("%s: collector thread had died; started again" % box)
                stop, nudge = threading.Event(), threading.Event()
                t = threading.Thread(target=self._run, args=(box, stop, nudge), daemon=True,
                                     name="bus-%s" % box)
                self._threads[box], self._stop[box], self._nudge[box] = t, stop, nudge
                t.start()
            retired = []
            for box in set(self._threads) - want:
                self._stop.pop(box).set()
                self._nudge.pop(box).set()
                self._threads.pop(box)
                proc = self._procs.get(box)
                if proc is not None:
                    retired.append(proc)
        for proc in retired:
            _kill(proc, wait=False)

    def loop(self):
        while not self._halt.is_set():
            try:
                self.reconcile()
            except Exception as e:                      # noqa: BLE001
                _log("roster read failed: %s" % e)
            self._halt.wait(ROSTER_EVERY_S)

    def start(self):
        threading.Thread(target=self.loop, daemon=True, name="bus").start()
        return self

    def stop(self):
        self._halt.set()
        with self._lock:
            for ev in list(self._stop.values()) + list(self._nudge.values()):
                ev.set()
            procs = list(self._procs.values())
        for p in procs:
            _kill(p, wait=False)


def _kill(proc, wait=True):
    """End a watcher's exec. wait=True (the stream's own thread, which is the
    only writer) closes stdin first — the watcher exits on EOF — and signals
    the process group if it lingers. wait=False (a poke, a retired member: a
    caller that must never block) signals FIRST and touches nothing that the
    stream's thread could be holding."""
    if not wait:
        try:
            os.killpg(proc.pid, 15)
        except OSError:
            pass
        return
    try:
        if proc.stdin:
            proc.stdin.close()
    except OSError:
        pass
    try:
        proc.wait(1)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(proc.pid, 15)
        except OSError:
            proc.kill()
        try:
            proc.wait(5)
        except subprocess.TimeoutExpired:
            pass


def enabled():
    return os.environ.get("CREW_BUS", "1") != "0"
