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
    t("registry-checked-at-judge", ghread.check, spec["check"])
    t("registry-no-payload", False, spec["payload"])
    body = json.dumps({"op": "pr_view", "repo": "acme/app", "pr": 1})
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
    # Round 2, finding 5: only the repository resources a member reads.
    for path in ("repos/acme/app", "repos/acme/app/pulls/3/reviews", "repos/acme/app/issues/3/timeline",
                 "repos/acme/app/commits/abc/check-runs", "repos/acme/app/compare/a...b", "repos/acme/app/contents/x/y",
                 "repos/acme/app/branches", "repos/acme/app/git/matching-refs/heads/b", "repos/acme/app/check-suites/1",
                 "repos/acme/app/statuses/abc", "repos/acme/app/actions/runs/9/logs", "repos/acme/app/actions/jobs/9/logs",
                 "repos/acme/app/labels", "repos/acme/app/releases", "repos/acme/app/forks"):
        t("r2-finding5-api-allows-" + path.split("/", 3)[-1][:30], "accepted", refused(b_, {"op": "api_get", "path": path}))
    for path in ("repos/acme/app/actions/variables", "repos/acme/app/actions/secrets", "repos/acme/app/secret-scanning/alerts",
                 "repos/acme/app/keys", "repos/acme/app/hooks", "repos/acme/app/collaborators", "repos/acme/app/actions",
                 "repos/acme/app/actions/artifacts", "repos/acme/app/invitations", "repos/acme/app/environments"):
        t("r2-finding5-api-refuses-" + path.split("/", 3)[-1][:30], True, is_refused(b_, {"op": "api_get", "path": path}))
    # Round 2, finding 6: ASCII digits only.
    for v in ("\u00b2", "\u0663", "\uff13", "1\u0663"):
        t("r2-finding6-unicode-digit-number-%r" % v, True, is_refused(b_, {"op": "issue_view", "number": v}))
        t("r2-finding6-unicode-digit-pr-%r" % v, True, is_refused(b_, {"op": "pr_view", "pr": v}))
    t("r2-finding6-ascii-number", "accepted", refused(b_, {"op": "issue_view", "number": "42"}))
    t("r2-finding6-number-too-long", True, is_refused(b_, {"op": "run_view", "run": "1" * 20}))
    # Round 2, finding 9: a selection is 1 to 20 groups, given either way.
    one = {"g": "headRefOid", "n": 0}
    t("r2-finding9-select-empty", True, is_refused(b_, dict(own, select=[])))
    t("r2-finding9-select-21", True, is_refused(b_, dict(own, select=[one] * 21)))
    t("r2-finding9-select-20", "accepted", refused(b_, dict(own, select=[one] * 20)))
    t("r2-finding9-select-not-list", True, is_refused(b_, dict(own, select={"g": "id"})))
    t("r2-finding9-query-21-groups", True, is_refused(ghread.gql_select, gq % " ".join(["headRefOid"] * 21)))
    t("r2-finding9-query-20-groups", 20, len(ghread.gql_select(gq % " ".join(["headRefOid"] * 20))))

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

    # Refusals go through the bus's reply (one row), never an exec into the box.
    said = {}
    rec = lambda box, mid, why: said.__setitem__(mid, why)  # noqa: E731
    n_before = sum(1 for _ in open(GHLOG))
    ghread.handle("b1", "m3", {"body": json.dumps({"op": "pr_merge", "pr": 1})}, command=door, refuse=rec)
    t("refusal-not-delivered-by-exec", None, landed("m3"))
    t("refusal-says-why", True, "not a read this host answers" in said.get("m3", ""))
    t("refusal-never-runs-gh", n_before, sum(1 for _ in open(GHLOG)))
    ghread.handle("b2", "m4", {"body": json.dumps({"op": "issue_view", "number": 3})}, command=door, refuse=rec)
    t("no-credential-refused-by-name", True, "crew creds assign b2" in said.get("m4", ""))
    ghread.handle("b1", "m5", {"body": "not json"}, command=door, refuse=rec)
    t("bad-body-refused", True, "JSON object" in said.get("m5", ""))
    # Whatever else goes wrong is said too: the shim never waits out its 120 s.
    def boom(*a):
        raise KeyError("x")
    ghread.handle("b1", "m5b", {"body": json.dumps({"op": "user"})}, command=door, refuse=rec, roster=boom)
    t("finding6-unexpected-error-refused", True, "could not read this ask: " in said.get("m5b", ""))
    ghread.handle("b1", "m5c", {"body": json.dumps({"op": "user"})}, command=door, refuse=rec, gh=boom)
    t("finding6-gh-error-answered", True, b"gh failed on the host" in (landed("m5c") or (b"", b""))[1])
    # The reply path itself: a row the bus sends on the box's stream.
    rstore = os.path.join(TMP, "replies.sqlite")
    ghread.reply_refusal("b1", "m5d", "a reason", path=rstore)
    owed = dict(bus.owed_replies("b1", path=rstore))
    t("refusal-is-a-bus-reply", ("rejected", "a reason", "gh-read"),
      tuple(json.loads(owed.get("m5d.reply", "{}")).get(k) for k in ("outcome", "reason", "type")))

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
    ghread.handle("b1", "m7", {"body": json.dumps({"op": "issue_view", "number": 3})}, command=door, refuse=rec)
    t("switch-off-refused", True, "HOST_MIRROR is off" in said.get("m7", ""))
    t("switch-off-check-refuses", True, "HOST_MIRROR is off" in (ghread.check({"body": json.dumps({"op": "user"})}) or ""))
    t("switch-off-never-runs-gh", n_before, sum(1 for _ in open(GHLOG)))
    with open(os.path.join(CONF, "fleet.conf"), "w") as f:
        f.write("HOST_MIRROR=1\n")

    t("deliver-refuses-bad-id", 2, subprocess.run(door("b1", "../x"), input=ghread.frame(0, b"", b""),
                                                  stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL).returncode)
    t("deliver-short-answer-not-landed", (1, None),
      (subprocess.run(door("b1", "m8"), input=b"CREW-GH 1 0 10 0\nabc", stdout=subprocess.DEVNULL,
                      stderr=subprocess.DEVNULL).returncode, landed("m8")))

    from floor import boxentry as _be
    _orig_exec = _be.box_exec
    _be.box_exec = lambda box, *a: list(a)
    try:
        t("r2-finding2-door-no-login-shell", ["bash", "--noprofile", "--norc", "-c", ghread.DELIVER_SCRIPT, "m"],
          ghread.deliver_command("b1", "m"))
    finally:
        _be.box_exec = _orig_exec
    # --- the bus's judge: the form is checked before anything is spent ---------
    ghread.register()
    judge = lambda body: bus.judge(json.dumps({"type": "gh-read", "body": body}).encode(), ["builder"])  # noqa: E731
    t("judge-accepts-a-read", "accepted", judge(json.dumps({"op": "pr_view", "repo": "acme/app", "pr": 3}))[1])
    t("judge-refuses-unknown-op", ("rejected", True),
      (judge(json.dumps({"op": "pr_merge"}))[1], "not a read" in judge(json.dumps({"op": "pr_merge"}))[2]))
    t("judge-refuses-bad-field", "rejected", judge(json.dumps({"op": "pr_view", "pr": "-Fx"}))[1])
    t("judge-refuses-not-json", "rejected", judge("nope")[1])
    t("judge-refuses-other-resource", "rejected", judge(json.dumps({"op": "api_get", "path": "repos/acme/app/keys"}))[1])

    # --- the pool: no one box takes it ------------------------------------------
    import threading as _th
    ran, refusals, now = [], [], [1000.0]
    ok = lambda box, mid, m: (ran.append((box, mid)), ("answer", 0, b"", b""))[1]  # noqa: E731
    pool = ghread.Reads(run=ok, refuse=lambda box, mid, why: refusals.append((box, mid, why)),
                        clock=lambda: now[0], start=False)
    for i in range(ghread.MAX_QUEUED):
        pool.submit("b1", "q%d" % i, msg)
    t("pool-queue-cap-accepts", True, pool.submit("b2", "other", msg))
    t("finding5-queue-cap-refuses", False, pool.submit("b1", "over", msg))
    t("finding5-queue-cap-refusal-sent-at-once", True, any(r[1] == "over" and "waiting" in r[2] for r in refusals))
    with pool._cv:
        order = [pool.take()[0], pool.take()[0]]
        t("pool-running-cap", None, pool.take())
    t("pool-takes-boxes-in-turn", ["b1", "b2"], order)
    t("pool-workers-over-twice-running", True, ghread.WORKERS > 2 * ghread.MAX_RUNNING or ghread.MAX_RUNNING == 1)
    pool.done("b1", "q0", ("answer", 0, b"", b""))
    pool.done("b2", "other", ("refuse", "no"))
    t("pool-run-refusal-replied", True, ("b2", "other", "no") in refusals)
    with pool._cv:
        job = pool.take()
    pool.done(job[0], job[1], ("answer", 0, b"", b""))
    with pool._cv:
        t("pool-backlog-holds-box", None, pool.take())
        a1 = pool.take_answer()
        t("pool-one-delivery-per-box", None, pool.take_answer())
    pool.delivered(a1[0])
    rate = ghread.Reads(run=ok, refuse=lambda box, mid, why: refusals.append((box, mid, why)),
                        clock=lambda: now[0], start=False)
    for i in range(ghread.RATE_MAX):
        rate.submit("b3", "r%d" % i, msg)
        with rate._cv:
            job = rate.take()
        rate.done(job[0])
    t("finding5-rate-refuses", False, rate.submit("b3", "r-over", msg))
    now[0] += ghread.RATE_WINDOW_S + 1
    t("finding5-rate-window-passes", True, rate.submit("b3", "r-later", msg))

    # Round 2, finding 2: 3000 asks from one box cost no thread each.
    before = _th.active_count()
    flood_refused = []
    flood = ghread.Reads(run=lambda *a: (_time.sleep(0.5), ("answer", 0, b"", b""))[1],
                         deliver_fn=lambda *a: None, refuse=lambda box, mid, why: flood_refused.append(mid))
    peak = 0
    for i in range(3000):
        flood.submit("h", "f%d" % i, msg)
        peak = max(peak, _th.active_count())
    t("r2-finding2-threads-bounded", True, peak - before <= ghread.WORKERS + ghread.DELIVERERS)
    t("r2-finding2-flood-refused", True, len(flood_refused) >= 3000 - ghread.MAX_QUEUED - 1)

    # Round 2, finding 3: two boxes whose doors hang do not hold a third back
    # past one gh run.
    RUN_S, HANG_S = 0.3, 3.0
    got = {}
    def slow_run(box, mid, m):
        _time.sleep(RUN_S)
        return ("answer", 0, b"", b"")
    def door_of(box, mid, rc, out, err):
        if box.startswith("hostile"):
            _time.sleep(HANG_S)
        got.setdefault(mid, _time.time())
    fair = ghread.Reads(run=slow_run, deliver_fn=door_of, refuse=lambda *a: None)
    for i in range(10):
        fair.submit("hostile1", "x1-%d" % i, msg)
        fair.submit("hostile2", "x2-%d" % i, msg)
    _time.sleep(RUN_S * 2 + 0.2)          # both hostile doors are hanging by now
    t0 = _time.time()
    fair.submit("good", "g1", msg)
    for _ in range(100):
        if "g1" in got:
            break
        _time.sleep(0.05)
    t("r3-finding3-third-box-not-starved", True, "g1" in got and got["g1"] - t0 < RUN_S + 1.0)

    # ... nor two whose gh reads are slow.
    started = {}
    def slow_hostile(box, mid, m):
        started.setdefault(mid, _time.time())
        _time.sleep(HANG_S if box.startswith("hostile") else RUN_S)
        return ("answer", 0, b"", b"")
    fair2 = ghread.Reads(run=slow_hostile, deliver_fn=lambda *a: None, refuse=lambda *a: None)
    for i in range(10):
        fair2.submit("hostile1", "y1-%d" % i, msg)
        fair2.submit("hostile2", "y2-%d" % i, msg)
    _time.sleep(0.2)
    t0 = _time.time()
    fair2.submit("good", "g2", msg)
    for _ in range(100):
        if "g2" in started:
            break
        _time.sleep(0.05)
    t("r3-finding3-slow-gh-not-starving", True, "g2" in started and started["g2"] - t0 < 0.5)

    live = ghread.Reads(run=ok, deliver_fn=lambda *a: None, refuse=lambda *a: None, workers=1, deliverers=1)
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
