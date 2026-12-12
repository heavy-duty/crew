"""The bus type `remedy` (#994 part 2): the mechanic service's answer to a
diagnosis, posted on the issue by the engine as its App.

THE ASK. The mechanic runs as a service (shared/docs/role-services.md): its
MCP server (shared/bin/crew-mcp-mechanic.py) writes one message per answered
diagnosis to the mechanic user's own outbox:

    {"type": "remedy", "repo": "<home>", "ref": "issue/<n>",
     "action": "hold|restart|restage|drain|none", "target": "<box>",
     "lane": "<hold only>", "until": "<YYYY-MM-DDTHH:MMZ, hold only>",
     "line": "crew-action: ...", "body": "<the reason>", ...}

The bus accepts it only from the mechanic's SERVICE stream (bus.py `via`,
floor/services.py): the sender is the unix user whose own outbox it was read
from, never a box, so no box's agent and no other role sharing the host box
can post one.

WHAT THE ENGINE DOES, on the floor's one worker (maintain.Asks):

  1. Reads the message again, trusting none of the server's checks: the repo
     is the mechanic's home (this chair fleet's
     FLEET_REPO); the issue is one the host staged for the wake (its own copy,
     services.staged_path, never the box's); the action is in the
     vocabulary; the target is a box the host staged AND, read now, a member
     of a project fleet's roster (never a chair); a hold's lane and time
     (within the next 8 days) are well formed; the reason has no control
     character and no `crew-action:` line (the MCP server's own rule, so the
     two never disagree). The `crew-action:` line is rebuilt from those
     fields; the message's own `line` is never posted.
  2. Reads the issue and every page of its comments with the App's token:
     open, labelled `needs-action`, not yet `remedied`.
  3. Comments (render): the rebuilt action first, `**Action:** `drain b1``;
     the reason as a fenced code block longer than any run of backticks in
     it, so nothing in it renders or can swallow what follows (markdown,
     HTML, a mention, an image, an unclosed <details>, a lookalike line);
     then a marker with the message id and the machine line, last. Then
     labels the issue `remedied`, and `proposal` unless the host's
     MECHANIC_AUTONOMY is ring1: what the mechanic box does today, so
     remedy_pass (shared/lib/host/sched.sh) runs it unchanged. It runs only
     the last line by the App or the mechanic box's own login, read from
     every page. An unreadable policy is read as propose.
  4. EXACTLY ONE ACTION. The engine's comments are told by their author (the
     App: its exact `<slug>[bot]` login, and a Bot) and their tail (marker,
     then line). Its own comment there is a post half done: it is labelled,
     never posted twice. Another message's comment there, never labelled, is
     labelled instead of posting a second action, but only while that
     message is itself unanswered (in flight, a retry owed). One already
     answered was rejected by a person (who took its labels off) or failed
     for good: it is never re-armed, and the new message is refused with
     the thread left for a person. Nor is a comment of the engine's own
     labelled again once a person has had a hand in it: needs-action gone,
     or `remedied` put on or taken off after the comment (its label events,
     every page; not read whole is a Retry). A lost answer or a crash
     before the outcome was recorded can leave a label that landed and was
     then taken off to stop the action.
  5. GitHub not answering (no status, 5xx, a rate limit) is a Retry: asked again on the
     worker after RETRY_S, doubling, up to MAX_ATTEMPTS, with nothing
     recorded meanwhile. Every other outcome is recorded once
     (`remedy-outcome`) with the reply it owes: `posted`, `refused` or
     `error`.

A floor restart drops nothing: accepted messages with no outcome are queued
again at start (`recover`); one older than RECOVER_S is answered `error`.
"""

import datetime
import json
import re
import threading
import time

from floor import bus
from floor import engine
from floor import maintain
from floor import rerun
from floor import services

TYPE = "remedy"
ROLES = ("mechanic",)
REQUIRED = ("repo", "ref", "action", "body")
OUTCOME = "remedy-outcome"
ACTIONS = ("hold", "restart", "restage", "drain", "none")
LANE_RE = re.compile(r"\A[a-z][a-z-]{0,19}\Z")
WHEN_RE = re.compile(r"\A[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}Z\Z")
BOX_RE = re.compile(r"\A[a-z0-9][a-z0-9-]{0,62}\Z")
ACTION_LINE_RE = re.compile(r"^\s*crew-action\s*:", re.I | re.M)
REASON_MAX = 4000
HOLD_MAX_S = 8 * 86400
RECOVER_S = 86400
CHAIRS = ("planner", "sentinel", "mechanic")
LABEL_NEEDS = "needs-action"
LABEL_DONE = "remedied"
LABEL_PROPOSAL = "proposal"
MARKER = "<!-- crew-remedy %s -->"
TAIL_RE = re.compile(r"\n<!-- crew-remedy ([A-Za-z0-9][A-Za-z0-9._-]{0,120}) -->\ncrew-action: [^\n]*\Z")
MAX_PAGES = 30
MAX_ATTEMPTS = 5
RETRY_S = 30


def register():
    """The type in the bus's registry: the mechanic's service stream only."""
    bus.register_type(TYPE, ROLES, REQUIRED, via="service")


Refused = rerun.Refused


class Retry(Refused):
    """GitHub did not answer (no status, 5xx): asked again later."""

    def __init__(self, reason):
        Refused.__init__(self, reason, "retry")


def _res(outcome, reason, **kw):
    out = {"outcome": outcome, "reason": reason, "spends": "none"}
    out.update(kw)
    return out


# --------------------------------------------------------------------------
# the host's own facts
# --------------------------------------------------------------------------

def home_repo():
    """The mechanic's home: this chair fleet's FLEET_REPO (#1014)."""
    repos = maintain.fleet_repos()
    return repos[0] if repos else None


def staged(path=None):
    """The host's copy of the last staging: {"home", "issues": set, "boxes":
    set}, or Refused."""
    path = path or services.staged_path("mechanic")
    try:
        with open(path, encoding="utf-8") as f:
            js = json.load(f)
    except (OSError, ValueError):
        raise Refused("the host has no record of what it staged for the mechanic (%s)" % path)
    if not isinstance(js, dict):
        raise Refused("the host's record of the staging is not an object")
    issues = set()
    for d in js.get("diagnoses") or []:
        n = d.get("number") if isinstance(d, dict) else None
        if isinstance(n, int) and not isinstance(n, bool) and n > 0:
            issues.add(n)
    boxes = js.get("boxes")
    boxes = set(b for b in boxes if isinstance(b, str) and BOX_RE.match(b)) if isinstance(boxes, list) else set()
    return {"home": js.get("home") if isinstance(js.get("home"), str) else None, "issues": issues, "boxes": boxes}


def project_members():
    """{box: fleet id} for every project fleet's roster on this host (chairs
    excluded), read now."""
    from floor.fleets import list_fleets, roster_names
    out = {}
    for fid, d in list_fleets():
        if fid in CHAIRS:
            continue
        for b in roster_names(d):
            out.setdefault(b, fid)
    return out


def autonomy():
    """The host's MECHANIC_AUTONOMY: "ring1" or "propose" (also whenever the
    policy cannot be read: the remedy then waits for a person)."""
    try:
        from floor import policy
        snap = policy.snapshot()
        for k in snap.get("keys") or []:
            if isinstance(k, dict) and k.get("key") == "MECHANIC_AUTONOMY":
                return "ring1" if k.get("value") == "ring1" else "propose"
    except Exception:                                       # noqa: BLE001
        pass
    return "propose"


# --------------------------------------------------------------------------
# reading the message again
# --------------------------------------------------------------------------

def parse(msg, home, stage, members, now):
    """(issue, action line, reason, ask) from an accepted message, or
    Refused(kind=invalid). Every check the MCP server made is made again
    here, against the host's own facts."""
    if not home:
        raise Refused("the mechanic has no home repository (its FLEET_REPO is empty)", "invalid")
    repo = msg.get("repo")
    if not isinstance(repo, str) or repo.lower() != home.lower():
        raise Refused("repo must be the mechanic's home, %s" % home, "invalid")
    if stage["home"] is None or stage["home"].lower() != home.lower():
        raise Refused("the host's staging names another home (%s)" % stage["home"], "invalid")
    item = maintain.parse_ref(msg.get("ref") if isinstance(msg.get("ref"), str) else "")
    if item is None or item[0] != "issue":
        raise Refused("ref must name an issue (issue/N)", "invalid")
    n = item[1]
    if n not in stage["issues"]:
        raise Refused("#%d is not a diagnosis the host staged" % n, "invalid")
    act = msg.get("action")
    if act not in ACTIONS:
        raise Refused("'%s' is not an action the host runs (%s)" % (act, ", ".join(ACTIONS)), "invalid")
    ask = {"repo": home, "issue": n, "action": act}
    if act == "none":
        for f in ("target", "lane", "until"):
            if f in msg:
                raise Refused("`none` takes no %s" % f, "invalid")
        line = "crew-action: none"
    else:
        target = msg.get("target")
        if not isinstance(target, str) or not BOX_RE.match(target):
            raise Refused("target must be a box name", "invalid")
        if target not in stage["boxes"]:
            raise Refused("'%s' is not a box the host staged" % target, "invalid")
        if target not in members:
            raise Refused("'%s' is no project fleet's member" % target, "invalid")
        ask["target"] = target
        if act == "hold":
            lane, when = msg.get("lane"), msg.get("until")
            if not isinstance(lane, str) or not LANE_RE.match(lane) or not isinstance(when, str) \
                    or not WHEN_RE.match(when):
                raise Refused("a hold reads: hold <target> <lane> until <YYYY-MM-DDTHH:MMZ>", "invalid")
            try:
                t = datetime.datetime.strptime(when, "%Y-%m-%dT%H:%MZ").replace(tzinfo=datetime.timezone.utc)
            except ValueError:
                raise Refused("'%s' is not a time" % when, "invalid")
            if not now < t.timestamp() < now + HOLD_MAX_S:
                raise Refused("the hold's time must be within the next 8 days", "invalid")
            line = "crew-action: hold %s %s until %s" % (target, lane, when)
            ask.update({"lane": lane, "until": when})
        else:
            if "lane" in msg or "until" in msg:
                raise Refused("only a hold takes a lane and a time", "invalid")
            line = "crew-action: %s %s" % (act, target)
    reason = msg.get("body")
    if not isinstance(reason, str) or not reason.strip():
        raise Refused("the reason (body) must say why, in plain text", "invalid")
    if len(reason) > REASON_MAX:
        raise Refused("the reason is %d characters; at most %d" % (len(reason), REASON_MAX), "invalid")
    if ACTION_LINE_RE.search(reason):
        raise Refused("the reason may not carry a `crew-action:` line", "invalid")
    if any(ord(c) < 32 and c not in "\n\t" for c in reason):
        raise Refused("the reason may not carry control characters", "invalid")
    ask["line"] = line
    return n, line, reason.strip(), ask


# --------------------------------------------------------------------------
# the post, as the App
# --------------------------------------------------------------------------

def _gh(method, path, token, body=None):
    try:
        return engine._request(method, path, bearer=token, body=body)
    except engine.EngineError:
        return 0, None


def _transient(st, js=None):
    """GitHub did not answer, answered 5xx, or said a rate limit (a 403 or
    429 whose message names one: the secondary limit): worth asking again."""
    if st == 0 or st >= 500:
        return True
    msg = (js or {}).get("message") if isinstance(js, dict) else ""
    return st in (403, 429) and "rate limit" in (msg or "").lower()


def _check(st, what, ok, js=None):
    """Retry on a transient status, Refused on any other that is not OK."""
    if st in ok:
        return
    if _transient(st, js):
        raise Retry("%s (%s): GitHub did not answer" % (what, st))
    raise Refused("%s (%s)" % (what, st))


def render(line, reason, msg_id):
    """The comment: the action first, in a fixed visible form; the reason as
    a fenced code block longer than any run of backticks in it, so nothing
    in it (markdown, HTML, a mention, an image, an unclosed <details>, a
    lookalike `crew‐action:`) renders or can swallow what follows; then the
    marker and the machine line, last and outside anything the reason could
    open. remedy_pass reads that last line."""
    run = max([len(m) for m in re.findall(r"`+", reason)] or [0])
    fence = "`" * max(3, run + 1)
    action = line[len("crew-action: "):]
    return ("**Action:** `%s`\n\n**Why**, in the mechanic's words (shown as written, never rendered):\n\n"
            "%stext\n%s\n%s\n\n%s\n%s" % (action, fence, reason, fence, MARKER % msg_id, line))


def engine_remedy(comment, app_login):
    """The message id of an engine remedy comment, or None: written by the
    App itself (its exact `<slug>[bot]` login, and a Bot: an account named
    after the slug is neither) and ending in the marker and the machine
    line. A marker inside a reason is not at the end: the reason is fenced
    above it."""
    user = (comment or {}).get("user") or {}
    login = (user.get("login") or "").lower()
    if not app_login or login != app_login.lower() or user.get("type") != "Bot":
        return None
    body = ((comment or {}).get("body") or "").replace("\r\n", "\n").rstrip("\n")
    m = TAIL_RE.search(body)
    return m.group(1) if m else None


def comments(gh, repo, n, token):
    """Every comment of REPO#N, 100 a page (remedy_pass reads them all too)."""
    out = []
    for page in range(1, MAX_PAGES + 1):
        st, js = gh("GET", "/repos/%s/issues/%d/comments?per_page=100&page=%d" % (repo, n, page), token)
        _check(st, "#%d's comments could not be read" % n, (200,), js)
        if not isinstance(js, list):
            raise Retry("#%d's comments did not read as a list" % n)
        out.extend(js)
        if len(js) < 100:
            return out
    raise Refused("#%d has more than %d comments" % (n, MAX_PAGES * 100))


def label_events(gh, repo, n, token):
    """Every label event of REPO#N, oldest first, 100 a page. Not read whole
    is a Retry, never "nothing happened": it is what keeps a label a person
    took off from being put back."""
    out = []
    for page in range(1, MAX_PAGES + 1):
        st, js = gh("GET", "/repos/%s/issues/%d/events?per_page=100&page=%d" % (repo, n, page), token)
        if st != 200 or not isinstance(js, list):
            raise Retry("#%d's label events could not be read (%s)" % (n, st))
        out.extend(e for e in js if isinstance(e, dict) and e.get("event") in ("labeled", "unlabeled"))
        if len(js) < 100:
            return out
    raise Retry("#%d has more than %d events" % (n, MAX_PAGES * 100))


def _may_relabel(gh, repo, n, token, mid, since, labels):
    """Refused unless the engine's own comment MID (written at SINCE) may
    still be labelled: its diagnosis still asks for an action, and
    `remedied` was never put on or taken off the issue after it. Either
    means the label
    landed once (a lost answer, a crash before the outcome was recorded)
    and a person took it off, with needs-action, to stop it: putting it back
    would re-arm what they stopped."""
    if LABEL_NEEDS not in labels:
        raise Refused("#%d carries the engine's remedy %s but is no longer labelled %s: a person took it off, so it "
                      "is not labelled again; left for a person" % (n, mid, LABEL_NEEDS))
    for e in label_events(gh, repo, n, token):
        if (e.get("label") or {}).get("name") == LABEL_DONE and (not since or (e.get("created_at") or "") >= since):
            raise Refused("#%d was labelled %s after the engine's remedy %s and the label is gone: a person took it "
                          "off, so it is not labelled again; left for a person" % (n, LABEL_DONE, mid))


def post(repo, n, line, reason, msg_id, mode, gh=None, token_of=None, pending=None):
    """Comment and label REPO#N as the App. Returns the outcome dict. Raises
    Retry when GitHub did not answer: asked again, it finishes what it
    started (the marker says its comment is there) and never posts twice.
    An engine comment already there for another message id, never labelled,
    is finished instead of posting a second action, but only while that
    message is itself still unanswered (PENDING(id)): one answered already
    (posted, refused, or an error at its last attempt) whose labels are not
    there was rejected by a person or failed for good, and is never
    re-armed. The thread is then left for a person."""
    gh = gh or _gh
    try:
        tok = (token_of or engine.repo_token)(repo)
    except engine.EngineError as e:
        raise Refused(str(e), "error")
    if not tok:
        raise Refused("the engine has no GitHub App, so it cannot post the remedy", "error")
    token, app = tok["token"], tok.get("actor") or ""
    st, issue = gh("GET", "/repos/%s/issues/%d" % (repo, n), token)
    _check(st, "#%d could not be read" % n, (200,), issue)
    if not isinstance(issue, dict):
        raise Retry("#%d did not read as an issue" % n)
    if issue.get("pull_request"):
        raise Refused("#%d is a pull request, not a diagnosis" % n)
    if issue.get("state") != "open":
        raise Refused("#%d is closed" % n)
    labels = [(lb or {}).get("name") for lb in issue.get("labels") or [] if isinstance(lb, dict)]
    written = {}
    for c in comments(gh, repo, n, token):
        m = engine_remedy(c, app)
        if m:
            written.setdefault(m, c.get("created_at") or "")
    posted = list(written)
    want = [LABEL_DONE] + ([] if mode == "ring1" else [LABEL_PROPOSAL])
    if LABEL_DONE in labels:
        if msg_id in posted:
            return _res("posted", "already commented and labelled on #%d" % n, labels=want)
        raise Refused("#%d is already remedied" % n)
    if LABEL_NEEDS not in labels and not posted:
        raise Refused("#%d is not labelled %s" % (n, LABEL_NEEDS))
    earlier = [m for m in posted if m != msg_id]
    if earlier and msg_id not in posted:
        last = earlier[-1]
        if pending is not None and pending(last):
            _may_relabel(gh, repo, n, token, last, written[last], labels)
            _label(gh, repo, n, token, want)
            return _res("refused", "#%d already carries the engine's remedy %s, still unanswered and never labelled: "
                                   "labelled that one, and this one is not posted" % (n, last), labels=want)
        raise Refused("#%d already carries the engine's remedy %s without its labels: it was answered (a person "
                      "took the labels off, or it failed for good), so it is not re-armed and this one is not "
                      "posted; left for a person" % (n, last))
    if msg_id in posted:
        _may_relabel(gh, repo, n, token, msg_id, written[msg_id], labels)
    else:
        st, js = gh("POST", "/repos/%s/issues/%d/comments" % (repo, n), token, {"body": render(line, reason, msg_id)})
        _check(st, "the comment could not be posted on #%d" % n, (201,), js)
    _label(gh, repo, n, token, want)
    return _res("posted", "commented `%s` on #%d and labelled it %s" % (line, n, ", ".join(want)), labels=want)


def _label(gh, repo, n, token, want):
    st, js = gh("POST", "/repos/%s/issues/%d/labels" % (repo, n), token, {"labels": want})
    if st != 200:
        if _transient(st, js):
            raise Retry("#%d could not be labelled %s (%s): GitHub did not answer" % (n, ", ".join(want), st))
        raise Refused("the comment is on #%d, but %s could not be labelled (%s)" % (n, ", ".join(want), st), "error")


# --------------------------------------------------------------------------
# the service
# --------------------------------------------------------------------------

def handle(box, msg_id, msg, path=None, now=None, home=None, stage=None, members=None, mode=None, gh=None,
           token_of=None, attempt=0, retry=None):
    """One remedy, end to end. Returns the outcome dict (recorded and
    replied), or None when it was already answered. A GitHub that did not
    answer is asked again later (RETRY(attempt + 1)), up to MAX_ATTEMPTS,
    and nothing is recorded meanwhile: the outcome is recorded once, final.
    Never raises for what the message or GitHub did."""
    if rerun.answered(box, msg_id, path, kind=OUTCOME):
        return None
    now = time.time() if now is None else now
    ask = {}
    try:
        n, line, reason, ask = parse(msg if isinstance(msg, dict) else {},
                                     home_repo() if home is None else home,
                                     staged() if stage is None else stage,
                                     project_members() if members is None else members, now)
        res = post(ask["repo"], n, line, reason, msg_id, autonomy() if mode is None else mode, gh=gh,
                   token_of=token_of, pending=lambda mid: unanswered(mid, path))
    except Retry as e:
        if retry is not None and attempt + 1 < MAX_ATTEMPTS:
            retry(attempt + 1)
            return _res("retrying", "%s; asked again (attempt %d of %d)" % (e, attempt + 2, MAX_ATTEMPTS))
        res = _res("error", "%s, after %d attempts" % (e, attempt + 1))
    except Refused as e:
        res = _res("refused" if e.kind == "invalid" else e.kind, str(e))
    except Exception as e:                                  # noqa: BLE001
        res = _res("error", "%s: %s" % (type(e).__name__, e))
    rerun.record(box, msg_id, res, ask, path=path, kind=OUTCOME, mtype=TYPE, fields=(), keep=())
    return res


def unanswered(msg_id, path=None):
    """True while an accepted remedy with this id has no recorded outcome:
    still in flight (queued, or waiting for a retry)."""
    from floor import store as fleet_store
    conn = fleet_store.connect(path)
    try:
        return conn.execute(
            "SELECT 1 FROM events e WHERE e.kind='bus-message' AND e.type=? AND e.verdict='accepted' AND e.msg_id=?"
            " AND NOT EXISTS (SELECT 1 FROM events o WHERE o.kind=? AND o.msg_id=e.msg_id)",
            (TYPE, msg_id, OUTCOME)).fetchone() is not None
    finally:
        conn.close()


def _job(box, msg_id, msg, handler, asks, attempt=0, later=None):
    def retry(next_attempt):
        def again():
            asks.submit(("remedy", box, msg_id, next_attempt),
                        _job(box, msg_id, msg, handler, asks, next_attempt, later),
                        "%s's remedy %s (attempt %d)" % (box, msg_id, next_attempt + 1))
        (later or _later)(RETRY_S * (2 ** (next_attempt - 1)), again)

    def job():
        res = handler(box, msg_id, msg, attempt=attempt, retry=retry)
        if res is None:
            return "%s's remedy %s was already answered" % (box, msg_id)
        return "remedy %s from %s: %s — %s" % (msg_id, box, res["outcome"], res.get("reason") or "")
    return job


def _later(delay, fn):
    t = threading.Timer(delay, fn)
    t.daemon = True
    t.start()


def on_message(box, mtype, msg, msg_id=None, asks=None, handler=None, later=None):
    """The bus's accept hook: a `remedy` is queued on the engine's one worker
    (maintain.Asks), answered there. Anything else is not ours."""
    if mtype != TYPE or not isinstance(msg, dict) or not msg_id:
        return False
    asks = asks or maintain.asks()
    return asks.submit(("remedy", box, msg_id, 0), _job(box, msg_id, msg, handler or handle, asks, 0, later),
                       "%s's remedy %s" % (box, msg_id))


def recover(asks=None, handler=None, path=None, now=None):
    """At the floor's start: every accepted remedy with no outcome yet is
    queued again; one older than RECOVER_S is answered `error` (the staging
    it answered is long gone). Returns the number queued."""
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
        asks.submit(("remedy", r["box"], r["msg_id"], 0), _job(r["box"], r["msg_id"], msg, handler, asks),
                    "%s's remedy %s" % (r["box"], r["msg_id"]))
        queued += 1
    return queued


# The host's switch: whether this floor collects the mechanic service at all.
def enabled(config_dir=None):
    return bool(services.configured(config_dir))
