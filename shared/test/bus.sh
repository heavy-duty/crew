#!/usr/bin/env bash
# shared/test/bus.sh — the outbox bus (#984): crew post, the box's watcher, and
# the host's collector, end to end with no box.
#
# The watcher here is the REAL shared/bin/crew-outbox-watch.sh, run locally
# over a scratch duty dir, and the collector is the REAL floor/bus.py, given a
# command that runs that script instead of `box exec` — everything between
# the exec and the store is the shipped code. The store is a scratch
# fleet.sqlite.
#
# Subjects: the post is atomic and carries no sender; the maildirs are made
# at install; a message written while no watcher ran is collected at start;
# a forged sender is ignored; an unknown type and an unauthorised role are
# rejected, acked, and replied to; a crash between append and ack stores the
# message exactly once; the event log refuses UPDATE and DELETE.
#
# The shellcheck source directive is the path from the repository root.
# shellcheck source=shared/test/lib.sh
source "$(dirname "$0")/lib.sh"

POST="$SHARED/bin/crew-post.sh"
WATCH="$SHARED/bin/crew-outbox-watch.sh"
SERVER="$ROOT/fleet-floor/server"
TMP="$(mktemp -d)"
trap 'chmod -R u+w "$TMP" 2>/dev/null; rm -rf "$TMP"' EXIT
# Ambient operator configuration stays out of fixture resolution.
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG
export XDG_CONFIG_HOME="$TMP/xdg-empty"

# A fleet definition, so `import floor` resolves one: b1 is a builder, r1 a
# reviewer. The collector reads a member's roles from this roster line.
CONF="$TMP/conf"
mkdir -p "$CONF"
printf 'b1 claude builder\nr1 claude reviewer\n' >"$CONF/fleet.roster"
: >"$CONF/fleet.conf"
: >"$CONF/repos.txt"
export CREW_CONFIG_DIR="$CONF"
export CREW_FLOOR_STORE="$TMP/fleet.sqlite"
export PYTHONPATH="$SERVER"
export CREW_BUS_POLL_S=0.2 CREW_BUS_RESCAN_S=1

duty_of() { printf '%s/duty-%s' "$TMP" "$1"; }
post_as() { local box="$1"; shift; DUTY_DIR="$(duty_of "$box")" bash "$POST" "$@"; }
q() { python3 -c 'import sqlite3,sys; c=sqlite3.connect(sys.argv[1]); print("\n".join("|".join("" if v is None else str(v) for v in r) for r in c.execute(sys.argv[2])))' "$CREW_FLOOR_STORE" "$1"; }
files_in() { find "$1" -mindepth 1 -maxdepth 1 -type f 2>/dev/null | n; }

# run_bus SECONDS BOX... [-- PY] — the collector over the real watcher, one per
# BOX, for SECONDS, then stopped. Optional PY runs first (a registry fixture).
cat >"$TMP/harness.py" <<'PY'
import os, sys, time
from floor import bus
secs = float(sys.argv[1]); boxes = sys.argv[2].split(","); pre = sys.argv[3]; watch = sys.argv[4]; tmp = sys.argv[5]
exec(pre)
until = os.environ.get("BUS_UNTIL", "")
b = bus.Bus(members=lambda: boxes,
            command=lambda box: ["env", "DUTY_DIR=%s/duty-%s" % (tmp, box), "bash", watch]).start()
deadline = time.time() + secs
while time.time() < deadline:
    if until and os.path.exists(until):
        time.sleep(1)   # the answer to what made it (an ACK, a REPLIED) lands
        break
    time.sleep(0.1)
b.stop()
PY
run_bus() { # SECONDS BOXES [PY]
  python3 "$TMP/harness.py" "$1" "$2" "${3:-pass}" "$WATCH" "$TMP" >/dev/null
}
# wait_bus BOXES PATH [PY] — run until PATH exists (or 20 s), so a slow CI box
# waits longer and a fast one does not wait at all.
wait_bus() { BUS_UNTIL="$2" run_bus 20 "$1" "${3:-pass}"; }

# --- crew post ----------------------------------------------------------------
id="$(post_as b1 test-ping --repo heavy-duty/crew --ref '#1' --body 'hello' --set extra=x)"
D="$(duty_of b1)"
t post-prints-the-id-it-filed yes "$([ -f "$D/outbox/new/$id" ] && echo yes || echo no)"
t post-leaves-nothing-in-tmp 0 "$(files_in "$D/outbox/tmp")"
t post-writes-one-json-object 'test-ping heavy-duty/crew #1 hello x' \
  "$(jq -r '[.type, .repo, .ref, .body, .extra] | join(" ")' "$D/outbox/new/$id")"
t post-stamps-id-and-time "$id 1" "$(jq -r '"\(.id) \(.posted_at | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T"))" | sub("true";"1")' "$D/outbox/new/$id")"
t post-carries-no-sender 0 "$(jq '[keys[] | select(. == "sender" or . == "from" or . == "box" or . == "member")] | length' "$D/outbox/new/$id")"
# Observed, not read off the source: a probe `mv` on PATH records the one
# rename crew post makes, from outbox/tmp/ into outbox/new/, and that new/ held
# nothing under that name before it.
mkdir -p "$TMP/mvprobe"
cat >"$TMP/mvprobe/mv" <<'SH'
#!/usr/bin/env bash
src="${*: -2:1}"; dst="${*: -1}"
printf '%s %s %s\n' "$src" "$dst" "$([ -e "$dst" ] && echo dst-existed || echo dst-new)" >>"$MV_LOG"
exec /bin/mv "$@"
SH
chmod +x "$TMP/mvprobe/mv"
pid="$(MV_LOG="$TMP/mv.log" PATH="$TMP/mvprobe:$PATH" post_as b1 test-ping)"
t post-renames-from-tmp-into-new "$D/outbox/tmp/$pid $D/outbox/new/$pid dst-new" "$(cat "$TMP/mv.log")"
t post-refuses-to-set-its-own-id 2 "$(post_as b1 test-ping --set id=x >/dev/null 2>&1; echo $?)"
t post-refuses-a-bad-type 2 "$(post_as b1 'Bad Type' >/dev/null 2>&1; echo $?)"
big="$(head -c 70000 /dev/zero | tr '\0' a)"
before="$(files_in "$D/outbox/new")"
t post-refuses-an-oversized-message 2 "$(post_as b1 test-ping --body "$big" >/dev/null 2>&1; echo $?)"
t post-oversized-reaches-nothing "$before" "$(files_in "$D/outbox/new")"
rm -f "$D/outbox/new/"*

# Atomic as observed: a reader racing 40 posts of a 50 KB body only ever finds
# whole messages in new/.
body="$(head -c 50000 /dev/zero | tr '\0' b)"
( for _ in $(seq 40); do post_as b1 test-ping --body "$body" >/dev/null; done; touch "$TMP/posted" ) &
torn=0 seen=0
while [ ! -e "$TMP/posted" ]; do
  for f in "$D/outbox/new"/*; do
    [ -f "$f" ] || continue
    seen=$((seen + 1))
    jq -e '.body | length == 50000' "$f" >/dev/null 2>&1 || torn=$((torn + 1))
    rm -f "$f"
  done
done
wait
t post-is-atomic-no-reader-sees-a-torn-message 0 "$torn"
rm -rf "$D" "$TMP/posted"

# --- the maildirs, made at install ------------------------------------------
mkdir -p "$TMP/stub"
printf '#!/bin/sh\nexit 0\n' >"$TMP/stub/gh"; chmod +x "$TMP/stub/gh"
PATH="$TMP/stub:$PATH" HOME="$TMP/inst-home" DUTY_DIR="$TMP/inst-duty" \
  bash "$SHARED/install.sh" --agent claude --role builder >/dev/null 2>&1
made=0
for b in outbox inbox; do for d in tmp new cur; do [ -d "$TMP/inst-duty/$b/$d" ] && made=$((made + 1)); done; done
t install-makes-both-maildirs 6 "$made"

# --- a startup scan collects what was posted while no watcher ran ------------
a="$(post_as b1 nope --body one)"
b="$(post_as b1 nope --body two)"
D="$(duty_of b1)"
wait_bus b1 "$D/inbox/new/$b.reply"
t scan-collects-messages-posted-while-down 2 "$(q "SELECT COUNT(*) FROM events WHERE box='b1' AND msg_id IN ('$a','$b')")"
t scan-acks-them-into-cur 2 "$(files_in "$D/outbox/cur")"
t scan-leaves-nothing-in-new 0 "$(files_in "$D/outbox/new")"

# --- an unknown type is rejected, acked and replied to ------------------------
t unknown-type-is-rejected "rejected|unknown type 'nope'" "$(q "SELECT verdict, reason FROM events WHERE msg_id='$a'")"
t unknown-type-reply-lands-in-inbox "$a rejected nope" \
  "$(jq -r '"\(.re) \(.outcome) \(.type)"' "$D/inbox/new/$a.reply" 2>/dev/null)"
t unknown-type-reply-leaves-inbox-tmp-empty 0 "$(files_in "$D/inbox/tmp")"
t reply-is-marked-delivered 0 "$(q "SELECT COUNT(*) FROM bus_replies WHERE box='b1' AND delivered_at IS NULL")"

# --- a live post arrives within seconds -------------------------------------
cat >"$TMP/live.py" <<'PY'
import os, subprocess, sys, time
from floor import bus
tmp, watch, post = sys.argv[1], sys.argv[2], sys.argv[3]
duty = tmp + "/duty-b1"
b = bus.Bus(members=lambda: ["b1"], command=lambda box: ["env", "DUTY_DIR=" + duty, "bash", watch]).start()
time.sleep(2)   # the watcher is up and idle
t0 = time.time()
mid = subprocess.run(["env", "DUTY_DIR=" + duty, "bash", post, "nope", "--body", "live"],
                     capture_output=True, text=True).stdout.strip()
while time.time() - t0 < 20 and not os.path.exists(duty + "/outbox/cur/" + mid):
    time.sleep(0.05)
b.stop()
print("fast" if time.time() - t0 < 5 else "slow %.1fs" % (time.time() - t0))
PY
t live-post-is-collected-within-seconds fast "$(python3 "$TMP/live.py" "$TMP" "$WATCH" "$POST" | tail -1)"

# --- a forged sender is ignored ---------------------------------------------
f="$(post_as b1 nope --set sender=r1 --set from=r1 --set box=r1 --set role=reviewer)"
wait_bus b1 "$D/outbox/cur/$f"
t forged-sender-is-stored-as-the-real-box "b1|builder" "$(q "SELECT box, roles FROM events WHERE msg_id='$f'")"
t forged-sender-is-kept-in-the-payload-verbatim r1 \
  "$(q "SELECT payload FROM events WHERE msg_id='$f'" | jq -r .sender)"
t forged-sender-owes-no-reply-to-the-claimed-box 0 "$(q "SELECT COUNT(*) FROM bus_replies WHERE box='r1'")"

# --- per-role authority -----------------------------------------------------
REG='bus.register_type("test-ping", roles=["reviewer"], required=["ref"])'
u="$(post_as b1 test-ping --ref '#2')"
ok_r="$(post_as r1 test-ping --ref '#3')"
miss="$(post_as r1 test-ping)"
R="$(duty_of r1)"
wait_bus b1,r1 "$R/inbox/new/$miss.reply" "$REG"
t unauthorised-role-is-rejected "rejected|role builder may not send 'test-ping' (allowed: reviewer)" \
  "$(q "SELECT verdict, reason FROM events WHERE msg_id='$u'")"
t unauthorised-role-is-acked yes "$([ -f "$D/outbox/cur/$u" ] && echo yes || echo no)"
t unauthorised-role-gets-a-reply-saying-why rejected "$(jq -r .outcome "$D/inbox/new/$u.reply" 2>/dev/null)"
t authorised-role-is-accepted "accepted|r1|reviewer" "$(q "SELECT verdict, box, roles FROM events WHERE msg_id='$ok_r'")"
t accepted-message-owes-no-reply 0 "$(q "SELECT COUNT(*) FROM bus_replies WHERE name='$ok_r.reply'")"
t schema-required-field-is-enforced "rejected|'test-ping' requires ref" "$(q "SELECT verdict, reason FROM events WHERE msg_id='$miss'")"
t registry-is-empty-at-launch 0 "$(python3 -c 'from floor import bus; print(len(bus.TYPES))')"

# --- malformed bodies are rejected, not dropped ------------------------------
printf 'not json\n' >"$D/outbox/new/manual.1"
printf '[1,2]\n' >"$D/outbox/new/manual.2"
printf '{"repo":"x"}\n' >"$D/outbox/new/manual.3"
wait_bus b1 "$D/outbox/cur/manual.3"
t malformed-bodies-are-rejected-with-a-reason "not JSON|not a JSON object|no type" \
  "$(q "SELECT reason FROM events WHERE msg_id LIKE 'manual.%' ORDER BY msg_id" | paste -sd'|')"

# --- exactly once across a crash between append and ack ----------------------
# The host stored the message and died before it acked: the row is there and
# the file is still in new/. The next watcher re-sends it; it is not stored again.
c="$(post_as b1 nope --body crash)"
python3 -c '
import sys
from floor import bus
raw = open(sys.argv[1], "rb").read()
print(bus.collect("b1", sys.argv[2], raw, roles=["builder"]))' "$D/outbox/new/$c" "$c" >/dev/null
t crash-left-the-message-in-new yes "$([ -f "$D/outbox/new/$c" ] && echo yes || echo no)"
wait_bus b1 "$D/outbox/cur/$c"
t crash-message-is-stored-exactly-once 1 "$(q "SELECT COUNT(*) FROM events WHERE box='b1' AND msg_id='$c'")"
t crash-message-is-acked-on-the-resend yes "$([ -f "$D/outbox/cur/$c" ] && echo yes || echo no)"
t crash-reply-is-owed-once 1 "$(q "SELECT COUNT(*) FROM bus_replies WHERE name='$c.reply'")"
t collect-twice-reports-a-duplicate "rejected False" \
  "$(python3 -c '
from floor import bus
v, r, new = bus.collect("b1", "'"$c"'", b"{}", roles=["builder"])
print(v, new)')"

# --- the event log is append-only --------------------------------------------
rows="$(q "SELECT COUNT(*) FROM events")"
upd="$(python3 -c '
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
try:
    c.execute("UPDATE events SET box=\"r1\""); c.commit(); print("updated")
except sqlite3.DatabaseError as e:
    print(e)' "$CREW_FLOOR_STORE")"
t event-log-refuses-update "events is append-only" "$upd"
del="$(python3 -c '
import sqlite3, sys
c = sqlite3.connect(sys.argv[1])
try:
    c.execute("DELETE FROM events"); c.commit(); print("deleted")
except sqlite3.DatabaseError as e:
    print(e)' "$CREW_FLOOR_STORE")"
t event-log-refuses-delete "events is append-only" "$del"
t event-log-kept-every-row "$rows" "$(q "SELECT COUNT(*) FROM events")"
t event-log-sender-never-rewritten 0 "$(q "SELECT COUNT(*) FROM events WHERE box='r1' AND msg_id='$f'")"

# --- replies from the engine ------------------------------------------------
python3 -c 'from floor import bus; bus.reply("b1", "engine.1", "{\"outcome\":\"done\"}")'
wait_bus b1 "$D/inbox/new/engine.1"
t engine-reply-lands-in-inbox-new "done" "$(jq -r .outcome "$D/inbox/new/engine.1" 2>/dev/null)"
mv "$D/inbox/new/engine.1" "$D/inbox/cur/engine.1"
python3 -c '
import sqlite3, sys
c = sqlite3.connect(sys.argv[1]); c.execute("UPDATE bus_replies SET delivered_at=NULL WHERE name=\"engine.1\""); c.commit()' "$CREW_FLOOR_STORE"
run_bus 4 b1
t engine-reply-already-read-is-not-put-back no "$([ -e "$D/inbox/new/engine.1" ] && echo yes || echo no)"
t engine-reply-redelivery-is-marked-delivered 1 "$(q "SELECT COUNT(*) FROM bus_replies WHERE name='engine.1' AND delivered_at IS NOT NULL")"

# --- the watcher refuses names outside the maildir ---------------------------
printf 'REPLY ../escape %s\nACK ../../etc\n' "$(printf x | base64)" \
  | DUTY_DIR="$TMP/duty-w" timeout 5 bash "$WATCH" >/dev/null 2>&1
t watcher-refuses-a-path-in-a-reply-name no "$([ -e "$TMP/duty-w/inbox/escape" ] || [ -e "$TMP/duty-w/escape" ] && echo yes || echo no)"
t watcher-makes-its-maildirs 6 "$(find "$TMP/duty-w/outbox" "$TMP/duty-w/inbox" -mindepth 1 -maxdepth 1 -type d | n)"

# --- the door: the host enters the box only through box_exec -----------------
# shellcheck disable=SC2016  # the watcher's command line, literal: the box expands it
WS='exec ${DUTY_DIR:-$HOME/duty}/bin/crew-outbox-watch.sh'
t collector-enters-as-the-agent-on-box-0.11 "box exec --user claude b1 -- bash -lc $WS" \
  "$(CREW_BOX_ENTRY_MODE=user python3 -c 'from floor import bus; print(" ".join(bus.watch_command("b1")))')"
t collector-enters-by-stamp-below-box-0.11 "box exec b1 -- bash -lc $WS" \
  "$(CREW_BOX_ENTRY_MODE=stamp python3 -c 'from floor import bus; print(" ".join(bus.watch_command("b1")))')"

# --- review round 1: supervision ---------------------------------------------
# sup.py SCENARIO — a Bus over a scripted command, printing what it measured.
cat >"$TMP/sup.py" <<'PY'
import os, sqlite3, subprocess, sys, time
from floor import bus
scenario, tmp, watch = sys.argv[1], sys.argv[2], sys.argv[3]
count = os.path.join(tmp, "starts-" + scenario)
open(count, "w").close()

def starts():
    return sum(1 for _ in open(count))

def counted(argv):
    # Each start of the stream leaves a line in `count`, then runs argv.
    return ["sh", "-c", 'echo x >>"$0"; exec "$@"', count] + argv

def watcher(box):
    return counted(["env", "DUTY_DIR=%s/duty-%s" % (tmp, box), "bash", watch])

def until(pred, secs):
    end = time.time() + secs
    while time.time() < end:
        if pred():
            return True
        time.sleep(0.05)
    return pred()

def stored(mid):
    c = sqlite3.connect(os.environ["CREW_FLOOR_STORE"])
    return c.execute("SELECT COUNT(*) FROM events WHERE msg_id=?", (mid,)).fetchone()[0]

if scenario == "store-error":
    # The first stream's roster read fails; the member is still collected.
    calls = []
    def roles(box):
        calls.append(box)
        if len(calls) == 1:
            raise RuntimeError("roster unreadable")
        return ["builder"]
    mid = sys.argv[4]
    b = bus.Bus(members=lambda: ["b1"], command=watcher, roles_for=roles).start()
    ok = until(lambda: stored(mid) == 1, 15)
    b.stop()
    print("collected" if ok else "lost", "restarted" if starts() >= 2 else "once")
elif scenario == "systemexit":
    # connect() refusing a newer store is a SystemExit; the thread survives it.
    real = bus.fleet_store.connect
    n = [0]
    def connect(path=None, readonly=False):
        n[0] += 1
        if n[0] == 1:
            raise SystemExit("store.py: the store is schema 99")
        return real(path, readonly)
    bus.fleet_store.connect = connect
    mid = sys.argv[4]
    b = bus.Bus(members=lambda: ["b1"], command=watcher).start()
    ok = until(lambda: stored(mid) == 1, 15)
    b.stop()
    print("collected" if ok else "lost")
elif scenario == "dead-thread":
    # A thread that died anyway is replaced by the next reconcile.
    b = bus.Bus(members=lambda: ["b1"], command=lambda box: counted(["sleep", "30"]))
    b._run = lambda box, stop, nudge: None      # dies at once
    b.reconcile(); time.sleep(0.2)
    first = b._threads["b1"]
    del b._run
    b.reconcile()
    print("replaced" if b._threads["b1"] is not first and until(lambda: starts() >= 1, 5) else "kept")
    b.stop()
elif scenario == "silent":
    # HELLO, then nothing: dropped at the deadline and started again.
    b = bus.Bus(members=lambda: ["b1"],
                command=lambda box: counted(["sh", "-c", "echo 'HELLO crew-outbox-watch 1'; exec sleep 300"])).start()
    ok = until(lambda: starts() >= 3, 15)
    b.stop()
    print("restarted" if ok else "hung at %d" % starts())
elif scenario == "longline":
    # A line past MAX_LINE drops the stream and stores nothing.
    big = os.path.join(tmp, "longline")
    with open(big, "w") as f:
        f.write("MSG longline.1 " + "A" * (bus.MAX_LINE + 10) + "\n")
    b = bus.Bus(members=lambda: ["b1"],
                command=lambda box: counted(["sh", "-c", 'cat "$0"; exec sleep 300', big])).start()
    ok = until(lambda: starts() >= 2, 15)
    b.stop()
    print(("dropped" if ok else "kept"), stored("longline.1"))
elif scenario == "backoff":
    # An exec that fails at once is retried, and backs off rather than spins.
    b = bus.Bus(members=lambda: ["b1"], command=lambda box: counted(["false"])).start()
    time.sleep(3)
    b.stop()
    n = starts()
    print("bounded" if 3 <= n <= 8 else "starts=%d" % n)
elif scenario == "poke":
    # A long backoff, ended by a poke: the box is drained at once.
    b = bus.Bus(members=lambda: ["b1"], command=lambda box: counted(["false"])).start()
    until(lambda: starts() >= 1, 5)
    time.sleep(0.5)
    t0 = time.time()
    b.poke("b1")
    ok = until(lambda: starts() >= 2, 5)
    b.stop()
    print("prompt" if ok and time.time() - t0 < 2 else "waited")
elif scenario == "deaf":
    # A "watcher" that floods MSG lines and never reads its stdin: the host's
    # ACKs fill the pipe. The write deadline drops the stream; a poke meanwhile
    # returns at once and leaves the bus's lock free (the ping tier calls it).
    import threading
    script = ("i=0; while [ $i -lt 3000 ]; do i=$((i+1)); printf 'MSG deaf%0100d e30K\\n' $i; done; "
              "exec sleep 300")
    # Its own box: the 3000 rejections it earns owe 3000 replies, not b1's.
    b = bus.Bus(members=lambda: ["deaf1"], command=lambda box: counted(["bash", "-c", script]),
                roles_for=lambda box: ["builder"]).start()
    until(lambda: starts() >= 1, 5)
    time.sleep(0.5)
    done = threading.Event()
    threading.Thread(target=lambda: (b.poke("deaf1"), done.set()), daemon=True).start()
    poked = done.wait(2)
    free = b._lock.acquire(timeout=1)
    if free:
        b._lock.release()
    restarted = until(lambda: starts() >= 2, 15)
    b.stop()
    print("poke=%s lock=%s restarted=%s" % (poked, free, restarted))
elif scenario == "badbig":
    # BIG lines whose size is not plain ASCII digits are malformed and ignored;
    # the stream lives on and the next message is collected.
    lines = os.path.join(tmp, "badbig")
    with open(lines, "w") as f:
        f.write("BIG big.sup \u00b2\n")
        f.write("BIG big.long " + "9" * 5000 + "\n")
        f.write("MSG badbig.ok e30K\n")      # "{}\n": rejected, no type
    b = bus.Bus(members=lambda: ["b1"],
                command=lambda box: counted(["sh", "-c", 'cat "$0"; exec sleep 300', lines]),
                roles_for=lambda box: ["builder"]).start()
    ok = until(lambda: stored("badbig.ok") == 1, 10)
    time.sleep(0.5)
    b.stop()
    print("ok=%s starts=%d sup=%d long=%d" % (ok, starts(), stored("big.sup"), stored("big.long")))
elif scenario == "poke-stale":
    # A poke drops a stream silent past POKE_STALE_S (a pre-sleep leftover).
    b = bus.Bus(members=lambda: ["b1"],
                command=lambda box: counted(["sh", "-c", "echo 'HELLO crew-outbox-watch 1'; exec sleep 300"])).start()
    until(lambda: starts() >= 1, 5)
    time.sleep(1.5)
    b.poke("b1")
    ok = until(lambda: starts() >= 2, 5)
    b.stop()
    print("restarted" if ok else "kept")
PY
sup() { CREW_BUS_BACKOFF_MIN_S="${BMIN:-0.3}" CREW_BUS_BACKOFF_MAX_S="${BMAX:-1}" \
  CREW_BUS_READ_DEADLINE_S="${DL:-15}" CREW_BUS_POKE_STALE_S=1 \
  python3 "$TMP/sup.py" "$1" "$TMP" "$WATCH" "${2:-}" 2>/dev/null | tail -1; }

m="$(post_as b1 nope --body store-error)"
t store-error-costs-a-stream-not-the-collector "collected restarted" "$(sup store-error "$m")"
m="$(post_as b1 nope --body systemexit)"
t newer-store-systemexit-costs-a-stream-not-the-collector collected "$(sup systemexit "$m")"
t reconcile-replaces-a-dead-thread replaced "$(sup dead-thread)"
t silent-stream-is-dropped-at-the-deadline restarted "$(DL=1 sup silent)"
t overlong-line-drops-the-stream-and-stores-nothing "dropped 0" "$(sup longline)"
t failing-exec-is-retried-with-backoff bounded "$(BMIN=0.5 BMAX=1 sup backoff)"
t poke-ends-the-backoff-at-once prompt "$(BMIN=30 BMAX=30 sup poke)"
t poke-drops-a-stream-silent-since-before-the-sleep restarted "$(BMIN=0.2 sup poke-stale)"
t deaf-box-costs-a-write-deadline-and-never-blocks-a-poke "poke=True lock=True restarted=True" "$(DL=2 BMIN=0.2 sup deaf)"

# The floor's ping tier calls the bus for a box that answers after it did not.
t ping-tier-pokes-a-box-that-came-up "b1" "$(python3 -c '
from floor.fleet import Fleet
f = Fleet(60); seen = []
f.on_box_up.append(seen.append)
f.notify_up({"b1": {"ok": True}, "r1": {"ok": False}})
f.notify_up({"b1": {"ok": True}, "r1": {"ok": False}})
print(" ".join(seen))')"

# --- review round 1: size ----------------------------------------------------
head -c 70000 /dev/zero | tr '\0' c >"$D/outbox/new/huge.1"
wait_bus b1 "$D/outbox/cur/huge.1"
t oversize-file-is-rejected-and-acked "rejected|too large: 70000 bytes, the bus takes at most 65536|" \
  "$(q "SELECT verdict, reason, payload FROM events WHERE msg_id='huge.1'")"
t oversize-file-is-answered yes "$([ -f "$D/inbox/new/huge.1.reply" ] && echo yes || echo no)"
t oversize-collect-stores-no-payload "rejected|" "$(python3 -c '
import sqlite3, os
from floor import bus
bus.collect("b1", "huge.2", b"{\"type\":\"x\",\"body\":\"" + b"a" * 2000000 + b"\"}", roles=["builder"])
c = sqlite3.connect(os.environ["CREW_FLOOR_STORE"])
print("|".join("" if v is None else str(v) for v in c.execute("SELECT verdict, payload FROM events WHERE msg_id=\"huge.2\"").fetchone()))')"

t big-at-or-under-the-cap-is-still-oversize "rejected|too large: 100 bytes, the bus takes at most 65536|" "$(python3 -c '
import sqlite3, os
from floor import bus
bus.collect("b1", "big.small", b"", roles=["builder"], big_size=100)
c = sqlite3.connect(os.environ["CREW_FLOOR_STORE"])
print("|".join("" if v is None else str(v) for v in c.execute("SELECT verdict, reason, payload FROM events WHERE msg_id=\"big.small\"").fetchone()))')"
# One cap, three places: the box cannot be configured apart from the host.
t the-cap-is-one-number-in-post-watcher-and-host "65536 65536 65536" \
  "$(sed -n 's/^BUS_MAX_BYTES=//p' "$POST") $(sed -n 's/^MAX_BYTES=//p' "$WATCH") $(python3 -c 'from floor import bus; print(bus.MAX_BYTES)')"

# --- review round 2: deeply nested JSON is a rejection, not a poison ---------
head -c 60000 /dev/zero | tr '\0' '[' >"$D/outbox/new/aaa-nested.1"
after="$(post_as b1 nope --body after-the-poison)"
wait_bus b1 "$D/outbox/cur/$after"
t nested-json-is-rejected-as-not-json "rejected|not JSON" "$(q "SELECT verdict, reason FROM events WHERE msg_id='aaa-nested.1'")"
t nested-json-is-acked yes "$([ -f "$D/outbox/cur/aaa-nested.1" ] && echo yes || echo no)"
t message-after-the-poison-is-collected 1 "$(q "SELECT COUNT(*) FROM events WHERE msg_id='$after'")"

# --- review round 3: a reply backlog beside large waiting messages ----------
# Hundreds of owed replies (a box asleep while they queued) and large messages
# waiting in outbox/new/: the replies go out a few at a time as REPLIED comes
# back, so neither side ever waits on the other for good.
DB="$TMP/duty-bk"
mkdir -p "$DB/outbox/new"
python3 -c '
from floor import bus
for i in range(400):
    bus.reply("bk", "backlog.%03d" % i, "{\"outcome\":\"done\",\"n\":%d}" % i)'
for i in 1 2 3; do
  printf '{"type":"nope","body":"%s"}\n' "$(head -c 60000 /dev/zero | tr '\0' z)" >"$DB/outbox/new/bk-big.$i"
done
cat >"$TMP/backlog.py" <<'PY'
import os, sqlite3, sys, time
from floor import bus
tmp, watch = sys.argv[1], sys.argv[2]
b = bus.Bus(members=lambda: ["bk"], command=lambda box: ["env", "DUTY_DIR=%s/duty-bk" % tmp, "bash", watch],
            roles_for=lambda box: ["builder"]).start()
db = sqlite3.connect(os.environ["CREW_FLOOR_STORE"])
def counts():
    return (db.execute("SELECT COUNT(*) FROM bus_replies WHERE box='bk' AND delivered_at IS NULL").fetchone()[0],
            db.execute("SELECT COUNT(*) FROM events WHERE box='bk'").fetchone()[0])
end = time.time() + 60
while time.time() < end and counts() != (0, 3):
    time.sleep(0.2)
b.stop()
print("owed=%d stored=%d" % counts())
PY
t reply-backlog-and-large-messages-both-drain "owed=0 stored=3" \
  "$(python3 "$TMP/backlog.py" "$TMP" "$WATCH" 2>/dev/null | tail -1)"
t reply-backlog-lands-every-reply-in-inbox 403 "$(files_in "$DB/inbox/new")"
t engine-reply-is-capped-in-size refused "$(python3 -c '
from floor import bus
try:
    bus.reply("bk", "too.big", "x" * 5000); print("owed")
except ValueError:
    print("refused")')"
t rejection-reply-of-a-long-type-stays-small yes "$(python3 -c '
from floor import bus
print("yes" if len(bus.reply_body("m", "t" * 60000, "rejected", "unknown type " + "t" * 60000)) <= bus.REPLY_MAX_BYTES else "no")')"
# Bytes, not characters: JSON spells an emoji as 12 bytes, and the stored
# reply is what the stream carries. A message whose type is emoji gets a reply
# within the cap, written by collect itself (not through reply()'s check).
t rejection-reply-of-a-non-ascii-type-fits-in-bytes yes "$(python3 -c '
import os, sqlite3
from floor import bus
bus.collect("emo", "emo.1", ("{\"type\":\"" + "\U0001F600" * 3000 + "\"}").encode(), roles=["builder"])
c = sqlite3.connect(os.environ["CREW_FLOOR_STORE"])
body = c.execute("SELECT body FROM bus_replies WHERE name=\"emo.1.reply\"").fetchone()[0]
print("yes" if len(body.encode("utf-8")) <= bus.REPLY_MAX_BYTES and bus.reply_fits(body) else "no %d" % len(body.encode()))')"
t engine-reply-of-non-ascii-is-capped-in-bytes refused "$(python3 -c '
from floor import bus
try:
    bus.reply("emo", "emo.big", "\u00e9" * 1500); print("owed")
except ValueError:
    print("refused")')"
# And end to end: emoji-typed rejections beside 60 KB messages drain, which
# they did not when a reply could be 7.7 KB.
DE="$TMP/duty-emo2"
mkdir -p "$DE/outbox/new"
emo="$(python3 -c 'print("\U0001F600" * 2000)')"
for i in $(seq 20); do printf '{"type":"%s"}\n' "$emo" >"$DE/outbox/new/emo2-s.$i"; done
for i in 1 2; do printf '{"type":"nope","body":"%s"}\n' "$(head -c 60000 /dev/zero | tr '\0' e)" >"$DE/outbox/new/emo2-b.$i"; done
sed 's/bk/emo2/g; s/!= (0, 3)/!= (0, 22)/' "$TMP/backlog.py" >"$TMP/emo2.py"
t non-ascii-rejections-beside-large-messages-drain "owed=0 stored=22" \
  "$(python3 "$TMP/emo2.py" "$TMP" "$WATCH" 2>/dev/null | tail -1)"

# --- review round 3: a leftover watcher does not hold up a new one -----------
# The old watcher sits in printf holding ITS lock (a stdout nobody reads); the
# new one, on the same box, still says HELLO at once.
DL="$TMP/duty-lk"
mkdir -p "$DL/outbox/new"
printf '{"type":"nope","body":"%s"}\n' "$(head -c 60000 /dev/zero | tr '\0' y)" >"$DL/outbox/new/lk.1"
mkfifo "$TMP/lk.out"
( sleep 30 | DUTY_DIR="$DL" bash "$WATCH" >"$TMP/lk.out" ) &
lk_old=$!
exec 7<"$TMP/lk.out"            # opened, never read: the old watcher blocks writing
sleep 1
hello="$(sleep 2 | DUTY_DIR="$DL" timeout 5 bash "$WATCH" 2>/dev/null | head -1)"
t leftover-watcher-does-not-block-a-new-ones-hello "HELLO crew-outbox-watch 1" "$hello"
exec 7<&-
kill "$lk_old" 2>/dev/null; wait "$lk_old" 2>/dev/null
sleep 0.5
# A watcher killed outright leaves its lock; the next one sweeps every lock
# whose watcher is gone, and removes its own when it exits.
: >"$DL/outbox/.watch.lock.999999999"
sleep 1 | DUTY_DIR="$DL" timeout 5 bash "$WATCH" >/dev/null 2>&1
t dead-watchers-locks-are-swept-and-its-own-removed 0 "$(find "$DL/outbox" -maxdepth 1 -name '.watch.lock.*' | while read -r l; do kill -0 "${l##*.}" 2>/dev/null || echo "$l"; done | n)"

# --- review round 5: a lone surrogate in a type is a rejection, not a poison
printf '{"type":"\\ud800"}\n' >"$D/outbox/new/aaa-surrogate.1"
after2="$(post_as b1 nope --body after-the-surrogate)"
wait_bus b1 "$D/outbox/cur/$after2"
t lone-surrogate-type-is-rejected "rejected|type is not valid Unicode" \
  "$(q "SELECT verdict, reason FROM events WHERE msg_id='aaa-surrogate.1'")"
t lone-surrogate-type-is-acked yes "$([ -f "$D/outbox/cur/aaa-surrogate.1" ] && echo yes || echo no)"
t message-after-the-surrogate-is-collected 1 "$(q "SELECT COUNT(*) FROM events WHERE msg_id='$after2'")"
# The line itself: whatever a message makes unstorable is rejected before the
# store is touched (here a judge that returns a surrogate reason).
t unstorable-row-is-a-rejection-not-a-dead-stream "rejected|not storable: a field is not valid Unicode|1" "$(python3 -c '
import os, sqlite3
from floor import bus
bus.judge = lambda raw, roles, big_size=None, via="box": ("x", "rejected", "bad \ud800 reason")
bus.collect("b1", "unstorable.1", b"{}", roles=["builder"])
c = sqlite3.connect(os.environ["CREW_FLOOR_STORE"])
v, r = c.execute("SELECT verdict, reason FROM events WHERE msg_id=\"unstorable.1\"").fetchone()
n = c.execute("SELECT COUNT(*) FROM bus_replies WHERE name=\"unstorable.1.reply\"").fetchone()[0]
print("%s|%s|%d" % (v, r, n))')"

# --- review round 6: a BIG size is ASCII digits, an id is ASCII -------------
t malformed-big-sizes-are-ignored-and-the-stream-lives "ok=True starts=1 sup=0 long=0" "$(sup badbig)"
UL="$(locale -a 2>/dev/null | grep -iE '^(en_US|C)\.utf-?8$' | head -1)"
DU="$TMP/duty-loc"
mkdir -p "$DU/outbox/new"
printf '{"type":"nope"}\n' >"$DU/outbox/new/$(printf '\303\251')1"
printf '{"type":"nope"}\n' >"$DU/outbox/new/loc.ok"
out="$(sleep 2 | LC_ALL="${UL:-C.UTF-8}" DUTY_DIR="$DU" timeout 5 bash "$WATCH" 2>/dev/null | awk '{print $1, $2}')"
t non-ascii-id-is-not-sent-under-a-utf8-locale "MSG loc.ok" "$(grep '^MSG' <<<"$out" | paste -sd'|')"

# --- review round 1: id length -------------------------------------------------
id121="$(printf 'i%.0s' $(seq 121))"
id125="$(printf 'j%.0s' $(seq 125))"
printf '{"type":"nope"}\n' >"$D/outbox/new/$id121"
printf '{"type":"nope"}\n' >"$D/outbox/new/$id125"
wait_bus b1 "$D/inbox/new/$id121.reply"
t id-of-121-chars-gets-its-reply-delivered 0 "$(q "SELECT COUNT(*) FROM bus_replies WHERE name='$id121.reply' AND delivered_at IS NULL")"
t id-over-121-chars-is-not-sent 0 "$(q "SELECT COUNT(*) FROM events WHERE msg_id='$id125'")"
t id-over-121-chars-is-refused-by-collect refused "$(python3 -c '
from floor import bus
try:
    bus.collect("b1", "'"$id125"'", b"{}", roles=["builder"]); print("stored")
except ValueError:
    print("refused")')"
rm -f "$D/outbox/new/$id125"

# --- review round 1: a failing inotifywait does not spin ---------------------
mkdir -p "$TMP/inostub"
printf '#!/bin/sh\necho x >>"%s"\nexit 1\n' "$TMP/ino.calls" >"$TMP/inostub/inotifywait"
chmod +x "$TMP/inostub/inotifywait"
: >"$TMP/ino.calls"
sleep 3 | PATH="$TMP/inostub:$PATH" CREW_BUS_POLL_S=0.5 DUTY_DIR="$TMP/duty-ino" \
  timeout 5 bash "$WATCH" >/dev/null 2>&1
calls="$(n <"$TMP/ino.calls")"
t failing-inotifywait-falls-back-to-polling yes "$([ "$calls" -ge 2 ] && [ "$calls" -le 10 ] && echo yes || echo "no ($calls calls in 3s)")"

# --- role services (#994 part 2): the service stream ------------------------------
# The REAL shared/bin/crew-service-outbox-watch.py over a scratch service
# folder, and the REAL collector as floor/services.py configures it (its
# command swapped for a local run of the watcher, as above). This user stands
# in for both root (--owner-uid) and the role.
SWATCH="$SHARED/bin/crew-service-outbox-watch.py"
SD="$TMP/svc/host/mechanic"
mkdir -p "$SD/outbox/tmp" "$SD/outbox/new" "$SD/outbox/cur" "$SD/run"
chmod 0700 "$SD/outbox/tmp" "$SD/outbox/new" "$SD/outbox/cur" "$SD/run"
chmod 0550 "$SD/outbox" "$SD"
SKEY="hostbox/crew-svc-mechanic-host"
# The mechanic chair fleet's switch: a stream's role is the one this floor
# switched on for that box (services.roles_for, #994).
SCONF="$TMP/svc-conf"; mkdir -p "$SCONF"; printf 'MECHANIC_SERVICE_BOX=hostbox\n' >"$SCONF/fleet.conf"
cat >"$TMP/svc-harness.py" <<'PY'
import os, sys, time
from floor import bus, services, remedy
secs = float(sys.argv[1]); keys = sys.argv[2].split(","); watch = sys.argv[3]; sd = sys.argv[4]; conf = sys.argv[5]
remedy.register()
b = bus.Bus(members=lambda: keys, roles_for=lambda key: services.roles_for(key, conf), via="service",
            command=lambda key: ["python3", "-I", watch, "--dir", sd, "--owner-uid", str(os.getuid())]).start()
until = os.environ.get("BUS_UNTIL", "")
deadline = time.time() + secs
while time.time() < deadline:
    if until and os.path.exists(until):
        time.sleep(1)
        break
    time.sleep(0.1)
b.stop()
PY
svc_bus() { # UNTIL-PATH KEY — the service collector until PATH exists (or 20 s)
  BUS_UNTIL="$1" python3 "$TMP/svc-harness.py" 20 "$2" "$SWATCH" "$SD" "$SCONF" >/dev/null
}
svc_msg() { # ID JSON — a message as the MCP server writes it (tmp, then new)
  printf '%s\n' "$2" >"$SD/outbox/tmp/$1"; mv "$SD/outbox/tmp/$1" "$SD/outbox/new/$1"
}
REM='{"type":"remedy","repo":"acme/home","ref":"issue/7","action":"restart","target":"b1","line":"crew-action: restart b1","body":"wedged"}'
svc_msg svc.ok "$REM"
printf 'the host must never read this\n' >"$TMP/secret"
ln -s "$TMP/secret" "$SD/outbox/new/svc.link"
printf '{"type":"remedy"}\n' >"$TMP/svc-own"; ln "$TMP/svc-own" "$SD/outbox/new/svc.hard"
mkfifo "$SD/outbox/new/svc.fifo"
svc_msg svc.zz '{"type":"nope"}'
svc_bus "$SD/run/replies/svc.zz.reply" "$SKEY"
t service-remedy-from-the-mechanic-user-is-accepted "accepted|$SKEY|mechanic" \
  "$(q "SELECT verdict, box, roles FROM events WHERE kind='bus-message' AND msg_id='svc.ok'")"
t service-accepted-message-is-acked-into-cur yes "$([ -f "$SD/outbox/cur/svc.ok" ] && echo yes || echo no)"
t service-symlink-in-new-is-never-read 0 "$(q "SELECT COUNT(*) FROM events WHERE msg_id='svc.link' OR payload LIKE '%never read this%'")"
t service-hard-link-and-fifo-are-never-read 0 "$(q "SELECT COUNT(*) FROM events WHERE msg_id IN ('svc.hard','svc.fifo')")"
t service-what-it-refused-stays-in-new 3 "$(find "$SD/outbox/new" -mindepth 1 | n)"
t service-reply-lands-in-run-replies "svc.zz rejected" \
  "$(jq -r '"\(.re) \(.outcome)"' "$SD/run/replies/svc.zz.reply" 2>/dev/null)"
t service-reply-is-marked-delivered 1 "$(q "SELECT COUNT(*) FROM bus_replies WHERE box='$SKEY' AND name='svc.zz.reply' AND delivered_at IS NOT NULL")"
# Another role's stream (an injected sentinel's user, in the same box) is no
# mechanic, whatever it writes.
svc_msg svc.sent "$REM"
svc_bus "$SD/run/replies/svc.sent.reply" "hostbox/crew-svc-sentinel-host"
t service-remedy-from-another-role-user-is-rejected "rejected|hostbox/crew-svc-sentinel-host" \
  "$(q "SELECT verdict, box FROM events WHERE kind='bus-message' AND msg_id='svc.sent'")"
# A box's own stream never carries a remedy, even a box whose roster role is
# mechanic (today's mechanic box).
printf 'm1 claude mechanic\n' >>"$CONF/fleet.roster"
rid="$(post_as m1 remedy --repo acme/home --ref issue/7 --set action=restart --set target=b1 --body wedged)"
wait_bus m1 "$(duty_of m1)/inbox/new/$rid.reply" "from floor import remedy; remedy.register()"
t box-remedy-is-rejected-even-from-a-mechanic-box "rejected|'remedy' is taken only from a role service's own outbox, never from a box" \
  "$(q "SELECT verdict, reason FROM events WHERE msg_id='$rid'")"
# A file that is not the role's own is never sent: the watcher, loaded here
# with another uid as "the role", skips this user's message.
svc_msg svc.own '{"type":"nope"}'
t service-a-file-of-another-uid-is-never-read "None MSG" "$(python3 -I -c '
import importlib.util, io, os, sys
spec = importlib.util.spec_from_file_location("w", sys.argv[1]); w = importlib.util.module_from_spec(spec)
spec.loader.exec_module(w)
x = w.Watch(sys.argv[2], os.getuid(), out=io.StringIO())
mine = x.read_message("svc.own")
x.me = os.getuid() + 1
print(x.read_message("svc.own"), "MSG" if mine and mine[0] else "-")' "$SWATCH" "$SD")"
rm -f "$SD/outbox/new/svc.own"
# The watcher refuses a folder the role could change, and refuses to run as root.
chmod 0750 "$SD"
t service-watcher-refuses-a-folder-the-role-can-write 1 \
  "$(python3 -I "$SWATCH" --dir "$SD" --owner-uid "$(id -u)" </dev/null >/dev/null 2>&1; echo $?)"
chmod 0550 "$SD"
t service-watcher-refuses-a-folder-of-another-owner 1 \
  "$(python3 -I "$SWATCH" --dir "$SD" --owner-uid 0 </dev/null >/dev/null 2>&1; echo $?)"
if unshare -r true 2>/dev/null; then
  t service-watcher-refuses-to-run-as-root "1 1" \
    "$(unshare -r python3 -I "$SWATCH" --dir "$SD" --owner-uid 0 </dev/null 2>"$TMP/root.err" >/dev/null; echo "$? $(grep -c 'never as root' "$TMP/root.err")")"
else
  echo "SKIP service-watcher-refuses-to-run-as-root — no user namespace here"
fi
chmod -R u+w "$TMP/svc"

suite_finish
