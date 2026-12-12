"""Where the fleet is DEFINED, and what boxes actually exist.

The definition half resolves the same directory the CLI does and refuses the
same fallbacks it refuses; the inventory half asks the host what is there.

Careful with prose here: `shared/test/run.sh`'s
floor-named-crew-verb-roster-is-complete greps `crew <word>` out of every
collector source, comments included, so the word after a literal "crew " in
this file mints a console verb that does not exist. Say "the CLI".
"""

import hashlib
import json
import os
import re
import stat
import sys
import threading
import time

from floor import AGENTS_DIR, CREW_ROOT

ROLES_DIR = os.path.join(CREW_ROOT, "shared", "conf", "roles")

# `from floor.ping import log, run` is NOT here: it sits below the resolution,
# at the seam between this module's two halves, and that position is asserted.
# See the note there.

def fleet_config_dir():
    """The same directory-atomic fleet selection cli/crew makes (#74/#75).

    One config dir serves both readers: the fleet the CLI drives and the
    fleet this console renders must be the same fleet, resolved the same
    way, or the two lie to the operator in different directions.
    CREW_CONFIG_DIR selects explicitly and an invalid or incomplete one is
    an error, exactly as the CLI refuses it; otherwise the first of the XDG
    config dir, the working directory and the shipped examples/ carrying
    fleet.roster wins. Returns (dir, is_operator) — examples/ is the
    compatibility fallback, not an operator definition.
    """
    examples = os.path.join(CREW_ROOT, "examples")

    def is_fleet(d):
        return os.path.isfile(os.path.join(d, "fleet.roster"))

    explicit = os.environ.get("CREW_CONFIG_DIR")
    if explicit is not None:
        if not explicit or not os.path.isdir(explicit) or not is_fleet(explicit):
            sys.exit("crew floor: CREW_CONFIG_DIR '%s' is not a fleet definition "
                     "(fleet.roster is required)" % explicit)
        chosen, operator = os.path.abspath(explicit), True
    else:
        # #822: no per-user location and no $PWD — the service's index (the
        # entry point has already chosen its fleet into CREW_CONFIG_DIR when
        # it has one), else the shipped examples, which the console refuses.
        chosen, operator = None, False
        for candidate in (examples,):
            if os.path.isdir(candidate) and is_fleet(candidate):
                chosen = os.path.abspath(candidate)
                operator = chosen != os.path.abspath(examples)
                break
        if chosen is None:
            sys.exit("crew floor: no fleet definition found (fleet.roster is required)")
    # Unconditional, because the property is that the check does not care who
    # wrote the directory: under `if operator:` the LEAST trusted definition
    # got the LEAST verification, and an incomplete fallback reported its
    # incompleteness in the CLI and not here. #216 item 4 made the CLI's
    # unconditional; this is the console's half (#244). It runs at resolution,
    # i.e. BEFORE the operator-config refusal in main(), so an incomplete
    # directory reports incomplete in both processes whoever owns it — the
    # same order the CLI has.
    missing = [f for f in ("fleet.conf", "repos.txt")
               if not os.path.isfile(os.path.join(chosen, f))]
    if missing:
        sys.exit("crew floor: fleet definition '%s' is incomplete; missing: %s"
                 % (chosen, " ".join(missing)))
    return chosen, operator


CONFIG_DIR, CONFIG_IS_OPERATOR = fleet_config_dir()


def require_operator_config():
    """The console refuses under the examples fallback, exactly as cli/crew's
    mutating verbs do (#216/#244).

    Both processes must refuse the same fleet the same way. `crew floor` is
    the door an operator uses, but floor.py is invoked directly too — by this
    repo's own suites and by anyone starting the server by hand — so a check
    only in cmd_floor is a door with a hinge side.

    Called from main() rather than at import: refusing at module level would
    also refuse in-process READERS that never bind a port (the CLI/console
    resolution-parity assertions, the box-side parser tests), and what this
    refuses is serving the console, not reading floor.py's answers. The words
    are the CLI's, so an operator who hits it from either direction gets one
    message and one instruction.
    """
    if CONFIG_IS_OPERATOR:
        return
    sys.exit("""crew floor: refuses under the shipped example fleet definition at %s.
  Nobody configured this host, so there is nothing here to create or arm: the
  examples are a scaffold to read, not a fleet to run. Scaffold your own —
    crew init
  then edit the generated files (repos.txt ships EMPTY: name your repos) and
  run again. 'crew status', 'crew profiles' and 'crew up --dry-run' keep
  working here, which is how you inspect a host in this state.""" % CONFIG_DIR)


def agent_conf_path(agent):
    """The resolved profile path — the same answer cli/crew's agent_conf
    gives: an operator agents/ file wins over the same-named shipped
    profile, the shipped set is the fallback (#75)."""
    if CONFIG_IS_OPERATOR:
        op = os.path.join(CONFIG_DIR, "agents", "%s.conf" % agent)
        if os.path.isfile(op):
            return op
    return os.path.join(AGENTS_DIR, "%s.conf" % agent)


def role_conf_path(role):
    """Resolve a role profile with the same operator-first rule as agents."""
    if CONFIG_IS_OPERATOR:
        op = os.path.join(CONFIG_DIR, "roles", "%s.conf" % role)
        if os.path.isfile(op):
            return op
    return os.path.join(ROLES_DIR, "%s.conf" % role)


# CREW_FLOOR_ROSTER stays the explicit override AHEAD of the config-dir
# search, so a test (or an operator running a floor over an alternate fleet)
# never has to mutate a tracked roster in place. The suite used to swap the
# file and restore it on exit, which meant any killed run left the shipped
# example roster clobbered in the working tree.
ROSTER = os.environ.get("CREW_FLOOR_ROSTER") or os.path.join(CONFIG_DIR, "fleet.roster")
# The launcher owns this string: it is the exact answer from `crew --version`,
# not a second attempt by the server to find and interpret VERSION.
FLOOR_VERSION = os.environ.get("CREW_FLOOR_VERSION", "version unavailable")


# --------------------------------------------------------------------------
# roster + box inventory
# --------------------------------------------------------------------------

# Imported HERE, not at the top of the file, and this position is load-bearing.
#
# floor.ping parses six CREW_FLOOR_* timeouts at ITS module level, and an
# int() of a bad one raises. Before the split those parses sat at floor.py:175
# and the resolution above sat at :116, so the fleet-definition refusal always
# won a race against them: every refusal came before every configuration
# parse. A top-of-file import here runs ping's whole body first and reverses
# that — `CREW_CONFIG_DIR=/missing CREW_FLOOR_PROBE_TIMEOUT=bad` answered with
# a ValueError traceback instead of the refusal. This line sits at exactly the
# seam floor.py had: definition half, then ping, then inventory half.
#
# floor.py imports this module before floor.server for the same reason and
# will not hold the order without this; both are asserted together by
# test/cli.sh's "floor refusal order" cases.
from floor.ping import log, run  # noqa: E402


def read_roster():
    """<name> <agent> <role> [<from>] — the same reader the CLI's bash uses.
    `from` is the fourth column (the gold box/snapshot a `crew new` mints
    from), carried so an edit from the console never drops it."""
    out = []
    try:
        with open(ROSTER) as f:
            for line in f:
                line = line.strip()
                if not line or line.startswith("#"):
                    continue
                parts = line.split()
                if len(parts) >= 3:
                    # A `creds=<entry>,…` token (#774) is the member's pool
                    # assignment, wherever it stands after the role; the from
                    # column is the first other token, as the CLI reads it.
                    # A `model=<name>` token (#915) is the member's model,
                    # read the same way; the box's engine is its live reader.
                    rest = parts[3:]
                    creds = next((t[len("creds="):] for t in rest if t.startswith("creds=")), "")
                    model = next((t[len("model="):] for t in rest if t.startswith("model=")), "")
                    # A `size=<spec>` token (#922): the member's box size.
                    size = next((t[len("size="):] for t in rest if t.startswith("size=")), "")
                    # A `sleep=<n>d|<n>h|never` token (#993): when the member
                    # deep-sleeps; the host's sleep.sh is its reader.
                    sleep = next((t[len("sleep="):] for t in rest if t.startswith("sleep=")), "")
                    frm = next((t for t in rest if not t.startswith(("creds=", "model=", "size=", "sleep="))), "")
                    out.append({"box": parts[0], "agent": parts[1], "room": parts[2],
                                "from": frm, "creds": creds, "model": model, "size": size,
                                "sleep": sleep})
    except OSError as e:
        log("cannot read roster: %s" % e)
    return out


# --------------------------------------------------------------------------
# the roster as a layer the console can edit (#764)
# --------------------------------------------------------------------------
#
# fleet.roster IS the fleet, and it was the one piece of the definition the
# console showed and could not change: adding a reviewer, retiring a box or
# changing a role was a shell on the operator's machine. It is edited here
# the way the watch registries are (#488): the whole file, validated before
# anything moves, written atomically with its header comments kept, and
# journalled so a change to who is on the fleet is attributable after it.
#
# Saving writes the DEFINITION and nothing else. A new line becomes a box
# when the operator runs `crew up` (it creates, starts and hires every roster
# box; the login is the operator's, by hand), and a removed line's box is
# left alone — the console stops watching it, nothing is ever deleted. The
# collector reads the roster on every poll, so the edit is live at the next.

# incus's instance-name alphabet: letters, digits and hyphens, a letter first,
# 63 at most. A `from` is `<box>/<snapshot>` or a bare `<box>`.
RE_BOX = re.compile(r"^[a-z][a-z0-9-]{0,62}$")
RE_FROM = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,99}(/[A-Za-z0-9][A-Za-z0-9._-]{0,99})?$")
# A pool assignment (#774): one or two entries, `gh:<name>` and `agent:<name>`.
# The editor carries it through a save and does not edit it: assigning is the
# CLI's, where the per-repository gh rule is checked against the pool.
RE_CREDS = re.compile(r"^(gh|agent):[A-Za-z0-9][A-Za-z0-9._-]{0,63}(,(gh|agent):[A-Za-z0-9][A-Za-z0-9._-]{0,63})?$")
# A member's size (#922): a preset, or <cpu>/<memory>/<disk> — the CLI's own
# rule (shared/lib/host/size.sh size_resolve), so a line the console saves is
# one `crew new` and `crew resize` read.
RE_SLEEP = re.compile(r"^(never|0|[1-9][0-9]{0,3}d|[1-9][0-9]{0,4}h)$")
RE_SIZE = re.compile(r"^(s|m|l|xl|[1-9][0-9]{0,3}/[1-9][0-9]{0,6}(MiB|GiB|TiB)/[1-9][0-9]{0,6}(MiB|GiB|TiB))$")
ROSTER_JOURNAL = os.path.join(CONFIG_DIR, ".roster-journal.log")
_ROSTER_LOCK = threading.Lock()


def profile_names(kind):
    """The `agents` or `roles` a roster line may name — exactly the names the
    CLI's validate_profiles accepts, so a roster the console saves is one
    `crew up` takes whole. Agents: the shipped profiles plus the operator's
    own (which win by name, as agent_conf_path says). Roles: the shipped set
    only — the CLI reads `shared/conf/roles/` alone to size and install a
    box, so an operator roles/ file is a name a line may NOT carry; offered
    here it stopped `crew up` for the whole fleet (#763 round 3)."""
    dirs = [AGENTS_DIR if kind == "agents" else ROLES_DIR]
    if CONFIG_IS_OPERATOR and kind == "agents":
        dirs.append(os.path.join(CONFIG_DIR, kind))
    names = set()
    for d in dirs:
        try:
            for f in os.listdir(d):
                if f.endswith(".conf"):
                    names.add(f[:-len(".conf")])
        except OSError:
            pass
    return sorted(names)


def _profile_value(path, key):
    """KEY=value from a profile, read and not sourced: the last assignment at
    the start of a line, its quotes dropped. Empty when absent."""
    val = ""
    try:
        with open(path) as f:
            for line in f:
                if line.startswith(key + "="):
                    val = line[len(key) + 1:].strip().strip("\"'")
    except OSError:
        pass
    return val


def profile_models(agent):
    """{"models": [...], "default": name} — the models a member on AGENT may
    name on its roster line, and the one it runs when it names none (#915).
    The operator's own profile wins by name (agent_conf_path). A profile
    that declares no BOT_CLI_MODELS offers no choice: models is empty."""
    path = agent_conf_path(agent)
    models = _profile_value(path, "BOT_CLI_MODELS").split()
    return {"models": models, "default": _profile_value(path, "BOT_CLI_MODEL_DEFAULT") if models else ""}


def roster_etag(path=None):
    """A short digest of the file as it is on disk: what the editor opened on,
    and what a save must still find there (#763 round 3). Empty when the file
    cannot be read."""
    try:
        with open(path or ROSTER, "rb") as f:
            return hashlib.sha256(f.read()).hexdigest()[:16]
    except OSError:
        return ""


class RosterChanged(str):
    """A refusal of its own kind: the file moved under the editor. actions.py
    answers it 409, the code a confirmed action that no longer matches the
    world already carries (#486), rather than the 400 of a bad line."""


def roster_snapshot():
    """What the console's roster editor opens on: the file as it is on disk
    right now (and its etag, which the save hands back), the names a line may
    use, and where a save lands."""
    return {"path": ROSTER, "config_dir": CONFIG_DIR, "operator": CONFIG_IS_OPERATOR,
            "etag": roster_etag(),
            "agents": profile_names("agents"), "roles": profile_names("roles"),
            "models": {a: profile_models(a) for a in profile_names("agents")},
            "members": read_roster()}


def _project_fleet():
    """This process's fleet is one of the host's project fleets: in the
    service's index (#822) and not a host chair (#938). The world draws
    exactly those, so the one-role and one-repository rules (#932) hold
    there; a CREW_CONFIG_DIR outside the index (a developer's or a test's
    fixture) is not a fleet the world draws, and keeps the older rules."""
    from floor.fleets import fleet_id_of
    fid = fleet_id_of(CONFIG_DIR)
    return fid is not None and fid not in ("planner", "sentinel", "mechanic")


def _roster_validate(members, before=None):
    """(clean, error) — every line checked before anything moves, each
    refusal naming the line and what is wrong with it. With `before` (the
    roster as it stands, by box), a NEW name is also checked against the
    boxes the host already has."""
    if not isinstance(members, list):
        return None, "members must be a list"
    agents, roles = set(profile_names("agents")), set(profile_names("roles"))
    clean, seen = [], set()
    for i, m in enumerate(members):
        if not isinstance(m, dict):
            return None, "member %d is not an object" % (i + 1)
        box = str(m.get("box", "") or "").strip()
        agent = str(m.get("agent", "") or "").strip()
        rr = m.get("roles", m.get("room", ""))
        if isinstance(rr, str):
            rr = rr.split(",")
        rr = [str(r).strip() for r in (rr or []) if str(r).strip()]
        frm = str(m.get("from", "") or "").strip()
        creds = str(m.get("creds", "") or "").strip()
        model = str(m.get("model", "") or "").strip()
        size = str(m.get("size", "") or "").strip()
        # A save that does not carry `sleep` at all keeps the line's token
        # (#993 r1): the editors that predate it write every member without
        # one, and a save from them must not wake a `sleep=never` member's
        # policy back to the host's default. An explicit "" clears it.
        if "sleep" in m:
            sleep = str(m.get("sleep") or "").strip()
        else:
            sleep = str(((before or {}).get(box) or {}).get("sleep", "") or "").strip()
        if not RE_BOX.match(box):
            return None, ("box name %r is refused: lowercase letters, digits and hyphens, "
                          "a letter first, 63 at most (incus's own rule)" % box)
        if box in seen:
            return None, "box %s is named twice" % box
        seen.add(box)
        if agent not in agents:
            return None, "box %s: unknown agent %r (profiles: %s)" % (box, agent, ", ".join(sorted(agents)) or "none")
        if not rr:
            return None, "box %s names no role" % box
        for r in rr:
            if r not in roles:
                return None, "box %s: unknown role %r (profiles: %s)" % (box, r, ", ".join(sorted(roles)) or "none")
        # One role per member in a project fleet (#932, Q3): the role picks
        # the member's droid. A NEW or CHANGED line with two is refused, naming
        # it; a legacy line saved unchanged is carried (reported, not broken).
        if len(rr) > 1 and _project_fleet():
            was = (before or {}).get(box)
            if was is None or was.get("room", "") != ",".join(rr):
                return None, ("box %s: one role per member (%s names %s) — a project fleet's "
                              "member is one of triage, builder or reviewer" % (box, box, ",".join(rr)))
        if frm and not RE_FROM.match(frm):
            return None, "box %s: from %r is not <box>/<snapshot>" % (box, frm)
        if creds and not RE_CREDS.match(creds):
            return None, "box %s: credentials %r are not gh:<name>,agent:<name>" % (box, creds)
        if model:
            offered = profile_models(agent)["models"]
            if not offered:
                return None, ("box %s: agent %s offers no model choice — its members run the "
                              "vendor's default; clear the model" % (box, agent))
            if model not in offered:
                return None, "box %s: unknown model %r for agent %s (it offers: %s)" % (
                    box, model, agent, ", ".join(offered))
        if size and not RE_SIZE.match(size):
            return None, ("box %s: size %r is not a size (s, m, l, xl, or <cpu>/<memory>/<disk> "
                          "like 6/12GiB/80GiB)" % (box, size))
        if sleep and not RE_SLEEP.match(sleep):
            return None, ("box %s: sleep %r is not a deep-sleep threshold (7d, 36h, 0 or never)"
                          % (box, sleep))
        clean.append({"box": box, "agent": agent, "room": ",".join(rr), "from": frm,
                      "creds": creds, "model": model, "size": size, "sleep": sleep})
    if not clean:
        return None, ("a roster names at least one member — remove boxes one at a time; "
                      "an empty fleet is a definition to retire by hand")
    # A box belongs to exactly one fleet on this host (#814): two fleets that
    # both list it would both tick it, restart it and reset it. Checked on
    # every line, not only new ones, so a hand edit that put a box in two
    # rosters is named on the next save rather than carried forward.
    from floor.fleets import claiming_fleet
    for m in clean:
        other = claiming_fleet(m["box"], CONFIG_DIR)
        if other:
            return None, ("box %s is already on fleet '%s''s roster on this host; a box "
                          "belongs to exactly one fleet (both would tick, restart and reset "
                          "it) — take it out of that roster first" % (m["box"], other))
    # A NEW line must name a box that does not exist yet (#763 round 3). Put on
    # the roster, an existing off-roster box — a gold source, a scratch box —
    # is one `crew up` would hire, which is exactly what the CLI's off-roster
    # guard on hiring exists to refuse. Adopting a box into the fleet is a
    # hand edit of fleet.roster on the host, where that choice is visible.
    # Fails closed: a host whose boxes cannot be listed adds nothing new.
    if before is not None:
        added = [m["box"] for m in clean if m["box"] not in before]
        if added:
            states, ok = box_states(strict=True)
            if not ok:
                return None, ("the host's boxes could not be listed, so a new line is not added "
                              "blind (%s may name a box this host already has) — try again, or "
                              "add it by hand" % ", ".join(added))
            for b in added:
                if b in states:
                    return None, ("box %s already exists on this host and is not on the roster; "
                                  "a roster line would make `crew up` hire it, skipping the "
                                  "off-roster protection hiring has — a new box takes a new "
                                  "name; an existing one joins the fleet by hand (fleet.roster "
                                  "on the host)" % b)
    return clean, ""


def _roster_format(clean):
    """The member lines, aligned."""
    wb = max([len(m["box"]) for m in clean] + [12])
    wa = max([len(m["agent"]) for m in clean] + [6])
    return {m["box"]: "%-*s %-*s %s%s%s%s%s%s" % (wb, m["box"], wa, m["agent"], m["room"],
                                            ("  " + m["from"]) if m["from"] else "",
                                            ("  creds=" + m["creds"]) if m.get("creds") else "",
                                            ("  model=" + m["model"]) if m.get("model") else "",
                                            ("  size=" + m["size"]) if m.get("size") else "",
                                            ("  sleep=" + m["sleep"]) if m.get("sleep") else "")
            for m in clean}


def _roster_rewrite(old_text, clean):
    """The file with its members replaced IN PLACE and everything else kept:
    every comment and blank line stays where it was — the header, a note
    between two members, a commented-out "parked" line, a trailing remark —
    a removed member's line is dropped, a kept one is rewritten aligned, and
    a new one lands after the last member (#763 round 3: the first cut kept
    the header alone and lost every other comment on the first save)."""
    fmt = _roster_format(clean)
    lines = old_text.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    out, emitted, pos = [], set(), None
    for line in lines:
        s = line.strip()
        if not s or s.startswith("#") or len(s.split()) < 3:
            out.append(line)          # prose, blank, or a line the reader skips
            continue
        name = s.split()[0]
        if name in fmt and name not in emitted:
            out.append(fmt[name]); emitted.add(name)
        # else: removed from the roster, or a duplicate of a line already
        # written — dropped either way. A new member lands where the LAST
        # member-shaped line stood, removed ones included, so a note that
        # trailed the members still trails them.
        pos = len(out)
    new = [fmt[m["box"]] for m in clean if m["box"] not in emitted]
    if pos is None:
        pos = len(out)
    out[pos:pos] = new
    return "\n".join(out) + "\n"


def _removal_refused(before, clean):
    """A member on duty is not removed from the roster (#898): the roster is
    the host tick's list, and dropping a hired member from it would leave its
    box running, armed and unwatched. Unhire first — it hands the claims back
    and stops the box — then remove. A member never hired (its box was never
    staged) and a roster line with no box are removed as before."""
    try:
        from floor import intent as member_intent
    except Exception:                                       # noqa: BLE001
        return ""
    kept = {m.get("box") for m in (clean or []) if isinstance(m, dict)}
    for box in sorted(set(before) - kept):
        if member_intent.read(box)["intent"] == "off-duty":
            continue
        if not os.path.exists(os.path.join(CONFIG_DIR, "store", "staged", box + ".bench")):
            continue
        return ("%s is on duty — Unhire it first (its claims go back to the board and its box "
                "is stopped), then remove it. Nothing was written." % box)
    return ""


def roster_set(members, actor="", etag=None):
    """roster_set_locked under the fleet's .config.lock, the lock every
    fleet.conf and roster writer takes (#1015): a refusal when another
    writer holds it: (None, conflock.Busy), which the action answers 409."""
    from floor import conflock
    try:
        with conflock.fleet_lock(CONFIG_DIR):
            return _roster_set_locked(members, actor, etag)
    except conflock.Busy as e:
        return None, e


def _roster_set_locked(members, actor="", etag=None):
    """Rewrite fleet.roster. Returns (result, error) with the registry writers'
    three outcomes: `(result, "")` landed and recorded; `(None, error)` refused
    with the file untouched; `(result, error)` landed but not recorded.

    `etag` is the digest the editor opened on (GET /api/roster): a save is a
    rewrite of the whole file from the browser's copy, so it must name the
    file it edits — without one, or against a file that changed since (a hand
    edit, another tab), the save is refused as RosterChanged and nothing
    moves (#763 round 3: the first cut dropped the other edit silently and
    journalled it as a removal). It is compared twice: once before the slow
    validation, so a stale save costs no `box list`, and once more on the
    bytes the rewrite is built from (#763 round 4)."""
    if not CONFIG_IS_OPERATOR:
        return None, ("the shipped example roster is not edited from the console: "
                      "scaffold your own fleet definition (crew init) and serve that")
    if not etag or not isinstance(etag, str):
        return None, RosterChanged("a save names the roster it edits (the etag GET /api/roster "
                                   "answered); none came — reopen the roster and apply the "
                                   "change again")
    with _ROSTER_LOCK:
        current = roster_etag()
        if etag != current:
            return None, RosterChanged("the roster changed on disk since the editor opened it "
                                       "(a hand edit, or another tab saved) — nothing was written; "
                                       "reopen the roster and apply the change again")
        before = {u["box"]: u for u in read_roster()}
        clean, err = _roster_validate(members, before)
        if err:
            return None, err
        err = _removal_refused(before, clean)
        if err:
            return None, err
        # The etag is checked AGAIN on the very bytes the rewrite reads, after
        # the slow step: _roster_validate may spend `box list`'s whole timeout
        # on a new name, and a hand edit that landed meanwhile was rewritten
        # away from the stale copy, journalled as a removal (#763 round 4).
        # _ROSTER_LOCK is this process's; the window that remains is the one
        # between this read and os.replace.
        try:
            with open(ROSTER, "rb") as f:
                raw = f.read()
        except OSError:
            raw = b""
        if hashlib.sha256(raw).hexdigest()[:16] != etag:
            return None, RosterChanged("the roster changed on disk while the save was being checked "
                                       "(a hand edit, or another tab saved) — nothing was written; "
                                       "reopen the roster and apply the change again")
        old_text = raw.decode("utf-8", "replace")
        body = _roster_rewrite(old_text, clean)
        # The record is a precondition of the write (#488 D5): a roster that
        # could change with nothing durable saying who changed it is refused.
        try:
            with open(ROSTER_JOURNAL, "a", encoding="utf-8"):
                pass
        except OSError as e:
            return None, ("the write was refused because it could not be recorded: the "
                          "roster journal %s cannot be appended to (%s). Nothing was written."
                          % (ROSTER_JOURNAL, e))
        # Onto the file the path RESOLVES to, with its mode, durably: a roster
        # kept as a symlink stays one (os.replace on the link itself swapped
        # it for a copy), a 0600 roster stays 0600 (the temp file took the
        # umask), and the bytes and the directory entry are fsynced before
        # the journal says the edit landed (#763 round 3).
        target = os.path.realpath(ROSTER)
        tmp = target + ".tmp"
        try:
            try:
                st = os.stat(target)
            except OSError:
                st = None
            with open(tmp, "w", encoding="utf-8") as f:
                f.write(body)
                f.flush()
                os.fsync(f.fileno())
            if st is not None:
                os.chmod(tmp, stat.S_IMODE(st.st_mode))
                try:
                    os.chown(tmp, st.st_uid, st.st_gid)
                except OSError:
                    pass          # another owner's file: the mode is kept, the owner is ours
            os.replace(tmp, target)
            dfd = os.open(os.path.dirname(target) or ".", os.O_RDONLY)
            try:
                os.fsync(dfd)
            finally:
                os.close(dfd)
        except OSError as e:
            try:
                os.remove(tmp)
            except OSError:
                pass
            return None, ("the write was refused: %s could not be replaced (%s). Nothing was written."
                          % (ROSTER, e))
        after = {m["box"]: m for m in clean}
        added = [b for b in after if b not in before]
        removed = [b for b in before if b not in after]
        changed = [b for b in after if b in before
                   and (before[b]["agent"], before[b]["room"], before[b].get("from", ""))
                   != (after[b]["agent"], after[b]["room"], after[b]["from"])]
        line = "%s roster set actor=%s members=%s added=%s removed=%s changed=%s\n" % (
            time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
            actor or "-",
            ",".join("%s:%s:%s%s" % (m["box"], m["agent"], m["room"], ("@" + m["from"]) if m["from"] else "")
                     for m in clean),
            ",".join(added) or "-", ",".join(removed) or "-", ",".join(changed) or "-")
        recorded, jerr = True, ""
        try:
            with open(ROSTER_JOURNAL, "a", encoding="utf-8") as f:
                f.write(line)
        except OSError as e:
            recorded, jerr = False, ("the edit LANDED and could not be recorded: the roster journal "
                                     "%s could not be appended to (%s). %s has changed on disk and no "
                                     "durable record of it exists — reconcile the journal by hand."
                                     % (ROSTER_JOURNAL, e, ROSTER))
        log(line.strip())
        return {"path": ROSTER, "etag": roster_etag(), "members": clean, "added": added,
                "removed": removed, "changed": changed, "recorded": recorded}, jerr


def box_states(strict=False):
    """name -> incus state, in ONE call rather than one per box.

    With strict=True returns (states, ok). An empty dict is ambiguous — it
    means "this host has no boxes" AND "the question could not be asked" — and
    callers that act on absence need to tell those apart. The ping tier does:
    treating a failed `box list` as "no boxes are running" switches the fast
    tier off and wipes its miss counters, in the fail-open direction, on the
    one signal whose job is noticing that something stopped answering.
    """
    rc, out, _ = run(["box", "list", "--json"], 20)
    states = {}
    ok = rc == 0
    if rc == 0:
        try:
            for b in json.loads(out):
                n = b.get("name")
                s = (b.get("state") or b.get("status") or "?")
                if isinstance(s, dict):
                    s = s.get("status", "?")
                if n:
                    states[n] = str(s).lower()
        except (ValueError, AttributeError, TypeError):
            ok = False
    return (states, ok) if strict else states
