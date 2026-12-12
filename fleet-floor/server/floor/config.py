"""A fleet's settings from the console (#1015).

`crew config get <fleet> --json` reads them: every console-writable key with
its effective value and where it comes from (the shipped default, or set here
in the fleet's own fleet.conf), each member's deep sleep (`sleep.<member>`,
its roster line's token or the host's DEEP_SLEEP_AFTER), and the file-only
keys, shown and never written. `crew config set|unset <fleet> …` writes them:
the CLI validates every pair against its schema before it writes any, writes
atomically under the fleet's lock, and journals the change. One
implementation — the CLI's (shared/lib/host/fleetconf.sh) — so the page and
the command cannot disagree, and the page never writes fleet.conf itself.

A write holds its claim (#766) while it runs: the fleet slot for fleet keys,
and the member for its `sleep.<member>`, so a start-all or a restart of that
member answers 409 busy rather than interleaving. A dry run claims nothing
and writes nothing: it answers the before and after values.
"""

import json
import os
import re
import subprocess

from floor.inflight import INFLIGHT, busy_reply
from floor.roster import CONFIG_DIR, CREW_ROOT

CLI = os.environ.get("CREW_FLOOR_CREW_CLI") or os.path.join(CREW_ROOT, "cli", "crew")
TIMEOUT_S = 60
SLEEP_PREFIX = "sleep."
KEY_RE = re.compile(r"^([A-Z][A-Z0-9_]{1,60}|sleep\.[a-z][a-z0-9-]{0,62})$")
# The first gate only — the CLI's schema is the rule. Printable, one line,
# bounded: nothing that could end an argument or a line on the way there.
VALUE_RE = re.compile(r"^[\x20-\x7e]{0,400}$")
ACTION = "config-set"


def _env(actor=None):
    env = dict(os.environ)
    if CONFIG_DIR:
        env["CREW_CONFIG_DIR"] = CONFIG_DIR
    if actor:
        env["CREW_ACTOR"] = actor
    return env


def _run(args, actor=None):
    try:
        p = subprocess.run(["bash", CLI, "config"] + args, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=_env(actor),
                           timeout=TIMEOUT_S, start_new_session=True)
    except subprocess.TimeoutExpired:
        return 124, "", "the CLI's config did not finish within %ds" % TIMEOUT_S
    except OSError as e:
        return 127, "", "the CLI's config could not run: %s" % e
    return (p.returncode, p.stdout.decode("utf-8", "replace"),
            p.stderr.decode("utf-8", "replace"))


def _said(rc, out, err):
    lines = (err or out).strip().splitlines()
    return lines[-1].replace("crew: ", "", 1) if lines else "crew config exited %d" % rc


def snapshot(fid):
    """The fleet's settings, or {"error": …}."""
    rc, out, err = _run(["get", fid, "--json"])
    if rc != 0:
        return {"error": _said(rc, out, err)}
    try:
        return json.loads(out)
    except ValueError:
        return {"error": "crew config get did not answer JSON"}


def _args(body):
    """(mode, [argument…], error) from a POST body: {"set": {KEY: VALUE}} or
    {"unset": [KEY…]}, never both."""
    if not isinstance(body, dict):
        return None, None, "the body is a JSON object"
    if "dry_run" in body and not isinstance(body["dry_run"], bool):
        return None, None, "dry_run is true or false"
    has_set, has_unset = body.get("set") is not None, body.get("unset") is not None
    if has_set == has_unset:
        return None, None, 'one of {"set": {"KEY": "VALUE"}} or {"unset": ["KEY"]}'
    if has_set:
        values = body["set"]
        if not isinstance(values, dict) or not values:
            return None, None, 'nothing to set: {"set": {"KEY": "VALUE"}}'
        out = []
        for k, v in values.items():
            if not isinstance(k, str) or not KEY_RE.match(k):
                return None, None, "not a setting: %r" % (k,)
            if v is None:
                v = ""
            if isinstance(v, bool) or not isinstance(v, (str, int)):
                return None, None, "%s: a value is a string or a number" % k
            v = str(v)
            if not VALUE_RE.match(v):
                return None, None, "%s: not a value (one line of printable text, at most 400)" % k
            out.append("%s=%s" % (k, v))
        return "set", out, ""
    keys = body["unset"]
    if not isinstance(keys, list) or not keys:
        return None, None, 'nothing to unset: {"unset": ["KEY"]}'
    for k in keys:
        if not isinstance(k, str) or not KEY_RE.match(k):
            return None, None, "not a setting: %r" % (k,)
    if len(set(keys)) != len(keys):
        return None, None, "a key is named twice in unset"
    return "unset", list(keys), ""


def change(fid, body, actor):
    """(status, body): set or unset settings through the CLI, under the
    fleet's claim (and each named member's), or a dry run of it."""
    mode, args, err = _args(body)
    if err:
        return 400, {"ok": False, "error": err}
    dry = body.get("dry_run") is True
    keys = [a.split("=", 1)[0] for a in args]
    boxes = [k[len(SLEEP_PREFIX):] for k in keys if k.startswith(SLEEP_PREFIX)]
    fleet_keys = [k for k in keys if not k.startswith(SLEEP_PREFIX)]
    held_fleet, held_boxes = False, []
    try:
        if not dry:
            if fleet_keys:
                ok, holder = INFLIGHT.claim_fleet(ACTION, actor)
                if not ok:
                    return busy_reply(ACTION, "", holder)
                held_fleet = True
            for b in boxes:
                ok, holder = INFLIGHT.claim_box(b, ACTION, actor)
                if not ok:
                    return busy_reply(ACTION, b, holder)
                held_boxes.append(b)
        cmd = [mode, fid] + args + ["--json"] + (["--dry-run"] if dry else [])
        rc, out, err = _run(cmd, actor=actor)
    finally:
        for b in held_boxes:
            INFLIGHT.release_box(b)
        if held_fleet:
            INFLIGHT.release_fleet()
    if rc != 0:
        # 75: another writer holds the fleet's .config.lock — busy, as a
        # claim held by another action is.
        code = 400 if rc == 2 else 409 if rc == 75 else 500
        return code, {"ok": False, "error": _said(rc, out, err), "busy": rc == 75}
    try:
        result = json.loads(out)
    except ValueError:
        return 500, {"ok": False, "error": "crew config %s did not answer JSON" % mode}
    result["config"] = snapshot(fid)
    return 200, result
