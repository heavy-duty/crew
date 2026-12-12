#!/usr/bin/env python3
"""The bus type `merge-approved` (#985), offline: GitHub is a function the
test answers, and the pinned ceremony's bin/ceremony-merge-gate is a stub
that records how it was run and answers in ceremony 0.8.0's contract (exit
0 merge, 1 refuse, 2 no verdict; --format json).

Covered: the registry (maintainers only, every field); reading the ask (a
full head SHA); what the engine refuses before the gate (no App, contents
not writable, not driver=crew, no gate in the pinned ceremony); the gate run
as the App with the default branch's labels.conf and the sender's login
from the host's pool; the press (the gate's method, the judged head as the
merge API's sha) and nothing pressed on a refusal, no verdict, an unknown
method or a moved head; GitHub's refusals said; the repository's maintain
lock; the sender's hourly limit; the outcome recorded once with its reply;
the accept hook (queued on the engine's one worker, never also a pass, a
pass after a merge); and a restart, which re-queues every unanswered ask.
"""

import base64
import fcntl
import json
import os
import re
import shutil
import sys
import tempfile
import threading
import time

TMP = tempfile.mkdtemp(prefix="crew-merge-test.")
os.environ["CREW_ENGINE_DIR"] = os.path.join(TMP, "state", "engine")
os.environ["CREW_HOST_STATE_DIR"] = os.path.join(TMP, "state")
os.environ["CREW_MAINTAIN_DIR"] = os.path.join(TMP, "state", "maintain")
os.environ["CREW_CONFIG_DIR"] = os.path.join(TMP, "config")
os.environ["CREW_FLEETS_DIR"] = os.path.join(TMP, "no-fleets")
os.environ["CREW_ETC_DIR"] = os.path.join(TMP, "etc")
os.environ["CREW_FLOOR_STORE"] = os.path.join(TMP, "fleet.sqlite")
os.environ["CREW_GITHUB_API"] = "http://127.0.0.1:9"
os.environ["GITHUB_WORKFLOW"] = "ci"
os.environ["GITHUB_TOKEN"] = "ghp_AMBIENT"
os.makedirs(os.environ["CREW_CONFIG_DIR"])
for name in ("fleet.roster", "fleet.conf"):
    open(os.path.join(os.environ["CREW_CONFIG_DIR"], name), "w").close()
with open(os.path.join(os.environ["CREW_CONFIG_DIR"], "fleet.conf"), "w") as f:
    f.write("FLEET_REPO=acme/site\n")

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "server"))
from floor import bus, maintain, merge, store  # noqa: E402

failures = []
passed = 0


def t(name, want, got):
    global passed
    if want == got:
        passed += 1
        print("ok   merge: " + name)
    else:
        failures.append(name)
        print("FAIL merge: %s  — expected [%r] got [%r]" % (name, want, got))


HEAD = "a" * 40
OTHER = "b" * 40
REPOS = ["acme/site"]
CER = os.path.join(TMP, "ceremony")
LOG = os.path.join(TMP, "gate.log")
CTL = os.path.join(TMP, "gate.ctl")
os.makedirs(os.path.join(CER, "bin"))
with open(os.path.join(CER, "bin", "ceremony-merge-gate"), "w") as f:
    f.write(r'''#!/usr/bin/env bash
{ echo "ARGS $*"; echo "PWD $PWD"; echo "CONF $(tr '\n' '|' <"$LABELS_CONF")"; env | grep -E '^(LABELS_CONF|GH_TOKEN|GITHUB_[A-Z_]*)=' | sort; } >>"$GATE_LOG"
h=$(printf a%.0s {1..40})
case "$(cat "$GATE_CTL")" in
  merge)   printf '{"verdict":"merge","setting":"maintainer_merge","method":"squash","head_sha":"%s","reason":"ok"}\n' "$h" ;;
  release) printf '{"verdict":"merge","setting":"maintainer_merge_release","method":"rebase","head_sha":"%s","reason":"ok"}\n' "$h" ;;
  refuse)  printf '{"verdict":"refuse","setting":"maintainer_merge","method":"off","head_sha":"%s","reason":"maintainer_merge is off: the operator merges this pull request"}\n' "$h"; exit 1 ;;
  moved)   printf '{"verdict":"merge","setting":"maintainer_merge","method":"squash","head_sha":"%s","reason":"ok"}\n' "$(printf b%.0s {1..40})" ;;
  method)  printf '{"verdict":"merge","setting":"maintainer_merge","method":"off","head_sha":"%s","reason":"ok"}\n' "$h" ;;
  refuse0) printf '{"verdict":"refuse","setting":"maintainer_merge","method":"squash","head_sha":"%s","reason":"x"}\n' "$h" ;;
  liar)    printf '{"verdict":"merge","setting":"maintainer_merge","method":"squash","head_sha":"%s"}\n' "$h"; exit 1 ;;
  sleep)   exec sleep 30 ;;
  *)       echo "ceremony-merge-gate: cannot read the merge settings" >&2; exit 2 ;;
esac
''')
os.environ["GATE_LOG"] = LOG
os.environ["GATE_CTL"] = CTL
TOK = {"token": "ghs_APP", "actor": "crew-engine[bot]", "lost": []}


PIN = "d" * 40
CONF = "driver=crew\nmaintainer=keeper-1\nmaintainer_merge=squash\n"


def fake_prepare(repo):
    return TOK


def fake_pin(repo, tok):
    return PIN, CER, CONF


class GH:
    def __init__(self, status=200, body=None):
        self.calls = []
        self.status = status
        self.body = body if body is not None else {"merged": True, "sha": "c" * 40, "message": "merged"}

    def __call__(self, method, path, token, body=None):
        self.calls.append((method, path, token, body))
        return self.status, self.body


def ctl(mode):
    with open(CTL, "w") as f:
        f.write(mode)
    open(LOG, "w").close()


def logged():
    out = {}
    with open(LOG) as f:
        for ln in f:
            ln = ln.rstrip("\n")
            if "=" in ln and not ln.startswith(("ARGS ", "PWD ", "CONF ")):
                k, v = ln.split("=", 1)
                out[k] = v
            elif " " in ln:
                k, v = ln.split(" ", 1)
                out[k] = v
    return out


def svc(gh=None, **kw):
    kw.setdefault("pin_fn", fake_pin)
    return merge.service("acme/site", 12, HEAD, "keeper-1", prepare_fn=fake_prepare, gh=gh or GH(), **kw)


def raised(fn):
    try:
        got = fn()
    except merge.Refused as e:
        return (e.kind, str(e), e.spends)
    except Exception as e:  # a crash is a wrong answer, said as one
        return ("CRASHED", repr(e), None)
    return ("NOT REFUSED", repr(got), None)


try:
    store.init()

    # --- the registry ----------------------------------------------------------------------
    merge.register()
    ok = json.dumps({"type": "merge-approved", "repo": "acme/site", "ref": "pr/12", "head": HEAD}).encode()
    t("registry-a-maintainer-may-approve", "accepted", bus.judge(ok, ["maintainer"])[1])
    t("registry-a-builder-may-not", "rejected", bus.judge(ok, ["builder"])[1])
    t("registry-a-reviewer-may-not", "rejected", bus.judge(ok, ["reviewer", "triage"])[1])
    t("registry-the-head-is-required", ("rejected", True),
      (lambda v: (v[1], "head" in v[2]))(bus.judge(json.dumps({"type": "merge-approved", "repo": "acme/site",
                                                                "ref": "pr/12"}).encode(), ["maintainer"])))

    # --- reading the ask -------------------------------------------------------------------
    good = {"repo": "acme/site", "ref": "pr/12", "head": HEAD.upper()}
    t("parse-a-whole-ask", ("acme/site", 12, HEAD), merge.parse(good, REPOS))
    for name, bad in (("foreign-repo", {"repo": "else/where"}), ("an-issue", {"ref": "issue/12"}),
                      ("no-item", {"ref": "main"}), ("abbreviated-head", {"head": HEAD[:12]}),
                      ("hex-only", {"head": "z" * 40}), ("repo-shape", {"repo": "nope"})):
        t("parse-refuses-%s" % name, ("invalid", "none"),
          (lambda r: (r[0], r[2]))(raised(lambda: merge.parse(dict(good, **bad), REPOS))))

    # --- the gate and the press ------------------------------------------------------------
    ctl("merge")
    g = GH()
    res = svc(g)
    seen = logged()
    t("merge-merged", ("merged", "maintainer_merge", "squash", "c" * 40, "box"),
      (res["outcome"], res["setting"], res["method"], res["merged_sha"], res["spends"]))
    t("merge-the-gate-is-asked-for-this-sender-and-head",
      "--repo acme/site --pr 12 --sender keeper-1 --head %s --format json" % HEAD, seen.get("ARGS"))
    calltree = seen.get("PWD", "")
    t("merge-the-gate-reads-the-pinned-conf-as-the-app",
      {"LABELS_CONF": os.path.join(calltree, ".github", "labels.conf"), "GH_TOKEN": "ghs_APP"},
      {k: v for k, v in seen.items() if k not in ("ARGS", "PWD", "CONF")})
    t("merge-the-gate-is-given-the-pinned-bytes", CONF.replace("\n", "|"), seen.get("CONF"))
    t("merge-the-gate-runs-in-a-tree-of-its-own",
      (True, False), (os.path.dirname(calltree) == maintain._path("trees-merge"),
                      calltree == maintain._path("trees", maintain.repo_key("acme/site"))))
    t("merge-the-call's-tree-is-removed", False, os.path.exists(calltree))
    t("merge-presses-with-the-method-and-the-judged-head",
      [("PUT", "/repos/acme/site/pulls/12/merge", "ghs_APP", {"merge_method": "squash", "sha": HEAD})], g.calls)
    ctl("release")
    g = GH()
    res = svc(g)
    t("merge-a-release-under-its-own-setting", ("merged", "maintainer_merge_release", "rebase"),
      (res["outcome"], res["setting"], res["method"]))
    t("merge-a-release-presses-its-method", "rebase", g.calls[0][3]["merge_method"])

    ctl("refuse")
    g = GH()
    res = svc(g)
    t("gate-refused-is-said", ("refused", True, "off", "box"),
      (res["outcome"], "maintainer_merge is off" in res["reason"], res["method"], res["spends"]))
    t("gate-refused-presses-nothing", [], g.calls)
    for mode, name in (("broken", "no-verdict"), ("liar", "a-merge-with-a-refusing-exit"),
                       ("refuse0", "a-refusal-with-a-merging-exit"),
                       ("method", "an-unknown-method")):
        ctl(mode)
        g = GH()
        res = svc(g)
        t("gate-%s-is-an-error-and-presses-nothing" % name, ("error", []), (res["outcome"], g.calls))
    ctl("broken")
    t("gate-no-verdict-says-ceremony's-words", True, "cannot read the merge settings" in svc()["reason"])
    ctl("moved")
    g = GH()
    res = svc(g)
    t("gate-a-moved-head-presses-nothing", ("refused", True, []), (res["outcome"], "not the" in res["reason"], g.calls))
    ctl("sleep")
    began = time.time()
    g = GH()
    res = svc(g, gate_fn=lambda *a: merge.run_gate(*a, timeout=1))
    t("gate-past-its-timeout-is-an-error", ("error", True, [], True),
      (res["outcome"], "did not finish" in res["reason"], g.calls, time.time() - began < 10))

    ctl("merge")
    for st, body, want, words in (
            (409, {"message": "Head branch was modified. Review and try the merge again."}, "refused", "head moved"),
            (405, {"message": "Required status check \"release-label\" is expected."}, "refused", "release-label"),
            (403, {"message": "Resource not accessible by integration"}, "refused", "not accessible"),
            (422, {"message": "Merge method squash is not allowed"}, "refused", "not allowed"),
            (500, {"message": "boom"}, "error", "boom"),
            (0, {}, "error", "could not be reached"),
            (200, {"merged": False, "message": "not merged"}, "error", "not merged")):
        res = svc(GH(st, body))
        t("press-%s-is-%s" % (st if st else "unreachable", want), (want, True), (res["outcome"], words in res["reason"]))

    os.rename(os.path.join(CER, "bin", "ceremony-merge-gate"), os.path.join(CER, "bin", "gone"))
    t("gate-missing-from-the-ceremony-is-refused", True, "no bin/ceremony-merge-gate" in raised(lambda: svc())[1])
    os.rename(os.path.join(CER, "bin", "gone"), os.path.join(CER, "bin", "ceremony-merge-gate"))

    # The repository's maintain lock: a pass holding it holds the press off.
    lock = maintain._path("locks", maintain.repo_key("acme/site") + ".lock")
    os.makedirs(os.path.dirname(lock), exist_ok=True)
    fd = os.open(lock, os.O_RDWR | os.O_CREAT)
    fcntl.flock(fd, fcntl.LOCK_EX)
    g = GH()
    t("press-waits-for-the-maintain-lock", ("error", []), (raised(lambda: svc(g, lock_wait=0.5))[0], g.calls))
    fcntl.flock(fd, fcntl.LOCK_UN)
    os.close(fd)
    t("press-after-the-lock", "merged", svc()["outcome"])

    ctl("sleep")
    calltree = []

    def peek(cdir, tree, *a):
        calltree.append(tree)
        return merge.run_gate(cdir, tree, *a, timeout=1)
    svc(gate_fn=peek)
    t("gate-past-its-timeout-still-removes-its-tree", (1, False), (len(calltree), os.path.exists(calltree[0])))
    ctl("merge")

    # prepare: what the engine will not run.
    saved = (merge.engine.repo_token, maintain.settings, maintain.ensure_ceremony)
    merge.engine.repo_token = lambda repo, deadline=None: None
    t("prepare-no-app", True, "no GitHub App" in raised(lambda: merge.prepare("acme/site"))[1])
    merge.engine.repo_token = lambda repo, deadline=None: dict(TOK, lost=["contents"])
    t("prepare-contents-not-writable", True, "contents: write" in raised(lambda: merge.prepare("acme/site"))[1])
    merge.engine.repo_token = lambda repo, deadline=None: dict(TOK, lost=["actions"])
    t("prepare-the-token", "ghs_APP", merge.prepare("acme/site")["token"])
    merge.engine.repo_token, maintain.settings, maintain.ensure_ceremony = saved

    # pinned: the default branch resolved to one commit, everything read at it.
    class Repo:
        """GitHub as the engine reads it: a default branch, its tip, and
        files at a commit."""

        def __init__(self):
            self.tip, self.files, self.calls = PIN, {PIN: {".github/labels.conf": CONF}}, []

        def push(self, sha, conf):
            self.tip = sha
            self.files[sha] = {".github/labels.conf": conf}

        def __call__(self, method, path, bearer=None, body=None, timeout=None):
            self.calls.append(path)
            if path == "/repos/acme/site":
                return 200, {"default_branch": "main"}
            if path == "/repos/acme/site/commits/main":
                return 200, {"sha": self.tip}
            m = re.match(r"\A/repos/acme/site/contents/([^?]+)\?ref=([0-9a-f]{40})\Z", path)
            if m and m.group(2) in self.files:
                text = self.files[m.group(2)].get(m.group(1))
                if text is None:
                    return 404, {"message": "Not Found"}
                return 200, {"type": "file", "content": base64.b64encode(text.encode()).decode()}
            return 500, {"message": "unexpected %s" % path}

    saved = (merge.engine._request, maintain.ensure_ceremony, maintain.pin_of, maintain.check_pin)
    gh_repo = Repo()
    merge.engine._request = gh_repo
    pins = []
    maintain.ensure_ceremony = lambda tag, log=None, deadline=None: pins.append(tag) or CER
    maintain.pin_of = lambda rel: "0.8.0"
    maintain.check_pin = lambda ref: None
    t("pinned-reads-at-the-resolved-commit", ("NOT REFUSED", repr((PIN, CER, CONF)), None),
      raised(lambda: merge.pinned("acme/site", TOK)))
    t("pinned-reads-every-file-at-that-commit", True,
      all(c.endswith("?ref=" + PIN) for c in gh_repo.calls if "/contents/" in c)
      and sum("/contents/" in c for c in gh_repo.calls) == 2)
    gh_repo.push("e" * 40, "driver=actions\n")
    t("pinned-not-driver-crew-is-refused", ("refused", True, "box"),
      (lambda r: (r[0], "driver=actions" in r[1], r[2]))(raised(lambda: merge.pinned("acme/site", TOK))))
    gh_repo.push(PIN, CONF)

    # A conf changed between the ask and the lock is the one the gate judges.
    newer = "driver=crew\nmaintainer=keeper-1\nmaintainer_merge=off\n"

    def ask_then_push(repo):
        tok = fake_prepare(repo)
        gh_repo.push("f" * 40, newer)
        return tok
    ctl("merge")
    merge.service("acme/site", 12, HEAD, "keeper-1", prepare_fn=ask_then_push, gh=GH())
    t("pinned-a-conf-changed-after-the-ask-is-honoured", newer.replace("\n", "|"), logged().get("CONF"))
    t("pinned-a-conf-changed-after-the-ask-is-read-at-its-commit", True,
      any(c.endswith("?ref=" + "f" * 40) for c in gh_repo.calls))

    # ... and so is one pushed while the ask waits for the lock: it is read
    # under the lock, not before it.
    later = "driver=crew\nmaintainer=keeper-1\nmaintainer_merge=rebase\n"
    fd = os.open(lock, os.O_RDWR | os.O_CREAT)
    fcntl.flock(fd, fcntl.LOCK_EX)
    waiting = threading.Thread(target=lambda: merge.service("acme/site", 12, HEAD, "keeper-1",
                                                            prepare_fn=fake_prepare, gh=GH(), lock_wait=10))
    waiting.start()
    time.sleep(0.5)
    gh_repo.push("9" * 40, later)
    fcntl.flock(fd, fcntl.LOCK_UN)
    os.close(fd)
    waiting.join(15)
    t("pinned-a-conf-pushed-while-waiting-for-the-lock-is-honoured", later.replace("\n", "|"), logged().get("CONF"))
    newer = later

    # A maintain pass rewriting the shared tree mid-gate does not reach it.
    def pass_meanwhile(cdir, tree, *a):
        maintain.write_tree("acme/site", "driver=crew\nmaintainer=intruder\nmaintainer_merge=merge\n")
        return merge.run_gate(cdir, tree, *a)
    merge.service("acme/site", 12, HEAD, "keeper-1", prepare_fn=fake_prepare, gh=GH(), gate_fn=pass_meanwhile)
    t("pinned-a-shared-tree-write-does-not-reach-the-gate", newer.replace("\n", "|"), logged().get("CONF"))

    # Resolving fails: said, never judged on a guess.
    for path, st, kind, words in (("/repos/acme/site", 404, "refused", "default branch"),
                                  ("/repos/acme/site/commits/main", 502, "error", "to a commit"),
                                  ("/repos/acme/site/commits/main", 200, "refused", "to a commit")):
        def broken(method, p, bearer=None, body=None, timeout=None, path=path, st=st):
            if p == path:
                return st, {"sha": "not-a-sha"} if st == 200 else {"message": "x"}
            return gh_repo(method, p, bearer, body, timeout)
        merge.engine._request = broken
        t("pinned-%s-%s-is-%s" % (path.rsplit("/", 1)[-1], st, kind), (kind, True),
          (lambda r: (r[0], words in r[1]))(raised(lambda: merge.pinned("acme/site", TOK))))
    merge.engine._request, maintain.ensure_ceremony, maintain.pin_of, maintain.check_pin = saved

    # --- the handler: recorded once, replied ------------------------------------------------
    calls = []

    def handle(box, mid, msg, outcome="merged", login="keeper-1", boom=None):
        def fake(repo, pr, head, sender):
            if boom:
                raise boom
            calls.append((repo, pr, head, sender))
            return merge._out(outcome, "said", setting="maintainer_merge", method="squash",
                              merged_sha="c" * 40 if outcome == "merged" else None)
        return merge.handle(box, mid, msg, repos=REPOS, login_of=lambda b: login, service_fn=fake)

    def inbox(box, mid):
        conn = store.connect()
        try:
            r = conn.execute("SELECT body FROM bus_replies WHERE box=? AND name=?", (box, mid + ".reply")).fetchone()
            return json.loads(r["body"]) if r else None
        finally:
            conn.close()

    ask = {"type": "merge-approved", "repo": "acme/site", "ref": "pr/12", "head": HEAD}
    res = handle("k1", "m1", ask)
    rep = inbox("k1", "m1")
    t("handle-runs-the-service-as-the-sender", [("acme/site", 12, HEAD, "keeper-1")], calls)
    t("handle-replies-to-the-sender", ("m1", "merge-approved", "merged", "squash", "maintainer_merge", "c" * 40, 12, HEAD),
      (rep["re"], rep["type"], rep["outcome"], rep["method"], rep["setting"], rep["merged_sha"], rep["pr"], rep["head"]))
    t("handle-an-answered-ask-is-not-run-again", (None, 1), (handle("k1", "m1", ask), len(calls)))
    merge.record("k1", "m1", merge._out("error", "again"), {})
    t("handle-recorded-once", "merged", inbox("k1", "m1")["outcome"])
    res = handle("k1", "m2", dict(ask, head="abc"))
    t("handle-a-malformed-ask-is-refused", ("refused", True), (res["outcome"], res["reason"].startswith("invalid: ")))
    res = handle("k2", "m3", dict(ask, login="keeper-1"), login="")
    t("handle-an-unknown-login-is-refused-a-forged-field-ignored", ("refused", True, 1),
      (res["outcome"], "doesn't know k2's GitHub login" in res["reason"], len(calls)))
    handle("k3", "m3b", dict(ask, login="mallory"))
    t("handle-the-sender-is-the-host's-login", "keeper-1", calls[-1][3])
    res = handle("k1", "m4", ask, boom=RuntimeError("kaput"))
    t("handle-a-crash-is-an-error", ("error", "RuntimeError: kaput"), (res["outcome"], inbox("k1", "m4")["reason"]))

    # The sender's hour: every answered ask spends one; malformed and limited none.
    conn = store.connect()
    t("limit-counts-what-spent", 2, merge.spent_this_hour(conn, "k1", time.time()))
    conn.close()
    for i in range(merge.BOX_PER_HOUR - 2):
        handle("k1", "h%d" % i, ask, outcome="refused")
    before = len(calls)
    res = handle("k1", "over", ask)
    t("limit-a-box-an-hour", ("refused", True, before),
      (res["outcome"], inbox("k1", "over")["reason"].startswith("limited: "), len(calls)))
    t("limit-is-the-box's", "merged", handle("k9", "fresh", ask)["outcome"])
    conn = store.connect()
    t("limit-the-hour-passes", 0, merge.spent_this_hour(conn, "k1", time.time() + 3700))
    conn.close()

    # --- the accept hook ------------------------------------------------------------------------
    logs, passes = [], []
    asks = maintain.Asks(repos=lambda: REPOS, run_item=lambda r, k, n: passes.append((r, k, n)) or "a pass",
                         log=logs.append)
    t("hook-not-ours", False, merge.on_message("k1", "rerun", ask, "x1", asks=asks))
    t("hook-needs-an-id", False, merge.on_message("k1", "merge-approved", ask, None, asks=asks))
    t("hook-queued", True, merge.on_message("k1", "merge-approved", ask, "x1", asks=asks,
                                            handler=lambda *a: {"outcome": "merged", "reason": "ok"}))
    asks.drain()
    t("hook-a-merge-queues-the-pr's-pass", [("acme/site", "pr", 12)], passes)
    t("hook-logs-the-outcome", True, any("merge-approved from k1 merged" in m for m in logs))
    merge.on_message("k1", "merge-approved", ask, "x2", asks=asks,
                     handler=lambda *a: {"outcome": "refused", "reason": "off"})
    asks.drain()
    t("hook-a-refusal-queues-no-pass", 1, len(passes))
    t("hook-a-merge-approved-is-never-also-a-pass", False, asks.from_message("k1", "merge-approved", ask, "x3"))
    t("hook-other-asks-still-run-a-pass", True, asks.from_message("k1", "note", ask, "x4"))
    asks.drain()

    # --- a restart drops nothing ----------------------------------------------------------------
    bus.collect("k5", "r1", json.dumps(ask).encode(), roles=["maintainer"])
    bus.collect("k5", "old1", json.dumps(ask).encode(), roles=["maintainer"], now=time.time() - merge.RECOVER_S - 60)
    bus.collect("k1", "m1", json.dumps(ask).encode(), roles=["maintainer"])
    again = []
    asks2 = maintain.Asks(repos=lambda: REPOS, run_item=lambda *a: "a pass", log=logs.append)
    n = merge.recover(asks=asks2, handler=lambda box, mid, msg: again.append((box, mid)) or {"outcome": "refused"})
    asks2.drain()
    t("recover-requeues-the-unanswered", (1, [("k5", "r1")]), (n, again))
    t("recover-an-old-approval-is-answered", ("error", True),
      (lambda r: (r["outcome"], "approve again" in r["reason"]))(inbox("k5", "old1")))
finally:
    shutil.rmtree(TMP, ignore_errors=True)

print("merge: passed %d, failed %d" % (passed, len(failures)))
sys.exit(1 if failures else 0)
