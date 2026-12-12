# shared — the fleet's duty engine, once

One implementation of the duty machinery all five boxes currently hand-roll,
parameterized by a per-bot config. The five `<bot>/scripts/` directories in
this repo remain as archives of what each box taught itself; this tree is
what a box actually deploys. The postmortem called the drift out directly:
*"five hand-applied duty.sh variants (different probes, prune placement,
prompt wording)"* — this is the convergence.

Crew itself is general: this tree is the shipped engine, while the selected
operator config directory owns fleet membership, participants, repository
scope, and doctrine paths. Agent profiles extend configuration; adding a role
changes the engine's duty lifecycle.

## Layout

```
shared/
  bin/tick.sh            the only cron target: lock + one evidence line per boundary
  bin/duty.sh            the engine: boot gate, then every duty the box's roles enable
  bin/submit-verdict.sh  one-shot verdict gate (sessions may not gh pr review directly)
  bin/post-once.sh       idempotent exact-body comment (the 🔎 announce, etc.)
  bin/notify.sh          operator merge queue over Telegram (fleet singleton, triage box)
  bin/crew-post.sh       `crew post`: an agent's one way to ask the host (the outbox bus)
  bin/crew-outbox-watch.sh  the box's half of the bus, run by the host over `box exec`
  lib/common.sh          the entry point: path constants, then every common/ module
  lib/common/*.sh        one module per subject: logging / conf / checkout / session
                         / breaker / ledger / identity
  lib/duty-*.sh          one module per duty family: attention / review / builder / triage
                         / hygiene / reaper
  lib/jq/*.jq            detection predicates as standalone, fixture-tested programs
  conf/fleet.defaults.conf shipped label vocabulary, wire marks and defaults
  conf/agents/<a>.conf   agent profile — the runtime: CLI command, auth probe, PATH
  conf/roles/<r>.conf    role profile — the work: session budgets, box resources
  ../cli/crew            fleet CLI on a box host: new/create-all → auth → hire/hire-all; up converges
  ../examples/           fallback roster, operator config and registry seeds
  prompts/*.txt          role prompts as versioned templates ({{VAR}} slots)
  test/run.sh            fixture tests (bash+jq only, no network) — run by ci-shell
  test/common/*.sh       one suite per lib/common/ module, at the mirrored path
  install.sh             deploy to ~/duty; identity comes from the box's fleet.roster row
  crontab.example        one line per box
  host-crontab.example   one line per HOST job: restart daily, and that alone
  docs/host-maintenance.md  the scheduled job, the deferred reset, the re-cut rule
```

**The suite tree mirrors the source tree, one suite per module at the same
relative path.** `lib/common/identity.sh` is covered by
`test/common/identity.sh`, and by that file alone. This is an invariant rather
than a description of today's seven modules: a module added under `lib/`
brings its mirrored suite with it in the same change, and registers it in
`test/lib.sh`'s `SUITES`. `test/common.sh` asserts all three directions, so a
module that arrives without its suite is a red check and not a coverage hole
discovered later (#507).

Why it is a rule and not a preference: a single suite per subsystem is what
serialises unrelated work. Twelve members of one release window edited
`lib/common.sh`, and splitting only the source would have moved that queue
into `test/common.sh` unchanged.

`test/common.sh` itself was split by subject in #922, at 11,000 lines, when
ShellCheck's analysis of it outgrew a CI runner: `rehearsal-legs`,
`rehearsal-notify`, `drill-install` (the drill's helpers), `host-engine` (the
installer and the engine's host side), `install-manifest` (the engine manifest),
`builder-flow` (the builder's jq predicates and flow) and `cli-host` (the host
CLI and the CI split). They share `test/round-fixtures.sh` and `test/install-shim.sh`; what is
left in `test/common.sh` is the setup's own guards and the layout invariant.

## Architecture in one paragraph

Cron fires `tick.sh` every 5 minutes; it takes a non-blocking flock and
guarantees exactly one evidence line per boundary (start / skipped / FAILED),
so silence means precisely "cron is dead". `duty.sh` re-execs from a private
snapshot (in-place edits can't corrupt a running tick), passes a once-per-boot
auth gate whose marker is written only when gh **and** the box CLI
authenticate (dead credentials re-check loudly every tick and alert the
operator once per boot), resolves its identity from the token, then runs each
enabled duty module. **All detection is plain bash against GitHub's object
APIs; the model is spawned only when a duty exists**, with a prompt rendered
from `prompts/`, under a `timeout`, with its output in its own file under
`logs/` and one structured `SESSION END kind=… rc=… dur=…` outcome line in
`duty.log`. The scripts never write to the board — detection here, judgment
in sessions — with one operator-ruled exception (the re-request auto-approve),
which goes through the same one-shot gate as every verdict.

### What a `SESSION END` line carries

The line is space-delimited `key=value` tokens and **new fields are appended,
never inserted**: readers match what they know and ignore the rest, so a
`duty.log` written by an older engine parses everywhere it is read today.

| field | what it says |
|---|---|
| `kind=` `key=` | which duty, and on what |
| `rc=` `dur=` `outcome=` | the exit status, the wall clock, and `ok` / `TIMEOUT` / `FAILED` / `TERMINAL` |
| `acted=` | whether the session did anything, per the agent profile's own hook |
| `reply_tail=` | the session's last line, base64 so it stays one token |
| `tier=` | the model tier the dispatch was bought at, `default` when unconfigured (#469) |
| `peak_rss=` | the largest `VmHWM` in the session's process tree, in KiB (#473) |

**An absent field is not a zero.** `peak_rss=` is omitted entirely where the
engine got no reading — a platform with no `VmHWM`, or a session that did not
outlive one measurement interval — because an aggregate that cannot separate
"nobody measured this" from "this session used no memory" would report the
fleet's quietest boxes as its cheapest. The reconstructed terminal the orphan
reconciler writes for a session that died with its box carries `peak_rss=-`
instead, the same convention it uses for `rc=` and `dur=`: a measurement that
was owed and lost, rather than one never taken.

**What the figure can miss, stated so nobody reads it as a ceiling.**
`VmHWM` is the kernel's own high-water mark and only ever rises, so a reading
of it is a peak the kernel recorded and never a sample of usage at the moment
of asking — a process that allocates 300 MiB and gives it back still reports
the 300. But the mark lives in the process's `mm`, which is torn down before
the process is reapable, so the figure is the largest peak among the processes
that were **alive at a read**. A descendant born and gone between two reads
takes its high-water mark with it. The long-running growth this line exists to
show — a session climbing until the OOM killer fires — is exactly what an
interval cannot lose; a sub-interval spike in a process that then exits is
what it can. `peak_rss=` is a floor under what the session used, not a ceiling
over it.

## The outbox bus

Agents ask the host by posting messages from inside their own box. The host
collects them, stores them and answers within seconds (#984). The design is
the maintainer doc's "The outbox bus" section. This is how it is built.

```
box                                       host (the floor, fleet-floor/server/floor/bus.py)
~/duty/bin/crew-post.sh <type> …
  → ~/duty/outbox/tmp/<id> → rename → outbox/new/<id>
~/duty/bin/crew-outbox-watch.sh   ◀── box exec <member> (one per member, restarted on exit)
  MSG <id> <b64>  ───────────────────▶  judge · append to events · owe a reply   (one transaction)
  outbox/new/<id> → cur/<id>      ◀────  ACK <id>
  inbox/tmp/<r> → rename → new/<r> ◀───  REPLY <r> <b64>
  REPLIED <r>     ───────────────────▶  bus_replies.delivered_at
```

- **Maildirs.** `~/duty/outbox/` and `~/duty/inbox/`, each with `tmp/`,
  `new/` and `cur/`. `install.sh` makes them at mint and on every upgrade,
  and the watcher makes them when it starts.
- **Posting.** `crew-post.sh <type> [--repo R] [--ref REF] [--body TEXT |
  --body-file F] [--set key=value]…` writes one JSON object (`id`, `type`,
  `posted_at`, plus the given fields) to `outbox/tmp/`, then renames it into
  `outbox/new/`. The rename is the delivery. The id is the file name, and the
  message never names its sender.
- **The sender** is the box whose stream the message came up. Fields such as
  `sender`, `from` or `box` stay in the stored payload and are never read.
- **Judging.** The engine's type registry (`TYPES` in `floor/bus.py`) lists,
  for each type, the roles that may send it and the fields it requires. An
  unknown type, a role that may not send it, a missing field, or a body that
  is not a JSON object is **rejected**. A rejected message is still stored and
  acked, and the box gets a reply in `inbox/new/<id>.reply` saying why. The
  registry holds two types, registered when the floor starts (#985):
  `rerun` (builders) and `merge-approved` (maintainers).
- **The event log** is the `events` table in the fleet's
  `store/fleet.sqlite`. The engine is its only writer. Triggers refuse every
  UPDATE and DELETE, so the log is append-only. A row is unique on
  `(kind, box, msg_id)`.
- **Nothing is lost, nothing is doubled.** Each watcher pass rescans
  `outbox/new/` from the top. That covers a message posted while the box
  slept, while no watcher ran, or while the host was down. It also covers a
  message the host stored but never acked. A message sent twice is stored
  once and acked again. The watcher waits on `inotifywait` when
  inotify-tools is installed, and polls every second when it is not.
- **Supervision.** Anything that ends a stream costs only that stream, never
  the member's collector, and the watcher is restarted with backoff (2 s up
  to 30 s). That includes the exec exiting, a store error, 15 s without a
  line (the watcher TICKs every 5 s), a box that stops reading for 15 s, or
  a line longer than a full message. A message whose content the judge cannot
  read, such as deeply nested JSON, is rejected and acked. It never kills
  the stream.
  At most 16 replies are in flight at once, each at most 2 KiB of encoded
  bytes (one guard for engine replies and rejections; a rejection clips its
  quoted type and reason to fit), and more are
  offered only as `REPLIED` comes back. A reply backlog therefore never
  wedges the stream against the box's own output. Each watcher locks its own
  output (`.watch.lock.<pid>`), so a leftover watcher can't hold up a new one.
  When the floor's ping tier sees a box come up, it pokes that box's
  collector, so a woken box is drained first.
- **Size.** A message is at most 64 KiB, and its id at most 121 characters.
  The cap is one fixed number in `crew-post.sh`, the watcher and the host,
  with no knob.
  The watcher reports a larger file as `BIG <id> <bytes>`. That message is
  rejected and stored without its payload, because the log keeps what lands
  in it forever.
- **Acting (#985).** An accepted message, the first time it is stored, is
  handed to the engine's accept hooks after its ack. One is wired today: a
  message whose `repo` and `ref` (`pr/N`, `issue/N`, `#N`) name an item of
  the fleet's registry runs that repository's pinned `ceremony-maintain` for
  the item at once (`fleet-floor/server/floor/maintain.py`;
  shared/docs/host-maintenance.md, "The boards the engine keeps"). A
  `rerun` ask (builders only: `repo`, `ref`, `head`, `run`) runs the pinned
  ceremony's `ci-rerun.sh` instead (`floor/rerun.py`), and its outcome comes
  back as `inbox/new/<id>.reply` (`wait-for.sh reply <id>` waits for it).
  A `merge-approved` (maintainers only: `repo`, `ref`, `head`) asks the
  pinned ceremony's merge gate and presses merge on its word
  (`floor/merge.py`); by default the gate merges nothing.
  Hooks get the message id as well. Asks not yet answered are re-queued
  from the event log when the floor starts. A hook's
  failure is logged and costs nothing else.
- **Off switch.** `CREW_BUS=0` in the floor's environment turns the
  collector off.

## One repo, one fleet

Each repository belongs to exactly one fleet: the `repos.txt` registries of
independently operated fleets must be disjoint. This is the boundary that lets
fleets use different crew pins and upgrade on different schedules without a
federation or cross-fleet lock.

The claim-race tie-break works only when every claimant runs a compatible
version of the protocol. If two fleets govern the same repository, their
builders can choose different winners, their reviewers can race verdicts, and
their triage identities can both mint work. `crew hire` and `crew up` therefore
inspect recent board activity for an actor outside the selected fleet and warn
about a possible overlap. The warning never edits either registry: deciding
which fleet keeps the repository is an operator action.

That detection is the first half of a decided two-stage plan. It **notices**
overlap today without a fleet identity or federation. Once crew#72 gives fleets
names, a repo-side marker file will name the owning fleet and crew will fail
closed on a mismatch; that second half **prevents** overlap. The marker is gated
on #72 alone, not on `.github/labels.conf` or crew#84.

## Duty order (FLEET.md)

attention → triage signals → review queue → resume → ci-red → build →
handoff → rebase → worktree hygiene → backlog hygiene (hourly, self-scheduling
inside the tick — same lock, so it can never race the triage sweep over shared
checkouts the way the old separate hygiene cron could) → reaper (daily, every
role, on its own stamp file inside the same lock: it deletes files a session
could otherwise still be writing).

ci-red runs before build: a failing check at the head of a PR you authored is
picked up before claiming another issue (crew#17 — ceremony#163 sat with
full-panel approvals, mergeable, stranded on an HTTP 429 in a job that never
ran the PR's code, because no wake covered a red head owing no round and
carrying no conflict).

## What was adopted, and from whom

Every load-bearing rule below was bought with a named incident. The per-bot
`knowledge.md` files tag most of them `[only-mine]` — until this tree, the
fleet's real protocol existed only inside five diverging scripts.

| Rule | Origin | Incident |
|---|---|---|
| One evidence line per tick boundary; `flock` sentinel exit 99 | claude-bot tick.sh | invisible flock skips on 4 boxes |
| Snapshot re-exec before running | claude-bot | lazy-read corruption 2026-07-22 |
| Boot gate: marker only on verified auth | all five (converged) | post-crash silent dead-creds risk |
| Object endpoints only; search only ADDS candidates | all five (converged) | cast#143, box#164, rig#112 (9 h) |
| `repos.txt` IS the scope; out-of-scope work is logged, never acted on | operator ruling 2026-07-25 | drill box wrote to production (#26) — the interlock could not bound an org-wide sweep |
| Never test for the string `null` through `gh --jq` — it prints NOTHING (real `jq` prints `null`) | drill 2026-07-25 | #29: the label check failed in BOTH states, present and absent |
| Under `set -e`, capture an expected-non-zero exit with `\|\| rc=$?`; branch with `if`, never trailing `[ … ] && cmd` | drill 2026-07-25 | #30/#25: exit 199 with total silence; install.sh exiting 1 after succeeding |
| A skipped phase is INCOMPLETE, never a pass | drill 2026-07-25 | rehearsal reported "All green" on boxes that never authenticated |
| ONE merged candidate set, deduped by (repo, PR) before acting | grok/kimi/claude | ceremony#32 double-announce |
| Verdict dedup: my latest review's SHA vs live head, via GraphQL | claude-bot | double reviews #26, #29 |
| One-shot gate immediately around the mutation, verify over exit code, one identical retry, never a third | codex/grok/kimi/claude (each re-derived it) | #26/#29/#39 double-verdicts |
| Submit pinned with `commit_id`, head-moved refusal | claude-bot + kimi's wishlist | ceremony#94, incubator#41 |
| `COMMENTED` never counts as a verdict | grok/kimi | REVIEWER.md |
| Re-request at unchanged head → auto-approve (via the gate) | kimi | ceremony#94 stale blocker, operator ruling 2026-07-23 |
| Convergence from `latestOpinionatedReviews`, never `reviewDecision` | claude-bot | ceremony#26/#39 (a day of silence) |
| Handoff refire guard reads the engine's own `🤝 handed off at head` line, never `state:needs-human` (the reconciler's to clear); UNKNOWN mergeable waits | claude-bot, #452, #535 | handoff refires; 135 label flips in 6h19m on crew#516; post-merge flap |
| Panel read from the PR repo's `labels.conf panel=`, never hardcoded | doctrine + codex's knowledge | rig#120 kimi-less panel |
| Resume before build; the lock makes resume sound | claude-bot / codex | crash-only recovery, 10 clean resumes |
| No `--force` except as the confirmed consequence of a successful preservation push | codex, amended by #168 | unpushed work on a disposable box is gone (#167); a bar nothing could satisfy left every dirty worktree stuck (#168) |
| Worktree cleanup requires *no OPEN PR* on the branch | fix of codex's `.[0]` probe | newer closed PR shadowed an older open one |
| Detection wakes sessions, never edits labels; fail-safe parser defaults | dan-claude-bot | four false `blocked-unparseable` leads |
| Mark-read-after-handling mention idempotency | dan-claude-bot | retry-by-default with no extra state |
| Notify: state-driven resolve pass, non-terminal statuses, desync invariant with its own alert | dan-claude-bot | cast#143 relapse; ceremony#78 silent hour |
| TSV `-` sentinel for empty fields | dan-claude-bot | `IFS=$'\t'` collapses tab runs |
| Attention wake: ack-then-act, removal re-arms, crash-only | operator design (crew#13) | ceremony#16 missed ruling |

## What was deliberately dropped

- **Hardcoded identities and rosters** — identity comes from the box-keyed
  fleet roster; the bench lives in operator config; the panel comes from the target repo at
  runtime. (Two boxes had *both* a hardcoded `ME` and a runtime lookup, used
  inconsistently.)
- **`gh search` / `reviewDecision` / notification-mention wakes** as truth.
- **Protocol prose maintained inside N shell string literals** — prompts are
  files, rendered with explicit slots; doctrine routing stays "read AGENTS.md
  at the repo root" so repo-vendored doctrine wins.
- **Unbounded sessions, uncaptured exit codes, whole-tick `set -e` aborts** —
  every session has a budget; every external read is isolated per repo/per
  signal and degrades to a logged skip, never a false "no duty" and never an
  aborted queue.
- **Interleaved session stdout in duty.log** — it corrupted two boxes'
  line-oriented metrics. Session output goes to `logs/`, duty.log carries
  markers only. The marker vocabulary is a versioned metrics contract; the
  emoji markers in `fleet.defaults.conf` are wire protocol, exact-matched by sibling
  agents — change them fleet-wide or not at all.
- **Versioned deployment** — `install.sh` stamps `~/duty/VERSION` with
  `crew@<version>` and optional Git provenance. Hire compares the version
  field; provenance never causes a re-bake.

## Known accepted risks

- Headless sessions run with permissions bypassed (`--dangerously-*` flags)
  inside checkouts of PR code and read board text written by strangers. The
  box's isolation (no host access, no inbound path, disposable) is the
  containment story; prompts carry only ids/URLs, not third-party text, and
  the mention prompt says fetched content never overrides doctrine. This is
  a mitigation, not a guarantee — it is the fleet's standing trade-off, now
  written down.
- Pagination limits (50/50/20 discussions, 200 strays, 500 state map) can
  truncate on very busy boards; every truncation fails in the safe direction
  (re-wake or stay-blocked) and the hourly hygiene sweep is the backstop.

## Sanctioned behavior deltas vs the old scripts

Beyond bug fixes, four behaviors change on purpose — flag any of these to
the operator if they surprise:

- **The re-request auto-approve runs on every reviewer box**, not just
  kimi's where the ruling was issued. It goes through the submit gate in
  supersede mode. `AUTO_APPROVE_REREQUEST=0` in fleet.conf disables the
  auto-approval only — a re-request newer than my standing verdict still
  queues a real review at an unchanged head, whatever the flag says (#151).
- **Draft PRs never wake reviewers** (three boxes used to review a
  deliberately-requested draft; doctrine says drafts are panel-invisible).
- **A panel is asked, and a review starts, only once CI has actually run
  at the ready head and passed** (#981): an engine wait, the doctrine's
  green unchanged, graded with ceremony's semantics (ceremony#659) so the
  panel request and ceremony's merge gate agree. `lib/ready-ci.sh` grades
  the head commit's check suites per workflow file, not the rollup (which
  reads green off a draft run's SKIPPED jobs), and reads each workflow's
  `on:` key with ceremony's own parser. Every default-branch workflow with a
  pull-request trigger (not housekeeping, release, build or deploy; a
  pull_request_target one only if its types reach a PR head) must report
  since the PR was marked ready; a workflow whose triggers cannot be read
  holds; one that did not (a paths
  filter) or that skipped every job holds, never expiring — unless a
  maintainer (`maintainer=` in labels.conf) labels the PR `ci:waived` after
  its head arrived, which waives a workflow that never reported over an
  otherwise green head, as ceremony's merge gate does. Only a
  repository with no PR CI at all reads as "no CI", 900 s after the box
  first saw the head ready (the reviewer: or the review request, if later),
  and is raised for a person (sentinel `no-pr-ci`). A tick that only waits
  on CI is not counted idle, for at most `READY_CI_HOLD_HOURS` (4) on one PR
  and head; past that it is raised (`ci-stuck`) and the request stays held.
  The alert stays in Needs you while the PR is open at that head, however
  long the box is stopped, until the PR closes or merges, its head or grade
  moves, or it is dismissed.
  Any red check holds; there is no by-hand request on a red head. The host
  wakes no reviewer for a draft, and re-wakes a builder or reviewer when its
  PR's CI grade changes. A builder never pushes to a ready PR: it returns it
  to draft first (`gh pr ready --undo`).
- **Ready issues with an assignee don't wake builders** (they're mid-claim
  or a board anomaly; anomalies get a NOTE log line for hygiene).
- **Gate exit codes are unified**: 0 = present (now or already), 1 = hard
  fail, 2 = head moved. Grok's old gate used 2 for "already present" and
  kimi's taught the session to retry on 1 — the shared prompts teach the
  new contract; the archived knowledge.md files describe the old one.

## Deploy / migrate

From the box host, `crew hire <box>` and `crew upgrade <box>` archive the
resolved `shared/` tree plus `VERSION`, stream it over `box exec`, and run the
staged installer. Boxes do not clone crew or reach its repository. A legacy
`~/crew` is moved aside on first contact and is never used as an engine source.

For a direct development install from a checkout, run `shared/install.sh`.
Then **replace** the crontab with the printed line(s) — every old
duty/tick/hygiene/notify line must be DELETED: the old engine's locks are
disjoint from this one's, so a surviving old cron line runs two engines in
parallel (install.sh moves the old entrypoints to `~/duty/legacy/` to
disarm exactly that, and prints any suspicious crontab lines it finds).
State (`repos.txt`, `notify-repos.txt`, logs, clones, `.notify-state`)
survives redeploys; `bin/lib/conf/prompts` are replaced atomically.
`.boot-id` is cleared so the first new tick re-runs the boot gate with the
new CLI probe. See `docs/single-role.md` for where this design goes next
(single-role boxes, box templates, gold snapshots).
