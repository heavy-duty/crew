#!/usr/bin/env python3
"""The bus type `diagnosis` (#994: the sentinel as a service), offline:
GitHub is a function the test answers.

Covered: the registry (the sentinel's service stream only); the bus refusing
a diagnosis from any box stream (a sentinel box's included) and from the
mechanic's service stream, and a remedy from the sentinel's; floor/services.py
(the sentinel's switch in its own chair fleet only, a role only for a stream
this floor configured); the message read again (repo, staged finding,
vocabulary, remedy only with needs-action, target only with a remedy, staged
AND a project member now, the text rule shared with the MCP server); the post
as the App (opens `diagnosis: <id>`; updates only the App's own open one, by
exact login and Bot — never a stranger's issue of that title; swaps the
verdict label; a remedied one gets a comment, its body and labels kept; the
marker last, never `crew-remedy`; a retry after a lost answer finishes
without a second issue or comment); the outcome recorded once; the accept
hook; a restart, which re-queues every unanswered diagnosis.
"""

import importlib.util
import json
import os
import shutil
import sys
import tempfile
import time

TMP = tempfile.mkdtemp(prefix="crew-diagnosis-test.")
os.environ["CREW_ENGINE_DIR"] = os.path.join(TMP, "state", "engine")
os.environ["CREW_HOST_STATE_DIR"] = os.path.join(TMP, "state")
os.environ["CREW_MAINTAIN_DIR"] = os.path.join(TMP, "state", "maintain")
os.environ["CREW_CONFIG_DIR"] = os.path.join(TMP, "fleets", "sentinel")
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
SENT = os.environ["CREW_CONFIG_DIR"]
with open(os.path.join(SENT, "repos.txt"), "w") as f:
    f.write("acme/home\n")

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "server"))
from floor import bus, diagnosis, remedy, services, store  # noqa: E402

spec = importlib.util.spec_from_file_location("mcp_sentinel", os.path.join(ROOT, "shared", "bin", "crew-mcp-sentinel.py"))
mcp = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mcp)

failures = []
passed = 0


def t(name, want, got):
    global passed
    if want == got:
        passed += 1
        print("ok   diagnosis: " + name)
    else:
        failures.append(name)
        print("FAIL diagnosis: %s  — expected [%r] got [%r]" % (name, want, got))


APP = "crew-engine[bot]"
FID = "silent:b1"
STAGE = {"home": "acme/home", "findings": {FID: "2026-12-11T09:00:00Z", "limited:b2": "2026-12-11T09:30:00Z"},
         "boxes": {"b1", "b2", "s1", "gone"}}
WAKE = "20261211T090000Z-42"


def mid(n, hh="10"):
    """A message id as the server writes it: its time first."""
    return "20261211T%s00%02d.000001.1.ab" % (hh, n)
MEMBERS = {"b1": "site", "b2": "site"}
KEY = "hostbox/crew-svc-sentinel-host"


def msg(**kw):
    m = {"type": "diagnosis", "repo": "acme/home", "finding": FID, "verdict": "needs-action", "remedy": "restart",
         "target": "b1", "summary": "b1 has not ticked for 40 minutes", "body": "its duty log stops at 09:20; ruled out a limit",
         "wake": WAKE}
    m.update(kw)
    return {k: v for k, v in m.items() if v is not None}


def refusal(m, stage=STAGE, members=MEMBERS):
    try:
        diagnosis.parse(m, "acme/home", stage, members)
        return "accepted"
    except diagnosis.Refused as e:
        return str(e)


def issue(n, title, login=APP, typ="Bot", labels=("diagnosis", "needs-action"), body="old"):
    return {"number": n, "title": title, "state": "open", "body": body, "user": {"login": login, "type": typ},
            "labels": [{"name": x} for x in labels]}


class GH:
    """A stub GitHub: the home's open diagnoses, their comments, and what was written."""

    def __init__(self, issues=(), fail=None, lost=()):
        self.issues = [dict(i) for i in issues]
        self.comments = {}
        self.calls = []
        self.fail = fail or {}
        self.lost = set(lost)
        self.next = 100

    def get(self, n):
        return next(i for i in self.issues if i["number"] == n)

    def __call__(self, method, path, token, body=None):
        self.calls.append((method, path.split("?")[0], body))
        for (m, frag), st in self.fail.items():
            if m == method and frag in path:
                return st if isinstance(st, tuple) else (st, None)
        if any(m == method and frag in path for m, frag in self.lost):
            self.lost = {k for k in self.lost if not (k[0] == method and k[1] in path)}
            self.__call__(method, path, token, body)
            self.calls.pop()
            return 0, None
        p = path.split("?")[0]
        if method == "GET" and p == "/repos/acme/home/issues":
            page = int(path.split("page=")[-1])
            rows = [i for i in self.issues if "diagnosis" in [x["name"] for x in i["labels"]]]
            return 200, rows[(page - 1) * 100:page * 100]
        if method == "POST" and p == "/repos/acme/home/issues":
            self.next += 1
            self.issues.append(issue(self.next, body["title"], labels=body["labels"], body=body["body"]))
            return 201, {"number": self.next}
        parts = p.split("/")
        n = int(parts[5]) if len(parts) > 5 else 0
        if method == "PATCH" and len(parts) == 6:
            self.get(n)["body"] = body["body"]
            return 200, {}
        if method == "GET" and p.endswith("/comments"):
            return 200, list(self.comments.get(n, []))
        if method == "POST" and p.endswith("/comments"):
            self.comments.setdefault(n, []).append({"body": body["body"], "user": {"login": APP, "type": "Bot"}})
            return 201, {}
        if method == "POST" and p.endswith("/labels"):
            have = [x["name"] for x in self.get(n)["labels"]]
            self.get(n)["labels"] += [{"name": x} for x in body["labels"] if x not in have]
            return 200, []
        if method == "DELETE" and "/labels/" in p:
            self.get(n)["labels"] = [x for x in self.get(n)["labels"] if x["name"] != parts[-1]]
            return 200, []
        return 404, None

    def writes(self):
        return [c for c in self.calls if c[0] != "GET"]


def token(_repo):
    return {"token": "ghs_x", "actor": APP}


try:
    # --- the registry and the bus ----------------------------------------------
    diagnosis.register()
    remedy.register()
    t("registered-from-the-service-stream", "service", bus.TYPES["diagnosis"]["via"])
    t("registered-for-the-sentinel-only", {"sentinel"}, bus.TYPES["diagnosis"]["roles"])
    raw = json.dumps(dict(msg(), id="j1")).encode()
    t("a-sentinel-box-may-not-post-one", ("rejected", "'diagnosis' is taken only from a role service's own outbox, never from a box"),
      bus.judge(raw, ["sentinel"], via="box")[1:])
    t("the-mechanic-service-may-not-post-one", "rejected", bus.judge(raw, ["mechanic"], via="service")[1])
    t("...because of its role", "role mechanic may not send 'diagnosis' (allowed: sentinel)", bus.judge(raw, ["mechanic"], via="service")[2])
    t("the-sentinel-service-may", "accepted", bus.judge(raw, ["sentinel"], via="service")[1])
    rem = json.dumps({"type": "remedy", "repo": "acme/home", "ref": "issue/7", "action": "none", "body": "x",
                      "id": "j2"}).encode()
    t("the-sentinel-service-may-not-post-a-remedy", "rejected", bus.judge(rem, ["sentinel"], via="service")[1])
    t("...the mechanic service may", "accepted", bus.judge(rem, ["mechanic"], via="service")[1])

    # --- the switch and the role ------------------------------------------------
    t("no-switch-no-service", [], services.configured())
    with open(os.path.join(SENT, "fleet.conf"), "w") as f:
        f.write("SENTINEL_SERVICE_BOX=hostbox\n")
    t("its-switch-in-its-chair-fleet", [("hostbox", "sentinel", "host")], services.configured())
    t("the-role-of-its-stream", ["sentinel"], services.roles_for(KEY))
    t("no-role-for-a-stream-in-another-box", [], services.roles_for("otherbox/crew-svc-sentinel-host"))
    t("no-role-for-the-mechanic-user-this-floor-did-not-configure", [],
      services.roles_for("hostbox/crew-svc-mechanic-host"))
    t("the-mechanic-fleet-collects-no-sentinel", [], services.configured(os.path.join(FLEETS, "mechanic")))
    with open(os.path.join(FLEETS, "mechanic", "fleet.conf"), "w") as f:
        f.write("MECHANIC_SERVICE_BOX=hostbox\n")
    t("the-sentinel-floor-gives-no-mechanic-role", [], services.roles_for("hostbox/crew-svc-mechanic-host"))
    t("the-mechanic-floor-gives-no-sentinel-role", [],
      services.roles_for(KEY, os.path.join(FLEETS, "mechanic")))
    t("staged-path", os.path.join(SENT, "service", "sentinel-staged.json"), services.staged_path("sentinel"))

    # --- the message read again -------------------------------------------------
    t("valid", "accepted", refusal(msg()))
    t("another-repo", "repo must be the sentinel's home, acme/home", refusal(msg(repo="acme/other")))
    t("staging-of-another-home", "the host's staging names another home (acme/x)",
      refusal(msg(), stage=dict(STAGE, home="acme/x")))
    t("a-finding-not-staged", "held-long:b1 is not a finding the host staged", refusal(msg(finding="held-long:b1")))
    t("a-finding-that-is-no-id", "finding must be a finding id (kind:subject)", refusal(msg(finding="x y")))
    t("a-verdict-out-of-the-vocabulary", "the verdict is one of no-action, needs-action, needs-human",
      refusal(msg(verdict="reboot")))
    t("a-remedy-without-needs-action", "only a needs-action verdict names a remedy",
      refusal(msg(verdict="no-action", target=None)))
    t("needs-action-without-a-remedy", "a needs-action verdict names its remedy", refusal(msg(remedy=None, target=None)))
    t("a-remedy-out-of-the-vocabulary", "the remedy is one of hold, restart, restage, drain", refusal(msg(remedy="reboot")))
    t("a-target-without-a-remedy", "only a remedy takes a target",
      refusal(msg(verdict="needs-human", remedy=None)))
    t("a-target-not-staged", "'b9' is not a box the host staged", refusal(msg(target="b9")))
    t("a-staged-target-no-longer-a-member", "'gone' is no project fleet's member", refusal(msg(target="gone")))
    t("a-chair-target", "'s1' is no project fleet's member", refusal(msg(target="s1")))
    t("no-target-is-fine", "accepted", refusal(msg(target=None)))
    t("an-action-line-in-the-analysis", "the analysis may not carry a `crew-action:` line: the sentinel never names an action line",
      refusal(msg(body="fine\ncrew-action: restart b1")))
    t("the-engine-s-marker-in-the-analysis", "the analysis may not carry a `<!-- crew-` marker: those are the engine's",
      refusal(msg(body="x\n<!-- crew-remedy 1 -->")))
    t("a-two-line-summary", "the summary is one line", refusal(msg(summary="a\nb")))
    t("a-control-character", "the summary may not carry control characters", refusal(msg(summary="a\x1bb")))
    t("an-analysis-past-its-size", "the analysis is 6001 characters; at most 6000", refusal(msg(body="x" * 6001)))
    for s in ("ok text", "a\ncrew-action: none", "<!--crew-x", "a\x00b", "x" * 6001, "", "  "):
        t("the-text-rule-agrees-with-the-server: %r" % s[:12],
          mcp.text_problem(s, "the analysis", 6000), diagnosis.text_problem(s, "the analysis", 6000))
    t("the-vocabularies-agree-with-the-server", (mcp.VERDICTS, mcp.REMEDIES, mcp.FINDING_RE.pattern),
      (diagnosis.VERDICTS, diagnosis.REMEDIES, diagnosis.FINDING_RE.pattern))

    # --- the post, as the App ---------------------------------------------------
    ask = diagnosis.parse(msg(body="ruled out ``` and <details>"), "acme/home", STAGE, MEMBERS)
    gh = GH()
    res = diagnosis.post(ask, "m1", gh=gh, token_of=token)
    t("opens-one", ("posted", "opened"), (res["outcome"], res.get("how")))
    new = gh.issues[-1]
    t("titled-by-the-finding", "diagnosis: silent:b1", new["title"])
    t("labelled-diagnosis-and-the-verdict", ["diagnosis", "needs-action"], [x["name"] for x in new["labels"]])
    t("the-marker-last", True, new["body"].endswith("\n<!-- crew-diagnosis m1 -->"))
    t("never-a-remedy-marker", -1, new["body"].find("crew-remedy"))
    t("the-head-says-the-host-s-facts", True,
      new["body"].startswith("**Finding:** `silent:b1` · **Verdict:** `needs-action` · **Recommended remedy:** `restart b1`"))
    t("the-text-fenced-longer-than-its-backticks", True, "\n````text\n" in new["body"])
    t("a-retry-finds-its-own-and-opens-nothing", (1, "updated", 0),
      (len(gh.issues), diagnosis.post(ask, "m1", gh=gh, token_of=token)["how"],
       len([c for c in gh.writes() if c[0] == "PATCH"])))

    # A lost answer: the issue was opened; asked again, it is not opened twice.
    gh = GH(lost={("POST", "/repos/acme/home/issues")})
    try:
        diagnosis.post(ask, "m2", gh=gh, token_of=token)
        t("a-lost-open-is-a-retry", "Retry", "none")
    except diagnosis.Retry:
        t("a-lost-open-is-a-retry", 1, 1)
    diagnosis.post(ask, "m2", gh=gh, token_of=token)
    t("a-lost-open-retried-opens-one", 1, len(gh.issues))

    # Updates the App's own open one: body rewritten, verdict swapped.
    gh = GH([issue(5, "diagnosis: silent:b1")])
    na = diagnosis.parse(msg(verdict="no-action", remedy=None, target=None), "acme/home", STAGE, MEMBERS)
    res = diagnosis.post(na, "m3", gh=gh, token_of=token)
    t("updates-the-app-s-own", ("updated", 5), (res["how"], res["issue"]))
    t("its-body-rewritten", True, gh.get(5)["body"].endswith("<!-- crew-diagnosis m3 -->"))
    t("its-verdict-swapped", ["diagnosis", "no-action"], sorted(x["name"] for x in gh.get(5)["labels"]))
    t("no-new-issue", 1, len(gh.issues))

    # Never a stranger's issue of that title: not a User named like the App,
    # not another Bot, not a title that is only close. The App opens its own.
    for name, strange in (("a-user-named-like-the-app", issue(5, "diagnosis: silent:b1", typ="User")),
                          ("another-bot", issue(5, "diagnosis: silent:b1", login="other[bot]")),
                          ("a-close-title", issue(5, "diagnosis: silent:b1 ")),
                          ("a-person", issue(5, "diagnosis: silent:b1", login="mallory", typ="User"))):
        gh = GH([strange])
        res = diagnosis.post(ask, "m4", gh=gh, token_of=token)
        t("never-updates-%s" % name, ("opened", "old", ["diagnosis", "needs-action"], 0),
          (res["how"], gh.get(5)["body"], [x["name"] for x in gh.get(5)["labels"]],
           len([c for c in gh.writes() if "/issues/5" in c[1]])))

    # A remedied one: a comment, its body and labels kept; once.
    gh = GH([issue(6, "diagnosis: silent:b1", labels=("diagnosis", "needs-action", "remedied", "proposal"))])
    res = diagnosis.post(na, "m5", gh=gh, token_of=token)
    t("a-remedied-one-gets-a-comment", ("commented", "old"), (res["how"], gh.get(6)["body"]))
    t("its-labels-left-as-they-are", ["diagnosis", "needs-action", "proposal", "remedied"],
      sorted(x["name"] for x in gh.get(6)["labels"]))
    t("the-comment-ends-in-the-marker", True, gh.comments[6][0]["body"].endswith("<!-- crew-diagnosis m5 -->"))
    diagnosis.post(na, "m5", gh=gh, token_of=token)
    t("a-retry-comments-once", 1, len(gh.comments[6]))
    # The comment is never an action remedy_pass would read from the App.
    t("the-comment-is-no-engine-remedy", None, remedy.engine_remedy(gh.comments[6][0], APP))

    # GitHub not answering: Retry; a plain refusal is final.
    try:
        diagnosis.post(ask, "m6", gh=GH(fail={("GET", "/repos/acme/home/issues"): 502}), token_of=token)
        got = "none"
    except diagnosis.Retry:
        got = "Retry"
    t("a-5xx-is-a-retry", "Retry", got)
    try:
        diagnosis.post(ask, "m6", gh=GH(fail={("POST", "/repos/acme/home/issues"): 403}), token_of=token)
        got = "none"
    except diagnosis.Retry:
        got = "Retry"
    except diagnosis.Refused:
        got = "Refused"
    t("a-plain-403-is-final", "Refused", got)
    try:
        diagnosis.post(ask, "m6", gh=GH(), token_of=lambda r: None)
        got = "none"
    except diagnosis.Refused as e:
        got = e.kind
    t("no-app-is-an-error", "error", got)

    # The App takes over the sentinel box's own diagnosis (its login, a User):
    # switching the service on never leaves two issues for one finding.
    gh = GH([issue(7, "diagnosis: silent:b1", login="sent-bot", typ="User")])
    res = diagnosis.post(ask, "m7", gh=gh, token_of=token, boxes={"sent-bot"})
    t("updates-the-sentinel-box-s-own", ("updated", 7, 1), (res["how"], res["issue"], len(gh.issues)))
    t("...its-body-the-app-s-now", True, gh.get(7)["body"].endswith("<!-- crew-diagnosis m7 -->"))
    gh = GH([issue(7, "diagnosis: silent:b1", login="sent-bot", typ="User")])
    t("...but-not-when-it-is-not-a-sentinel-box-s", "opened",
      diagnosis.post(ask, "m7", gh=gh, token_of=token, boxes={"other-bot"})["how"])
    conn = store.connect(os.environ["CREW_FLOOR_STORE"])
    with conn:
        conn.execute("INSERT OR REPLACE INTO state_files (box, name, content) VALUES (?,?,?)", ("s1", ".identity", "Sent-Bot\n"))
        conn.execute("INSERT OR REPLACE INTO state_files (box, name, content) VALUES (?,?,?)", ("b1", ".identity", "builder-bot\n"))
    conn.close()
    t("the-sentinel-boxes-logins-from-the-store", {"sent-bot"}, diagnosis.box_logins())

    # A remedy that ran or was refused (remedied and done) is finished: the
    # next diagnosis is a new issue the mechanic sees, never a comment on it.
    gh = GH([issue(8, "diagnosis: silent:b1", labels=("diagnosis", "needs-action", "remedied", "done"))])
    res = diagnosis.post(ask, "m8", gh=gh, token_of=token, boxes=set())
    t("a-finished-one-gets-a-new-issue", ("opened", 2, "old"), (res["how"], len(gh.issues), gh.get(8)["body"]))

    # An older message (a retry that waited) never overwrites a newer one.
    gh = GH([issue(9, "diagnosis: silent:b1", body="new\n\n<!-- crew-diagnosis %s -->" % mid(30, "11"))])
    res = diagnosis.post(na, mid(1), gh=gh, token_of=token, boxes=set())
    t("an-older-message-is-not-written-over-a-newer", ("superseded", True, 0),
      (res["how"], gh.get(9)["body"].startswith("new"), len(gh.writes())))
    res = diagnosis.post(na, mid(31, "11"), gh=gh, token_of=token, boxes=set())
    t("...a-newer-one-is", ("updated", True), (res["how"], gh.get(9)["body"].endswith(mid(31, "11") + " -->")))

    # The listing is read past its first page.
    many = [issue(200 + i, "diagnosis: other:x%d" % i) for i in range(150)] + [issue(5, "diagnosis: silent:b1")]
    gh = GH(many)
    res = diagnosis.post(na, "m9", gh=gh, token_of=token, boxes=set())
    t("the-listing-is-read-past-page-one", ("updated", 5, 151), (res["how"], res["issue"], len(gh.issues)))
    t("...two-pages-read", 2, len([c for c in gh.calls if c[0] == "GET" and c[1] == "/repos/acme/home/issues"]))

    # The marker counts only at the end of the body.
    t("carries-only-at-the-end", (True, False, True),
      (diagnosis.carries({"body": "x\n<!-- crew-diagnosis m1 -->"}, "m1"),
       diagnosis.carries({"body": "<!-- crew-diagnosis m1 -->\nmore"}, "m1"),
       diagnosis.carries({"body": "x\r\n<!-- crew-diagnosis m1 -->\r\n"}, "m1")))

    # --- the service: handle, the outcome once, the hook, recover -----------------
    path = os.environ["CREW_FLOOR_STORE"]
    gh = GH()
    res = diagnosis.handle("hostbox/crew-svc-sentinel-host", mid(1), msg(), path=path, home="acme/home", stage=STAGE,
                           members=MEMBERS, gh=gh, token_of=token)
    t("handle-posts", "posted", res["outcome"])
    t("handle-answers-once", None, diagnosis.handle("hostbox/crew-svc-sentinel-host", mid(1), msg(), path=path,
                                                    home="acme/home", stage=STAGE, members=MEMBERS, gh=gh,
                                                    token_of=token))
    res = diagnosis.handle(KEY, mid(2), msg(finding="held-long:b1"), path=path, home="acme/home", stage=STAGE,
                           members=MEMBERS, gh=GH(), token_of=token)
    t("handle-refuses-an-unstaged-finding", "refused", res["outcome"])
    t("handle-with-no-staging-on-the-host-refuses", "refused",
      diagnosis.handle(KEY, mid(3), msg(), path=path, home="acme/home", members=MEMBERS, gh=GH(),
                       token_of=token)["outcome"])
    later = []
    res = diagnosis.handle(KEY, mid(4), msg(), path=path, home="acme/home", stage=STAGE, members=MEMBERS,
                           gh=GH(fail={("GET", "/repos/acme/home/issues"): 502}), token_of=token,
                           retry=lambda a: later.append(a))
    t("a-5xx-is-asked-again", ("retrying", [1]), (res["outcome"], later))
    # Accepted is handed (the ledger): marked before the post, never when refused.
    marks = []
    diagnosis.handle(KEY, mid(7), msg(), path=path, home="acme/home", stage=STAGE, members=MEMBERS, gh=GH(),
                     token_of=token, mark=lambda r, k: marks.append((r, k)))
    diagnosis.handle(KEY, mid(8), msg(finding="held-long:b1"), path=path, home="acme/home", stage=STAGE,
                     members=MEMBERS, gh=GH(), token_of=token, mark=lambda r, k: marks.append((r, k)))
    t("an-accepted-diagnosis-marks-its-opening-handed", [("sentinel", "silent:b1 2026-12-11T09:00:00Z")], marks)
    t("...the-real-ledger", True, services.mark_handed("sentinel", "silent:b1 2026-12-11T09:00:00Z")
      if os.makedirs(os.path.join(SENT, "service"), exist_ok=True) is None else False)
    t("a-message-id-the-server-never-writes-is-refused", "refused",
      diagnosis.handle(KEY, "h9", msg(), path=path, home="acme/home", stage=STAGE, members=MEMBERS, gh=GH(),
                       token_of=token)["outcome"])
    t("a-message-from-the-future-is-refused", "refused",
      diagnosis.handle(KEY, "29991231T000000.000001.1.ab", msg(), path=path, home="acme/home", stage=STAGE,
                       members=MEMBERS, gh=GH(), token_of=token)["outcome"])
    # Checked against ITS wake's staging, kept by the host: a later wake
    # restaged (sentinel-staged.json without the finding) loses nothing.
    sd = os.path.join(SENT, "service", "staged.d")
    os.makedirs(sd, exist_ok=True)
    with open(os.path.join(sd, WAKE + ".json"), "w") as f:
        json.dump({"home": "acme/home", "wake": WAKE, "boxes": ["b1", "b2"],
                   "findings": [{"id": FID, "since": "2026-12-11T09:00:00Z"}]}, f)
    with open(os.path.join(SENT, "service", "sentinel-staged.json"), "w") as f:
        json.dump({"home": "acme/home", "wake": "20261211T100000Z-7", "boxes": [], "findings": []}, f)
    t("staged-by-its-wake", {FID: "2026-12-11T09:00:00Z"}, diagnosis.staged(WAKE)["findings"])
    res = diagnosis.handle(KEY, mid(9), msg(), path=path, home="acme/home", members=MEMBERS, gh=GH(),
                           token_of=token, mark=lambda r, k: None)
    t("a-diagnosis-after-the-next-wake-is-checked-against-its-own", "posted", res["outcome"])
    t("a-wake-the-host-never-kept-is-refused", "refused",
      diagnosis.handle(KEY, mid(10), msg(wake="20261211T080000Z-1"), path=path, home="acme/home", members=MEMBERS,
                       gh=GH(), token_of=token)["outcome"])
    t("a-wake-that-is-no-id-is-refused", "refused",
      diagnosis.handle(KEY, mid(11), msg(wake="../../x"), path=path, home="acme/home", members=MEMBERS,
                       gh=GH(), token_of=token)["outcome"])
    t("...and-nothing-recorded-meanwhile", False, diagnosis.rerun.answered(KEY, mid(4), path, kind=diagnosis.OUTCOME))

    class Asks:
        def __init__(self):
            self.jobs = []

        def submit(self, key, job, what):
            self.jobs.append((key, job, what))
            return True

    a = Asks()
    t("the-hook-takes-a-diagnosis", True, diagnosis.on_message(KEY, "diagnosis", msg(), mid(5), asks=a))
    t("the-hook-leaves-a-remedy", False, diagnosis.on_message(KEY, "remedy", msg(), mid(6), asks=a))
    t("the-hook-queued-one", 1, len(a.jobs))

    # recover: an accepted diagnosis with no outcome is queued again.
    conn = store.connect(path)
    with conn:
        conn.execute("INSERT INTO events (at, kind, box, type, verdict, msg_id, payload) VALUES (?,?,?,?,?,?,?)",
                     (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), "bus-message", KEY, "diagnosis",
                      "accepted", mid(21), json.dumps(msg())))
        conn.execute("INSERT INTO events (at, kind, box, type, verdict, msg_id, payload) VALUES (?,?,?,?,?,?,?)",
                     ("2020-01-01T00:00:00Z", "bus-message", KEY, "diagnosis", "accepted", mid(22), json.dumps(msg())))
    conn.close()
    a = Asks()
    t("recover-queues-the-unanswered", 1, diagnosis.recover(asks=a, path=path))
    t("recover-answers-a-stale-one-error", True, diagnosis.rerun.answered(KEY, mid(22), path, kind=diagnosis.OUTCOME))

    # --- Needs you: the sentinel service's give-up, and Dismiss retrying it -------
    from floor import queue
    t("needs-you-no-give-up-no-item", None, queue.service_gave_up(SENT, "sentinel"))
    os.makedirs(os.path.join(SENT, "service"), exist_ok=True)
    with open(os.path.join(SENT, "service", "gave-up"), "w") as f:
        f.write("5 2026-12-11T10:00:00Z\n")
    g = queue.service_gave_up(SENT, "sentinel") or {}
    t("needs-you-lists-the-give-up", ("sentinel", "service", "sentinel-service-gave-up", ["dismiss"]),
      (g.get("source"), g.get("kind"), g.get("ref"), g.get("actions")))
    t("needs-you-the-give-up-says-no-sentinel-answers", True, "no sentinel answers findings" in g.get("title", ""))
    ran = []
    real = queue.subprocess.run
    queue.subprocess.run = lambda argv, **kw: ran.append(argv[1:]) or type("P", (), {"returncode": 0, "stdout": b"ok"})()
    try:
        st, _js = queue.dismiss("sentinel-service-gave-up", "op")
        st2, _js = queue.dismiss("service-gave-up", "op")
    finally:
        queue.subprocess.run = real
    t("needs-you-dismissing-it-retries-the-sentinel", (200, [queue.CLI, "sentinel", "service", "retry"]), (st, ran[0]))
    t("needs-you-the-mechanic-s-ref-still-retries-the-mechanic", (200, [queue.CLI, "mechanic", "service", "retry"]),
      (st2, ran[1]))
finally:
    shutil.rmtree(TMP, ignore_errors=True)

print("diagnosis: passed %d, failed %d" % (passed, len(failures)))
sys.exit(1 if failures else 0)
