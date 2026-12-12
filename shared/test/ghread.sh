#!/usr/bin/env bash
# shared/test/ghread.sh — a member's gh reads answered by the engine (#1024
# PR 1), end to end with no box and no GitHub.
#
# The engine half (fleet-floor/server/floor/ghread.py: the typed operations,
# the scope, the member's own credential, how gh runs, the answer) is tested by
# fleet-floor/test/ghread.py; this suite runs it, then the box half:
# shared/bin/crew-gh.sh's parsing (a gh it knows becomes one typed operation
# for the engine; anything else runs the box's own gh), its place on PATH (load_conf, only with the switch on),
# and one read the whole way round — the REAL shim posts through the REAL
# crew-post.sh, the REAL watcher carries it, the REAL floor/bus.py collects it
# and hands it to ghread.py, which runs a stub gh and writes the answer back
# through a local stand-in for the box's door — and a bus rejection said at
# once, not after the wait.
#
# The graphql queries below are source text, `$` and all; the PATH a subshell
# sets is meant to stay in it.
# shellcheck disable=SC2016,SC2030,SC2031
# shellcheck source=shared/test/lib.sh
source "$(dirname "$0")/lib.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
unset CREW_CONFIG_DIR CREW_EXPECT_OPERATOR_CONFIG CREW_CREDENTIALS_DIR GH_TOKEN GITHUB_TOKEN
export XDG_CONFIG_HOME="$TMP/xdg-empty"
SHIM="$SHARED/bin/crew-gh.sh"

# --- the engine half ----------------------------------------------------------
if out="$(python3 "$ROOT/fleet-floor/test/ghread.py" 2>&1)"; then r=ok; else r=FAILED; printf '%s\n' "$out" | grep -v '^ok '; fi
t engine-suite ok "$r"
t engine-suite-ran-its-assertions 1 "$(grep -c '^ghread: passed [1-9][0-9]*, failed 0$' <<<"$out")"

# --- the shim's parsing: a gh it knows, as one typed operation ---------------------
parse() { (cd "$TMP" && bash "$SHIM" --parse "$@") 2>&1 || echo pass; }
t parse-pr-view '{"fields":["headRefOid"],"pr":"12","repo":"acme/app","op":"pr_view"}
jq: .headRefOid' "$(parse pr view 12 -R acme/app --json headRefOid -q .headRefOid)"
t parse-pr-list '{"author":"@me","state":"all","labels":["ready","x y"],"fields":["number"],"repo":"acme/app","op":"pr_list"}' \
  "$(parse pr list --repo=acme/app --author @me --state all -l ready --label "x y" --json number)"
t parse-issue-view '{"comments":true,"number":"3","repo":"acme/app","op":"issue_view"}' "$(parse issue view '#3' -R acme/app -c)"
t parse-run-view-log '{"mode":"log_failed","run":"9","repo":"acme/app","op":"run_view"}' "$(parse run view 9 --log-failed -R acme/app)"
t parse-api-get '{"query":{"state":"open","per_page":"100"},"op":"api_get","path":"repos/acme/app/pulls","paginate":true}' \
  "$(parse api "/repos/acme/app/pulls?state=open&per_page=100" --paginate)"
t parse-api-explicit-get '{"query":{"labels":"ready"},"op":"api_get","path":"repos/acme/app/issues"}' \
  "$(parse api -X GET repos/acme/app/issues -f labels=ready)"
t parse-api-user '{"op":"user"}
jq: .login' "$(parse api user --jq .login)"
t parse-api-graphql '{"op":"graphql_pr","repo":"acme/app","number":"3","query":"query{x}"}' \
  "$(parse api graphql -f 'query=query{x}' -f owner=acme -f name=app -F num=3)"
# Everything else is the box's own gh (refused from #1024's PR 3).
t parse-gql-other-variables pass "$(parse api graphql -f 'query=query($me:String!){x}' -f owner=a -f name=b -F num=1 -f me=x)"
t parse-gql-mutation-no-vars pass "$(parse api graphql -f 'query=mutation{x}')"
t parse-gql-file pass "$(parse api graphql -F query=@q.graphql -f owner=a -f name=b -F num=1)"
t parse-api-post pass "$(parse api repos/acme/app/issues/1/comments -X POST -f body=x)"
t parse-api-implicit-post pass "$(parse api repos/acme/app/issues/1/comments -f body=x)"
t parse-api-file-field pass "$(parse api -Fbody=@/etc/passwd repos/acme/app/issues/1/comments)"
t parse-api-get-file-field pass "$(parse api -X GET repos/acme/app/issues -F q=@/etc/passwd)"
t parse-api-delete-glued pass "$(parse api -iXDELETE repos/acme/app/git/refs/heads/main)"
t parse-api-patch pass "$(parse api --method=PATCH repos/acme/app/pulls/1 --input -)"
t parse-api-header pass "$(parse api -H 'Accept: x' repos/acme/app)"
t parse-api-not-repos pass "$(parse api "/issues?filter=assigned")"
t parse-api-encoded-query pass "$(parse api "repos/acme/app/issues?labels=a%20b")"
t parse-pr-create pass "$(parse pr create --draft --title x)"
t parse-pr-comment pass "$(parse pr comment 1 -b x)"
t parse-run-rerun pass "$(parse run rerun 9)"
t parse-auth pass "$(parse auth status)"
t parse-watch pass "$(parse pr checks 12 --watch)"
t parse-web pass "$(parse pr view 12 --web)"
t parse-template pass "$(parse pr view 12 --json title -t '{{.title}}')"
t parse-search-flag pass "$(parse pr list -S 'repo:other/secret')"
t parse-search pass "$(parse search prs --repo acme/app fix)"
t parse-url pass "$(parse pr view https://github.com/other/x/pull/1)"
t parse-unknown-flag pass "$(parse pr list --draft)"
t parse-two-positionals pass "$(parse issue view 3 4)"

# A pass-through runs the box's own gh, with the same arguments and status.
mkdir -p "$TMP/realbin"
printf '#!/usr/bin/env bash\nprintf "real gh:%%s\\n" "$*"\nexit 7\n' >"$TMP/realbin/gh"
chmod +x "$TMP/realbin/gh"
mkdir -p "$TMP/shimbin"
ln -s "$SHIM" "$TMP/shimbin/gh"
out="$(PATH="$TMP/shimbin:$TMP/realbin:$PATH" DUTY_DIR="$TMP/nowhere" gh pr create --title "a b")"; rc=$?
t passthrough-runs-real-gh "real gh:pr create --title a b" "$out"
t passthrough-keeps-status 7 "$rc"
t passthrough-posts-nothing absent "$([ -e "$TMP/nowhere/outbox" ] && echo present || echo absent)"

# --- its place on PATH: only with the switch on -------------------------------
shim_path() { # HOST_MIRROR → the PATH load_conf would leave, and the shim link
  (
    export DUTY_DIR="$TMP/duty-path"
    BIN_DIR="$SHARED/bin" HOST_MIRROR="$1" PATH=/usr/bin:/bin
    warn() { echo "WARN $*" >&2; }
    # shellcheck source=shared/lib/common/conf.sh
    source "$SHARED/lib/common/conf.sh"
    gh_shim_path
    printf '%s %s\n' "${PATH%%:*}" "$(readlink "$DUTY_DIR/.gh-shim/gh" 2>/dev/null || echo none)"
  )
}
t shim-on-first-on-path "$TMP/duty-path/.gh-shim $SHARED/bin/crew-gh.sh" "$(shim_path 1)"
t shim-off-not-on-path "/usr/bin none" "$(shim_path "")"
t load-conf-calls-shim 1 "$(awk '/^load_conf\(\) \{/,/^\}/' "$SHARED/lib/common/conf.sh" | grep -c '^  gh_shim_path$')"

# --- one read the whole way round ---------------------------------------------
CONF="$TMP/conf"
mkdir -p "$CONF/credentials/entries/gh--bot-one"
printf 'b1 claude builder creds=gh:bot-one\nr1 claude reviewer\n' >"$CONF/fleet.roster"
printf 'HOST_MIRROR=1\n' >"$CONF/fleet.conf"
printf 'acme/app\n' >"$CONF/repos.txt"
printf 'ghp_MEMBER' >"$CONF/credentials/entries/gh--bot-one/secret"
printf 'svc=gh\nlogin=bot-one\n' >"$CONF/credentials/entries/gh--bot-one/meta"
export CREW_CONFIG_DIR="$CONF" CREW_FLOOR_STORE="$TMP/fleet.sqlite" PYTHONPATH="$ROOT/fleet-floor/server"
export CREW_BUS_POLL_S=0.2 CREW_BUS_RESCAN_S=1
cat >"$TMP/gh-stub" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$TMP/gh-stub.log"
printf '{"headRefOid":"abc"}\n'
STUB
chmod +x "$TMP/gh-stub"
export CREW_GHREAD_GH="$TMP/gh-stub"
DUTY="$TMP/duty-b1"
mkdir -p "$DUTY/bin"
for f in crew-gh.sh crew-post.sh crew-outbox-watch.sh; do ln -s "$SHARED/bin/$f" "$DUTY/bin/$f"; done
cat >"$TMP/harness.py" <<'PY'
import os, sys, time
from floor import bus, ghread
tmp, until = sys.argv[1], sys.argv[2]
ghread.register()
ghread.deliver_command = lambda box, mid: ["env", "DUTY_DIR=%s/duty-%s" % (tmp, box), "bash", "-c",
                                           ghread.DELIVER_SCRIPT, mid]
b = bus.Bus(members=lambda: ["b1"],
            command=lambda box: ["env", "DUTY_DIR=%s/duty-%s" % (tmp, box), "bash",
                                 "%s/duty-%s/bin/crew-outbox-watch.sh" % (tmp, box)],
            roles_for=lambda box: ["builder"] if os.path.exists(tmp + "/role-builder") else ["nobody"],
            on_accept=[ghread.on_message]).start()
deadline = time.time() + 60
while time.time() < deadline and not os.path.exists(until):
    time.sleep(0.2)
b.stop()
PY
: >"$TMP/role-builder"
python3 "$TMP/harness.py" "$TMP" "$TMP/done" 2>"$TMP/harness.err" &
harness=$!
work="$TMP/checkout"
git init -q -b feat/12-x "$work"
git -C "$work" config crew.fork-upstream acme/app
git -C "$work" config crew.fork-repository bot-one/app
out="$(cd "$work" && PATH="$TMP/shimbin:$TMP/realbin:$PATH" DUTY_DIR="$DUTY" CREW_GH_WAIT_S=30 \
  gh pr view --json headRefOid 2>"$TMP/shim.err")"; rc=$?
t e2e-answer '{"headRefOid":"abc"}' "$out"
t e2e-status 0 "$rc"
t e2e-gh-ran-built "pr view --repo=acme/app --json=headRefOid -- bot-one:feat/12-x" "$(tail -n1 "$TMP/gh-stub.log" 2>/dev/null)"
t e2e-answer-consumed 0 "$(find "$DUTY/ghread" -mindepth 1 -maxdepth 1 2>/dev/null | n)"
# A --jq program runs in the box, on the host's raw JSON; gh on the host never
# sees one (#1027 review, finding 2: `--jq env` printed the host's token).
out="$(cd "$work" && PATH="$TMP/shimbin:$TMP/realbin:$PATH" DUTY_DIR="$DUTY" CREW_GH_WAIT_S=30 \
  gh pr view 12 --json headRefOid --jq .headRefOid 2>"$TMP/shim.err")"; rc=$?
t e2e-jq-applied-in-box "abc 0" "$out $rc"
t e2e-jq-never-on-host "pr view --repo=acme/app --json=headRefOid -- 12" "$(tail -n1 "$TMP/gh-stub.log" 2>/dev/null)"
out="$(cd "$work" && PATH="$TMP/shimbin:$TMP/realbin:$PATH" DUTY_DIR="$DUTY" CREW_GH_WAIT_S=30 \
  GH_TOKEN=box-side gh pr view 12 --json headRefOid --jq 'env.GH_TOKEN // "none"' 2>"$TMP/shim.err")"
t e2e-jq-env-is-the-box-s "box-side" "$out"
# The same read from a member the bus refuses: said at once, by the shim.
rm -f "$TMP/role-builder"
start="$(date +%s)"
out="$(cd "$work" && PATH="$TMP/shimbin:$TMP/realbin:$PATH" DUTY_DIR="$DUTY" CREW_GH_WAIT_S=30 \
  gh issue view 3 2>&1)"; rc=$?
t e2e-rejected-status 1 "$rc"
t e2e-rejected-says-why yes "$(grep -q 'the host refused this read: role nobody may not send' <<<"$out" && echo yes || echo "no: $out")"
t e2e-rejected-before-the-wait yes "$([ $(( $(date +%s) - start )) -lt 25 ] && echo yes || echo no)"
: >"$TMP/done"
wait "$harness"

suite_finish
