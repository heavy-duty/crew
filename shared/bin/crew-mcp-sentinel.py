#!/usr/bin/env python3
"""crew-mcp-sentinel — the sentinel's MCP server: its diagnoses and nothing else
(#994, ruling D1).

A stdio MCP server the sentinel's headless CLI is given as its ONLY tool
(shared/bin/crew-service-wake.sh builds the call). It offers one tool, the
sentinel's one action (shared/prompts/sentinel.txt: one diagnosis per finding),
and no other:

    diagnose   one diagnosis of one staged finding: a verdict (no-action |
               needs-action | needs-human), a one-line summary, what was
               checked and ruled out, and with needs-action the remedy it
               recommends (hold | restart | restage | drain) and, optionally,
               the box it is for

It holds no credential and opens no connection, and it has no read tool: the
evidence is in the prompt. A call that passes every check is written as ONE
bus message (the outbox maildir crew-post.sh writes, #984): the engine, which
holds the tokens, reads it, checks it again and opens or updates the
diagnosis issue as its App (fleet-floor/server/floor/diagnosis.py). The model
only ever sees what this server answers.

WHAT IT CHECKS, before anything is written (a refusal writes nothing):
  - the tool is `diagnose`; anything else is an unknown tool, and an
    argument it does not take is refused;
  - the finding is one the engine staged for this wake (<dir>/findings.json),
    diagnosed at most once per wake;
  - the verdict is in the vocabulary; a remedy only with needs-action, and in
    the mechanic's vocabulary; a target only with a remedy, and one of the
    staged `boxes` (the project fleets' members; the engine checks the
    rosters again). No list staged refuses every target: closed, not open;
  - the summary is one line, the analysis plain text, both of bounded size,
    with no control character, no line starting `crew-action:` (remedy_pass
    acts on such lines) and no `<!-- crew-` marker (the engine's own);
  - at most as many accepted calls as findings staged (and MAX_CALLS);
  - no string anywhere in a request holds a lone surrogate.

What it has answered and how many calls it took are kept in
<dir>/run/server-state.json, written before each message, so a server the
CLI restarts mid-wake still answers a finding once. The wake clears it at its
start.

It runs with an EMPTY environment: started with anything else in it, it
re-executes itself with PATH alone before reading a byte.

The message never names a sender: the engine takes it from where it read the
message (bus.py SENDER_FIELDS), which is why the remedy's box travels as
`target`, never `box`.

Usage: crew-mcp-sentinel.py --dir <state dir>. Stdlib only.
"""

import json
import os
import re
import sys
import time

PROTOCOL_DEFAULT = "2025-06-18"
SERVER_NAME = "crew-sentinel"
SERVER_VERSION = "1"
BUS_MAX_BYTES = 65536          # bus.py MAX_BYTES / crew-post.sh BUS_MAX_BYTES
SUMMARY_MAX = 300
ANALYSIS_MAX = 6000
MAX_CALLS = 20
VERDICTS = ("no-action", "needs-action", "needs-human")
REMEDIES = ("hold", "restart", "restage", "drain")
BOX_RE = re.compile(r"\A[a-z0-9][a-z0-9-]{0,62}\Z")
REPO_RE = re.compile(r"\A[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+\Z")
WAKE_RE = re.compile(r"\A[0-9]{8}T[0-9]{6}Z-[0-9]{1,12}\Z")
FINDING_RE = re.compile(r"\A[a-z][a-z-]{0,31}:[A-Za-z0-9][A-Za-z0-9._@/+:-]{0,159}\Z")
ACTION_LINE_RE = re.compile(r"^\s*crew-action\s*:", re.I | re.M)
MARKER_RE = re.compile(r"<!--\s*crew-", re.I)

TOOLS = [
    {
        "name": "diagnose",
        "description": (
            "Write one diagnosis of one staged finding. The host, not you, opens or updates the diagnosis "
            "issue `diagnosis: <finding>` from it. verdict: no-action (it resolves itself, or it is expected), "
            "needs-action (name the remedy you recommend: hold a lane until a time, restart a box, restage a "
            "box's fleet definition, drain a box to the store; the mechanic decides the exact action), or "
            "needs-human (none of those fits)."),
        "inputSchema": {
            "type": "object",
            "properties": {
                "finding": {"type": "string", "description": "the finding's id, as staged (kind:subject)"},
                "verdict": {"type": "string", "enum": list(VERDICTS)},
                "summary": {"type": "string", "description": "what is wrong, in one sentence an operator can act on"},
                "analysis": {"type": "string",
                             "description": "what you checked and what you ruled out, citing the evidence"},
                "remedy": {"type": "string", "enum": list(REMEDIES),
                           "description": "needs-action only: the remedy you recommend"},
                "target": {"type": "string", "description": "with a remedy, optionally: the box it is for"},
            },
            "required": ["finding", "verdict", "summary", "analysis"],
            "additionalProperties": False,
        },
    },
]
TOOL_NAMES = tuple(t["name"] for t in TOOLS)


class Refused(Exception):
    """A call the server will not turn into a message; the text is the answer."""


CLEAN_ENV = {"PATH": "/usr/bin:/bin"}


def _clean_env(argv):
    """Re-execute with CLEAN_ENV alone unless the environment already is it."""
    if {k: v for k, v in os.environ.items() if k != "LC_CTYPE"} == CLEAN_ENV:
        return
    os.execve(sys.executable, [sys.executable, "-I", os.path.abspath(argv[0])] + argv[1:], CLEAN_ENV)


def _has_surrogate(v):
    if isinstance(v, str):
        return any(0xD800 <= ord(c) <= 0xDFFF for c in v)
    if isinstance(v, dict):
        return any(_has_surrogate(k) or _has_surrogate(x) for k, x in v.items())
    if isinstance(v, list):
        return any(_has_surrogate(x) for x in v)
    return False


def text_problem(s, what, limit, one_line=False):
    """Why S may not be posted (None: it may). The engine applies the same
    rule (floor/diagnosis.py), so the two never disagree."""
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


class Sentinel:
    def __init__(self, state_dir, now=None):
        self.dir = state_dir
        self.now = now or time.time
        self.state_path = os.path.join(state_dir, "run", "server-state.json")
        self.answered, self.calls = self._load_state()
        staged = self._staged()
        self.home = staged["home"]
        self.findings = staged["findings"]
        self.boxes = staged["boxes"]
        self.wake = staged["wake"]

    def _staged(self):
        path = os.path.join(self.dir, "findings.json")
        try:
            with open(path, encoding="utf-8") as f:
                js = json.load(f)
        except (OSError, ValueError):
            js = {}
        if not isinstance(js, dict):
            js = {}
        home = js.get("home") if isinstance(js.get("home"), str) and REPO_RE.match(js.get("home")) else None
        findings = set()
        for d in js.get("findings") or []:
            fid = d.get("id") if isinstance(d, dict) else None
            if isinstance(fid, str) and FINDING_RE.match(fid):
                findings.add(fid)
        boxes = None
        lst = js.get("boxes")
        if isinstance(lst, list) and all(isinstance(b, str) and BOX_RE.match(b) for b in lst):
            boxes = set(lst)
        wake = js.get("wake") if isinstance(js.get("wake"), str) and WAKE_RE.match(js.get("wake")) else None
        return {"home": home, "findings": findings, "boxes": boxes, "wake": wake}

    def _load_state(self):
        try:
            with open(self.state_path, encoding="utf-8") as f:
                js = json.load(f)
            answered = {n for n in js["answered"] if isinstance(n, str)}
            calls = js["calls"]
            if isinstance(calls, int) and not isinstance(calls, bool) and calls >= 0:
                return answered, calls
        except FileNotFoundError:
            return set(), 0
        except (OSError, ValueError, KeyError, TypeError):
            pass
        # A state file that is there and unreadable: answer nothing more.
        return set(), MAX_CALLS

    def _save_state(self, answered, calls):
        tmp = self.state_path + ".tmp"
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
        try:
            os.write(fd, json.dumps({"answered": sorted(answered), "calls": calls}).encode("ascii"))
            os.fsync(fd)
        finally:
            os.close(fd)
        os.rename(tmp, self.state_path)

    def diagnose(self, args):
        extra = sorted(set(args) - {"finding", "verdict", "summary", "analysis", "remedy", "target"})
        if extra:
            raise Refused("unexpected argument(s): %s" % ", ".join(extra))
        fid = args.get("finding")
        if not isinstance(fid, str):
            raise Refused("finding must be the finding's id")
        if self.home is None or self.wake is None:
            raise Refused("no findings were staged for this wake")
        if fid not in self.findings:
            raise Refused("'%s' is not one of this wake's findings (%s)" % (
                fid if FINDING_RE.match(fid) else "that", ", ".join(sorted(self.findings)) or "none"))
        if fid in self.answered:
            raise Refused("%s was already diagnosed in this wake" % fid)
        verdict = args.get("verdict")
        if verdict not in VERDICTS:
            raise Refused("the verdict is one of %s" % ", ".join(VERDICTS))
        fields = {"finding": fid, "verdict": verdict}
        if "remedy" in args:
            if verdict != "needs-action":
                raise Refused("only a needs-action verdict names a remedy")
            if args["remedy"] not in REMEDIES:
                raise Refused("the remedy is one of %s" % ", ".join(REMEDIES))
            fields["remedy"] = args["remedy"]
        elif verdict == "needs-action":
            raise Refused("a needs-action verdict names the remedy you recommend (%s)" % ", ".join(REMEDIES))
        if "target" in args:
            target = args["target"]
            if "remedy" not in fields:
                raise Refused("only a remedy takes a target")
            if not isinstance(target, str) or not BOX_RE.match(target):
                raise Refused("target must be a box name")
            if self.boxes is None:
                raise Refused("the engine staged no list of boxes for this wake, so no target can be checked")
            if target not in self.boxes:
                raise Refused("'%s' is no project fleet's member" % target)
            fields["target"] = target
        why = text_problem(args.get("summary"), "the summary", SUMMARY_MAX, one_line=True) \
            or text_problem(args.get("analysis"), "the analysis", ANALYSIS_MAX)
        if why:
            raise Refused(why)
        fields["summary"] = args["summary"].strip()
        return self._post(fid, args["analysis"].strip(), fields)

    def _post(self, fid, analysis, fields):
        if self.calls >= min(MAX_CALLS, len(self.findings)):
            raise Refused("this wake has written %d diagnoses, the most it may" % self.calls)
        now = self.now()
        stamp = time.strftime("%Y%m%dT%H%M%S", time.gmtime(now))
        mid = "%s.%06d.%d.%s" % (stamp, int((now % 1) * 1e6), os.getpid(), os.urandom(4).hex())
        msg = {"type": "diagnosis", "repo": self.home, "wake": self.wake, "body": analysis}
        msg.update(fields)
        msg.update({"id": mid, "posted_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now))})
        data = json.dumps(msg, ensure_ascii=True, separators=(",", ":")) + "\n"
        if len(data) > BUS_MAX_BYTES:
            raise Refused("the diagnosis is past the bus's %d bytes" % BUS_MAX_BYTES)
        box = os.path.join(self.dir, "outbox")
        for d in ("tmp", "new", "cur"):
            os.makedirs(os.path.join(box, d), mode=0o700, exist_ok=True)
        # Counted before it is written: a crash between the two loses one
        # diagnosis, never writes two.
        self._save_state(self.answered | {fid}, self.calls + 1)
        tmp = os.path.join(box, "tmp", mid)
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        try:
            os.write(fd, data.encode("ascii"))
            os.fsync(fd)
        finally:
            os.close(fd)
        os.rename(tmp, os.path.join(box, "new", mid))
        self.answered.add(fid)
        self.calls += 1
        return ("Queued for the host: it opens or updates `diagnosis: %s` in %s, labelled diagnosis and %s. "
                "You act on nothing." % (fid, self.home, fields["verdict"]))

    def call(self, name, args):
        if name not in TOOL_NAMES:
            raise KeyError(name)
        if not isinstance(args, dict):
            raise Refused("arguments must be an object")
        return getattr(self, name)(args)


# -- JSON-RPC over stdio --------------------------------------------------------

def _result(rid, result):
    return {"jsonrpc": "2.0", "id": rid, "result": result}


def _error(rid, code, message):
    return {"jsonrpc": "2.0", "id": rid, "error": {"code": code, "message": message}}


def handle(sent, req):
    """One request in, one response out (None for a notification)."""
    if not isinstance(req, dict) or req.get("jsonrpc") != "2.0" or not isinstance(req.get("method"), str):
        return _error(req.get("id") if isinstance(req, dict) else None, -32600, "invalid request")
    method, rid, params = req["method"], req.get("id"), req.get("params") or {}
    if "id" not in req:
        return None
    if method == "initialize":
        proto = params.get("protocolVersion") if isinstance(params, dict) else None
        return _result(rid, {"protocolVersion": proto if isinstance(proto, str) else PROTOCOL_DEFAULT,
                             "capabilities": {"tools": {"listChanged": False}},
                             "serverInfo": {"name": SERVER_NAME, "version": SERVER_VERSION}})
    if method == "ping":
        return _result(rid, {})
    if method == "tools/list":
        return _result(rid, {"tools": TOOLS})
    if method == "tools/call":
        if not isinstance(params, dict):
            return _error(rid, -32602, "invalid params")
        if _has_surrogate(params):
            return _error(rid, -32602, "invalid params: a string holds a lone surrogate")
        name = params.get("name")
        try:
            text = sent.call(name, params.get("arguments") or {})
        except KeyError:
            return _error(rid, -32602, "unknown tool: %s (this server offers %s)" % (name, ", ".join(TOOL_NAMES)))
        except Refused as e:
            return _result(rid, {"content": [{"type": "text", "text": "Refused: %s. Nothing was written." % e}],
                                 "isError": True})
        except OSError as e:
            return _result(rid, {"content": [{"type": "text", "text": "Not queued: %s" % e.strerror}],
                                 "isError": True})
        return _result(rid, {"content": [{"type": "text", "text": text}], "isError": False})
    return _error(rid, -32601, "method not found: %s" % method)


def main(argv):
    state_dir = None
    if len(argv) == 3 and argv[1] == "--dir":
        state_dir = argv[2]
    if not state_dir or not os.path.isdir(state_dir):
        sys.stderr.write("usage: crew-mcp-sentinel.py --dir <state dir>\n")
        return 2
    _clean_env(argv)
    sent = Sentinel(state_dir)
    out = sys.stdout.buffer
    for line in sys.stdin.buffer:
        try:
            raw = line.decode("utf-8").strip()
        except UnicodeDecodeError:
            raw, resp = None, _error(None, -32700, "parse error: not UTF-8")
        if raw == "":
            continue
        if raw is not None:
            try:
                req = json.loads(raw)
            except (ValueError, RecursionError):
                resp = _error(None, -32700, "parse error")
            else:
                try:
                    resp = handle(sent, req)
                except Exception as e:                      # noqa: BLE001 — one bad request never ends the loop
                    rid = req.get("id") if isinstance(req, dict) else None
                    resp = _error(rid if isinstance(rid, (int, str)) else None, -32603,
                                  "internal error: %s" % type(e).__name__)
        if resp is not None:
            out.write((json.dumps(resp, ensure_ascii=True) + "\n").encode("ascii"))
            out.flush()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
