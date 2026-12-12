#!/usr/bin/env python3
"""The engine runs each driver=crew repository's pinned ceremony (#985),
offline: a stub GitHub on 127.0.0.1 that checks every JWT against a stub App
key (openssl), serves each repository's labels.conf and release caller, and
serves a ceremony tarball whose bin/ceremony-maintain is a stub that records
how it was run and prints the interface's `maintain:` lines.

Covered: the maintainer's token (scoped to one repository, only the
permissions it needs, a missing wanted grant degraded and said, a missing
required one refused, cached until near expiry, a pinned installation); the
pin (read from the release caller, refused below 0.8.0 or off a release tag);
the cached checkout per tag (fetched once, no token to the redirect, links
skipped, pruned when unused, refused on a full disk); a pass (the tree, the
environment, the lock, the cursor kept across passes and held on a failed
one, the API cost logged); the tick; an outbox ask (the item it names, the
fleet's own repositories only, collapsed while queued); the bus's accept
hook; and the CLI doors.
"""

import base64
import io
import json
import os
import shutil
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TMP = tempfile.mkdtemp(prefix="crew-maintain-")
os.environ["CREW_ENGINE_DIR"] = os.path.join(TMP, "state", "engine")
os.environ["CREW_HOST_STATE_DIR"] = os.path.join(TMP, "state")
os.environ["CREW_CONFIG_DIR"] = os.path.join(TMP, "config")
os.environ["CREW_FLEETS_DIR"] = os.path.join(TMP, "no-fleets")
os.environ["CREW_ETC_DIR"] = os.path.join(TMP, "etc")
os.environ["CREW_FLOOR_STORE"] = os.path.join(TMP, "fleet.sqlite")
os.environ.pop("CREW_MAINTAIN_DIR", None)
# A suite run under Actions carries these; the pass must not hand them on.
os.environ["GITHUB_WORKFLOW"] = "ci"
os.environ["GITHUB_TOKEN"] = "ghp_AMBIENT"
os.makedirs(os.environ["CREW_CONFIG_DIR"])
for name in ("fleet.roster", "fleet.conf"):
    open(os.path.join(os.environ["CREW_CONFIG_DIR"], name), "w").close()
with open(os.path.join(os.environ["CREW_CONFIG_DIR"], "fleet.conf"), "w") as f:
    f.write("# the fleet's one repository (#1014)\nFLEET_REPO=\"acme/site\"  # on 0.8\n")

KEY = os.path.join(TMP, "app.pem")
PUB = os.path.join(TMP, "app.pub")
subprocess.run(["openssl", "genrsa", "-out", KEY, "2048"], check=True, capture_output=True)
subprocess.run(["openssl", "rsa", "-in", KEY, "-pubout", "-out", PUB], check=True, capture_output=True)
PEM = open(KEY).read()
APP_ID = "4242"
STUB_LOG = os.path.join(TMP, "stub.log")
STUB_CTL = os.path.join(TMP, "stub.ctl")
YQBIN = os.path.join(TMP, "yqbin")
os.makedirs(YQBIN)
with open(os.path.join(YQBIN, "yq"), "w") as f:
    f.write("#!/bin/sh\necho 'yq (https://github.com/mikefarah/yq/) version v4.44.1'\n")
os.chmod(os.path.join(YQBIN, "yq"), 0o755)
SYS_PATH = "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
# Never this box's own ~/.local/bin yq: the suite's PATH is the system's plus
# a stub mikefarah yq, and the yq tests take even that away.
# The system's own PATH, less any yq on it (a CI runner ships mikefarah's):
# every other tool linked into one directory, for the tests that take yq away.
NOYQ = os.path.join(TMP, "noyq")
os.makedirs(NOYQ)
for _d in SYS_PATH.split(":"):
    try:
        _names = os.listdir(_d)
    except OSError:
        continue
    for _n in _names:
        _src, _dst = os.path.join(_d, _n), os.path.join(NOYQ, _n)
        if _n != "yq" and not os.path.lexists(_dst) and os.access(_src, os.X_OK) and not os.path.isdir(_src):
            os.symlink(_src, _dst)
os.environ["PATH"] = YQBIN + ":" + SYS_PATH
os.environ["STUB_LOG"] = STUB_LOG
os.environ["STUB_CTL"] = STUB_CTL

ALL = {"metadata": "read", "contents": "write", "actions": "write", "issues": "write",
       "pull_requests": "write", "checks": "write", "statuses": "read", "discussions": "read"}
NO_STATUSES = {k: v for k, v in ALL.items() if k != "statuses"}
NO_ISSUES = dict(ALL, issues="read")
INSTALLS = {"acme": (77, ALL), "nostat": (88, NO_STATUSES), "noiss": (99, NO_ISSUES)}

CONF_CREW = "panel=a b\ndriver=crew\n"
REL = "jobs:\n  release:\n    uses: heavy-duty/ceremony/.github/workflows/release.yml@%s\n"
FILES = {
    "acme/site": {".github/labels.conf": CONF_CREW, ".github/workflows/release.yml": REL % "0.8.0"},
    "acme/old": {".github/labels.conf": CONF_CREW, ".github/workflows/release.yml": REL % "0.7.14"},
    "acme/branch": {".github/labels.conf": CONF_CREW, ".github/workflows/release.yml": REL % "main"},
    "acme/nopin": {".github/labels.conf": CONF_CREW},
    "acme/actions": {".github/labels.conf": "driver=actions\n"},
    "acme/bare": {},
    "nostat/x": {".github/labels.conf": CONF_CREW, ".github/workflows/release.yml": REL % "0.8.0"},
}

STUB = r'''#!/usr/bin/env bash
# a stub ceremony-maintain: records how it was run, prints the interface
{
  printf 'ARGS %s\n' "$*"
  printf 'PWD %s\n' "$PWD"
  printf 'TOKEN %s\n' "${GH_TOKEN:-}"
  printf 'ACTOR %s\n' "${CEREMONY_ACTOR:-}"
  printf 'WORKFLOW %s\n' "${GITHUB_WORKFLOW-unset}"
  printf 'GHTOKEN %s\n' "${GITHUB_TOKEN-unset}"
  tree=""; prev=""
  for a in "$@"; do [ "$prev" = --tree ] && tree="$a"; prev="$a"; done
  printf 'CONF %s\n' "$(tr '\n' '|' < "$tree/.github/labels.conf")"
} >>"$STUB_LOG"
rc="$(cat "$STUB_CTL" 2>/dev/null || echo 0)"
if [ "$rc" = late ]; then
  # ceremony-maintain's own shape: its root fixed once, an action run by path
  # at a later step.
  root="$(cd "$(dirname "$0")/.." && pwd)"
  echo "ROOT $root" >>"$STUB_LOG"
  : >"$STUB_LOG.started"
  while [ ! -e "$STUB_LOG.go" ]; do sleep 0.05; done
  echo "maintain: pass incremental repo=x scope=repo"
  bash "$root/lib/driver.sh" || exit $?
  echo "maintain: cursor v1.1.1"
  exit 0
fi
if [ "$rc" = sleep ]; then echo "maintain: pass full repo=x scope=repo"; ( echo "$BASHPID" >"$STUB_LOG.grandchild"; exec sleep 31.4159 ) & wait; exit 0; fi
case "$*" in *--pr*|*--issue*) scope=item ;; *) scope=repo ;; esac
echo "maintain: pass full repo=x scope=$scope"
echo "labels: something happened"
[ "$rc" = 1 ] && echo "maintain: step labels failed — exit 1" || echo "maintain: step labels ok"
# A cursor line on EVERY exit, every scope and dry runs too: what the
# runner keeps is decided by the runner, and the tests prove it.
echo "maintain: cursor v1.$(date +%s%N | cut -c1-12).100"
case "$rc" in slow*) sleep "${rc#slow}"; rc=0 ;; esac
exit "$rc"
'''


def tarball(top):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as tar:
        def add(name, data, mode=0o644):
            ti = tarfile.TarInfo(top + "/" + name)
            ti.size, ti.mode = len(data), mode
            tar.addfile(ti, io.BytesIO(data))
        d = tarfile.TarInfo(top)
        d.type = tarfile.DIRTYPE
        tar.addfile(d)
        add("bin/ceremony-maintain", STUB.encode(), 0o755)
        add("lib/driver.sh", b"echo driver-ok from %s\n" % top.encode())
        ln = tarfile.TarInfo(top + "/escape")
        ln.type, ln.linkname = tarfile.SYMTYPE, "/etc/passwd"
        tar.addfile(ln)
    return buf.getvalue()


SHA_A = "abc1234" + "0" * 33
SHA_B = "def5678" + "1" * 33
TARS = {"0.8.0": tarball("heavy-duty-ceremony-abc1234"), "0.9.1": tarball("heavy-duty-ceremony-def5678")}
COMMITS = {"0.8.0": SHA_A, "0.9.1": SHA_B}
TAR_DELAY = {"s": 0}
API_DELAY = {"s": 0}
DRIP = {"s": 0, "stall": 0}
HITS = []
MINTS = []
RATE = {"used": 1000}


def b64d(s):
    return base64.urlsafe_b64decode(s + "=" * (-len(s) % 4))


def jwt_ok(auth):
    if not auth.startswith("Bearer "):
        return False
    try:
        head, body, sig = auth[7:].split(".")
    except ValueError:
        return False
    sigf = os.path.join(TMP, "sig-%d" % threading.get_ident())
    with open(sigf, "wb") as f:
        f.write(b64d(sig))
    p = subprocess.run(["openssl", "dgst", "-sha256", "-verify", PUB, "-signature", sigf],
                       input=("%s.%s" % (head, body)).encode(), capture_output=True)
    return p.returncode == 0 and json.loads(b64d(body)).get("iss") == APP_ID


def token_ok(auth):
    return auth.startswith("Bearer ghs_")


class GitHub(BaseHTTPRequestHandler):
    def log_message(self, *a):
        pass

    def reply(self, st, obj, raw=None, ctype="application/json"):
        raw = raw if raw is not None else json.dumps(obj).encode()
        try:
            self.send_response(st)
            self.send_header("Content-Type", ctype)
            self.send_header("Content-Length", str(len(raw)))
            self.end_headers()
            self.wfile.write(raw)
        except (BrokenPipeError, ConnectionResetError):
            pass                     # the client's deadline came first: what the slow tests ask

    def do_GET(self):
        auth = self.headers.get("Authorization", "")
        HITS.append(("GET", self.path, auth))
        time.sleep(API_DELAY["s"])
        p = self.path
        if p.startswith("/codeload/"):
            tag = p.rsplit("/", 1)[1]
            time.sleep(TAR_DELAY["s"])
            if DRIP["s"]:
                raw = TARS[tag]
                try:
                    self.send_response(200)
                    self.send_header("Content-Type", "application/gzip")
                    self.send_header("Content-Length", str(len(raw)))
                    self.end_headers()
                    began = time.time()
                    step = 16 if DRIP["stall"] else 64
                    for i in range(0, len(raw), step):
                        self.wfile.write(raw[i:i + step])
                        self.wfile.flush()
                        time.sleep(DRIP["s"])
                        if DRIP["stall"] and time.time() - began > 2.5:
                            time.sleep(DRIP["stall"])     # a drip, then nothing
                except (BrokenPipeError, ConnectionResetError):
                    pass
                return
            return self.reply(200, None, raw=TARS[tag], ctype="application/gzip")
        if p.startswith("/repos/heavy-duty/ceremony/commits/"):
            tag = p.rsplit("/", 1)[1]
            if tag not in COMMITS:
                return self.reply(404, {"message": "No commit found"})
            return self.reply(200, {"sha": COMMITS[tag]})
        if p.startswith("/repos/heavy-duty/ceremony/tarball/"):
            # By commit, as the engine asks; the archive is that tag's.
            ref = p.rsplit("/", 1)[1]
            tag = next((tg for tg, sha in COMMITS.items() if sha == ref), None)
            if tag not in TARS:
                return self.reply(404, {"message": "Not Found"})
            self.send_response(302)
            self.send_header("Location", "/codeload/%s" % tag)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        if p == "/rate_limit":
            RATE["used"] += 5
            return self.reply(200, {"resources": {"core": {"used": RATE["used"], "reset": 99},
                                                  "graphql": {"used": 7, "reset": 99}}})
        if p.startswith("/repos/") and p.endswith("/installation"):
            if not jwt_ok(auth):
                return self.reply(401, {"message": "bad JWT"})
            owner = p.split("/")[2]
            if owner in INSTALLS:
                iid, perms = INSTALLS[owner]
                return self.reply(200, {"id": iid, "permissions": perms})
            return self.reply(404, {"message": "Not Found"})
        if p.startswith("/app/installations/"):
            if not jwt_ok(auth):
                return self.reply(401, {"message": "bad JWT"})
            iid = int(p.rsplit("/", 1)[1])
            for owner, (i, perms) in INSTALLS.items():
                if i == iid:
                    return self.reply(200, {"id": i, "account": {"login": owner}, "permissions": perms})
            return self.reply(404, {"message": "Not Found"})
        if p == "/app":
            if not jwt_ok(auth):
                return self.reply(401, {"message": "bad JWT"})
            return self.reply(200, {"id": int(APP_ID), "slug": "crew-engine-test", "name": "crew engine test",
                                    "owner": {"login": "acme"}, "html_url": "https://github.example/apps/crew-engine-test"})
        if "/contents/" in p:
            if not token_ok(auth):
                return self.reply(401, {"message": "Bad credentials"})
            repo, path = p[len("/repos/"):].split("/contents/", 1)
            if repo == "acme/broken":
                return self.reply(500, {"message": "boom"})
            text = FILES.get(repo, {}).get(path)
            if text is None:
                return self.reply(404, {"message": "Not Found"})
            return self.reply(200, {"type": "file", "content": base64.b64encode(text.encode()).decode()})
        if p.startswith("/repos/acme/site/issues/"):
            n = int(p.rsplit("/", 1)[1])
            return self.reply(200, {"number": n, "pull_request": {}} if n == 12 else {"number": n})
        return self.reply(404, {"message": "Not Found"})

    def do_POST(self):
        auth = self.headers.get("Authorization", "")
        n = int(self.headers.get("Content-Length") or 0)
        body = json.loads(self.rfile.read(n) or b"{}")
        HITS.append(("POST", self.path, auth))
        time.sleep(API_DELAY["s"])
        if not jwt_ok(auth):
            return self.reply(401, {"message": "bad JWT"})
        if self.path.startswith("/app/installations/") and self.path.endswith("/access_tokens"):
            iid = int(self.path.split("/")[3])
            MINTS.append((iid, body))
            return self.reply(201, {"token": "ghs_%s_%d" % ("-".join(body.get("repositories") or ["all"]), len(MINTS)),
                                    "expires_at": "2099-01-01T00:00:00Z"})
        return self.reply(404, {"message": "Not Found"})


gh = ThreadingHTTPServer(("127.0.0.1", 0), GitHub)
threading.Thread(target=gh.serve_forever, daemon=True).start()
os.environ["CREW_GITHUB_API"] = "http://127.0.0.1:%d" % gh.server_address[1]
os.environ["CREW_GITHUB_WEB"] = "https://github.example"

HERE = os.path.dirname(os.path.abspath(__file__))
SERVER_DIR = os.path.join(os.path.dirname(HERE), "server")
sys.path.insert(0, SERVER_DIR)
from floor import engine, maintain, bus, store  # noqa: E402

failures = []
passed = 0


def t(name, want, got):
    global passed
    if want == got:
        passed += 1
        print("ok   maintain: " + name)
    else:
        failures.append(name)
        print("FAIL maintain: %s  — expected [%r] got [%r]" % (name, want, got))


def raises(fn, kind=Exception):
    try:
        fn()
    except kind as e:
        return str(e)
    return ""


def stub_lines(prefix):
    try:
        return [ln[len(prefix) + 1:].rstrip("\n") for ln in open(STUB_LOG) if ln.startswith(prefix + " ")]
    except OSError:
        return []


def reset_stub(rc=0):
    open(STUB_LOG, "w").close()
    with open(STUB_CTL, "w") as f:
        f.write(str(rc))


def passes():
    with open(os.path.join(TMP, "state", "maintain", "passes.log")) as f:
        return [json.loads(ln) for ln in f]


MD = os.path.join(TMP, "state", "maintain")

try:
    # --- no App: nothing runs as a person --------------------------------------
    t("no-app-no-token", None, engine.repo_token("acme/site"))
    err = raises(lambda: maintain.run("acme/site"), maintain.Refused)
    t("no-app-refuses-the-pass", True, "no GitHub App" in err and "never as a person" in err)

    engine.verify_and_save(APP_ID, PEM)

    # --- the maintainer's token ---------------------------------------------------
    MINTS.clear()
    tok = engine.repo_token("acme/site")
    t("token-minted", "ghs_site_1", tok["token"])
    t("token-scoped-to-one-repository", ["site"], MINTS[0][1].get("repositories"))
    t("token-asks-the-write-set-only", {
        "metadata": "read", "contents": "write", "actions": "write", "issues": "write",
        "pull_requests": "write", "checks": "write", "statuses": "read"}, MINTS[0][1].get("permissions"))
    t("token-never-asks-what-it-does-not-need", False, "discussions" in MINTS[0][1].get("permissions"))
    t("token-actor-is-the-bot-login", "crew-engine-test[bot]", tok["actor"])
    t("token-nothing-lost-on-a-full-grant", [], tok["lost"])
    engine.repo_token("ACME/Site")
    t("token-cached-per-repository", 1, len(MINTS))
    engine.repo_token("acme/old")
    t("token-another-repository-another-token", 2, len(MINTS))
    with engine._LOCK:
        tk, _exp, info = engine._REPO_TOKENS["acme/site"]
        engine._REPO_TOKENS["acme/site"] = (tk, time.time() + 60, info)
    engine.repo_token("acme/site")
    t("token-reminted-near-its-expiry", 3, len(MINTS))
    tok = engine.repo_token("nostat/x")
    t("token-statuses-missing-is-degraded-not-refused", ["statuses"], tok["lost"])
    t("token-statuses-missing-not-asked", False, "statuses" in MINTS[-1][1]["permissions"])
    err = raises(lambda: engine.repo_token("noiss/x"), engine.EngineError)
    t("token-required-grant-missing-is-refused-by-name", True,
      "lacks issues: write" in err and "noiss/x" in err)
    err = raises(lambda: engine.repo_token("nobody/x"), engine.EngineError)
    t("token-not-installed-is-named-with-the-link", True,
      "not installed on nobody/x" in err and "installations/new" in err)
    t("token-bad-repo-refused", True, "OWNER/NAME" in raises(lambda: engine.repo_token("a/b/c"), engine.EngineError))
    want, missing, lost = engine.maintain_permissions(dict(ALL, contents="read"))
    t("permissions-contents-read-runs-without-merges", ("read", [], ["contents"]), (want["contents"], missing, lost))
    want, missing, lost = engine.maintain_permissions(dict(ALL, issues="admin"))
    t("permissions-a-higher-grant-satisfies", ("write", []), (want["issues"], missing))

    # --- a pinned installation ------------------------------------------------------
    engine.verify_and_save(APP_ID, PEM, {"acme": 77})
    HITS.clear()
    MINTS.clear()
    engine.repo_token("acme/site")
    t("pinned-installation-is-used", 77, MINTS[0][0])
    t("pinned-installation-skips-the-lookup", False,
      any(p == "/repos/acme/site/installation" for _m, p, _a in HITS))
    engine.verify_and_save(APP_ID, PEM, {"acme": 88})
    err = raises(lambda: engine.repo_token("acme/site"), engine.EngineError)
    t("pinned-installation-of-another-account-is-refused", True, "belongs to nostat" in err)
    t("installation-pin-parse", {"acme": 77}, engine.parse_installations(["ACME=77"]))
    t("installation-pin-bad-is-refused", True,
      "OWNER=ID" in raises(lambda: engine.parse_installations(["acme"]), engine.EngineError))
    engine.verify_and_save(APP_ID, PEM)

    # --- the pin ------------------------------------------------------------------
    t("pin-read-from-the-release-caller", "0.8.0", maintain.pin_of(REL % "0.8.0"))
    t("pin-quoted-and-yaml", "0.9.1",
      maintain.pin_of("    - uses: 'heavy-duty/ceremony/.github/workflows/release.yaml@0.9.1' # pin\n"))
    t("pin-two-tracks-one-tag", "0.8.0", maintain.pin_of((REL % "0.8.0") + (REL % "0.8.0")))
    t("pin-split-is-refused", True, "one pin governs" in raises(
        lambda: maintain.pin_of((REL % "0.8.0") + (REL % "0.8.1")), maintain.Refused))
    t("pin-none-is-refused", True, "no ceremony pin" in raises(lambda: maintain.pin_of("on: push\n"), maintain.Refused))
    t("pin-older-than-0.8.0-is-refused", True, "older than 0.8.0" in (maintain.check_pin("0.7.14") or ""))
    t("pin-a-branch-is-refused", True, "not a release tag" in (maintain.check_pin("main") or ""))
    t("pin-compares-numerically", (None, None, None),
      (maintain.check_pin("0.8.0"), maintain.check_pin("0.10.0"), maintain.check_pin("1.0.0")))
    t("driver-default-is-actions", ("actions", "crew", "actions"),
      (maintain.driver_of("panel=a\n"), maintain.driver_of(CONF_CREW), maintain.driver_of("driver=actions\n")))

    # --- a pass -----------------------------------------------------------------------
    reset_stub(0)
    HITS.clear()
    rec = maintain.run("acme/site")
    t("pass-runs-the-pinned-ceremony", (0, "0.8.0", "repo"), (rec["exit"], rec["ceremony"], rec["scope"]))
    args = stub_lines("ARGS")[0].split()
    t("pass-first-has-no-cursor", False, "--cursor" in args)
    t("pass-names-the-repo", "acme/site", args[args.index("--repo") + 1])
    t("pass-lock-is-crews-own", os.path.join(MD, "locks", "acme.site.lock"), args[args.index("--lock") + 1])
    t("pass-tick-lock-wait", "60", args[args.index("--lock-wait") + 1])
    t("pass-tree-holds-the-default-branchs-labels-conf", "panel=a b|driver=crew|", stub_lines("CONF")[0])
    t("pass-tree-is-crews-own", os.path.join(MD, "trees", "acme.site"), args[args.index("--tree") + 1])
    t("pass-token-is-the-repositorys", True, stub_lines("TOKEN")[0].startswith("ghs_site_"))
    t("pass-actor-is-the-bot", "crew-engine-test[bot]", stub_lines("ACTOR")[0])
    t("pass-says-nothing-of-actions", ("unset", "unset"), (stub_lines("WORKFLOW")[0], stub_lines("GHTOKEN")[0]))
    cur = open(os.path.join(MD, "cursors", "acme.site")).read().strip()
    t("pass-keeps-the-cursor-it-printed", True, cur.startswith("v1.") and rec["cursor_kept"])
    t("pass-logs-its-api-cost", (5, 0), (rec["api_core"], rec["api_graphql"]))
    t("pass-log-line", ("acme/site", SHA_A[:12]), (passes()[-1]["repo"], passes()[-1]["commit"]))
    t("pass-last-output-kept", True, "labels: something happened" in open(
        os.path.join(MD, "last", "acme.site.repo.log")).read())
    t("pass-describe-names-the-cost", True,
      "API core 5, graphql 0" in maintain.describe(rec) and "ceremony 0.8.0" in maintain.describe(rec))
    tar_gets = [h for h in HITS if h[1].startswith("/repos/heavy-duty/ceremony/tarball/")]
    code_gets = [h for h in HITS if h[1].startswith("/codeload/")]
    t("ceremony-fetched-once-per-tag", 1, len(tar_gets))
    t("ceremony-fetched-by-the-commit-the-tag-names", "/repos/heavy-duty/ceremony/tarball/" + SHA_A,
      tar_gets[0][1] if tar_gets else None)
    t("ceremony-fetched-without-a-token", ([""], [""]), ([a for _m, _p, a in tar_gets], [a for _m, _p, a in code_gets]))
    t("ceremony-tag-pinned-to-its-commit-on-first-fetch", SHA_A, maintain.pins()["0.8.0"]["sha"])
    cdir = os.path.join(MD, "ceremony", SHA_A)
    t("ceremony-stored-by-commit", True, os.path.isdir(cdir) and not os.path.exists(os.path.join(MD, "ceremony", "0.8.0")))
    t("ceremony-checkout-complete", True, os.path.isfile(os.path.join(cdir, ".crew-complete"))
      and os.access(os.path.join(cdir, "bin", "ceremony-maintain"), os.X_OK))
    t("ceremony-links-are-not-unpacked", False, os.path.lexists(os.path.join(cdir, "escape")))

    reset_stub(0)
    HITS.clear()
    maintain.run("acme/site")
    args = stub_lines("ARGS")[0].split()
    t("pass-second-resumes-from-the-cursor", cur, args[args.index("--cursor") + 1] if "--cursor" in args else None)
    t("ceremony-cached-not-refetched", 0, len([h for h in HITS if "tarball" in h[1]]))

    cur = open(os.path.join(MD, "cursors", "acme.site")).read().strip()
    for rc in (4, 2):
        reset_stub(rc)
        rec = maintain.run("acme/site")
        t("pass-exit-%d-holds-the-cursor" % rc, (rc, cur, False),
          (rec["exit"], open(os.path.join(MD, "cursors", "acme.site")).read().strip(), rec["cursor_kept"]))
    reset_stub(1)
    rec = maintain.run("acme/site")
    t("pass-exit-1-stores-the-printed-cursor", (1, ["labels"], True), (rec["exit"], rec["failed_steps"], rec["cursor_kept"]))

    reset_stub(0)
    held = open(os.path.join(MD, "cursors", "acme.site")).read()
    rec = maintain.run("acme/site", dry_run=True)
    t("dry-run-pass-keeps-no-cursor", (held, False),
      (open(os.path.join(MD, "cursors", "acme.site")).read(), rec["cursor_kept"]))

    reset_stub("sleep")
    held = open(os.path.join(MD, "cursors", "acme.site")).read()
    t0 = time.time()
    rec = maintain.run("acme/site", timeout=1)
    took = time.time() - t0
    t("pass-past-its-time-is-killed", (124, "killed", held), (rec["exit"], rec["result"],
                                                              open(os.path.join(MD, "cursors", "acme.site")).read()))
    t("pass-killed-returns-promptly-not-after-its-children", True, took < 10)
    time.sleep(0.3)
    gc = int(open(STUB_LOG + ".grandchild").read().strip())

    def alive(pid):
        try:
            with open("/proc/%d/stat" % pid) as f:
                return f.read().split()[2] != "Z"
        except OSError:
            return False
    t("pass-killed-with-its-grandchildren", False, alive(gc))

    # --- one item ---------------------------------------------------------------------
    reset_stub(0)
    before = open(os.path.join(MD, "cursors", "acme.site")).read()
    rec = maintain.run("acme/site", pr=12)
    args = stub_lines("ARGS")[0].split()
    t("item-pass-names-the-pr", ("12", False), (args[args.index("--pr") + 1], "--cursor" in args))
    t("item-pass-waits-longer-for-the-lock", "600", args[args.index("--lock-wait") + 1])
    t("item-pass-leaves-the-cursor", before, open(os.path.join(MD, "cursors", "acme.site")).read())
    rec = maintain.run("acme/site", issue=7)
    t("item-pass-issue", "pr:12 then issue:7", "pr:12 then " + rec["scope"])
    t("item-pass-issue-leaves-the-cursor", (before, False),
      (open(os.path.join(MD, "cursors", "acme.site")).read(), rec["cursor_kept"]))

    # --- refusals -----------------------------------------------------------------------
    t("refused-below-0.8.0", True, "older than 0.8.0" in raises(lambda: maintain.run("acme/old"), maintain.Refused))
    t("refused-off-a-tag", True, "not a release tag" in raises(lambda: maintain.run("acme/branch"), maintain.Refused))
    t("refused-no-pin", True, "no ceremony pin" in raises(lambda: maintain.run("acme/nopin"), maintain.Refused))
    t("refused-unreadable-conf-is-not-absent", True,
      "could not read .github/labels.conf" in raises(lambda: maintain.run("acme/broken"), maintain.Refused))

    def refusal_driver(fn):
        try:
            fn()
        except maintain.Refused as e:
            return e.driver
        return "NOT REFUSED"
    t("refused-a-pin-after-driver-crew-names-the-driver", "crew", refusal_driver(lambda: maintain.run("acme/old")))
    t("refused-an-unread-conf-names-no-driver", None, refusal_driver(lambda: maintain.run("acme/broken")))
    saved = maintain.yq_check
    maintain.yq_check = lambda deadline=None: "the engine host needs mikefarah yq v4 for labels-scope"
    t("refused-no-yq-names-the-driver", "crew", refusal_driver(lambda: maintain.run("acme/site")))
    maintain.yq_check = saved
    t("driver-actions-is-skipped", "driver=actions", maintain.run("acme/actions").get("skipped"))
    t("no-labels-conf-is-actions", "driver=actions", maintain.run("acme/bare").get("skipped"))
    rec = maintain.run("nostat/x")
    t("degraded-pass-says-what-it-cannot-do", True, "commit statuses are not readable" in maintain.describe(rec))

    # --- the tick, and pruning ------------------------------------------------------------
    old = os.path.join(MD, "ceremony", "0.7.99")
    fresh = os.path.join(MD, "ceremony", "0.8.5")
    for d in (old, fresh):
        os.makedirs(d, exist_ok=True)
        open(os.path.join(d, ".used"), "w").close()
    os.utime(os.path.join(old, ".used"), (time.time() - 3 * 86400,) * 2)
    out = io.StringIO()
    reset_stub(0)
    rc = maintain.tick(["acme/site", "acme/old"], out=out)
    text = out.getvalue()
    t("tick-a-refused-repository-is-said", True, "acme/old: not maintained — ceremony pin 0.7.14 is older than 0.8.0" in text)
    t("tick-a-refusal-fails-the-step", 1, rc)
    t("tick-runs-the-good-one", True, "acme/site: maintain full repo (ceremony 0.8.0) ok" in text)
    h = maintain.health()
    t("tick-notes-its-step-with-its-reach", (True, ["acme/old", "acme/site"]),
      (abs(time.time() - (maintain.health_doc().get("reach", {}).get("", {}).get("at") or 0)) < 60,
       maintain.health_doc().get("reach", {}).get("", {}).get("repos")))
    t("tick-notes-a-pass-that-ran", ("crew", True, None),
      (h["acme/site"].get("driver"), bool(h["acme/site"].get("ran")), h["acme/site"].get("error")))
    t("tick-notes-a-refusal-with-its-driver", ("crew", None, True, True),
      (h["acme/old"].get("driver"), h["acme/old"].get("ran"), "older than 0.8.0" in h["acme/old"].get("error", ""),
       bool(h["acme/old"].get("failing_since"))))
    t("tick-that-missed-a-repository-prunes-nothing", True, os.path.isdir(old))
    out = io.StringIO()
    rc = maintain.tick(["acme/site", "acme/actions"], out=out)
    t("tick-all-read-is-0", 0, rc)
    t("tick-notes-another-driver", "actions", maintain.health()["acme/actions"].get("driver"))
    t("tick-prunes-an-unused-old-tag", (False, True), (os.path.isdir(old), "pruned ceremony 0.7.99" in out.getvalue()))
    t("tick-keeps-a-recent-unused-tag", True, os.path.isdir(fresh))
    t("tick-keeps-the-pinned-tag", True, os.path.isdir(cdir))
    t("prune-drops-an-old-unpack-leftover", True, (lambda d: (os.makedirs(d), os.utime(d, (time.time() - 7200,) * 2),
                                                               maintain.prune({"0.8.0"}), not os.path.exists(d))[-1])(
        os.path.join(MD, "ceremony", ".tmp-0.9.9-x")))
    out = io.StringIO()
    reset_stub(0)
    maintain.tick(["acme/site"], dry_run=True, out=out)
    t("tick-dry-run-runs-nothing", (True, []), ("would run ceremony 0.8.0" in out.getvalue(), stub_lines("ARGS")))
    maintain.tick(["acme/site"], out=io.StringIO(), reach={"alpha": ["acme/site"], "beta": []})
    t("tick-notes-each-fleet's-step", (["acme/site"], []),
      (maintain.health_doc().get("reach", {}).get("alpha", {}).get("repos"),
       maintain.health_doc().get("reach", {}).get("beta", {}).get("repos")))
    seen = []
    saved_tick, maintain.tick = maintain.tick, lambda repos, dry_run=False, reach=None: seen.append(
        (repos, dry_run, reach)) or 0
    maintain.main(["maintain.py", "tick", "--fleet", "a", "x/one", "X/One", "--dry-run", "--fleet", "b", "x/one",
                   "y/two", "--fleet", "c"])
    maintain.main(["maintain.py", "tick", "x/one"])
    err = io.StringIO()
    saved_err, sys.stderr = sys.stderr, err
    def door(argv):
        try:
            return maintain.main(argv)
        except Exception as e:                              # noqa: BLE001 — a crash is a wrong answer
            return repr(e)
    rc = (door(["maintain.py", "tick", "x/one", "--fleet"]),
          door(["maintain.py", "tick", "--fleet", "--dry-run", "x/one"]))
    sys.stderr = saved_err
    maintain.tick = saved_tick
    t("cli-tick-a-bare-fleet-fails-loudly", ((2, 2), True, 2),
      (rc, "--fleet needs a fleet id" in err.getvalue(), len(seen)))
    t("cli-tick-reads-each-fleet", [(["x/one", "y/two"], True, {"a": ["x/one", "X/One"], "b": ["x/one", "y/two"],
                                                                "c": []}),
                                    (["x/one"], False, {"": ["x/one"]})], seen)

    # --- disk ---------------------------------------------------------------------------
    saved = maintain.MIN_FREE_BYTES
    maintain.MIN_FREE_BYTES = 1 << 62
    err = raises(lambda: maintain.ensure_ceremony("0.9.1"), maintain.Refused)
    maintain.MIN_FREE_BYTES = saved
    t("a-full-disk-refuses-a-fetch", True, "MB free" in err and not os.path.isdir(os.path.join(MD, "ceremony", SHA_B)))
    t("an-unpublished-tag-is-said", True, "could not be resolved" in raises(
        lambda: maintain.ensure_ceremony("0.8.9"), maintain.Refused))
    t("a-cached-tag-is-refused-below-the-floor-too", True, "older than" in raises(
        lambda: maintain.ensure_ceremony("0.7.14"), maintain.Refused))

    # --- the tick's exit, its budget and its rotation -----------------------------------------
    for prc, want in ((1, 1), (2, 1), (4, 0), (0, 0)):
        reset_stub(prc)
        t("tick-exit-when-a-pass-exits-%d" % prc, want, maintain.tick(["acme/site"], out=io.StringIO()))
        n = maintain.health()["acme/site"]
        t("tick-notes-exit-%d-as-%s" % (prc, "ran" if prc in (0, 1) else "not run"), prc in (0, 1),
          "error" not in n and n.get("ran") == n.get("attempt"))

    def boom(*a, **k):
        raise RuntimeError("the pass blew up")
    saved, maintain.run = maintain.run, boom
    maintain.tick(["acme/site"], out=io.StringIO())
    maintain.run = saved
    t("tick-notes-a-crashed-pass", "RuntimeError: the pass blew up", maintain.health()["acme/site"].get("error"))

    reset_stub("slow3")
    os.remove(os.path.join(MD, "attempts.json"))
    saved = (maintain.PASS_MIN_S, maintain.RATE_TIMEOUT_S)
    maintain.PASS_MIN_S, maintain.RATE_TIMEOUT_S = 2, 1
    out = io.StringIO()
    t0 = time.time()
    rc = maintain.tick(["acme/site", "nostat/x"], out=out, budget=6)
    took = time.time() - t0
    t("tick-budget-is-enforced", True, took < 6 + 1.5)
    t("tick-budget-defers-the-rest", True, "nostat/x deferred to the next step" in out.getvalue())
    t("tick-budget-runs-the-first", 1, len(stub_lines("ARGS")))
    t("tick-budget-caps-the-pass-and-the-lock-wait", True, int(stub_lines("ARGS")[0].split()[
        stub_lines("ARGS")[0].split().index("--lock-wait") + 1]) <= 6)
    t("tick-rotation-puts-the-deferred-first", ["nostat/x", "acme/site"], maintain.rotation(["acme/site", "nostat/x"]))
    reset_stub("slow3")
    out = io.StringIO()
    maintain.tick(["acme/site", "nostat/x"], out=out, budget=6)
    t("tick-rotation-runs-the-starved-repository-next", True,
      "nostat/x: maintain" in out.getvalue() and "acme/site deferred" in out.getvalue())
    t("tick-rotation-alternates", ["acme/site", "nostat/x"], maintain.rotation(["acme/site", "nostat/x"]))
    t("tick-deferred-prunes-nothing", False, "pruned" in out.getvalue())
    reset_stub("slow20")
    out = io.StringIO()
    t0 = time.time()
    maintain.tick(["acme/site"], out=out, budget=6)
    took = time.time() - t0
    t("tick-a-pass-never-outlives-the-budget", (True, True), (took < 6 + 1.5, "killed" in out.getvalue()))

    # A slow GitHub (2 s a request): every call before the pass, the pass and
    # the pins' re-check all come out of the one deadline.
    engine._REPO_TOKENS.clear()
    for tg in list(maintain.pins()):
        p_ = maintain.pins()
        p_[tg]["verified"] = 0
        maintain._pins_put(p_)
    reset_stub(0)
    API_DELAY["s"] = 2
    out = io.StringIO()
    t0 = time.time()
    maintain.tick(["acme/site", "nostat/x", "acme/actions"], out=out, budget=8)
    took = time.time() - t0
    API_DELAY["s"] = 0
    t("tick-a-slow-github-keeps-the-deadline", True, took < 8 + 1.5)
    t("tick-a-slow-github-defers-not-refuses", True, "deferred to the next step" in out.getvalue())
    t("tick-a-slow-github-leaves-the-pins-for-the-next-step", (True, True),
      (all(not r.get("verified") for r in maintain.pins().values()),
       "no time left to re-check the ceremony tags' commits" in out.getvalue()))
    API_DELAY["s"] = 4
    for budget in (5, 12):
        engine._REPO_TOKENS.clear()
        t0 = time.time()
        maintain.tick(["acme/site"], out=io.StringIO(), budget=budget)
        took = time.time() - t0
        t("tick-a-slow-github-keeps-a-%ds-deadline" % budget, True, took < budget + 1.5)
    API_DELAY["s"] = 0
    p_ = maintain.pins()
    for tg in p_:
        p_[tg]["verified"] = int(time.time())
    maintain._pins_put(p_)
    # Too little left for a pass: the next repository is deferred before any
    # request is made for it.
    maintain.PASS_MIN_S = 4
    reset_stub("slow5")
    os.remove(os.path.join(MD, "attempts.json"))
    HITS.clear()
    out = io.StringIO()
    maintain.tick(["acme/site", "nostat/x"], out=out, budget=9)
    t("tick-defers-without-a-request-when-a-pass-could-not-start", (True, []),
      ("nostat/x deferred" in out.getvalue(), [h[1] for h in HITS if "/nostat/" in h[1]]))
    maintain.PASS_MIN_S, maintain.RATE_TIMEOUT_S = saved

    # The fetch lock is waited for within the deadline, and never for ever.
    shutil.rmtree(os.path.join(MD, "ceremony", SHA_B), ignore_errors=True)
    saved_wait = maintain.FETCH_LOCK_WAIT_S
    maintain.FETCH_LOCK_WAIT_S = 4
    with maintain._FetchLock():
        t0 = time.time()
        try:
            maintain.ensure_ceremony("0.9.1", deadline=time.time() + 1.5)
            kind = "ran"
        except Exception as e:                      # noqa: BLE001
            kind = type(e).__name__
        took = time.time() - t0
        t("fetch-lock-wait-ends-at-the-deadline", ("OutOfTime", True), (kind, took < 3))
        maintain.FETCH_LOCK_WAIT_S = 1
        t0 = time.time()
        err = raises(lambda: maintain.ensure_ceremony("0.9.1"), maintain.Refused)
        took = time.time() - t0
        t("fetch-lock-wait-is-bounded-without-a-deadline", (True, True), ("another process has held" in (err or ""), took < 3))
    maintain.FETCH_LOCK_WAIT_S = saved_wait

    reset_stub(0)
    with maintain._TickLock() as held_lock:
        out = io.StringIO()
        rc = maintain.tick(["acme/site"], out=out)
    t("tick-while-the-last-still-runs-is-skipped", (True, 0, []),
      (held_lock.held and "still running — skipped" in out.getvalue(), rc, stub_lines("ARGS")))

    # --- staggered full passes ---------------------------------------------------------------
    slots = {maintain.full_slot("acme/r%d" % i) for i in range(40)}
    t("full-slots-spread-repositories", True, len(slots) >= 8)
    slot = maintain.full_slot("acme/site")
    in_slot = 3600 * 1000 + slot * 300 + 10
    os.remove(os.path.join(MD, "full", "acme.site")) if os.path.exists(os.path.join(MD, "full", "acme.site")) else None
    t("full-due-in-its-own-slot", (True, False), (maintain.full_due("acme/site", in_slot),
                                                  maintain.full_due("acme/site", in_slot + 400)))
    with open(os.path.join(MD, "full", "acme.site") if os.path.isdir(os.path.join(MD, "full")) else os.devnull, "w") as f:
        f.write("%d\n" % (in_slot - 600))
    t("full-not-due-soon-after-the-last", False, maintain.full_due("acme/site", in_slot))
    reset_stub(0)
    maintain.run("acme/site", full=True)
    args = stub_lines("ARGS")[0].split()
    t("full-is-asked-with---full", True, "--full" in args)
    t("full-pass-recorded", True, maintain.last_full("acme/site") is not None
      and time.time() - maintain.last_full("acme/site") < 60)

    # --- the archive is data ------------------------------------------------------------------
    def evil_tar(names, top="heavy-duty-ceremony-abc1234", size=10):
        buf = io.BytesIO()
        with tarfile.open(fileobj=buf, mode="w:gz") as tar:
            for nm in names:
                ti = tarfile.TarInfo(nm)
                ti.size = size
                tar.addfile(ti, io.BytesIO(b"x" * size))
        return buf.getvalue()

    def members_of(data):
        with tarfile.open(fileobj=io.BytesIO(data), mode="r:gz") as tar:
            return maintain._safe_members(tar)

    t("archive-dotdot-inside-is-refused", True, "outside it" in raises(
        lambda: members_of(evil_tar(["top/../../etc/x"])), maintain.Refused))
    t("archive-dotdot-top-is-refused", True, "outside it" in raises(
        lambda: members_of(evil_tar(["../x"])), maintain.Refused))
    t("archive-absolute-is-refused", True, "outside it" in raises(
        lambda: members_of(evil_tar(["/etc/x"])), maintain.Refused))
    t("archive-two-tops-is-refused", True, "more than one top" in raises(
        lambda: members_of(evil_tar(["a/x", "b/y"])), maintain.Refused))
    saved_cap = maintain.MAX_TREE_BYTES
    maintain.MAX_TREE_BYTES = 15
    t("archive-size-cap-is-enforced", True, "larger than" in raises(
        lambda: members_of(evil_tar(["top/a", "top/b"])), maintain.Refused))
    maintain.MAX_TREE_BYTES = saved_cap
    t("archive-within-the-cap-passes", 2, len(members_of(evil_tar(["top/a", "top/b"]))[0]))

    # --- trust on first use: a moved tag is refused ---------------------------------------------
    shutil.rmtree(os.path.join(MD, "ceremony", SHA_B), ignore_errors=True)
    TARS["0.9.1"] = tarball("heavy-duty-ceremony-fff0000")
    t("archive-of-another-commit-is-refused", True, "not def5678" in raises(
        lambda: maintain.ensure_ceremony("0.9.1"), maintain.Refused))
    t("archive-mismatch-leaves-no-checkout", [], [n for n in os.listdir(os.path.join(MD, "ceremony"))
                                                  if n.startswith(("def5678", "fff0000", ".tmp-"))])
    TARS["0.9.1"] = tarball("heavy-duty-ceremony-def5678")
    maintain.ensure_ceremony("0.9.1")
    t("tofu-records-the-first-commit", SHA_B, maintain.pins()["0.9.1"]["sha"])
    shutil.rmtree(os.path.join(MD, "ceremony", SHA_B))
    COMMITS["0.9.1"] = "fff0000" + "2" * 33
    TARS["0.9.1"] = tarball("heavy-duty-ceremony-fff0000")
    err = raises(lambda: maintain.ensure_ceremony("0.9.1"), maintain.Refused)
    t("tofu-a-refetch-of-a-moved-tag-is-refused-loudly", True, "CEREMONY TAG MOVED" in err and "def5678" in err)
    t("tofu-a-moved-tag-stays-refused", True, "CEREMONY TAG MOVED" in raises(
        lambda: maintain.ensure_ceremony("0.9.1"), maintain.Refused))
    COMMITS["0.8.0"] = "abc9999" + "3" * 33
    p_ = maintain.pins()
    p_["0.8.0"]["verified"] = 0
    maintain._pins_put(p_)
    moved = maintain.verify_pins()
    t("tofu-verify-finds-a-cached-tag-moved", ["0.8.0"], [tg for tg, _m in moved])
    t("tofu-a-cached-moved-tag-is-refused-before-running", True, "CEREMONY TAG MOVED" in raises(
        lambda: maintain.run("acme/site"), maintain.Refused))
    t("tofu-verify-is-hourly", [], maintain.verify_pins())
    # The operator accepts the moved tag the documented way: its entry goes.
    TARS["0.8.0"] = tarball("heavy-duty-ceremony-abc9999")
    p_ = maintain.pins()
    p_.pop("0.8.0")
    maintain._pins_put(p_)
    HITS.clear()
    rec = maintain.run("acme/site")
    t("tofu-accepting-a-moved-tag-runs-again", 0, rec["exit"])
    t("tofu-accepting-a-moved-tag-refetches-it", ["/repos/heavy-duty/ceremony/tarball/" + COMMITS["0.8.0"]],
      [h[1] for h in HITS if "/tarball/" in h[1]])
    t("tofu-accepting-a-moved-tag-pins-the-new-commit", COMMITS["0.8.0"], maintain.pins()["0.8.0"]["sha"])
    t("tofu-accepting-a-moved-tag-runs-the-new-commit", COMMITS["0.8.0"],
      maintain._marker_sha(os.path.join(MD, "ceremony", COMMITS["0.8.0"], ".crew-complete")))
    t("tofu-the-old-commit-is-left-where-it-was", True,
      os.path.isfile(os.path.join(MD, "ceremony", SHA_A, ".crew-complete")))
    ino = os.stat(os.path.join(MD, "ceremony", COMMITS["0.8.0"], "bin", "ceremony-maintain")).st_ino
    p_ = maintain.pins()
    p_.pop("0.8.0")
    maintain._pins_put(p_)
    HITS.clear()
    maintain.ensure_ceremony("0.8.0")
    t("tofu-an-unpinned-checkout-of-the-same-commit-is-kept-and-pinned",
      (ino, COMMITS["0.8.0"], 0),
      (os.stat(os.path.join(MD, "ceremony", COMMITS["0.8.0"], "bin", "ceremony-maintain")).st_ino,
       maintain.pins()["0.8.0"]["sha"], len([h for h in HITS if "/tarball/" in h[1]])))

    # The pins are re-checked even when a repository is always refused, and
    # GitHub out of reach is said, never a crash that skips pruning.
    COMMITS["0.9.1"] = SHA_B
    p_ = maintain.pins()
    p_["0.9.1"] = {"sha": SHA_B, "verified": 0}
    p_["0.8.0"]["verified"] = 0
    maintain._pins_put(p_)
    COMMITS["0.9.1"] = "fff1111" + "4" * 33
    out = io.StringIO()
    rc = maintain.tick(["acme/old"], out=out)
    t("tofu-verify-runs-beside-a-refused-repository", (1, True),
      (rc, "CEREMONY TAG MOVED: 0.9.1" in out.getvalue()))
    saved_api = engine.API
    engine.API = "http://127.0.0.1:9"
    p_ = maintain.pins()
    p_["0.8.0"]["verified"] = 0
    maintain._pins_put(p_)
    t("verify-with-github-unreachable-moves-nothing", [], maintain.verify_pins())
    stale = os.path.join(MD, "ceremony", "0.6.0")
    os.makedirs(stale, exist_ok=True)
    open(os.path.join(stale, ".used"), "w").close()
    os.utime(os.path.join(stale, ".used"), (time.time() - 3 * 86400,) * 2)
    out = io.StringIO()
    rc = maintain.tick([], out=out)
    engine.API = saved_api
    t("tick-with-github-unreachable-still-prunes", (0, False, True),
      (rc, os.path.isdir(stale), "Traceback" not in out.getvalue()))
    p_ = maintain.pins()
    p_["0.8.0"]["verified"] = int(time.time())
    maintain._pins_put(p_)

    # --- two processes, one tag ---------------------------------------------------------------
    shutil.rmtree(os.path.join(MD, "ceremony", COMMITS["0.8.0"]))
    TAR_DELAY["s"] = 1.0
    HITS.clear()
    racer = os.path.join(TMP, "racer.py")
    with open(racer, "w") as f:
        f.write("import os, sys\nsys.path.insert(0, %r)\nfrom floor import maintain\n"
                "d = maintain.ensure_ceremony('0.8.0')\n"
                "print(os.stat(os.path.join(d, 'bin', 'ceremony-maintain')).st_ino)\n" % SERVER_DIR)
    ps = [subprocess.Popen([sys.executable, racer], stdout=subprocess.PIPE, text=True) for _ in range(2)]
    inos = [p.communicate(timeout=60)[0].strip() for p in ps]
    TAR_DELAY["s"] = 0
    final_ino = str(os.stat(os.path.join(MD, "ceremony", COMMITS["0.8.0"], "bin", "ceremony-maintain")).st_ino)
    t("two-processes-fetch-a-tag-once", 1, len([h for h in HITS if "/tarball/" in h[1]]))
    t("two-processes-share-one-checkout", [final_ino, final_ino], inos)
    t("a-complete-checkout-is-never-replaced", final_ino,
      str(os.stat(maintain.ensure_ceremony("0.8.0") + "/bin/ceremony-maintain").st_ino))

    # --- a tag that moves under a running pass -------------------------------------------------
    # A pass is running from the tag's commit when the operator accepts the
    # tag's move and a step re-points it: the pass keeps its own tree to the
    # end (an action run by path at a later step still runs, from the old
    # commit), and the new commit runs the next pass.
    was = maintain.pins()["0.8.0"]["sha"]
    reset_stub("late")
    for f_ in (STUB_LOG + ".started", STUB_LOG + ".go"):
        if os.path.exists(f_):
            os.remove(f_)
    box = {}
    th = threading.Thread(target=lambda: box.update(rec=maintain.run("acme/site")))
    th.start()
    for _ in range(200):
        if os.path.exists(STUB_LOG + ".started"):
            break
        time.sleep(0.05)
    newer = "abc7777" + "5" * 33
    COMMITS["0.8.0"] = newer
    TARS["0.8.0"] = tarball("heavy-duty-ceremony-abc7777")
    p_ = maintain.pins()
    p_.pop("0.8.0")
    maintain._pins_put(p_)
    moved_to = maintain.ensure_ceremony("0.8.0")
    pruned_now = maintain.prune({"0.8.0"})
    open(STUB_LOG + ".go", "w").close()
    th.join(30)
    last_out = open(os.path.join(MD, "last", "acme.site.repo.log")).read()
    t("moved-under-a-pass-the-pass-ran-from-its-own-commit", True,
      ("ROOT " + os.path.realpath(os.path.join(MD, "ceremony", was))) in open(STUB_LOG).read())
    t("moved-under-a-pass-the-pass-finishes", (0, True),
      (box["rec"]["exit"], ("driver-ok from heavy-duty-ceremony-" + was[:7]) in last_out))
    t("moved-under-a-pass-nothing-pruned-while-it-may-run", [], pruned_now)
    t("moved-under-a-pass-the-tag-points-at-the-new-commit", (os.path.realpath(os.path.join(MD, "ceremony", newer)), newer),
      (moved_to, maintain.pins()["0.8.0"]["sha"]))
    reset_stub("late")                      # .go is still there: it runs straight through
    rec = maintain.run("acme/site")
    t("moved-under-a-pass-the-next-pass-runs-the-new-commit", (0, [os.path.realpath(os.path.join(MD, "ceremony", newer))]),
      (rec["exit"], stub_lines("ROOT")))
    maintain.prune({"0.8.0"}, now=time.time() + maintain.SUPERSEDED_PRUNE_S + 60)
    t("moved-the-superseded-commit-is-pruned-after-any-pass-could-run", (False, True),
      (os.path.isdir(os.path.join(MD, "ceremony", was)), os.path.isdir(os.path.join(MD, "ceremony", newer))))
    t("superseded-prune-outlasts-the-longest-pass", True, maintain.SUPERSEDED_PRUNE_S > maintain.PASS_TIMEOUT_S)
    maintain.prune(set(), now=time.time() + maintain.SUPERSEDED_PRUNE_S + 60)
    t("prune-keeps-a-pinned-unused-commit-past-the-superseded-window", True,
      os.path.isdir(os.path.join(MD, "ceremony", newer)))
    a_day_on = time.time() + maintain.PRUNE_AFTER_S + 60
    maintain.prune({"0.8.0"}, now=a_day_on)
    t("prune-keeps-a-commit-a-read-repository-pins", True, os.path.isdir(os.path.join(MD, "ceremony", newer)))
    maintain.prune(set(), now=a_day_on)
    t("prune-drops-a-pinned-commit-no-read-repository-used-for-a-day", (False, newer),
      (os.path.isdir(os.path.join(MD, "ceremony", newer)), maintain.pins()["0.8.0"]["sha"]))
    p_ = maintain.pins()
    p_["0.8.0"] = {"first": 1}                # an entry with no commit: as good as none
    maintain._pins_put(p_)
    maintain.ensure_ceremony("0.8.0")
    t("an-entry-with-no-commit-is-pinned", newer, maintain.pins()["0.8.0"].get("sha"))
    legacy = os.path.join(MD, "ceremony", "0.8.0")
    os.makedirs(os.path.join(legacy, "bin"), exist_ok=True)
    open(os.path.join(legacy, ".used"), "w").close()
    t("an-old-by-tag-checkout-is-never-handed-out", os.path.realpath(os.path.join(MD, "ceremony", newer)),
      maintain.ensure_ceremony("0.8.0"))
    os.utime(os.path.join(legacy, ".used"), (time.time() - maintain.SUPERSEDED_PRUNE_S - 60,) * 2)
    t("an-old-by-tag-checkout-is-pruned", (True, False),
      ("0.8.0" in [n for n, _b in maintain.prune({"0.8.0"})], os.path.isdir(legacy)))

    # --- a download that drips -------------------------------------------------------------------
    # The socket timeout is per read; a server that sends a little at a time
    # must still not outlast the deadline.
    p_ = maintain.pins()
    p_.pop("0.9.1", None)
    maintain._pins_put(p_)
    COMMITS["0.9.1"] = SHA_B
    TARS["0.9.1"] = tarball("heavy-duty-ceremony-def5678")
    DRIP["s"] = 0.3
    t0 = time.time()
    try:
        maintain.ensure_ceremony("0.9.1", deadline=time.time() + 3)
        kind = "fetched"
    except Exception as e:                          # noqa: BLE001
        kind = type(e).__name__
    took = time.time() - t0
    t("a-dripping-download-ends-at-the-deadline", (True, True), (kind in ("OutOfTime", "Refused"), took < 3 + 1.5))
    t("a-dripping-download-leaves-no-checkout", False, os.path.isdir(os.path.join(MD, "ceremony", SHA_B)))
    # A drip, then a stall: the read that waits on the stall is held to what
    # is left of the deadline, not the whole of it again.
    DRIP["s"], DRIP["stall"] = 0.1, 30
    for budget in (4, None):
        if budget is None:
            # No deadline: the 120 s cap would make this test slow; the same
            # rule holds at any cap, so it is shortened for the test.
            orig_tl = maintain.time_left
            maintain.time_left = lambda d, cap=None, need=1.0: orig_tl(d, 4 if cap == 120 else cap, need)
        t0 = time.time()
        try:
            maintain.ensure_ceremony("0.9.1", deadline=None if budget is None else time.time() + budget)
            kind = "fetched"
        except Exception as e:                          # noqa: BLE001
            kind = type(e).__name__
        took = time.time() - t0
        if budget is None:
            maintain.time_left = orig_tl
        t("a-drip-then-stall-ends-at-the-%s" % ("deadline" if budget else "cap"), (True, True),
          (kind in ("OutOfTime", "Refused"), took < 4 + 1.5))
    DRIP["s"], DRIP["stall"] = 0, 0

    # --- yq: mikefarah v4 on the PATH, or no pass ----------------------------------------------
    maintain._YQ_OK.clear()
    t("yq-v4-passes", None, maintain.yq_check())
    t("yq-missing-is-refused-by-name", True, "needs mikefarah yq v4 for labels-scope" in (maintain.yq_check(NOYQ) or "")
      and "no yq on the PATH" in (maintain.yq_check(NOYQ) or ""))
    other = os.path.join(TMP, "pyyq")
    os.makedirs(other)
    with open(os.path.join(other, "yq"), "w") as f:
        f.write("#!/bin/sh\necho 'yq 3.4.1'\n")
    os.chmod(os.path.join(other, "yq"), 0o755)
    t("yq-the-python-one-is-refused", True, "found 'yq 3.4.1'" in (maintain.yq_check(other + ":" + SYS_PATH) or ""))
    v3 = os.path.join(TMP, "yq3")
    os.makedirs(v3)
    with open(os.path.join(v3, "yq"), "w") as f:
        f.write("#!/bin/sh\necho 'yq (https://github.com/mikefarah/yq/) version 3.4.1'\n")
    os.chmod(os.path.join(v3, "yq"), 0o755)
    t("yq-mikefarah-v3-is-refused", True, bool(maintain.yq_check(v3 + ":" + SYS_PATH)))
    os.environ["PATH"] = NOYQ
    reset_stub(0)
    err = raises(lambda: maintain.run("acme/site"), maintain.Refused)
    t("yq-missing-refuses-the-pass-and-runs-nothing", (True, []), ("mikefarah yq v4" in err, stub_lines("ARGS")))
    out = io.StringIO()
    maintain.tick(["acme/site"], out=out)
    t("yq-missing-is-said-on-the-tick", True, "acme/site: not maintained — the engine host needs mikefarah yq v4" in out.getvalue())
    os.environ["PATH"] = YQBIN + ":" + SYS_PATH

    # --- an outbox ask ---------------------------------------------------------------------
    t("ref-forms", [("pr", 12), ("pr", 12), ("issue", 7), ("pr", 3), (None, 9), (None, 9), None, None],
      [maintain.parse_ref(r) for r in ("pr/12", "pull/12", "issue/7", "pr:3", "#9", "9", "main", "pr/0")])
    ran = []
    gate = threading.Event()

    def fake(repo, kind, n):
        ran.append((repo, kind, n))
        gate.wait(10)
        return "ran"

    logs = []
    a = maintain.Asks(repos=lambda: ["acme/site"], run_item=fake, log=logs.append)
    t("ask-runs-the-named-item", True, a.from_message("b1", "test-ask", {"repo": "acme/site", "ref": "pr/12"}))
    time.sleep(0.2)
    a.from_message("b1", "test-ask", {"repo": "acme/site", "ref": "pr/12"})
    a.from_message("b1", "test-ask", {"repo": "acme/site", "ref": "pr/12"})
    gate.set()
    a.drain()
    t("ask-while-running-queues-once-more-and-collapses", [("acme/site", "pr", 12)] * 2, ran)
    t("ask-foreign-repository-is-not-run", False, a.from_message("b1", "test-ask", {"repo": "else/where", "ref": "pr/1"}))
    t("ask-foreign-is-said", True, any("not this fleet's" in m for m in logs))
    t("ask-without-an-item-is-not-a-pass", (False, False, False),
      (a.from_message("b1", "x", {"repo": "acme/site"}), a.from_message("b1", "x", {"repo": "acme/site", "ref": "main"}),
       a.from_message("b1", "x", ["not", "a", "dict"])))
    reset_stub(0)
    real = maintain.Asks(repos=lambda: ["acme/site"], log=logs.append)
    real.ask("acme/site", None, 7, "test")
    real.drain()
    args = stub_lines("ARGS")[0].split() if stub_lines("ARGS") else []
    t("ask-a-bare-number-is-resolved", "7", args[args.index("--issue") + 1] if "--issue" in args else None)
    t("ask-floor-reads-the-fleet-repo", ["acme/site"], maintain.fleet_repos())

    # --- the bus hands an accepted message over, once ---------------------------------------
    store.init()
    bus.register_type("test-ask", ["builder"], ("repo", "ref"))
    seen = []
    msg = json.dumps({"type": "test-ask", "repo": "acme/site", "ref": "pr/12"}).encode()
    bad = json.dumps({"type": "nope"}).encode()
    lines = "MSG m1 %s\nMSG m1 %s\nMSG m2 %s\n" % (base64.b64encode(msg).decode(), base64.b64encode(msg).decode(),
                                                    base64.b64encode(bad).decode())
    proc = subprocess.Popen(["bash", "-c", "printf '%s'; sleep 0.3" % lines.replace("%", "%%")],
                            stdin=subprocess.PIPE, stdout=subprocess.PIPE)

    def boom(box, mtype, m, mid):
        raise RuntimeError("a hook that fails")

    n = bus.serve_stream("b1", proc, roles_for=lambda b: ["builder"], deadline_s=5,
                         on_accept=[boom, lambda box, mtype, m, mid: seen.append((box, mtype, m.get("ref")))])
    proc.wait()
    t("bus-hook-runs-once-for-an-accepted-message", [("b1", "test-ask", "pr/12")], seen)
    t("bus-a-failing-hook-costs-nothing", 2, n)
    bus.TYPES.pop("test-ask", None)

    # --- the CLI doors ------------------------------------------------------------------------
    cli = [sys.executable, os.path.join(SERVER_DIR, "floor", "maintain.py")]
    reset_stub(0)
    p = subprocess.run(cli + ["pass", "acme/site", "--pr", "12"], capture_output=True, text=True)
    t("cli-pass", (0, True), (p.returncode, "acme/site: maintain full pr:12 (ceremony 0.8.0) ok" in p.stdout))
    p = subprocess.run(cli + ["tick", "acme/site", "acme/old"], capture_output=True, text=True)
    t("cli-tick-says-each", (1, True, True), (p.returncode, "acme/site: maintain" in p.stdout, "acme/old: not maintained" in p.stdout))
    p = subprocess.run(cli + ["pass", "acme/site", "--bogus"], capture_output=True, text=True)
    t("cli-bad-argument", (1, True), (p.returncode, "unknown argument" in p.stderr))
    p = subprocess.run(cli + ["prune"], capture_output=True, text=True)
    t("cli-prune-says-the-cache", (0, True), (p.returncode, "KB of cached ceremony" in p.stdout))
    eng = [sys.executable, os.path.join(SERVER_DIR, "floor", "engine.py")]
    p = subprocess.run(eng + ["set", APP_ID, "--installation", "acme=77"], input=PEM, capture_output=True, text=True)
    t("engine-cli-set-pins-an-installation", (0, {"acme": 77}), (p.returncode, engine.status()["installations"]))
    p = subprocess.run(eng + ["set", APP_ID, "--installation", "acme"], input=PEM, capture_output=True, text=True)
    t("engine-cli-bad-pin-is-refused", (1, True), (p.returncode, "OWNER=ID" in p.stderr))
    t("no-token-in-any-state-file", False, any(
        "ghs_" in open(os.path.join(r, f), errors="replace").read()
        for r, _d, fs in os.walk(MD) for f in fs if not f.endswith(".sh") and "ceremony" not in r))
finally:
    gh.shutdown()
    shutil.rmtree(TMP, ignore_errors=True)

print("maintain: passed %d, failed %d" % (passed, len(failures)))
sys.exit(1 if failures else 0)
