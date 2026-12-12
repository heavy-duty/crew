"""The fleet's repository and its notify registry, as a layer the console
can edit (#488, #1014).

Two settings in the operator fleet definition: the fleet's ONE repository,
`FLEET_REPO=owner/name` in fleet.conf (#1014) — every duty module is bounded by
it — and `notify-repos.txt`, the extra handoff targets the operator notifier
sweeps. Both are HOST files; re-pointing a fleet used to be an `ssh`, knowing
where the definition lives, and an edit by hand.

The wire still names them as two registry KINDS, `work` and `notify`, and the
one write is `registry-set`. `work` holds none or one entry: a fleet works one
repository, and a second is refused here, at the edit, with the CLI's words
(`crew init`'s refusal). Scope — a member's own selection from the fleet's
list (`repos.d/<box>.txt`, `registry-override` / `registry-inherit`) — is
gone with the list: every member works the fleet's repository.

A WRITE IS ONE TRANSACTION, and that is the shape the rest of this module
serves. Three things happen on every edit — the current state is read, the file
is replaced, the change is recorded — and the console is a threaded server, so
all three run under one lock per registry and the record is a PRECONDITION of
the write rather than a remark about it (see `_journal_writable`). A change to
the fleet's scope that nobody can attribute afterwards is the failure D5 names,
so a journal that cannot be appended to refuses the edit before anything moves.

THREE THINGS THIS MODULE IS NOT, each stated because each is the obvious wrong
turn:

  it is not a store.  Every read opens the file. There is no cache to
      invalidate, so an operator who edits fleet.conf in vim is picked up by
      the next request with no floor restart, and the floor can never serve a
      view that disagrees with what the engine will transport (D4).

  it is not a rewriter.  A write is a LINE EDIT: every comment and blank line
      in the file survives it. `notify-repos.txt` carries a comment block
      BETWEEN two groups of entries, and fleet.conf is the operator's own file,
      so a writer that emitted "header, then entries" would silently delete
      what the operator wrote. What lands is a diff the operator could have
      typed.

  it is not the transport.  Writing here changes what the next staging —
      the host tick's re-stage on a member's wake (#886), or `crew upgrade` —
      puts onto a box; nothing in this process reaches into a guest. The
      transport half is `cli/crew`'s `stage_fleet_definition`, which writes a
      box's work registry from the same FLEET_REPO this module writes.
"""

import os
import re
import tempfile
import threading
import time

from floor import CREW_ROOT, fleetrepo
from floor.ping import log, run
from floor.roster import CONFIG_DIR

# The two registries, by the name the wire and the page use, and the file in
# the fleet definition each is written to: `work` is one key of fleet.conf.
KINDS = {
    "work": ("fleet.conf",),
    "notify": ("notify-repos.txt",),
}
WORK_KEY = "FLEET_REPO"

# owner/repo, and nothing else. GitHub's own rule for both halves is letters,
# digits, `-`, `_` and `.`; anything else here is a typo that would reach the
# engine as a repository nobody can address. Bounded because these strings are
# later interpolated into `gh` arguments and box-side registries.
RE_REPO = re.compile(r"^[A-Za-z0-9._-]{1,100}/[A-Za-z0-9._-]{1,100}$")

# The reachability probe. Short, because it runs while an operator waits on a
# click and there are at most a handful of new entries in one edit.
REPO_PROBE_TIMEOUT_S = int(os.environ.get("CREW_FLOOR_REPO_PROBE_TIMEOUT", "15"))

# D5's record. A dotfile beside the definition rather than inside it: the
# journal is evidence about the fleet definition, not part of it, and `crew
# init` scaffolds a definition. Same `key=value` shape as `duty.log`, so the
# fleet has one grammar for "what happened and who did it".
JOURNAL = os.path.join(CONFIG_DIR, ".registry-journal.log")

# ONE LOCK PER REGISTRY KIND, and per kind rather than per file on purpose. The
# console is a `ThreadingHTTPServer`, so two operators — or one operator and a
# double-clicked button — can be inside a write at the same moment, and a write
# is a read-modify-write whose reported and JOURNALLED change describes the
# state it read. Unserialised, two writes to one registry interleave into a
# record that describes input the other thread has already replaced.
#
# One lock per kind is deadlock-free by construction and costs nothing at
# operator pace. The journal is shared across kinds, so it takes its own lock,
# always acquired INSIDE a kind lock and never the other way about. The work
# write also takes the panel's fleet.conf lock (floor/panel.py), inside its
# own, because both rewrite that one file.
#
# READS ARE DELIBERATELY UNLOCKED. Every write replaces its file with
# `os.replace`, which is atomic, so a reader sees the whole old file or the
# whole new one and never a torn one. Locking reads would serialise every poll
# against every edit to buy nothing.
_LOCKS = {kind: threading.Lock() for kind in KINDS}
_JOURNAL_LOCK = threading.Lock()


def _paths(kind):
    """The file one registry is WRITTEN to, always inside the fleet definition.

    What the notify list is READ from can be the shipped example instead — see
    `_fleet_source`, which is the read half and the only one that falls back.
    """
    return os.path.join(CONFIG_DIR, KINDS[kind][0])


def _fleet_source(kind):
    """(path the notify list is read from, is it the definition's own).

    `cli/crew`'s `config_file` resolves a fleet definition file that is absent
    to the SHIPPED `examples/<name>`, and `notify-repos.txt` is optional in a
    hand-built definition while `examples/notify-repos.txt` names live
    repositories. A floor that read only `CONFIG_DIR` would render an empty
    notify universe for a definition whose next `crew upgrade` stages the
    shipped one — the console-vs-transport drift this module exists to make
    impossible.

    So the read falls back exactly where the transport falls back, and the
    WRITE never does: the first save materialises the operator's own file,
    carrying the shipped file's comments with it, since `_rewrite` line-edits
    from what was being served. `work` never falls back: fleet.conf is a
    required file of every definition.
    """
    own = _paths(kind)
    if kind == "work" or os.path.isfile(own):
        return own, True
    shipped = os.path.join(CREW_ROOT, "examples", KINDS[kind][0])
    return (shipped, False) if os.path.isfile(shipped) else (own, False)


def is_entry(line):
    """A registry line that names a repository, as every reader defines it.

    `# and blank lines are ignored` is the rule stated in the file's own
    header and implemented identically in the CLI's `registry_entries` and the
    box-side engine. Spelled once here so the console's view of a file cannot
    drift from the engine's.
    """
    s = line.strip()
    return bool(s) and not s.startswith("#")


def read_entries(path):
    """The repositories one registry file names, in file order.

    A missing file is an empty registry and not an error: `notify-repos.txt` is
    optional in a hand-built definition.
    """
    try:
        with open(path, encoding="utf-8") as f:
            return [line.strip() for line in f if is_entry(line)]
    except OSError:
        return []


def fleet_entries(kind):
    """The repositories one registry names: for `work`, the fleet's one
    (FLEET_REPO), as a list of none or one."""
    if kind == "work":
        repo = fleetrepo.of(CONFIG_DIR)
        return [repo] if repo else []
    source, _ = _fleet_source(kind)
    return read_entries(source)


def snapshot(boxes):
    """Everything the page renders, read fresh from disk on every call.

    `boxes` still carries one cell per member, each the fleet's own entries:
    the page that drew a member's Scope reads it, and a member works exactly
    what its fleet does (#1014).
    """
    out = {"config_dir": CONFIG_DIR, "fleet": {}, "boxes": {}}
    for kind in KINDS:
        source, own = _fleet_source(kind)
        out["fleet"][kind] = {
            "path": _paths(kind),
            "entries": fleet_entries(kind),
            # An absent notify file is worth saying out loud rather than
            # rendering as an empty list: what is being served is then the
            # shipped `examples/` file, which is what the transport stages too.
            "present": own,
            "served_from": None if own else source,
        }
    # The fleet's repository is a key, and a definition still naming its work
    # in repos.txt does not run until migrated (#1014): the page says why.
    out["fleet"]["work"]["key"] = WORK_KEY
    out["fleet"]["work"]["problem"] = fleetrepo.problem(CONFIG_DIR)
    for box in boxes:
        out["boxes"][box] = {
            kind: {"entries": out["fleet"][kind]["entries"], "source": "fleet",
                   "inherited": True, "path": None}
            for kind in KINDS}
    return out


# --------------------------------------------------------------------------
# validation  (D3)
# --------------------------------------------------------------------------

def _probe_reachable(repo):
    """(ok, reason) — can the fleet reach this repository right now?

    `gh api` rather than an unauthenticated HTTP GET, because the question is
    not "does this repository exist somewhere" but "can THIS fleet work it":
    a private repository the host's credential can read is reachable and a
    public one it cannot is not, and only the credential the engine actually
    uses can answer that.

    A probe that cannot be RUN refuses too, and that is a deliberate choice
    rather than an oversight. The costs are asymmetric in the direction that
    settles it: a refusal is one operator click that says exactly what is
    broken on the host, while a write admitted on an unasked question is the
    failure D3 names — a repository that lands in the registry and is
    discovered at the next tick, in a duty log nobody is reading. The reason
    string distinguishes the two cases, so an operator is never left guessing
    whether GitHub said no or nothing asked it.
    """
    # As the engine (#864): the App's token for the owner when the host has
    # one, the host's own gh login otherwise — the credential the tick reads
    # with, which is the one this question is about.
    from floor import engine
    try:
        env = engine.gh_env(repo.split("/", 1)[0])
    except engine.EngineError as e:
        return False, "the fleet cannot reach it: %s" % e
    rc, out, err = run(["gh", "api", "repos/%s" % repo, "-q", ".full_name"],
                       REPO_PROBE_TIMEOUT_S, env=env)
    if rc == 0 and out.strip():
        return True, ""
    if rc == 127:
        return False, ("the reachability probe could not be run: `gh` is not "
                       "installed on this host")
    if rc == 124:
        return False, ("the reachability probe timed out after %ss"
                       % REPO_PROBE_TIMEOUT_S)
    detail = (err or out).strip().splitlines()
    detail = detail[-1][:200] if detail else "rc %d" % rc
    return False, "the fleet cannot reach it: %s" % detail


def validate(entries, probe=None):
    """(clean, error) — the submitted list, or the first reason to refuse it.

    Reachability is asked only of entries this edit ADDS; `probe` is the set
    already in the file. An existing line that has since become unreachable —
    a repository renamed, archived out of view, or moved to another fleet —
    must not block every unrelated edit to the same registry, and above all
    must not block its own REMOVAL, which is the repair for it.
    """
    seen = []
    for raw in entries:
        entry = str(raw).strip()
        if not entry:
            continue
        if not RE_REPO.match(entry):
            return None, ("%r is not a repository: name one owner/repo per "
                          "entry, using letters, digits, `.`, `-` and `_`"
                          % entry)
        if entry in seen:
            return None, "%s is listed twice" % entry
        seen.append(entry)
    if probe is not None:
        for entry in seen:
            if entry in probe:
                continue
            ok, why = _probe_reachable(entry)
            if not ok:
                return None, "%s was not added — %s" % (entry, why)
    return seen, ""


# --------------------------------------------------------------------------
# writing
# --------------------------------------------------------------------------

def _rewrite(path, wanted, base=None):
    """Apply `wanted` to `path` as a line edit, atomically.

    Comments and blanks are carried through untouched and in place; an entry
    that is staying keeps its own line and its own position; an entry that is
    going takes its line with it; new entries land after the last surviving
    entry, or at the end of the file when there is none. Returns
    (added, removed).

    `base` is the file the edit is applied TO when it is not `path` itself —
    the shipped example a fleet-wide list was being served from before this
    first save materialised the definition's own copy (`_fleet_source`). The
    edit is then a line edit of what the operator was actually looking at,
    comments and all, rather than a bare list dropped where a documented file
    used to be resolved.

    Written through a temporary file in the same directory and renamed, so a
    reader — the CLI staging a box, or the operator's own `cat` — never sees a
    half-written registry, and a crash mid-write leaves the previous file
    intact rather than a truncated one.

    THE TEMPORARY FILE IS UNIQUE PER WRITE, via `mkstemp`. It used to be
    `<path>.crew-floor.<pid>`, which is one name for the whole process: under
    the threaded server two writes to one registry then shared a temp file and
    the second `os.replace` raised `FileNotFoundError` on a path the first had
    already renamed away. A unique name also settles the case a lock cannot —
    two floor processes over one definition — where the worst that remains is a
    lost update and never a corrupt or vanished registry.
    """
    read_from = base or path
    try:
        with open(read_from, encoding="utf-8") as f:
            lines = f.read().splitlines()
    except OSError:
        lines = []

    have = [line.strip() for line in lines if is_entry(line)]
    keep = set(wanted)
    kept, out, last_entry = [], [], -1
    for line in lines:
        if is_entry(line):
            entry = line.strip()
            if entry not in keep or entry in kept:
                continue                       # removed, or a duplicate line
            kept.append(entry)
            out.append(entry)
            last_entry = len(out) - 1
            continue
        out.append(line)
    added = [e for e in wanted if e not in kept]
    at = last_entry + 1 if last_entry >= 0 else len(out)
    out[at:at] = added

    parent = os.path.dirname(path) or "."
    os.makedirs(parent, exist_ok=True)
    # The file's own mode carried onto its replacement, because `mkstemp` makes
    # 0600 and a registry every other reader on the host opens must not quietly
    # become private on its first edit from the console. 0644 for a file that
    # did not exist yet, which is the mode `crew init` scaffolds one with.
    try:
        mode = os.stat(path).st_mode & 0o777
    except OSError:
        mode = 0o644
    fd, tmp = tempfile.mkstemp(dir=parent,
                               prefix="%s.crew-floor." % os.path.basename(path))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write("".join("%s\n" % line for line in out))
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    except BaseException:
        # A write that failed must not leave its temporary file beside the
        # registry: the directory is the operator's fleet definition, and a
        # litter of half-written registries there is the next reader's problem.
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise
    return added, [e for e in have if e not in keep]


def _journal_writable():
    """(ok, reason) — can the journal be appended to, right now?

    THE RECORD IS A PRECONDITION OF THE WRITE, not a remark about it. This
    module used to append best-effort and report success regardless, on the
    argument that a journal failure must not turn a landed edit into a reported
    one. That argument is wrong on its own terms: it treats D5 as commentary
    when D5 makes the record part of what a registry write IS, and what it
    actually bought was a fleet whose scope could change with nothing durable
    saying who changed it — a `.registry-journal.log` that is a directory, or a
    definition gone read-only, and the console answers "saved".

    So the question is asked BEFORE anything moves, and a No refuses the edit
    while the registry is still untouched. Asked after validation, so a refused
    edit never creates the journal, and the operator's own mistakes are still
    reported as their own rather than behind a host fault.

    The append this proves is `O_APPEND` on an existing writable file, which is
    the same call the write itself will make moments later under the same lock.
    It is not a proof against a disk that fills in between — that residual
    window has its own defined outcome in the writers below, and is why
    `_journal` reports rather than swallows.
    """
    try:
        with open(JOURNAL, "a", encoding="utf-8"):
            pass
        return True, ""
    except OSError as e:
        return False, (
            "the write was refused because it could not be recorded: the "
            "registry journal %s cannot be appended to (%s). Every change to "
            "the fleet's scope is attributable, so nothing was written — fix "
            "the journal on the host and make the edit again."
            % (JOURNAL, e))


def _rewrite_refusal(path, e):
    """The sentence a write that could not be made says, rather than a stack.

    `_rewrite` raises `OSError` for the residual the preflight cannot cover: a
    definition directory gone read-only, or occupied, AFTER `_journal_writable`
    answered yes. That exception used to travel out through `registry_command`
    and `do_command` into the handler and drop the connection — the one path in
    this module where the operator got a dead request instead of a sentence,
    while every neighbouring failure refuses with its reason. Nothing has
    landed when this is reached, so it is a refusal like any other and the
    console reports it as one.
    """
    return ("the write was refused: %s could not be replaced (%s). Nothing "
            "was written — fix the fleet definition on the host and make the "
            "edit again." % (path, e))


def _journal(actor, action, path, box, entries, added, removed):
    """D5: one line per write, so a registry change is attributable after it.

    Returns (recorded, reason). Append-only, and never silent about failing:
    the caller has already replaced the registry by the time this runs, so a
    failure here is a landed edit with no record and the operator has to be
    told exactly that. `_journal_writable` makes it nearly unreachable; the
    writers below define what happens when it is reached anyway.

    `entries=` IS THE STATE THE WRITE APPLIED, and it is what makes a line
    self-sufficient. The record used to carry the two deltas and nothing else,
    which reads like an audit log and is not one: a set to the state the file
    already held journalled `added=- removed=-`, an entry that stayed appeared
    in no record anywhere, and the first line in a fresh journal had no earlier
    line to difference against — so reconstructing what the fleet's scope
    actually WAS after any given write meant replaying every line before it and
    hoping none was missing. AC10 asks for a record describing the input that
    write applied, and a delta over an unrecorded baseline does not describe
    one. The deltas stay beside it: they are what an operator scanning the log
    reads, and they are the two fields the console echoes back.

    Two field values are not repositories, and cannot collide with one, because
    every entry is an `owner/repo`: `-` is the EMPTY state — a registry or a
    selection deliberately naming nothing — and `inherit` is the absence of a
    file, which is the state a cleared override leaves its box in. The action
    already distinguishes a clear from a set; this makes the resulting state
    readable without knowing that.
    """
    line = ("%s registry %s file=%s box=%s actor=%s entries=%s added=%s "
            "removed=%s\n" % (
                time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                action,
                os.path.relpath(path, CONFIG_DIR) if path else "-",
                box or "-",
                actor or "-",
                "inherit" if entries is None else (",".join(entries) or "-"),
                ",".join(added) or "-",
                ",".join(removed) or "-",
            ))
    try:
        # One `write` of one line, under the journal's own lock: two kinds can
        # be edited at the same moment and a record split down the middle is
        # worse than no record, because it reads as two writes that never
        # happened.
        with _JOURNAL_LOCK:
            with open(JOURNAL, "a", encoding="utf-8") as f:
                f.write(line)
    except OSError as e:
        log("registry journal unwritable (%s): %s" % (e, line.strip()))
        return False, (
            "the edit LANDED and could not be recorded: the registry journal "
            "%s could not be appended to (%s). %s has changed on disk and no "
            "durable record of it exists — reconcile the journal by hand."
            % (JOURNAL, e, path))
    log(line.strip())
    return True, ""


def _one_repository(kind, clean):
    """One fleet, one repository (#1014; #932 for project fleets): the work
    registry names none or one, for every fleet, the host chairs included —
    the same refusal `crew init --fleet <id> --repo` gives a second --repo."""
    if kind != "work":
        return ""
    if len(clean) == 1 and not fleetrepo.valid(clean[0]):
        return "%r is not one owner/name repository FLEET_REPO can name" % clean[0]
    if len(clean) <= 1:
        return ""
    return ("one fleet, one repository (#1014): a fleet works one, not %d (%s) — "
            "make a new fleet for another repository (the floor's New fleet, or "
            "crew init --fleet <id> --repo <owner/name>)"
            % (len(clean), ", ".join(map(str, clean))))


def _write_work(clean):
    """Set FLEET_REPO in fleet.conf to the one entry (or empty), as a line
    edit under the fleet's .config.lock — the flock the CLI's writers take —
    and the panel's in-process lock. Returns (added, removed); raises
    fleetrepo.Busy when another writer holds the fleet's lock."""
    from floor import panel
    before = fleet_entries("work")
    with fleetrepo.config_lock(CONFIG_DIR), panel._LOCK:
        fleetrepo.write_locked(CONFIG_DIR, clean[0] if clean else "")
    return ([e for e in clean if e not in before],
            [e for e in before if e not in clean])


def set_fleet(kind, entries, actor=""):
    """Rewrite one fleet-wide registry. Returns (result, error).

    THE THREE OUTCOMES, and the reason each is distinguishable: `(result, "")`
    is a landed and recorded write; `(None, error)` is a refusal with the
    registry untouched, whether the operator's entry was bad or the journal was
    unwritable; `(result, error)` — a result AND an error — is the one narrow
    case where the file changed and the record did not, and it carries both
    because "refused" over a file that moved is a lie the console would tell
    the operator once and never correct.

    Everything from the read of the current list to the record runs under this
    kind's lock, so the change this reports is the change it made.
    """
    path = _paths(kind)
    with _LOCKS[kind]:
        # A definition still carrying pre-#1014 state (repos.txt, per-member
        # scope) is migrated first, by the CLI that puts it aside: a write
        # here would leave the two disagreeing (#1028 review M2).
        if kind == "work":
            legacy = fleetrepo.unmigrated(CONFIG_DIR)
            if legacy:
                return None, "this fleet is not migrated yet — %s" % legacy
        source, own = _fleet_source(kind)
        clean, err = validate(entries, probe=set(fleet_entries(kind)))
        if err:
            return None, err
        err = _one_repository(kind, clean)
        if err:
            return None, err
        ok, why = _journal_writable()
        if not ok:
            return None, why
        try:
            if kind == "work":
                added, removed = _write_work(clean)
            else:
                added, removed = _rewrite(path, clean, base=None if own else source)
        except OSError as e:
            return None, _rewrite_refusal(path, e)
        except (fleetrepo.Busy, fleetrepo.Managed) as e:
            return None, str(e)
        recorded, jerr = _journal(actor, "set-fleet:%s" % kind, path, None,
                                  clean, added, removed)
        return {"kind": kind, "scope": "fleet", "path": path, "entries": clean,
                "added": added, "removed": removed, "recorded": recorded}, jerr
