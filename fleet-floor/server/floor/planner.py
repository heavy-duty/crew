"""The host's planner of fleets, from the console (#938).

The planner lives in the reserved fleet `planner` (crew planner init); its own
repository, that fleet's FLEET_REPO (#1014), holds its proposals (open issues
labelled `proposal`) and its decision records (issues labelled `decision`).
This module reads both through the engine's GitHub App — the same reader the
host tick uses for every board — and approves a proposal by labelling it
`approved`, which the planner's next wake carries out. Nothing else is written,
and the planner itself is never driven from here: Messages reach it as they
reach any member.
"""

import json
import os
import threading
import time

from floor import engine
from floor.fleets import list_fleets

PLANNER_FLEET = "planner"
CACHE_S = int(os.environ.get("CREW_FLOOR_PLANNER_CACHE_S", "60"))
_lock = threading.Lock()
_cache = {"at": 0.0, "body": None}


def _planner_dir():
    for fid, d in list_fleets():
        if fid == PLANNER_FLEET:
            return d
    return None


def _first(path, pred):
    try:
        with open(path, encoding="utf-8") as f:
            for line in f:
                tok = line.split("#", 1)[0].strip().split()
                if tok and pred(tok):
                    return tok
    except OSError:
        pass
    return None


def where():
    """(dir, home repo, member name) or (None, None, None)."""
    d = _planner_dir()
    if not d:
        return None, None, None
    from floor import fleetrepo
    home = fleetrepo.of(d)
    member = _first(os.path.join(d, "fleet.roster"), lambda t: len(t) >= 3)
    return d, home, (member or [None])[0]


def _issues(home, label, state):
    owner = home.split("/", 1)[0]
    tok = engine.token_for(owner)
    st, js = engine._request("GET", "/repos/%s/issues?labels=%s&state=%s&per_page=20&sort=updated"
                             % (home, label, state), bearer=tok)
    if st != 200 or not isinstance(js, list):
        raise engine.EngineError("%s's %s issues could not be read (%s: %s)"
                                 % (home, label, st, engine._gh_message(js)))
    return [{"number": i.get("number"), "title": i.get("title") or "", "url": i.get("html_url") or "",
             "updated": i.get("updated_at") or "", "closed": i.get("closed_at") or "",
             "labels": [l.get("name") for l in (i.get("labels") or []) if isinstance(l, dict)]}
            for i in js if "pull_request" not in i]


def snapshot(fresh=False):
    with _lock:
        if not fresh and _cache["body"] is not None and time.time() - _cache["at"] < CACHE_S:
            return _cache["body"]
    d, home, member = where()
    if not d:
        body = {"present": False}
    elif not home:
        body = {"present": True, "member": member, "error": "the planner has no home repository (crew planner init --repo owner/repo)"}
    else:
        body = {"present": True, "member": member, "home": home, "fleet_url": "/f/%s/" % PLANNER_FLEET,
                "proposals": [], "decisions": []}
        try:
            body["proposals"] = [p for p in _issues(home, "proposal", "open") if "approved" not in p["labels"]]
            body["approved"] = [p for p in _issues(home, "approved", "open")]
            body["decisions"] = _issues(home, "decision", "all")[:5]
        except engine.EngineError as e:
            body["error"] = str(e)
    with _lock:
        _cache["at"], _cache["body"] = time.time(), body
    return body


def approve(number, actor, repo=None):
    """(status, body): label proposal NUMBER `approved` in the planner's home
    (or REPO: the mechanic's, through the same call, #943)."""
    _d, home, _m = where()
    home = repo or home
    if not home:
        return 404, {"ok": False, "error": "no planner on this host (crew planner init)"}
    try:
        n = int(number)
    except (TypeError, ValueError):
        return 400, {"ok": False, "error": "a proposal is a number"}
    url = "https://github.com/%s/issues/%d" % (home, n)
    try:
        tok = engine.token_for(home.split("/", 1)[0])
        st, js = engine._request("POST", "/repos/%s/issues/%d/labels" % (home, n), bearer=tok, body={"labels": ["approved"]})
        if st not in (200, 201):
            return 400, {"ok": False, "url": url,
                         "error": "GitHub refused the label (%s: %s) — the engine's App may lack issue write; label it approved there: %s"
                                  % (st, engine._gh_message(js), url)}
        engine._request("POST", "/repos/%s/issues/%d/comments" % (home, n), bearer=tok,
                        body={"body": "Approved from the floor by %s. The planner carries it out on its next wake." % (actor or "an operator")})
    except engine.EngineError as e:
        return 400, {"ok": False, "url": url, "error": str(e)}
    try:
        with open(os.path.join(engine.engine_dir(), "journal.log"), "a", encoding="utf-8") as f:
            f.write("%s actor=%s action=planner-approve ok=yes %s#%d\n"
                    % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), actor or "-", home, n))
    except OSError:
        pass
    snapshot(fresh=True)
    return 200, {"ok": True, "url": url}
