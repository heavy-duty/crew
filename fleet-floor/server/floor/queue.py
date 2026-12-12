"""Needs you (#943): one queue for everything that waits on the operator.

The foreman's data plane, built before the foreman (0.1.5 speaks it). Three
sources, merged newest first:

  planner   its open proposals (issues labelled `proposal`, not `approved`)
  mechanic  its remedies waiting for approval (labelled `remedied`, not
            `approved` or `done`), under propose and ring1 alike. One the
            host would not choose (two mechanics answered, #994) is labelled
            `ambiguous` and listed as such; approving it runs the newest
            answer. And the mechanic service when its host gave up waking it
            (`<mechanic fleet>/service/gave-up`): no mechanic answers until
            `crew mechanic service retry`.
  sentinel  the instruments' open findings that need a human, unless an
            operator dismissed that opening of it

Approve labels the issue `approved` (the chair or the host carries it out on
its next tick); Dismiss acknowledges a finding until it clears and opens again.
Reject (#932, Q7) is the real "no" for every source: a planner proposal is
labelled `rejected`, commented and closed; a mechanic remedy is labelled
`rejected` and `done` (remedy_pass skips `done`), commented and closed; a
sentinel finding is acknowledged as Dismiss does. A fourth source, `world`,
is a stopped training queue (floor/world.py): Retry or Remove.
Every read and write goes through the CLI or the engine's App, as the rest of
the floor does; nothing here decides anything.
"""

import json
import os
import subprocess
import sys
import time

from floor import engine, planner as host_planner
from floor.fleets import list_fleets
from floor.roster import CONFIG_DIR, CREW_ROOT

CLI = os.environ.get("CREW_FLOOR_CREW_CLI") or os.path.join(CREW_ROOT, "cli", "crew")


def _cli_json(args):
    env = dict(os.environ)
    if CONFIG_DIR:
        env["CREW_CONFIG_DIR"] = CONFIG_DIR
    try:
        p = subprocess.run(["bash", CLI] + args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, env=env, timeout=60, start_new_session=True)
        return json.loads(p.stdout.decode("utf-8", "replace") or "null")
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None


def _chair_home(chair):
    for fid, d in list_fleets():
        if fid == chair:
            try:
                with open(os.path.join(d, "repos.txt"), encoding="utf-8") as f:
                    for line in f:
                        tok = line.split("#", 1)[0].split()
                        if tok:
                            return tok[0]
            except OSError:
                return None
    return None


def _state_dir():
    pol = _cli_json(["policy", "--json"]) or {}
    sd = pol.get("sched_dir") or ""
    return os.path.dirname(sd) if sd else ""


def _acks(state):
    try:
        with open(os.path.join(state, "sentinel", "acks.json"), encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return {}


def mechanic_items(issues, home):
    """Needs you's mechanic items from the home's open `remedied` issues:
    every one not `approved` or `done`. Nothing here reads the autonomy: an
    `ambiguous` one (#994) is listed under ring1 as under propose."""
    out = []
    for i in issues or []:
        names = [(l or {}).get("name") for l in i.get("labels") or [] if isinstance(l, dict)]
        if "approved" in names or "done" in names:
            continue
        amb = "ambiguous" in names
        out.append({"source": "mechanic", "kind": "ambiguous" if amb else "remedy", "ref": i["number"], "repo": home,
                    "title": ("two mechanics answered — approve to run the newest: " if amb else "") + (i.get("title") or ""),
                    "url": i.get("html_url") or "", "at": i.get("updated_at") or "", "actions": ["approve", "reject"]})
    return out


# A host chair run as a service (#994): what its give-up says it no longer
# answers, and the Needs you ref Dismiss retries it by. The mechanic's ref
# stays "service-gave-up", as it was.
SERVICE_ROLES = {"mechanic": ("diagnoses", "service-gave-up"),
                 "sentinel": ("findings", "sentinel-service-gave-up")}


def service_gave_up(mdir, role="mechanic"):
    """A role service's give-up (#994), as a Needs you item, or None."""
    try:
        with open(os.path.join(mdir, "service", "gave-up"), encoding="utf-8") as f:
            words = f.read().split()
    except OSError:
        return None
    n = words[0] if words and words[0].isdigit() else "?"
    at = words[1] if len(words) > 1 else ""
    what, ref = SERVICE_ROLES[role]
    return {"source": role, "kind": "service", "ref": ref, "repo": "",
            "title": "the %s service gave up after %s failed wakes in a row — no %s answers %s; "
                     "Dismiss tries again (crew %s service retry; its output: service/last-wake.log)"
                     % (role, n, role, what, role),
            "url": "", "at": at, "actions": ["dismiss"]}


def retry_service(actor, role="mechanic"):
    """Dismissing the give-up: `crew <role> service retry`, the next tick wakes it."""
    try:
        p = subprocess.run(["bash", CLI, role, "service", "retry"], stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=60, start_new_session=True)
    except (OSError, subprocess.TimeoutExpired) as e:
        return 500, {"ok": False, "error": "crew %s service retry: %s" % (role, e)}
    out = p.stdout.decode("utf-8", "replace").strip()
    if p.returncode != 0:
        return 500, {"ok": False, "error": out or "crew %s service retry failed" % role}
    return 200, {"ok": True, "message": out, "by": actor}


def snapshot():
    items, errors = [], []
    pl = host_planner.snapshot()
    for p in pl.get("proposals") or []:
        items.append({"source": "planner", "kind": "proposal", "ref": p["number"], "repo": pl.get("home"),
                      "title": p["title"], "url": p["url"], "at": p["updated"], "actions": ["approve", "reject"]})
    if pl.get("error"):
        errors.append("planner: " + pl["error"])
    home = _chair_home("mechanic")
    if home:
        try:
            tok = engine.token_for(home.split("/", 1)[0])
            st, js = engine._request("GET", "/repos/%s/issues?labels=remedied&state=open&per_page=30" % home, bearer=tok)
            if st == 200 and isinstance(js, list):
                items.extend(mechanic_items(js, home))
            else:
                errors.append("mechanic: %s's remedies unreadable (%s)" % (home, st))
        except engine.EngineError as e:
            errors.append("mechanic: %s" % e)
    for fid, d in list_fleets():
        if fid in SERVICE_ROLES:
            g = service_gave_up(d, fid)
            if g:
                items.append(g)
    state = _state_dir()
    acks = _acks(state) if state else {}
    for f in _cli_json(["sentinel", "--json"]) or []:
        if not f.get("needs_human") or acks.get(f["id"]) == f.get("since"):
            continue
        items.append({"source": "sentinel", "kind": f.get("severity", "warn"), "ref": f["id"],
                      "title": f.get("what", f["id"]), "url": "", "at": f.get("since", ""),
                      "actions": ["dismiss"]})
    try:
        from floor import world
        items.extend(world.needs_items())
    except Exception as e:                                  # noqa: BLE001
        errors.append("world: %s" % e)
    items.sort(key=lambda x: x.get("at") or "", reverse=True)
    return {"items": items, "errors": errors, "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}


def approve(source, ref, actor):
    if source == "planner":
        return host_planner.approve(ref, actor)
    if source == "mechanic":
        home = _chair_home("mechanic")
        if not home:
            return 404, {"ok": False, "error": "no mechanic on this host (crew mechanic init)"}
        return host_planner.approve(ref, actor, repo=home)
    return 400, {"ok": False, "error": "only a planner proposal or a mechanic remedy is approved"}


def dismiss(ref, actor):
    for role, (_what, gref) in SERVICE_ROLES.items():
        if ref == gref:
            return retry_service(actor, role)
    state = _state_dir()
    if not state:
        return 500, {"ok": False, "error": "the host's state directory is unreadable"}
    found = {f["id"]: f for f in (_cli_json(["sentinel", "--json"]) or [])}
    if ref not in found:
        return 404, {"ok": False, "error": "no open finding %r" % (ref,)}
    acks = _acks(state)
    acks[ref] = found[ref].get("since")
    os.makedirs(os.path.join(state, "sentinel"), exist_ok=True)
    with open(os.path.join(state, "sentinel", "acks.json"), "w", encoding="utf-8") as f:
        json.dump(acks, f, sort_keys=True)
    try:
        with open(os.path.join(state, "sentinel", "log.jsonl"), "a", encoding="utf-8") as f:
            f.write(json.dumps({"at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                                "event": "dismissed", "id": ref, "by": actor or "-"}) + "\n")
    except OSError:
        pass
    return 200, {"ok": True}


def spend():
    return _cli_json(["usage", "--json"]) or {"error": "crew usage --json gave no answer"}


def sentinel():
    return {"findings": _cli_json(["sentinel", "--json"]) or [], "cleared": _cleared()}


def _cleared(n=8):
    """The last N `cleared` events of the sentinel's log (#932, doc 09 §3.4)."""
    state = _state_dir()
    out = []
    try:
        with open(os.path.join(state, "sentinel", "log.jsonl"), encoding="utf-8") as f:
            for line in f:
                try:
                    ev = json.loads(line)
                except ValueError:
                    continue
                if isinstance(ev, dict) and ev.get("event") == "cleared":
                    out.append(ev)
    except OSError:
        return []
    return out[-n:][::-1]


def reject(source, ref, actor, reason=""):
    """(status, body): the operator's "no" (#932, Q7), journalled with the
    actor. planner/mechanic through the engine's App, as approve goes;
    sentinel as dismiss."""
    reason = " ".join(str(reason or "").split())[:500]
    if source == "sentinel":
        status, body = dismiss(str(ref or ""), actor)
        _journal_reject(actor, source, ref, status == 200, reason)
        return status, body
    if source not in ("planner", "mechanic"):
        return 400, {"ok": False, "error": "source is planner, mechanic or sentinel, not %r" % (source,)}
    home = _chair_home(source)
    if not home:
        return 404, {"ok": False, "error": "no %s on this host (crew %s init)" % (source, source)}
    try:
        n = int(ref)
    except (TypeError, ValueError):
        return 400, {"ok": False, "error": "a %s's item is an issue number" % source}
    url = "https://github.com/%s/issues/%d" % (home, n)
    labels = ["rejected"] if source == "planner" else ["rejected", "done"]
    try:
        tok = engine.token_for(home.split("/", 1)[0])
        st, js = engine._request("POST", "/repos/%s/issues/%d/labels" % (home, n), bearer=tok,
                                 body={"labels": labels})
        if st not in (200, 201):
            _journal_reject(actor, source, n, False, reason)
            return 400, {"ok": False, "url": url,
                         "error": "GitHub refused the label (%s: %s) — the engine's App may lack issue write; "
                                  "reject it there: %s" % (st, engine._gh_message(js), url)}
        engine._request("POST", "/repos/%s/issues/%d/comments" % (home, n), bearer=tok,
                        body={"body": "Rejected by %s%s" % (actor or "an operator",
                                                             (": " + reason) if reason else ".")})
        engine._request("PATCH", "/repos/%s/issues/%d" % (home, n), bearer=tok,
                        body={"state": "closed", "state_reason": "not_planned"})
    except engine.EngineError as e:
        _journal_reject(actor, source, n, False, reason)
        return 400, {"ok": False, "url": url, "error": str(e)}
    _journal_reject(actor, source, "%s#%d" % (home, n), True, reason)
    host_planner.snapshot(fresh=True)
    return 200, {"ok": True, "url": url, "labels": labels}


def _journal_reject(actor, source, ref, ok, reason):
    try:
        os.makedirs(engine.engine_dir(), mode=0o700, exist_ok=True)
        with open(os.path.join(engine.engine_dir(), "journal.log"), "a", encoding="utf-8") as f:
            f.write("%s actor=%s action=%s-reject ok=%s %s%s\n"
                    % (time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()), actor or "-", source,
                       "yes" if ok else "no", ref, (" reason=%s" % json.dumps(reason)) if reason else ""))
    except OSError:
        pass


def pressure(hours=24):
    """The Host tab's Pressure panel (#945-#947): `crew pressure --json`."""
    return _cli_json(["pressure", "--json", "--hours", str(hours)]) or {"error": "crew pressure --json gave no answer"}


def flow():
    """The Pressure panel's flow table (#948): `crew flow --json`, cached 15 min."""
    return _cli_json(["flow", "--json"]) or {"error": "crew flow --json gave no answer"}


def main(argv):
    """`crew queue [--json]` and `crew queue reject <source> <ref> [--reason
    <text>]` (#932): the CLI's face of the same functions the floor serves."""
    if argv[:1] == ["reject"]:
        args, reason = argv[1:], ""
        if "--reason" in args:
            i = args.index("--reason")
            if i + 1 >= len(args):
                sys.stderr.write("crew queue reject: --reason needs a value\n")
                return 2
            reason = args[i + 1]
            args = args[:i] + args[i + 2:]
        if len(args) != 2:
            sys.stderr.write("usage: crew queue reject <planner|mechanic|sentinel> <ref> [--reason <text>]\n")
            return 2
        actor = os.environ.get("CREW_ACTOR") or os.environ.get("SUDO_USER") or os.environ.get("USER") or "cli"
        status, body = reject(args[0], args[1], actor, reason)
        if status == 200:
            print("rejected: %s %s%s" % (args[0], args[1], (" — " + body["url"]) if body.get("url") else ""))
            return 0
        sys.stderr.write("crew queue reject: %s\n" % body.get("error", "refused"))
        return 2 if status == 400 and "is " in body.get("error", "") and "source" in body.get("error", "") else 1
    if argv not in ([], ["--json"]):
        sys.stderr.write("usage: crew queue [--json] | crew queue reject <source> <ref> [--reason <text>]\n")
        return 2
    snap = snapshot()
    if argv == ["--json"]:
        print(json.dumps(snap, indent=1))
        return 0
    if not snap["items"]:
        print("Needs you: nothing waits on you")
    else:
        print("Needs you: %d" % len(snap["items"]))
        for it in snap["items"]:
            print("  %-9s %-10s %-24s %s" % (it["source"], it.get("kind", ""), it.get("ref", ""), it.get("title", "")[:100]))
            if it.get("url"):
                print("            %s" % it["url"])
    for e in snap["errors"]:
        print("  (unreadable) %s" % e)
    return 0
