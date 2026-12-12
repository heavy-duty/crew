#!/usr/bin/env python3
"""The bus type `gh-read` (#1024 PR 1), offline: gh is a stub that records
how it was run, and the box's door is a command that runs the REAL
shared/bin/crew-gh.sh --deliver into a scratch duty dir.

Covered: the registry (a box type, every member role, a body); the typed
operations (each one's argv; the #1027 round-1 findings: no box value as a
flag or an @file field, no jq or template on the host, GET only, graphql only
as the engine's pull request shape, scope by repository, the member's fork
and nothing else); the credential (the member's own pool entry from the
roster's creds=, never the App, never the box's word); how gh runs (its
argv, a minimal environment, an empty working directory and config, a size
cap that ends gh at once); the answer written whole into the box, refusals
included; the pool (a per-box queue cap and rate, boxes in turn); the log
(no gh-read payload); the hook.
"""

import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile

TMP = tempfile.mkdtemp(prefix="crew-ghread-test.")
CONF = os.path.join(TMP, "config")
os.environ["CREW_CONFIG_DIR"] = CONF
os.environ["CREW_FLEETS_DIR"] = os.path.join(TMP, "no-fleets")
os.environ["CREW_ETC_DIR"] = os.path.join(TMP, "etc")
os.environ["CREW_FLOOR_STORE"] = os.path.join(TMP, "fleet.sqlite")
os.environ.pop("CREW_CREDENTIALS_DIR", None)
os.environ["GH_TOKEN"] = "ghp_AMBIENT_HOST"
os.environ["GITHUB_TOKEN"] = "ghp_AMBIENT_HOST2"
os.makedirs(CONF)
with open(os.path.join(CONF, "fleet.roster"), "w") as f:
    f.write("b1 claude builder creds=gh:bot-one,agent:c1\n"
            "b2 claude builder\n"
            "b3 claude builder creds=gh:empty\n")
with open(os.path.join(CONF, "fleet.conf"), "w") as f:
    f.write("HOST_MIRROR=1\n")
with open(os.path.join(CONF, "repos.txt"), "w") as f:
    f.write("# work\nacme/app\n")
for name, secret, login in (("bot-one", "ghp_MEMBER_ONE\n", "bot-one"), ("empty", "", "x")):
    d = os.path.join(CONF, "credentials", "entries", "gh--%s" % name)
    os.makedirs(d)
    with open(os.path.join(d, "secret"), "w") as f:
        f.write(secret)
    with open(os.path.join(d, "meta"), "w") as f:
        f.write("svc=gh\nkind=token\nagent=\nlogin=%s\n" % login)

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(HERE))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "server"))
from floor import bus, ghread  # noqa: E402

failures = []
passed = 0


def t(name, want, got):
    global passed
    if want == got:
        passed += 1
        print("ok   ghread: " + name)
    else:
        failures.append(name)
        print("FAIL ghread: %s  — expected [%r] got [%r]" % (name, want, got))


def refused(fn, *a, **k):
    try:
        fn(*a, **k)
    except ghread.Refused as e:
        return "refused: " + str(e)
    return "accepted"


def is_refused(fn, *a, **k):
    return refused(fn, *a, **k).startswith("refused")


REPOS = ["acme/app"]

# A stub gh: records its argv, cwd, and the environment variables that matter.
GH = os.path.join(TMP, "gh")
GHLOG = os.path.join(TMP, "gh.log")
with open(GH, "w") as f:
    f.write("""#!/usr/bin/env python3
import json, os, sys
keys = ("GH_TOKEN", "GITHUB_TOKEN", "GH_HOST", "GH_CONFIG_DIR", "HOME", "GH_PROMPT_DISABLED")
rec = {"argv": sys.argv[1:], "cwd": os.getcwd(), "cwd_entries": sorted(os.listdir(os.getcwd())),
       "env": {k: os.environ.get(k) for k in keys},
       "env_keys": sorted(k for k in os.environ if k not in ("PWD", "SHLVL", "_", "LC_CTYPE"))}
with open(%r, "a") as f:
    f.write(json.dumps(rec) + "\\n")
ctl = %r
if os.path.exists(ctl + ".big"):
    sys.stdout.write("x" * int(open(ctl + ".big").read()))
    sys.stdout.flush()
    import time
    time.sleep(30)
    sys.exit(0)
sys.stdout.write('{"number": 12, "headRefOid": "abc"}\\n')
sys.stderr.write("a warning\\n")
sys.exit(int(open(ctl + ".rc").read()) if os.path.exists(ctl + ".rc") else 0)
""" % (GHLOG, os.path.join(TMP, "gh")))
os.chmod(GH, os.stat(GH).st_mode | stat.S_IEXEC)
os.environ["CREW_GHREAD_GH"] = GH


def last_gh():
    with open(GHLOG) as f:
        return json.loads(f.read().splitlines()[-1])


try:
    # --- the registry ---------------------------------------------------------
    ghread.register()
    spec = bus.TYPES[ghread.TYPE]
    t("registry-box-type", "box", spec["via"])
    t("registry-builder-may-send", True, "builder" in spec["roles"])
    t("registry-forensics-may-send", True, "forensics" in spec["roles"])
    t("registry-body-required", ("body",), spec["required"])
    body = json.dumps(["pr", "view", "1"])
    t("bus-accepts-from-builder", "accepted",
      bus.judge(json.dumps({"type": "gh-read", "body": body}).encode(), ["builder"])[1])
    t("bus-refuses-from-service-stream", "rejected",
      bus.judge(json.dumps({"type": "gh-read", "body": body}).encode(), ["builder"], via="service")[1])

    # --- the operations: typed fields in, the host's argv out -------------------
    b_ = lambda req, repos=REPOS: ghread.build(req, repos, "bot-one")  # noqa: E731
    t("op-pr-list", ["pr", "list", "--repo=acme/app", "--state=all", "--limit=30", "--author=@me",
                     "--label=ready", "--json=number,title"],
      b_({"op": "pr_list", "repo": "acme/app", "state": "all", "author": "@me", "labels": ["ready"],
          "fields": ["number", "title"]}))
    t("op-pr-view-after-dashdash", ["pr", "view", "--repo=acme/app", "--json=headRefOid", "--", "bot-one:feat/12-x"],
      b_({"op": "pr_view", "pr": "bot-one:feat/12-x", "fields": ["headRefOid"]}))
    t("op-issue-view", ["issue", "view", "--repo=acme/app", "--comments", "--", "3"],
      b_({"op": "issue_view", "number": "3", "comments": True}))
    t("op-pr-diff", ["pr", "diff", "--repo=acme/app", "--color=never", "--name-only", "--", "12"],
      b_({"op": "pr_diff", "pr": 12, "name_only": True}))
    t("op-run-view-log", ["run", "view", "--repo=acme/app", "--log-failed", "--", "9"],
      b_({"op": "run_view", "run": "9", "mode": "log_failed"}))
    t("op-repo-view", ["repo", "view", "--json=name", "--", "acme/app"], b_({"op": "repo_view", "fields": ["name"]}))
    t("op-user", ["api", "--method=GET", "--", "user"], b_({"op": "user"}))
    t("op-api-get-encoded", ["api", "--method=GET", "--paginate", "--", "repos/acme/app/pulls?per_page=100&state=open"],
      b_({"op": "api_get", "path": "/repos/acme/app/pulls", "query": {"state": "open", "per_page": 100}, "paginate": True}))
    t("op-api-own-fork", "accepted", refused(b_, {"op": "api_get", "path": "repos/bot-one/app/git/matching-refs/heads/b"}))
    t("op-api-case", "accepted", refused(b_, {"op": "api_get", "path": "repos/ACME/App/issues/3"}))
    t("op-unknown", True, is_refused(b_, {"op": "pr_merge", "pr": 1}))
    t("op-not-object", True, is_refused(b_, ["pr", "view", "1"]))
    t("op-extra-field-refused", True, is_refused(b_, {"op": "pr_list", "search": "repo:other/secret"}))
    t("op-several-repos-need-one", True, is_refused(b_, {"op": "pr_list"}, ["acme/app", "acme/web"]))

    # Finding 1 (#1027 review): no box value reaches gh as a field from a host file.
    secret = os.path.join(CONF, "credentials", "entries", "gh--bot-one", "secret")
    hostile = [
        {"op": "api_get", "path": "repos/acme/app/issues/1/comments", "query": {"body": "@" + secret}},
        {"op": "pr_list", "labels": ["@" + secret]}, {"op": "pr_list", "head": "@" + secret},
        {"op": "pr_view", "pr": "-Fbody=@" + secret}, {"op": "pr_view", "pr": "@" + secret},
        {"op": "pr_list", "author": "-Fbody=@" + secret}, {"op": "pr_list", "fields": ["-Fx"]},
        {"op": "run_list", "workflow": "-Fbody=@" + secret}, {"op": "repo_view", "repo": "-Fbody=@x/y"},
        {"op": "api_get", "path": "repos/acme/app/issues -Fbody=@" + secret},
    ]
    leaks = []
    for req in hostile:
        try:
            argv = b_(req)
        except ghread.Refused:
            continue
        tail = argv[argv.index("--") + 1:] if "--" in argv else []
        for a in argv[:len(argv) - len(tail) - (1 if tail else 0)]:
            if a.startswith(("-F", "--field=")) and "=@" in a or (secret in a and not a.startswith("--label=")):
                leaks.append(a)
        leaks += [a for a in argv if a.startswith(("-F", "-f", "--input", "--jq", "--template", "-q", "-t"))]
    t("finding1-no-file-field-from-box", [], leaks)
    t("finding1-query-value-encoded", ["api", "--method=GET", "--", "repos/acme/app/issues/1/comments?body=%40"
                                       + secret.replace("/", "%2F")], b_(hostile[0]))

    # Finding 2: no jq or template ever runs on the host.
    t("finding2-jq-field-refused", True, is_refused(b_, {"op": "user", "jq": "env"}))
    t("finding2-template-field-refused", True, is_refused(b_, {"op": "pr_list", "template": "{{.}}"}))
    every = [b_(r) for r in ({"op": "user"}, {"op": "pr_list", "fields": ["number"]}, {"op": "pr_view", "pr": 1},
                             {"op": "api_get", "path": "repos/acme/app"})]
    t("finding2-no-jq-flag", [], [a for argv in every for a in argv if a.startswith(("--jq", "-q", "--template", "-t"))])

    # Finding 3: nothing but GET, and no graphql but the engine's query.
    t("finding3-api-always-get", True, all(argv[:2] == ["api", "--method=GET"] for argv in every if argv[0] == "api"))
    t("finding3-api-path-traversal", True, is_refused(b_, {"op": "api_get", "path": "repos/acme/app/../../other/secret"}))
    t("finding3-api-url", True, is_refused(b_, {"op": "api_get", "path": "https://evil.example/repos/acme/app"}))
    t("finding3-api-query-in-path", True, is_refused(b_, {"op": "api_get", "path": "repos/acme/app/issues?x=1"}))
    t("finding3-api-not-repos", True, is_refused(b_, {"op": "api_get", "path": "search/issues"}))
    t("finding3-api-method-field", True, is_refused(b_, {"op": "api_get", "path": "repos/acme/app", "method": "DELETE"}))
    gq = ("query($owner:String!,$name:String!,$num:Int!){ repository(owner:$owner,name:$name){"
          " pullRequest(number:$num){ %s } } }")
    own = {"op": "graphql_pr", "repo": "acme/app", "number": 7}
    t("gql-engine-query", ["api", "graphql",
                           "--raw-field=query=" + ghread._gql_norm(gq % "headRefOid latestOpinionatedReviews(first:20){nodes{author{login} state commit{oid}}}"),
                           "--raw-field=owner=acme", "--raw-field=name=app", "--field=num=7"],
      b_(dict(own, query=gq % "headRefOid\n latestOpinionatedReviews(first:20){nodes{author{login} state commit{oid}}}")))
    for name, q in (
        ("mutation-after-comment", "# c\nmutation{addComment(input:{subjectId:\"X\",body:\"y\"}){clientMutationId}}"),
        ("mutation-after-comma", ",mutation{x}"),
        ("second-operation", gq % "headRefOid" + " mutation B{x}"),
        ("mutation-in-selection", gq % "headRefOid } } } mutation B{ x {"),
        ("other-variables", "query($a:String!,$b:String!){repository(owner:$a,name:$b){issues(first:5){nodes{title}}}}"),
        ("node-id", '{node(id:"R_kgDOxxxx"){... on Repository{nameWithOwner}}}'),
        ("organization", '{organization(login:"other"){repositories(first:5){nodes{nameWithOwner}}}}'),
        ("viewer", "{viewer{repositories(first:50){nodes{nameWithOwner}}}}"),
        ("selection-unknown", gq % "headRefOid files(first:100){nodes{path}}"),
        ("selection-alias", gq % "x: headRefOid"),
        ("selection-big-count", gq % "labels(first:1000){nodes{name}}"),
        ("selection-word-prefix", gq % "idx"),
        ("selection-words-run-together", gq % "idbody"),
        ("unterminated", gq.rsplit("}", 3)[0] % "headRefOid" + " xyz"),
    ):
        t("finding3-4-gql-" + name, True, is_refused(b_, dict(own, query=q)))
    t("finding4-gql-repo-not-member", True, is_refused(b_, dict(own, repo="other/secret", query=gq % "id")))
    t("finding4-gql-variables-field", True, is_refused(b_, dict(own, query=gq % "id", variables={"owner": "other"})))
    t("finding1-label-flaglike-refused", True, is_refused(b_, {"op": "pr_list", "labels": ["-Fbody=@x"]}))
    t("finding1-label-file-refused", True, is_refused(b_, {"op": "pr_list", "labels": ["@x"]}))
    t("finding4-search-refused", True, is_refused(b_, {"op": "issue_list", "search": "repo:other/secret is:open"}))
    t("finding4-repo-other", True, is_refused(b_, {"op": "issue_view", "repo": "other/secret", "number": 3}))
    t("finding4-api-other", True, is_refused(b_, {"op": "api_get", "path": "repos/other/secret/contents/x"}))
    t("finding4-api-other-fork", True, is_refused(b_, {"op": "api_get", "path": "repos/someone/app"}))
    t("finding4-pr-url", True, is_refused(b_, {"op": "pr_view", "pr": "https://github.com/other/x/pull/1"}))
    t("finding4-gql-select-other", True, is_refused(b_, dict(own, select=[{"g": "orgs", "n": 1}])))
    # The engine's shipped queries all fit the shape (duty-builder.sh, as run).
    import re as _re
    src = open(os.path.join(ROOT, "shared", "lib", "duty-builder.sh")).read()
    shipped = [q.replace("'\"$OPERATING_LIMIT_GITHUB_PANEL_NODES\"'", "20")
                .replace("'\"$OPERATING_LIMIT_GITHUB_CONNECTION_NODES\"'", "100")
               for q in _re.findall(r"gh api graphql -f query='(query\(.*?)'\s+-f owner", src, _re.S)]
    t("gql-shipped-queries-found", True, len(shipped) >= 5)
    t("gql-shipped-queries-answered", [], [q[:60] for q in shipped if is_refused(b_, dict(own, query=q))])

    # The member's repositories: FLEET_REPO, else its own selection within repos.txt.
    os.makedirs(os.path.join(CONF, "repos.d"))
    with open(os.path.join(CONF, "repos.d", "b1.txt"), "w") as f:
        f.write("acme/app\nother/secret\n")
    t("member-repos-selection-within-fleet", ["acme/app"], ghread.member_repos("b1"))
    with open(os.path.join(CONF, "fleet.conf"), "a") as f:
        f.write("FLEET_REPO=acme/one\n")
    t("member-repos-fleet-repo", ["acme/one"], ghread.member_repos("b1"))
    with open(os.path.join(CONF, "fleet.conf"), "w") as f:
        f.write("HOST_MIRROR=1\n")
    shutil.rmtree(os.path.join(CONF, "repos.d"))

    # --- the credential ---------------------------------------------------------
    t("credential-member-pool-entry", ("ghp_MEMBER_ONE", "bot-one"), ghread.credential_of("b1"))
    t("credential-none-refused-by-name", True,
      "crew creds assign b2" in refused(ghread.credential_of, "b2"))
    t("credential-empty-refused", True, is_refused(ghread.credential_of, "b3"))
    t("credential-off-roster-refused", True, is_refused(ghread.credential_of, "nobody"))

    # --- how gh runs, and the answer back into the box --------------------------
    duty = os.path.join(TMP, "duty-b1")
    os.makedirs(os.path.join(duty, "bin"))
    os.symlink(os.path.join(ROOT, "shared", "bin", "crew-gh.sh"), os.path.join(duty, "bin", "crew-gh.sh"))
    door = lambda box, mid: ["env", "DUTY_DIR=" + duty, "bash", "-c", ghread.DELIVER_SCRIPT, mid]  # noqa: E731

    def landed(mid):
        d = os.path.join(duty, "ghread", mid)
        if not os.path.isdir(d):
            return None
        return tuple(open(os.path.join(d, n), "rb").read() for n in ("out", "err", "rc"))

    msg = {"type": "gh-read", "body": json.dumps({"op": "pr_view", "repo": "acme/app", "pr": "bot-one:feat/12-x",
                                                  "fields": ["headRefOid"]}), "sender": "b2"}
    t("handle-delivered", True, ghread.handle("b1", "m1", msg, command=door))
    rec = last_gh()
    t("gh-argv-built", ["pr", "view", "--repo=acme/app", "--json=headRefOid", "--", "bot-one:feat/12-x"], rec["argv"])
    t("finding2-gh-env-minimal", ["GH_CONFIG_DIR", "GH_HOST", "GH_NO_UPDATE_NOTIFIER", "GH_PAGER", "GH_PROMPT_DISABLED",
                                  "GH_TOKEN", "HOME", "LANG", "NO_COLOR", "PATH", "TMPDIR"], rec["env_keys"])
    t("gh-member-token", "ghp_MEMBER_ONE", rec["env"]["GH_TOKEN"])
    t("gh-no-ambient-github-token", None, rec["env"]["GITHUB_TOKEN"])
    t("gh-host-pinned", "github.com", rec["env"]["GH_HOST"])
    t("gh-empty-cwd", [], [e for e in rec["cwd_entries"] if e != "config"])
    t("gh-own-config-dir", True, rec["env"]["GH_CONFIG_DIR"].startswith(rec["cwd"]))
    t("gh-no-prompt", "1", rec["env"]["GH_PROMPT_DISABLED"])
    t("gh-work-dir-removed", False, os.path.exists(rec["cwd"]))
    t("answer-landed-whole", (b'{"number": 12, "headRefOid": "abc"}\n', b"a warning\n", b"0\n"), landed("m1"))
    t("sender-field-never-read", "ghp_MEMBER_ONE", last_gh()["env"]["GH_TOKEN"])

    open(os.path.join(TMP, "gh.rc"), "w").write("4")
    ghread.handle("b1", "m2", {"body": json.dumps({"op": "issue_view", "number": 3})}, command=door)
    t("gh-status-carried", b"4\n", landed("m2")[2])
    os.unlink(os.path.join(TMP, "gh.rc"))

    n_before = sum(1 for _ in open(GHLOG))
    ghread.handle("b1", "m3", {"body": json.dumps({"op": "pr_merge", "pr": 1})}, command=door)
    out, err, rc = landed("m3")
    t("refusal-delivered", (b"", b"1\n"), (out, rc))
    t("refusal-says-why", True, b"the host refused this read" in err and b"not a read this host answers" in err)
    t("refusal-never-runs-gh", n_before, sum(1 for _ in open(GHLOG)))
    ghread.handle("b2", "m4", {"body": json.dumps({"op": "issue_view", "number": 3})}, command=door)
    t("no-credential-delivered-as-refusal", True, b"crew creds assign b2" in landed("m4")[1])
    ghread.handle("b1", "m5", {"body": "not json"}, command=door)
    t("bad-body-refused", b"1\n", landed("m5")[2])

    open(os.path.join(TMP, "gh.big"), "w").write("64")
    old_max = ghread.MAX_OUT
    ghread.MAX_OUT = 32
    import time as _time
    t0 = _time.time()
    ghread.handle("b1", "m6", {"body": json.dumps({"op": "pr_diff", "pr": 1})}, command=door)
    t("answer-past-cap-refused", (b"", b"1\n"), (landed("m6")[0], landed("m6")[2]))
    t("finding7-answer-past-cap-says-size", True, b"past" in landed("m6")[1] and b"MiB" in landed("m6")[1])
    t("finding7-answer-past-cap-not-a-hang", True, _time.time() - t0 < 15)
    ghread.MAX_OUT = old_max
    os.unlink(os.path.join(TMP, "gh.big"))

    with open(os.path.join(CONF, "fleet.conf"), "w") as f:
        f.write("HOST_MIRROR=0\n")
    n_before = sum(1 for _ in open(GHLOG))
    ghread.handle("b1", "m7", {"body": json.dumps({"op": "issue_view", "number": 3})}, command=door)
    t("switch-off-refused", True, b"HOST_MIRROR is off" in landed("m7")[1])
    t("switch-off-never-runs-gh", n_before, sum(1 for _ in open(GHLOG)))
    with open(os.path.join(CONF, "fleet.conf"), "w") as f:
        f.write("HOST_MIRROR=1\n")

    t("deliver-refuses-bad-id", 2, subprocess.run(door("b1", "../x"), input=ghread.frame(0, b"", b""),
                                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode)
    t("deliver-short-answer-not-landed", (1, None),
      (subprocess.run(door("b1", "m8"), input=b"CREW-GH 1 0 10 0\nabc", stdout=subprocess.DEVNULL,
                      stderr=subprocess.DEVNULL).returncode, landed("m8")))

    # --- the pool: no one box takes it (finding 5) ------------------------------
    ran, refusals, now = [], [], [1000.0]
    pool = ghread.Reads(run=lambda box, mid, m: ran.append((box, mid)),
                        refuse=lambda box, mid, why: refusals.append((box, mid, why)),
                        clock=lambda: now[0], start=False)
    for i in range(ghread.MAX_QUEUED):
        pool.submit("b1", "q%d" % i, msg)
    t("pool-queue-cap-accepts", True, pool.submit("b2", "other", msg))
    t("finding5-queue-cap-refuses", False, pool.submit("b1", "over", msg))
    _time.sleep(0.2)
    t("finding5-queue-cap-refusal-sent", True, any(r[1] == "over" and "waiting" in r[2] for r in refusals))
    with pool._cv:
        order = [pool.take()[0] for _ in range(3)]
    t("pool-takes-boxes-in-turn", ["b1", "b2", "b1"], order)
    with pool._cv:
        t("pool-running-cap", None if ghread.MAX_RUNNING == 2 else "x", pool.take())
    pool.done("b1")
    rate = ghread.Reads(run=lambda *a: None, refuse=lambda box, mid, why: refusals.append((box, mid, why)),
                        clock=lambda: now[0], start=False)
    for i in range(ghread.RATE_MAX):
        rate.submit("b3", "r%d" % i, msg)
        with rate._cv:
            job = rate.take()
        rate.done(job[0])
    t("finding5-rate-refuses", False, rate.submit("b3", "r-over", msg))
    now[0] += ghread.RATE_WINDOW_S + 1
    t("finding5-rate-window-passes", True, rate.submit("b3", "r-later", msg))
    live = ghread.Reads(run=lambda box, mid, m: ran.append((box, mid)), refuse=lambda *a: None, workers=1)
    live.submit("b1", "live1", msg)
    for _ in range(50):
        if ("b1", "live1") in ran:
            break
        _time.sleep(0.05)
    t("pool-worker-runs", True, ("b1", "live1") in ran)

    # The log keeps no gh-read payload (finding 5); other types keep theirs.
    store = os.path.join(TMP, "bus.sqlite")
    raw = json.dumps({"type": "gh-read", "body": json.dumps({"op": "user"})}).encode()
    bus.collect("b1", "p1", raw, roles=["builder"], path=store)
    bus.register_type("test-keep", ["builder"])
    bus.collect("b1", "p2", json.dumps({"type": "test-keep"}).encode(), roles=["builder"], path=store)
    import sqlite3
    rows = dict(sqlite3.connect(store).execute("SELECT msg_id, payload FROM events WHERE kind='bus-message'").fetchall())
    t("finding5-gh-read-no-payload", None, rows.get("p1"))
    t("bus-other-types-keep-payload", True, bool(rows.get("p2")))

    # --- the hook -------------------------------------------------------------
    class Rec:
        def __init__(self):
            self.got = []

        def submit(self, box, mid, m):
            self.got.append(mid)
    r = Rec()
    ghread.on_message("b1", "rerun", msg, "x1", reads=r)
    t("hook-ignores-other-types", [], r.got)
    ghread.on_message("b1", "gh-read", msg, "x2", reads=r)
    t("hook-queues-off-thread", ["x2"], r.got)
finally:
    shutil.rmtree(TMP, ignore_errors=True)

print("ghread: passed %d, failed %d" % (passed, len(failures)))
sys.exit(1 if failures else 0)
