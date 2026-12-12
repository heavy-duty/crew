#!/usr/bin/env python3
"""The bus type `rerun` (#985), offline: GitHub is a function the test
answers, and the pinned ceremony's actions/ci-rerun/ci-rerun.sh is a stub
that records how it was run and prints ceremony 0.8.0's own outcome lines.

Covered: the registry (builders only, every field); reading the ask; the
limits (a rerun or gate 4 spends the head and the pull request's day; the
engine's refusals, the retryable gates 2 and 3, and errors spend only the
sender's hour, so no builder can lock another's pull request out; a
malformed or limited ask spends nothing); the run ceremony's pick_run would
choose, and the evidence it reads; the named run verified (at the head, a
pull-request event, never a release, deploy or housekeeping workflow, a
concluded first-attempt failure, the one ceremony would pick); a started
marker read only from a Bot or the App, past the first page; the label set
when the builder has not, and taken off whenever the script did not (a
refusal, an error, a timeout, a script that never ran, a start whose
bookkeeping failed); ci-rerun.sh's environment; its outcome read (a run
other than the named one is never called started); the repository's
maintain lock; the sender's login from the host's pool only; the outcome
recorded once with its reply; the accept hook; the message id the bus hands
its hooks; and a restart, which re-queues every unanswered ask.
"""

import base64
import fcntl
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time

TMP = tempfile.mkdtemp(prefix="crew-rerun-test.")
os.environ["CREW_ENGINE_DIR"] = os.path.join(TMP, "state", "engine")
os.environ["CREW_HOST_STATE_DIR"] = os.path.join(TMP, "state")
os.environ["CREW_MAINTAIN_DIR"] = os.path.join(TMP, "state", "maintain")
os.environ["CREW_CONFIG_DIR"] = os.path.join(TMP, "config")
os.environ["CREW_FLEETS_DIR"] = os.path.join(TMP, "no-fleets")
os.environ["CREW_ETC_DIR"] = os.path.join(TMP, "etc")
os.environ["CREW_FLOOR_STORE"] = os.path.join(TMP, "fleet.sqlite")
os.environ["CREW_GITHUB_API"] = "http://127.0.0.1:9"
# An Actions step's variables: ci-rerun.sh must never see them.
os.environ["GITHUB_WORKFLOW"] = "ci"
os.environ["GITHUB_RUN_ID"] = "999"
os.environ["GITHUB_TOKEN"] = "ghp_AMBIENT"
os.makedirs(os.environ["CREW_CONFIG_DIR"])
for name in ("fleet.roster", "fleet.conf"):
    open(os.path.join(os.environ["CREW_CONFIG_DIR"], name), "w").close()
with open(os.path.join(os.environ["CREW_CONFIG_DIR"], "fleet.conf"), "w") as f:
    f.write("FLEET_REPO=acme/site\n")

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "server"))
from floor import bus, maintain, rerun, store  # noqa: E402

failures = []
passed = 0


def t(name, want, got):
    global passed
    if want == got:
        passed += 1
        print("ok   rerun: " + name)
    else:
        failures.append(name)
        print("FAIL rerun: %s  — expected [%r] got [%r]" % (name, want, got))


HEAD = "a" * 40
OTHER = "b" * 40
REPOS = ["acme/site"]
CER = os.path.join(TMP, "ceremony")
TREE = os.path.join(TMP, "tree")
LOG = os.path.join(TMP, "ci-rerun.log")
CTL = os.path.join(TMP, "ci-rerun.ctl")
os.makedirs(os.path.join(CER, "actions", "ci-rerun"))
os.makedirs(os.path.join(TREE, ".github"))
with open(os.path.join(TREE, ".github", "labels.conf"), "w") as f:
    f.write("driver=crew\npanel[builder-1]=rev-1\n")
with open(os.path.join(CER, "actions", "ci-rerun", "ci-rerun.sh"), "w") as f:
    f.write(r'''#!/usr/bin/env bash
{ echo "PWD $PWD"; env | grep -E '^(REPO|PR_NUMBER|ACTOR|EVENT_LABEL|LABELS_CONF|SELF_WORKFLOW|GH_TOKEN|GITHUB_[A-Z_]*)=' | sort; } >>"$CI_RERUN_LOG"
case "$(cat "$CI_RERUN_CTL")" in
  started) echo "ci-rerun: started attempt 2 of ci (run 555) at $(printf a%.0s {1..40}); rerun-owed removed" ;;
  other)   echo "ci-rerun: started attempt 2 of ci (run 556) at $(printf a%.0s {1..40}); rerun-owed removed" ;;
  verdict) echo "ci-rerun: refused at $(printf a%.0s {1..40}): gate verdict (actor=builder-1 evidence=aaaa run=555 conclusion=cancelled attempt=1)"
           echo "::warning::ci-rerun: refused" ;;
  actor)   echo "ci-rerun: refused at $(printf a%.0s {1..40}): gate actor (actor=builder-1)" ;;
  allow)   echo "ci-rerun: refused at $(printf a%.0s {1..40}): gate allowance (attempt=2)" ;;
  nocomm)  echo "ci-rerun: refused at $(printf a%.0s {1..40}): gate verdict (run=555)"
           echo "ci-rerun: the refusal comment could not be posted" >&2; exit 1 ;;
  nolabel) echo "ci-rerun: rerun-owed could not be removed" >&2; exit 1 ;;
  apifail) echo "ci-rerun: the rerun of 555 could not be started" >&2; exit 1 ;;
  sleep)   exec sleep 30 ;;
  *)       echo "ci-rerun: missing config" >&2; exit 2 ;;
esac
''')
os.environ["CI_RERUN_LOG"] = LOG
os.environ["CI_RERUN_CTL"] = CTL
TOK = {"token": "ghs_APP", "actor": "crew-engine[bot]"}
EVIDENCE_AT = "2026-12-09T10:00:00Z"


def fake_prepare(repo):
    return TOK, {"driver": "crew", "pin": "0.8.0"}, CER, TREE


def comment(body, login="builder-1", kind="User", at=EVIDENCE_AT):
    return {"user": {"login": login, "type": kind}, "body": body, "created_at": at}


def wrun(rid=555, name="ci", path=".github/workflows/ci.yml", event="pull_request", conclusion="failure",
         attempt=1, head=HEAD, made="2026-12-09T09:00:00Z", status="completed"):
    return {"id": rid, "name": name, "path": path, "event": event, "status": status, "conclusion": conclusion,
            "run_attempt": attempt, "head_sha": head, "created_at": made, "run_started_at": made}


EVID = comment("\U0001f501 rerun owed at head `%s`\n\ninfra: 429 on checkout" % HEAD)


class GH:
    """GitHub, answered: the pull request, the run, the runs at the head,
    the comments (paged), the label writes."""

    def __init__(self, head=HEAD, author="builder-1", labels=(), run=None, runs=None, comments=None,
                 pr_status=200, run_status=200, label_status=200, comments_status=200, runs_status=200,
                 runs_after=None):
        self.calls = []
        self.head, self.author, self.labels = head, author, list(labels)
        self.run = run or wrun()
        self.runs = runs if runs is not None else [
            self.run, wrun(rid=600, name="housekeeping", conclusion=None, status="in_progress",
                           made="2026-12-09T10:00:05Z"), wrun(rid=400, name="lint", conclusion="success",
                                                             made="2026-12-09T09:30:00Z")]
        self.comments = comments if comments is not None else [EVID]
        self.pr_status, self.run_status, self.label_status = pr_status, run_status, label_status
        self.comments_status, self.runs_status = comments_status, runs_status
        self.runs_after, self.runs_reads = runs_after, 0

    def __call__(self, method, path, token, body=None):
        self.calls.append((method, path, token, body))
        if method == "GET" and "/comments?" in path:
            page = int(path.rsplit("page=", 1)[1])
            return self.comments_status, self.comments[(page - 1) * 100:page * 100]
        if method == "GET" and "/pulls/" in path:
            return self.pr_status, {"head": {"sha": self.head}, "user": {"login": self.author},
                                    "labels": [{"name": n} for n in self.labels]}
        if method == "GET" and "/actions/runs?" in path:
            self.runs_reads += 1
            if self.runs_reads > 1 and self.runs_after is not None:
                return self.runs_status, {"workflow_runs": self.runs_after}
            return self.runs_status, {"workflow_runs": self.runs}
        if method == "GET" and "/actions/runs/" in path:
            return self.run_status, self.run
        if method == "POST" and path.endswith("/labels"):
            return self.label_status, []
        if method == "DELETE":
            return 200, None
        return 404, None

    def writes(self):
        return [(m, p) for m, p, _t, _b in self.calls if m != "GET"]


ADD = ("POST", "/repos/acme/site/issues/12/labels")
DEL = ("DELETE", "/repos/acme/site/issues/12/labels/rerun-owed")


def ctl(mode):
    with open(CTL, "w") as f:
        f.write(mode)
    open(LOG, "w").close()


def logged():
    with open(LOG) as f:
        return dict(ln.rstrip("\n").split("=", 1) if "=" in ln else ln.rstrip("\n").split(" ", 1) for ln in f if ln.strip())


def svc(gh=None, **kw):
    return rerun.service("acme/site", 12, HEAD, 555, "builder-1", prepare_fn=fake_prepare, gh=gh or GH(), **kw)


def raised(fn):
    """(kind, reason, gate, spends) of the Refused FN raised, or a tuple that
    says it did not: never None, so a test reads a refusal explicitly."""
    try:
        got = fn()
    except rerun.Refused as e:
        return (e.kind, str(e), e.gate, e.spends)
    return ("NOT REFUSED", repr(got), None, None)


try:
    store.init()

    # --- the registry ----------------------------------------------------------------------
    rerun.register()
    ok = json.dumps({"type": "rerun", "repo": "acme/site", "ref": "pr/12", "head": HEAD, "run": "555"}).encode()
    t("registry-a-builder-may-ask", "accepted", bus.judge(ok, ["builder"])[1])
    t("registry-a-reviewer-may-not", "rejected", bus.judge(ok, ["reviewer"])[1])
    t("registry-every-field-is-required", ("rejected", True),
      (lambda v: (v[1], "head" in v[2]))(bus.judge(json.dumps({"type": "rerun", "repo": "acme/site", "ref": "pr/12",
                                                                "run": "5"}).encode(), ["builder"])))

    # --- reading the ask -------------------------------------------------------------------
    good = {"repo": "acme/site", "ref": "pr/12", "head": HEAD.upper(), "run": "555"}
    t("parse-a-whole-ask", ("acme/site", 12, HEAD, 555), rerun.parse(good, REPOS))
    t("parse-a-bare-number-is-a-pr", 12, rerun.parse(dict(good, ref="#12"), REPOS)[1])
    for name, bad in (("foreign-repo", {"repo": "else/where"}), ("an-issue", {"ref": "issue/12"}),
                      ("no-item", {"ref": "main"}), ("short-head", {"head": "abc"}), ("hex-only", {"head": "z" * 40}),
                      ("run-not-digits", {"run": "55a"}), ("run-zero", {"run": "0"}), ("repo-shape", {"repo": "nope"})):
        t("parse-refuses-%s" % name, ("invalid", "none"),
          (lambda r: (r[0], r[3]))(raised(lambda: rerun.parse(dict(good, **bad), REPOS))))

    # --- the limits --------------------------------------------------------------------------
    now = time.time()

    def row(box="b1", outcome="started", pr=12, head=HEAD, ago=60, repo="acme/site", spends="head"):
        return {"at": store.now_iso(now - ago), "box": box, "outcome": outcome, "repo": repo, "pr": pr, "head": head,
                "spends": spends}

    t("limit-none-when-fresh", None, rerun.limited([], "b1", "acme/site", 12, HEAD, now))
    t("limit-one-rerun-a-head", True,
      "already answered" in (rerun.limited([row()], "b2", "acme/site", 12, HEAD[:9], now) or ""))
    t("limit-a-box-refusal-never-touches-the-head", None,
      rerun.limited([row(box="b2", outcome="refused", spends="box")], "b1", "acme/site", 12, HEAD, now))
    t("limit-an-error-never-touches-the-head", None,
      rerun.limited([row(outcome="error", spends="box")], "b1", "acme/site", 12, HEAD, now))
    t("limit-a-new-head-may-ask", None, rerun.limited([row()], "b1", "acme/site", 12, OTHER, now))
    t("limit-same-head-other-repo-is-not-it", None,
      rerun.limited([row(repo="acme/else")], "b1", "acme/site", 12, HEAD, now))
    hour = [row(pr=20 + i, head=str(i) * 40, spends="box", outcome="refused") for i in range(rerun.BOX_PER_HOUR)]
    t("limit-a-box-an-hour-counts-its-refusals", True,
      "in the last hour" in (rerun.limited(hour, "b1", "acme/site", 12, HEAD, now) or ""))
    t("limit-the-hour-is-the-box's", None, rerun.limited(hour, "b2", "acme/site", 12, HEAD, now))
    t("limit-the-hour-passes", None,
      rerun.limited([dict(r, at=store.now_iso(now - 3700)) for r in hour], "b1", "acme/site", 12, HEAD, now))
    day = [row(ago=4000 + i, head=str(i) * 40) for i in range(rerun.PR_PER_DAY)]
    t("limit-a-pr-a-day", True, "in the last day" in (rerun.limited(day, "b9", "acme/site", 12, HEAD, now) or ""))
    fakes = [row(box="b2", ago=4000 + i, head=str(i) * 40, outcome="refused", spends="box") for i in range(9)]
    t("limit-fake-heads-never-burn-the-pr's-day", None, rerun.limited(fakes, "b1", "acme/site", 12, HEAD, now))
    junk = [row(outcome=o, head=str(i) * 40, spends="none") for i, o in enumerate(["invalid", "limited"] * 5)]
    t("limit-refused-before-work-spends-nothing", None, rerun.limited(junk, "b1", "acme/site", 12, HEAD, now))

    # --- what ceremony would pick -------------------------------------------------------------
    t("pick-the-newest-unsuccessful-before-the-evidence", 555, rerun.pick_run(GH().runs, EVIDENCE_AT)["id"])
    t("pick-an-in-flight-run-is-a-candidate", 556, rerun.pick_run(
        GH().runs + [wrun(rid=556, conclusion=None, status="in_progress", made="2026-12-09T09:30:00Z")],
        EVIDENCE_AT)["id"])
    same = "2026-12-09T09:00:00Z"
    t("pick-a-tie-goes-to-the-last-listed-as-jq-does", 100, rerun.pick_run(
        [wrun(rid=101, made=same), wrun(rid=100, made=same)], EVIDENCE_AT)["id"])
    t("pick-a-tie-in-the-other-order", 101, rerun.pick_run(
        [wrun(rid=100, made=same), wrun(rid=101, made=same)], EVIDENCE_AT)["id"])
    t("service-a-same-second-sibling-ceremony-would-pick-is-refused", True, "would pick run 554" in raised(
        lambda: svc(GH(runs=[wrun(), wrun(rid=554, name="e2e")])))[1])
    late_start = dict(wrun(rid=200, made="2026-12-09T08:00:00Z"), run_started_at="2026-12-09T09:40:00Z")
    t("pick-a-later-start-wins-over-a-later-creation", 200, rerun.pick_run(
        [wrun(rid=201, made="2026-12-09T09:20:00Z"), late_start], EVIDENCE_AT)["id"])
    no_start = dict(wrun(rid=300, made="2026-12-09T09:50:00Z"), run_started_at=None)
    t("pick-no-start-falls-back-to-creation", 300, rerun.pick_run(
        [wrun(rid=301, made="2026-12-09T09:20:00Z"), no_start], EVIDENCE_AT)["id"])
    t("pick-never-its-own-workflow", None, rerun.pick_run([wrun(name="housekeeping")], EVIDENCE_AT))
    t("pick-nothing-after-the-evidence", None, rerun.pick_run([wrun(made="2026-12-09T11:00:00Z")], EVIDENCE_AT))
    t("pick-no-cutoff-filters-nothing", 555, rerun.pick_run([wrun(made="")], "")["id"])
    t("evidence-newest-marker-wins", ("b" * 40, "2026-12-09T11:00:00Z"), rerun.evidence(
        [EVID, comment("\U0001f501 rerun owed at head %s" % OTHER, at="2026-12-09T11:00:00Z"),
         comment("\U0001f501 rerun owed at head %s" % HEAD, login="reviewer")], "builder-1"))
    t("evidence-an-abbreviated-sha", "aaaaaaa", rerun.evidence([comment("\U0001f501 rerun owed at head aaaaaaa.")],
                                                              "builder-1")[0])

    # --- the service -------------------------------------------------------------------------
    ctl("started")
    g = GH()
    res = svc(g)
    env = logged()
    t("service-started", ("started", None, 2, 555, "head"),
      (res["outcome"], res["gate"], res["attempt"], res["rerun"], res["spends"]))
    t("service-runs-in-the-tree", TREE, env.get("PWD"))
    t("service-env", {"REPO": "acme/site", "PR_NUMBER": "12", "ACTOR": "builder-1", "EVENT_LABEL": "rerun-owed",
                      "LABELS_CONF": os.path.join(TREE, ".github", "labels.conf"), "SELF_WORKFLOW": "housekeeping",
                      "GH_TOKEN": "ghs_APP"},
      {k: v for k, v in env.items() if k != "PWD"})
    t("service-sets-the-label-the-builder-did-not-and-ceremony-took-it", [ADD], g.writes())
    t("service-with-the-app-token", {"ghs_APP"}, {c[2] for c in g.calls})
    ctl("started")
    g = GH(labels=["rerun-owed"])
    svc(g)
    t("service-a-label-already-there-is-left", [], g.writes())
    ctl("other")
    g = GH()
    res = svc(g)
    t("service-another-run-started-is-never-called-started", ("error", True, "head", 556),
      (res["outcome"], "not the run 555 you named" in res["reason"], res["spends"], res["rerun"]))

    ctl("verdict")
    g = GH()
    res = svc(g)
    t("service-refused-names-the-gate", ("refused", 3, True, "box"),
      (res["outcome"], res["gate"], "verdict" in res["reason"], res["spends"]))
    t("service-a-refused-label-of-its-own-is-taken-off", [ADD, DEL], g.writes())
    ctl("verdict")
    g = GH(labels=["rerun-owed"])
    svc(g)
    t("service-the-builder's-label-stays-on-a-refusal", [], g.writes())
    ctl("actor")
    t("service-refused-gate-1", (1, "box"), (lambda r: (r["gate"], r["spends"]))(svc()))
    ctl("allow")
    t("service-gate-4-spends-the-head", (4, "head"), (lambda r: (r["gate"], r["spends"]))(svc()))
    ctl("nocomm")
    g = GH()
    res = svc(g)
    t("service-a-refusal-it-could-not-say-takes-its-label-off", ("refused", True, [ADD, DEL]),
      (res["outcome"], "could not post" in res["reason"], g.writes()))
    ctl("missing")
    g = GH()
    res = svc(g)
    t("service-error-says-the-exit", ("error", True, "box"), (res["outcome"], "exited 2" in res["reason"], res["spends"]))
    t("service-an-unanswered-label-of-its-own-is-taken-off", [ADD, DEL], g.writes())
    ctl("missing")
    g = GH(labels=["rerun-owed"])
    svc(g)
    t("service-the-builder's-label-is-never-taken-off", [], g.writes())
    ctl("nolabel")
    g = GH(labels=["rerun-owed"], runs_after=[wrun(attempt=2)])
    res = svc(g)
    t("service-a-start-without-its-log-line-is-read-back", ("started", True, "head", 555),
      (res["outcome"], "label was not removed" in res["reason"], res["spends"], res["rerun"]))
    t("service-a-label-a-start-left-is-taken-off", [DEL], g.writes())
    ctl("nolabel")
    late = wrun(rid=556, name="e2e", made="2026-12-09T10:30:00Z")
    res = svc(GH(labels=["rerun-owed"], runs=[wrun(), late], runs_after=[wrun(), dict(late, run_attempt=2)]))
    t("service-an-unlogged-start-of-another-run-is-an-error", ("error", True, "head", 556),
      (res["outcome"], "not the run 555 you named" in res["reason"], res["spends"], res["rerun"]))
    ctl("nolabel")
    human = wrun(rid=557, name="docs", attempt=2, made="2026-12-09T08:00:00Z")
    res = svc(GH(labels=["rerun-owed"], runs=[wrun(), human], runs_after=[wrun(attempt=2), human]))
    t("service-an-earlier-rerun-sibling-is-not-ceremony's", ("started", 555), (res["outcome"], res["rerun"]))
    ctl("nolabel")
    res = svc(GH(labels=["rerun-owed"], runs=[wrun(), human], runs_after=[wrun(), human]))
    t("service-only-a-risen-attempt-counts", ("error", True, None),
      (res["outcome"], "not known" in res["reason"], res["rerun"]))
    ctl("nolabel")
    res = svc(GH(labels=["rerun-owed"], runs_after=[wrun()]))
    t("service-an-unlogged-start-nobody-can-see-is-an-error", ("error", True, "head"),
      (res["outcome"], "not known" in res["reason"], res["spends"]))
    ctl("nolabel")

    class RunsGoDown(GH):
        def __call__(self, method, path, token, body=None):
            if method == "GET" and "/actions/runs?" in path and self.runs_reads >= 1:
                return 502, None
            return GH.__call__(self, method, path, token, body)
    t("service-an-unlogged-start-with-runs-unread-is-an-error", ("error", "head"),
      (lambda r: (r["outcome"], r["spends"]))(svc(RunsGoDown(labels=["rerun-owed"]))))
    ctl("apifail")
    t("service-the-api-refusing-is-an-error", "error", svc()["outcome"])
    ctl("sleep")
    began = time.time()
    g = GH()
    res = svc(g, timeout=1)
    t("service-killed-at-its-timeout", ("error", True, True, [ADD, DEL]),
      (res["outcome"], "killed after 1s" in res["reason"], time.time() - began < 10, g.writes()))
    ctl("started")
    g = GH()
    real_popen = rerun.subprocess.Popen

    def no_popen(*a, **kw):
        raise OSError("no bash")
    rerun.subprocess.Popen = no_popen
    try:
        boom = None
        try:
            svc(g)
        except OSError as e:
            boom = str(e)
    finally:
        rerun.subprocess.Popen = real_popen
    t("service-a-script-that-never-ran-takes-its-label-off", ("no bash", [ADD, DEL]), (boom, g.writes()))

    # The engine's own refusals: nothing runs, nothing is written, and they
    # spend only the sender's hour.
    ctl("started")
    t("service-not-the-senders-pr", ("refused", "box", True),
      (lambda r: (r[0], r[3], "not yours" in r[1]))(raised(lambda: svc(GH(author="someone")))))
    t("service-head-moved-is-gate-2", ("refused", 2, "box"),
      (lambda r: (r[0], r[2], r[3]))(raised(lambda: svc(GH(head=OTHER)))))
    t("service-run-at-another-head", True, "not at the head you named" in raised(lambda: svc(GH(run=wrun(head=OTHER))))[1])
    t("service-run-not-a-pr-event", True,
      "triggered by push" in raised(lambda: svc(GH(run=wrun(event="push"))))[1])
    t("service-a-release-workflow-is-refused", True,
      "never rerun for a builder" in raised(lambda: svc(GH(run=wrun(name="Release", path=".github/workflows/release.yml"))))[1])
    t("service-a-deploy-workflow-is-refused-by-file", True,
      "never rerun for a builder" in raised(lambda: svc(GH(run=wrun(name="preview", path=".github/workflows/deploy-preview.yml"))))[1])
    t("service-housekeeping-is-refused", True,
      "never rerun for a builder" in raised(lambda: svc(GH(run=wrun(name="housekeeping", event="pull_request_target"))))[1])
    for nm, path in (("prerelease", "ci.yml"), ("goreleaser", "ci.yml"), ("Deployments", "ci.yml"),
                     ("checks", "cd.yml"), ("RELEASE", "ci.yml"), ("ci", "Ship-It.yml"), ("gh-pages", "ci.yml"),
                     ("ci-cd", "ci.yml"), ("Publish to npm", "ci.yml")):
        t("service-deny-list-refuses-%s-%s" % (nm, path), True, "never rerun for a builder" in raised(
            lambda: svc(GH(run=wrun(name=nm, path=".github/workflows/" + path))))[1])
    # The accepted cost of matching stems anywhere: a false refusal.
    t("service-deny-list-false-refusal-is-the-safe-side", True, "never rerun for a builder" in raised(
        lambda: svc(GH(run=wrun(name="membership-tests"))))[1])
    t("service-deny-list-cd-is-a-word", "started",
      svc(GH(run=wrun(name="abcde", path=".github/workflows/tests.yml")))["outcome"])
    ctl("started")
    t("service-run-in-flight-is-gate-3-retryable", ("refused", 3, "box"),
      (lambda r: (r[0], r[2], r[3]))(raised(lambda: svc(GH(run=wrun(conclusion=None, status="in_progress"))))))
    t("service-run-cancelled-is-gate-3", 3, raised(lambda: svc(GH(run=wrun(conclusion="cancelled"))))[2])
    t("service-run-rerun-already-spends-the-head", (4, "head"),
      (lambda r: (r[2], r[3]))(raised(lambda: svc(GH(run=wrun(attempt=2))))))
    t("service-run-unknown", "refused", raised(lambda: svc(GH(run_status=404)))[0])
    t("service-github-down-is-an-error", "error", raised(lambda: svc(GH(pr_status=0)))[0])
    t("service-label-write-refused", "error", raised(lambda: svc(GH(label_status=403)))[0])
    t("service-comments-unread-is-an-error", "error", raised(lambda: svc(GH(comments_status=502)))[0])
    t("service-runs-unread-is-an-error", "error", raised(lambda: svc(GH(runs_status=502)))[0])
    t("service-no-evidence-is-gate-2-retryable", ("refused", 2, "box", True),
      (lambda r: (r[0], r[2], r[3], "post the evidence" in r[1]))(raised(lambda: svc(GH(comments=[])))))
    t("service-evidence-of-another-head-is-gate-2", 2, raised(lambda: svc(GH(comments=[
        comment("\U0001f501 rerun owed at head %s" % OTHER)])))[2])
    t("service-a-reviewer's-evidence-is-not-the-author's", 2, raised(lambda: svc(GH(comments=[
        comment(EVID["body"], login="reviewer")])))[2])
    sibling = wrun(rid=556, name="e2e", made="2026-12-09T09:30:00Z")
    t("service-ceremony-would-pick-another-run", ("refused", True),
      (lambda r: (r[0], "would pick run 556" in r[1]))(raised(lambda: svc(GH(runs=[wrun(), sibling])))))
    t("service-a-sibling-in-flight-is-gate-3", 3, raised(lambda: svc(GH(runs=[wrun(), dict(
        sibling, conclusion=None, status="in_progress")])))[2])
    t("service-no-run-before-the-evidence-is-gate-3", ("refused", 3, "box"),
      (lambda r: (r[0], r[2], r[3]))(raised(lambda: svc(GH(runs=[wrun(made="2026-12-09T11:00:00Z")])))))
    t("service-refusals-run-nothing", "", open(LOG).read())

    # A started marker blocks only from a Bot or the App, and past page one.
    started = "\U0001f501 rerun started at head `%s`\n\nattempt 2" % HEAD
    t("service-a-bot's-start-is-not-asked-twice", True,
      "already started" in raised(lambda: svc(GH(comments=[EVID, comment(started, login="crew-engine[bot]",
                                                                         kind="Bot")])))[1])
    t("service-the-app's-start-counts-by-login", True,
      "already started" in raised(lambda: svc(GH(comments=[EVID, comment(started, login="crew-engine[bot]")])))[1])
    filler = [comment("chatter %d" % i, login="someone") for i in range(150)]
    t("service-a-start-on-page-two-is-read", True,
      "already started" in raised(lambda: svc(GH(comments=filler + [EVID, comment(started, login="x", kind="Bot")])))[1])
    t("service-evidence-on-page-two-is-read", "started", svc(GH(comments=filler + [EVID]))["outcome"])
    t("service-a-user's-fake-start-blocks-nothing", "started",
      svc(GH(comments=[EVID, comment(started, login="mallory")]))["outcome"])
    t("service-a-start-at-another-head-is-not-it", "started",
      svc(GH(comments=[EVID, comment(started.replace(HEAD, OTHER), login="b", kind="Bot")]))["outcome"])

    # The repository's maintain lock: a pass holding it holds the ask off.
    lock = maintain._path("locks", maintain.repo_key("acme/site") + ".lock")
    os.makedirs(os.path.dirname(lock), exist_ok=True)
    fd = os.open(lock, os.O_RDWR | os.O_CREAT)
    fcntl.flock(fd, fcntl.LOCK_EX)
    rerun.LOCK_WAIT_S = 0.5
    t("service-waits-for-the-maintain-lock", ("error", "box"), (lambda r: (r[0], r[3]))(raised(lambda: svc())))
    fcntl.flock(fd, fcntl.LOCK_UN)
    os.close(fd)
    t("service-after-the-lock", "started", svc()["outcome"])

    # prepare: what the engine will not run.
    saved = (rerun.engine.repo_token, maintain.settings, maintain.ensure_ceremony)
    rerun.engine.repo_token = lambda repo, deadline=None: None
    t("prepare-no-app", True, "no GitHub App" in raised(lambda: rerun.prepare("acme/site"))[1])
    rerun.engine.repo_token = lambda repo, deadline=None: TOK
    maintain.settings = lambda repo, token, deadline=None: {"driver": "actions", "conf": "x", "pin": None}
    t("prepare-not-driver-crew", ("refused", True, "box"),
      (lambda r: (r[0], "driver=actions" in r[1], r[3]))(raised(lambda: rerun.prepare("acme/site"))))
    maintain.settings = lambda repo, token, deadline=None: {"driver": "crew", "conf": "driver=crew\n", "pin": "0.8.0"}
    maintain.ensure_ceremony = lambda tag, log=None, deadline=None: CER
    p = rerun.prepare("acme/site")
    t("prepare-writes-the-tree", "driver=crew\n", open(os.path.join(p[3], ".github", "labels.conf")).read())
    rerun.engine.repo_token, maintain.settings, maintain.ensure_ceremony = saved

    # clear_label: as the App; a label already off is fine.
    saved_tok = rerun.engine.repo_token
    rerun.engine.repo_token = lambda repo, deadline=None: TOK
    gone = []
    t("clear-label-removes-it-as-the-app", [("DELETE", "/repos/acme/site/issues/40/labels/rerun-owed", "ghs_APP")],
      rerun.clear_label("acme/site", 40, gh=lambda m, p_, tk, b=None: gone.append((m, p_, tk)) or (200, None)) or gone)
    t("clear-label-already-off-is-fine", None, rerun.clear_label("acme/site", 40, gh=lambda *a: (404, None)))
    t("clear-label-a-failure-is-said", "error",
      raised(lambda: rerun.clear_label("acme/site", 40, gh=lambda *a: (502, None)))[0])
    rerun.engine.repo_token = lambda repo, deadline=None: None
    t("clear-label-no-app-is-said", "error", raised(lambda: rerun.clear_label("acme/site", 40, gh=lambda *a: (200, None)))[0])
    rerun.engine.repo_token = saved_tok

    # --- the sender's login: the host's pool only ---------------------------------------------
    pool = {"entries": [{"service": "gh", "login": "builder-1", "members": [{"box": "b1"}]},
                        {"service": "claude", "login": "x", "members": [{"box": "b2"}]}]}
    t("login-from-the-pool", {"b1": "builder-1"}, rerun.logins_from_pool(pool))
    t("login-a-pool-in-error-names-nobody", {}, rerun.logins_from_pool(dict(pool, error="crew creds failed")))
    conn = store.connect()
    conn.execute("INSERT OR REPLACE INTO state_files(box, name, content) VALUES('b2', '.identity', 'builder-1\n')")
    conn.close()
    real_snapshot = __import__("floor.pool", fromlist=["pool_snapshot"]).pool_snapshot
    import floor.pool
    floor.pool.pool_snapshot = lambda: pool
    t("login-a-box's-own-identity-is-never-taken", ("builder-1", ""), (rerun._login_of("b1"), rerun._login_of("b2")))
    floor.pool.pool_snapshot = real_snapshot

    # --- the handler: recorded once, replied ------------------------------------------------
    def handle(box, mid, msg, outcome="started", login="builder-1", boom=None, spends="head", gate=None):
        def fake(repo, pr, head, run, actor, mark=None):
            if boom:
                raise boom
            seen.append((repo, pr, head, run, actor))
            return {"outcome": outcome, "gate": gate, "attempt": None, "rerun": None, "reason": "said",
                    "spends": spends}
        return rerun.handle(box, mid, msg, repos=REPOS, login_of=lambda b: login, service_fn=fake)

    def inbox(box, mid):
        conn = store.connect()
        try:
            r = conn.execute("SELECT body FROM bus_replies WHERE box=? AND name=?", (box, mid + ".reply")).fetchone()
            return json.loads(r["body"]) if r else None
        finally:
            conn.close()

    seen = []
    ask = {"type": "rerun", "repo": "acme/site", "ref": "pr/12", "head": HEAD, "run": "555"}
    res = handle("b1", "m1", ask)
    rep = inbox("b1", "m1")
    t("handle-runs-the-service-as-the-sender", [("acme/site", 12, HEAD, 555, "builder-1")], seen)
    t("handle-replies-to-the-sender", ("m1", "rerun", "started", "acme/site", 12, HEAD, 555),
      (rep["re"], rep["type"], rep["outcome"], rep["repo"], rep["pr"], rep["head"], rep["run"]))
    res = handle("b1", "m2", ask)
    t("handle-the-same-head-twice-is-limited", ("refused", True),
      (res["outcome"], inbox("b1", "m2")["reason"].startswith("limited: this head was already answered")))
    t("handle-a-limited-ask-runs-nothing", 1, len(seen))
    t("handle-an-answered-ask-is-not-run-again", None, handle("b1", "m1", ask))
    res = handle("b1", "m3", dict(ask, head="nothex"))
    t("handle-a-malformed-ask-is-refused", ("refused", True), (res["outcome"], res["reason"].startswith("invalid: ")))
    res = handle("b1", "m4", dict(ask, ref="pr/13"), login="")
    t("handle-an-unknown-login-is-refused", ("refused", True), (res["outcome"], "doesn't know b1's GitHub login" in res["reason"]))
    res = handle("b6", "m4f", dict(ask, ref="pr/13", login="builder-1", sender="b1"), login="")
    t("handle-a-forged-login-field-is-ignored", ("refused", True, 1),
      (res["outcome"], "doesn't know b6's GitHub login" in res["reason"], len(seen)))
    res = handle("b7", "m4g", dict(ask, ref="pr/16", login="mallory"))
    t("handle-the-actor-is-the-host's-login-never-the-message's", ("acme/site", 16, "builder-1"),
      (seen[-1][0], seen[-1][1], seen[-1][4]))
    res = handle("b1", "m5", dict(ask, ref="pr/14"), boom=RuntimeError("kaput"))
    t("handle-a-crash-is-an-error", ("error", "RuntimeError: kaput"), (res["outcome"], inbox("b1", "m5")["reason"]))
    t("handle-a-crash-spends-only-the-box", "box",
      [r for r in rerun.recent(store.connect(), time.time()) if r["pr"] == 14][0]["spends"])
    res = handle("b3", "m6", dict(ask, ref="pr/15"), outcome="refused", gate=3, spends="box")
    t("handle-a-gate-refusal-carries-the-gate", 3, inbox("b3", "m6")["gate"])
    t("handle-a-retryable-gate-may-be-asked-again", "started",
      handle("b3", "m6b", dict(ask, ref="pr/15"))["outcome"])
    rerun.record("b1", "m1", {"outcome": "error", "reason": "again"}, {})
    t("handle-recorded-once", "started", inbox("b1", "m1")["outcome"])
    conn = store.connect()
    rows = conn.execute("SELECT msg_id, verdict FROM events WHERE kind='rerun-outcome' ORDER BY seq").fetchall()
    conn.close()
    t("handle-the-event-log", [("m1", "started"), ("m2", "limited"), ("m3", "invalid"), ("m4", "refused"),
                               ("m4f", "refused"), ("m4g", "started"), ("m5", "error"), ("m6", "refused"), ("m6b", "started")], [(r[0], r[1]) for r in rows])
    t("handle-limits-read-the-log", True,
      "already answered" in (rerun.limited(rerun.recent(store.connect(), time.time()), "b2", "acme/site", 12, HEAD,
                                           time.time()) or ""))

    # Blocker 1, end to end through the real service: b2 asks for b1's PR,
    # then fakes heads; b1's real ask still runs.
    ctl("started")

    def via_service(box, mid, login, msg, gh):
        return rerun.handle(box, mid, msg, repos=REPOS, login_of=lambda b: login,
                            service_fn=lambda *a, **kw: rerun.service(*a, prepare_fn=fake_prepare, gh=gh, **kw))
    pr20 = dict(ask, ref="pr/20")
    t("e2e-another-builder's-ask-is-refused", "refused",
      via_service("b2", "x1", "builder-2", pr20, GH())["outcome"])
    for i, h in enumerate(("c" * 40, "d" * 40, "e" * 40)):
        via_service("b2", "x%d" % (i + 2), "builder-2", dict(pr20, head=h), GH())
    t("e2e-the-author's-ask-still-runs", "started", via_service("b1", "x9", "builder-1", pr20, GH())["outcome"])
    t("e2e-the-squatter-spent-only-its-own-hour", True,
      "in the last hour" in (rerun.limited(rerun.recent(store.connect(), time.time()), "b2", "acme/site", 99, OTHER,
                                           time.time()) or ""))
    t("reply-fits-the-bus", True, bus.reply_fits(rerun.reply_body("m", {"outcome": "error", "reason": "é" * 5000},
                                                                  {"repo": "acme/site"})))

    # --- the accept hook ------------------------------------------------------------------------
    logs = []
    asks = maintain.Asks(repos=lambda: REPOS, run_item=lambda *a: "a pass ran", log=logs.append)
    got = []
    t("hook-not-a-rerun-is-not-ours", False, rerun.on_message("b1", "note", ask, "m9", asks=asks))
    t("hook-a-rerun-is-queued", True, rerun.on_message(
        "b1", "rerun", ask, "m9", asks=asks,
        handler=lambda box, mid, msg: got.append((box, mid)) or {"outcome": "started", "reason": "ok"}))
    asks.drain()
    t("hook-runs-the-handler-with-the-id", [("b1", "m9")], got)
    t("hook-logs-the-outcome", True, any("rerun from b1 started" in m for m in logs))
    t("hook-a-rerun-is-never-also-a-pass", False, asks.from_message("b1", "rerun", ask, "m9"))
    t("hook-a-crash-is-logged", True, rerun.on_message(
        "b1", "rerun", ask, "m10", asks=asks, handler=lambda *a: 1 / 0) and asks.drain()
      and any("failed — ZeroDivisionError" in m for m in logs))

    # The bus hands each hook the message id, the name its reply goes under.
    hooked = []
    line = "MSG m11 %s\n" % base64.b64encode(json.dumps(ask).encode()).decode()
    proc = subprocess.Popen(["bash", "-c", "printf '%s'; sleep 0.3" % line], stdin=subprocess.PIPE,
                            stdout=subprocess.PIPE)
    bus.serve_stream("b1", proc, roles_for=lambda b: ["builder"], deadline_s=5,
                     on_accept=[lambda box, mtype, m, mid: hooked.append((box, mtype, mid))])
    proc.wait()
    t("bus-hands-the-hook-the-message-id", [("b1", "rerun", "m11")], hooked)

    # --- a restart drops nothing ----------------------------------------------------------------
    # m11 was accepted above and never answered (the hook only listed it);
    # an old one is answered `error`; an answered one is left.
    old = json.dumps(dict(ask, ref="pr/30")).encode()
    bus.collect("b4", "old1", old, roles=["builder"], now=time.time() - rerun.RECOVER_S - 60)
    bus.collect("b1", "m1", json.dumps(ask).encode(), roles=["builder"])
    again = []
    asks2 = maintain.Asks(repos=lambda: REPOS, run_item=lambda *a: "a pass ran", log=logs.append)
    n = rerun.recover(asks=asks2, handler=lambda box, mid, msg: again.append((box, mid)) or {"outcome": "started"})
    asks2.drain()
    t("recover-requeues-the-unanswered", (2, [("b1", "m11")]), (n, again))
    t("recover-an-old-ask-is-answered", ("error", True),
      (lambda r: (r["outcome"], "floor restarted" in r["reason"]))(inbox("b4", "old1")))
    t("recover-queues-only-what-is-still-unanswered", 1, rerun.recover(asks=asks2, handler=lambda *a: None))
    asks2.drain()

    # A crash after the engine set the label, before any cleanup (the floor
    # killed as the label lands): the mark is in the log before the label
    # is, and a restart takes the label off before answering.
    class Dies(GH):
        def __call__(self, method, path, token, body=None):
            got = GH.__call__(self, method, path, token, body)
            if method == "POST" and path.endswith("/labels"):
                raise SystemExit("the floor died")
            return got
    crash_ask = dict(ask, ref="pr/40")
    bus.collect("b5", "c1", json.dumps(crash_ask).encode(), roles=["builder"])
    try:
        rerun.handle("b5", "c1", crash_ask, repos=REPOS, login_of=lambda b: "builder-1",
                     service_fn=lambda *a, **kw: rerun.service(*a, prepare_fn=fake_prepare, gh=Dies(), **kw))
        crashed = "no"
    except SystemExit:
        crashed = "yes"
    t("crash-the-floor-died-mid-ask", ("yes", False), (crashed, rerun.answered("b5", "c1")))
    conn = store.connect()
    marked = conn.execute("SELECT payload FROM events WHERE kind='rerun-label' AND box='b5' AND msg_id='c1'").fetchone()
    conn.close()
    t("crash-the-label-mark-was-logged-first", {"repo": "acme/site", "pr": 40},
      json.loads(marked["payload"]) if marked else None)
    cleared, later = [], []
    asks3 = maintain.Asks(repos=lambda: REPOS, run_item=lambda *a: "a pass ran", log=logs.append)
    rerun.recover(asks=asks3, clear=lambda repo, n: cleared.append((repo, n)),
                  handler=lambda box, mid, msg: later.append((box, mid, list(cleared))) or {"outcome": "started"})
    asks3.drain()
    t("crash-recovery-takes-the-label-off-before-answering", [("b5", "c1", [("acme/site", 40)])],
      [x for x in later if x[0] == "b5"])
    bad_clear = maintain.Asks(repos=lambda: REPOS, run_item=lambda *a: "a pass ran", log=logs.append)

    def no_clear(repo, n):
        raise RuntimeError("GitHub down")
    after_bad = []
    rerun.recover(asks=bad_clear, clear=no_clear, handler=lambda *a: after_bad.append(a) or {"outcome": "started"})
    bad_clear.drain()
    t("crash-recovery-never-acts-past-a-label-it-could-not-clear", [], [a for a in after_bad if a[0] == "b5"])
    t("crash-recovery-a-label-it-cannot-clear-is-answered", ("error", True),
      (lambda r: (r["outcome"], "could not be removed" in r["reason"]))(inbox("b5", "c1")))
finally:
    shutil.rmtree(TMP, ignore_errors=True)

print("rerun: passed %d, failed %d" % (passed, len(failures)))
sys.exit(1 if failures else 0)
