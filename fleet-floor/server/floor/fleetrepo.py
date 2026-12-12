"""A fleet's one repository (#1014): `FLEET_REPO=owner/name` in its fleet.conf.

It replaced `repos.txt`, the work list a fleet definition used to carry, and
Scope with it (the per-member narrowing, `repos.d/<box>.txt`). Every reader of
a fleet's repository on the floor comes here, and reads it the way the CLI's
`fleet_repo_raw` does: the last assignment, quotes and a trailing comment off,
READ and never sourced — another fleet's fleet.conf is data here, not code.

An invalid value names no repository: it is never handed to `gh` or staged.
`problem()` is the sentence the CLI's `fleet_repo_problem` says for the same
definition, so the floor and the CLI refuse one fleet the same way.
"""

import os
import re

# The CLI's FLEET_REPO_RE.
RE_REPO = re.compile(r"^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9._-]+$")
_ASSIGN = re.compile(r"^\s*FLEET_REPO=(.*)$")


def raw(conf):
    """The last FLEET_REPO value in one fleet.conf as written, or ""."""
    val = ""
    try:
        with open(conf, encoding="utf-8") as f:
            for line in f:
                m = _ASSIGN.match(line.rstrip("\n"))
                if m:
                    v = re.sub(r"\s+#.*$", "", m.group(1)).strip()
                    if v[:1] in ("'", '"'):
                        v = v[1:]
                    if v[-1:] in ("'", '"'):
                        v = v[:-1]
                    val = v
    except OSError:
        pass
    return val


def of(config_dir):
    """The fleet's repository, or None when it names no valid one."""
    v = raw(os.path.join(config_dir, "fleet.conf"))
    return v if RE_REPO.match(v) else None


def legacy(config_dir):
    """The entries a pre-#1014 repos.txt still names, in file order."""
    out = []
    try:
        with open(os.path.join(config_dir, "repos.txt"), encoding="utf-8") as f:
            for line in f:
                s = line.strip()
                if s and not s.startswith("#"):
                    out.append(s)
    except OSError:
        pass
    return out


def problem(config_dir):
    """Why this definition does not run under #1014, or ""."""
    conf = os.path.join(config_dir, "fleet.conf")
    v = raw(conf)
    if v:
        if RE_REPO.match(v):
            return ""
        return ("FLEET_REPO=%s in %s is not one owner/name repository — one fleet, "
                "one repository (#1014)" % (v, conf))
    old = legacy(config_dir)
    if not old:
        return ""
    if len(old) == 1:
        return ("%s still names its repository in repos.txt, which is no longer read: "
                "one fleet, one repository, named by FLEET_REPO in fleet.conf (#1014) — "
                "move it there with: crew fleet migrate-repo" % config_dir)
    return ("%s works %d repositories (%s) in repos.txt — one fleet, one repository "
            "(#1014): it does not run until it is split. Keep one with: crew fleet "
            "migrate-repo --keep <owner/name>; and make a fleet for each of the others: "
            "crew init --fleet <id> --repo <owner/name>"
            % (config_dir, len(old), " ".join(old)))
