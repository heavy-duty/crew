"""The host's policy and its scheduler's queue, from the console (#935, #936).

`crew policy --json` reads host.conf (every key, its value and where it came
from, the budget it yields) and the last host pass's decisions (who is awake
and what it holds, every candidate with its rank, admitted or held and why).
`crew policy set KEY=VALUE…` writes it. One implementation — the CLI's
(shared/lib/host/policy.sh, sched.sh) — so the page and `crew policy` cannot
disagree, and the page never writes host.conf itself.
"""

import json
import os
import re
import subprocess

from floor.roster import CONFIG_DIR, CREW_ROOT

CLI = os.environ.get("CREW_FLOOR_CREW_CLI") or os.path.join(CREW_ROOT, "cli", "crew")
TIMEOUT_S = 60
KEY_RE = re.compile(r"^[A-Z][A-Z_]{2,40}$")
# The alert allow-list and the host's own alert destination are the host
# admin's (#1015): set on the host with `crew policy set`, never from here.
# The CLI refuses them too when the floor runs it (CREW_POLICY_ORIGIN).
HOST_ONLY = frozenset(("ALERT_WEBHOOK_HOSTS", "HOST_ALERT_NOTIFIER", "HOST_ALERT_DEST"))


def _env(actor=None):
    env = dict(os.environ)
    env.pop("POLICY_PENDING_HOSTS", None)
    env["CREW_POLICY_ORIGIN"] = "floor"
    if CONFIG_DIR:
        env["CREW_CONFIG_DIR"] = CONFIG_DIR
    if actor:
        env["CREW_ACTOR"] = actor
    return env


def _run(args, actor=None):
    try:
        p = subprocess.run(["bash", CLI, "policy"] + args, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=_env(actor),
                           timeout=TIMEOUT_S, start_new_session=True)
    except subprocess.TimeoutExpired:
        return 124, "", "crew policy did not finish within %ds" % TIMEOUT_S
    except OSError as e:
        return 127, "", "crew policy could not run: %s" % e
    return (p.returncode, p.stdout.decode("utf-8", "replace"),
            p.stderr.decode("utf-8", "replace"))


def snapshot():
    """The policy and the queue, or {"error": …}."""
    rc, out, err = _run(["--json"])
    if rc != 0:
        lines = err.strip().splitlines()
        return {"error": lines[-1] if lines else "crew policy exited %d" % rc}
    try:
        return json.loads(out)
    except ValueError:
        return {"error": "crew policy --json did not answer JSON"}


def set_values(values, actor):
    """(status, body): write `values` ({KEY: VALUE}) through the CLI, which
    validates every pair before it writes any."""
    if not isinstance(values, dict) or not values:
        return 400, {"ok": False, "error": "nothing to set: {\"set\": {\"KEY\": \"VALUE\"}}"}
    pairs = []
    for k, v in values.items():
        if not isinstance(k, str) or not KEY_RE.match(k):
            return 400, {"ok": False, "error": "not a policy key: %r" % (k,)}
        if k in HOST_ONLY:
            return 403, {"ok": False, "error": "%s is set on the host only (crew policy set %s=…), "
                                               "never from the floor" % (k, k)}
        v = "" if v is None else str(v)
        if "\n" in v or len(v) > 400:
            return 400, {"ok": False, "error": "%s: not a value" % k}
        pairs.append("%s=%s" % (k, v))
    rc, out, err = _run(["set"] + pairs, actor=actor)
    if rc != 0:
        lines = (err or out).strip().splitlines()
        return 400, {"ok": False, "error": lines[-1] if lines else "crew policy set exited %d" % rc}
    return 200, {"ok": True, "said": out.strip(), "policy": snapshot()}
