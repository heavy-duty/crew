"""The bus type `gh-read` (#1024 PR 1): a member's GitHub reads, answered by
the engine through a fixed set of TYPED operations.

THE BOUNDARY IS HERE, NOT IN THE BOX. No string the box sends is ever handed
to gh as an argument it could read as a flag, a field, a file, a template or
an endpoint: a request names one operation and gives typed, validated fields,
and the host builds gh's argv itself from that operation's fixed template.
Values go after `--`, or attached to a flag the template names (`--state=…`),
or as a fixed `--raw-field=k=v` whose value is validated; nothing a box sends
can start with `-` or `@` where gh would read it. gh never runs a jq program
or a Go template here (`--jq env` would print the environment): the host
returns gh's raw output and the box's shim (shared/bin/crew-gh.sh) applies
any --jq itself, in the box.

THE ASK, posted by the shim, which turns the box's `gh …` into one operation
or, when it cannot, runs the box's own gh (PR 1; refused from PR 3):

    crew-post.sh gh-read --body '{"op":"pr_view","repo":"acme/app","pr":"12","fields":["headRefOid"]}'

THE OPERATIONS (OPS), each with its fields:

    pr_list      repo state author head base labels limit fields
    pr_view      repo pr fields comments          (pr: a number or [owner:]branch)
    pr_checks    repo pr fields
    pr_diff      repo pr name_only patch
    issue_list   repo state author assignee labels limit fields
    issue_view   repo number fields comments
    run_list     repo branch workflow status commit limit fields
    run_view     repo run job mode fields         (mode: summary | log | log_failed)
    repo_view    repo fields
    api_get      path query paginate              (path: repos/<owner>/<name>[/<resource>/…],
                                                   resource in API_RESOURCES)
    graphql_pr   repo number select               (select: named field groups, GQL_GROUPS)
    user

`fields` given asks for gh's JSON (`--json`); absent, gh's own text. Every
repository is one of the member's (FLEET_REPO, #1014; else its per-box
selection within repos.txt; else repos.txt); `api_get` may also read the
member's own fork of one. GraphQL is one query shape the engine ships — a
pull request of the member's repository and a selection of named field
groups with bounded counts — never a document the box wrote.

WHAT THE ENGINE DOES:

  0. At the bus's judge (check=, #1016): the switch and the request's form.
     A bad read is the bus's own rejection reply, before it is stored as
     accepted or any thread is spent on it.
  1. On its pool (class Reads; per box at most MAX_QUEUED waiting,
     MAX_RUNNING running, RATE_MAX per RATE_WINDOW_S — past either, a refusal
     through the bus's reply, never a thread): builds the argv (`build`) with
     the member's repositories.
  2. Runs gh on the HOST as the member's OWN gh entry from the host's
     credential pool (#774, `creds=gh:<name>` on its roster line), never the
     App or the host's login, in an empty directory with an empty config
     and a minimal environment, under a deadline and a size cap.
  3. On deliverers of their own (one per box at once, DELIVER_TIMEOUT_S),
     writes the answer back through the one door into the box
     (boxentry.box_exec, as the agent, no login shell):
     `crew-gh.sh --deliver <id>`. A refusal is a bus reply instead.

The bus keeps no payload for this type (bus.register_type payload=False):
the log records that a member read, not what.
Disabled with the switch: a fleet without HOST_MIRROR=1 refuses every ask.
"""

import collections
import json
import os
import re
import shutil
import subprocess
import tempfile
import threading
import time
import urllib.parse

from floor import bus

TYPE = "gh-read"
# Every role a member box may hold: a read is the member's own, as itself.
ROLES = ("builder", "forensics", "reviewer", "triage", "planner", "sentinel", "mechanic", "maintainer")
REQUIRED = ("body",)
RUN_TIMEOUT_S = float(os.environ.get("CREW_GHREAD_TIMEOUT_S", "") or 60)
DELIVER_TIMEOUT_S = 15
MAX_OUT = 16 * 1024 * 1024
# gh runs on WORKERS threads, at most MAX_RUNNING per box; answers go into
# the box on DELIVERERS threads of their own, at most one per box at once, so
# a box whose door hangs holds one deliverer for DELIVER_TIMEOUT_S and no
# worker at all. A box with DELIVER_BACKLOG answers waiting is not run for.
WORKERS = 4
MAX_RUNNING = 1
DELIVERERS = 4
DELIVER_BACKLOG = 2
MAX_QUEUED = 16
RATE_MAX = int(os.environ.get("CREW_GHREAD_RATE_MAX", "") or 300)
RATE_WINDOW_S = 300.0

RE_REPO = re.compile(r"\A[A-Za-z0-9][A-Za-z0-9_.-]{0,99}/[A-Za-z0-9][A-Za-z0-9_.-]{0,99}\Z")
RE_LOGIN = re.compile(r"\A[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})\Z")
RE_BRANCH = re.compile(r"\A[A-Za-z0-9_][A-Za-z0-9._/-]{0,199}\Z")
RE_FIELD = re.compile(r"\A[a-zA-Z][a-zA-Z0-9]{0,39}\Z")
RE_LABEL = re.compile(r"\A[^\x00-\x1f\x7f,\-@][^\x00-\x1f\x7f,]{0,99}\Z")
RE_WORKFLOW = re.compile(r"\A[A-Za-z0-9_][A-Za-z0-9._ -]{0,99}\Z")
RE_SHA = re.compile(r"\A[0-9a-f]{7,40}\Z")
RE_SEGMENT = re.compile(r"\A[A-Za-z0-9_~-][A-Za-z0-9._~-]{0,199}\Z")  # no leading dot: never . or ..
RE_QKEY = re.compile(r"\A[a-z][a-z_]{0,39}\Z")
RE_DIGITS = re.compile(r"\A[0-9]{1,16}\Z")          # ASCII only: str.isdigit takes "²" and "٣"
# api_get: the resources under repos/<owner>/<name>/ a member may read (the
# repository itself too). Default deny: keys, hooks, collaborators, secrets,
# variables, secret scanning and the rest are never read through the host.
API_RESOURCES = {"pulls", "issues", "commits", "compare", "contents", "branches", "git", "check-runs",
                 "check-suites", "statuses", "labels", "releases", "forks", "readme"}
API_ACTIONS = {"runs", "jobs"}


class Refused(Exception):
    pass


# --------------------------------------------------------------------------
# the fleet and the member, as the host knows them
# --------------------------------------------------------------------------

def _config_dir():
    from floor.roster import CONFIG_DIR
    return CONFIG_DIR


def _conf_value(key, config_dir=None):
    """KEY from the fleet's fleet.conf over the shipped defaults; read, never run."""
    here = os.path.dirname(os.path.abspath(__file__))
    defaults = os.path.join(here, "..", "..", "..", "shared", "conf", "fleet.defaults.conf")
    val = ""
    for path in (defaults, os.path.join(config_dir or _config_dir(), "fleet.conf")):
        try:
            with open(path, encoding="utf-8") as f:
                for line in f:
                    if line.startswith(key + "="):
                        val = line.split("=", 1)[1].strip().strip("\"'")
        except OSError:
            pass
    return val


def enabled(config_dir=None):
    return _conf_value("HOST_MIRROR", config_dir) == "1"


def _entries(path):
    out = []
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line and not line.startswith("#"):
                    out.append(line.split()[0])
    except OSError:
        pass
    return out


def member_repos(box, config_dir=None):
    """The repositories the member works, as the host's pool reads them."""
    cd = config_dir or _config_dir()
    one = _conf_value("FLEET_REPO", cd)
    if one:
        return [one] if RE_REPO.match(one) else []
    fleet = [r for r in _entries(os.path.join(cd, "repos.txt")) if RE_REPO.match(r)]
    own = os.path.join(cd, "repos.d", "%s.txt" % box)
    if os.path.isfile(own):
        lower = {r.lower() for r in fleet}
        return [r for r in _entries(own) if r.lower() in lower]
    return fleet


def _pool_dir(config_dir=None):
    return os.environ.get("CREW_CREDENTIALS_DIR") or os.path.join(config_dir or _config_dir(), "credentials")


def credential_of(box, config_dir=None, roster=None):
    """(token, login) of the member's gh entry in the host's pool; Refused
    when it has none. Read from the roster's `creds=` and the pool's files,
    never from anything the box sent."""
    if roster is None:
        from floor.roster import read_roster
        roster = read_roster()
    line = next((u for u in roster if u.get("box") == box), None)
    if line is None:
        raise Refused("%s is not on this fleet's roster" % box)
    name = next((c.split(":", 1)[1] for c in (line.get("creds") or "").split(",") if c.startswith("gh:")), "")
    if not name or not re.match(r"\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\Z", name):
        raise Refused("no gh entry of the host's credential pool is assigned to %s"
                      " (crew creds assign %s gh:<name>)" % (box, box))
    d = os.path.join(_pool_dir(config_dir), "entries", "gh--%s" % name)
    try:
        with open(os.path.join(d, "secret"), encoding="utf-8") as f:
            token = f.read().strip()
    except OSError:
        raise Refused("the pool's gh entry %s, assigned to %s, holds no token" % (name, box))
    login = ""
    try:
        with open(os.path.join(d, "meta"), encoding="utf-8") as f:
            for line in f:
                if line.startswith("login="):
                    login = line.split("=", 1)[1].strip()
    except OSError:
        pass
    if not token:
        raise Refused("the pool's gh entry %s, assigned to %s, holds no token" % (name, box))
    return token, login



# --------------------------------------------------------------------------
# the operations: typed fields in, gh's argv built here
# --------------------------------------------------------------------------

def _gql_norm(text):
    """One spelling of a GraphQL selection: whitespace runs to one space,
    none beside punctuation. The shim's queries and GQL_GROUPS compare in it."""
    t = re.sub(r"\s+", " ", text or "").strip()
    return re.sub(r" ?([{}():,!]) ?", r"\1", t)


GQL_PREFIX = _gql_norm("query($owner:String!,$name:String!,$num:Int!){"
                       " repository(owner:$owner,name:$name){ pullRequest(number:$num){")
GQL_SUFFIX = "}}}"
# The field groups a pull request query may select: name -> its text, with N a
# count from 1 to 100. Scalars match only as whole words.
GQL_GROUPS = collections.OrderedDict((name, _gql_norm(text)) for name, text in (
    ("id", "id"), ("isDraft", "isDraft"), ("headRefOid", "headRefOid"), ("body", "body"),
    ("mergeable", "mergeable"), ("author", "author{login}"),
    ("labels", "labels(first:N){nodes{name}}"),
    ("comments_last", "comments(last:N){nodes{author{login} body createdAt}}"),
    ("comments_first", "comments(first:N){totalCount nodes{author{login} body url createdAt}}"),
    ("review_requests", "reviewRequests(first:N){nodes{requestedReviewer{... on User{login}}}}"),
    ("verdicts", "latestOpinionatedReviews(first:N){nodes{author{login} state submittedAt commit{oid}}}"),
    ("verdicts_short", "latestOpinionatedReviews(first:N){nodes{author{login} state commit{oid}}}"),
    ("commits_last", "commits(last:N){totalCount nodes{commit{oid committedDate}}}"),
    ("reviews_first", "reviews(first:N){totalCount nodes{author{login} state commit{oid} submittedAt}}"),
))
_GQL_RX = collections.OrderedDict(
    (name, re.compile(re.escape(text).replace(":N\\)", ":([1-9][0-9]?|100)\\)") + (r"(?![A-Za-z0-9_])" if text.isalnum() else "")))
    for name, text in GQL_GROUPS.items())


def gql_select(query):
    """The named groups (name, count) a pull request query selects, or Refused.
    The box's text is only read here; the query gh runs is built from GQL_GROUPS."""
    q = _gql_norm(query)
    if not (q.startswith(GQL_PREFIX) and q.endswith(GQL_SUFFIX)):
        raise Refused("graphql is answered only for the engine's pull request query shape")
    body, pos, out = q[len(GQL_PREFIX):-len(GQL_SUFFIX)], 0, []
    while pos < len(body):
        if body[pos] == " ":
            pos += 1
            continue
        for name, rx in _GQL_RX.items():
            m = rx.match(body, pos)
            if m:
                out.append({"g": name, "n": int(m.group(1)) if m.groups() else 0})
                pos = m.end()
                break
        else:
            raise Refused("graphql selects a field the engine does not answer (at %r)" % body[pos:pos + 40])
    if not out or len(out) > 20:
        raise Refused("graphql selects nothing, or too much")
    return out


def gql_query(select):
    if not isinstance(select, list) or not 1 <= len(select) <= 20:
        raise Refused("graphql selects 1 to 20 groups")
    parts = []
    for s in select:
        if not isinstance(s, dict) or s.get("g") not in GQL_GROUPS:
            raise Refused("an unknown graphql group")
        text = GQL_GROUPS[s["g"]]
        if ":N)" in text:
            n = s.get("n")
            if not isinstance(n, int) or isinstance(n, bool) or not 1 <= n <= 100:
                raise Refused("a graphql count is 1 to 100")
            text = text.replace(":N)", ":%d)" % n)
        parts.append(text)
    return GQL_PREFIX + " ".join(parts) + GQL_SUFFIX


def _str(req, key, rx, what=None, required=False):
    v = req.get(key)
    if v is None or v == "":
        if required:
            raise Refused("%s is required" % (what or key))
        return None
    if not isinstance(v, str) or not rx.match(v):
        raise Refused("%s is not valid" % (what or key))
    return v


def _int(req, key, lo, hi, required=False):
    v = req.get(key)
    if v is None:
        if required:
            raise Refused("%s is required" % key)
        return None
    if isinstance(v, str) and RE_DIGITS.match(v):
        v = int(v)
    if not isinstance(v, int) or isinstance(v, bool) or not lo <= v <= hi:
        raise Refused("%s must be a number from %d to %d" % (key, lo, hi))
    return v


def _enum(req, key, values, default=None):
    v = req.get(key, default)
    if v is None:
        return None
    if v not in values:
        raise Refused("%s must be one of %s" % (key, ", ".join(values)))
    return v


def _bool(req, key):
    v = req.get(key, False)
    if not isinstance(v, bool):
        raise Refused("%s must be true or false" % key)
    return v


def _fields(req):
    v = req.get("fields")
    if v is None:
        return []
    if not isinstance(v, list) or not 1 <= len(v) <= 60 or not all(isinstance(f, str) and RE_FIELD.match(f) for f in v):
        raise Refused("fields must be 1 to 60 field names")
    return ["--json=" + ",".join(v)]


def _labels(req, key="labels"):
    v = req.get(key) or []
    if not isinstance(v, list) or len(v) > 10 or not all(isinstance(x, str) and RE_LABEL.match(x) for x in v):
        raise Refused("labels must be at most 10 label names")
    return ["--label=" + x for x in v]


def _person(req, key):
    v = req.get(key)
    if v is None:
        return []
    if v != "@me" and not (isinstance(v, str) and RE_LOGIN.match(v)):
        raise Refused("%s must be @me or a login" % key)
    return ["--%s=%s" % (key, v)]


def _pr(req):
    """A pull request: a number, or a branch (`owner:branch` for a fork's)."""
    v = req.get("pr")
    if isinstance(v, int) and not isinstance(v, bool) and 1 <= v <= 10 ** 9:
        return str(v)
    if isinstance(v, str):
        if RE_DIGITS.match(v) and 1 <= int(v) <= 10 ** 9:
            return v
        if RE_DIGITS.match(v):
            raise Refused("pr must be a number from 1 to 1000000000 or a branch")
        owner, _, branch = v.rpartition(":")
        if (not owner or RE_LOGIN.match(owner)) and RE_BRANCH.match(branch) and ".." not in branch:
            return v
    raise Refused("pr must be a number or a branch")


def _repo(req, repos):
    v = req.get("repo")
    if v is None and repos is None:
        return "owner/name"
    if v is None and len(repos) == 1:
        return repos[0]
    if v is None:
        raise Refused("which repository? the member works several; name one with -R")
    if not isinstance(v, str) or not RE_REPO.match(v):
        raise Refused("repo must be OWNER/NAME")
    if repos is not None and v.lower() not in {r.lower() for r in repos}:
        raise Refused("repository %s is not one of this member's" % (v if isinstance(v, str) else "?"))
    return v


def api_path(req, repos, login):
    """`repos/<owner>/<name>/…` of one of the member's repositories (or its own
    fork of one), its segments plain, and the typed query URL-encoded here."""
    p = req.get("path")
    if not isinstance(p, str) or len(p) > 1000:
        raise Refused("path must be repos/<owner>/<name>/…")
    segs = p.strip("/").split("/")
    if len(segs) < 3 or segs[0] != "repos" or not all(RE_SEGMENT.match(s) for s in segs[1:]):
        raise Refused("path must be repos/<owner>/<name>/… with plain segments")
    if len(segs) > 3 and segs[3] not in API_RESOURCES and not (
            segs[3] == "actions" and len(segs) > 4 and segs[4] in API_ACTIONS):
        raise Refused("%s of a repository is not read through the host" % "/".join(segs[3:5]))
    repo = "%s/%s" % (segs[1], segs[2])
    if repos is not None:
        mine = {r.lower() for r in repos}
        if login:
            mine |= {("%s/%s" % (login, r.split("/", 1)[1])).lower() for r in repos}
        if repo.lower() not in mine:
            raise Refused("repository %s is not one of this member's" % repo)
    q = req.get("query") or {}
    if not isinstance(q, dict) or len(q) > 20:
        raise Refused("query must be at most 20 key/value pairs")
    pairs = []
    for k in sorted(q):
        v = q[k]
        if isinstance(v, int) and not isinstance(v, bool):
            v = str(v)
        if not RE_QKEY.match(k) or not isinstance(v, str) or len(v) > 400 or re.search(r"[\x00-\x1f\x7f]", v):
            raise Refused("query key %r or its value is not valid" % k)
        pairs.append((k, v))
    path = "/".join(segs)
    return path + ("?" + urllib.parse.urlencode(pairs) if pairs else "")


# Each operation's fields; a request naming any other is refused, so nothing
# a box adds is ever quietly dropped or passed on.
KEYS = {
    "user": (), "api_get": ("path", "query", "paginate"),
    "pr_list": ("repo", "state", "author", "head", "base", "labels", "limit", "fields"),
    "issue_list": ("repo", "state", "author", "assignee", "labels", "limit", "fields"),
    "pr_view": ("repo", "pr", "fields", "comments"), "pr_checks": ("repo", "pr", "fields"),
    "pr_diff": ("repo", "pr", "name_only", "patch"), "issue_view": ("repo", "number", "fields", "comments"),
    "run_list": ("repo", "branch", "workflow", "status", "commit", "limit", "fields"),
    "run_view": ("repo", "run", "job", "mode", "fields"), "repo_view": ("repo", "fields"),
    "graphql_pr": ("repo", "number", "query", "select"),
}


def build(req, repos, login=""):
    """gh's argv for one typed request; Refused when any field does not validate.
    REPOS None checks the form alone (the bus's judge, before any member is
    known); the answer checks it again with the member's repositories.
    Never a --jq, --template, --input, a field from a file, or a box string
    where gh would read a flag."""
    if not isinstance(req, dict):
        raise Refused("a read is a JSON object naming an op")
    op = req.get("op")
    if op not in KEYS:
        raise Refused("%r is not a read this host answers" % (op,))
    extra = sorted(set(req) - set(KEYS[op]) - {"op"})
    if extra:
        raise Refused("%s takes no %s" % (op, ", ".join(extra)))
    if op == "user":
        return ["api", "--method=GET", "--", "user"]
    if op == "api_get":
        argv = ["api", "--method=GET"] + (["--paginate"] if _bool(req, "paginate") else [])
        return argv + ["--", api_path(req, repos, login)]
    repo = _repo(req, repos)
    r = "--repo=" + repo
    if op == "pr_list":
        argv = ["pr", "list", r, "--state=" + _enum(req, "state", ("open", "closed", "merged", "all"), "open"),
                "--limit=%d" % (_int(req, "limit", 1, 1000) or 30)]
        argv += _person(req, "author")
        for k in ("head", "base"):
            v = _str(req, k, RE_BRANCH)
            if v:
                argv.append("--%s=%s" % (k, v))
        return argv + _labels(req) + _fields(req)
    if op == "issue_list":
        argv = ["issue", "list", r, "--state=" + _enum(req, "state", ("open", "closed", "all"), "open"),
                "--limit=%d" % (_int(req, "limit", 1, 1000) or 30)]
        return argv + _person(req, "author") + _person(req, "assignee") + _labels(req) + _fields(req)
    if op == "pr_view":
        return ["pr", "view", r] + _fields(req) + (["--comments"] if _bool(req, "comments") else []) + ["--", _pr(req)]
    if op == "pr_checks":
        return ["pr", "checks", r] + _fields(req) + ["--", _pr(req)]
    if op == "pr_diff":
        return (["pr", "diff", r, "--color=never"] + (["--name-only"] if _bool(req, "name_only") else [])
                + (["--patch"] if _bool(req, "patch") else []) + ["--", _pr(req)])
    if op == "issue_view":
        n = _int(req, "number", 1, 10 ** 9, required=True)
        return ["issue", "view", r] + _fields(req) + (["--comments"] if _bool(req, "comments") else []) + ["--", str(n)]
    if op == "run_list":
        argv = ["run", "list", r, "--limit=%d" % (_int(req, "limit", 1, 1000) or 20)]
        for k, rx in (("branch", RE_BRANCH), ("workflow", RE_WORKFLOW), ("commit", RE_SHA)):
            v = _str(req, k, rx)
            if v:
                argv.append("--%s=%s" % (k, v))
        st = _enum(req, "status", ("queued", "completed", "in_progress", "requested", "waiting", "pending",
                                   "action_required", "cancelled", "failure", "neutral", "skipped", "stale",
                                   "startup_failure", "success", "timed_out"))
        return argv + (["--status=" + st] if st else []) + _fields(req)
    if op == "run_view":
        run = _int(req, "run", 1, 10 ** 15, required=True)
        job = _int(req, "job", 1, 10 ** 15)
        mode = _enum(req, "mode", ("summary", "log", "log_failed"), "summary")
        argv = ["run", "view", r] + (["--job=%d" % job] if job else [])
        if mode == "log":
            argv.append("--log")
        elif mode == "log_failed":
            argv.append("--log-failed")
        else:
            argv += _fields(req)
        return argv + ["--", str(run)]
    if op == "repo_view":
        return ["repo", "view"] + _fields(req) + ["--", repo]
    # graphql_pr: the engine's own query text, the member's repository's
    # owner and name, and a number.
    n = _int(req, "number", 1, 10 ** 9, required=True)
    sel = req.get("select")
    if isinstance(req.get("query"), str):
        sel = gql_select(req["query"])
    if not isinstance(sel, list):
        raise Refused("graphql_pr needs its query or its selection")
    owner, name = repo.split("/", 1)
    return ["api", "graphql", "--raw-field=query=" + gql_query(sel),
            "--raw-field=owner=" + owner, "--raw-field=name=" + name, "--field=num=%d" % n]


# --------------------------------------------------------------------------
# running gh, and the answer back into the box
# --------------------------------------------------------------------------

def _read_capped(stream, cap, sink, over, proc):
    """Read STREAM into SINK; past CAP, kill gh at once (a writer blocked on
    a full pipe would otherwise hold the answer until the deadline)."""
    while True:
        chunk = stream.read1(65536)
        if not chunk:
            return
        if sum(len(c) for c in sink) + len(chunk) > cap:
            over.set()
            _killpg(proc, wait=False)
            return
        sink.append(chunk)


def run_gh(argv, token, timeout=None):
    """(rc, stdout bytes, stderr bytes) of gh ARGV, as TOKEN, in an empty
    directory with an empty gh config and nothing else of the host's
    environment; never the host's own login."""
    gh = os.environ.get("CREW_GHREAD_GH") or shutil.which("gh") or "gh"
    work = tempfile.mkdtemp(prefix="crew-ghread.")
    try:
        os.makedirs(os.path.join(work, "config"))
        env = {"PATH": "/usr/local/bin:/usr/bin:/bin", "HOME": work, "LANG": "C.UTF-8", "TMPDIR": work,
               "GH_TOKEN": token, "GH_HOST": "github.com", "GH_CONFIG_DIR": os.path.join(work, "config"),
               "GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1", "GH_PAGER": "cat", "NO_COLOR": "1"}
        try:
            p = subprocess.Popen([gh] + list(argv), cwd=work, env=env, stdin=subprocess.DEVNULL,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, start_new_session=True)
        except OSError as e:
            return 127, b"", ("crew-gh: gh could not run on the host: %s\n" % e).encode()
        out, err, over = [], [], threading.Event()
        readers = [threading.Thread(target=_read_capped, args=(p.stdout, MAX_OUT, out, over, p), daemon=True),
                   threading.Thread(target=_read_capped, args=(p.stderr, MAX_OUT, err, over, p), daemon=True)]
        for r in readers:
            r.start()
        try:
            rc = p.wait(timeout or RUN_TIMEOUT_S)
        except subprocess.TimeoutExpired:
            _killpg(p)
            return 1, b"", ("crew-gh: gh did not answer within %ds on the host\n" % (timeout or RUN_TIMEOUT_S)).encode()
        for r in readers:
            r.join(5)
        if over.is_set():
            return 1, b"", ("crew-gh: the answer is past %d MiB; narrow the read (--limit, fewer fields)\n"
                            % max(1, MAX_OUT >> 20)).encode()
        return rc, b"".join(out), b"".join(err)
    finally:
        shutil.rmtree(work, ignore_errors=True)


def _killpg(p, wait=True):
    try:
        os.killpg(p.pid, 9)
    except OSError:
        pass
    if wait:
        try:
            p.wait(5)
        except subprocess.TimeoutExpired:
            pass


DELIVER_SCRIPT = 'exec "${DUTY_DIR:-$HOME/duty}/bin/crew-gh.sh" --deliver "$0"'


def deliver_command(box, msg_id):
    from floor.boxentry import box_exec
    return box_exec(box, "bash", "--noprofile", "--norc", "-c", DELIVER_SCRIPT, msg_id)


def frame(rc, out, err):
    rc = rc if isinstance(rc, int) and 0 <= rc <= 255 else 1
    return b"CREW-GH 1 %d %d %d\n" % (rc, len(out), len(err)) + out + err


def deliver(box, msg_id, rc, out, err, command=None):
    """Write the answer into BOX through its door; True when it landed."""
    argv = (command or deliver_command)(box, msg_id)
    try:
        p = subprocess.run(argv, input=frame(rc, out, err), stdout=subprocess.DEVNULL,
                           stderr=subprocess.PIPE, timeout=DELIVER_TIMEOUT_S, start_new_session=True)
    except (OSError, subprocess.TimeoutExpired) as e:
        bus._log("%s: the answer to %s could not be delivered: %s" % (box, msg_id, e))
        return False
    if p.returncode != 0:
        bus._log("%s: the answer to %s was refused: %s" % (
            box, msg_id, p.stderr.decode("utf-8", "replace").strip()[-200:]))
        return False
    return True


def refusal(reason):
    return 1, b"", ("crew-gh: the host refused this read: %s\n" % reason).encode()


def check(msg):
    """The bus's judge-time check (#1016's check=): the switch, and the
    request's form — its op, its fields, their values — before the ask is
    stored as accepted or any thread is spent on it. A refusal here is the
    bus's own rejection reply, said to the box at once. The member's
    repositories and credential are checked again when it is answered."""
    try:
        if not enabled():
            return "this fleet does not read through the host (HOST_MIRROR is off)"
        try:
            req = json.loads(msg.get("body") or "")
        except (ValueError, TypeError, RecursionError):
            return "body must be a JSON object naming an op"
        build(req, None)
    except Refused as e:
        return str(e)
    return None


def answer(box, msg, config_dir=None, roster=None, gh=None):
    """("answer", rc, stdout, stderr), gh's own; or ("refuse", why). Never
    raises: whatever goes wrong is said to the box, which is waiting."""
    try:
        if not enabled(config_dir):
            raise Refused("this fleet does not read through the host (HOST_MIRROR is off)")
        try:
            req = json.loads(msg.get("body") or "")
        except (ValueError, TypeError, RecursionError):
            raise Refused("body must be a JSON object naming an op")
        token, login = credential_of(box, config_dir, roster)
        argv = build(req, member_repos(box, config_dir), login)
    except Refused as e:
        return ("refuse", str(e))
    except Exception as e:                                  # noqa: BLE001
        return ("refuse", "the host could not read this ask: %s" % type(e).__name__)
    try:
        rc, out, err = (gh or run_gh)(argv, token)
    except Exception as e:                                  # noqa: BLE001
        return ("answer",) + refusal("gh failed on the host: %s" % type(e).__name__)
    return ("answer", rc, out, err)


def reply_refusal(box, msg_id, why, path=None):
    """A refusal through the bus's own reply path: one row, sent on the box's
    stream with the next line it reads — no thread, no exec into the box."""
    bus.reply(box, msg_id + ".reply", bus.reply_body(msg_id, TYPE, "rejected", why), path=path)


def handle(box, msg_id, msg, config_dir=None, roster=None, gh=None, command=None, refuse=None):
    """Answer one ask whole, here (the pool splits this into its two halves)."""
    res = answer(box, msg, config_dir, roster, gh)
    if res[0] == "refuse":
        (refuse or reply_refusal)(box, msg_id, res[1])
        return False
    return deliver(box, msg_id, res[1], res[2], res[3], command)


# --------------------------------------------------------------------------
# the bus, and the pool: no one box takes it
# --------------------------------------------------------------------------

class Reads:
    """Asks answered box by box in turn, in two halves on threads of their
    own: WORKERS run gh (at most MAX_RUNNING per box), DELIVERERS write the
    answers into the boxes (at most one per box at once, DELIVER_TIMEOUT_S
    each). A box with DELIVER_BACKLOG answers not yet delivered is not run
    for, so a box whose door hangs holds one deliverer and nothing else.
    Per box at most MAX_QUEUED waiting and RATE_MAX asks a RATE_WINDOW_S; past
    either, the ask is refused through the bus's reply, at once, in the
    caller — never a thread per ask."""

    def __init__(self, run=None, deliver_fn=None, refuse=None, workers=WORKERS, deliverers=DELIVERERS,
                 clock=time.time, start=True):
        self._run = run or (lambda box, mid, msg: answer(box, msg))
        self._deliver = deliver_fn or (lambda box, mid, rc, out, err: deliver(box, mid, rc, out, err))
        self._refuse = refuse or reply_refusal
        self._queues = collections.OrderedDict()
        self._answers = collections.OrderedDict()
        self._running = collections.Counter()
        self._delivering = collections.Counter()
        self._seen = collections.defaultdict(collections.deque)
        self._cv = threading.Condition()
        self._clock = clock
        if start:
            for i in range(workers):
                threading.Thread(target=self._worker, daemon=True, name="ghread-run-%d" % i).start()
            for i in range(deliverers):
                threading.Thread(target=self._deliverer, daemon=True, name="ghread-deliver-%d" % i).start()

    def submit(self, box, msg_id, msg):
        """True when queued; False when refused (and the refusal is sent)."""
        why = None
        with self._cv:
            now = self._clock()
            seen = self._seen[box]
            while seen and now - seen[0] > RATE_WINDOW_S:
                seen.popleft()
            q = self._queues.get(box)
            if q is not None and len(q) >= MAX_QUEUED:
                why = "this box has %d reads waiting already; read less at once" % MAX_QUEUED
            elif len(seen) >= RATE_MAX:
                why = "this box asked %d reads in %ds, the most it may" % (RATE_MAX, RATE_WINDOW_S)
            else:
                seen.append(now)
                self._queues.setdefault(box, collections.deque()).append((msg_id, msg))
                self._cv.notify_all()
        if why is None:
            return True
        self._refuse_safely(box, msg_id, why)
        return False

    def _refuse_safely(self, box, msg_id, why):
        try:
            self._refuse(box, msg_id, why)
        except Exception as e:                              # noqa: BLE001
            bus._log("%s: gh-read %s refusal failed: %s" % (box, msg_id, e))

    def _backlog(self, box):
        return len(self._answers.get(box, ())) + self._delivering[box]

    def take(self):
        """The next (box, id, msg) to run, in turn, or None; the caller holds _cv."""
        for box in list(self._queues):
            q = self._queues[box]
            if q and self._running[box] < MAX_RUNNING and self._backlog(box) < DELIVER_BACKLOG:
                mid, msg = q.popleft()
                if not q:
                    del self._queues[box]
                else:
                    self._queues.move_to_end(box)
                self._running[box] += 1
                return box, mid, msg
        return None

    def take_answer(self):
        """The next (box, id, answer) to deliver, one per box, in turn; the caller holds _cv."""
        for box in list(self._answers):
            q = self._answers[box]
            if q and not self._delivering[box]:
                mid, ans = q.popleft()
                if not q:
                    del self._answers[box]
                else:
                    self._answers.move_to_end(box)
                self._delivering[box] += 1
                return box, mid, ans
        return None

    def done(self, box, mid=None, result=None):
        """A run finished: its answer queued for delivery, or its refusal sent."""
        refuse = None
        with self._cv:
            self._running[box] -= 1
            if result is not None and result[0] == "answer":
                self._answers.setdefault(box, collections.deque()).append((mid, result[1:]))
            elif result is not None:
                refuse = result[1]
            self._cv.notify_all()
        if refuse is not None:
            self._refuse_safely(box, mid, refuse)

    def delivered(self, box):
        with self._cv:
            self._delivering[box] -= 1
            self._cv.notify_all()

    def _worker(self):
        while True:
            with self._cv:
                job = self.take()
                while job is None:
                    self._cv.wait()
                    job = self.take()
            box, mid, msg = job
            result = None
            try:
                result = self._run(box, mid, msg)
            except Exception as e:                          # noqa: BLE001
                result = ("refuse", "the host could not answer: %s" % type(e).__name__)
            finally:
                self.done(box, mid, result)

    def _deliverer(self):
        while True:
            with self._cv:
                job = self.take_answer()
                while job is None:
                    self._cv.wait()
                    job = self.take_answer()
            box, mid, (rc, out, err) = job
            try:
                self._deliver(box, mid, rc, out, err)
            except Exception as e:                          # noqa: BLE001
                bus._log("%s: gh-read %s delivery failed: %s: %s" % (box, mid, type(e).__name__, e))
            finally:
                self.delivered(box)


_reads = None
_reads_lock = threading.Lock()


def register():
    # Judged by check() before it is stored as accepted; no payload kept: the
    # event log says a member read, not what (#1024).
    bus.register_type(TYPE, ROLES, REQUIRED, check=check, payload=False)


def on_message(box, mtype, msg, msg_id=None, reads=None):
    """The bus's accept hook: answered on the pool, never on the stream's
    thread (a read can take seconds; the stream keeps acking)."""
    global _reads
    if mtype != TYPE or not msg_id:
        return
    if reads is None:
        with _reads_lock:
            if _reads is None:
                _reads = Reads()
        reads = _reads
    reads.submit(box, msg_id, msg)
