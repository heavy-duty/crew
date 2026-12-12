"""The engine runs the pinned ceremony of each repository on driver=crew (#985).

WHAT IT IS. Ceremony states the board's rules; a driver runs them. A
repository whose `.github/labels.conf` says `driver=crew` hands its
bookkeeping and housekeeping to crew's engine, which runs ceremony's
`bin/ceremony-maintain` for it (ceremony docs/CONSUMERS.md, "Engine tools: the
driver and ceremony-maintain"; the engine-tools design, "The engine side
(crew)"). This module is that runner:

  - WHEN. Every five minutes, on its own systemd unit (crew-maintain.timer,
    two minutes off the host tick's grid, so waking never waits on GitHub),
    a `--repo` pass for each repository on driver=crew, resuming from the
    cursor the last pass printed: incremental, and full when there is no
    cursor or once an hour; each repository's hourly full pass is asked for
    in its own slot of the hour. The step has a deadline under the timer,
    least recently attempted repository first (see `tick`). An outbox message that names one item runs `--pr N` or
    `--issue N` at once, from the floor (`Asks`). A push or a `release`
    label change on a pull request runs its `--pr N` at once too, from the
    floor's watch (floor/releaseguard.py), so the release guard's check run
    never waits for the tick.
  - WHICH CEREMONY. The repository's own pin: the ref of its
    `uses: heavy-duty/ceremony/.github/workflows/release.yml@<ref>` line, the
    single pin ceremony's docs name ("Version pinning"). A pin older than
    0.8.0, or one that is not a release tag, is refused and said: there is no
    ceremony-maintain below 0.8.0. Each tag is resolved to its commit and
    that commit fetched once, without a token (ceremony is public), into a
    cached checkout BY COMMIT (`ceremony/<sha>/`) under a host-wide flock;
    the tag is held to the commit it first named (trust on first use,
    `ensure_ceremony`). A pass is handed its commit's directory, which
    nothing renames or removes while it can still be running; a commit no
    pin names any more is pruned once unused for SUPERSEDED_PRUNE_S, and one
    no repository read has pinned for PRUNE_AFTER_S. mikefarah's yq v4 must be on the PATH.
  - WITH WHAT. The engine's App, through `engine.repo_token`: an installation
    token scoped to the one repository, with the write set ceremony needs.
    `CEREMONY_ACTOR` is the App's bot login. No App, no pass: a person's
    login is never borrowed for the engine's writes.
  - ON WHAT. ceremony-maintain takes a token and the checked-out default
    branch, and reads only `.github/labels.conf` from it (labeler.yml and
    every PR fact come through the API, and no PR head is ever checked out).
    So the tree is that one file, read through the API at the default branch
    on every pass (`trees/<owner>.<name>/.github/labels.conf`), never a clone.
  - THE CURSOR is ceremony's opaque token, kept per repository in
    `cursors/<owner>.<name>` and handed back. A pass that exits 0 or 1 prints
    the next one; any other exit keeps the old one.
  - ONE AT A TIME. Every invocation names the same lock file per repository
    (`locks/<owner>.<name>.lock`), so a floor `--pr` pass and a tick's `--repo`
    pass on one repository never overlap: ceremony-maintain itself waits.
  - THE COST of each pass is logged: the installation's core and GraphQL
    budget used across it (from /rate_limit, which costs nothing), its wall
    time, and its exit, as one JSON line in `passes.log`, with the whole
    output of the repository's last pass in `last/`. The installation's budget
    is shared with the board reads, so a number measured while another
    process reads the same installation is an upper bound.

Everything lives under the host state dir's `maintain/`. Stdlib only.
"""

import base64
import fcntl
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
import time

if __name__ == "__main__":  # run as a script by cli/crew: make `floor.` importable
    sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

from floor import engine  # noqa: E402

CEREMONY_REPO = "heavy-duty/ceremony"
MIN_PIN = (0, 8, 0)
PIN_RE = re.compile(
    r"""^[ \t-]*uses:[ \t]*['"]?heavy-duty/ceremony/\.github/workflows/release\.ya?ml@([^\s'"#]+)""",
    re.M | re.I)
TAG_RE = re.compile(r"\A(\d{1,4})\.(\d{1,4})\.(\d{1,4})\Z")
RE_REPO = engine.RE_REPO
DRIVER_RE = re.compile(r"^driver=(.*)$", re.M)


def _env_int(name, default):
    try:
        return int(os.environ.get(name, "") or default)
    except ValueError:
        return default


# A tick's pass waits this long for the repository's lock (a floor --pr pass
# holding it); past it ceremony-maintain exits 4 and the next tick retries.
TICK_LOCK_WAIT_S = _env_int("CREW_MAINTAIN_TICK_LOCK_WAIT_S", 60)
# An outbox ask waits longer: it is one item, and the tick holding the lock
# will be done within its own pass.
ITEM_LOCK_WAIT_S = _env_int("CREW_MAINTAIN_ITEM_LOCK_WAIT_S", 600)
# A pass that runs past this is killed (its lock goes with it) and failed.
PASS_TIMEOUT_S = _env_int("CREW_MAINTAIN_PASS_TIMEOUT_S", 1800)
# A cached ceremony tag no pass has used for this long is removed.
PRUNE_AFTER_S = _env_int("CREW_MAINTAIN_PRUNE_AFTER_S", 86400)
# Fetching a tag needs at least this much free disk under the state dir.
MIN_FREE_BYTES = _env_int("CREW_MAINTAIN_MIN_FREE_BYTES", 256 * 1024 * 1024)
# A tag's checkout past this many bytes is refused (ceremony 0.8.0 is ~3.5 MB).
MAX_TREE_BYTES = 64 * 1024 * 1024
PASSES_LOG_MAX = 1024 * 1024

class OutOfTime(Exception):
    """The step's deadline came before this work could start or finish: the
    repository is deferred to the next step, never counted as refused."""


def time_left(deadline, cap=None, need=1.0):
    """Seconds this call may take: CAP, or what is left of DEADLINE (an
    epoch) when that is less. Raises OutOfTime when under NEED are left."""
    if deadline is None:
        return cap
    left = deadline - time.time()
    if left < need:
        raise OutOfTime("%.0fs left" % max(0, left))
    return left if cap is None else min(cap, left)


class Refused(Exception):
    """A repository the engine will not run, said to the operator. `driver`
    is "crew" when the refusal came after labels.conf was read as
    driver=crew (an old pin, no yq, a ceremony not fetched), None when the
    driver was never read."""
    driver = None


class Unread(Refused):
    """Refused because GitHub would not answer a read just now (STATUS, an
    HTTP status other than 200 or 404): it says nothing about the
    repository, and the same read may succeed in a moment."""

    def __init__(self, msg, status):
        Refused.__init__(self, msg)
        self.status = status


# --------------------------------------------------------------------------
# where it lives
# --------------------------------------------------------------------------

def state_dir():
    return os.environ.get("CREW_MAINTAIN_DIR") or os.path.join(engine.host_state_dir(), "maintain")


def repo_key(repo):
    """owner.name, lowercased: GitHub names are case-insensitive."""
    return repo.lower().replace("/", ".")


def _path(*parts):
    return os.path.join(state_dir(), *parts)


def _write_atomic(path, text, mode=0o644):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".tmp-")
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


# --------------------------------------------------------------------------
# the repository's settings, read at its default branch
# --------------------------------------------------------------------------

def read_file(repo, path, token, deadline=None, ref=None):
    """A file's text at the default branch (or at commit REF), or None when it
    does not exist. Raises Refused on anything else: an unread file is never
    read as absent."""
    st, js = engine._request("GET", "/repos/%s/contents/%s%s" % (repo, path, "?ref=%s" % ref if ref else ""),
                             bearer=token, timeout=time_left(deadline))
    if st == 404:
        return None
    if st != 200:
        raise Unread("could not read %s at its default branch (%s: %s)" % (path, st, engine._gh_message(js)), st)
    if not isinstance(js, dict) or js.get("type") != "file":
        raise Refused("could not read %s at its default branch (%s: %s)"
                      % (path, st, engine._gh_message(js)))
    try:
        return base64.b64decode(js.get("content") or "").decode("utf-8")
    except ValueError:
        raise Refused("%s at its default branch is not UTF-8 text" % path)


def driver_of(conf):
    """crew | actions | another word, from labels.conf's text; actions with no
    line. ceremony-maintain validates the line itself (a typo or a second line
    fails its run); this only decides whether the engine runs it at all."""
    vals = [v.strip() for v in DRIVER_RE.findall(conf or "")]
    return vals[-1] if vals else "actions"


def pin_of(release_yml):
    """The ceremony tag a repository pins, from its release caller's text.
    Raises Refused when there is none, or two disagree."""
    refs = sorted(set(PIN_RE.findall(release_yml or "")))
    if not refs:
        raise Refused("no ceremony pin: .github/workflows/release.yml has no "
                      "`uses: heavy-duty/ceremony/.github/workflows/release.yml@<tag>` line")
    if len(refs) > 1:
        raise Refused("its release callers pin ceremony at %s; one pin governs a repository" % ", ".join(refs))
    return refs[0]


def check_pin(ref):
    """None when REF is a ceremony the engine runs; else why not."""
    m = TAG_RE.match(ref)
    if not m:
        return "ceremony pin %r is not a release tag (X.Y.Z); the engine runs only released ceremony" % ref
    if tuple(int(x) for x in m.groups()) < MIN_PIN:
        return ("ceremony pin %s is older than %s: ceremony-maintain ships at %s — "
                "bump the pin (ceremony-upgrade) before setting driver=crew"
                % (ref, ".".join(map(str, MIN_PIN)), ".".join(map(str, MIN_PIN))))
    return None


def settings(repo, token, deadline=None, ref=None):
    """{"driver", "conf", "pin"} for REPO, at the default branch or at commit
    REF. `pin` is read only for driver=crew. Raises Refused when it cannot be
    run."""
    conf = read_file(repo, ".github/labels.conf", token, deadline, ref)
    if conf is None:
        return {"driver": "actions", "conf": None, "pin": None}
    driver = driver_of(conf)
    if driver != "crew":
        return {"driver": driver, "conf": conf, "pin": None}
    # Everything from here on is refused (or unreachable) for a repository
    # read as driver=crew: the error says so (`driver`), so the engine-down
    # notes judge it whichever read failed.
    try:
        rel = read_file(repo, ".github/workflows/release.yml", token, deadline, ref)
        pin = pin_of(rel)
        why = check_pin(pin)
        if why:
            raise Refused(why)
    except (Refused, engine.EngineError) as e:
        e.driver = "crew"
        raise
    return {"driver": driver, "conf": conf, "pin": pin}


def write_tree(repo, conf):
    """The tree ceremony-maintain is given: the default branch's labels.conf."""
    tree = _path("trees", repo_key(repo))
    _write_atomic(os.path.join(tree, ".github", "labels.conf"), conf)
    return tree


# --------------------------------------------------------------------------
# a cached checkout per ceremony commit; tags map to commits in .pins.json
# --------------------------------------------------------------------------
#
# Checkouts are stored by COMMIT, never by tag: ceremony-maintain fixes its
# root once and runs its actions by path at later steps, so a pass must keep
# the tree it started from to its end. A tag that moves (accepted by the
# operator) points at a new directory; the old one stays, untouched, until
# it has been unused for longer than any pass can run.
SHA_RE = re.compile(r"\A[0-9a-f]{40}\Z")
SUPERSEDED_PRUNE_S = max(3600, PASS_TIMEOUT_S + 600)


def ceremony_dir(sha):
    return os.path.realpath(_path("ceremony", sha))


def _touch(path):
    try:
        with open(path, "a"):
            pass
        os.utime(path, None)
    except OSError:
        pass


def _safe_members(tar):
    """Regular files and directories under the archive's one top directory,
    with that directory stripped, and that directory's name. Links, devices
    and paths that climb out are refused: a tarball is data, and none of
    ceremony's needs them."""
    out, total, top = [], 0, None
    for m in tar.getmembers():
        segs = m.name.split("/")
        if m.name.startswith("/") or ".." in segs:
            raise Refused("the ceremony archive holds a path outside it (%r)" % m.name)
        if top is None:
            top = segs[0]
        elif segs[0] != top:
            raise Refused("the ceremony archive has more than one top directory (%r)" % m.name)
        rel = "/".join(segs[1:])
        if not rel:
            continue
        if m.issym() or m.islnk():
            continue
        if not (m.isfile() or m.isdir()):
            continue
        total += m.size
        if total > MAX_TREE_BYTES:
            raise Refused("the ceremony archive is larger than %d bytes" % MAX_TREE_BYTES)
        out.append((m, rel))
    return out, top


def _sock_of(resp):
    """The socket under an http.client response, or None: reached through
    its buffered reader's raw SocketIO, which CPython has kept for years but
    does not promise, so every step is looked up and may be missing."""
    raw = getattr(getattr(resp, "fp", None), "raw", None)
    sock = getattr(raw, "_sock", None)
    return sock if hasattr(sock, "settimeout") else None


def fetch_tarball(tag, sha, deadline=None):
    """The source archive of commit SHA (what TAG resolved to), as bytes,
    fetched by that SHA rather than the tag's name, so a tag moved in between
    cannot slip another commit in. WITHOUT a token: ceremony is a public
    repository, and no credential of the engine's leaves the API host for
    this (the API answers with a redirect to codeload)."""
    import urllib.request
    import urllib.error
    req = urllib.request.Request("%s/repos/%s/tarball/%s" % (engine.API, CEREMONY_REPO, sha))
    req.add_header("Accept", "application/vnd.github+json")
    req.add_header("User-Agent", "crew-engine")
    try:
        limit = time_left(deadline, 120)
        t_end = time.time() + limit
        with urllib.request.urlopen(req, timeout=limit) as r:
            # The socket timeout is per read: the whole download is held to
            # the deadline too, a chunk at a time, and each read's timeout is
            # what is left of it, so a server that drips and then stalls
            # cannot hold one read past the end.
            sock = _sock_of(r)
            buf = io.BytesIO()
            while buf.tell() <= MAX_TREE_BYTES:
                left = t_end - time.time()
                if left <= 0:
                    time_left(deadline)
                    raise Refused("ceremony %s could not be fetched in %ds" % (tag, limit))
                if sock is not None:
                    try:
                        sock.settimeout(max(0.1, left))
                    except OSError:
                        sock = None
                # read1: what has arrived, not a block until 64 KB or the end
                # (read(n) waits for all n, so a dripping server would run
                # the whole download before the clock was looked at).
                chunk = r.read1(65536)
                if not chunk:
                    break
                buf.write(chunk)
            data = buf.getvalue()
    except urllib.error.HTTPError as e:
        raise Refused("ceremony %s could not be fetched (%s) — is it a published tag?" % (tag, e.code))
    except OSError as e:
        time_left(deadline)               # cut short by the deadline: deferred, not refused
        raise Refused("ceremony %s could not be fetched (%s)" % (tag, getattr(e, "reason", e)))
    if len(data) > MAX_TREE_BYTES:
        raise Refused("the ceremony %s archive is larger than %d bytes" % (tag, MAX_TREE_BYTES))
    return data


# ---- trust on first use: a tag is the commit it first named -----------------
#
# Ceremony's code runs on this host as the account that can read the App's key
# and so mint a token for every installation, a wider blast radius than a
# workflow's one-run token. So a tag is held to the commit it named when the
# engine first fetched it: `ceremony/.pins.json` records tag -> commit SHA
# (outside every tag's checkout, so a prune keeps it), the archive's own
# top directory (`heavy-duty-ceremony-<sha prefix>`) must match that commit,
# and the tag is re-resolved at least once an hour. A tag that now names
# another commit is MOVED: refused, loudly, on every pass until the operator
# checks the tag and removes its entry from .pins.json.
VERIFY_EVERY_S = _env_int("CREW_MAINTAIN_VERIFY_EVERY_S", 3600)


def _pins_path():
    return _path("ceremony", ".pins.json")


def pins():
    try:
        with open(_pins_path(), encoding="utf-8") as f:
            v = json.load(f)
        return v if isinstance(v, dict) else {}
    except (OSError, ValueError):
        return {}


def _pins_put(p):
    _write_atomic(_pins_path(), json.dumps(p, indent=2, sort_keys=True) + "\n", 0o644)


def resolve_tag(tag, deadline=None):
    """The commit SHA ceremony's TAG names now, read without a token."""
    try:
        st, js = engine._request("GET", "/repos/%s/commits/%s" % (CEREMONY_REPO, tag),
                                 timeout=time_left(deadline))
    except engine.EngineError as e:
        raise Refused("ceremony tag %s could not be resolved to a commit (%s)" % (tag, e))
    sha = (js or {}).get("sha") if isinstance(js, dict) else None
    if st != 200 or not isinstance(sha, str) or not re.match(r"\A[0-9a-f]{40}\Z", sha):
        raise Refused("ceremony tag %s could not be resolved to a commit (%s: %s)"
                      % (tag, st, engine._gh_message(js)))
    return sha


def moved_message(tag, was, now_sha):
    return ("CEREMONY TAG MOVED: %s named %s when first fetched and names %s now — refusing to run it. "
            "Check the tag on heavy-duty/ceremony; to accept the new commit, remove the tag's entry from %s "
            "and the next pass fetches and pins it"
            % (tag, was[:12], now_sha[:12], _pins_path()))


FETCH_LOCK_WAIT_S = _env_int("CREW_MAINTAIN_FETCH_LOCK_WAIT_S", 300)


class _FetchLock:
    """ceremony/.fetch.lock, flock'd: one fetch, prune or pin write at a time
    across every process on the host (the step's and the floor's). Waited for
    at most FETCH_LOCK_WAIT_S, and never past DEADLINE (OutOfTime)."""

    def __init__(self, deadline=None):
        self.deadline = deadline

    def __enter__(self):
        root = _path("ceremony")
        os.makedirs(root, exist_ok=True)
        self.fd = os.open(os.path.join(root, ".fetch.lock"), os.O_RDWR | os.O_CREAT, 0o644)
        give_up = time.time() + FETCH_LOCK_WAIT_S
        while True:
            try:
                fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return self
            except OSError:
                pass
            try:
                time_left(self.deadline)
                if time.time() > give_up:
                    raise Refused("another process has held %s for %ds (a fetch that hangs?)"
                                  % (os.path.join(root, ".fetch.lock"), FETCH_LOCK_WAIT_S))
            except BaseException:
                os.close(self.fd)
                raise
            time.sleep(0.1)

    def __exit__(self, *exc):
        try:
            fcntl.flock(self.fd, fcntl.LOCK_UN)
        finally:
            os.close(self.fd)


def _marker_sha(marker):
    try:
        with open(marker, encoding="utf-8") as f:
            parts = f.read().split()
        return parts[1] if len(parts) > 1 and SHA_RE.match(parts[1]) else None
    except OSError:
        return None


def _fetch_into(tag, sha, final, log, deadline):
    """Fetch commit SHA (what TAG names) and unpack it as FINAL, complete
    with its `.crew-complete` marker, or raise. Under the fetch lock."""
    root = _path("ceremony")
    free = shutil.disk_usage(root).free
    if free < MIN_FREE_BYTES:
        raise Refused("only %d MB free under %s; fetching ceremony %s needs %d MB"
                      % (free // 2**20, root, tag, MIN_FREE_BYTES // 2**20))
    data = fetch_tarball(tag, sha, deadline)
    tmp = tempfile.mkdtemp(dir=root, prefix=".tmp-%s-" % sha[:12])
    try:
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tar:
            members, top = _safe_members(tar)
            short = (top or "").rsplit("-", 1)[-1]
            if len(short) < 7 or not sha.startswith(short):
                raise Refused("the ceremony %s archive is commit %r, not %s, which the tag names"
                              % (tag, short, sha[:12]))
            for m, rel in members:
                dest = os.path.join(tmp, rel)
                if m.isdir():
                    os.makedirs(dest, exist_ok=True)
                    continue
                os.makedirs(os.path.dirname(dest), exist_ok=True)
                src = tar.extractfile(m)
                with open(dest, "wb") as f:
                    shutil.copyfileobj(src, f)
                os.chmod(dest, 0o755 if m.mode & 0o111 else 0o644)
        if not os.path.isfile(os.path.join(tmp, "bin", "ceremony-maintain")):
            raise Refused("ceremony %s has no bin/ceremony-maintain" % tag)
        with open(os.path.join(tmp, ".crew-complete"), "w") as f:
            f.write("%s %s fetched %s\n" % (tag, sha, time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())))
        if os.path.isdir(final):
            shutil.rmtree(final)      # no marker, under the lock: an unpack that died
        os.rename(tmp, final)
        tmp = None
        if log:
            log("ceremony %s (%s) fetched into %s" % (tag, sha[:12], final))
    except (tarfile.TarError, EOFError, OSError) as e:
        raise Refused("the ceremony %s archive did not unpack (%s)" % (tag, e))
    finally:
        if tmp:
            shutil.rmtree(tmp, ignore_errors=True)


def ensure_ceremony(tag, log=None, deadline=None):
    """The checkout of the commit ceremony TAG names, as a real path, held to
    the commit the tag first named. Its `.used` stamp is touched on every
    call, which is what pruning reads. A pinned tag whose checkout is there
    costs no request; a missing one is re-fetched after checking the tag
    still names the pinned commit. A tag with no pin (first use, or the
    operator accepting a moved tag by deleting its entry) is resolved and
    pinned to what it names now. A complete checkout is never replaced,
    renamed or removed here: a pass may be running from it."""
    if check_pin(tag):
        raise Refused(check_pin(tag))
    os.makedirs(_path("ceremony"), exist_ok=True)
    with _FetchLock(deadline):
        pinned = pins().get(tag) or {}
        if pinned.get("moved"):
            raise Refused(moved_message(tag, pinned.get("sha", "?"), pinned["moved"]))
        sha = pinned.get("sha") if SHA_RE.match(str(pinned.get("sha") or "")) else None
        if not (sha and os.path.isfile(os.path.join(_path("ceremony", sha), ".crew-complete"))):
            now_sha = resolve_tag(tag, deadline)
            if sha and now_sha != sha:
                p = pins()
                p[tag] = dict(pinned, moved=now_sha)
                _pins_put(p)
                if log:
                    log(moved_message(tag, sha, now_sha))
                raise Refused(moved_message(tag, sha, now_sha))
            sha = now_sha
            final = _path("ceremony", sha)
            if not os.path.isfile(os.path.join(final, ".crew-complete")):
                _fetch_into(tag, sha, final, log, deadline)
            if pinned.get("sha") != sha:
                p = pins()
                p[tag] = {"sha": sha, "first": int(time.time()), "verified": int(time.time())}
                _pins_put(p)
                if pinned and log:
                    log("ceremony %s now pinned to %s" % (tag, sha[:12]))
        final = ceremony_dir(sha)
        _touch(os.path.join(final, ".used"))
    return final


def verify_pins(now=None, log=None, deadline=None):
    """Re-resolve each pinned tag not checked for VERIFY_EVERY_S; mark a tag
    that now names another commit MOVED (every later pass refuses it).
    Returns [(tag, message)] for each newly moved one. An unresolvable tag is
    left for the next check: a GitHub hiccup, or GitHub unreachable, is not a
    moved tag. Stops, keeping what it learnt, when DEADLINE comes."""
    now = time.time() if now is None else now
    out = []
    with _FetchLock(deadline):
        p = pins()
        changed = False
        for tag, rec in sorted(p.items()):
            if not isinstance(rec, dict) or rec.get("moved") or not rec.get("sha"):
                continue
            if now - float(rec.get("verified") or 0) < VERIFY_EVERY_S:
                continue
            try:
                sha = resolve_tag(tag, deadline)
            except Refused:
                continue
            except OutOfTime:
                break
            changed = True
            if sha != rec["sha"]:
                rec["moved"] = sha
                msg = moved_message(tag, rec["sha"], sha)
                out.append((tag, msg))
                if log:
                    log(msg)
            else:
                rec["verified"] = int(now)
        if changed:
            _pins_put(p)
    return out


def _dir_bytes(d):
    total = 0
    for root, _dirs, files in os.walk(d):
        for fn in files:
            try:
                total += os.lstat(os.path.join(root, fn)).st_size
            except OSError:
                pass
    return total


def prune(keep=(), now=None, deadline=None):
    """Remove cached checkouts no pass can be using. KEEP is the tags the
    step's repositories pin; their commits stay. A commit no pin names any
    more (its tag moved and was accepted) goes once unused for
    SUPERSEDED_PRUNE_S, longer than any pass runs; a pinned commit none of
    KEEP names, once unused for PRUNE_AFTER_S (its pin stays, so a re-fetch
    is held to the same commit). A directory of the old by-tag layout is
    never handed to a pass again and goes like a superseded one, and an
    unpack leftover after an hour. Returns [(name, bytes freed)]."""
    now = time.time() if now is None else now
    root = _path("ceremony")
    out = []
    try:
        names = os.listdir(root)
    except OSError:
        return out
    with _FetchLock(deadline):
        p = pins()
        pinned = {r.get("sha") for r in p.values() if isinstance(r, dict)}
        kept = {(p.get(tg) or {}).get("sha") for tg in keep}
        for name in sorted(names):
            d = os.path.join(root, name)
            if not os.path.isdir(d) or name in kept:
                continue
            if name.startswith(".tmp-"):
                if now - os.stat(d).st_mtime > 3600:
                    out.append((name, _dir_bytes(d)))
                    shutil.rmtree(d, ignore_errors=True)
                continue
            try:
                used = os.stat(os.path.join(d, ".used")).st_mtime
            except OSError:
                used = os.stat(d).st_mtime
            limit = PRUNE_AFTER_S if (SHA_RE.match(name) and name in pinned) else SUPERSEDED_PRUNE_S
            if now - used > limit:
                tags = sorted(tg for tg, r in p.items() if isinstance(r, dict) and r.get("sha") == name)
                label = "%s (%s)" % (name[:12], ", ".join(tags)) if SHA_RE.match(name) else name
                out.append((label, _dir_bytes(d)))
                shutil.rmtree(d, ignore_errors=True)
    return out


def cache_bytes():
    return _dir_bytes(_path("ceremony"))


# --------------------------------------------------------------------------
# the cursor
# --------------------------------------------------------------------------

def cursor_get(repo):
    try:
        with open(_path("cursors", repo_key(repo)), encoding="utf-8") as f:
            v = f.read().strip()
    except OSError:
        return ""
    return v if re.match(r"\A[A-Za-z0-9._:-]{1,200}\Z", v) else ""


def cursor_put(repo, token):
    _write_atomic(_path("cursors", repo_key(repo)), token + "\n")


# --------------------------------------------------------------------------
# one pass
# --------------------------------------------------------------------------

def rate(token, deadline=None):
    """{"core": (used, reset), "graphql": (used, reset)}, or None unread.
    GitHub does not count a /rate_limit call against the limit. Unread, too,
    when DEADLINE leaves no time for it (at most RATE_TIMEOUT_S)."""
    try:
        st, js = engine._request("GET", "/rate_limit", bearer=token,
                                 timeout=time_left(deadline, RATE_TIMEOUT_S))
    except (engine.EngineError, OutOfTime):
        return None
    if st != 200 or not isinstance(js, dict):
        return None
    res = js.get("resources") or {}
    out = {}
    for k in ("core", "graphql"):
        r = res.get(k) or {}
        if "used" in r and "reset" in r:
            out[k] = (int(r["used"]), int(r["reset"]))
    return out or None


RATE_TIMEOUT_S = 5


def cost(before, after):
    """{"core": n, "graphql": n} used between two rate() reads; a bucket whose
    window reset in between, or that either read missed, is None."""
    out = {}
    for k in ("core", "graphql"):
        b, a = (before or {}).get(k), (after or {}).get(k)
        out[k] = a[0] - b[0] if a and b and a[1] == b[1] and a[0] >= b[0] else None
    return out


def child_env(tok):
    """ceremony-maintain's environment: the App's token, its bot login, and
    nothing that says Actions (ceremony reads an empty GITHUB_WORKFLOW as
    "outside Actions")."""
    env = {k: v for k, v in os.environ.items()
           if not k.startswith("GITHUB_") and k not in ("GH_TOKEN", "GH_ENTERPRISE_TOKEN", "CEREMONY_ACTOR")}
    env.update({"GH_TOKEN": tok["token"], "GH_HOST": "github.com", "GH_PROMPT_DISABLED": "1",
                "GH_NO_UPDATE_NOTIFIER": "1", "CEREMONY_ACTOR": tok.get("actor") or ""})
    return env


def parse_output(text):
    """{"mode", "cursor", "failed": [steps]} from ceremony-maintain's
    `maintain:` lines, the ones its stable interface lets a driver parse."""
    mode, cur, failed = None, None, []
    for line in text.splitlines():
        if not line.startswith("maintain: "):
            continue
        rest = line[len("maintain: "):]
        m = re.match(r"pass (full|incremental) ", rest)
        if m:
            mode = m.group(1)
        m = re.match(r"cursor (\S+)\s*$", rest)
        if m:
            cur = m.group(1)
        m = re.match(r"step (\S+) failed", rest)
        if m:
            failed.append(m.group(1))
    return {"mode": mode, "cursor": cur, "failed": failed}


def _log_pass(rec):
    path = _path("passes.log")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    try:
        if os.path.getsize(path) > PASSES_LOG_MAX:
            os.replace(path, path + ".1")
    except OSError:
        pass
    with open(path, "a", encoding="utf-8") as f:
        f.write(json.dumps(rec, sort_keys=True) + "\n")


# ---- the host's tools ---------------------------------------------------------
#
# Ceremony's labels-scope.sh reads a repository's .github/labeler.yml with
# `yq -o=json`, mikefarah's yq v4 (the Python yq of the same name takes other
# arguments). Without it every pass on such a repository fails its scope step,
# so a pass is refused up front, by name, instead.
_YQ_OK = {}


def yq_check(path=None, deadline=None):
    """None when the PATH's yq is mikefarah's v4; else why not. A success is
    remembered for the process (per PATH); a failure is checked again."""
    path = os.environ.get("PATH", "") if path is None else path
    if _YQ_OK.get(path):
        return None
    try:
        p = subprocess.run(["yq", "--version"], capture_output=True, text=True, timeout=time_left(deadline, 20),
                           env=dict(os.environ, PATH=path))
        said = ((p.stdout or "") + (p.stderr or "")).strip()
    except FileNotFoundError:
        said = None
    except (OSError, subprocess.TimeoutExpired) as e:
        said = "unrunnable (%s)" % e
    if said is not None and "mikefarah" in said and re.search(r"\bversion v?4\.\d+", said):
        _YQ_OK[path] = True
        return None
    found = "no yq on the PATH" if said is None else "found %r" % said.splitlines()[0][:80] if said else "yq said nothing"
    return ("the engine host needs mikefarah yq v4 for labels-scope (ceremony reads labeler.yml with "
            "`yq -o=json`): %s — install it system-wide (https://github.com/mikefarah/yq)" % found)


# ---- staggered hourly full passes ------------------------------------------------
#
# Ceremony runs a full pass once an hour from the cursor. Every repository's
# cursor is born on the same tick, so left alone their full passes align, and
# one tick carries all of them. Crew asks for each repository's full pass with
# --full in its own five-minute slot of the hour (FULL_SLOTS slots, by a hash
# of the name), once the last full pass is at least FULL_MIN_GAP_S old. A slot
# a tick missed is covered by ceremony's own hourly rule.
FULL_SLOTS = 12
FULL_SLOT_S = 300
FULL_MIN_GAP_S = 1800


def full_slot(repo):
    return int(hashlib.sha1(repo.lower().encode()).hexdigest(), 16) % FULL_SLOTS


def full_due(repo, now=None):
    """True when the engine asks REPO's tick pass to be full (--full)."""
    now = time.time() if now is None else now
    if not cursor_get(repo):
        return False                      # ceremony's pass is full anyway
    last = last_full(repo)
    if last is not None and now - last < FULL_MIN_GAP_S:
        return False
    return (int(now) - full_slot(repo) * FULL_SLOT_S) % 3600 < FULL_SLOT_S


def last_full(repo):
    try:
        with open(_path("full", repo_key(repo)), encoding="utf-8") as f:
            return float(f.read().strip())
    except (OSError, ValueError):
        return None


EXIT_WORDS = {0: "ok", 1: "a step failed", 2: "usage or configuration error", 3: "driver is not crew",
              4: "the repository's lock was held"}


def run(repo, pr=None, issue=None, lock_wait=None, dry_run=False, full=False, timeout=None, deadline=None):
    """One ceremony-maintain pass over REPO: the whole board, or one item.
    Returns the pass record (also appended to passes.log). Raises Refused
    when the repository cannot be run (no App, not installed, a missing
    grant, an old or missing pin, an unreadable labels.conf).

    DEADLINE (an epoch, the step's) bounds everything: each call before the
    pass gets what is left; the pass itself starts only with PASS_MIN_S
    left, after a reserve for the cost read that follows it, and is killed
    at the deadline. OutOfTime when it came first: nothing was run."""
    if not RE_REPO.match(repo or ""):
        raise Refused("%r is not OWNER/NAME" % (repo,))
    try:
        tok = engine.repo_token(repo, deadline=deadline)
    except engine.EngineError as e:
        time_left(deadline)               # a call cut short by the deadline is not a refusal
        raise Refused(str(e))
    if tok is None:
        raise Refused("the engine has no GitHub App: ceremony-maintain writes as the App, never as a person "
                      "(crew engine set, or the floor's Credentials → Engine)")
    try:
        s = settings(repo, tok["token"], deadline)
    except engine.EngineError as e:
        time_left(deadline)
        r = Refused(str(e))
        r.driver = getattr(e, "driver", None)
        raise r
    if s["driver"] != "crew":
        return {"repo": repo, "skipped": "driver=%s" % s["driver"]}
    try:
        why = yq_check(deadline=deadline)
        if why:
            raise Refused(why)
        cdir = ensure_ceremony(s["pin"], deadline=deadline)
    except Refused as e:
        e.driver = "crew"
        raise
    tree = write_tree(repo, s["conf"])
    scope = "pr:%s" % pr if pr else "issue:%s" % issue if issue else "repo"
    argv = ["bash", os.path.join(cdir, "bin", "ceremony-maintain"), "--repo", repo, "--tree", tree,
            "--lock", _path("locks", repo_key(repo) + ".lock"),
            "--lock-wait", str(lock_wait if lock_wait is not None else
                               (ITEM_LOCK_WAIT_S if (pr or issue) else TICK_LOCK_WAIT_S))]
    cursor_in = ""
    if pr:
        argv += ["--pr", str(int(pr))]
    elif issue:
        argv += ["--issue", str(int(issue))]
    else:
        cursor_in = cursor_get(repo)
        if cursor_in:
            argv += ["--cursor", cursor_in]
        if full:
            argv.append("--full")
    if dry_run:
        argv.append("--dry-run")
    os.makedirs(_path("locks"), exist_ok=True)
    before = rate(tok["token"], deadline)
    # What is left, recomputed now, less a reserve for the cost read after.
    cap = PASS_TIMEOUT_S if timeout is None else timeout
    limit = cap if deadline is None else min(cap, time_left(deadline, need=PASS_MIN_S + RATE_TIMEOUT_S)
                                                  - RATE_TIMEOUT_S)
    limit = max(1, int(limit))
    i = argv.index("--lock-wait") + 1
    argv[i] = str(max(1, min(int(argv[i]), limit - 1)))
    t0 = time.time()
    proc = subprocess.Popen(argv, env=child_env(tok), stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            text=True, cwd=tree, start_new_session=True)
    try:
        out, _ = proc.communicate(timeout=limit)
        rc = proc.returncode
    except subprocess.TimeoutExpired:
        # The whole group: ceremony-maintain's gh children too, and with
        # them the repository's lock.
        try:
            os.killpg(proc.pid, 9)
        except OSError:
            proc.kill()
        out, _ = proc.communicate()
        rc = 124
        out = (out or "") + "\nmaintain-runner: killed after %ds\n" % limit
    out = out or ""
    secs = round(time.time() - t0, 1)
    after = rate(tok["token"], deadline)
    parsed = parse_output(out)
    cursor_out = None
    if not (pr or issue) and rc in (0, 1) and parsed["cursor"] and not dry_run:
        cursor_put(repo, parsed["cursor"])
        cursor_out = parsed["cursor"]
        if parsed["mode"] == "full":
            _write_atomic(_path("full", repo_key(repo)), "%d\n" % int(t0))
    c = cost(before, after)
    rec = {"at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "repo": repo, "scope": scope,
           "mode": parsed["mode"], "ceremony": s["pin"], "commit": os.path.basename(cdir)[:12], "exit": rc,
           "result": EXIT_WORDS.get(rc, "killed" if rc == 124 else "exit %d" % rc),
           "failed_steps": parsed["failed"], "secs": secs,
           "api_core": c["core"], "api_graphql": c["graphql"],
           "cursor_kept": bool(cursor_out), "lost": tok.get("lost") or [], "dry_run": bool(dry_run)}
    _log_pass(rec)
    last = _path("last", "%s.%s.log" % (repo_key(repo), "repo" if scope == "repo" else "item"))
    _write_atomic(last, out)
    return rec


def describe(rec):
    """One line for the tick's log and the floor's."""
    if rec.get("skipped"):
        return "%s: not maintained — %s" % (rec["repo"], rec["skipped"])
    api = []
    for k in ("core", "graphql"):
        v = rec.get("api_" + k)
        api.append("%s %s" % (k, "?" if v is None else v))
    line = "%s: maintain %s %s (ceremony %s) %s in %ss — API %s" % (
        rec["repo"], rec.get("mode") or "?", rec["scope"], rec["ceremony"], rec["result"],
        rec["secs"], ", ".join(api))
    if rec.get("failed_steps"):
        line += "; failed: %s" % " ".join(rec["failed_steps"])
    if rec.get("lost"):
        line += "; degraded: %s" % "; ".join(engine.MAINTAIN_LOSS.get(p, p) for p in rec["lost"])
    if rec.get("dry_run"):
        line += " [dry run]"
    return line


# --------------------------------------------------------------------------
# the maintain step: every repository on driver=crew, host-wide
# --------------------------------------------------------------------------

# The maintain step is its own systemd unit (crew-maintain.timer, two minutes
# off the tick's five-minute grid; the CLI's maintain verb), so waking never waits on
# GitHub: the tick unit runs none of this, systemd never starts a second
# oneshot while one runs, and maintain/tick.lock guards a hand-run beside it.
# The step has a DEADLINE, TICK_BUDGET_S from its start, under the timer's
# five minutes: every call it makes (the token, the settings, yq, the tag's
# commit, the archive, the fetch lock, the cost reads) gets what is left, a
# pass starts only with PASS_MIN_S left and is killed at the deadline, and
# the pins' re-check runs only with VERIFY_MIN_S left. Repositories run in
# order of their last attempt, oldest first: one the deadline deferred goes
# first next step.
TICK_BUDGET_S = _env_int("CREW_MAINTAIN_TICK_BUDGET_S", 240)
TICK_PASS_TIMEOUT_S = _env_int("CREW_MAINTAIN_TICK_PASS_TIMEOUT_S", 180)
PASS_MIN_S = _env_int("CREW_MAINTAIN_PASS_MIN_S", 20)
VERIFY_MIN_S = 10


def _attempts():
    try:
        with open(_path("attempts.json"), encoding="utf-8") as f:
            v = json.load(f)
        return v if isinstance(v, dict) else {}
    except (OSError, ValueError):
        return {}


def rotation(repos):
    """REPOS, least recently attempted first (never attempted before all),
    registry order breaking ties."""
    seen = _attempts()
    idx = {r: i for i, r in enumerate(repos)}
    return sorted(repos, key=lambda r: (float(seen.get(repo_key(r), 0) or 0), idx[r]))


def _attempted(repo, at):
    a = _attempts()
    a[repo_key(repo)] = at
    _write_atomic(_path("attempts.json"), json.dumps(a, sort_keys=True) + "\n")


class _TickLock:
    """maintain/tick.lock, non-blocking: one maintain step at a time; one that
    finds the last still running skips its own."""

    def __enter__(self):
        os.makedirs(state_dir(), exist_ok=True)
        self.fd = os.open(_path("tick.lock"), os.O_RDWR | os.O_CREAT, 0o644)
        try:
            fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            self.held = True
        except OSError:
            self.held = False
        return self

    def __exit__(self, *exc):
        os.close(self.fd)


def _dry_line(repo, deadline, keep):
    tok = engine.repo_token(repo, deadline=deadline)
    if tok is None:
        raise Refused("the engine has no GitHub App")
    s = settings(repo, tok["token"], deadline)
    if s["driver"] != "crew":
        return "%s: not maintained — driver=%s" % (repo, s["driver"])
    keep.add(s["pin"])
    why = yq_check(deadline=deadline)
    return "%s: would run ceremony %s's ceremony-maintain --repo (%s)%s" % (
        repo, s["pin"],
        ("cursor %s%s" % (cursor_get(repo), ", --full" if full_due(repo) else ""))
        if cursor_get(repo) else "full: no cursor",
        (" — but " + why) if why else "")


# --------------------------------------------------------------------------
# the engine is down: the sentinel says so (the design: no automatic
# fallback, no heartbeat: the engine alerts and a human acts)
# --------------------------------------------------------------------------
#
# Each tick step notes, per fleet, when it ran and which repositories it was
# given (its REACH), and, per repository it attempted, what the pass did
# (`health.json`): its driver as last read, when a pass last RAN (exit 0, or
# 1: a step failed but the board was walked), and, while none has, since
# when, why not, and how many attempts in a row (`misses`). Each fleet also
# counts its attempts that failed since its last pass that ran, whichever
# repository. The sentinel, run by the host tick on its own unit, reads it
# (`findings`). A repository of a scheduled fleet's registry, in a step's
# reach, last read as driver=crew, opens an `engine-down` finding when no
# pass has run on it for DOWN_MARGIN_S (ENGINE_DOWN_S plus one step) AND
#
#   - its last DOWN_MISSES attempts failed, however far apart (a big fleet's
#     rotation, slowed by failures, may reach it once an hour); or
#   - every attempt in its fleet failed for DOWN_MARGIN_S, DOWN_MISSES or
#     more of them, whichever repositories: an outage that slows the step
#     until each repository is reached rarely still alerts within the
#     margin; or
#   - no step of its fleet has run for DOWN_MARGIN_S (crew-maintain.timer
#     stopped, a step hung, the App removed): the notes simply stop. Each
#     fleet's step is its own, so a step run by hand for one fleet
#     never stands in for another's.
#
# Critical: it goes through the fleet's alert channel when it opens and
# clears, and stands in Needs you. Staleness is by membership: a repository
# no fleet's last step was given (out of the registry, its fleet off the
# schedule) is not judged, and one that joins a fleet's reach starts afresh;
# a fleet's step back after DOWN_MARGIN_S away restarts its counters. Notes
# unreadable: an `engine-blind` finding, the open engine-down findings kept;
# the next note moves the file aside and starts afresh, and judging waits
# DOWN_MARGIN_S for the fresh notes. A host that is down alerts nothing from
# itself.

ENGINE_DOWN_S = _env_int("CREW_MAINTAIN_DOWN_S", 900)
STEP_S = 300                          # crew-maintain.timer's period
DOWN_MARGIN_S = ENGINE_DOWN_S + STEP_S
DOWN_MISSES = 3
HEALTH_ERROR_MAX = 300
HEALTH_FORGET_S = 7 * 86400           # a note unattempted this long is dropped


class HealthUnreadable(Exception):
    """health.json exists but is not the notes."""


def _health_path(state=None):
    return os.path.join(state, "maintain", "health.json") if state else _path("health.json")


def health_doc(state=None):
    """{"reach", "repos", ...} as the tick steps left it; an empty one when
    there is no file. Raises HealthUnreadable for one that is not the notes."""
    path = _health_path(state)
    try:
        with open(path, encoding="utf-8") as f:
            v = json.load(f)
    except FileNotFoundError:
        return {"repos": {}}
    except (OSError, ValueError) as e:
        raise HealthUnreadable("%s: %s" % (path, e))
    if not isinstance(v, dict) or not isinstance(v.get("repos", {}), dict):
        raise HealthUnreadable("%s is not the engine's notes" % path)
    v.setdefault("repos", {})
    return v


def health(state=None):
    """{repo (lower): note}; {} when unreadable."""
    try:
        return health_doc(state)["repos"]
    except HealthUnreadable:
        return {}


def _health_update(fn):
    """Apply FN to the notes and write them. An unreadable file is moved
    aside first (`health.json.unreadable-<epoch>`) and the notes start
    afresh, `reset_at` marking when. Never raises: a note that cannot be
    written must not stop the step."""
    try:
        try:
            doc = health_doc()
        except HealthUnreadable:
            now = int(time.time())
            try:
                os.replace(_health_path(), "%s.unreadable-%d" % (_health_path(), now))
            except OSError:
                pass
            doc = {"repos": {}, "reset_at": now}
        fn(doc)
        _write_atomic(_health_path(), json.dumps(doc, sort_keys=True, indent=1) + "\n")
    except Exception:                                       # noqa: BLE001
        pass


def _afresh(n):
    """A note started over: only the driver it was last read with, and its
    last attempt (so a week unattempted still drops it)."""
    if not isinstance(n, dict):
        return {}
    return {k: n[k] for k in ("driver", "attempt", "repo") if k in n and (k != "attempt" or isinstance(n[k], int))}


def health_step(fleet, repos, at):
    """Note that FLEET's tick step ran, given REPOS (before any attempt). A
    repository new to the fleet's reach starts afresh (membership, never
    time, decides). The fleet's counters start over when its last step was
    DOWN_MARGIN_S ago or more: they speak of its recent attempts only."""
    keys = sorted({r.strip().lower() for r in repos if r.strip()})

    def stale(n):
        if not isinstance(n, dict):
            return True
        a = n.get("attempt")
        return a is not None and (not isinstance(a, int) or at - a > HEALTH_FORGET_S)

    def fn(doc):
        for k in [k for k, n in doc["repos"].items() if stale(n)]:
            del doc["repos"][k]
        reach = doc.setdefault("reach", {})
        for f in [f for f, r in reach.items()
                  if f != fleet and (not isinstance(r, dict) or not isinstance(r.get("at"), int)
                                     or at - r["at"] > HEALTH_FORGET_S)]:
            del reach[f]
        prev = reach.get(fleet) if isinstance(reach.get(fleet), dict) else None
        back = prev is None or not isinstance(prev.get("at"), int) or at - prev["at"] >= DOWN_MARGIN_S
        if prev is not None:
            was = set(prev.get("repos") or [])
            for k in keys:
                if k in doc["repos"] and k not in was:
                    doc["repos"][k] = _afresh(doc["repos"][k])
        r = {"at": int(at), "repos": keys, "failures": 0, "failing_since": None}
        if not back:
            r["failures"] = int(prev.get("failures") or 0)
            r["failing_since"] = prev.get("failing_since")
        reach[fleet] = r
    _health_update(fn)


def health_note(repo, at, rec=None, driver=None, error=None):
    """Note one tick attempt on REPO: REC, the pass record run() returned,
    or a refusal (ERROR, and DRIVER when it was read). Counts it toward every
    fleet whose reach holds REPO."""
    def fn(doc):
        key = repo.lower()
        old = doc["repos"].get(key)
        n = dict(old) if isinstance(old, dict) else {}
        if "attempt" in n and not isinstance(n["attempt"], int):
            n = _afresh(n)
        n["repo"], n["attempt"] = repo, int(at)
        err = error
        if rec is not None and rec.get("skipped"):
            n["driver"] = rec["skipped"].split("=", 1)[-1]
            ok = True
        elif rec is not None and rec.get("exit") == 3:
            n["driver"] = "not crew (ceremony-maintain exit 3)"
            ok = True
        elif rec is not None:
            n["driver"] = "crew"
            ok = rec.get("exit") in (0, 1)
            err = None if ok else describe(rec)
        else:
            if driver:
                n["driver"] = driver
            ok = False
        if ok:
            n["ran"] = int(at)
            for k in ("error", "failing_since", "misses"):
                n.pop(k, None)
        else:
            n["error"] = (err or "no reason given")[:HEALTH_ERROR_MAX]
            n.setdefault("failing_since", int(at))
            n["misses"] = int(n.get("misses") or 0) + 1
        doc["repos"][key] = n
        if n.get("driver") != "crew":
            return                    # another driver's skip is no evidence about the engine
        for r in (doc.get("reach") or {}).values():
            if not isinstance(r, dict) or key not in (r.get("repos") or []):
                continue
            if ok:
                r["failures"], r["failing_since"] = 0, None
            else:
                r["failures"] = int(r.get("failures") or 0) + 1
                r["failing_since"] = r.get("failing_since") or int(at)
    _health_update(fn)


_SCHEDULE_OFF_RE = re.compile(r"""^[ \t]*HOST_SCHEDULE=["']?off""", re.M)


def scheduled_repos(fleets):
    """{repo (lower): fleet} for every scheduled fleet's work registry, as
    the timer walks them (shared/lib/host/maintain.sh fleet_walk_registries):
    a fleet with HOST_SCHEDULE=off is not maintained by the timer. A
    repository in two fleets is routed to the first by name."""
    out = {}
    for fleet, fdir in sorted(fleets.items()):
        try:
            with open(os.path.join(fdir, "fleet.conf"), encoding="utf-8") as f:
                if _SCHEDULE_OFF_RE.search(f.read()):
                    continue
        except OSError:
            pass
        try:
            with open(os.path.join(fdir, "repos.txt"), encoding="utf-8") as f:
                for line in f:
                    line = line.strip()
                    if line and not line.startswith("#"):
                        out.setdefault(line.split()[0].lower(), fleet)
        except OSError:
            continue
    return out


def _ago(s):
    s = max(0, int(s))
    return "%d h %02d min" % (s // 3600, s % 3600 // 60) if s >= 3600 else "%d min" % (s // 60)


def _kept(was):
    return [{"kind": f["kind"], "subject": f["subject"], "severity": f["severity"], "what": f["what"],
             "evidence": f.get("evidence") or {}, "human": f.get("needs_human", True), "fleet": f.get("fleet", "")}
            for f in (was or {}).values() if isinstance(f, dict) and f.get("kind") == "engine-down"]


def _blind(was, why, at=None):
    return _kept(was) + [{"kind": "engine-blind", "subject": "health", "severity": "warn", "human": True,
                          "fleet": "",
                          "what": "the engine's maintain notes are %s; the engine-down findings stay open until "
                                  "fresh notes can judge them" % why,
                          "evidence": {"why": why, "reset_at": at, "judging_from": at and at + DOWN_MARGIN_S}}]


def _judge(key, n, reg, reach, now):
    """The engine-down finding for one note, or None."""
    if key not in reg or n.get("driver") != "crew":
        return None
    mine = [r for r in reach.values() if isinstance(r, dict) and key in (r.get("repos") or [])]
    if not mine:
        return None                   # no fleet's last step was given it: not this engine's board now
    ran, attempt = n.get("ran"), int(n.get("attempt") or 0)
    since = ran or n.get("failing_since") or attempt
    if not since or now - since < DOWN_MARGIN_S:
        return None
    step = max([int(r.get("at") or 0) for r in mine] or [0])
    # Only a fleet still stepping speaks for its repositories: a fleet that
    # stopped (removed, off the schedule) keeps its last counters, stale.
    down = [r for r in mine if now - int(r.get("at") or 0) < DOWN_MARGIN_S and r.get("failing_since")
            and now - int(r["failing_since"]) >= DOWN_MARGIN_S and int(r.get("failures") or 0) >= DOWN_MISSES]
    if now - step >= DOWN_MARGIN_S:
        why = "no maintain step has run for it for %s (crew-maintain.timer stopped, a step hung, or the engine " \
              "without its App)" % _ago(now - step)
    elif int(n.get("misses") or 0) >= DOWN_MISSES:
        why = "its last %d attempts failed, the last: %s" % (int(n["misses"]), n.get("error") or "no reason given")
    elif down:
        r = down[0]
        why = "every attempt in its fleet has failed for %s (%d of them)%s" % (
            _ago(now - int(r["failing_since"])), int(r["failures"]),
            ", its own last: %s" % n["error"] if n.get("error") else "")
    else:
        return None
    repo = n.get("repo") or key
    return {"kind": "engine-down", "subject": repo, "severity": "critical", "human": True, "fleet": reg[key],
            "what": "the engine has %s: %s. Its board is not updating: dispatch the sweep from its Actions tab, "
                    "or set driver=actions in its labels.conf to hand it back"
                    % (("not maintained %s for %s" if ran else "never maintained %s (failing for %s)")
                       % (repo, _ago(now - since)), why),
            "evidence": {"last_ran": ran, "last_attempt": attempt, "last_step": step,
                         "failing_since": n.get("failing_since"), "misses": n.get("misses"),
                         "fleet_failures": max([int(r.get("failures") or 0) for r in mine] or [0]),
                         "error": n.get("error"), "down_after_s": DOWN_MARGIN_S}}


def findings(state_dir, fleets, now=None, was=None):
    """The sentinel's engine-down findings (see above). WAS is the sentinel's
    open set: kept while the notes cannot judge them."""
    now = now or time.time()
    try:
        doc = health_doc(state_dir)
    except HealthUnreadable as e:
        return _blind(was, "unreadable (%s)" % e)
    reset = doc.get("reset_at")
    if isinstance(reset, int) and now - reset < DOWN_MARGIN_S:
        return _blind(was, "fresh since %s, after an unreadable file was moved aside" % time.strftime(
            "%Y-%m-%dT%H:%M:%SZ", time.gmtime(reset)), reset)
    reg = scheduled_repos(fleets)
    reach = doc.get("reach") if isinstance(doc.get("reach"), dict) else {}
    out = []
    for key, n in sorted(doc["repos"].items()):
        try:
            f = _judge(key, n, reg, reach, now)
        except Exception:                                   # noqa: BLE001 — one bad note never hides the rest
            continue
        if f:
            out.append(f)
    return out


def tick(repos, dry_run=False, out=None, budget=None, reach=None):
    """A --repo pass for each of REPOS that is driver=crew, oldest attempt
    first, all within BUDGET seconds of the call; then the pins re-checked
    (when time is left), and, if every repository was read, the tags none of
    them pinned pruned. Prints one line per repository. Returns 1 when a pass
    failed (exit 1, 2, killed), a repository was refused or a tag moved,
    else 0."""
    out = out or sys.stdout
    budget = TICK_BUDGET_S if budget is None else budget
    deadline = time.time() + budget
    repos = [r.strip() for r in repos if r.strip()]
    with _TickLock() as lk:
        if not lk.held:
            print("  maintain: the last maintain step is still running — skipped", file=out)
            return 0
        rc, keep, all_read, deferred = 0, set(), True, []
        if not dry_run:
            # Each fleet's step, with what it was given (REACH, {fleet: repos};
            # one unnamed fleet when the caller names none).
            for fleet, given in sorted((reach if reach is not None else {"": repos}).items()):
                health_step(fleet, given, time.time())
        for repo in rotation(repos):
            try:
                time_left(deadline, need=PASS_MIN_S)
                if dry_run:
                    print("  " + _dry_line(repo, deadline, keep), file=out)
                    continue
                at = time.time()
                rec = run(repo, full=full_due(repo), timeout=TICK_PASS_TIMEOUT_S,
                          lock_wait=TICK_LOCK_WAIT_S, deadline=deadline)
                _attempted(repo, at)
                health_note(repo, at, rec=rec)
                if rec.get("ceremony"):
                    keep.add(rec["ceremony"])
                print("  " + describe(rec), file=out)
                if rec.get("exit") not in (None, 0, 3, 4):
                    rc = 1
            except OutOfTime:
                deferred.append(repo)
            except Refused as e:
                _attempted(repo, time.time())
                health_note(repo, time.time(), driver=e.driver, error=str(e))
                all_read = False
                rc = 1
                print("  %s: not maintained — %s" % (repo, e), file=out)
            except Exception as e:                          # noqa: BLE001
                _attempted(repo, time.time())
                health_note(repo, time.time(), error="%s: %s" % (type(e).__name__, e))
                all_read = False
                rc = 1
                print("  %s: not maintained — %s: %s" % (repo, type(e).__name__, e), file=out)
        if deferred:
            print("  maintain: the %ds deadline came — %s deferred to the next step, first in line"
                  % (budget, " ".join(deferred)), file=out)
        if dry_run:
            return rc
        # The pins are re-checked whatever the repositories did (one always
        # refused must not stop it), within the deadline.
        try:
            time_left(deadline, need=VERIFY_MIN_S)
            for tag, msg in verify_pins(deadline=deadline):
                print("  maintain: " + msg, file=out)
                rc = 1
        except OutOfTime:
            print("  maintain: no time left to re-check the ceremony tags' commits — next step", file=out)
        except (Refused, engine.EngineError, OSError) as e:
            print("  maintain: the ceremony tags' commits were not re-checked — %s" % e, file=out)
        if all_read and not deferred:
            # Only a step that read every repository may judge a tag unused; a
            # tag stays for PRUNE_AFTER_S past its last use whatever this says.
            try:
                for tag, freed in prune(keep, deadline=deadline):
                    print("  maintain: pruned ceremony %s (%d KB)" % (tag, freed // 1024), file=out)
            except (OutOfTime, Refused, OSError) as e:
                print("  maintain: nothing pruned — %s" % e, file=out)
        return rc


# --------------------------------------------------------------------------
# an outbox message: the item it names, at once (the floor)
# --------------------------------------------------------------------------

REF_RE = re.compile(r"\A(?:(pr|pull|issue|issues)[/:#]?|#)?([1-9][0-9]{0,9})\Z", re.I)


def parse_ref(ref):
    """("pr" | "issue" | None, number) from a message's `ref`: `pr/12`,
    `pull/12`, `issue/7`, `pr:12`, or a bare `#12` / `12` (kind read from
    GitHub); None when it names no item."""
    m = REF_RE.match((ref or "").strip())
    if not m:
        return None
    kind = (m.group(1) or "").lower()
    return ("pr" if kind in ("pr", "pull") else "issue" if kind in ("issue", "issues") else None,
            int(m.group(2)))


def item_kind(repo, n):
    """pr | issue for #N, read with the maintainer's token; None unread."""
    tok = engine.repo_token(repo)
    if not tok:
        return None
    st, js = engine._request("GET", "/repos/%s/issues/%d" % (repo, n), bearer=tok["token"])
    if st != 200 or not isinstance(js, dict):
        return None
    return "pr" if js.get("pull_request") else "issue"


def fleet_repos():
    """The fleet's own work registry, as the tick reads it."""
    from floor import registry
    path, _own = registry._fleet_source("work")
    return [e.split()[0] for e in registry.read_entries(path) if e.split()]


# Bus types whose own hook services them: never also a pass for their item.
OWN_SERVICE = ("rerun", "merge-approved", "remedy", "diagnosis")


class Asks:
    """The floor's half: one worker that runs the item an accepted outbox
    message names, at once. Asks for the same item while one is queued
    collapse into it; a repository outside this fleet's registry is ignored
    (one repo, one fleet). `run_item` is the pass, replaceable in tests."""

    def __init__(self, repos=None, run_item=None, log=None):
        self._repos = repos or fleet_repos
        self._run_item = run_item or self._run
        self._log = log or _floor_log
        self._queue = []     # outbox asks: a box is waiting on each
        self._low = []       # the engine's own (the release guard's watch): after every outbox ask
        self._cv = threading.Condition()
        self._started = False
        self._running = False

    def _run(self, repo, kind, n):
        if kind is None:
            kind = item_kind(repo, n)
            if kind is None:
                raise Refused("#%d could not be read" % n)
        rec = run(repo, **{kind: n})
        return describe(rec)

    def from_message(self, box, mtype, msg, msg_id=None):
        """The bus's accept hook: a message whose `repo` and `ref` name an
        item queues that item. Anything else is not an ask for a pass, and
        neither is a `rerun`, a `merge-approved` or a `remedy`: each has its
        own hook (floor/rerun.py, floor/merge.py, floor/remedy.py), and a pass
        beside it would race it (a merge queues the pass after itself)."""
        if not isinstance(msg, dict) or mtype in OWN_SERVICE:
            return False
        repo, ref = msg.get("repo"), msg.get("ref")
        if not isinstance(repo, str) or not RE_REPO.match(repo) or not isinstance(ref, str):
            return False
        item = parse_ref(ref)
        if item is None:
            return False
        if repo.lower() not in [r.lower() for r in self._repos()]:
            self._log("maintain: %s's %s names %s, which is not this fleet's — not run" % (box, mtype, repo))
            return False
        return self.ask(repo, item[0], item[1], "%s from %s" % (mtype, box))

    def ask(self, repo, kind, n, why="", low=False):
        # An ask collapses into one still QUEUED for the same item, never into
        # one already running: that pass may have read the item before the
        # change this ask is about.
        return self.submit((repo.lower(), kind, n), lambda: self._run_item(repo, kind, n),
                           "%s #%d (%s)" % (repo, n, why), low=low)

    def submit(self, key, job, what, low=False):
        """Queue JOB (a callable returning the line to log) unless one with
        KEY is still queued. Every job runs in this one worker, so nothing
        the engine does for the bus runs beside another. LOW jobs (the
        engine's own) run only when no outbox job waits; an outbox ask for
        an item a low job already holds takes that job to the outbox queue."""
        with self._cv:
            if any(k == key for k, _ in self._queue):
                return True
            held = [e for e in self._low if e[0] == key]
            if held:
                if not low:
                    self._low.remove(held[0])
                    self._queue.append(held[0])
                return True
            (self._low if low else self._queue).append((key, (job, what)))
            self._cv.notify()
            if not self._started:
                self._started = True
                threading.Thread(target=self._worker, daemon=True, name="maintain-asks").start()
        return True

    def pending(self):
        """Asks queued or running."""
        with self._cv:
            return len(self._queue) + len(self._low) + (1 if self._running else 0)

    def drain(self, timeout=30):
        """Wait until nothing is queued or running (tests)."""
        end = time.time() + timeout
        with self._cv:
            while (self._queue or self._low or self._running) and time.time() < end:
                self._cv.wait(0.05)
            return not (self._queue or self._low or self._running)

    def _worker(self):
        while True:
            with self._cv:
                while not (self._queue or self._low):
                    self._cv.wait()
                _key, (job, what) = (self._queue or self._low).pop(0)
                self._running = True
            try:
                self._log("maintain: %s" % job())
            except Refused as e:
                self._log("maintain: %s not run — %s" % (what, e))
            except Exception as e:                          # noqa: BLE001
                self._log("maintain: %s failed — %s: %s" % (what, type(e).__name__, e))
            finally:
                with self._cv:
                    self._running = False
                    self._cv.notify_all()


def _floor_log(msg):
    try:
        from floor.ping import log
    except Exception:                                       # noqa: BLE001
        print(msg, file=sys.stderr)
        return
    log(msg)


_ASKS = None


def asks():
    """The floor process's one Asks."""
    global _ASKS
    if _ASKS is None:
        _ASKS = Asks()
    return _ASKS


# --------------------------------------------------------------------------
# the CLI's door
#   maintain.py tick [--dry-run] REPO...       the host tick's step
#   maintain.py pass REPO [--pr N | --issue N] [--full] [--dry-run]
#   maintain.py prune                          drop tags unused past the age
# --------------------------------------------------------------------------

def main(argv):
    args = argv[1:]
    verb = args.pop(0) if args else ""
    try:
        if verb == "tick":
            # tick [--dry-run] [--fleet ID] REPO... [--fleet ID REPO...]
            dry, reach, fleet, repos, i = False, {}, None, [], 0
            while i < len(args):
                a = args[i]
                if a == "--dry-run":
                    dry = True
                elif a == "--fleet":
                    if i + 1 >= len(args) or args[i + 1].startswith("--"):
                        sys.stderr.write("maintain: --fleet needs a fleet id\n")
                        return 2
                    fleet = args[i + 1]
                    reach.setdefault(fleet, [])
                    i += 1
                else:
                    reach.setdefault(fleet if fleet is not None else "", []).append(a)
                    if a.lower() not in [r.lower() for r in repos]:
                        repos.append(a)
                i += 1
            return tick(repos, dry_run=dry, reach=reach or None)
        if verb == "pass" and args:
            repo, opts = args[0], args[1:]
            kw, i = {}, 0
            while i < len(opts):
                o = opts[i]
                if o in ("--pr", "--issue") and i + 1 < len(opts) and opts[i + 1].isdigit():
                    kw[o[2:]] = int(opts[i + 1])
                    i += 2
                elif o == "--full":
                    kw["full"] = True
                    i += 1
                elif o == "--dry-run":
                    kw["dry_run"] = True
                    i += 1
                else:
                    raise Refused("unknown argument %r" % o)
            rec = run(repo, **kw)
            print(describe(rec))
            return 0 if rec.get("exit") in (None, 0) else 1
        if verb == "prune" and not args:
            for tag, freed in prune():
                print("maintain: pruned ceremony %s (%d KB)" % (tag, freed // 1024))
            print("maintain: %d KB of cached ceremony" % (cache_bytes() // 1024))
            return 0
    except Refused as e:
        sys.stderr.write("maintain: %s\n" % e)
        return 1
    sys.stderr.write("usage: maintain.py tick [--dry-run] [--fleet ID] REPO... | pass REPO [--pr N | --issue N] [--full] "
                     "[--dry-run] | prune\n")
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
