#!/usr/bin/env python3
"""The release guard between ticks (#985), offline: GitHub is a local HTTP
server for the engine's conditional GET, and a function the test answers
for the watch.

Covered: the conditional GET (If-None-Match sent, a 304 keeps the ETag, a
200 brings the new one, GitHub unreachable raised); what the watch compares
(head, the `release` label, the base branch, a PR new to the list) and what
it ignores (other labels, a closed PR, the first list); the ETag sent only
over a list it holds; who is watched (no App, not driver=crew, refused,
the driver read cached, a failed read not cached); reasons logged once; a
repository leaving the registry forgotten; one repository's fault not
stopping the round; the asks landing on the floor's one Asks worker and
collapsing there; the loop and its off switch.
"""

import json
import os
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TMP = tempfile.mkdtemp(prefix="crew-releaseguard-test.")


class Fake(BaseHTTPRequestHandler):
    seen = []
    etag = '"v1"'
    body = [{"number": 1}]

    def do_GET(self):
        Fake.seen.append((self.path, self.headers.get("If-None-Match"), self.headers.get("Authorization")))
        if self.headers.get("If-None-Match") == Fake.etag:
            self.send_response(304)
            self.send_header("ETag", Fake.etag)
            self.end_headers()
            return
        raw = json.dumps(Fake.body).encode()
        self.send_response(200)
        self.send_header("ETag", Fake.etag)
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def log_message(self, *a):
        pass


HTTPD = ThreadingHTTPServer(("127.0.0.1", 0), Fake)
threading.Thread(target=HTTPD.serve_forever, daemon=True).start()

os.environ["CREW_ENGINE_DIR"] = os.path.join(TMP, "state", "engine")
os.environ["CREW_HOST_STATE_DIR"] = os.path.join(TMP, "state")
os.environ["CREW_MAINTAIN_DIR"] = os.path.join(TMP, "state", "maintain")
os.environ["CREW_CONFIG_DIR"] = os.path.join(TMP, "config")
os.environ["CREW_GITHUB_API"] = "http://127.0.0.1:%d" % HTTPD.server_address[1]
os.environ["CREW_FLEETS_DIR"] = os.path.join(TMP, "no-fleets")
os.environ["CREW_ETC_DIR"] = os.path.join(TMP, "etc")
os.makedirs(os.environ["CREW_CONFIG_DIR"])
for name in ("fleet.roster", "fleet.conf"):
    open(os.path.join(os.environ["CREW_CONFIG_DIR"], name), "w").close()

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "server"))
from floor import engine, maintain, releaseguard  # noqa: E402

failures = []
passed = 0


def t(name, want, got):
    global passed
    if want == got:
        passed += 1
        print("ok   releaseguard: " + name)
    else:
        failures.append(name)
        print("FAIL releaseguard: %s  — expected [%r] got [%r]" % (name, want, got))


HEAD, HEAD2 = "a" * 40, "b" * 40
TOK = {"token": "ghs_APP", "actor": "crew-engine[bot]", "lost": []}


def pr(n, head=HEAD, base="main", labels=()):
    return {"number": n, "head": {"sha": head}, "base": {"ref": base}, "labels": [{"name": x} for x in labels]}


class GitHub:
    """The watch's view of GitHub: one open-PR list per repository, its
    ETag moving whenever the list does."""

    def __init__(self):
        self.lists, self.calls, self.status, self.boom, self.n = {}, [], {}, set(), 0

    def set(self, repo, pulls):
        self.n += 1
        self.lists[repo] = (pulls, '"%d"' % self.n)

    def __call__(self, path, bearer, etag=None, timeout=None):
        repo = path.split("/")[2] + "/" + path.split("/")[3].split("?")[0]
        self.calls.append((repo, etag))
        if repo in self.boom:
            raise engine.EngineError("GitHub could not be reached (down)")
        if repo in self.status:
            return self.status[repo], {"message": "Not Found"}, None
        pulls, tag = self.lists[repo]
        if etag == tag:
            return 304, None, tag
        return 200, pulls, tag


def safe(fn):
    try:
        return fn()
    except Exception as e:  # a crash is a wrong answer, said as one
        return "CRASHED: %r" % e


def watch(gh, repos=("acme/site",), driver="crew", token=None, clock=None):
    asked, logs, reads = [], [], []

    def settings(repo, tok, deadline=None, ref=None):
        reads.append(repo)
        d = driver(repo) if callable(driver) else driver
        if isinstance(d, Exception):
            raise d
        return {"driver": d, "conf": "", "pin": "0.8.0"}
    w = releaseguard.Watch(repos=lambda: list(repos), ask=lambda r, n, why: asked.append((r, n, why)),
                           token=token or (lambda repo: TOK), get=gh, settings=settings,
                           clock=clock or (lambda: 1000.0), log=logs.append)
    return w, asked, logs, reads


def main():
    # --- the engine's conditional GET, against a real HTTP server --------------------------
    Fake.seen[:] = []
    st, js, tag = engine.get_if_changed("/repos/acme/site/pulls?state=open", "ghs_APP")
    t("get-a-first-read-is-a-200-with-its-etag", (200, [{"number": 1}], '"v1"'), (st, js, tag))
    t("get-a-first-read-sends-no-etag-and-the-app-token", (None, "Bearer ghs_APP"), Fake.seen[-1][1:])
    st, js, tag = engine.get_if_changed("/repos/acme/site/pulls?state=open", "ghs_APP", '"v1"')
    t("get-unchanged-is-a-304-keeping-the-etag", (304, None, '"v1"'), (st, js, tag))
    t("get-sends-if-none-match", '"v1"', Fake.seen[-1][1])
    Fake.etag, Fake.body = '"v2"', [{"number": 2}]
    t("get-changed-brings-the-new-list-and-etag", (200, [{"number": 2}], '"v2"'),
      engine.get_if_changed("/repos/acme/site/pulls?state=open", "ghs_APP", '"v1"'))
    saved = engine.API
    engine.API = "http://127.0.0.1:9"
    try:
        engine.get_if_changed("/x", "ghs_APP")
        t("get-unreachable-raises", "EngineError", "no error")
    except engine.EngineError as e:
        t("get-unreachable-raises", True, "could not be reached" in str(e))
    engine.API = saved

    # --- what the watch compares ------------------------------------------------------------
    snap = releaseguard.snapshot([pr(1, labels=("release", "state:ready")), pr(2, base="next"), {"number": "x"}, 7])
    t("snapshot-keeps-the-guard-facts", {1: (HEAD, "main", True), 2: (HEAD, "next", False)}, snap)
    t("snapshot-of-no-list", {}, releaseguard.snapshot({"message": "x"}))

    gh = GitHub()
    gh.set("acme/site", [pr(1), pr(2, labels=("release",)), pr(3)])
    w, asked, logs, _reads = watch(gh)
    t("poll-the-first-list-is-only-remembered", [], safe(lambda: w.poll("acme/site")))
    t("poll-the-first-list-sends-no-etag", ("acme/site", None), gh.calls[-1])
    logs[:] = []
    t("poll-unchanged-asks-nothing", [], w.poll("acme/site"))
    t("poll-a-304-logs-nothing-and-asks-nothing", ([], []), (logs, asked))
    t("poll-sends-the-held-etag", gh.lists["acme/site"][1], gh.calls[-1][1])

    gh.set("acme/site", [pr(1, head=HEAD2), pr(2), pr(3, labels=("release",)), pr(4)])
    t("poll-a-push-a-label-off-a-label-on-a-new-pr",
      [(1, "head moved to bbbbbbbbbbbb"), (2, "release label removed"), (3, "release label added"),
       (4, "opened or reopened")], w.poll("acme/site"))
    t("poll-asks-a-pass-for-each", [("acme/site", 1, "release guard: head moved to bbbbbbbbbbbb"),
                                   ("acme/site", 2, "release guard: release label removed"),
                                   ("acme/site", 3, "release guard: release label added"),
                                   ("acme/site", 4, "release guard: opened or reopened")], asked)

    asked[:] = []
    gh.set("acme/site", [pr(1, head=HEAD2, labels=("state:ready", "blocker:ci-red")), pr(2),
                         pr(3, labels=("release", "state:needs-human")), pr(4, base="next")])
    t("poll-other-labels-are-not-the-guard's", [(4, "retargeted to next")], w.poll("acme/site"))
    gh.set("acme/site", [pr(2)])
    t("poll-a-closed-pr-asks-nothing", [], w.poll("acme/site"))
    gh.set("acme/site", [pr(2), pr(3, labels=("release",))])
    t("poll-a-reopened-pr-is-new-again", [(3, "opened or reopened")], w.poll("acme/site"))
    gh.set("acme/site", [pr(2, head=HEAD2, labels=("release",))])
    t("poll-two-facts-at-once-one-ask", [(2, "head moved to bbbbbbbbbbbb, release label added")],
      w.poll("acme/site"))

    # GitHub's refusals and silence: said once, the held list kept.
    gh.status["acme/site"] = 404
    before = dict(w._seen)
    w.poll("acme/site")
    w.poll("acme/site")
    t("poll-an-unread-list-is-said-once", 1, sum("not read (404" in m for m in logs))
    t("poll-an-unread-list-keeps-the-held-one", before, w._seen)
    del gh.status["acme/site"]
    gh.boom.add("acme/site")
    t("poll-github-down-asks-nothing", [], w.poll("acme/site"))
    t("poll-github-down-is-said", True, any("could not be reached" in m for m in logs))
    gh.boom.clear()
    gh.set("acme/site", [pr(2, head=HEAD, labels=("release",))])
    t("poll-back-after-a-fault-compares-with-the-held-list", [(2, "head moved to aaaaaaaaaaaa")],
      w.poll("acme/site"))

    # --- a transient fault keeps the list: the change made meanwhile is still seen --------
    for name, fault in (("a-timed-out-settings-read", engine.EngineError("GitHub could not be reached (timed out)")),
                        ("a-503-settings-read", maintain.Unread("could not read .github/labels.conf (503: x)", 503)),
                        ("a-secondary-limit-403", maintain.Unread("could not read .github/labels.conf (403: x)", 403))):
        gh = GitHub()
        gh.set("acme/site", [pr(2, labels=("release",))])
        now, faults = [1000.0], {"next": None}

        def drv(repo):
            f, faults["next"] = faults["next"], None
            return f or "crew"
        w, asked, logs, reads = watch(gh, driver=drv, clock=lambda: now[0])
        w.poll("acme/site")
        gh.set("acme/site", [pr(2)])
        now[0] += releaseguard.DRIVER_TTL_S
        faults["next"] = fault
        t("transient-%s-asks-nothing-and-is-said" % name, ([], True),
          (safe(lambda: w.poll("acme/site")), any("not read this round" in m for m in logs)))
        t("transient-%s-still-asks-next-round" % name, [(2, "release label removed")], safe(lambda: w.poll("acme/site")))
        t("transient-%s-is-not-cached" % name, 3, len(reads))

    gh = GitHub()
    gh.set("acme/site", [pr(2, labels=("release",))])
    mint = {"fail": False}

    def remint(repo):
        if mint["fail"]:
            raise engine.EngineError("GitHub could not be reached (minting)")
        return TOK
    w, asked, logs, _ = watch(gh, token=remint)
    w.poll("acme/site")
    gh.set("acme/site", [pr(2)])
    mint["fail"] = True
    w.poll("acme/site")
    mint["fail"] = False
    t("transient-a-failed-token-mint-keeps-the-list", [(2, "release label removed")], safe(lambda: w.poll("acme/site")))

    # maintain.read_file says which refusals are GitHub's moment and which the repository's.
    saved = engine._request
    for st, body, want in ((503, {"message": "x"}, ("Unread", 503)), (403, {"message": "secondary rate limit"},
                                                                      ("Unread", 403)),
                           (200, {"type": "dir"}, ("Refused", None))):
        engine._request = lambda *a, st=st, body=body, **k: (st, body)
        try:
            maintain.read_file("acme/site", ".github/labels.conf", "ghs_APP")
            got = ("NOT REFUSED", None)
        except maintain.Refused as e:
            got = (type(e).__name__, getattr(e, "status", None))
        t("read-file-%s-is-%s" % (st if st != 200 else "not-a-file", want[0].lower()), want, got)
    engine._request = saved

    # --- who is watched ---------------------------------------------------------------------
    gh = GitHub()
    gh.set("acme/site", [pr(1)])
    w, asked, logs, _ = watch(gh, token=lambda repo: None)
    t("watch-no-app-reads-nothing", ([], []), (safe(lambda: w.poll("acme/site")), gh.calls))

    def no_install(repo):
        raise engine.EngineError("the engine's App is not installed on acme/site")
    w, asked, logs, _ = watch(gh, token=no_install)
    w.poll("acme/site")
    w.poll("acme/site")
    t("watch-no-installation-reads-nothing-and-says-so-once", ([], 1),
      (gh.calls, sum("not installed" in m for m in logs)))

    now = [1000.0]
    w, asked, logs, reads = watch(gh, driver="actions", clock=lambda: now[0])
    w.poll("acme/site")
    w.poll("acme/site")
    t("watch-driver-actions-is-not-polled", [], gh.calls)
    t("watch-driver-actions-is-said-once", 1, sum("driver=actions" in m for m in logs))
    t("watch-the-driver-read-is-cached", 1, len(reads))
    now[0] += releaseguard.DRIVER_TTL_S
    w.poll("acme/site")
    t("watch-the-driver-is-read-again-after-its-ttl", 2, len(reads))

    drivers = {"d": "crew"}
    now = [1000.0]
    w, asked, logs, reads = watch(gh, driver=lambda r: drivers["d"], clock=lambda: now[0])
    w.poll("acme/site")
    t("watch-driver-crew-is-polled", 1, len(gh.calls))
    drivers["d"] = "actions"
    now[0] += releaseguard.DRIVER_TTL_S
    w.poll("acme/site")
    t("watch-moving-off-crew-forgets-the-list", ({}, 1), (w._seen, len(gh.calls)))
    drivers["d"] = "crew"
    now[0] += releaseguard.DRIVER_TTL_S
    gh.set("acme/site", [pr(1), pr(9)])
    t("watch-back-on-crew-starts-from-a-fresh-list", [], w.poll("acme/site"))
    t("watch-back-on-crew-sends-no-stale-etag", None, gh.calls[-1][1])

    w, asked, logs, reads = watch(gh, driver=maintain.Refused("ceremony pin '0.7.9' is older than 0.8.0"))
    calls = len(gh.calls)
    w.poll("acme/site")
    t("watch-a-refused-repository-is-not-polled-and-says-why", (calls, True),
      (len(gh.calls), any("older than 0.8.0" in m for m in logs)))

    flaky = {"n": 0}

    def flaky_driver(repo):
        flaky["n"] += 1
        return engine.EngineError("GitHub could not be reached") if flaky["n"] == 1 else "crew"
    w, asked, logs, reads = watch(gh, driver=flaky_driver)
    calls = len(gh.calls)
    w.poll("acme/site")
    w.poll("acme/site")
    t("watch-a-failed-driver-read-is-not-cached", (2, calls + 1), (len(reads), len(gh.calls)))

    # --- the round --------------------------------------------------------------------------
    gh = GitHub()
    gh.set("acme/site", [pr(1)])
    gh.set("acme/docs", [pr(5)])
    repos = ["acme/site", "acme/docs", "not a repo", ""]
    w, asked, logs, _ = watch(gh, repos=repos)
    w.round()
    t("round-polls-every-registry-repository", ["acme/site", "acme/docs"], [c[0] for c in gh.calls])
    repos.remove("acme/docs")
    w.round()
    t("round-forgets-a-repository-off-the-registry", ["acme/site"], sorted(w._seen))

    def boom(repo):
        if repo == "acme/site":
            raise RuntimeError("bad")
        return TOK
    repos.insert(0, "acme/docs")
    w, asked, logs, _ = watch(gh, repos=repos, token=boom)
    calls = len(gh.calls)
    t("round-one-fault-is-not-raised", None, safe(w.round))
    t("round-one-fault-does-not-stop-the-rest", (["acme/docs"], True),
      ([c[0] for c in gh.calls[calls:]], any("the watch failed — RuntimeError" in m for m in logs)))

    def no_registry():
        raise OSError("gone")
    w._repos = no_registry
    w.round()
    t("round-an-unread-registry-is-said", True, any("registry could not be read" in m for m in logs))

    # --- onto the floor's one Asks worker ---------------------------------------------------
    ran, gate = [], threading.Event()

    def run_item(repo, kind, n):
        gate.wait(5)
        ran.append((repo, kind, n))
        return "ran"
    asks = maintain.Asks(repos=lambda: ["acme/site"], run_item=run_item, log=lambda m: None)
    gh = GitHub()
    gh.set("acme/site", [pr(1), pr(2)])
    w = releaseguard.Watch(repos=lambda: ["acme/site"], ask=lambda r, n, why: asks.ask(r, "pr", n, why),
                           token=lambda repo: TOK, get=gh,
                           settings=lambda repo, tok, deadline=None, ref=None: {"driver": "crew"},
                           log=lambda m: None)
    w.round()
    asks.ask("acme/site", "pr", 9, "hold the worker")
    gh.set("acme/site", [pr(1, head=HEAD2), pr(2)])
    w.round()
    gh.set("acme/site", [pr(1, head=HEAD), pr(2)])
    w.round()
    gate.set()
    asks.drain(10)
    t("asks-land-on-the-worker-and-collapse-while-queued", [("acme/site", "pr", 9), ("acme/site", "pr", 1)], ran)

    # Outbox asks first: a box waits on each, and the watch's are the engine's own.
    ran[:], gate = [], threading.Event()
    asks = maintain.Asks(repos=lambda: ["acme/site"], run_item=run_item, log=lambda m: None)
    asks.ask("acme/site", "pr", 50, "hold the worker")
    for n in (1, 2):
        asks.ask("acme/site", "pr", n, "release guard", low=True)
    asks.ask("acme/site", "pr", 3, "outbox")
    asks.ask("acme/site", "pr", 2, "outbox, for an item the watch already queued")
    asks.ask("acme/site", "pr", 3, "release guard, for an item an outbox ask holds", low=True)
    asks.submit(("rerun", "b1", "m1"), lambda: ran.append("rerun") or "x", "a rerun")
    t("asks-pending-counts-both-queues", 5, asks.pending())
    gate.set()
    asks.drain(10)
    t("asks-outbox-first-promoted-and-collapsed",
      [("acme/site", "pr", 50), ("acme/site", "pr", 3), ("acme/site", "pr", 2), "rerun", ("acme/site", "pr", 1)], ran)
    asks = maintain.Asks(repos=lambda: ["acme/site"], run_item=run_item, log=lambda m: None)
    asks._started = True          # no worker: the ask stays queued
    asks.ask("acme/site", "pr", 7, "release guard", low=True)
    began = time.time()
    t("asks-drain-waits-for-the-watch's-asks-too", (False, 1, True),
      (asks.drain(0.3), asks.pending(), time.time() - began >= 0.25))

    class Rec:
        def __init__(self):
            self.calls = []

        def ask(self, *a, **k):
            self.calls.append((a, k))
    saved, maintain._ASKS = maintain._ASKS, Rec()
    gh = GitHub()
    gh.set("acme/site", [pr(1)])
    w = releaseguard.Watch(repos=lambda: ["acme/site"], token=lambda repo: TOK, get=gh,
                           settings=lambda repo, tok, deadline=None, ref=None: {"driver": "crew"}, log=lambda m: None)
    w.round()
    gh.set("acme/site", [pr(1, head=HEAD2)])
    w.round()
    t("watch-asks-go-to-the-floor's-asks-as-low", [(("acme/site", "pr", 1, "release guard: head moved to bbbbbbbbbbbb"),
                                                     {"low": True})], maintain._ASKS.calls)
    maintain._ASKS = saved

    # --- the loop and its switch ------------------------------------------------------------
    stop, rounds = threading.Event(), []
    w = releaseguard.Watch(repos=lambda: rounds.append(1) or stop.set() or [], log=lambda m: None)
    th = threading.Thread(target=lambda: w.loop(interval=30, stop=stop))
    th.start()
    th.join(5)
    t("loop-runs-a-round-and-stops", (1, False), (len(rounds), th.is_alive()))

    def bad_log(m):
        raise OSError("the floor log is gone")
    stop, rounds = threading.Event(), []

    def bad_repos():
        rounds.append(1)
        if len(rounds) >= 3:
            stop.set()
        raise RuntimeError("registry")
    w = releaseguard.Watch(repos=bad_repos, log=bad_log)
    th = threading.Thread(target=lambda: w.loop(interval=0.01, stop=stop))
    th.start()
    th.join(5)
    t("loop-survives-a-raising-logger", (3, False), (len(rounds), th.is_alive()))
    saved = releaseguard.WATCH_S
    releaseguard.WATCH_S = 0
    t("start-off-when-watch-s-is-0", None, releaseguard.Watch(repos=lambda: []).start())
    releaseguard.WATCH_S = saved
    t("watch-s-defaults-to-30", 30, releaseguard.WATCH_S)


if __name__ == "__main__":
    try:
        main()
    finally:
        HTTPD.shutdown()
        import shutil
        shutil.rmtree(TMP, ignore_errors=True)
    print("releaseguard: passed %d, failed %d" % (passed, len(failures)))
    sys.exit(1 if failures else 0)
