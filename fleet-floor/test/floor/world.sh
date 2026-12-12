# shellcheck shell=bash  # sourced by ../run.sh, so it has no shebang of its own
# fleet-floor/test/floor/world.sh — the suite for floor/world.py (#932): the
# host as one world. Its own collector over its own host, on PORT+10: an index
# of fleets (a project fleet, a legacy one with two repositories and a
# two-role line, the planner's chair), the world's layout store under its own
# data dir, and a page tree of its own at CREW_FLOOR_WORLD_DIR.
#
# The CLI the jobs run is a stub that records its argv and environment and
# exits as told, like workspaces.sh's; the verbs whose effect the world reads
# back — `init`, a chair's `init`, `box rm` and `fleet rm` — are handed to the
# real CLI, which reaches the stub box. Nothing here provisions anything.
echo
echo "== the world (#932)"
WD="$TMP/world"; WD_DATA="$WD/data"; WD_IDX="$WD_DATA/fleets"; WD_STATE="$WD/hoststate"
WD_ETC="$WD/etc"; WD_PAGE="$WD/page"; WD_BIN="$WD/bin"
mkdir -p "$WD_IDX/alpha" "$WD_IDX/legacy" "$WD_IDX/planner" "$WD_STATE" "$WD_ETC" "$WD_BIN" \
  "$WD_PAGE/assets" "$WD_PAGE/vendor/three" "$WD/xdg" "$WD/boxstate"
for f in alpha legacy planner; do printf 'FLEET_HUMAN=fixture\n' >"$WD_IDX/$f/fleet.conf"; done
printf 'FLEET_REPO=heavy-duty/alpha\n' >>"$WD_IDX/alpha/fleet.conf"
# A legacy fleet still listing two repositories in repos.txt (#1014).
printf 'heavy-duty/rig\nheavy-duty/cast\n' >"$WD_IDX/legacy/repos.txt"
printf '# its home\nFLEET_REPO=heavy-duty/log\n' >>"$WD_IDX/planner/fleet.conf"
printf 'alpha-tri claude triage\nalpha-build claude builder\nalpha-rev codex reviewer\n' >"$WD_IDX/alpha/fleet.roster"
printf 'legacy-two claude builder,reviewer\nlegacy-odd claude planner\n' >"$WD_IDX/legacy/fleet.roster"
printf 'planner claude planner size=s\n' >"$WD_IDX/planner/fleet.roster"
WD_FIX="$WD/fixture.txt"
printf 'alpha-tri running healthy\nalpha-build running healthy\nalpha-rev stopped healthy\nlegacy-two running healthy\nlegacy-odd running healthy\nplanner running healthy\n' >"$WD_FIX"
WD_CALLS="$WD/box-calls.log"; : >"$WD_CALLS"
ln -sf "$HERE/stub-box" "$WD_BIN/box"
# The reachability probe's world for New room: the repositories `gh` finds.
printf 'heavy-duty/gamma\nheavy-duty/delta\nheavy-duty/alpha\n' >"$WD_BIN/reachable.txt"
cat >"$WD_BIN/gh" <<'GHSTUB'
#!/usr/bin/env bash
if [ "${1:-}" = api ] && [ "${2#repos/}" != "${2:-}" ]; then
  repo="${2#repos/}"
  if grep -qxF "$repo" "$(dirname "$0")/reachable.txt" 2>/dev/null; then printf '%s\n' "$repo"; exit 0; fi
  echo "gh: Not Found (HTTP 404)" >&2; exit 1
fi
echo "gh stub: unexpected invocation: $*" >&2; exit 2
GHSTUB
chmod +x "$WD_BIN/gh"
WD_CLI="$WD/crew-stub"; WD_LOG="$WD/crew-stub.log"; : >"$WD_LOG"
cat >"$WD_CLI" <<EOF
#!/usr/bin/env bash
# init, a chair's init, box rm and fleet rm are the real CLI's; the rest records.
args=" \$* "
case "\$args" in
  " init "*|*" box rm "*|" fleet rm "*|" planner init "*|" sentinel init "*|" mechanic init "*)
    printf '%s|%s|%s|real\n' "\$*" "\${CREW_CONFIG_DIR:-}" "\${CREW_FLOOR_JOB_ID:+job}" >>"$WD_LOG"
    exec bash "$FLOOR/../cli/crew" "\$@" ;;
esac
printf '%s|%s|%s\n' "\$*" "\${CREW_CONFIG_DIR:-}" "\${CREW_FLEET_WALK:-}" >>"$WD_LOG"
echo "stub: crew \$*"
n=0; while [ "\$(cat "$WD/hold" 2>/dev/null)" = hold ] && [ "\$n" -lt 480 ]; do echo "stub: held"; sleep 0.25; n=\$((n + 1)); done
case "\$*" in *--dry-run*) echo "WOULD create" ;; *" up "*) echo "hiring: staged and armed" ;; esac
exit "\$(cat "$WD/rc" 2>/dev/null || echo 0)"
EOF
chmod +x "$WD_CLI"
# The page tree, as a build would leave it: since the world became the floor
# (M10) its root is fleet-floor/ itself, so the tree also holds what must never
# be served (the collector, the tests, the sources, the dev tools).
mkdir -p "$WD_PAGE/phone" "$WD_PAGE/server" "$WD_PAGE/test" "$WD_PAGE/src" "$WD_PAGE/dev/world"
printf '<!doctype html><title>world</title>\n' >"$WD_PAGE/index.html"
printf '<!doctype html><title>phone</title>\n' >"$WD_PAGE/phone/index.html"
for f in server/floor.py test/run.sh build.sh src/app.js dev/world/demesh.cjs vendor/other.js README.md; do
  printf 'not served\n' >"$WD_PAGE/$f"
done
printf 'glTF-binary-bytes' >"$WD_PAGE/assets/builder.glb"
printf 'RIFFwebp' >"$WD_PAGE/assets/floor.webp"
printf 'secret-not-in-manifest' >"$WD_PAGE/assets/stray.glb"
printf '{"assets":{"builder.glb":{"sha256":"x","size":17},"floor.webp":{"sha256":"y","size":8}}}\n' >"$WD_PAGE/assets/manifest.json"
printf 'var THREE={};\n' >"$WD_PAGE/vendor/three/three.min.js"
printf 'not served\n' >"$WD/outside.txt"

WD_PORT=$((PORT + 10))
env -u CREW_CONFIG_DIR -u CREW_FLOOR_ROSTER PATH="$WD_BIN:$PATH" XDG_CONFIG_HOME="$WD/xdg" \
  CREW_DATA_DIR="$WD_DATA" CREW_FLEETS_DIR="$WD_IDX" CREW_ETC_DIR="$WD_ETC" \
  CREW_HOST_STATE_DIR="$WD_STATE" CREW_FLOOR_CREW_CLI="$WD_CLI" CREW_FLOOR_WORLD_DIR="$WD_PAGE" \
  FLOOR_FIXTURE="$WD_FIX" FLOOR_CALLS="$WD_CALLS" FLOOR_STATE="$WD/boxstate" \
  CREW_FLOOR_PASS="$PASSWD" CREW_FLOOR_USER="$USER" CREW_FLOOR_PORT="$WD_PORT" \
  CREW_FLOOR_BIND=127.0.0.1 CREW_FLOOR_INTERVAL=3600 CREW_FLOOR_PING_INTERVAL=0 \
  python3 "$FLOOR/server/floor.py" >"$TMP/server-world.log" 2>&1 &
SRV11=$!
wdapi() {  # wdapi METHOD PATH [BODY] -> "<body>\n<status>", with the world's headers
  if [ -n "${3:-}" ]; then
    curl -s -u "$USER:$PASSWD" -X "$1" -H 'Content-Type: application/json' -H 'X-Crew-Floor: 1' \
      -d "$3" -w '\n%{http_code}' "http://127.0.0.1:$WD_PORT$2"
  else
    curl -s -u "$USER:$PASSWD" -X "$1" -H 'Content-Type: application/json' -H 'X-Crew-Floor: 1' \
      -w '\n%{http_code}' "http://127.0.0.1:$WD_PORT$2"
  fi
}
wdbody() { wdapi "$@" | sed '$d'; }
wdstatus() { wdapi "$@" | tail -1; }
wdhead() {  # wdhead PATH -> the response headers, lower-cased names
  curl -s -o /dev/null -D - -u "$USER:$PASSWD" "http://127.0.0.1:$WD_PORT$1" | tr -d '\r' | sed 's/^\([^:]*\):/\L\1:/'
}
for _ in $(seq 1 60); do
  curl -fsS -u "$USER:$PASSWD" "http://127.0.0.1:$WD_PORT/healthz" >/dev/null 2>&1 && break
  sleep 0.5
done
for f in legacy planner; do
  for _ in $(seq 1 60); do
    [ "$(wdbody GET "/f/$f/api/fleet" | jqf "len(d['units'])")" -ge 1 ] 2>/dev/null && break
    sleep 0.5
  done
done
for _ in $(seq 1 60); do
  [ "$(wdbody GET /api/fleet | jqf "len(d['units'])")" = 3 ] && break
  sleep 0.5
done

# --- auth, before anything ----------------------------------------------------------
t "world: the state is behind auth" 401 "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$WD_PORT/api/world/state")"
t "world: the page is behind auth" 401 "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$WD_PORT/")"
t "world: an asset is behind auth" 401 "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$WD_PORT/assets/builder.glb")"
t "world: the phone app is behind auth" 401 "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$WD_PORT/phone/")"
t "world: an old address is behind auth" 401 "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$WD_PORT/f/alpha/")"
t "world: a PUT is behind auth" 401 "$(curl -s -o /dev/null -w '%{http_code}' -X PUT -d '{}' "http://127.0.0.1:$WD_PORT/api/world")"

# --- the layout store -------------------------------------------------------------------
WD_W="$(wdbody GET /api/world)"
t "layout: made on first read, version 1" 1 "$(jqf "d['world']['version']" <<<"$WD_W")"
t "layout: a 31-bit seed" yes "$(jqf "'yes' if isinstance(d['world']['seed'], int) and 0 < d['world']['seed'] < 2**31 else 'no'" <<<"$WD_W")"
t "layout: the bootstrap biome is dust by default" dust "$(jqf "d['world']['biome']" <<<"$WD_W")"
t "layout: no buildings yet" 0 "$(jqf "len(d['world']['buildings'])" <<<"$WD_W")"
t "train: a fleet with no building is refused" 1 \
  "$(wdbody POST /api/world/train '{"fleet":"alpha","role":"builder","agent":"claude"}' | jqf "d['error']" | grep -c "place alpha's building first")"
t "layout: written under the data dir" yes "$([ -f "$WD_DATA/world/world.json" ] && echo yes)"
t "layout: mode 0640" 640 "$(stat -c '%a' "$WD_DATA/world/world.json")"
t "layout: its etag is the file's sha256" "$(sha256sum "$WD_DATA/world/world.json" | cut -d' ' -f1)" "$(jqf "d['etag']" <<<"$WD_W")"
WD_ETAG="$(jqf "d['etag']" <<<"$WD_W")"; WD_SEED="$(jqf "d['world']['seed']" <<<"$WD_W")"
wd_doc() {  # wd_doc BUILDINGS-JSON [BIOME] [EXTRA] -> a PUT body on the current etag
  printf '{"etag":"%s","world":{"version":1,"seed":%s,"biome":"%s","buildings":%s,"seats":{}%s}}' \
    "$WD_ETAG" "$WD_SEED" "${2:-dust}" "$1" "${3:-}"
}
WD_HOSTS='{"type":"planner","x":0,"z":32,"rot":0},{"type":"sentinel","x":-33,"z":32,"rot":0},{"type":"mechanic","x":34,"z":32,"rot":0}'
t "layout: a PUT without the floor's header is refused" 403 \
  "$(curl -s -o /dev/null -w '%{http_code}' -u "$USER:$PASSWD" -X PUT -H 'Content-Type: application/json' -d "$(wd_doc '[]')" "http://127.0.0.1:$WD_PORT/api/world")"
t "layout: a PUT as a form is refused" 403 \
  "$(curl -s -o /dev/null -w '%{http_code}' -u "$USER:$PASSWD" -X PUT -H 'Content-Type: text/plain' -H 'X-Crew-Floor: 1' -d "$(wd_doc '[]')" "http://127.0.0.1:$WD_PORT/api/world")"
t "layout: a cross-site PUT is refused" 403 \
  "$(curl -s -o /dev/null -w '%{http_code}' -u "$USER:$PASSWD" -X PUT -H 'Content-Type: application/json' -H 'X-Crew-Floor: 1' -H 'Sec-Fetch-Site: cross-site' -d "$(wd_doc '[]')" "http://127.0.0.1:$WD_PORT/api/world")"
t "layout: a stale etag is 409" 409 "$(wdstatus PUT /api/world "$(wd_doc '[]' | sed 's/"etag":"[0-9a-f]*"/"etag":"deadbeef"/')")"
t "layout: a crew before the mechanic is refused (V7)" "400 the build order is planner, sentinel, mechanic, then crews" \
  "$(R="$(wdapi PUT /api/world "$(wd_doc '[{"type":"planner","x":0,"z":32},{"type":"crew","fleet":"alpha","x":0,"z":-30}]')")"; echo "$(tail -1 <<<"$R") $(sed '$d' <<<"$R" | jqf "d['error']")")"
t "layout: an overlap is refused (V6)" 1 \
  "$(wdbody PUT /api/world "$(wd_doc '[{"type":"planner","x":0,"z":32},{"type":"sentinel","x":5,"z":32}]')" | jqf "d['error']" | grep -c 'overlap')"
t "layout: a footprint off the terrain is refused (V3)" 1 \
  "$(wdbody PUT /api/world "$(wd_doc '[{"type":"planner","x":145,"z":0}]')" | jqf "d['error']" | grep -c 'out of the terrain')"
t "layout: an unknown fleet is refused (V4)" 1 \
  "$(wdbody PUT /api/world "$(wd_doc "[$WD_HOSTS,{\"type\":\"crew\",\"fleet\":\"nope\",\"x\":0,\"z\":-30}]")" | jqf "d['error']" | grep -c 'no fleet called nope')"
t "layout: two buildings for one key are refused (V5)" 1 \
  "$(wdbody PUT /api/world "$(wd_doc '[{"type":"planner","x":0,"z":32},{"type":"planner","x":60,"z":32}]')" | jqf "d['error']" | grep -c 'two buildings for planner')"
t "layout: an unknown type is refused (V2)" 400 "$(wdstatus PUT /api/world "$(wd_doc '[{"type":"castle","x":0,"z":0}]')")"
t "layout: the biome is the host's" 1 "$(wdbody PUT /api/world "$(wd_doc '[]' ice)" | jqf "d['error']" | grep -c 'WORLD_BIOME')"
t "layout: a newer version is refused" 1 \
  "$(wdbody PUT /api/world "$(wd_doc '[]' | sed 's/"version":1/"version":2/')" | jqf "d['error']" | grep -c 'newer')"
t "layout: staffing is never stored" 1 "$(wdbody PUT /api/world "$(wd_doc '[]' dust ',"staff":{"planner":1}')" | jqf "d['error']" | grep -c "crew's, read live")"
t "layout: nothing refused was written" "$WD_ETAG" "$(sha256sum "$WD_DATA/world/world.json" | cut -d' ' -f1)"
WD_R="$(wdapi PUT /api/world "$(wd_doc "[$WD_HOSTS,{\"type\":\"crew\",\"fleet\":\"alpha\",\"x\":-26,\"z\":-8,\"rot\":90},{\"type\":\"crew\",\"fleet\":\"legacy\",\"x\":26,\"z\":-8}]")")"
t "layout: a valid world is written" 200 "$(tail -1 <<<"$WD_R")"
WD_ETAG="$(sed '$d' <<<"$WD_R" | jqf "d['etag']")"
t "layout: the new etag is the file's" "$(sha256sum "$WD_DATA/world/world.json" | cut -d' ' -f1)" "$WD_ETAG"
t "layout: a crew building takes the first free colour" "#ff2457 #00a8c6" \
  "$(wdbody GET /api/world | jqf "' '.join(b['color'] for b in d['world']['buildings'] if b['type']=='crew')")"
t "layout: host buildings wear their chair's colour" "#ffb050" \
  "$(wdbody GET /api/world | jqf "[b['color'] for b in d['world']['buildings'] if b['type']=='planner'][0]")"
t "layout: the journal names the actor and the change" 1 \
  "$(grep -c "actor=$USER placed crew:alpha at (-26, -8) rot 90" "$WD_DATA/world/.world-journal.log")"
t "layout: other methods answer 405 after auth" 405 "$(wdstatus PATCH /api/world '{}')"

# --- the state ----------------------------------------------------------------------------
WD_S="$(wdbody GET '/api/world/state?fresh=1')"
t "state: every fleet, home first" "alpha legacy planner" "$(jqf "' '.join(f['id'] for f in d['fleets'])" <<<"$WD_S")"
t "state: the host is named" "$(hostname)" "$(jqf "d['host']['name']" <<<"$WD_S")"
t "state: the planner is a chair" "planner" "$(jqf "[f['chair'] for f in d['fleets'] if f['id']=='planner'][0]" <<<"$WD_S")"
t "state: a fleet's one repository" "heavy-duty/alpha|" "$(jqf "[(' '.join(f['repos'])+'|'+f['repo_error']) for f in d['fleets'] if f['id']=='alpha'][0]" <<<"$WD_S")"
t "state: two repositories are reported, not hidden" "needs one repository (it names 2): split it — crew fleet migrate-repo" \
  "$(jqf "[f['repo_error'] for f in d['fleets'] if f['id']=='legacy'][0]" <<<"$WD_S")"
t "state: each unit carries its role" "alpha-tri:triage alpha-build:builder alpha-rev:reviewer" \
  "$(jqf "' '.join(u['box']+':'+str(u['role']) for f in d['fleets'] if f['id']=='alpha' for u in f['units'])" <<<"$WD_S")"
t "state: a two-role line is multi-role, with no droid role" "None:multi-role:builder,reviewer" \
  "$(jqf "[str(u['role'])+':'+u['role_error']+':'+','.join(u['roles']) for f in d['fleets'] for u in f['units'] if u['box']=='legacy-two'][0]" <<<"$WD_S")"
t "state: a chair's role in a project fleet is unknown-role" "unknown-role" \
  "$(jqf "[u['role_error'] for f in d['fleets'] for u in f['units'] if u['box']=='legacy-odd'][0]" <<<"$WD_S")"
t "state: the chair's member is its chair" "planner:" \
  "$(jqf "[str(u['role'])+':'+u['role_error'] for f in d['fleets'] for u in f['units'] if u['box']=='planner'][0]" <<<"$WD_S")"
t "state: each unit names its fleet" "alpha alpha alpha" \
  "$(jqf "' '.join(u['fleet'] for f in d['fleets'] if f['id']=='alpha' for u in f['units'])" <<<"$WD_S")"
t "state: the triage takes the desk, the rest the lowest cubicles" "desk 1 2" \
  "$(jqf "' '.join(str(u['seat']) for f in d['fleets'] if f['id']=='alpha' for u in f['units'])" <<<"$WD_S")"
t "state: seats are persisted" '{"alpha-build": 1, "alpha-rev": 2, "alpha-tri": "desk"}' \
  "$(wdbody GET /api/world | jqf "json.dumps(d['world']['seats']['alpha'], sort_keys=True)")"
t "state: a seat at first sight is journalled" 1 "$(grep -c 'actor=floor seats at first sight' "$WD_DATA/world/.world-journal.log")"
t "state: behaviour and health are served" yes \
  "$(jqf "'yes' if all(u.get('behaviour') in ('working','idle','asleep','held','silent','training','') and (u['hp'] is None or 5<=u['hp']<=100) for f in d['fleets'] for u in f['units']) else 'no'" <<<"$WD_S")"
t "state: the chairs, staffed or not" "planner:True sentinel:False mechanic:False" \
  "$(jqf "' '.join(c+':'+str(d['chairs'][c]['present']) for c in ('planner','sentinel','mechanic'))" <<<"$WD_S")"
t "state: biome and seed are the layout's" "dust $WD_SEED" "$(jqf "d['biome']+' '+str(d['seed'])" <<<"$WD_S")"
t "state: the sections ride along" "capacity needs policy pressure sched spend train" \
  "$(jqf "' '.join(sorted(k for k in ('capacity','pressure','spend','policy','sched','needs','train') if k in d))" <<<"$WD_S")"
# The page's fixture (written by the frontend from its demo) is the contract:
# every key it reads is in a live answer, with the same type.
if [ -f "$HERE/fixtures/world-state.json" ]; then
  printf '%s' "$WD_S" >"$WD/state.json"
  WD_GAP="$(python3 - "$HERE/fixtures/world-state.json" "$WD/state.json" <<'PY'
import json, sys
fx = json.load(open(sys.argv[1]))["/api/world/state"]
live = json.load(open(sys.argv[2]))
gaps = []
def tname(v):
    return "number" if isinstance(v, (int, float)) and not isinstance(v, bool) else type(v).__name__
# Maps keyed by an id (a fleet, a box, a role, an agent): their keys are data,
# not schema, so a live host with other fleets has other keys. Each entry is
# held to the fixture's first entry's shape instead. Paths are dotted, a list
# item is [].
ID_MAPS = {"state.seats", "state.seats.*", "state.spend.by_role", "state.spend.by_agent",
           "state.spend.daily[].by_fleet", "state.spend.daily[].by_role", "state.spend.daily[].by_agent",
           "state.chairs", "state.sections", "state.pressure.by_fleet", "state.capacity.allotted.by_fleet"}
def norm(path):
    import re
    return re.sub(r"\[\d+\]", "[]", path)
def is_map(path):
    p = norm(path)
    return p in ID_MAPS or any(p.startswith(m[:-1]) and "." not in p[len(m) - 1:] for m in ID_MAPS if m.endswith("*"))
def seat(path):
    return norm(path).startswith("state.seats.") or norm(path).endswith(".seat")
def cmp(f, l, path):
    if seat(path) and (f is None or l is None or (tname(f) in ("str", "number") and tname(l) in ("str", "number"))):
        # a seat is "desk" | 1..9 (or null: a chair, an overflow member)
        if isinstance(l, str) and l != "desk" or tname(l) == "number" and not 1 <= l <= 9:
            gaps.append("%s: %r is not a seat" % (path, l))
        return
    if isinstance(f, dict) and is_map(path):
        if not isinstance(l, dict):
            gaps.append("%s: %s, not an object" % (path, tname(l))); return
        fv = [v for v in f.values() if v is not None]
        if fv:
            for k, v in list(l.items())[:5]:
                if v is not None:
                    cmp(fv[0], v, "%s.%s" % (path, k))
        return
    if isinstance(f, dict):
        if not isinstance(l, dict):
            gaps.append("%s: %s, not an object" % (path, tname(l))); return
        for k, v in f.items():
            if k not in l:
                gaps.append("%s.%s missing" % (path, k))
            elif v is not None and l[k] is not None:
                cmp(v, l[k], "%s.%s" % (path, k))
    elif isinstance(f, list):
        if not isinstance(l, list):
            gaps.append("%s: %s, not a list" % (path, tname(l))); return
        if f and l and isinstance(f[0], dict):
            for i, item in enumerate(l[:3]):
                cmp(f[0], item, "%s[%d]" % (path, i))
        elif f and l:
            for i, item in enumerate(l[:3]):
                if f[0] is not None and item is not None:
                    cmp(f[0], item, "%s[%d]" % (path, i))
    elif tname(f) != tname(l):
        gaps.append("%s: %s, not %s" % (path, tname(l), tname(f)))
# The fixture's units are in the shape of the live /api/fleet unit, which
# carries far more; its job.current is a running job, and the live host idles.
fxs = dict(fx); fxs.pop("job", None)
# A section this host's CLI cannot read (no Incus here, so `crew host --json`
# and its kin fail) answers its endpoint's own failure form, {"error": "…"},
# exactly as /api/host or /api/pressure do. That is the collector's contract
# too; the section's own keys are the CLI's, held by the CLI's suites.
for k in ("capacity", "pressure", "spend", "policy", "sched", "needs"):
    v = live.get(k)
    if isinstance(v, dict) and set(v) == {"error"} and isinstance(v["error"], str):
        fxs.pop(k, None)
cmp(fxs, live, "state")
print("; ".join(gaps) or "none")
PY
)"
  t "state: every key of the page's fixture, with its type" none "$WD_GAP"
  t "state: the fixture carries every section and the seats (none blanked)" "capacity needs policy pressure sched seats spend" \
    "$(python3 -c "import json,sys;d=json.load(open(sys.argv[1]))['/api/world/state'];print(' '.join(sorted(k for k in ('capacity','pressure','spend','policy','sched','needs','seats') if d.get(k))))" "$HERE/fixtures/world-state.json")"
else
  skip "state: every key of the page's fixture, with its type" "fleet-floor/test/fixtures/world-state.json is not there"
fi

# --- the training queue -------------------------------------------------------------------
t "train: a second triage is refused" 1 \
  "$(wdbody POST /api/world/train '{"fleet":"alpha","role":"triage","agent":"claude"}' | jqf "d['error']" | grep -c 'one triage')"
t "train: a role that is not a crew role is refused" 400 "$(wdstatus POST /api/world/train '{"fleet":"alpha","role":"planner","agent":"claude"}')"
t "train: an unknown agent is refused" 400 "$(wdstatus POST /api/world/train '{"fleet":"alpha","role":"builder","agent":"nope"}')"
t "train: a chair already staffed is refused" 1 \
  "$(wdbody POST /api/world/train '{"fleet":"planner","role":"planner","agent":"claude"}' | jqf "d['error']" | grep -c 'one per building')"
# Hold the slot: a host plan that does not end until released.
echo hold >"$WD/hold"
WD_HOLD="$(wdbody POST /api/jobs '{"verb":"up-all","plan":true}' | jqf "d['job']['id']")"
WD_R="$(wdapi POST /api/world/train '{"fleet":"alpha","role":"builder","agent":"claude","size":"m"}')"
t "train: enqueued" 202 "$(tail -1 <<<"$WD_R")"
WD_T1="$(sed '$d' <<<"$WD_R" | jqf "d['item']['id']")"
t "train: the box is named <fleet>-<role>" "alpha-builder 3" "$(sed '$d' <<<"$WD_R" | jqf "d['item']['box']+' '+str(d['item']['seat'])")"
WD_T2="$(wdbody POST /api/world/train '{"fleet":"alpha","role":"reviewer","agent":"claude","box":"alpha-rev-2"}' | jqf "d['item']['id']")"
t "train: a taken name is refused" 1 \
  "$(wdbody POST /api/world/train '{"fleet":"alpha","role":"reviewer","agent":"claude","box":"alpha-rev-2"}' | jqf "d['error']" | grep -c 'is taken')"
t "train: the seat is reserved in the layout" 4 "$(wdbody GET /api/world | jqf "d['world']['seats']['alpha']['alpha-rev-2']")"
for _ in $(seq 1 40); do
  [ "$(wdbody GET /api/world/train | jqf "d['queue'][0]['phase']")" = "roster saved" ] && break
  sleep 0.25
done
WD_Q="$(wdbody GET /api/world/train)"
t "train: the head saved its roster line and waits for the slot" "roster saved|queued" \
  "$(jqf "d['queue'][0]['phase']+'|'+d['queue'][1]['phase']" <<<"$WD_Q")"
t "train: ...waiting, not refused" 1 "$(jqf "d['queue'][0]['last']" <<<"$WD_Q" | grep -c 'waiting for the job slot')"
t "train: the roster carries the new line" "alpha-builder claude builder size=m" \
  "$(grep -E '^alpha-builder ' "$WD_IDX/alpha/fleet.roster" | tr -s ' ')"
t "train: a started item is not refunded" 409 "$(wdstatus DELETE "/api/world/train/$WD_T1")"
t "train: a queued item is refunded" 200 "$(wdstatus DELETE "/api/world/train/$WD_T2")"
t "train: ...its seat with it" none "$(wdbody GET /api/world | jqf "d['world']['seats']['alpha'].get('alpha-rev-2', 'none')")"
t "train: ...and nothing reached crew" 0 "$(grep -c 'alpha-rev-2' "$WD_IDX/alpha/fleet.roster" "$WD_LOG" | awk -F: '{s+=$2} END {print s}')"
rm -f "$WD/hold"
for _ in $(seq 1 80); do
  [ "$(wdbody GET /api/world/train | jqf "len(d['queue'])")" = 0 ] && break
  sleep 0.25
done
t "train: the head ran its plan and its run, and is trained" "alpha-builder" "$(wdbody GET /api/world/train | jqf "' '.join(x['box'] for x in d['done'])")"
t "train: ...through crew up <box>, planned then confirmed" "up alpha-builder --dry-run|up alpha-builder" \
  "$(grep -E '^up alpha-builder' "$WD_LOG" | cut -d'|' -f1 | paste -sd'|' -)"
# A failing plan stops the queue and asks in Needs you.
echo 1 >"$WD/rc"
WD_T3="$(wdbody POST /api/world/train '{"fleet":"alpha","role":"reviewer","agent":"claude"}' | jqf "d['item']['id']")"
for _ in $(seq 1 80); do
  [ "$(wdbody GET /api/world/train | jqf "d['stopped']['id'] if d['stopped'] else ''")" = "$WD_T3" ] && break
  sleep 0.25
done
WD_Q="$(wdbody GET /api/world/train)"
t "train: a failed plan stops the queue on its item" "$WD_T3 failed" "$(jqf "d['stopped']['id']+' '+d['queue'][0]['phase']" <<<"$WD_Q")"
t "train: ...and Needs you asks: retry or remove" "world training retry,remove" \
  "$(python3 -c "
import sys; sys.path.insert(0, '$FLOOR/server')
import os; os.environ['CREW_DATA_DIR'] = '$WD_DATA'
from floor import world
i = world.needs_items()[0]; print(i['source'], i['kind'], ','.join(i['actions']))" 2>/dev/null)"
t "train: retry is for the stopped item only" 409 "$(wdstatus POST "/api/world/train/t-00000000/retry" '{}')"
WD_BOX3="$(jqf "d['queue'][0]['box']" <<<"$WD_Q")"
t "train: Remove refunds the stopped item" 200 "$(wdstatus DELETE "/api/world/train/$WD_T3")"
t "train: ...its roster line taken back out" 0 "$(grep -c "^$WD_BOX3 " "$WD_IDX/alpha/fleet.roster")"
t "train: ...and the queue runs again" "" "$(wdbody GET /api/world/train | jqf "d['stopped'] or ''")"
rm -f "$WD/rc"

# --- host jobs ------------------------------------------------------------------------------
wdwait() { for _ in $(seq 1 80); do [ "$(wdbody GET "/api/jobs?id=$1" | jqf "d['state']")" != running ] && break; sleep 0.25; done; }
wdwait "$WD_HOLD"
t "up-all: a confirm with no plan is refused" 409 "$(wdstatus POST /api/jobs '{"verb":"up-all"}')"
WD_P="$(wdbody POST /api/jobs '{"verb":"up-all","plan":true}' | jqf "d['job']['id']")"; wdwait "$WD_P"
t "up-all: one plan over every fleet, the chairs first" "--fleet planner up --dry-run|--fleet alpha up --dry-run|--fleet legacy up --dry-run" \
  "$(grep -E -- '--dry-run' "$WD_LOG" | grep -- '--fleet' | tail -3 | cut -d'|' -f1 | paste -sd'|' -)"
t "up-all: a host job names its fleet, never inherits one" "|1" "$(grep -E -- '^--fleet alpha up --dry-run' "$WD_LOG" | tail -1 | cut -d'|' -f2-3)"
WD_C="$(wdbody POST /api/jobs "{\"verb\":\"up-all\",\"confirm\":\"$WD_P\"}" | jqf "d['job']['id']")"; wdwait "$WD_C"
t "up-all: the confirm runs each fleet's up" "--fleet planner up|--fleet alpha up|--fleet legacy up" \
  "$(grep -E -- '^--fleet [a-z]+ up\|' "$WD_LOG" | tail -3 | cut -d'|' -f1 | paste -sd'|' -)"
t "up-all: a plan is confirmed once only if the host is unchanged" 409 \
  "$(printf 'x claude builder\n' >>"$WD_IDX/legacy/fleet.roster"; wdstatus POST /api/jobs "{\"verb\":\"up-all\",\"confirm\":\"$WD_P\"}")"
sed -i '/^x claude builder$/d' "$WD_IDX/legacy/fleet.roster"
WD_P="$(wdbody POST /api/jobs '{"verb":"down-all","plan":true}' | jqf "d['job']['id']")"; wdwait "$WD_P"
t "down-all: its plan lists every fleet, the chair included" 1 \
  "$(wdbody GET "/api/jobs?id=$WD_P" | jqf "'\n'.join(d['output'])" | grep -c '^  planner (chair): planner$')"
WD_C="$(wdbody POST /api/jobs "{\"verb\":\"down-all\",\"confirm\":\"$WD_P\"}" | jqf "d['job']['id']")"; wdwait "$WD_C"
t "down-all: the confirm runs each fleet's down" "--fleet planner down|--fleet alpha down|--fleet legacy down" \
  "$(grep -E -- '^--fleet [a-z]+ down\|' "$WD_LOG" | tail -3 | cut -d'|' -f1 | paste -sd'|' -)"
t "host jobs: a fleet's child refuses them" 400 "$(wdstatus POST /f/legacy/api/jobs '{"verb":"up-all","plan":true}')"
t "chair-init: one per building" 1 \
  "$(wdbody POST /api/jobs '{"verb":"chair-init","chair":"planner","agent":"claude"}' | jqf "d['error']" | grep -c 'one per building')"
WD_J="$(wdbody POST /api/jobs '{"verb":"chair-init","chair":"sentinel","agent":"claude","size":"s"}' | jqf "d['job']['id']")"; wdwait "$WD_J"
t "chair-init: makes the chair's fleet and member through the CLI" "sentinel claude sentinel size=s" \
  "$(grep -vE '^[[:space:]]*(#|$)' "$WD_IDX/sentinel/fleet.roster" 2>/dev/null | tr -s ' ')"
t "train: a chair's building trains its chair" 400 "$(wdstatus POST /api/world/train '{"fleet":"mechanic","role":"builder","agent":"claude"}')"
t "train: a chair: enqueued" 202 "$(wdstatus POST /api/world/train '{"fleet":"mechanic","role":"mechanic","agent":"claude"}')"
for _ in $(seq 1 120); do
  [ "$(wdbody GET /api/world/train | jqf "len(d['queue'])")" = 0 ] && break
  sleep 0.25
done
t "train: a chair is its init, then crew up for its member" "mechanic init --agent claude --size s --name mechanic|up mechanic --dry-run|up mechanic" \
  "$(grep -E '^(mechanic init|up mechanic)' "$WD_LOG" | cut -d'|' -f1 | paste -sd'|' -)"
t "train: ...run on the chair's own fleet" "$WD_IDX/mechanic" "$(grep -E '^up mechanic\|' "$WD_LOG" | cut -d'|' -f2)"

# --- world commands -----------------------------------------------------------------------
WD_R="$(wdbody POST /api/world/command '{"action":"wake-silent"}')"
t "command: every fleet in turn, the chairs included" "planner sentinel mechanic alpha legacy" "$(jqf "' '.join(r['fleet'] for r in d['results'])" <<<"$WD_R")"
t "command: chairs can be left out" "alpha legacy" \
  "$(wdbody POST /api/world/command '{"action":"wake-silent","include_chairs":false}' | jqf "' '.join(r['fleet'] for r in d['results'])")"
t "command: an unknown action is refused" 400 "$(wdstatus POST /api/world/command '{"action":"reset-all"}')"

# --- rooms --------------------------------------------------------------------------------
t "rooms: a reserved id is refused" 400 "$(wdstatus POST /api/world/rooms '{"repo":"heavy-duty/planner","at":{"x":0,"z":-60}}')"
t "rooms: a repository another fleet works is refused" 409 "$(wdstatus POST /api/world/rooms '{"repo":"heavy-duty/alpha","id":"alpha2","at":{"x":0,"z":-60}}')"
t "rooms: a lot that overlaps is refused before anything is made" "400 no" \
  "$(wdstatus POST /api/world/rooms '{"repo":"heavy-duty/gamma","at":{"x":-26,"z":-8}}') $([ -d "$WD_IDX/gamma" ] && echo yes || echo no)"
WD_R="$(wdapi POST /api/world/rooms '{"repo":"heavy-duty/gamma","at":{"x":-26,"z":-60}}')"
t "rooms: a fleet for one repository, founded" 200 "$(tail -1 <<<"$WD_R")"
t "rooms: its id is the repository's name" gamma "$(sed '$d' <<<"$WD_R" | jqf "d['id']")"
t "rooms: its FLEET_REPO names that repository alone" 'FLEET_REPO="heavy-duty/gamma"' "$(grep '^FLEET_REPO=' "$WD_IDX/gamma/fleet.conf")"
t "rooms: its building is placed, under construction" "0.0" "$(wdbody GET /api/world | jqf "[str(b.get('build')) for b in d['world']['buildings'] if b.get('fleet')=='gamma'][0]")"
t "one repository: a second is refused on a project fleet" 1 \
  "$(wdbody POST /f/gamma/api/command '{"action":"registry-set","kind":"work","entries":["heavy-duty/gamma","heavy-duty/delta"]}' | jqf "d['error']" | grep -c 'one fleet, one repository (#1014)')"
t "one role: a new two-role line is refused on a project fleet" 1 \
  "$(E="$(wdbody GET /f/gamma/api/roster | jqf "d['etag']")"; wdbody POST /f/gamma/api/command "{\"action\":\"roster-set\",\"etag\":\"$E\",\"members\":[{\"box\":\"gamma-x\",\"agent\":\"claude\",\"roles\":[\"builder\",\"reviewer\"]}]}" | jqf "d['error']" | grep -c 'one role per member')"
t "one role: a legacy two-role line saved unchanged is carried" 200 \
  "$(E="$(wdbody GET /f/legacy/api/roster | jqf "d['etag']")"; wdstatus POST /f/legacy/api/command "{\"action\":\"roster-set\",\"etag\":\"$E\",\"members\":[{\"box\":\"legacy-two\",\"agent\":\"claude\",\"room\":\"builder,reviewer\"},{\"box\":\"legacy-odd\",\"agent\":\"claude\",\"room\":\"planner\"}]}")"

# --- discharge and demolish -----------------------------------------------------------------
t "discharge: the box's name typed, or nothing" 400 "$(wdstatus POST /api/world/discharge '{"fleet":"alpha","box":"alpha-build","confirm":"alpha"}')"
t "discharge: a box off the fleet's roster is refused" 400 "$(wdstatus POST /api/world/discharge '{"fleet":"alpha","box":"planner","confirm":"planner"}')"
WD_M="$(wc -l <"$WD_CALLS")"
WD_R="$(wdapi POST /api/world/discharge '{"fleet":"alpha","box":"alpha-build","confirm":"alpha-build"}')"
t "discharge: done" 200 "$(tail -1 <<<"$WD_R")"
t "discharge: the box was stopped, then deleted through box" "down alpha-build|rm --force alpha-build" \
  "$(tail -n "+$((WD_M + 1))" "$WD_CALLS" | grep -E '^(down|rm) ' | paste -sd'|' -)"
t "discharge: its roster line is gone" 0 "$(grep -c '^alpha-build ' "$WD_IDX/alpha/fleet.roster")"
t "discharge: ...journalled" 1 "$(grep -c 'roster box-rm .*removed=alpha-build' "$WD_IDX/alpha/.roster-journal.log")"
t "discharge: its seat is freed" none "$(wdbody GET /api/world | jqf "d['world']['seats']['alpha'].get('alpha-build', 'none')")"
t "discharge: run as a host job with its id, the CLI's own lock" "job|real" \
  "$(grep -E '^--fleet alpha box rm alpha-build' "$WD_LOG" | cut -d'|' -f3-4)"
t "demolish: the fleet's id typed, or nothing" 400 "$(wdstatus POST /api/world/demolish '{"fleet":"gamma","confirm":"x"}')"
t "demolish: the planner while the sentinel stands is refused" 1 \
  "$(wdbody POST /api/world/demolish '{"fleet":"planner","confirm":"planner"}' | jqf "d['error']" | grep -c 'reverse build order')"
WD_R="$(wdapi POST /api/world/demolish '{"fleet":"gamma","confirm":"gamma"}')"
t "demolish: an empty fleet comes down" 200 "$(tail -1 <<<"$WD_R")"
t "demolish: its directory is deleted" no "$([ -e "$WD_IDX/gamma" ] && echo yes || echo no)"
t "demolish: its building is removed" 0 "$(wdbody GET /api/world | jqf "len([b for b in d['world']['buildings'] if b.get('fleet')=='gamma'])")"
t "demolish: its floor no longer answers" 404 "$(wdstatus GET /f/gamma/api/fleet)"
t "demolish: the state no longer lists it" "alpha legacy mechanic planner sentinel" \
  "$(wdbody GET '/api/world/state?fresh=1' | jqf "' '.join(f['id'] for f in d['fleets'])")"

# --- Needs you: reject --------------------------------------------------------------------
t "reject: needs the floor's header" 403 \
  "$(curl -s -o /dev/null -w '%{http_code}' -u "$USER:$PASSWD" -X POST -H 'Content-Type: application/json' -d '{"source":"planner","ref":1}' "http://127.0.0.1:$WD_PORT/api/queue/reject")"
t "reject: an unknown source is refused" 400 "$(wdstatus POST /api/queue/reject '{"source":"nobody","ref":1}')"
t "reject: a proposal is a number" 400 "$(wdstatus POST /api/queue/reject '{"source":"planner","ref":"x"}')"
t "reject: a remedy goes through the engine's App, and with none nothing moves" 400 "$(wdstatus POST /api/queue/reject '{"source":"mechanic","ref":7}')"
t "reject: ...journalled with the actor" 1 "$(grep -c "actor=$USER action=mechanic-reject ok=no 7" "$WD_STATE/engine/journal.log")"

# --- activity -----------------------------------------------------------------------------
WD_A="$(wdbody GET /api/world/activity)"
t "activity: newest first, with a cursor" yes \
  "$(jqf "'yes' if d['items'] and d['cursor'] == d['items'][0]['at'] and [i['at'] for i in d['items']] == sorted([i['at'] for i in d['items']], reverse=True) else 'no'" <<<"$WD_A")"
t "activity: the world's own journal is in it" 1 "$(jqf "len([i for i in d['items'] if i['source']=='world' and 'demolished crew:gamma' in i['text']][:1])" <<<"$WD_A")"
t "activity: since the cursor, nothing new" 0 "$(wdbody GET "/api/world/activity?since=$(jqf "d['cursor']" <<<"$WD_A")" | jqf "len(d['items'])")"

# --- the page and its assets: the world is the floor (doc 09 §7.4) -------------------------
wdloc() {  # wdloc PATH -> "<status> <location>"
  curl -s -o /dev/null -u "$USER:$PASSWD" -w '%{http_code} %header{location}' "http://127.0.0.1:$WD_PORT$1"
}
WD_H="$(wdhead /)"
t "page: / is the world page" "200 <title>world</title>" "$(wdstatus GET /) $(wdbody GET / | grep -o '<title>world</title>')"
t "page: /index.html is the same page" 200 "$(wdstatus GET /index.html)"
t "page: html, never cached" "text/html; charset=utf-8|no-store" \
  "$(grep -E '^(content-type|cache-control):' <<<"$WD_H" | cut -d' ' -f2- | paste -sd'|' -)"
t "page: its CSP (no 'wasm-unsafe-eval': the models ship decoded)" "default-src 'self'; script-src 'self' 'unsafe-inline'; style-src 'self' 'unsafe-inline'; img-src 'self' blob: data:; connect-src 'self'; worker-src blob:" \
  "$(grep '^content-security-policy:' <<<"$WD_H" | cut -d' ' -f2-)"
t "page: nosniff, no frame, no referrer" "nosniff|DENY|no-referrer" \
  "$(grep -E '^(x-content-type-options|x-frame-options|referrer-policy):' <<<"$WD_H" | cut -d' ' -f2- | paste -sd'|' -)"
WD_H="$(wdhead /phone/)"
t "phone: /phone/ is the phone app" "200 <title>phone</title>" "$(wdstatus GET /phone/) $(wdbody GET /phone/ | grep -o '<title>phone</title>')"
t "phone: html, never cached, under the CSP" "text/html; charset=utf-8|no-store|yes" \
  "$(grep -E '^(content-type|cache-control):' <<<"$WD_H" | cut -d' ' -f2- | paste -sd'|' -)|$(grep -q "^content-security-policy: default-src 'self'" <<<"$WD_H" && echo yes)"
t "phone: /phone redirects to /phone/" "301 /phone/" "$(wdloc /phone)"
t "redirect: /world (the preview) is /" "301 /" "$(wdloc /world)"
t "redirect: /world/ is /" "301 /" "$(wdloc /world/)"
t "redirect: /world/assets/x is /assets/x, query kept" "301 /assets/builder.glb?v=1" "$(wdloc '/world/assets/builder.glb?v=1')"
t "redirect: a fleet's /world/ is the host's" "302 /" "$(wdloc /f/alpha/world/)"
t "redirect: a fleet's page is the world with its building open" "302 /?fleet=alpha" "$(wdloc /f/alpha/)"
t "redirect: ...its index.html too" "302 /?fleet=alpha" "$(wdloc /f/alpha/index.html)"
t "redirect: ...the home fleet's too" "302 /?fleet=alpha" "$(wdloc /f/alpha/)"
t "redirect: ...a chair's too" "302 /?fleet=planner" "$(wdloc /f/planner/)"
t "redirect: ...and one that is gone (the world says so)" "302 /?fleet=nope" "$(wdloc /f/nope/)"
t "redirect: /f/<id> still adds its slash first" "301 /f/legacy/" "$(wdloc /f/legacy)"
t "redirect: a fleet's API is not redirected" 200 "$(wdstatus GET /f/legacy/api/fleet)"
WD_H="$(wdhead /assets/builder.glb)"
t "assets: a model is glTF binary, immutable" "model/gltf-binary|private, max-age=31536000, immutable" \
  "$(grep -E '^(content-type|cache-control):' <<<"$WD_H" | cut -d' ' -f2- | paste -sd'|' -)"
t "assets: a texture is webp" "image/webp" "$(wdhead /assets/floor.webp | grep '^content-type:' | cut -d' ' -f2-)"
t "assets: the manifest is json, never cached" "application/json|no-store" \
  "$(wdhead /assets/manifest.json | grep -E '^(content-type|cache-control):' | cut -d' ' -f2- | paste -sd'|' -)"
t "assets: three.js is javascript" "text/javascript; charset=utf-8" "$(wdhead /vendor/three/three.min.js | grep '^content-type:' | cut -d' ' -f2-)"
t "assets: a file the manifest does not list is 404" 404 "$(wdstatus GET /assets/stray.glb)"
t "root: nothing else under the page's tree is served" "404 404 404 404 404 404 404" \
  "$(for p in /server/floor.py /test/run.sh /build.sh /src/app.js /dev/world/demesh.cjs /vendor/other.js /README.md; do
       curl -s -o /dev/null -u "$USER:$PASSWD" -w '%{http_code} ' "http://127.0.0.1:$WD_PORT$p"; done | sed 's/ $//')"
t "assets: no traversal" "404 404 404 404" \
  "$(for p in /../outside.txt /assets/..%2f..%2foutside.txt /vendor/../../outside.txt /vendor/three/../../../outside.txt; do
       curl -s -o /dev/null --path-as-is -u "$USER:$PASSWD" -w '%{http_code} ' "http://127.0.0.1:$WD_PORT$p"; done | sed 's/ $//')"
t "assets: no listing" "404 404" "$(wdstatus GET /assets/) $(wdstatus GET /vendor/three/)"
t "assets: no dotfile" 404 "$(printf x >"$WD_PAGE/assets/.secret.json"; wdstatus GET /assets/.secret.json)"
t "assets: a HEAD is answered with no body" "200 0" \
  "$(curl -s -I -o /dev/null -u "$USER:$PASSWD" -w '%{http_code} %{size_download}' "http://127.0.0.1:$WD_PORT/assets/builder.glb")"
t "page: a HEAD on / is answered" 200 "$(curl -s -I -o /dev/null -u "$USER:$PASSWD" -w '%{http_code}' "http://127.0.0.1:$WD_PORT/")"
rm -f "$WD_PAGE/phone/index.html"
t "phone: an unbuilt phone app says so" "503 1" "$(wdstatus GET /phone/) $(wdbody GET /phone/ | grep -c 'phone page is not built')"

kill "$SRV11" 2>/dev/null
wait "$SRV11" 2>/dev/null
unset SRV11
