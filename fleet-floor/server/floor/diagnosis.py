"""The bus type `diagnosis` (#994): the sentinel service's diagnosis of one
finding, opened or updated on the sentinel's home by the engine as its App.

THE ASK. The sentinel runs as a service (shared/docs/role-services.md): its
MCP server (shared/bin/crew-mcp-sentinel.py) writes one message per diagnosed
finding to the sentinel user's own outbox:

    {"type": "diagnosis", "repo": "<home>", "finding": "<kind:subject>",
     "verdict": "no-action|needs-action|needs-human",
     "remedy": "<hold|restart|restage|drain, needs-action only>",
     "target": "<box, with a remedy, optional>",
     "summary": "<one line>", "body": "<what it checked and ruled out>", ...}

The bus accepts it only from the sentinel's SERVICE stream (bus.py `via`,
floor/services.py): the sender is the unix user whose own outbox it was read
from, never a box, so no box's agent and no other role sharing the host box
(the mechanic service) can post one.

WHAT THE ENGINE DOES, on the floor's one worker (maintain.Asks):

  1. Reads the message again, trusting none of the server's checks: the repo
     is the sentinel's home (the first entry of this chair fleet's
     repos.txt); the finding is one the host staged for the wake the
     message names (the host's own copy of THAT wake, service/staged.d/,
     never the box's: a retry or a floor restart after the next wake still
     checks against what its own wake was handed); the message id is one
     the server writes, not in the future; the verdict
     and remedy are in the vocabulary, a remedy only with needs-action; a
     target only with a remedy, one the host staged AND, read now, a member
     of a project fleet's roster (never a chair); the summary (one line) and
     the analysis are bounded plain text with no control character, no
     `crew-action:` line and no `<!-- crew-` marker (the MCP server's own
     rule, text_problem, so the two never disagree).
  2. Marks the finding's opening handed (services.mark_handed: the host's
     ledger, rolesvc.sh), then finds the open diagnosis for that finding
     that THE APP ITSELF opened — its exact `<slug>[bot]` login, a Bot — or
     a sentinel box opened as its own login (the store's .identity of a
     box on this fleet's roster, a User: switching the service on takes the
     box's issue over, never leaves a second beside it), with the exact
     title `diagnosis: <finding>`, labelled `diagnosis`, and not finished
     (`remedied` and `done`: a later diagnosis is a new issue). An issue
     anyone else opened under that title is never updated, labelled or
     commented: the mechanic reads a diagnosis's body, so a stranger's body
     must never become one by the App's hand.
  3. None: opens `diagnosis: <finding>` labelled `diagnosis` and the verdict.
     One: rewrites its body (the mechanic reads the body) and swaps the
     verdict label — unless its marker names a newer message (an older
     retry never overwrites a newer diagnosis) — unless it already carries `remedied` (a remedy waits on
     the host or a person, approved on what the diagnosis said): then the
     update is a comment, and its labels are left as they are.
  4. The text renders as a fenced block longer than any run of backticks in
     it, so nothing in it renders (markdown, HTML, a mention, an unclosed
     <details>); the body or comment ends with `<!-- crew-diagnosis <id> -->`
     — never the mechanic's `crew-remedy` marker, so remedy_pass never reads
     an action out of a diagnosis.
  5. EXACTLY ONCE: the marker names the message. A retry (GitHub did not
     answer, the post may have landed) finds its own marker and only
     finishes the labels; it never opens or comments twice. GitHub not
     answering (no status, 5xx, a rate limit) is retried with backoff, up to
     MAX_ATTEMPTS; every other outcome is recorded once
     (`diagnosis-outcome`) with its reply.

A floor restart drops nothing: accepted messages with no outcome are queued
again at start (`recover`); one older than RECOVER_S is answered `error`.
"""

import json
import os
import re
import time

from floor import bus
from floor import engine
from floor import maintain
from floor import remedy
from floor import rerun
from floor import services

TYPE = "diagnosis"
ROLES = ("sentinel",)
REQUIRED = ("repo", "finding", "verdict", "summary", "body", "wake")
OUTCOME = "diagnosis-outcome"
VERDICTS = ("no-action", "needs-action", "needs-human")
REMEDIES = ("hold", "restart", "restage", "drain")
BOX_RE = re.compile(r"\A[a-z0-9][a-z0-9-]{0,62}\Z")
WAKE_RE = re.compile(r"\A[0-9]{8}T[0-9]{6}Z-[0-9]{1,12}\Z")
# The server's message id: its time to the microsecond first, so ids order as
# the diagnoses were written (crew-mcp-sentinel.py _post).
ORDER_RE = re.compile(r"\A([0-9]{8}T[0-9]{6}\.[0-9]{6})\.")
MARKER_TAIL_RE = re.compile(r"<!-- crew-diagnosis (\S+) -->\Z")
FUTURE_S = 600
LABEL_DONE = "done"
FINDING_RE = re.compile(r"\A[a-z][a-z-]{0,31}:[A-Za-z0-9][A-Za-z0-9._@/+:-]{0,159}\Z")
ACTION_LINE_RE = re.compile(r"^\s*crew-action\s*:", re.I | re.M)
MARKER_RE = re.compile(r"<!--\s*crew-", re.I)
SUMMARY_MAX = 300
ANALYSIS_MAX = 6000
RECOVER_S = 86400
LABEL = "diagnosis"
LABEL_REMEDIED = "remedied"
MARKER = "<!-- crew-diagnosis %s -->"
MAX_PAGES = 10
MAX_ATTEMPTS = remedy.MAX_ATTEMPTS
RETRY_S = remedy.RETRY_S

Refused = rerun.Refused
Retry = remedy.Retry
_res = remedy._res
_check = remedy._check


def register():
    """The type in the bus's registry: the sentinel's service stream only."""
    bus.register_type(TYPE, ROLES, REQUIRED, via="service")


# --------------------------------------------------------------------------
# the host's own facts
# --------------------------------------------------------------------------

def home_repo():
    """The sentinel's home: the first entry of this chair fleet's repos.txt."""
    repos = maintain.fleet_repos()
    return repos[0] if repos else None


def staged(wake=None, path=None):
    """The host's copy of what it staged for the wake WAKE (the message
    names it; the host keeps the last SVC_HISTORY wakes' copies in
    service/staged.d/, so a retry or a floor restart after the next wake
    still checks against what THIS wake was handed): {"home", "findings":
    {id: since}, "boxes": set}, or Refused."""
    if path is None:
        if not isinstance(wake, str) or not WAKE_RE.match(wake):
            raise Refused("the diagnosis names no wake the host staged", "invalid")
        path = os.path.join(os.path.dirname(services.staged_path("sentinel")), "staged.d", wake + ".json")
    try:
        with open(path, encoding="utf-8") as f:
            js = json.load(f)
    except (OSError, ValueError):
        raise Refused("the host has no record of what it staged for that wake (%s): never staged, or past the "
                      "wakes it keeps" % path, "invalid")
    if not isinstance(js, dict):
        raise Refused("the host's record of the staging is not an object")
    findings = {}
    for d in js.get("findings") or []:
        fid = d.get("id") if isinstance(d, dict) else None
        if isinstance(fid, str) and FINDING_RE.match(fid):
            findings[fid] = d.get("since") if isinstance(d.get("since"), str) else ""
    boxes = js.get("boxes")
    boxes = set(b for b in boxes if isinstance(b, str) and BOX_RE.match(b)) if isinstance(boxes, list) else set()
    return {"home": js.get("home") if isinstance(js.get("home"), str) else None, "findings": findings,
            "boxes": boxes}


def text_problem(s, what, limit, one_line=False):
    """crew-mcp-sentinel.py's own rule (a test holds them in agreement)."""
    if not isinstance(s, str) or not s.strip():
        return "%s must say it, in plain text" % what
    if len(s) > limit:
        return "%s is %d characters; at most %d" % (what, len(s), limit)
    if one_line and "\n" in s.strip():
        return "%s is one line" % what
    if ACTION_LINE_RE.search(s):
        return "%s may not carry a `crew-action:` line: the sentinel never names an action line" % what
    if MARKER_RE.search(s):
        return "%s may not carry a `<!-- crew-` marker: those are the engine's" % what
    if any(ord(c) < 32 and c not in "\n\t" for c in s) or "\x7f" in s:
        return "%s may not carry control characters" % what
    return None


# --------------------------------------------------------------------------
# reading the message again
# --------------------------------------------------------------------------

def parse(msg, home, stage, members):
    """The ask: {repo, finding, verdict, summary, analysis[, remedy[,
    target]]}, or Refused(kind=invalid). Every check the MCP server made is
    made again here, against the host's own facts."""
    if not home:
        raise Refused("the sentinel has no home repository (its repos.txt is empty)", "invalid")
    repo = msg.get("repo")
    if not isinstance(repo, str) or repo.lower() != home.lower():
        raise Refused("repo must be the sentinel's home, %s" % home, "invalid")
    if stage["home"] is None or stage["home"].lower() != home.lower():
        raise Refused("the host's staging names another home (%s)" % stage["home"], "invalid")
    fid = msg.get("finding")
    if not isinstance(fid, str) or not FINDING_RE.match(fid):
        raise Refused("finding must be a finding id (kind:subject)", "invalid")
    if fid not in stage["findings"]:
        raise Refused("%s is not a finding the host staged" % fid, "invalid")
    verdict = msg.get("verdict")
    if verdict not in VERDICTS:
        raise Refused("the verdict is one of %s" % ", ".join(VERDICTS), "invalid")
    ask = {"repo": home, "finding": fid, "verdict": verdict}
    if "remedy" in msg:
        if verdict != "needs-action":
            raise Refused("only a needs-action verdict names a remedy", "invalid")
        if msg["remedy"] not in REMEDIES:
            raise Refused("the remedy is one of %s" % ", ".join(REMEDIES), "invalid")
        ask["remedy"] = msg["remedy"]
    elif verdict == "needs-action":
        raise Refused("a needs-action verdict names its remedy", "invalid")
    if "target" in msg:
        target = msg["target"]
        if "remedy" not in ask:
            raise Refused("only a remedy takes a target", "invalid")
        if not isinstance(target, str) or not BOX_RE.match(target):
            raise Refused("target must be a box name", "invalid")
        if target not in stage["boxes"]:
            raise Refused("'%s' is not a box the host staged" % target, "invalid")
        if target not in members:
            raise Refused("'%s' is no project fleet's member" % target, "invalid")
        ask["target"] = target
    why = text_problem(msg.get("summary"), "the summary", SUMMARY_MAX, one_line=True) \
        or text_problem(msg.get("body"), "the analysis", ANALYSIS_MAX)
    if why:
        raise Refused(why, "invalid")
    ask["summary"] = msg["summary"].strip()
    ask["analysis"] = msg["body"].strip()
    return ask


# --------------------------------------------------------------------------
# the post, as the App
# --------------------------------------------------------------------------

def title_of(fid):
    return "diagnosis: %s" % fid


def render(ask, msg_id):
    """The diagnosis: the host's facts first, in a fixed visible form; the
    sentinel's words as a fenced code block longer than any run of backticks
    in them, so nothing in them renders or can swallow what follows; then
    the marker, last."""
    text = "%s\n\n%s" % (ask["summary"], ask["analysis"])
    run = max([len(m) for m in re.findall(r"`+", text)] or [0])
    fence = "`" * max(3, run + 1)
    head = "**Finding:** `%s` · **Verdict:** `%s`" % (ask["finding"], ask["verdict"])
    if ask.get("remedy"):
        head += " · **Recommended remedy:** `%s`" % " ".join(x for x in (ask["remedy"], ask.get("target")) if x)
    return ("%s\n\n**Diagnosis**, in the sentinel's words (shown as written, never rendered):\n\n"
            "%stext\n%s\n%s\n\n%s" % (head, fence, text, fence, MARKER % msg_id))


def is_app(item, app_login):
    """Written by the App itself: its exact `<slug>[bot]` login, and a Bot
    (an account named after the slug is neither)."""
    user = (item or {}).get("user") or {}
    return bool(app_login) and (user.get("login") or "").lower() == app_login.lower() and user.get("type") == "Bot"


def box_logins():
    """The sentinel boxes' own logins, as the store holds them (each box's
    .identity, as remedy_authors reads the mechanic's): the box sentinel
    opened its diagnoses as these. Switching the service on must not leave
    the box's issue beside a second, the App's: the App takes it over."""
    try:
        from floor import store
        from floor.fleets import roster_names
        from floor.roster import CONFIG_DIR
        conn = store.connect(readonly=True)
        try:
            out = set()
            for b in roster_names(CONFIG_DIR):
                row = conn.execute("SELECT content FROM state_files WHERE box=? AND name=?",
                                   (b, ".identity")).fetchone()
                v = ((row[0] if row else "") or "").strip().splitlines()
                if v and re.match(r"\A[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})\Z", v[0].strip()):
                    out.add(v[0].strip().lower())
            return out
        finally:
            conn.close()
    except (Exception, SystemExit):                         # noqa: BLE001 — no store yet exits
        return set()


def is_ours(item, app_login, boxes):
    """The App's own (is_app), or the sentinel box's own login's, a User."""
    if is_app(item, app_login):
        return True
    user = (item or {}).get("user") or {}
    return user.get("type") == "User" and (user.get("login") or "").lower() in boxes


def carries(item, msg_id):
    """ITEM's body ends with this message's marker."""
    body = ((item or {}).get("body") or "").replace("\r\n", "\n").rstrip("\n")
    return body.endswith(MARKER % msg_id)


def app_diagnoses(gh, repo, fid, token, app, boxes=frozenset()):
    """The open issues the App, or a sentinel box (BOXES, its logins), opened
    as `diagnosis: <fid>`, labelled `diagnosis`, oldest first — never one
    that is finished: `remedied` and `done` (the host ran, or refused, its
    remedy; a later diagnosis is a new issue the mechanic sees). Not read
    whole is a Retry."""
    out = []
    for page in range(1, MAX_PAGES + 1):
        st, js = gh("GET", "/repos/%s/issues?labels=%s&state=open&sort=created&direction=asc&per_page=100&page=%d"
                    % (repo, LABEL, page), token)
        _check(st, "%s's diagnoses could not be read" % repo, (200,), js)
        if not isinstance(js, list):
            raise Retry("%s's diagnoses did not read as a list" % repo)
        for i in js:
            if isinstance(i, dict) and not i.get("pull_request") and i.get("title") == title_of(fid) \
                    and is_ours(i, app, boxes) and not {LABEL_REMEDIED, LABEL_DONE} <= set(_labels(i)):
                out.append(i)
        if len(js) < 100:
            return out
    raise Refused("%s has more than %d open diagnoses" % (repo, MAX_PAGES * 100))


def _labels(issue):
    return [(lb or {}).get("name") for lb in (issue or {}).get("labels") or [] if isinstance(lb, dict)]


def _set_verdict(gh, repo, n, token, verdict, have):
    st, js = gh("POST", "/repos/%s/issues/%d/labels" % (repo, n), token, {"labels": [LABEL, verdict]})
    _check(st, "#%d could not be labelled %s" % (n, verdict), (200,), js)
    for other in VERDICTS:
        if other != verdict and other in have:
            st, js = gh("DELETE", "/repos/%s/issues/%d/labels/%s" % (repo, n, other), token)
            _check(st, "#%d's %s label could not be taken off" % (n, other), (200, 404), js)


def order_of(msg_id):
    """The time a message id was written, comparable; None when it is not one
    of the server's ids."""
    m = ORDER_RE.match(msg_id or "")
    return m.group(1) if m else None


def post(ask, msg_id, gh=None, token_of=None, boxes=None):
    """Open or update the diagnosis as the App. Returns the outcome dict.
    Raises Retry when GitHub did not answer: asked again, it finds its own
    marker and only finishes what it started."""
    gh = gh or remedy._gh
    repo, fid, verdict = ask["repo"], ask["finding"], ask["verdict"]
    try:
        tok = (token_of or engine.repo_token)(repo)
    except engine.EngineError as e:
        raise Refused(str(e), "error")
    if not tok:
        raise Refused("the engine has no GitHub App, so it cannot post the diagnosis", "error")
    token, app = tok["token"], tok.get("actor") or ""
    found = app_diagnoses(gh, repo, fid, token, app, box_logins() if boxes is None else boxes)
    if not found:
        st, js = gh("POST", "/repos/%s/issues" % repo, token,
                    {"title": title_of(fid), "body": render(ask, msg_id), "labels": [LABEL, verdict]})
        _check(st, "the diagnosis of %s could not be opened" % fid, (201,), js)
        n = (js or {}).get("number") if isinstance(js, dict) else None
        return _res("posted", "opened #%s `%s`, labelled %s, %s" % (n, title_of(fid), LABEL, verdict),
                    issue=n, how="opened")
    issue = found[0]
    n = issue.get("number")
    have = _labels(issue)
    if LABEL_REMEDIED in have:
        # A remedy waits, approved (or to be) on what the diagnosis said:
        # its body and labels stay; the new diagnosis is a comment.
        for page in range(1, MAX_PAGES + 1):
            st, js = gh("GET", "/repos/%s/issues/%d/comments?per_page=100&page=%d" % (repo, n, page), token)
            _check(st, "#%d's comments could not be read" % n, (200,), js)
            if not isinstance(js, list):
                raise Retry("#%d's comments did not read as a list" % n)
            if any(is_app(c, app) and carries(c, msg_id) for c in js if isinstance(c, dict)):
                return _res("posted", "already commented on #%d" % n, issue=n, how="commented")
            if len(js) < 100:
                break
        st, js = gh("POST", "/repos/%s/issues/%d/comments" % (repo, n), token, {"body": render(ask, msg_id)})
        _check(st, "the diagnosis could not be commented on #%d" % n, (201,), js)
        return _res("posted", "#%d carries a remedy: the new diagnosis is a comment, its labels left as they are" % n,
                    issue=n, how="commented")
    # An older message (a retry that waited) never overwrites a newer one.
    tail = MARKER_TAIL_RE.search(((issue.get("body") or "").replace("\r\n", "\n")).rstrip("\n"))
    have_order = order_of(tail.group(1)) if tail else None
    if have_order and order_of(msg_id) and have_order > order_of(msg_id):
        return _res("posted", "#%d already carries a newer diagnosis (%s); this older one is not written over it"
                    % (n, tail.group(1)), issue=n, how="superseded")
    if not carries(issue, msg_id):
        st, js = gh("PATCH", "/repos/%s/issues/%d" % (repo, n), token, {"body": render(ask, msg_id)})
        _check(st, "#%d could not be updated" % n, (200,), js)
    _set_verdict(gh, repo, n, token, verdict, have)
    return _res("posted", "updated #%d `%s`, labelled %s, %s" % (n, title_of(fid), LABEL, verdict),
                issue=n, how="updated")


# --------------------------------------------------------------------------
# the service
# --------------------------------------------------------------------------

def handle(box, msg_id, msg, path=None, home=None, stage=None, members=None, gh=None, token_of=None,
           attempt=0, retry=None, boxes=None, mark=None):
    """One diagnosis, end to end. Returns the outcome dict (recorded and
    replied), or None when it was already answered. Never raises for what
    the message or GitHub did."""
    if rerun.answered(box, msg_id, path, kind=OUTCOME):
        return None
    ask = {}
    try:
        m = msg if isinstance(msg, dict) else {}
        o = order_of(msg_id)
        if o is None:
            raise Refused("the message id is not one the sentinel's server writes", "invalid")
        if time.strftime("%Y%m%dT%H%M%S", time.gmtime(time.time() + FUTURE_S)) < o[:15]:
            raise Refused("the message says it was written in the future (%s)" % msg_id, "invalid")
        stage = staged(m.get("wake")) if stage is None else stage
        ask = parse(m, home_repo() if home is None else home, stage,
                    remedy.project_members() if members is None else members)
        # Accepted: the host stages this finding's opening no more (the
        # ledger, rolesvc.sh). Before the post: an answer GitHub keeps
        # refusing is the engine's to retry, not the sentinel's to repeat.
        (mark or services.mark_handed)("sentinel", "%s %s" % (ask["finding"], stage["findings"][ask["finding"]]))
        res = post(ask, msg_id, gh=gh, token_of=token_of, boxes=boxes)
    except Retry as e:
        if retry is not None and attempt + 1 < MAX_ATTEMPTS:
            retry(attempt + 1)
            return _res("retrying", "%s; asked again (attempt %d of %d)" % (e, attempt + 2, MAX_ATTEMPTS))
        res = _res("error", "%s, after %d attempts" % (e, attempt + 1))
    except Refused as e:
        res = _res("refused" if e.kind == "invalid" else e.kind, str(e))
    except Exception as e:                                  # noqa: BLE001
        res = _res("error", "%s: %s" % (type(e).__name__, e))
    rec = {k: v for k, v in ask.items() if k in ("repo", "finding", "verdict", "remedy", "target")}
    rerun.record(box, msg_id, res, rec, path=path, kind=OUTCOME, mtype=TYPE, fields=(), keep=())
    return res


def _job(box, msg_id, msg, handler, asks, attempt=0, later=None):
    def retry(next_attempt):
        def again():
            asks.submit((TYPE, box, msg_id, next_attempt),
                        _job(box, msg_id, msg, handler, asks, next_attempt, later),
                        "%s's diagnosis %s (attempt %d)" % (box, msg_id, next_attempt + 1))
        (later or remedy._later)(RETRY_S * (2 ** (next_attempt - 1)), again)

    def job():
        res = handler(box, msg_id, msg, attempt=attempt, retry=retry)
        if res is None:
            return "%s's diagnosis %s was already answered" % (box, msg_id)
        return "diagnosis %s from %s: %s — %s" % (msg_id, box, res["outcome"], res.get("reason") or "")
    return job


def on_message(box, mtype, msg, msg_id=None, asks=None, handler=None, later=None):
    """The bus's accept hook: a `diagnosis` is queued on the engine's one
    worker (maintain.Asks), answered there. Anything else is not ours."""
    if mtype != TYPE or not isinstance(msg, dict) or not msg_id:
        return False
    asks = asks or maintain.asks()
    return asks.submit((TYPE, box, msg_id, 0), _job(box, msg_id, msg, handler or handle, asks, 0, later),
                       "%s's diagnosis %s" % (box, msg_id))


def recover(asks=None, handler=None, path=None, now=None):
    """At the floor's start: every accepted diagnosis with no outcome yet is
    queued again; one older than RECOVER_S is answered `error`. Returns the
    number queued."""
    from floor import store as fleet_store
    now = time.time() if now is None else now
    conn = fleet_store.connect(path)
    try:
        rows = conn.execute(
            "SELECT e.at, e.box, e.msg_id, e.payload FROM events e WHERE e.kind='bus-message' AND e.type=?"
            " AND e.verdict='accepted' AND NOT EXISTS (SELECT 1 FROM events o WHERE o.kind=?"
            " AND o.box=e.box AND o.msg_id=e.msg_id) ORDER BY e.seq", (TYPE, OUTCOME)).fetchall()
    finally:
        conn.close()
    oldest = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now - RECOVER_S))
    asks = asks or maintain.asks()
    handler = handler or handle
    queued = 0
    for r in rows:
        try:
            msg = json.loads(r["payload"] or "{}")
        except ValueError:
            msg = None
        if r["at"] < oldest or not isinstance(msg, dict):
            rerun.record(r["box"], r["msg_id"], _res("error", "not answered before the floor restarted, and "
                                                              "older than a day: the wake's staging is gone"),
                         {}, path=path, kind=OUTCOME, mtype=TYPE, fields=(), keep=())
            continue
        asks.submit((TYPE, r["box"], r["msg_id"], 0), _job(r["box"], r["msg_id"], msg, handler, asks),
                    "%s's diagnosis %s" % (r["box"], r["msg_id"]))
        queued += 1
    return queued
