#!/usr/bin/env python3
"""The bus type `remedy` and role-service streams (#994 part 2), offline:
GitHub is a function the test answers.

Covered: the registry (the mechanic's service stream only); the bus refusing
a remedy from any box stream (a mechanic box's included) and from another
role's service stream, and a box type from a service stream; floor/services.py
(the per-host switch, the sender "<box>/<user>", the role from the host's own
configuration and never the box, the command: as the role's user, env -i, a
root-owned tree, nothing in box's stamp mode); the message read again
(repo, staged issue, vocabulary, staged box that is also a project fleet's
member now, hold lane and time, the reason; the line rebuilt, never the
message's); the post as the App (the comment ends in the line and carries
the message id, labels `remedied` + `proposal`, or `remedied` alone under
ring1; a closed, already remedied or unlabelled issue refused; a half-done
post finished without a second comment); an unreadable policy read as
propose; the outcome recorded once with its reply; the accept hook; a
restart, which re-queues every unanswered remedy; OWN_SERVICE.
"""

import json
import os
import shutil
import sys
import tempfile
import time

TMP = tempfile.mkdtemp(prefix="crew-remedy-test.")
os.environ["CREW_ENGINE_DIR"] = os.path.join(TMP, "state", "engine")
os.environ["CREW_HOST_STATE_DIR"] = os.path.join(TMP, "state")
os.environ["CREW_MAINTAIN_DIR"] = os.path.join(TMP, "state", "maintain")
os.environ["CREW_CONFIG_DIR"] = os.path.join(TMP, "fleets", "mechanic")
os.environ["CREW_FLEETS_DIR"] = os.path.join(TMP, "fleets")
os.environ["CREW_ETC_DIR"] = os.path.join(TMP, "etc")
os.environ["CREW_FLOOR_STORE"] = os.path.join(TMP, "fleet.sqlite")
os.environ["CREW_GITHUB_API"] = "http://127.0.0.1:9"
os.environ["CREW_BOX_ENTRY_MODE"] = "user"
FLEETS = os.environ["CREW_FLEETS_DIR"]
for fid, roster in (("mechanic", "m1 claude mechanic\n"), ("site", "b1 claude builder\nb2 claude reviewer\n"),
                    ("sentinel", "s1 claude sentinel\n")):
    d = os.path.join(FLEETS, fid)
    os.makedirs(d)
    with open(os.path.join(d, "fleet.roster"), "w") as f:
        f.write(roster)
    open(os.path.join(d, "fleet.conf"), "w").close()
MECH = os.environ["CREW_CONFIG_DIR"]
with open(os.path.join(MECH, "repos.txt"), "w") as f:
    f.write("acme/home\n")

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "server"))
from floor import boxentry, bus, maintain, remedy, services, store  # noqa: E402

failures = []
passed = 0


def t(name, want, got):
    global passed
    if want == got:
        passed += 1
        print("ok   remedy: " + name)
    else:
        failures.append(name)
        print("FAIL remedy: %s  — expected [%r] got [%r]" % (name, want, got))


NOW = time.time()
SOON = time.strftime("%Y-%m-%dT%H:%MZ", time.gmtime(NOW + 3600))
LATE = time.strftime("%Y-%m-%dT%H:%MZ", time.gmtime(NOW + 9 * 86400))
STAGE = {"home": "acme/home", "issues": {7, 8}, "boxes": {"b1", "b2", "s1", "gone"}}
MEMBERS = {"b1": "site", "b2": "site"}
KEY = "hostbox/crew-svc-mechanic-host"


def msg(**kw):
    m = {"type": "remedy", "repo": "acme/home", "ref": "issue/7", "action": "restart", "target": "b1",
         "line": "crew-action: restart b1", "body": "the box is wedged"}
    m.update(kw)
    return {k: v for k, v in m.items() if v is not None}


def refusal(m, stage=STAGE, members=MEMBERS):
    try:
        remedy.parse(m, "acme/home", stage, members, NOW)
        return "accepted"
    except remedy.Refused as e:
        return str(e)


class GH:
    """A stub GitHub: one issue, its comments, and what was posted."""

    def __init__(self, state="open", labels=("needs-action",), comments=(), fail=None, lost=()):
        self.issue = {"number": 7, "state": state, "labels": [{"name": x} for x in labels]}
        self.comments = list(comments)
        self.events = []
        self.calls = []
        self.fail = fail or {}
        self.lost = set(lost)   # (method, fragment): done, but the answer is lost (status 0)
        self.clock = 0

    def now(self):
        self.clock += 1
        return "2026-12-11T10:00:%02dZ" % self.clock

    def unlabel(self, *names):
        """A person takes labels off."""
        for x in names:
            self.issue["labels"] = [lb for lb in self.issue["labels"] if lb["name"] != x]
            self.events.append({"event": "unlabeled", "label": {"name": x}, "created_at": self.now()})

    def __call__(self, method, path, token, body=None):
        self.calls.append((method, path.split("?")[0], body))
        for (m, frag), st in self.fail.items():
            if m == method and frag in path:
                return st if isinstance(st, tuple) else (st, None)
        lost = any(m == method and frag in path for m, frag in self.lost)
        if lost:
            self.lost = {k for k in self.lost if not (k[0] == method and k[1] in path)}
            self.__call__(method, path, token, body)
            self.calls.pop()
            return 0, None
        if method == "GET" and path.endswith("/issues/7"):
            return 200, self.issue
        if method == "GET" and ("/comments" in path or "/events" in path):
            page = int(path.split("page=")[-1]) if "&page=" in path else 1
            rows = self.comments if "/comments" in path else self.events
            return 200, list(rows[(page - 1) * 100:page * 100])
        if method == "POST" and path.endswith("/comments"):
            self.comments.append({"body": body["body"], "user": {"login": "crew-engine[bot]", "type": "Bot"},
                                  "created_at": self.now()})
            return 201, {}
        if method == "POST" and path.endswith("/labels"):
            self.issue["labels"] += [{"name": x} for x in body["labels"]]
            self.events += [{"event": "labeled", "label": {"name": x}, "created_at": self.now()} for x in body["labels"]]
            return 200, []
        return 404, None

    def posted(self):
        return [(m, p, b) for m, p, b in self.calls if m == "POST"]


def tok(repo):
    return {"token": "ghs_APP", "actor": "crew-engine[bot]"}


def inbox(box, mid):
    conn = store.connect()
    try:
        r = conn.execute("SELECT body FROM bus_replies WHERE box=? AND name=?", (box, mid + ".reply")).fetchone()
        return json.loads(r["body"]) if r else None
    finally:
        conn.close()


try:
    # --- the registry and the bus ----------------------------------------------
    remedy.register()
    t("registered-for-the-mechanic-service-only", ({"mechanic"}, "service"),
      (bus.TYPES["remedy"]["roles"], bus.TYPES["remedy"]["via"]))
    raw = json.dumps(msg()).encode()
    t("box-stream-remedy-is-rejected-even-from-a-mechanic-box",
      ("rejected", "'remedy' is taken only from a role service's own outbox, never from a box"),
      bus.judge(raw, ["mechanic"])[1:])
    t("service-stream-remedy-from-the-mechanic-is-accepted", "accepted",
      bus.judge(raw, ["mechanic"], via="service")[1])
    t("service-stream-remedy-from-another-role-is-rejected", "rejected",
      bus.judge(raw, ["sentinel"], via="service")[1])
    bus.register_type("test-box-type", ("mechanic",))
    t("service-stream-may-not-send-a-box-type", ("rejected", "a role service may not send 'test-box-type'"),
      bus.judge(b'{"type":"test-box-type"}', ["mechanic"], via="service")[1:])
    try:
        bus.register_type("x", ("a",), via="mail")
        t("a-type-with-an-unknown-via-is-refused", "refused", "registered")
    except ValueError:
        t("a-type-with-an-unknown-via-is-refused", "refused", "refused")
    t("own-service-holds-remedy-so-no-pass-is-queued-beside-it", False,
      maintain.Asks(repos=lambda: ["acme/home"], run_item=lambda *a: "x").from_message(
          KEY, "remedy", msg(), "m1"))

    # --- floor/services.py: the switch, the sender, the role, the command --------
    TREE = ["/", "/opt", "/opt/crew", "/opt/crew/shared", "/opt/crew/shared/bin",
            "/opt/crew/shared/bin/crew-service-outbox-watch.py"]
    stat_calls = []

    def tree(**odd):
        """A `box exec … stat` answer: every path root's 755 (the watcher
        644), except ODD {path: "uid mode kind"}; rc 1 when odd holds "rc"."""
        def run(argv, timeout):
            stat_calls.append(argv)
            if "rc" in odd:
                return 1, "", "stat: cannot statx"
            lines = []
            for i, p in enumerate(TREE):
                default = "0 644 regular file" if i == len(TREE) - 1 else "0 755 directory"
                if odd.get(p) != "missing":
                    lines.append("%s|%s" % (odd.get(p, default), p))
            return 0, "\n".join(lines) + "\n", ""
        return run
    tree_ok = tree()

    def untrusted(run):
        try:
            services.check_tree("hostbox", run)
            return "trusted"
        except services.Untrusted as e:
            return str(e)
    t("tree-paths-are-every-folder-to-the-watcher", TREE, services.tree_paths())
    t("a-root-owned-tree-is-trusted", "trusted", untrusted(tree_ok))
    t("the-tree-is-read-as-root-over-the-door", ["box", "exec", "hostbox", "--", "/usr/bin/stat", "-c", "%u %a %F|%n"]
      + TREE, stat_calls[-1])
    t("a-folder-not-roots-is-refused", "hostbox: /opt/crew is not root's (uid 1001)",
      untrusted(tree(**{"/opt/crew": "1001 755 directory"})))
    t("a-group-writable-folder-is-refused", "hostbox: /opt/crew/shared/bin is writable by its group or others (mode 775)",
      untrusted(tree(**{"/opt/crew/shared/bin": "0 775 directory"})))
    t("an-other-writable-watcher-is-refused",
      "hostbox: /opt/crew/shared/bin/crew-service-outbox-watch.py is writable by its group or others (mode 646)",
      untrusted(tree(**{"/opt/crew/shared/bin/crew-service-outbox-watch.py": "0 646 regular file"})))
    t("a-link-on-the-path-is-refused", "hostbox: /opt/crew is a symbolic link, not a directory",
      untrusted(tree(**{"/opt/crew": "0 777 symbolic link"})))
    t("an-unread-path-is-refused", "hostbox: /opt was not read", untrusted(tree(**{"/opt": "missing"})))
    t("a-tree-that-cannot-be-read-is-refused", "hostbox: the tree of crew's files could not be read (stat: cannot statx)",
      untrusted(tree(rc=1)))
    try:
        services.watch_command(KEY, run=tree(**{"/opt/crew": "1001 755 directory"}))
        t("no-stream-starts-from-an-untrusted-tree", "refused", "started")
    except services.Untrusted:
        t("no-stream-starts-from-an-untrusted-tree", "refused", "refused")
    t("no-switch-no-service", ([], []), (services.configured(), services.keys()))
    with open(os.path.join(MECH, "fleet.conf"), "w") as f:
        f.write('MECHANIC_SERVICE_BOX="hostbox"\n')
    t("switch-names-the-box", [("hostbox", "mechanic", "host")], services.configured())
    t("sender-is-box-slash-user", [KEY], services.keys())
    t("another-fleets-conf-collects-nothing", [], services.configured(os.path.join(FLEETS, "site")))
    with open(os.path.join(os.path.join(FLEETS, "site"), "fleet.conf"), "w") as f:
        f.write("MECHANIC_SERVICE_BOX=Bad_Box!\n")
    t("a-switch-that-is-no-box-name-is-ignored", [], services.configured(os.path.join(FLEETS, "site")))
    t("role-comes-from-the-user-the-host-entered-as", ["mechanic"], services.roles_for(KEY))
    t("an-unconfigured-role-user-has-no-role", [], services.roles_for("hostbox/crew-svc-sentinel-host"))
    t("a-role-under-another-fleet-has-no-role", [], services.roles_for("hostbox/crew-svc-mechanic-site"))
    t("junk-keys-have-no-role", [[], [], []],
      [services.roles_for(k) for k in ("hostbox", "hostbox/root", "/crew-svc-mechanic-host")])
    t("the-command-enters-as-the-role-user-clean-from-roots-tree",
      ["box", "exec", "--user", "crew-svc-mechanic-host", "hostbox", "--", "/usr/bin/env", "-i",
       "PATH=/usr/bin:/bin", "/usr/bin/python3", "-I", "/opt/crew/shared/bin/crew-service-outbox-watch.py",
       "--dir", "/var/lib/crew-services/host/mechanic"], services.watch_command(KEY, run=tree_ok))
    # The ledger's floor half (#994): the engine marks an accepted item handed,
    # written whole under the host's lock; never a key that breaks a line.
    lsd = os.path.join(MECH, "service")
    os.makedirs(lsd, exist_ok=True)
    t("mark-handed-records-a-key", (True, "a 1\n"),
      (services.mark_handed("mechanic", "a 1"), open(os.path.join(lsd, "handed")).read()))
    ino = os.stat(os.path.join(lsd, "handed")).st_ino
    t("mark-handed-appends-by-a-rename", (True, "a 1\nb 2\n", True),
      (services.mark_handed("mechanic", "b 2"), open(os.path.join(lsd, "handed")).read(),
       os.stat(os.path.join(lsd, "handed")).st_ino != ino))
    t("mark-handed-once", (True, "a 1\nb 2\n"),
      (services.mark_handed("mechanic", "a 1"), open(os.path.join(lsd, "handed")).read()))
    t("mark-handed-refuses-a-line-break-or-an-unknown-role", [False, False, False],
      [services.mark_handed("mechanic", "x\ny"), services.mark_handed("mechanic", ""),
       services.mark_handed("planner", "c 3")])
    t("mark-handed-leaves-no-temp-file", ["handed"],
      sorted(f for f in os.listdir(lsd) if f.startswith("handed")))
    import fcntl
    with open(os.path.join(lsd, ".failures.lock"), "a") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        import threading
        res = []
        th = threading.Thread(target=lambda: res.append(services.mark_handed("mechanic", "c 3")))
        th.start(); th.join(0.5)
        t("mark-handed-waits-for-the-host-s-lock", (True, []), (th.is_alive(), res))
    th.join(5)
    t("...and writes once it is free", ([True], "a 1\nb 2\nc 3\n"), (res, open(os.path.join(lsd, "handed")).read()))
    shutil.rmtree(lsd)
    boxentry._mode = "stamp"
    t("stamp-mode-collects-no-service", [], services.keys())
    boxentry._mode = "user"
    pokes = []

    class _B:
        def poke(self, k):
            pokes.append(k)
    p = services.poker(_B())
    p("other")
    p("hostbox")
    t("a-box-coming-up-drains-its-services", [KEY], pokes)

    # --- the message, read again ------------------------------------------------
    t("a-good-message-parses", (7, "crew-action: restart b1", "the box is wedged"),
      remedy.parse(msg(), "acme/home", STAGE, MEMBERS, NOW)[:3])
    t("the-line-is-rebuilt-never-the-messages", "crew-action: restart b1",
      remedy.parse(msg(line="crew-action: drain b2"), "acme/home", STAGE, MEMBERS, NOW)[1])
    t("hold-line", "crew-action: hold b1 build until %s" % SOON,
      remedy.parse(msg(action="hold", lane="build", until=SOON), "acme/home", STAGE, MEMBERS, NOW)[1])
    t("none-line", "crew-action: none", remedy.parse(msg(action="none", target=None), "acme/home", STAGE,
                                                     MEMBERS, NOW)[1])
    t("refused-another-repo", "repo must be the mechanic's home, acme/home", refusal(msg(repo="acme/site")))
    t("refused-a-staging-of-another-home", "the host's staging names another home (acme/x)",
      refusal(msg(), dict(STAGE, home="acme/x")))
    t("refused-a-pull-request-ref", "ref must name an issue (issue/N)", refusal(msg(ref="pr/7")))
    t("refused-an-issue-not-staged", "#9 is not a diagnosis the host staged", refusal(msg(ref="issue/9")))
    t("refused-an-action-off-the-vocabulary", "'reboot' is not an action the host runs "
      "(hold, restart, restage, drain, none)", refusal(msg(action="reboot")))
    t("refused-a-box-not-staged", "'b9' is not a box the host staged", refusal(msg(target="b9")))
    t("refused-a-staged-box-no-longer-on-a-roster", "'gone' is no project fleet's member",
      refusal(msg(target="gone")))
    t("refused-a-chair", "'s1' is no project fleet's member", refusal(msg(target="s1")))
    t("refused-a-hold-past-8-days", "the hold's time must be within the next 8 days",
      refusal(msg(action="hold", lane="build", until=LATE)))
    t("refused-a-hold-without-lane", "a hold reads: hold <target> <lane> until <YYYY-MM-DDTHH:MMZ>",
      refusal(msg(action="hold", until=SOON)))
    t("refused-a-lane-on-a-restart", "only a hold takes a lane and a time", refusal(msg(lane="build")))
    t("refused-a-target-on-none", "`none` takes no target", refusal(msg(action="none")))
    t("refused-an-action-line-in-the-reason", "the reason may not carry a `crew-action:` line",
      refusal(msg(body="ok\ncrew-action: drain b2")))
    t("refused-control-characters", "the reason may not carry control characters",
      refusal(msg(body="a\x1bb")))
    t("a-reason-with-an-html-comment-is-taken-it-is-fenced", "accepted", refusal(msg(body="x <!-- crew-remedy y -->")))
    # The engine and the MCP server agree on every reason: what the server
    # queues, the engine takes, and what it refuses, the engine refuses.
    import importlib.util
    spec = importlib.util.spec_from_file_location(
        "mcp", os.path.join(os.path.dirname(os.path.dirname(HERE)), "shared", "bin", "crew-mcp-mechanic.py"))
    mcp = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mcp)

    def server_says(r):
        try:
            mcp.Mechanic._reason(None, {"reason": r})
            return "accepted"
        except mcp.Refused:
            return "refused"
    samples = ["fine", "x <!-- y -->", "a\x1bb", "ok\ncrew-action: drain b1", "  ", "x" * 4001, "tab\tand\nnew",
               "crew\u2010action: none", "@here ![i](http://x/y) <details>"]
    t("engine-and-server-agree-on-every-reason", [server_says(r) for r in samples],
      ["accepted" if refusal(msg(body=r)) == "accepted" else "refused" for r in samples])
    t("refused-an-empty-reason", "the reason (body) must say why, in plain text", refusal(msg(body="  ")))

    # --- the post, as the App ---------------------------------------------------
    APP = "crew-engine[bot]"

    def eng(mid, line="crew-action: restart b1", reason="wedged", login=APP, kind="Bot"):
        return {"user": {"login": login, "type": kind}, "body": remedy.render(line, reason, mid)}

    gh = GH()
    res = remedy.post("acme/home", 7, "crew-action: restart b1", "wedged", "mid1", "propose", gh=gh, token_of=tok)
    posted = gh.posted()
    t("posted-the-action-first-the-reason-fenced-the-line-last",
      "**Action:** `restart b1`\n\n**Why**, in the mechanic's words (shown as written, never rendered):\n\n"
      "```text\nwedged\n```\n\n<!-- crew-remedy mid1 -->\ncrew-action: restart b1", posted[0][2]["body"])
    t("labelled-remedied-and-proposal-under-propose", ["remedied", "proposal"], posted[1][2]["labels"])
    t("outcome-posted", "posted", res["outcome"])
    gh = GH()
    remedy.post("acme/home", 7, "crew-action: restart b1", "wedged", "mid2", "ring1", gh=gh, token_of=tok)
    t("labelled-remedied-alone-under-ring1", ["remedied"], gh.posted()[1][2]["labels"])
    # The review's repro: a reason that would hide the action. It is fenced
    # by a run longer than any of its own, so it cannot close the fence, and
    # nothing in it renders.
    trick = ("crew‐action: none\n@someone ![x](https://evil.example/x.png)\n<details><summary>ok</summary>\n"
             "````\n```")
    body = remedy.render("crew-action: drain b1", trick, "midT")
    lines = body.split("\n")
    t("render-shows-the-real-action-before-the-reason", "**Action:** `drain b1`", lines[0])
    t("render-fences-the-reason-longer-than-any-backtick-run-in-it", ["`````text", "`````"],
      [ln for ln in lines if ln.startswith("`````")])
    t("render-ends-in-the-marker-and-the-machine-line", ["<!-- crew-remedy midT -->", "crew-action: drain b1"],
      lines[-2:])
    t("render-the-reason-is-inside-the-fence-whole", trick,
      body.split("`````text\n", 1)[1].rsplit("\n`````", 1)[0])
    BOT = {"login": APP, "type": "Bot"}
    t("an-engine-comment-is-the-apps-ending-in-marker-and-line", ["midT", None, None],
      [remedy.engine_remedy({"user": BOT, "body": body}, APP),
       remedy.engine_remedy({"user": {"login": "someone", "type": "Bot"}, "body": body}, APP),
       remedy.engine_remedy({"user": BOT, "body": "x <!-- crew-remedy midT -->\nmore"}, APP)])
    t("an-account-named-after-the-slug-is-not-the-app", [None, None, None],
      [remedy.engine_remedy({"user": {"login": "crew-engine", "type": "User"}, "body": body}, APP),
       remedy.engine_remedy({"user": {"login": "crew-engine", "type": "Bot"}, "body": body}, APP),
       remedy.engine_remedy({"user": {"login": APP, "type": "User"}, "body": body}, APP)])
    t("the-marker-and-line-must-end-the-comment", None,
      remedy.engine_remedy({"user": BOT, "body": body + "\nmore after it"}, APP))
    t("the-marker-must-start-its-line", None,
      remedy.engine_remedy({"user": BOT, "body": "x<!-- crew-remedy midT -->\ncrew-action: drain b1"}, APP))

    def post_refusal(gh, mid="mid3"):
        try:
            remedy.post("acme/home", 7, "crew-action: restart b1", "wedged", mid, "propose", gh=gh, token_of=tok)
            return "posted", [p[0] for p in gh.posted()]
        except remedy.Retry as e:
            return "retry: " + str(e), [p[0] for p in gh.posted()]
        except remedy.Refused as e:
            return str(e), [p[0] for p in gh.posted()]
    t("refused-a-closed-issue", ("#7 is closed", []), post_refusal(GH(state="closed")))
    pr = GH()
    pr.issue["pull_request"] = {"url": "x"}
    t("refused-a-pull-request", ("#7 is a pull request, not a diagnosis", []), post_refusal(pr))
    t("refused-an-issue-already-remedied", ("#7 is already remedied", []),
      post_refusal(GH(labels=("needs-action", "remedied"))))
    t("refused-an-issue-not-a-diagnosis", ("#7 is not labelled needs-action", []), post_refusal(GH(labels=())))
    t("a-half-done-post-is-finished-without-a-second-comment", ("posted", ["POST"]),
      post_refusal(GH(comments=[eng("mid3")])))
    t("its-own-comment-on-page-2-is-found", ("posted", ["POST"]),
      post_refusal(GH(comments=[{"user": {"login": "x"}, "body": "chatter"}] * 120 + [eng("mid3")])))
    t("its-own-remedied-issue-is-answered-not-refused", ("posted", []),
      post_refusal(GH(labels=("needs-action", "remedied"), comments=[eng("mid3")])))
    t("a-marker-from-someone-else-is-not-the-engines", ("#7 is already remedied", []),
      post_refusal(GH(labels=("needs-action", "remedied"), comments=[eng("mid3", login="mallory")])))
    # A second message for an issue whose engine comment was never labelled:
    # that one is finished while its own message is still unanswered, and no
    # second action is posted.
    second = GH(comments=[eng("mid0")])
    res = remedy.post("acme/home", 7, "crew-action: drain b1", "other", "mid9", "propose", gh=second, token_of=tok,
                      pending=lambda m: m == "mid0")
    t("a-second-message-finishes-the-earlier-unlabelled-remedy-and-posts-no-action",
      ("refused", [("labels", ["remedied", "proposal"])]),
      (res["outcome"], [(p.rsplit("/", 1)[1], (b or {}).get("labels")) for _m, p, b in second.posted()]))
    # ...but one already answered (a person took its labels off, or it failed
    # for good) is never re-armed: the review's repro, under ring1.
    rejected = GH(comments=[eng("mA", line="crew-action: drain b1"), {"user": {"login": "operator", "type": "User"},
                                                                      "body": "no, don't drain b1"}])
    try:
        remedy.post("acme/home", 7, "crew-action: none", "B", "mB", "ring1", gh=rejected, token_of=tok,
                    pending=lambda m: False)
        got = "posted"
    except remedy.Refused as e:
        got = str(e)
    t("an-answered-earlier-remedy-is-not-re-armed-and-the-thread-left-for-a-person",
      ("#7 already carries the engine's remedy mA without its labels: it was answered (a person took the labels off, "
       "or it failed for good), so it is not re-armed and this one is not posted; left for a person", [], ["needs-action"]),
      (got, rejected.posted(), [x["name"] for x in rejected.issue["labels"]]))
    t("a-rate-limited-label-is-a-retry", "retry",
      post_refusal(GH(fail={("POST", "/labels"): (403, {"message": "You have exceeded a secondary rate limit."})}))[0][:5])
    t("a-forbidden-label-is-an-error-not-a-retry", "the comment is on #7, but remedied, proposal could not be labelled (403)",
      post_refusal(GH(fail={("POST", "/labels"): (403, {"message": "Resource not accessible by integration"})}))[0])
    # A label that landed, its answer lost: a person then takes it off to stop
    # the action. The message's own retry never puts it back.
    def relabel_after(*removed, mode="ring1", lost=(("POST", "/labels"),), **kw):
        g = GH(lost=lost, **kw)
        try:
            remedy.post("acme/home", 7, "crew-action: drain b1", "wedged", "mL", mode, gh=g, token_of=tok)
            first = "posted"
        except remedy.Retry:
            first = "retry"
        g.unlabel(*removed)
        before = len(g.posted())
        try:
            remedy.post("acme/home", 7, "crew-action: drain b1", "wedged", "mL", mode, gh=g, token_of=tok)
            got = "posted"
        except remedy.Retry as e:
            got = "retry: " + str(e)
        except remedy.Refused as e:
            got = str(e)
        return first, got, g.posted()[before:], sorted(x["name"] for x in g.issue["labels"])
    t("a-retry-never-puts-back-a-remedied-a-person-took-off",
      ("retry", "#7 was labelled remedied after the engine's remedy mL and the label is gone: a person took it off, "
                "so it is not labelled again; left for a person", [], ["needs-action"]),
      relabel_after("remedied"))
    t("a-retry-never-labels-once-needs-action-is-gone-too",
      ("retry", "#7 carries the engine's remedy mL but is no longer labelled needs-action: a person took it off, so "
                "it is not labelled again; left for a person", [], []),
      relabel_after("remedied", "needs-action"))
    # A comment whose answer was lost is still labelled on the retry: nothing
    # was ever labelled after it.
    t("a-lost-comment-answer-is-still-labelled-on-the-retry",
      ("retry", "posted", ["labels"], ["needs-action", "remedied"]),
      (lambda r: (r[0], r[1], [p.rsplit("/", 1)[1] for _m, p, _b in r[2]], r[3]))(
          relabel_after(lost=(("POST", "/comments"),))))
    # Nor does a second message, while the first is still waiting for its retry.
    g = GH(lost=(("POST", "/labels"),))
    try:
        remedy.post("acme/home", 7, "crew-action: drain b1", "wedged", "mA", "ring1", gh=g, token_of=tok)
    except remedy.Retry:
        pass
    g.unlabel("remedied")
    before = len(g.posted())
    try:
        remedy.post("acme/home", 7, "crew-action: none", "B", "mB", "ring1", gh=g, token_of=tok, pending=lambda m: True)
        got = "labelled"
    except remedy.Refused as e:
        got = str(e)
    t("a-second-message-never-puts-back-a-remedied-a-person-took-off",
      ("#7 was labelled remedied after the engine's remedy mA and the label is gone: a person took it off, so it is "
       "not labelled again; left for a person", []), (got, g.posted()[before:]))
    # A remedied from an earlier round, before this comment, does not count.
    older = GH(comments=[dict(eng("mO"), created_at="2026-12-11T09:00:00Z")])
    older.events = [{"event": "labeled", "label": {"name": "remedied"}, "created_at": "2026-12-11T08:00:00Z"},
                    {"event": "unlabeled", "label": {"name": "remedied"}, "created_at": "2026-12-11T08:30:00Z"}]
    try:
        got = remedy.post("acme/home", 7, "crew-action: restart b1", "wedged", "mO", "ring1", gh=older,
                          token_of=tok)["outcome"]
    except (remedy.Refused, remedy.Retry) as e:
        got = str(e)
    t("a-remedied-from-before-the-comment-does-not-count", "posted", got)
    # The events not read whole are a retry, never "safe to label".
    for code in (502, 404):
        g = GH(comments=[eng("mE")], fail={("GET", "/events"): (code, [])})
        try:
            remedy.post("acme/home", 7, "crew-action: restart b1", "wedged", "mE", "ring1", gh=g, token_of=tok)
            got = "posted"
        except remedy.Retry as e:
            got = str(e)
        except remedy.Refused as e:
            got = "refused: " + str(e)
        t("unread-label-events-are-a-retry-%d" % code, ("#7's label events could not be read (%d)" % code, []),
          (got, g.posted()))
    paged = GH(comments=[eng("mP")])
    paged.events = [{"event": "milestoned", "created_at": "2026-12-11T10:00:00Z"}] * 100 + [
        {"event": "labeled", "label": {"name": "remedied"}, "created_at": "2026-12-11T11:00:00Z"}]
    try:
        remedy.post("acme/home", 7, "crew-action: restart b1", "wedged", "mP", "ring1", gh=paged, token_of=tok)
        got = "posted"
    except remedy.Refused as e:
        got = "refused"
    t("label-events-are-read-from-every-page", "refused", got)
    t("a-refused-comment-labels-nothing", ("the comment could not be posted on #7 (422)", ["POST"]),
      post_refusal(GH(fail={("POST", "/comments"): 422})))
    # GitHub not answering is a retry, never final, and finishing it posts
    # no second comment.
    flaky = GH(fail={("POST", "/labels"): 502})
    t("a-label-gitHub-did-not-answer-is-a-retry", ("retry: #7 could not be labelled remedied, proposal (502): GitHub "
                                                   "did not answer", ["POST", "POST"]), post_refusal(flaky))
    flaky.fail = {}
    t("the-retry-finishes-with-the-label-and-no-second-comment", ("posted", ["POST", "POST", "POST"]),
      post_refusal(flaky))
    t("...one-comment-in-all", 1, sum(1 for m, p, b in flaky.calls if m == "POST" and p.endswith("/comments")))

    class Lost(GH):
        """The comment is made, and the answer lost (status 0)."""
        def __call__(self, method, path, token, body=None):
            st, js = GH.__call__(self, method, path, token, body)
            if method == "POST" and path.endswith("/comments"):
                self.comments[-1]["user"] = {"login": APP, "type": "Bot"}
                return 0, None
            return st, js
    lost = Lost()
    t("a-comment-whose-answer-was-lost-is-a-retry", "retry", post_refusal(lost)[0][:5])
    lost.__class__ = GH
    t("its-retry-finds-the-comment-and-only-labels", ("posted", ["POST", "POST"]), post_refusal(lost))
    t("a-comments-read-gitHub-did-not-answer-is-a-retry", "retry",
      post_refusal(GH(fail={("GET", "/comments"): 0}))[0][:5])
    try:
        remedy.post("acme/home", 7, "l", "r", "m", "propose", gh=GH(), token_of=lambda repo: None)
        t("no-app-is-an-error", "error", "posted")
    except remedy.Refused as e:
        t("no-app-is-an-error", "error", e.kind)

    # --- policy -------------------------------------------------------------------
    from floor import policy
    real = policy.snapshot
    policy.snapshot = lambda: {"keys": [{"key": "MECHANIC_AUTONOMY", "value": "ring1"}]}
    t("autonomy-ring1-read-from-policy", "ring1", remedy.autonomy())
    policy.snapshot = lambda: {"keys": [{"key": "MECHANIC_AUTONOMY", "value": "propose"}]}
    t("autonomy-propose-read-from-policy", "propose", remedy.autonomy())
    gh = GH()
    remedy.handle(KEY, "pp1", msg(), stage=STAGE, members=MEMBERS, gh=gh, token_of=tok, home="acme/home")
    t("...and-propose-labels-proposal", ["remedied", "proposal"], gh.posted()[1][2]["labels"])
    policy.snapshot = lambda: {"error": "crew policy exited 1"}
    t("autonomy-unreadable-is-propose", "propose", remedy.autonomy())

    def boom():
        raise RuntimeError("no cli")
    policy.snapshot = boom
    t("autonomy-failing-is-propose", "propose", remedy.autonomy())
    policy.snapshot = real

    # --- the host's staged copy ---------------------------------------------------
    try:
        remedy.staged(os.path.join(TMP, "none.json"))
        t("no-staged-copy-is-a-refusal", "refused", "read")
    except remedy.Refused:
        t("no-staged-copy-is-a-refusal", "refused", "refused")
    sp = services.staged_path("mechanic")
    os.makedirs(os.path.dirname(sp))
    with open(sp, "w") as f:
        json.dump({"home": "acme/home", "boxes": ["b1", "Bad Box"], "diagnoses": [{"number": 7}, {"number": "8"},
                                                                                  {"number": True}]}, f)
    t("staged-copy-read-strictly", {"home": "acme/home", "issues": {7}, "boxes": {"b1"}}, remedy.staged())
    t("project-members-read-now-chairs-excluded", {"b1": "site", "b2": "site"}, remedy.project_members())

    # --- handle: recorded once, with its reply -----------------------------------
    gh = GH()
    res = remedy.handle(KEY, "h1", msg(), stage=STAGE, members=MEMBERS, mode="propose", gh=gh, token_of=tok,
                        home="acme/home")
    t("handle-posts", "posted", res["outcome"])
    t("handle-replies-to-the-service", ("posted", "remedy"), (lambda r: (r["outcome"], r["type"]))(inbox(KEY, "h1")))
    t("handle-answers-once", None, remedy.handle(KEY, "h1", msg(), stage=STAGE, members=MEMBERS, mode="propose",
                                                  gh=GH(), token_of=tok, home="acme/home"))
    res = remedy.handle(KEY, "h2", msg(ref="issue/9"), stage=STAGE, members=MEMBERS, mode="propose", gh=GH(),
                        token_of=tok, home="acme/home")
    t("handle-refuses-what-was-not-staged", ("refused", "#9 is not a diagnosis the host staged"),
      (res["outcome"], res["reason"]))
    conn = store.connect()
    try:
        n = conn.execute("SELECT COUNT(*) FROM events WHERE kind='remedy-outcome' AND msg_id IN ('h1','h2')").fetchone()[0]
    finally:
        conn.close()
    t("each-outcome-recorded-once", 2, n)

    # --- an earlier remedy is finished only while it is itself unanswered -------
    bus.collect(KEY, "ea1", json.dumps(msg()).encode(), roles=["mechanic"], via="service")
    t("an-accepted-remedy-without-an-outcome-is-unanswered", True, remedy.unanswered("ea1"))
    rearm = GH(comments=[eng("ea1")])
    remedy.handle(KEY, "eb1", msg(action="none", target=None), stage=STAGE, members=MEMBERS, mode="ring1", gh=rearm,
                  token_of=tok, home="acme/home")
    t("handle-finishes-an-unanswered-earlier-remedy", ["remedied"], [x["name"] for x in rearm.issue["labels"]][1:])
    remedy.handle(KEY, "ea1", msg(), stage=STAGE, members=MEMBERS, mode="ring1", gh=GH(state="closed"), token_of=tok,
                  home="acme/home")
    t("once-answered-it-is-not", False, remedy.unanswered("ea1"))
    stale = GH(comments=[eng("ea1")])
    res = remedy.handle(KEY, "eb2", msg(action="none", target=None), stage=STAGE, members=MEMBERS, mode="ring1",
                        gh=stale, token_of=tok, home="acme/home")
    t("handle-refuses-to-re-arm-an-answered-remedy", ("refused", ["needs-action"]),
      (res["outcome"], [x["name"] for x in stale.issue["labels"]]))

    # --- GitHub not answering: asked again, recorded once, final ------------------
    retries = []
    down = GH(fail={("GET", "/issues/7"): 503})
    res = remedy.handle(KEY, "rt1", msg(), stage=STAGE, members=MEMBERS, mode="propose", gh=down, token_of=tok,
                        home="acme/home", retry=retries.append)
    t("a-transient-failure-is-retried-not-recorded", ("retrying", [1], None),
      (res["outcome"], retries, inbox(KEY, "rt1")))
    res = remedy.handle(KEY, "rt1", msg(), stage=STAGE, members=MEMBERS, mode="propose", gh=down, token_of=tok,
                        home="acme/home", retry=retries.append, attempt=remedy.MAX_ATTEMPTS - 1)
    t("after-the-last-attempt-it-is-an-error-recorded", ("error", "error"),
      (res["outcome"], (inbox(KEY, "rt1") or {}).get("outcome")))
    later_calls, asks_r = [], maintain.Asks(repos=lambda: ["acme/home"], run_item=lambda *a: "x", log=lambda m: None)
    attempts = []

    def flaky_handler(box, mid, m, attempt=0, retry=None):
        attempts.append(attempt)
        if attempt < 2:
            retry(attempt + 1)
            return {"outcome": "retrying"}
        return {"outcome": "posted"}
    remedy.on_message(KEY, "remedy", msg(), "rt2", asks=asks_r, handler=flaky_handler,
                      later=lambda delay, fn: later_calls.append(delay) or fn())
    asks_r.drain()
    t("the-hook-asks-again-with-backoff", ([0, 1, 2], [remedy.RETRY_S, remedy.RETRY_S * 2]), (attempts, later_calls))

    # --- the accept hook, and a restart --------------------------------------------
    logs = []
    asks = maintain.Asks(repos=lambda: ["acme/home"], run_item=lambda *a: "x", log=logs.append)
    seen = []
    t("hook-ignores-other-types", False, remedy.on_message(KEY, "rerun", msg(), "x1", asks=asks))
    t("hook-queues-a-remedy", True, remedy.on_message(KEY, "remedy", msg(), "x2", asks=asks,
                                                        handler=lambda *a, **kw: seen.append(a[:2]) or {"outcome": "posted"}))
    asks.drain()
    t("hook-ran-it-on-the-worker", [(KEY, "x2")], seen)
    bus.collect(KEY, "r1", json.dumps(msg()).encode(), roles=["mechanic"], via="service")
    old = time.time() - 2 * 86400
    bus.collect(KEY, "r0", json.dumps(msg()).encode(), roles=["mechanic"], via="service", now=old)
    later = []
    asks2 = maintain.Asks(repos=lambda: ["acme/home"], run_item=lambda *a: "x", log=logs.append)
    q = remedy.recover(asks=asks2, handler=lambda box, mid, m, **kw: later.append(mid) or {"outcome": "posted"})
    asks2.drain()
    t("restart-requeues-the-unanswered", (1, ["r1"]), (q, later))
    t("restart-answers-a-stale-one-error", "error", (inbox(KEY, "r0") or {}).get("outcome"))
    # The floor labelled and fell over before recording the outcome; a person
    # then took remedied off. recover() asks again: refused, recorded, the
    # label not put back.
    bus.collect(KEY, "cr1", json.dumps(msg()).encode(), roles=["mechanic"], via="service")
    crash = GH()
    n, line, reason, _ask = remedy.parse(msg(), "acme/home", STAGE, MEMBERS, time.time())
    remedy.post("acme/home", n, line, reason, "cr1", "ring1", gh=crash, token_of=tok)
    crash.unlabel("remedied")
    before = len(crash.posted())
    asks3 = maintain.Asks(repos=lambda: ["acme/home"], run_item=lambda *a: "x", log=logs.append)
    remedy.recover(asks=asks3, handler=lambda box, mid, m, **kw: remedy.handle(
        box, mid, m, stage=STAGE, members=MEMBERS, mode="ring1", gh=crash, token_of=tok, home="acme/home", **kw)
        if mid == "cr1" else {"outcome": "posted"})
    asks3.drain()
    t("recover-never-puts-back-a-remedied-a-person-took-off", ("refused", [], ["needs-action"]),
      ((inbox(KEY, "cr1") or {}).get("outcome"), crash.posted()[before:], [x["name"] for x in crash.issue["labels"]]))
    t("and-that-outcome-is-final", False, remedy.unanswered("cr1"))
    # Needs you (floor/queue.py, #994): an `ambiguous` remedy (two mechanics
    # answered, the host would not choose) is listed whatever the autonomy —
    # nothing in it reads MECHANIC_AUTONOMY — and the service's give-up too.
    from floor import queue
    iss = [{"number": 18, "title": "lane:b", "labels": [{"name": "remedied"}, {"name": "ambiguous"}]},
           {"number": 19, "title": "x", "labels": [{"name": "remedied"}, {"name": "approved"}]},
           {"number": 20, "title": "y", "labels": [{"name": "remedied"}]}]
    got = queue.mechanic_items(iss, "acme/home")
    t("needs-you-lists-an-ambiguous-remedy", [(18, "ambiguous"), (20, "remedy")], [(i["ref"], i["kind"]) for i in got])
    t("needs-you-an-ambiguous-one-says-so", True, got[0]["title"].startswith("two mechanics answered"))
    mdir = os.path.join(FLEETS, "mechanic")
    t("needs-you-no-give-up-no-item", None, queue.service_gave_up(mdir))
    os.makedirs(os.path.join(mdir, "service"), exist_ok=True)
    with open(os.path.join(mdir, "service", "gave-up"), "w") as f:
        f.write("5 2026-12-11T10:00:00Z\n")
    g = queue.service_gave_up(mdir) or {}
    t("needs-you-lists-the-give-up", ("mechanic", "service", "service-gave-up", "2026-12-11T10:00:00Z", ["dismiss"]),
      (g.get("source"), g.get("kind"), g.get("ref"), g.get("at"), g.get("actions")))
    t("needs-you-the-give-up-says-no-mechanic-answers", True, "no mechanic answers diagnoses" in g.get("title", ""))
    # Dismissing it is `crew mechanic service retry`.
    ran = []
    real = queue.subprocess.run
    queue.subprocess.run = lambda argv, **kw: ran.append(argv[1:]) or type("P", (), {"returncode": 0, "stdout": b"cleared"})()
    try:
        st, _js = queue.dismiss("service-gave-up", "op")
    finally:
        queue.subprocess.run = real
    t("needs-you-dismissing-the-give-up-retries", (200, [[queue.CLI, "mechanic", "service", "retry"]]), (st, ran))
finally:
    shutil.rmtree(TMP, ignore_errors=True)

print("remedy: passed %d, failed %d" % (passed, len(failures)))
sys.exit(1 if failures else 0)
