# shellcheck shell=bash  # sourced by ../run.sh, so it has no shebang of its own
# fleet-floor/test/floor/registry.sh — the suite for floor/registry.py (#488,
# #1014).
#
# Sourced by ../run.sh, which provides ok/fail/t/api/body/status/jqf and a
# running collector on $PORT over $CREW_CONFIG_DIR. One suite per module at the
# mirrored path (#508 D2).
#
# Subject: the fleet's one repository (FLEET_REPO in fleet.conf, the `work`
# registry on the wire) and its notify registry, as the console edits them —
# what refuses, what is recorded, and that a member's own scope is gone.
#
# POSITION. This suite WRITES $CREW_CONFIG_DIR/fleet.conf and notify-repos.txt,
# so by run.sh's ordering rule it belongs after everything that READS the
# fleet definition, and it restores every file it touched before it returns.
#
# THE `gh` STUB IS THE WHOLE REACHABILITY TIER, and it is installed here rather
# than in run.sh on purpose: boxside.sh runs the real probe.sh later, which
# asks the real `gh`. `reachable.txt` beside it names the repositories it is
# willing to find; everything else 404s exactly as `gh` does. The stub resolves
# that file from its OWN path, because the process that runs it is the
# collector, spawned by run.sh long before this file is sourced.
echo
echo "== registries (#488, #1014)"

FF_REG_DIR="$CREW_CONFIG_DIR"
FF_REG_CONF="$FF_REG_DIR/fleet.conf"
FF_REG_NOTIFY="$FF_REG_DIR/notify-repos.txt"
FF_REG_JOURNAL="$FF_REG_DIR/.registry-journal.log"
FF_REG_GH="$TMP/bin/gh"
FF_REG_REACHABLE="$TMP/bin/reachable.txt"
cp "$FF_REG_CONF" "$TMP/fleet.conf.before-registry"
printf 'heavy-duty/crew\nheavy-duty/box\nheavy-duty/ceremony\nheavy-duty/rig\n' \
  >"$FF_REG_REACHABLE"
cat >"$FF_REG_GH" <<'GHSTUB'
#!/usr/bin/env bash
# The reachability probe's whole world, for fleet-floor/test/floor/registry.sh.
if [ "${1:-}" = api ] && [ "${2#repos/}" != "${2:-}" ]; then
  repo="${2#repos/}"
  if grep -qxF "$repo" "$(dirname "$0")/reachable.txt" 2>/dev/null; then
    printf '%s\n' "$repo"; exit 0
  fi
  echo "gh: Not Found (HTTP 404)" >&2; exit 1
fi
echo "gh stub: unexpected invocation: $*" >&2; exit 2
GHSTUB
chmod +x "$FF_REG_GH"

# The operator's own lines around the key: a write is a line edit of
# fleet.conf, and every other line must survive it.
{
  printf '# the operator'"'"'s own comment\n'
  printf 'FLEET_REPO="heavy-duty/crew"  # the one\n'
  printf 'FLEET_BENCH="someone"\n'
} >>"$FF_REG_CONF"
printf '# notify extras\nheavy-duty/ceremony\n\n# a comment BETWEEN two entries\nheavy-duty/rig\n' >"$FF_REG_NOTIFY"
rm -f "$FF_REG_JOURNAL"

# reg BODY -> the /api/command reply for one registry action
reg() { body POST /api/command "$1"; }
# regf KIND -> the fleet-wide entries the collector serves, comma-joined
regf() { body GET /api/registries | jqf "','.join(d['fleet']['$1']['entries'])"; }
regbe() { body GET /api/registries | jqf "','.join(d['boxes']['$1']['$2']['entries'])"; }
# repo_lines -> every FLEET_REPO line of fleet.conf, |-joined
repo_lines() { grep -E '^[[:space:]]*FLEET_REPO=' "$FF_REG_CONF" | paste -sd'|' -; }

# --- reading -----------------------------------------------------------------
t "registry: both registries are served" "work,notify" \
  "$(body GET /api/registries | jqf "','.join(sorted(d['fleet'].keys(),key=['work','notify'].index))")"
t "registry: the work registry is the fleet's FLEET_REPO" "heavy-duty/crew" "$(regf work)"
t "registry: ...said as that key of fleet.conf" "FLEET_REPO $FF_REG_CONF" \
  "$(body GET /api/registries | jqf "d['fleet']['work']['key']+' '+d['fleet']['work']['path']")"
t "registry: the fleet-wide notify list is read off disk" "heavy-duty/ceremony,heavy-duty/rig" "$(regf notify)"
t "registry: every member works the fleet's repository" "heavy-duty/crew" "$(regbe ff-working work)"
# A HAND EDIT, PICKED UP WITH NO RESTART (D4): the last assignment wins, as the
# CLI reads it.
printf 'FLEET_REPO=heavy-duty/box\n' >>"$FF_REG_CONF"
t "registry: a hand edit to fleet.conf is picked up without a restart" "heavy-duty/box" "$(regf work)"
# Scope is gone: a leftover per-member file narrows nothing.
mkdir -p "$FF_REG_DIR/repos.d"; printf 'heavy-duty/rig\n' >"$FF_REG_DIR/repos.d/ff-working.txt"
t "registry: a leftover repos.d selection narrows nothing" "heavy-duty/box" "$(regbe ff-working work)"
rm -rf "$FF_REG_DIR/repos.d"
# A definition still naming its work in repos.txt is said, not served (#1014).
sed -i '/^[[:space:]]*FLEET_REPO=/d' "$FF_REG_CONF"
printf 'heavy-duty/crew\nheavy-duty/box\n' >"$FF_REG_DIR/repos.txt"
t "registry: a legacy repos.txt is not read as the fleet's repository" "" "$(regf work)"
case "$(body GET /api/registries | jqf "d['fleet']['work']['problem']")" in
  *"works 2 repositories (heavy-duty/crew heavy-duty/box) in repos.txt"*"migrate-repo --keep"*) r1=said ;;
  *) r1=SILENT ;;
esac
t "registry: ...and the snapshot says it must be split, naming them" said "$r1"
# The floor does not write over a definition the CLI has not migrated: the
# write would leave FLEET_REPO and repos.txt disagreeing (#1028 review M2).
FF_REG_LEG="$(reg '{"action":"registry-set","kind":"work","entries":["heavy-duty/crew"]}')"
t "registry: a legacy fleet's repository is not written from the floor" "False True" \
  "$(printf '%s' "$FF_REG_LEG" | jqf "'%s %s' % (d['ok'], d['refused'])")"
case "$(printf '%s' "$FF_REG_LEG" | jqf "d['error']")" in
  "this fleet is not migrated yet — "*"works 2 repositories (heavy-duty/crew heavy-duty/box) in repos.txt"*) r1=said ;;
  *) r1=SILENT ;;
esac
t "registry: ...saying it is not migrated, and why" said "$r1"
t "registry: ...and nothing lands" 0 "$(grep -c '^[[:space:]]*FLEET_REPO=' "$FF_REG_CONF")"
printf 'FLEET_REPO=heavy-duty/crew\n' >>"$FF_REG_CONF"
case "$(reg '{"action":"registry-set","kind":"work","entries":["heavy-duty/ceremony"]}' | jqf "d['error']")" in
  *"works heavy-duty/crew (FLEET_REPO), but its repos.txt still names heavy-duty/crew heavy-duty/box"*"migrate-repo --keep heavy-duty/crew") r1=said ;;
  *) r1=SILENT ;;
esac
t "registry: a FLEET_REPO beside a repos.txt naming others is refused too, naming both" said "$r1"
sed -i '/^[[:space:]]*FLEET_REPO=/d' "$FF_REG_CONF"
rm -f "$FF_REG_DIR/repos.txt"
printf '# the one\nFLEET_REPO="heavy-duty/crew"  # the one\n' >>"$FF_REG_CONF"

# --- the work write: one repository, written as FLEET_REPO -------------------
FF_REG_OUT="$(reg '{"action":"registry-set","kind":"work","entries":["heavy-duty/ceremony"]}')"
t "registry: the fleet's repository is editable from the floor" True \
  "$(printf '%s' "$FF_REG_OUT" | jqf "d['ok']")"
t "registry: ...and served at once" "heavy-duty/ceremony" "$(regf work)"
t "registry: ...as one FLEET_REPO line in place of the old" 'FLEET_REPO=heavy-duty/ceremony' "$(repo_lines)"
t "registry: ...reporting what moved" "heavy-duty/ceremony heavy-duty/crew" \
  "$(printf '%s' "$FF_REG_OUT" | jqf "' '.join(d['registry']['added']+d['registry']['removed'])")"
t "registry: ...keeping the operator's other lines" "1 1" \
  "$(grep -c "^# the operator's own comment$" "$FF_REG_CONF") $(grep -c '^FLEET_BENCH="someone"$' "$FF_REG_CONF")"
# ONE FLEET, ONE REPOSITORY: a second is refused, for every fleet, with the
# CLI's words, and nothing lands.
FF_REG_TWO="$(reg '{"action":"registry-set","kind":"work","entries":["heavy-duty/ceremony","heavy-duty/rig"]}')"
t "registry: a second repository is refused" "False True" \
  "$(printf '%s' "$FF_REG_TWO" | jqf "'%s %s' % (d['ok'], d['refused'])")"
case "$(printf '%s' "$FF_REG_TWO" | jqf "d['error']")" in
  *"one fleet, one repository (#1014)"*"not 2 (heavy-duty/ceremony, heavy-duty/rig)"*"make a new fleet"*) r1=stated ;;
  *) r1=SILENT ;;
esac
t "registry: ...saying one fleet, one repository, and naming both" stated "$r1"
t "registry: ...and nothing lands" "heavy-duty/ceremony" "$(regf work)"
# Clearing it is a write too: the fleet then works nothing.
t "registry: the repository can be cleared" True \
  "$(reg '{"action":"registry-set","kind":"work","entries":[]}' | jqf "d['ok']")"
t "registry: ...leaving FLEET_REPO empty" 'FLEET_REPO=' "$(repo_lines)"
reg '{"action":"registry-set","kind":"work","entries":["heavy-duty/crew"]}' >/dev/null
# Scope's routes are gone: a member has no registry of its own to set.
for FF_REG_ACT in registry-override registry-inherit; do
  t "registry: $FF_REG_ACT is no longer a command" False \
    "$(reg "{\"action\":\"$FF_REG_ACT\",\"box\":\"ff-working\",\"kind\":\"work\",\"entries\":[\"heavy-duty/rig\"]}" | jqf "d['ok']")"
done
t "registry: ...and writes no per-member file" 0 \
  "$(test -e "$FF_REG_DIR/repos.d" && echo 1 || echo 0)"

# --- what refuses (D3) -------------------------------------------------------
FF_REG_BAD="$(reg '{"action":"registry-set","kind":"work","entries":["not a repo"]}')"
t "registry: a malformed entry is refused" "False True" \
  "$(printf '%s' "$FF_REG_BAD" | jqf "'%s %s' % (d['ok'], d['refused'])")"
case "$(printf '%s' "$FF_REG_BAD" | jqf "d['error']")" in
  *"is not a repository"*) r1=stated ;; *) r1=SILENT ;;
esac
t "registry: ...with a reason naming what is wrong" stated "$r1"
FF_REG_GONE="$(reg '{"action":"registry-set","kind":"work","entries":["heavy-duty/nosuchrepo"]}')"
case "$(printf '%s' "$FF_REG_GONE" | jqf "d['error']")" in
  *"heavy-duty/nosuchrepo"*"cannot reach"*) r1=named ;; *) r1=VAGUE ;;
esac
t "registry: an unreachable repository is refused, naming it and why" named "$r1"
t "registry: ...and the edit does not land" "heavy-duty/crew" "$(regf work)"

# --- notify: still a list, still a line edit ---------------------------------
FF_REG_OUT="$(reg '{"action":"registry-set","kind":"notify","entries":["heavy-duty/ceremony","heavy-duty/rig","heavy-duty/box"]}')"
t "registry: the notify list still takes several repositories" "heavy-duty/ceremony,heavy-duty/rig,heavy-duty/box" "$(regf notify)"
t "registry: ...as a line edit keeping the comment between entries" 1 \
  "$(grep -c '^# a comment BETWEEN two entries$' "$FF_REG_NOTIFY")"

# --- the record (D5) ---------------------------------------------------------
t "registry: every write is journalled, naming the operator" 0 \
  "$(grep -cv "actor=$USER" "$FF_REG_JOURNAL")"
case "$(cat "$FF_REG_JOURNAL")" in
  *"set-fleet:work file=fleet.conf box=- actor=$USER entries=heavy-duty/ceremony added=heavy-duty/ceremony removed=heavy-duty/crew"*) r1=named ;;
  *) r1=MISSING ;;
esac
t "registry: ...the file, the state applied and what moved" named "$r1"
t "registry: a refused write is not journalled" 0 "$(grep -c 'nosuchrepo\|set-fleet:work.*entries=heavy-duty/ceremony,heavy-duty/rig ' "$FF_REG_JOURNAL")"
# THE RECORD IS A PRECONDITION OF THE WRITE: a journal path occupied by
# something that is not an appendable file refuses the edit before it moves.
mv "$FF_REG_JOURNAL" "$FF_REG_JOURNAL.aside"
mkdir "$FF_REG_JOURNAL"
FF_REG_NOJ="$(reg '{"action":"registry-set","kind":"work","entries":["heavy-duty/box"]}')"
case "$(printf '%s' "$FF_REG_NOJ" | jqf "d['error']")" in
  *".registry-journal.log"*"nothing was written"*) r1=named ;; *) r1=VAGUE ;;
esac
t "registry: a write that cannot be recorded is refused, saying nothing landed" named "$r1"
t "registry: ...and the repository is untouched" "heavy-duty/crew" "$(regf work)"
rmdir "$FF_REG_JOURNAL"
mv "$FF_REG_JOURNAL.aside" "$FF_REG_JOURNAL"

# A write the filesystem refuses after the precondition is an ordinary refusal,
# not a dropped request: driven through `registry_command` in its own fleet
# definition, with the notify file occupied by a directory.
FF_REG_ESC="$TMP/reg-esc"
mkdir -p "$FF_REG_ESC/notify-repos.txt"
printf 'ff-alt claude-builder\n' >"$FF_REG_ESC/fleet.roster"
cp "$FLOOR/../examples/fleet.conf" "$FLOOR/../examples/doctrine.conf" "$FF_REG_ESC/"
FF_REG_ESCR="$(CREW_CONFIG_DIR="$FF_REG_ESC" PYTHONPATH="$FLOOR/server" python3 -c '
import os
import floor.actions as a
import floor.registry as r
try:
    code, reply = a.registry_command(
        "registry-set", "", {"kind": "notify", "entries": ["heavy-duty/crew"]}, "tester")
except OSError as e:                     # what the handler used to be handed
    print("ESCAPED|%s" % type(e).__name__)
    raise SystemExit(0)
err = reply.get("error") or ""
print("|".join(str(x) for x in [
    code, reply["refused"], "notify-repos.txt" in err, "Nothing was written" in err,
    os.path.getsize(r.JOURNAL)]))
' 2>&1 | tail -1)"
t "registry: a write the filesystem refuses is a refusal, not a dropped request" \
  "400|True|True|True|0" "$FF_REG_ESCR"

# --- the floor's halves, unit by unit (#1028 review) ---------------------------
# _one_repository: none or one valid repository for the work registry; the
# notify list is not bounded.
t "registry: _one_repository's verdicts" "ok|ok|invalid|invalid|two|ok" "$(PYTHONPATH="$FLOOR/server" CREW_CONFIG_DIR="$FF_REG_ESC" python3 -c '
import floor.registry as r
def v(kind, e):
    m = r._one_repository(kind, e)
    if not m: return "ok"
    if "is not one owner/name repository" in m: return "invalid"
    if "one fleet, one repository (#1014): a fleet works one, not 2 (a/b, c/d)" in m: return "two"
    return "OTHER:" + m
print("|".join([v("work", []), v("work", ["o/r"]), v("work", ["o/.."]), v("work", ["o/."]),
                v("work", ["a/b", "c/d"]), v("notify", ["a/b", "c/d"])]))
')"
# fleetrepo.problem, every branch, against the CLI's own sentences; and a
# fleet.conf that is not UTF-8 is read, not a crash.
FF_REG_PB="$TMP/reg-problem"; mkdir -p "$FF_REG_PB"
ff_reg_problem() { PYTHONPATH="$FLOOR/server" python3 -c 'import sys; from floor import fleetrepo as F; print(F.problem(sys.argv[1]))' "$FF_REG_PB"; }
printf 'FLEET_REPO="o/r x"\n' >"$FF_REG_PB/fleet.conf"
t "registry: problem — an invalid FLEET_REPO" "FLEET_REPO=o/r x in $FF_REG_PB/fleet.conf is not one owner/name repository — one fleet, one repository (#1014)" "$(ff_reg_problem)"
printf 'FLEET_REPO=o/r\xff\n' >"$FF_REG_PB/fleet.conf"
t "registry: problem — bytes that are not UTF-8 are invalid, not a crash" 1 "$(ff_reg_problem 2>&1 | grep -c 'is not one owner/name repository')"
printf 'FLEET_REPO=o/r\n' >"$FF_REG_PB/fleet.conf"; printf 'o/x # one\no/y\n' >"$FF_REG_PB/repos.txt"
t "registry: problem — a repos.txt disagreeing with FLEET_REPO" "$FF_REG_PB works o/r (FLEET_REPO), but its repos.txt still names o/x o/y — one fleet, one repository (#1014): it does not run until they agree. Put repos.txt aside with: crew fleet migrate-repo --keep o/r" "$(ff_reg_problem)"
printf 'o/r  # the same\n' >"$FF_REG_PB/repos.txt"
t "registry: problem — one that agrees is none" "" "$(ff_reg_problem)"
: >"$FF_REG_PB/fleet.conf"
t "registry: problem — one legacy entry" "$FF_REG_PB still names its repository in repos.txt, which is no longer read: one fleet, one repository, named by FLEET_REPO in fleet.conf (#1014) — move it there with: crew fleet migrate-repo" "$(ff_reg_problem)"
printf 'o/a\no/b  # two\no/a\n' >"$FF_REG_PB/repos.txt"
t "registry: problem — several legacy entries" "$FF_REG_PB works 2 repositories (o/a o/b) in repos.txt — one fleet, one repository (#1014): it does not run until it is split. Keep one with: crew fleet migrate-repo --keep <owner/name>; and make a fleet for each of the others: crew init --fleet <id> --repo <owner/name>" "$(ff_reg_problem)"
rm -f "$FF_REG_PB/repos.txt"; mkdir "$FF_REG_PB/notify-repos.d"
t "registry: problem — per-member scope left behind" "$FF_REG_PB still holds per-member scope (notify-repos.d), which is no longer read: every member works the fleet's one repository (#1014) — put it aside with: crew fleet migrate-repo" "$(ff_reg_problem)"
# ...and the CLI says each of them word for word.
FF_REG_CLIP="$(bash -c '
  for fn in fleet_repo_valid fleet_repo_value fleet_repo_raw fleet_legacy_entries fleet_flag fleet_repo_problem registry_scope_leftovers; do
    eval "$(sed -n "/^$fn() {/,/^}/p" "$1")"
  done
  eval "$(grep "^FLEET_REPO_RE=" "$1")"
  fleet_dirs() { :; }
  fleet_repo_problem "$2" "$2/fleet.conf"' _ "$FLOOR/../cli/crew" "$FF_REG_PB")"
t "registry: problem — the CLI's sentence is the floor's" "$(ff_reg_problem)" "$FF_REG_CLIP"
rm -rf "$FF_REG_PB"
# The floor's write: every FLEET_REPO line, an export one too, becomes one;
# and it waits for the fleet's .config.lock, the CLI's, refusing when held.
printf '# keep me\nexport FLEET_REPO=o/old\nFLEET_BENCH=x\nFLEET_REPO=o/older\n' >"$FF_REG_ESC/fleet.conf"
PYTHONPATH="$FLOOR/server" CREW_CONFIG_DIR="$FF_REG_ESC" python3 -c 'import floor.registry as r; r._write_work(["o/new"])'
t "registry: the floor's write replaces every FLEET_REPO line, an export one too" \
  "# keep me|FLEET_REPO=o/new|FLEET_BENCH=x" "$(paste -sd'|' "$FF_REG_ESC/fleet.conf")"
FF_REG_MARK='# --- managed by crew config (do not edit below) ---'
printf '# mine\n%s\nFLEET_HUMAN=m\n' "$FF_REG_MARK" >"$FF_REG_ESC/fleet.conf"
PYTHONPATH="$FLOOR/server" CREW_CONFIG_DIR="$FF_REG_ESC" python3 -c 'import floor.registry as r; r._write_work(["o/new"])'
t "registry: the floor's write goes above crew config's managed block" \
  "# mine|# the fleet's one repository (#1014).|FLEET_REPO=o/new|$FF_REG_MARK|FLEET_HUMAN=m" "$(paste -sd'|' "$FF_REG_ESC/fleet.conf")"
printf '# mine\n%s\nFLEET_REPO=o/managed\n' "$FF_REG_MARK" >"$FF_REG_ESC/fleet.conf"
t "registry: ...and refuses a FLEET_REPO inside it, writing nothing" "Managed|# mine|$FF_REG_MARK|FLEET_REPO=o/managed" \
  "$(PYTHONPATH="$FLOOR/server" CREW_CONFIG_DIR="$FF_REG_ESC" python3 -c '
import floor.fleetrepo as F, floor.registry as r
try:
    r._write_work(["o/new"]); print("WROTE")
except F.Managed:
    print("Managed")
')|$(paste -sd'|' "$FF_REG_ESC/fleet.conf")"
printf 'FLEET_REPO=o/new\n' >"$FF_REG_ESC/fleet.conf"
t "registry: ...under the fleet's lock, refusing while another writer holds it" "Busy|FLEET_REPO=o/new" \
  "$(flock "$FF_REG_ESC/.config.lock" env PYTHONPATH="$FLOOR/server" CREW_CONFIG_DIR="$FF_REG_ESC" CREW_CONFIG_LOCK_WAIT_S=0 python3 -c '
import floor.fleetrepo as F, floor.registry as r
try:
    r._write_work(["o/other"]); print("WROTE")
except F.Busy:
    print("Busy")
')|$(grep '^FLEET_REPO=' "$FF_REG_ESC/fleet.conf")"

# THE ONE WINDOW THE PRECONDITION CANNOT CLOSE — the append failing AFTER the
# registry has been replaced — has a defined outcome rather than a silence, and
# it is asserted here because HTTP cannot reach into it: the failure has to be
# injected between two statements inside one call. Driven against the shipped
# module in its own fleet definition, so nothing here touches the collector's.
FF_REG_ALT="$TMP/reg-alt"
mkdir -p "$FF_REG_ALT"
printf 'ff-alt claude-builder\n' >"$FF_REG_ALT/fleet.roster"
# `floor.roster` refuses an incomplete definition at IMPORT, which is the
# refusal #508 D4 kept, so this one carries the shipped conf files beside the
# registry it is here to write.
cp "$FLOOR/../examples/fleet.conf" "$FLOOR/../examples/doctrine.conf" "$FF_REG_ALT/"
printf 'FLEET_REPO=heavy-duty/crew\n' >>"$FF_REG_ALT/fleet.conf"
FF_REG_LANDED="$(CREW_CONFIG_DIR="$FF_REG_ALT" PYTHONPATH="$FLOOR/server" python3 -c '
import floor.registry as r
import floor.actions as a
# A removal, so the reachability probe is never asked and this case is about
# the record and nothing else.
r._journal = lambda *args, **kw: (False, "the edit LANDED and could not be recorded: forced")
res, err = r.set_fleet("work", [], "tester")
on_disk = ["empty" if not r.fleet_entries("work") else ",".join(r.fleet_entries("work"))]
# The mapping the page reads: an error WITH a result is a landed edit, so it is
# a 500 and not a refusal, and the result travels with it.
a.set_fleet = lambda *args, **kw: (res, err)
code, reply = a.registry_command("registry-set", "", {"kind": "work"}, "tester")
print("|".join(str(x) for x in [
    res is not None, res["recorded"], "LANDED" in err,
    ",".join(on_disk), code, reply["refused"], reply["registry"] is not None]))
' 2>&1 | tail -1)"
t "registry: a record that fails after the write reports the edit as landed" \
  "True|False|True|empty|500|False|True" "$FF_REG_LANDED"

# CONCURRENT WRITES TO ONE REGISTRY, through the real collector rather than a
# simulation of it: `server.py` is a ThreadingHTTPServer, so these run in
# genuinely parallel handlers. The read-modify-write used to be unserialised,
# so a reply and its journal line could describe input another thread had
# replaced. Twelve writes alternating between two states: whichever wins, the
# file must be exactly one of them, and every write must leave one record of
# the state IT submitted.
#
# WHAT THIS CASE PROVES, EXACTLY, because a comment that overclaims is worse
# than none: the per-kind LOCK, and the record's accuracy under it. It does NOT
# discriminate `_rewrite`'s unique temporary name — reverting `mkstemp` to the
# old per-process `<path>.crew-floor.<pid>` leaves all five assertions green,
# because within one floor process the lock alone keeps two handlers out of the
# shared name. `mkstemp` is defended in `_rewrite`'s own docstring for the case
# a lock cannot reach — two floor processes over one definition — and that case
# has no coverage here and is not staged by this suite.
#
# FIRED FROM PYTHON THREADS, NOT BACKGROUNDED SUBSHELLS, which is the idiom
# `floor/server.sh` states for its own concurrency case. The reason it gives —
# a `( ... ) &` inheriting the parent's EXIT trap — is only half of it, and the
# other half cost this suite a run: a bare `wait` here waits for EVERY child of
# run.sh, and `SRV`, the collector under test, is one of them. It never exits,
# so the suite blocks until `timeout` sends TERM; the TERM trap runs cleanup
# and RETURNS rather than exiting, so `wait` comes back, the script carries on,
# and the remaining four hundred assertions run against a $TMP that cleanup has
# just deleted and a collector it has just killed. The cascade reads like a
# hundred unrelated failures across five suites. Threads have neither hazard:
# they are joined by name and no shell trap is anywhere near them.
FF_REG_J0="$(wc -l <"$FF_REG_JOURNAL" | tr -d ' ')"
FF_REG_CCOK="$(FF_REG_PORT="$PORT" FF_REG_USER="$USER" FF_REG_PASSWD="$PASSWD" \
python3 - <<'PY_REGCC'
import base64, json, os, threading, urllib.request

port = os.environ["FF_REG_PORT"]
auth = "Basic " + base64.b64encode(
    ("%s:%s" % (os.environ["FF_REG_USER"], os.environ["FF_REG_PASSWD"])).encode()
).decode()
done, lock = [], threading.Lock()


def hit(i):
    # Alternating between two states, so a write that reports the input another
    # thread replaced is visible in the file rather than only in the log.
    entries = (["heavy-duty/crew"] if i % 2 == 0
               else ["heavy-duty/ceremony"])
    req = urllib.request.Request(
        "http://127.0.0.1:%s/api/command" % port,
        data=json.dumps({"action": "registry-set", "kind": "work",
                         "entries": entries}).encode(), method="POST")
    req.add_header("Authorization", auth)
    req.add_header("Content-Type", "application/json")
    try:
        good = bool(json.load(urllib.request.urlopen(req, timeout=30)).get("ok"))
    except Exception:                          # an errored request is a failure
        good = False
    with lock:
        done.append(good)


threads = [threading.Thread(target=hit, args=(i,)) for i in range(12)]
for th in threads:
    th.start()
for th in threads:
    th.join()
print(sum(1 for x in done if x))
PY_REGCC
)"
t "registry: twelve concurrent writes to one registry all succeed" 12 "$FF_REG_CCOK"
case "$(regf work)" in
  "heavy-duty/crew"|"heavy-duty/ceremony") r1=one-of-them ;;
  *) r1="INTERLEAVED: $(regf work)" ;;
esac
t "registry: ...leaving the file as exactly one of the submitted states" one-of-them "$r1"
t "registry: ...with one journal line per write, none lost" 12 \
  "$(($(wc -l <"$FF_REG_JOURNAL" | tr -d ' ') - FF_REG_J0))"
# AND EACH OF THEM ACCURATE ABOUT ITS OWN WRITE, which is the half a count
# cannot reach: twelve lines can be twelve lines and say nothing about what any
# of them applied. Six threads submit one state and six the other, so the
# twelve new records must split exactly six and six on `entries=` — every
# submitted write associated with exactly one record describing it.
#
# This is the assertion the record's OLD shape could not have: `added=` and
# `removed=` alone, a write to the state the file already held journalled
# `added=- removed=-`, and a `_journal` handed empty deltas for every fleet
# write left the whole suite green. Both halves of that collapse this to `0 0`.
# Matched with the trailing ` added=` so the narrower state cannot be counted
# inside the wider one's line.
FF_REG_CCJ="$(tail -n +"$((FF_REG_J0 + 1))" "$FF_REG_JOURNAL")"
t "registry: ...each recording the state that write submitted, six and six" "6 6" \
  "$(printf '%s\n' "$FF_REG_CCJ" | grep -cF 'entries=heavy-duty/crew added=' || true) $(
     printf '%s\n' "$FF_REG_CCJ" | grep -cF 'entries=heavy-duty/ceremony added=' || true)"
# AND THE DELTAS BESIDE IT STILL DESCRIBE THEIR OWN WRITE. Six threads submit
# one state and six the other and the lock serialises them, so in that serial
# order at least one adjacent pair differs and at least one record must carry a
# real move — whichever way the twelve interleave. This is the assertion that
# `_journal` handed empty deltas for every write fails: `entries=` alone would
# leave such a record perfectly accurate about the state it applied while
# claiming nothing ever moved.
#
# A HERE-STRING AND NOT A PIPE, which #449's guard is about and which
# `pipefail-grep-q-guard-finds-zero` enforces over this whole tree: `grep -q`
# exits at its first match, the writer upstream of a pipe takes SIGPIPE for it,
# and under `set -o pipefail` that becomes the command substitution's status —
# a red that depends on how fast the two ends of the pipe are scheduled. The
# counting greps above are outside the class for the reason the guard's
# population is: `-c` reads its input to the end, so there is no early exit to
# signal.
t "registry: ...and at least one of them records the move it made" moved \
  "$(grep -qvF 'added=- removed=-' <<<"$FF_REG_CCJ" && echo moved || echo ALL-EMPTY)"
# `find` on a directory that is not there prints nothing and `wc -l` says 0, so
# this assertion would PASS on a definition the suite had lost. The directory is
# proved present first, and it is the same reading either way.
t "registry: ...and no temporary file left in the fleet definition" present-0 \
  "$([ -d "$FF_REG_DIR" ] && printf 'present-%s' \
     "$(find "$FF_REG_DIR" -maxdepth 1 -name '.fleet.conf.*' | wc -l | tr -d ' ')" \
     || printf 'DEFINITION-GONE')"
t "registry: ...and exactly one FLEET_REPO line after them all" 1 "$(grep -c '^[[:space:]]*FLEET_REPO=' "$FF_REG_CONF")"
reg '{"action":"registry-set","kind":"work","entries":["heavy-duty/crew"]}' >/dev/null

# --- the transport half: cli/crew stages what the console names -------------
# The console's write is inert unless the transport picks it up: cli/crew's
# registry_seed writes a box's work registry from the same FLEET_REPO. The
# functions are EXTRACTED rather than the file sourced (cli/crew ends in a
# dispatch), on the `/^name() {/,/^}/` range.
FF_REG_ROOT="$(cd "$FLOOR/.." && pwd)"
FF_REG_FNS="config_file registry_entries fleet_repo_valid fleet_repo_value fleet_repo_raw fleet_repo_in fleet_repo work_seed_write registry_seed registry_seed_discard"
ff_reg_staged() { # KIND — the staged file's entries, the temp one discarded
  CONFIG_DIR="$FF_REG_DIR" CREW_ROOT="$FF_REG_ROOT" FF_REG_CLI="$FF_REG_ROOT/cli/crew" FF_REG_FNS="$FF_REG_FNS" \
  bash -c '
    die() { echo "$*" >&2; exit 1; }
    for fn in $FF_REG_FNS; do eval "$(sed -n "/^$fn() {/,/^}/p" "$FF_REG_CLI")"; done
    eval "$(grep "^FLEET_REPO_RE=" "$FF_REG_CLI")"
    FLEET_CONF="$(config_file fleet.conf)"
    NOTIFY_REPOS_SEED="$(config_file notify-repos.txt)"
    seed="$(registry_seed "$1")"
    registry_entries "$seed" | paste -sd, -
    registry_seed_discard "$1" "$seed"
  ' _ "$1"
}
reg '{"action":"registry-set","kind":"work","entries":["heavy-duty/box"]}' >/dev/null
t "registry: the transport stages the repository the console set" "heavy-duty/box" "$(ff_reg_staged work)"
t "registry: ...which is what the console renders for every member" "$(regbe ff-idle work)" "$(ff_reg_staged work)"
t "registry: ...and the notify list as the console serves it" "$(regf notify)" "$(ff_reg_staged notify)"
reg '{"action":"registry-set","kind":"work","entries":["heavy-duty/crew"]}' >/dev/null

# A FLEET-WIDE FILE THE DEFINITION DOES NOT HAVE. `notify-repos.txt` is
# optional in a hand-built definition and `config_file` resolves an absent one
# to the SHIPPED `examples/` copy, which names nine live repositories the
# transport stages to every box. A floor that read only the definition
# directory would render that as an empty notify universe — and an operator
# filling in an empty list from the console would drop eight sweep targets the
# fleet was actually working. Must fail: a console that disagrees with what the
# next upgrade stages.
rm -f "$FF_REG_NOTIFY"
# Normalised, because both halves print a normalised root: the floor's
# CREW_ROOT and the CLI's are each a `cd ... && pwd`, so an expectation carrying
# a literal `fleet-floor/..` names the same file by a name neither of them ever
# prints.
FF_REG_SHIPPED="$FF_REG_ROOT/examples/notify-repos.txt"
FF_REG_SHIPPED_CK="$(cksum <"$FF_REG_SHIPPED")"
t "registry: a fleet-wide file the definition lacks is served from the shipped one" \
  "$(grep -vE '^[[:space:]]*(#|$)' "$FF_REG_SHIPPED" | paste -sd, -)" "$(regf notify)"
t "registry: ...so the console and the transport agree with no file at all" \
  "$(regf notify)" "$(ff_reg_staged notify)"
t "registry: ...said as a fallback and not as the definition's own file" False \
  "$(body GET /api/registries | jqf "d['fleet']['notify']['present']")"
t "registry: ...naming the file it is being served from" "$FF_REG_SHIPPED" \
  "$(body GET /api/registries | jqf "d['fleet']['notify']['served_from']")"
# THE READ FALLS BACK AND THE WRITE NEVER DOES: a save materialises the
# operator's own file, carrying the shipped file's comments with it because the
# edit is a line edit of what they were looking at, and the installed tree is
# left exactly as it shipped.
FF_REG_ONE="$(grep -vE '^[[:space:]]*(#|$)' "$FF_REG_SHIPPED" | head -1)"
reg "{\"action\":\"registry-set\",\"kind\":\"notify\",\"entries\":[\"$FF_REG_ONE\"]}" >/dev/null
t "registry: saving a fallback list writes the fleet definition's own file" 1 \
  "$(test -f "$FF_REG_NOTIFY" && echo 1 || echo 0)"
t "registry: ...with what was saved in it" "$FF_REG_ONE" "$(regf notify)"
t "registry: ...carrying the shipped file's own comments across" 1 \
  "$(grep -c '^# notify-repos.txt' "$FF_REG_NOTIFY")"
t "registry: ...which is now the definition's own list, not a fallback" True \
  "$(body GET /api/registries | jqf "d['fleet']['notify']['present']")"
# Must fail: a console write reaching into the installed tree.
t "registry: ...and the shipped file is untouched" "$FF_REG_SHIPPED_CK" \
  "$(cksum <"$FF_REG_SHIPPED")"

# --- leave the definition as this suite found it -----------------------------
rm -f "$FF_REG_GH" "$FF_REG_REACHABLE" "$FF_REG_JOURNAL"
rm -rf "$FF_REG_DIR/repos.d" "$FF_REG_DIR/notify-repos.d"
cp "$TMP/fleet.conf.before-registry" "$FF_REG_CONF"
rm -f "$FF_REG_NOTIFY"
