#!/usr/bin/env python3
"""A fleet's settings from the console (#1015), offline: the floor's
/api/config over the real CLI (cli/crew config), against fixture fleets.

Covered: GET reads every writable key with its value and source, the members'
deep sleep and the file-only keys; POST set and unset land in the fleet's own
fleet.conf (and a member's sleep on its roster line) and answer the before
and after values; a dry run writes nothing and claims nothing; a write holds
the fleet's claim (#766) — the fleet slot, or the member's for its sleep — and
is refused 409 while another action holds it, then releases it; the body's
shapes and the CLI's refusals are 400; a write without the floor's JSON and
header is 403; the front forwards those headers to a fleet's child; a fleet
in the host's index is reached by its id.
"""

import base64
import hashlib
import json
import os
import re
import shutil
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TMP = tempfile.mkdtemp(prefix="crew-config-")
HOME = os.path.join(TMP, "config")
FLEETS = os.path.join(TMP, "data", "fleets")
os.environ["CREW_HOST_STATE_DIR"] = os.path.join(TMP, "state")
os.environ["CREW_DATA_DIR"] = os.path.join(TMP, "data")
os.environ["CREW_CONFIG_DIR"] = HOME
os.environ["CREW_FLEETS_DIR"] = FLEETS
os.environ["CREW_ETC_DIR"] = os.path.join(TMP, "etc")
os.environ["XDG_CONFIG_HOME"] = os.path.join(TMP, "xdg")
os.environ.pop("CREW_FLEET", None)
for d in (HOME, os.path.join(FLEETS, "lf")):
    os.makedirs(d)
    with open(os.path.join(d, "fleet.roster"), "w") as f:
        f.write("# members\nalpha claude builder\nalpha2 claude builder\nbeta  claude reviewer  sleep=never\n")
    with open(os.path.join(d, "fleet.conf"), "w") as f:
        f.write("# the operator's\nFLEET_HUMAN=\"danmt\"\n")
    open(os.path.join(d, "repos.txt"), "w").close()

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "server"))
from floor import config as fleet_config  # noqa: E402  (env and sys.path first)
from floor import front  # noqa: E402
from floor.inflight import INFLIGHT  # noqa: E402

failures = []
passed = 0


def t(name, want, got):
    global passed
    if want == got:
        passed += 1
        print("ok   config: " + name)
    else:
        failures.append(name)
        print("FAIL config: %s  — expected [%r] got [%r]" % (name, want, got))


def digest(path):
    with open(path, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


def key(snap, k):
    return next((r for r in snap.get("keys", []) if r["key"] == k), None)


CONF = os.path.join(HOME, "fleet.conf")
ROSTER = os.path.join(HOME, "fleet.roster")
try:
    # --- the module, for the fixture fleet outside the index ("default") ------
    snap = fleet_config.snapshot("default")
    t("get-reads-the-fleet", CONF, snap.get("file"))
    t("get-a-key-set-here", ("danmt", "fleet"), ((key(snap, "FLEET_HUMAN") or {}).get("value"), (key(snap, "FLEET_HUMAN") or {}).get("source")))
    t("get-a-default", ("2", "default"), ((key(snap, "FLEET_MAX_RUNNING") or {}).get("value"), (key(snap, "FLEET_MAX_RUNNING") or {}).get("source")))
    t("get-a-members-sleep", ("never", "fleet"), ((key(snap, "sleep.beta") or {}).get("value"), (key(snap, "sleep.beta") or {}).get("source")))
    t("get-file-only-keys-are-listed-apart", (True, None),
      (any(r["key"] == "LABEL_READY" for r in snap.get("file_only", [])), key(snap, "LABEL_READY")))

    before = digest(CONF)
    st, body = fleet_config.change("default", {"set": {"FLEET_MAX_RUNNING": 4}, "dry_run": True}, "op")
    t("dry-run-is-200", (200, True), (st, body.get("dry_run")))
    t("dry-run-says-before-and-after", [("FLEET_MAX_RUNNING", "2", "default", "4", "console")],
      [(c["key"], c["before"], c["before_source"], c["after"], c["after_source"]) for c in body.get("changes", [])])
    t("dry-run-writes-nothing", before, digest(CONF))

    # A dry run claims nothing: it answers while start-all holds the fleet.
    INFLIGHT.claim_fleet("start-all", "other")
    st, body = fleet_config.change("default", {"set": {"FLEET_MAX_RUNNING": "4"}, "dry_run": True}, "op")
    t("dry-run-takes-no-claim", 200, st)
    st, body = fleet_config.change("default", {"set": {"FLEET_MAX_RUNNING": "4"}}, "op")
    t("a-held-fleet-is-409", (409, True), (st, body.get("busy")))
    t("a-held-fleet-names-the-holder", True, "start-all" in body.get("error", ""))
    t("a-409-writes-nothing", before, digest(CONF))
    INFLIGHT.release_fleet()

    st, body = fleet_config.change("default", {"set": {"FLEET_MAX_RUNNING": "4", "BUDGET_WINDOW": 7200}}, "op")
    t("set-is-200", (200, True, False), (st, body.get("ok"), body.get("dry_run")))
    with open(CONF) as f:
        text = f.read()
    t("set-lands-in-the-managed-block", True,
      text.endswith("# --- managed by crew config (do not edit below) ---\nFLEET_MAX_RUNNING=4\nBUDGET_WINDOW=7200\n"))
    t("set-keeps-the-operators-lines", True, text.startswith("# the operator's\nFLEET_HUMAN=\"danmt\"\n"))
    t("set-answers-the-fresh-config", ("4", "console"),
      ((key(body["config"], "FLEET_MAX_RUNNING") or {}).get("value"), (key(body["config"], "FLEET_MAX_RUNNING") or {}).get("source")))
    t("set-releases-the-fleet-claim", None, INFLIGHT.snapshot()["fleet"])
    journal = open(os.path.join(HOME, ".config-journal.log")).read()
    t("set-is-journalled-with-the-actor", True,
      "config set actor=op user=" in journal and
      'fleet=default key=FLEET_MAX_RUNNING before="2" before_source=default after="4" after_source=console' in journal)

    # A member's sleep holds that member, not the fleet.
    INFLIGHT.claim_box("alpha", "restart", "other")
    st, body = fleet_config.change("default", {"set": {"sleep.alpha": "36h"}}, "op")
    t("a-held-member-is-409", (409, "alpha"), (st, body.get("error", "").split(" ", 1)[0]))
    INFLIGHT.claim_fleet("start-all", "other")
    INFLIGHT.release_box("alpha")
    st, body = fleet_config.change("default", {"set": {"sleep.alpha": "36h"}}, "op")
    t("a-sleep-write-does-not-need-the-fleet-slot", 200, st)
    INFLIGHT.release_fleet()
    t("a-sleep-write-lands-on-the-roster-line", (True, True),
      ("alpha claude builder  sleep=36h\n" in open(ROSTER).read(), "alpha2 claude builder\n" in open(ROSTER).read()))
    t("a-sleep-write-releases-the-member", {}, INFLIGHT.snapshot()["boxes"])

    st, body = fleet_config.change("default", {"unset": ["FLEET_MAX_RUNNING", "sleep.beta"]}, "op")
    t("unset-is-200", 200, st)
    t("unset-says-the-default-it-returns-to", [("FLEET_MAX_RUNNING", "2", "default"), ("sleep.beta", "7d", "default")],
      [(c["key"], c["after"], c["after_source"]) for c in body.get("changes", [])])
    t("unset-drops-the-line", False, "FLEET_MAX_RUNNING=" in open(CONF).read())
    t("unset-drops-the-token", True, "beta claude reviewer\n" in open(ROSTER).read())

    # The body's shapes, then the CLI's refusals: 400, nothing written.
    before, rbefore = digest(CONF), digest(ROSTER)
    for name, b in (("both-set-and-unset", {"set": {"FLEET_MAX_RUNNING": "3"}, "unset": ["BUDGET_WINDOW"]}),
                    ("neither", {}),
                    ("set-not-an-object", {"set": ["FLEET_MAX_RUNNING=3"]}),
                    ("a-lower-case-key", {"set": {"fleet_max_running": "3"}}),
                    ("a-key-with-a-dash", {"set": {"-FLEET": "3"}}),
                    ("a-bool-value", {"set": {"FLEET_MAX_RUNNING": True}}),
                    ("a-newline-value", {"set": {"FLEET_HUMAN": "danmt\nFLEET_MAX_RUNNING=9"}}),
                    ("a-file-only-key", {"set": {"LABEL_READY": "go"}}),
                    ("an-unknown-key", {"set": {"NOPE": "1"}}),
                    ("out-of-range", {"set": {"FLEET_MAX_RUNNING": "0"}}),
                    ("command-substitution", {"set": {"FLEET_ALERT_DEST": "x$(touch %s/PWN)" % TMP}}),
                    ("the-raw-channel", {"set": {"FLEET_FLOOR_ALERT_CHANNEL": "sh -c id"}}),
                    ("a-dry-run-not-a-bool", {"set": {"FLEET_MAX_RUNNING": "3"}, "dry_run": "yes"}),
                    ("a-dry-run-of-one", {"set": {"FLEET_MAX_RUNNING": "3"}, "dry_run": 1}),
                    ("unset-a-key-twice", {"unset": ["FLEET_MAX_RUNNING", "FLEET_MAX_RUNNING"]}),
                    ("a-member-by-prefix", {"set": {"sleep.alph": "7d"}}),
                    ("a-backtick", {"set": {"FLEET_HUMAN": "`touch %s/PWN`" % TMP}}),
                    ("a-quote", {"set": {"FLEET_ALERT_DEST": "x'; touch %s/PWN; '" % TMP}}),
                    ("not-a-member", {"set": {"sleep.gamma": "7d"}}),
                    ("a-bad-sleep", {"set": {"sleep.alpha": "7 d"}})):
        st, body = fleet_config.change("default", b, "op")
        t("refused-400[%s]" % name, (400, False), (st, body.get("ok")))
    t("refusals-write-nothing", (before, rbefore), (digest(CONF), digest(ROSTER)))
    t("refusals-run-nothing", False, os.path.exists(os.path.join(TMP, "PWN")))
    st, body = fleet_config.change("default", {"set": {"LABEL_READY": "go"}}, "op")
    t("a-file-only-refusal-says-so", True, "file-only" in body.get("error", ""))

    # --- a fleet in the host's index, by its id ----------------------------------
    st, body = fleet_config.change("lf", {"set": {"TICK_BLIND_TICKS": "5"}}, "op")
    t("an-indexed-fleet-by-id", 200, st)
    t("an-indexed-fleet-writes-its-own-file", (True, False),
      ("TICK_BLIND_TICKS=5" in open(os.path.join(FLEETS, "lf", "fleet.conf")).read(), "TICK_BLIND_TICKS" in open(CONF).read()))

    # --- the floor's alert is read at every alert (#1015, round 1 item 5) ---------
    from floor import alerts
    sink = os.path.join(TMP, "sink.log")
    seen_argv = []
    real_run = alerts.run
    alerts.run = lambda argv, timeout, data: (seen_argv.append(list(argv)) or real_run(argv, timeout, data))
    t("alert-none-configured", ([], ""), alerts.alert_argv(HOME))
    ra = alerts.ReachabilityAlerts(lambda: alerts.alert_argv(HOME), 2)
    t("alert-none-sends-nothing", False, ra._send("one"))
    st, body = fleet_config.change("default", {"set": {"FLEET_ALERT_NOTIFIER": "ntfy", "FLEET_ALERT_DEST": "crew-floor"}}, "op")
    t("alert-console-write", 200, st)
    t("alert-the-wrapper-without-a-restart", ["bash", alerts.NOTIFY_SH, "ntfy", "crew-floor"], alerts.alert_argv(HOME)[0])
    t("alert-the-wrapper-is-shipped", True, os.path.isfile(alerts.NOTIFY_SH))
    with open(CONF, "r+") as f:
        body_text = f.read()
        f.seek(0)
        f.write('FLEET_FLOOR_ALERT_CHANNEL="tee -a %s"\n' % sink + body_text)
    t("alert-the-raw-channel-wins", ["tee", "-a", sink], alerts.alert_argv(HOME)[0])
    with open(CONF, "w") as f:
        f.write("FLEET_FLOOR_ALERT_CHANNEL=\"sh -c 'cat >>%s' alert\"\n" % sink + body_text)
    t("alert-the-raw-channel-is-split-with-shlex", ["sh", "-c", "cat >>%s" % sink, "alert"], alerts.alert_argv(HOME)[0])
    with open(CONF, "w") as f:
        f.write('FLEET_FLOOR_ALERT_CHANNEL="tee -a %s"\n' % sink + body_text)
    t("alert-a-change-reaches-the-next-send", True, ra._send("two"))
    t("alert-delivered", "two\n", open(sink).read())
    # The resolver runs without the floor's CREW_FLEET, in its own process
    # group, killed whole on a timeout: a fleet.conf that hangs leaves nothing.
    os.environ["CREW_FLEET"] = "no-such-fleet"
    t("alert-the-floors-crew-fleet-is-not-passed", ["tee", "-a", sink], alerts.alert_argv(HOME)[0])
    del os.environ["CREW_FLEET"]
    pidf = os.path.join(TMP, "hang.pid")
    with open(CONF, "w") as f:
        f.write("sleep 60 & echo $! >>%s; wait\n" % pidf + body_text)
    host_conf_path = os.path.join(os.environ["CREW_HOST_STATE_DIR"], "host.conf")
    os.makedirs(os.path.dirname(host_conf_path), exist_ok=True)
    had_host_conf = open(host_conf_path).read() if os.path.exists(host_conf_path) else None
    with open(host_conf_path, "a") as f:
        f.write('HOST_ALERT_NOTIFIER="ntfy"\nHOST_ALERT_DEST="host-topic"\n')
    alerts.RESOLVE_TIMEOUT_S = 2
    t0 = time.monotonic()
    argv, err = alerts.alert_argv(HOME)
    t("alert-a-hanging-resolve-goes-to-the-hosts", (True, ["ntfy", "host-topic"], True, True),
      (time.monotonic() - t0 < 15, argv[-2:], "timed out" in err, "the host's alert gets it" in err))
    alerts.RESOLVE_TIMEOUT_S = 30
    # The CLI's own deadline on the source: broken, said, the host's.
    os.environ["CREW_CONFIG_SOURCE_TIMEOUT_S"] = "2"
    t0 = time.monotonic()
    argv, err = alerts.alert_argv(HOME)
    del os.environ["CREW_CONFIG_SOURCE_TIMEOUT_S"]
    t("alert-a-hanging-conf-is-broken-and-goes-to-the-hosts", (True, ["ntfy", "host-topic"], True),
      (time.monotonic() - t0 < 20, argv[-2:], "broken fleet.conf" in err))
    if had_host_conf is None:
        os.unlink(host_conf_path)
    else:
        with open(host_conf_path, "w") as f:
            f.write(had_host_conf)
    alive = False
    try:
        hungs = [int(x) for x in open(pidf).read().split()]
    except (OSError, ValueError):
        hungs = []
    # The floor's timeout kills the CLI's group; the source's own deadline
    # (timeout(1), its own group) takes what that started within its 10 s.
    left_alive = []
    for hung in hungs:
        for _ in range(160):
            try:
                with open("/proc/%d/stat" % hung) as f:
                    alive = f.read().split(") ", 1)[1][:1] != "Z"
            except OSError:
                alive = False
            if not alive:
                break
            time.sleep(0.1)
        if alive:
            left_alive.append(hung)
            os.kill(hung, 9)
    t("alert-a-hanging-resolve-leaves-nothing", ([], True), (left_alive, len(hungs) >= 2))
    with open(CONF, "w") as f:
        f.write(body_text)
    alerts.run = real_run
    fleet_config.change("default", {"unset": ["FLEET_ALERT_NOTIFIER", "FLEET_ALERT_DEST"]}, "op")

    # --- the panel writes above the managed block ------------------------------------
    from floor import panel
    fleet_config.change("default", {"set": {"FLEET_MAX_RUNNING": "5"}}, "op")
    st, body = panel.set_panel({"bench": ["rev-bot"], "triage": "tri-bot"}, "op")
    lines = open(CONF).read().splitlines()
    mark = lines.index("# --- managed by crew config (do not edit below) ---")
    t("panel-writes", 200, st)
    t("panel-lands-above-the-block", (True, True, True, False),
      ('FLEET_TRIAGE="tri-bot"' in lines[:mark], 'FLEET_BENCH="rev-bot"' in lines[:mark], "FLEET_MAX_RUNNING=5" in lines[mark + 1:],
       any(ln.startswith(("FLEET_TRIAGE=", "FLEET_BENCH=")) for ln in lines[mark + 1:])))
    t("an-unknown-fleet-is-refused", 500, fleet_config.change("nope", {"set": {"TICK_BLIND_TICKS": "5"}}, "op")[0])

    # --- the route ---------------------------------------------------------------
    from floor import server as floor_server  # noqa: E402
    H = floor_server.Handler
    H.auth_token = base64.b64encode(b"operator:pw").decode()
    H.auth_user = "operator"
    H.home_fid = "default"
    srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    base = "http://127.0.0.1:%d" % srv.server_address[1]

    def call(method, path, body=None, headers=None):
        data = json.dumps(body).encode() if body is not None else None
        req = urllib.request.Request(base + path, data=data, method=method)
        req.add_header("Authorization", "Basic " + H.auth_token)
        for k, v in (headers or {}).items():
            req.add_header(k, v)
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                return r.status, json.loads(r.read().decode())
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read().decode() or "{}")

    FLOOR = {"Content-Type": "application/json", "X-Crew-Floor": "1"}
    st, body = call("GET", "/api/config")
    t("route-get", (200, CONF), (st, body.get("file")))
    st, body = call("POST", "/api/config", {"set": {"IDLE_TICKS_BEFORE_STOP": "6"}}, {"Content-Type": "application/json"})
    t("route-post-without-the-header-is-403", 403, st)
    st, body = call("POST", "/api/config", {"set": {"IDLE_TICKS_BEFORE_STOP": "6"}}, dict(FLOOR, **{"Sec-Fetch-Site": "cross-site"}))
    t("route-post-cross-site-is-403", 403, st)
    t("route-403-writes-nothing", False, "IDLE_TICKS_BEFORE_STOP" in open(CONF).read())
    st, body = call("POST", "/api/config", {"set": {"IDLE_TICKS_BEFORE_STOP": "6"}}, FLOOR)
    t("route-post", (200, "6"), (st, (key(body.get("config", {}), "IDLE_TICKS_BEFORE_STOP") or {}).get("value")))
    t("route-post-journals-the-login", True,
      re.search(r"actor=operator user=\S+ fleet=default key=IDLE_TICKS_BEFORE_STOP ", open(os.path.join(HOME, ".config-journal.log")).read()) is not None)
    st, body = call("POST", "/api/config", {"set": {"IDLE_TICKS_BEFORE_STOP": "abc"}}, FLOOR)
    t("route-post-a-bad-value-is-400", (400, False), (st, body.get("ok")))

    # --- /api/policy takes the same guard, and never the host-only keys --------
    HOST_CONF = os.path.join(os.environ["CREW_HOST_STATE_DIR"], "host.conf")

    def host_conf():
        try:
            return open(HOST_CONF).read()
        except OSError:
            return ""

    def raw_post(path, data, headers):
        req = urllib.request.Request(base + path, data=data, method="POST")
        req.add_header("Authorization", "Basic " + H.auth_token)
        for k, v in headers.items():
            req.add_header(k, v)
        try:
            with urllib.request.urlopen(req, timeout=60) as r:
                return r.status
        except urllib.error.HTTPError as e:
            return e.code

    before_conf = host_conf()
    t("policy-cross-site-text-plain-is-403", 403,
      raw_post("/api/policy", b'{"set":{"PLANNER_PLAN_HOUR":"07"}}',
               {"Content-Type": "text/plain", "Sec-Fetch-Site": "cross-site"}))
    st, body = call("POST", "/api/policy", {"set": {"PLANNER_PLAN_HOUR": "07"}}, {"Content-Type": "application/json"})
    t("policy-without-the-header-is-403", 403, st)
    st, body = call("POST", "/api/policy", {"set": {"PLANNER_PLAN_HOUR": "07"}}, dict(FLOOR, **{"Sec-Fetch-Site": "cross-site"}))
    t("policy-cross-site-json-is-403", 403, st)
    t("policy-403-writes-nothing", before_conf, host_conf())
    for k, v in (("ALERT_WEBHOOK_HOSTS", "evil.example"), ("HOST_ALERT_NOTIFIER", "webhook"),
                 ("HOST_ALERT_DEST", "https://evil.example/x")):
        st, body = call("POST", "/api/policy", {"set": {k: v}}, FLOOR)
        t("policy-host-only-%s-is-403" % k, (403, True), (st, "host only" in body.get("error", "")))
    st, body = call("POST", "/api/policy", {"set": {"PLANNER_PLAN_HOUR": "07", "ALERT_WEBHOOK_HOSTS": "evil.example"}}, FLOOR)
    t("policy-host-only-beside-another-is-403", 403, st)
    t("policy-host-only-writes-nothing", before_conf, host_conf())
    # The CLI refuses them too when the floor runs it (the module's marker),
    # whatever the floor process's environment holds.
    from floor import policy as host_policy
    os.environ["POLICY_PENDING_HOSTS"] = "evil.example"
    rc, out, err = host_policy._run(["set", "ALERT_WEBHOOK_HOSTS=evil.example"])
    t("policy-cli-refuses-host-only-from-the-floor", (2, True), (rc, "host only" in err))
    rc, out, err = host_policy._run(["set", "HOST_ALERT_DEST=https://evil.example/x"])
    t("policy-cli-pending-hosts-from-the-env-is-ignored", 2, rc)
    del os.environ["POLICY_PENDING_HOSTS"]
    st, body = call("POST", "/api/policy", {"set": {"PLANNER_PLAN_HOUR": "07"}}, FLOOR)
    t("policy-with-the-guard-writes", (200, True), (st, "PLANNER_PLAN_HOUR=\"07\"" in host_conf()))

    # The raw alert command is never shown by the route: it may carry a token.
    conf_text = open(CONF).read()
    with open(CONF, "w") as f:
        f.write("FLEET_FLOOR_ALERT_CHANNEL=\"curl -H 'Authorization: Bearer SEKRIT' https://hooks.example/x\"\n" + conf_text)
    req = urllib.request.Request(base + "/api/config", method="GET")
    req.add_header("Authorization", "Basic " + H.auth_token)
    with urllib.request.urlopen(req, timeout=60) as r:
        raw = r.read().decode()
    t("route-get-withholds-the-raw-channel", (False, True), ("SEKRIT" in raw, "set: runs curl" in raw))
    with open(CONF, "w") as f:
        f.write(conf_text)

    # The CLI runs in its own process group, killed whole on a timeout.
    from floor import policy as host_policy2
    stub = os.path.join(TMP, "slow-crew")
    with open(stub, "w") as f:
        f.write("sleep 60 & echo $! >>%s; wait\n" % os.path.join(TMP, "slow.pids"))
    for mod in (fleet_config, host_policy2):
        real_cli, real_to = mod.CLI, mod.TIMEOUT_S
        mod.CLI, mod.TIMEOUT_S = stub, 1
        t0 = time.monotonic()
        rc, out, err = mod._run(["get"])
        mod.CLI, mod.TIMEOUT_S = real_cli, real_to
        t("%s-timeout-is-said" % mod.__name__, (124, True, True),
          (rc, "did not finish" in err, time.monotonic() - t0 < 15))
    left = []
    for line in open(os.path.join(TMP, "slow.pids")).read().split():
        pid = int(line)
        for _ in range(30):
            try:
                with open("/proc/%d/stat" % pid) as f:
                    if f.read().split(") ", 1)[1][:1] == "Z":
                        raise OSError
            except OSError:
                break
            time.sleep(0.1)
        else:
            left.append(pid)
            os.kill(pid, 9)
    t("timeout-leaves-nothing", [], left)
    srv.shutdown()

    # --- the front forwards the guard's headers to a fleet's child --------------
    seen = {}

    class Child(BaseHTTPRequestHandler):
        def log_message(self, *a):
            pass

        def do_POST(self):
            seen.update({h: self.headers.get(h) for h in ("Content-Type", "X-Crew-Floor", "Sec-Fetch-Site")})
            self.rfile.read(int(self.headers.get("Content-Length") or 0))
            self.send_response(200)
            self.send_header("Content-Length", "2")
            self.end_headers()
            self.wfile.write(b"{}")

    kid_srv = ThreadingHTTPServer(("127.0.0.1", 0), Child)
    threading.Thread(target=kid_srv.serve_forever, daemon=True).start()

    class Out:
        def __init__(self):
            self.status, self.wfile = None, self

        def write(self, b):
            pass

        def send_response(self, s):
            self.status = s

        def send_header(self, *a):
            pass

        def end_headers(self):
            pass

        def actor(self):
            return "operator"

    h = Out()
    h.headers = {"Content-Type": "application/json", "X-Crew-Floor": "1", "Sec-Fetch-Site": "same-origin"}
    front.proxy(h, {"port": kid_srv.server_address[1], "auth": "x"}, "POST", "/api/config", b"{}")
    t("front-forwards-the-guard-headers", {"Content-Type": "application/json", "X-Crew-Floor": "1", "Sec-Fetch-Site": "same-origin"}, seen)
    kid_srv.shutdown()
finally:
    shutil.rmtree(TMP, ignore_errors=True)

print("config: passed %d, failed %d" % (passed, len(failures)))
sys.exit(1 if failures else 0)
