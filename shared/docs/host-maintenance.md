# Host maintenance — the three scheduled jobs (systemd timers), the host's own login, and the ordering rule

Every box carries a five-minute cron line for its own duty tick
(`shared/crontab.example`). Until now nothing on the **host** side had an
equivalent: `crew up`, `crew upgrade`, `crew restart` and `crew reset` were all
verbs somebody had to remember to run, and the consequence was measured — the
`2026-08-28` fleet sweep found `claude-builder` at 91% of its disk and
`grok-reviewer` with no session in nine days. Neither is a fault anything
reports, and both were found because a host crash prompted somebody to look.

The schedule is three **systemd timers** that `crew service setup` installs
(#822), each running its verb as the `crew` account. `shared/host-crontab.example`
remains as the reference for the same three lines. This is what they do, how to
read them afterwards, what is deliberately **not** scheduled, and the one rule
that keeps the reset useful.

## What is scheduled

| when | job | what it does |
|---|---|---|
| every 5 min | `crew tick` | reads each board once, starts members for their work, stops idle boxes (#759) |
| every 5 min, at :02, :07, … | `crew maintain` | each `driver=crew` repository's pinned ceremony-maintain, within a 4-minute deadline ([The boards the engine keeps](#the-boards-the-engine-keeps--drivercrew-985)) |
| daily, 04:10 | `crew restart --all` | drains and cycles every roster box that is running; a stopped or paused box is left as it is |
| Sunday, 05:10 | `crew reset --all` | every box back to its `armed` checkpoint, its memory drained first and written back under the duty lock (#761) |
| daily, 03:32 | `crew backup run` | as root, once backups are set up: the host's stores and config to the restic repository ([Backups](#backups-984)) |
| Sunday, 03:50 | `crew backup prune`, then `crew backup check` | as root: thins the snapshots to 7 daily, 4 weekly and 6 monthly, then checks the repository |

`sudo crew service setup` writes and starts them: `crew-tick.timer`,
`crew-maintain.timer`, `crew-restart.timer` and `crew-reset.timer`, each firing a oneshot
`crew-<job>.service` as the `crew` account. `Persistent=true` means a run the
host missed while it was down runs at the next boot (a missed Sunday reset is
not skipped for a week), `systemctl list-timers 'crew-*'` shows each one's last
and next run, and every run's output is in the journal (`journalctl -u
crew-tick`) as well as the host job log below. Exit 3 (a box skipped busy) and 4
(nothing to do) are reported outcomes, not unit failures. A crew server starts
with no fleets (#831): until the floor's New fleet makes one, each run says
`no fleet on this host yet — nothing to walk` and exits 4. The real-host drill is
operator-attended by construction and is not scheduled.

**The engine reads as a GitHub App (#864).** The tick reads every registered
board from the host, never through a box, as the engine's GitHub App: one per
host, given on the floor (Credentials → Engine: create one in two clicks
on GitHub, or paste an existing App's ID and key) or with `sudo crew
engine set <app-id> < key.pem`, and installed on the fleet's repositories. It
mints a one-hour installation token per owner and keeps it in memory only.
With no App, the tick reads with the `crew` account's own `gh` login, as
before. A repository whose owner the App is not installed on is named on every
tick. A host whose engine credential is dead or rate-limited says so on every tick and neither wakes nor
stops a box: the tick refuses to read blindness as a quiet fleet, so a dead
credential costs wakes, never a mid-session stop.

The daily cycle is also the fleet's only routine liveness signal.
`grok-reviewer` ran no session at all between `2026-08-19` and `2026-08-28`,
and nothing on the board or the floor reported it.

## Several fleets on one host (#814)

A host can carry more than one fleet definition: the operator's own at
`~/.config/crew` (the fleet `default`) and any number in the index,
`~/.config/crew/fleets/<id>/` (`crew init --fleet <id>`, or the floor's New
fleet). The schedule above stays three lines. Run with no fleet selected, each
of the three verbs **walks every fleet in turn**, each against its own roster
and store, each run taking the host maintenance lock itself, and prints
`== fleet <id>` before each. Its exit status is the worst of the fleets'.

- **`HOST_SCHEDULE=off`** in a fleet's `fleet.conf` keeps that fleet off the
  walk. It is named and skipped (`off the host schedule`), never ticked,
  cycled or reset by cron; `crew --fleet <id> tick` still runs it by hand. Set
  it on a fleet of boxes you work in interactively: an unhired box the host
  tick reads as idle is stopped after `IDLE_TICKS_BEFORE_STOP` ticks.
- **One host pass decides who starts** (#935): every fleet's tick writes its
  candidates, and after the last fleet the host ranks them all together
  against the host's memory budget — see *The host's scheduler* below. A
  fleet that sorts first no longer fills the host. `HOST_MAX_RUNNING` is the
  host's, in `host.conf`; a fleet's own setting stands in only while
  `host.conf` sets none, and the host pass says so.
- **A box belongs to exactly one fleet.** `crew up`, `crew hire` and the
  floor's roster save refuse a box another fleet's roster lists, from both
  sides, so no box is ticked, cycled or reset twice.
- **Floor jobs** (#815) take the same host maintenance lock while `up`,
  Create, `hire`, `upgrade` or `down` runs from the floor, so a scheduled run
  is skipped with `held by 'crew floor:<verb>'` rather than racing it, and a
  floor job is refused while a scheduled run holds the lock.

## The weekly reset — scheduled again since `0.1.4` (#761)

Three rules the reset keeps since the `0.1.4` review, each the host tick's
own rule applied to the one verb that could undo it:

- **A member the operator holds is left alone under `--all`** — stopped,
  paused or off duty (#898) — exactly as the daily restart leaves it: the
  restored disk's cron is live, and nothing but `crew start`, `crew resume`
  or `crew hire` lifts a hold. `crew reset <box>` by name restores it,
  writes its memory back, pauses its crontab again and stops it; a paused
  member's frozen session does not survive a restore, so it reads stopped.
- **The cap holds.** A box restored while `FLEET_MAX_RUNNING` other boxes
  are running goes back down once its memory is written; the host tick
  starts it when there is work for it. The stop waits (up to
  `CREW_RESET_SETTLE_BOOT_S`, 90 s) for the freshly booted guest to finish
  its boot, because a guest still starting its units can ignore the graceful
  stop, and a stop that does not take is retried once
  (`CREW_RESET_STOP_RETRY_S`, 15 s, later). If it still does not take, the
  restore has landed anyway: the box is left running and counted restored,
  and the host tick's idle rule stops it. A paused box whose stop fails twice
  is a failed reset, because the host tick never stops a paused box (#786).
- **The first tick waits for the memory.** `crew reset --cut` leaves
  `~/duty/.memory-pending` inside the checkpoint, so a box restored from it
  boots with the marker and `duty.sh` skips every tick (under its own lock)
  until the host's write-back lifts it in the same locked step that unpacks
  the archive. The box's own `*/5` cron can therefore never run a session
  with no ledgers ahead of the write-back, and the write-back never lands
  over what such a session wrote. The wait is bounded by
  `MEMORY_PENDING_GRACE_S` (1800 s, counted from the later of boot and the
  marker's own mtime — so the marker the cut touches into a long-running
  box for the snapshot's duration is never expired by that box's uptime):
  past it the box runs without its memory and says so once in `duty.log`.
  While the marker stands the probe names it, and from the moment the disk
  goes back until the write-back succeeds the store holds the member's memory
  itself (`store.py memory-hold`, which outlives the marker's grace and a
  failed write-back — `crew status` and every tick say a hold that stands,
  and a stopped held box's stored waits and cuts are not read): a full pull
  of the box (a retried reset's drain, the
  tick's stop, a floor poll) lands its duty.log and nothing else: the store's state files and ledgers are the truth, and
  neither the checkpoint's week-old copies nor their absence touches them.
  Continuation stubs are not written back — the transcripts they name went
  with the restore; the handoff note is the memory that crosses a reset. A write-back that
  fails is a failed reset (rc 1), said by name in the job log; a store that
  simply holds nothing for the box (its first reset) lifts the marker and
  is said as that. Checkpoints cut before `0.1.4` carry no marker: re-cut
  them once (`crew reset --cut <box>`) to get the guarantee.

`crew reset --all` is the second line, weekly on Sunday at 05:10. #678 had
deferred it to this window because a restore wiped two things nothing could
rebuild — `duty.log` and the engine's ledgers. The store (#758) now holds both:
a reset **drains the box to the store first** (and refuses a box whose drain
fails), restores the disk, starts the box, and **writes the member's memory
back** — every state file and ledger the store holds for it — before the first
tick, so the box makes no refusal it had already made. The paragraphs below
record what the deferral measured and remain true of the disk; the store is
what answers them.

The reset restores each roster box to its `armed` checkpoint, which is a
whole-VM snapshot restore with **no carve-out for `$DUTY_DIR`**. Most of what
lives under there survives being lost, and that was measured rather than
assumed — the `.seen-*` signal ledgers are cost-only and self-healing, mentions
are made idempotent GitHub-side by marking the thread read, and declines are
re-read from the board. Two things are not reconstructible:

- **`duty.log`.** The fleet's only record of its own sessions — every
  `SESSION END` line, with the `tier=`, token and `cost_usd=` fields #469 put
  on it — lives inside the wiped directory. A weekly restore leaves the fleet
  holding at most seven days of its own history, in the very release window
  that ships telemetry into that file.
- **The resume breaker, cleared with no push.** A lane is suppressed after
  three commitless dispatches at one head, and #314's invariant — written after
  the #311 flood — is that **only a push clears it**. A snapshot restore clears
  it anyway. Every correctly-suppressed lane would re-arm each Sunday and buy
  itself three more dispatches before it re-suppressed.

Neither side of that is wrong alone. The schedule is right about disk and
liveness; the breaker is right about floods. What nobody had written down is
that one of them is a durability assumption the other violates.

**What returns it: #328, the collector.** Once the evidence is durable off-box
a restore costs nothing that matters, and the weekly line comes back as part of
that flow rather than as a hand edit to the crontab.

### Both verbs, not one — the argument the return is made from

This reasoning is why the reset comes back rather than being written off, so it
is kept rather than deleted with the line. A reset that discards everything
looks like it subsumes a restart that discards very little. It does not, and
the two differ on both axes that matter (@danmt, `2026-08-29`):

- **Price.** The restart is cheap and reversible. The reset is heavy and, by
  the interlock below, refusable.
- **Period.** The restart clears what accumulates hour to hour — leaked
  `duty-snapshot.*`, week-old guest state — six days before the reset would.

Both halves still hold. The deferral does not dispute either one; it says the
reset's **period** currently collides with a durability assumption, and #328
removes the collision rather than the argument.

### What the deferral costs, and the reading to take before `0.1.4`

This is real and currently unowned, so it is stated rather than left to be
discovered. **The weekly reset had become the fleet's de-facto garbage
collector** — the daily restart clears `/tmp` and week-old guest state, and the
reset is what returned a box to a known size rather than merely to a smaller
one. Deferring it leaves that job to nothing.

**What this costs is narrower than it was a week ago, and the difference is
worth stating because the schedule was argued from the wider version.** The
detached review worktrees are **no longer part of it**: **#606** closed
`2026-09-02`, and `shared/bin/duty.sh` now calls
`reclaim_detached_review_worktrees` on every tick, above the boot gate. Clean
detached worktrees are removed; dirty ones are moved to `kept-<name>-<head>`
rather than left on the path the next review needs
(`shared/lib/duty-review.sh`). The reviewer box that carried `review-256/` plus
a second full copy of the tree, and the `2026-08-28` sweep that found
`claude-builder` at 91% of its disk, are **historical**: they are why the
schedule was written, and both predate that reclaimer. Read them as the
provenance of this file, not as a description of a box today.

**What no tick reclaims, and what a hand reset therefore still buys.** Two
residues, and both are deliberate rather than gaps:

- **`kept-*` preserved trees.** A dirty detached worktree is moved aside
  instead of removed, and a tree already named `kept-*` is never moved again.
  That is the point — it is somebody's uncommitted work — and it also means
  nothing on a schedule will ever reclaim it.
- **A build worktree the engine declined to force.** `_wt_release`
  (`shared/lib/duty-builder.sh`) removes a done branch's worktree, but where
  the clean removal refuses and the upstream record does not post, it keeps the
  worktree on purpose until the record lands. The work is safe; the disk is
  spent.

Both are bounded by how much unfinished work a box has actually left behind,
not by how long the box has been up — which is why this is a cost to **measure**
rather than one to predict from the calendar, and why the reading below is a
command rather than a schedule.

**The reading an operator should take between now and `0.1.4`, and it is a
command that already ships rather than a new habit.** A `--cut` reclaims first,
then measures each box's **root** filesystem, then **refuses** any box still
over `CREW_RESET_CUT_MAX_USED_PCT` (default `80`) — naming what is large on it,
biggest first, rather than only the percentage:

```
crew reset --cut --all
```

Run it after any `crew upgrade` (the ordering rule below already asks for that)
and read the refusals as the disk report. A refusal there is the early warning
this deferral costs you: it says a box crossed 80% and names what is holding
it. To look at one box directly, without cutting anything:

```
box exec <box> -- bash -lc 'df -Pk /'
```

If a box really has filled, the repair is a **hand** `crew reset <box>`. The
verb is unchanged and available, and the ordering rule below applies to it
exactly as it applied to Sunday's job. @danmt has accepted this cost with that
repair in reach; the fleet has run roughly a month without a reset.

## No `flock` and no redirect in the cron line

The line carries neither, and this is a charter rather than a preference. It is
`shared/crontab.example`'s rule, and that file did not invent it either — it
was written because **five hand-edited variants of the on-box line had
drifted**, and because a skipped tick that wrote nothing made a wedged bot
indistinguishable from a healthy quiet one.

So all the locking, all the logging and all the evidence lines live **inside
the verb**. What the cron line contains is the verb and its arguments. Nothing
about a host is allowed to live in a crontab entry, because a crontab entry is
the one file nobody diffs.

## Reading the evidence

Both verbs write to the host job log:

```
~/.local/state/crew/host-maintenance.log
```

(`$XDG_STATE_HOME/crew/…` when that is set; `CREW_HOST_STATE_DIR` moves the log
and the lock together, which is what a host running two fleet definitions
wants.)

The contract is `shared/bin/tick.sh`'s, adopted rather than reinvented — one
line per boundary, with the run's own per-box output in between:

```
<ts> restart run start
  claude-builder: restarted; /tmp filesystem free 812340 → 4210088 KiB (delta +3397748 KiB)
  grok-reviewer: SKIPPED busy — duty lock held for 12m
<ts> restart run end: some boxes SKIPPED busy (exit 3)
```

A run that did nothing writes those lines too. **Silence in this log at a
boundary therefore means exactly one thing: cron itself is dead.** That is the
property the on-box side already has, and it is the reason the log exists at
all rather than a redirect in the crontab.

### The exit status

A cron mail has nothing but the number to read:

| status | meaning |
|---|---|
| `0` | every selected box was acted on |
| `1` | a box **FAILED**, or was **REFUSED** — the per-box line says which, and names the repair |
| `2` | the invocation was rejected; nothing was attempted |
| `3` | no failure, but a box was **SKIPPED busy** — its duty lock was held |
| `4` | nothing was attempted: no box was selected, or another host job held the lock |

`3` is not a problem to fix. A box with a duty lock held is a box doing work,
and the job leaves it alone by design; the next night's run takes it.

### A skipped box, and a skipped run

These are different facts and the log keeps them apart.

- **A skipped box** (`3`) — that one box was busy. Named in the per-box line
  and again in the `skipped:` summary, never silently omitted.
- **A skipped run** (`4`) — the whole job did not start, because the other job
  held the host maintenance lock. The line names the holder and how long it has
  been running.

Both verbs share one non-blocking host lock, so a reset and the daily restart
can never overlap. That guarantee is the **lock's** and never the schedule's,
which is exactly why it survives this change: with only one job scheduled the
contention that remains is a hand-run `crew reset` landing on 04:10, and the
lock is taken on every invocation, including yours at the keyboard.

## The reset refuses, and that is the feature

This section is unchanged by the deferral. It describes the **verb**, which
still runs on demand — and it is also what has to stay true before the weekly
line can come back on `0.1.4`.

A restore to a checkpoint cut **before** the last `crew upgrade` is a silent
engine downgrade of the whole fleet, with nothing red anywhere — and on a
schedule it would be that every week, which is the shape `0.1.4` restores.
Every verb that installs an engine — `crew hire`, `crew up`, `crew upgrade` —
marks the checkpoint stale before installing, and the reset refuses any box
whose mark is set. An install of the release the checkpoint was cut at is not
an engine change and marks nothing (#797); a development tree (`-dev`) still
does, because its bytes can change under one version:

```
  claude-builder: REFUSED — its armed checkpoint was cut at crew@0.1.2 and the
  box was upgraded to crew@0.1.3 since; restoring it would silently downgrade
  the engine. Repair with: crew reset --cut claude-builder
```

**A refused box is a correct outcome of the reset, not a failure to be tuned
away.** There is no `--force` on this path and there must never be one;
there is no fallback to `bootstrapped` or `pristine`, which would return a
creds-free, unhired box; and nothing retries. The repair is a fresh checkpoint,
by hand, on a box you have looked at.

> ### The ordering rule
>
> **After any `crew upgrade`, re-cut before the next reset.**
>
> ```
> crew upgrade --all      # marks every armed checkpoint stale
> crew reset --cut --all  # takes fresh ones at the new engine
> ```
>
> Skip it and the next reset refuses every box it marked, exits `1`, and
> restores nothing — safely, loudly, and having done none of the reclaiming you
> wanted. The fleet is not damaged; it is simply not maintained until you
> re-cut.
>
> **The rule is unchanged by the deferral, only re-anchored.** It used to be
> read against Sunday's job, which named the deadline for you; now "the next
> reset" is the next one **you** run. Nothing schedules it, so nothing will
> remind you — which makes re-cutting part of the upgrade rather than a thing
> that happens before a deadline.

A cut has its own refusals for its own reasons — a box that is stopped, not
logged in, not hired, or still over `CREW_RESET_CUT_MAX_USED_PCT` of its disk
after the on-demand reaper has run. `crew help reset` has all of them. Re-cut
attended, read what it says, and repair what it names before you reset.

## Floor logins — one per person (#923)

`crew service setup` writes one shared floor login (`operator` and a generated
password in `/etc/crew/floor.env`). For more than one operator, give each a
login of their own:

```bash
crew operator add dan                         # a hidden prompt at a terminal, typed twice
printf '%s\n' "$PASSWORD" | crew operator add andres   # or the password on stdin
crew operator add andres --generate           # or one made for them, shown once
crew operator list
crew operator rm andres                       # their next request is refused
```

- **Where it lives:** `/var/lib/crew/floor-operators`, owned by the service
  account, mode 0600: one scrypt hash per login, never a password. Any member of
  the `crew` group runs these (the CLI re-runs as the account).
- **What changes on the floor:** once the file names a login, the shared
  password no longer opens it. Each person signs in as themselves, and the
  floor's journals name who acted. The file is re-read on change: no restart.
  With no login left, the shared login works again.
- **The network:** Basic auth sends the password with every request in the
  clear, so the floor stays on the tailnet (WireGuard encrypts it). Five failed
  sign-ins from one address within a minute hold it off for the rest of it.

## Credentials — set, never read (#765)

A member works on two logins: its GitHub identity (`gh`) and its agent's.
Both are SET from the host and never read back:

```bash
crew login builder-1 gh                     # a PAT on stdin (or typed, not echoed)
crew login builder-1 agent                  # the profile's first kind
crew login builder-1 agent api-key          # a named kind
crew login triage-1 agent credentials-json < ~/Downloads/.credentials.json
```

or the floor's **Credentials** overlay, which runs the same shell
(`shared/lib/host/credentials.sh`). The kinds are each agent profile's
`AGENT_CRED_KINDS`:

| agent | kinds |
|---|---|
| claude | `oauth-token` (from `claude setup-token`), `api-key`, `credentials-json` |
| codex | `api-key` (through `codex login --with-api-key`), `auth-json` |
| grok | `api-key`, `auth-json` |
| kimi | `credentials-json` |

- **Where the secret goes.** It travels as stdin into `box exec` and nowhere
  else: never argv, a log line, the journal, the reply or a file on the
  host.
- **Where it lands.** In the box it lands 0600 where the CLI reads it. An env
  kind goes into `~/.config/crew/credentials.env`, which `tick.sh` and every
  login shell source.
- **One kind at a time.** The kind set last is the one that stands: setting
  any kind removes the agent's other env kinds, so an old token never shadows
  a new login.
- **The reply.** It is the box's own verdict: the gh login it now answers as,
  or the profile's local reading of the agent (logged in, not logged in, or
  cannot be checked locally). A degraded box re-probes auth every tick, so it
  heals on the next one.
- **The journal.** `<config>/.credentials-journal.log` records who set which
  kind for which member, and the verdict. It never records the value.
- **The weekly reset.** It carries the live credential files across the
  restore, read off the running box after the drain and written back once
  the restored box answers, through the host's memory only. A box that was
  already stopped cannot be read, and the reset says the checkpoint's
  credentials came back.

## A session's pushes — the secrets gate (#1006)

Every session a member runs carries crew's git hooks: `run_session` sets
`core.hooksPath` through `GIT_CONFIG_COUNT`/`KEY`/`VALUE`, which outranks
every config file and reaches any `git` binary the session calls, to
`~/duty/.push-gate/hooks`. That directory and its files are read-only (0555)
plain files, never links, each calling `bin/push-gate.sh`. Every other hook
chains to the repository's own (its `core.hooksPath`, husky's say, or
`.git/hooks`).

- **Verified before every session and every duty tick.** A hook installer
  run inside a session (lefthook, `git lfs install`, simple-git-hooks, husky
  v4) writes into the hooks path and is refused there: its install fails
  inside a session, by design. Anything that changed the
  directory anyway is moved aside to `~/duty/.push-gate/displaced/<time>/`,
  kept and reported, and the hooks are laid down again. The tick warns and
  alerts. A session that finds the change is not launched (`SESSION SKIP …
  reason=push-gate`, `RUN_SESSION_RC=75`, alerted); the next one runs.
- **What a push is read for.** Before git sends anything, the pre-push hook
  reads every commit of every pushed ref that the target does not already
  hold, not only the tip: every added line against the `wip/` gate's token
  shapes (#993), and beside the diff the ref names, every commit's author,
  committer and message, every file name a commit touches, and each
  annotated tag's whole object down a chain of tags. A Git LFS pointer is
  blocked: git-lfs uploads its content outside the gate.
- **Content decides, not names.** A token in content refuses the push as a
  secret. A secret-shaped path (`.npmrc`, `*credentials*.sh`, a `*.pem`
  certificate) whose content holds no token passes, except the names that
  are a secret by convention, whose secret often has no token shape (a
  database password, a DER key): every `.env*` but `.env.example`,
  `.env.sample` and `.env.template`, as a file or as any directory on the
  path (`.env.d/app.conf`); `.netrc`, `.pgpass`, `.pypirc`,
  `.git-credentials`, `credentials.json`, `.kube/config`; `id_rsa`,
  `id_dsa`, `id_ecdsa`, `id_ed25519`, `*.key`, `*.p8`, `*.ppk`, `*.p12`,
  `*.pfx`, `*.jks`, `*.keystore`, `*.kdbx`. Those are `PUSH BLOCKED`, asking
  the session to confirm the file holds none. Names are read as git stores
  them, never as it quotes them, and binary content byte for byte. In a
  ref or file name the `sk-` shape needs a real key's length and mix, so
  `fix/sk-learn-compatibility-pin` passes; a refused ref name is fixed by
  pushing under another name.
- **What counts as already published.** The target's branches and tags, and
  the upstream's (`crew.fork-upstream`, fetched from
  `https://github.com/<owner>/<name>`, which a session's own
  `url.<base>.insteadOf` could still redirect), fetched fresh before every
  push into the gate's cache (`refs/crew-push-gate/cache/`, `--prune`, kept
  so the next push fetches only what is new; never published: a push of it,
  as source or target, `--mirror` included, is blocked). A fetch gets five
  minutes; outside a terminal it runs in a process group of its own, so a
  timeout kills its remote helper too. Everything reachable from them is
  subtracted, so upstream history is never read as the builder's. Local
  `refs/remotes/*` are never trusted. When that cannot be established (a
  fetch fails, or the commits to read reach a shallow clone's boundary) the
  push is refused as unknown, with advice that says so, never as a secret.
- **On a hit.** The push is refused, the tree and commits stay, and the
  session is told the path, never the secret. A `PUSH REFUSED check=…` line
  lands in `duty.log` (a name that is itself token-shaped is redacted), and
  the sentinel opens a `push-refused` finding (needs a human) that stays open
  until it is dismissed in Needs you; a refusal after that opens it again.
  Anything else that stops a push (a high-risk name with no token, LFS,
  unknown, the gate's own refs, a future check) is a `PUSH BLOCKED` line and
  opens no finding.
- **More checks.** The pre-push hook runs `PRE_PUSH_CHECKS` in order, each in
  its own subshell: rc 0 passes, any other rc stops the push as `PUSH
  BLOCKED`; stdout is why, then advice. Only the secrets check refuses as a
  secret.
- **The allow list is the operator's.** There is none in the repository,
  since a session could write one. A high-risk name that is not a secret
  (`.env.development`, `locales/*.key`) is let through by
  `PUSH_GATE_ALLOW_NAMES` in the fleet's `fleet.conf`: comma-separated globs
  over the repo-relative path (`*` crosses `/`, case ignored; a glob that
  matches every path, `*` or `**`, makes the gate ignore the whole list and
  say so). It lifts the name block only; the content is still read. The
  gate reads it from the box's conf, not from a variable the session sets;
  the conf's location follows `DUTY_DIR`/`HOME`, which a session can change
  (unenforceable, see #1024). The BLOCKED message names the key.
  A false refusal on content is fixed in the shared rules.
- **A session's git config changes nothing the gate reads.** Every scan pins
  the config that changes what log and diff print (`log.showRoot`, diff
  prefixes, `diff.relative`, colour, output encoding, mailmap, …) and reads
  through no replace ref, since a push sends the real objects. A repository
  with a grafts file is blocked as unknown. Commits are read as git stores
  them (every header, ident and the message), and one that declares a
  message encoding other than UTF-8 is blocked. A merge's names and LFS
  pointers count only where they differ from every parent.
- **A local bare remote loses its receive-side hooks.** A push to a
  repository on the box's own disk runs its `pre-receive`, `update` and
  `post-receive` from the gate's directory too, which has none.
- **What it does not stop.** The session has a shell, runs as the user that
  owns the hooks and the script, and holds its own GitHub token. `git push
  --no-verify`, `git -c core.hooksPath=…`, unsetting the environment, a
  `chmod`, an edit to the engine, `gh api` (the git data and contents
  endpoints), a comment, a gist, or any other network call get around it,
  and it can write or erase `duty.log` lines. The gate stops the accident, a
  hook installer and a plain `git push`. Moving every push to the host
  (crew#1024) is the enforcement.

## The credential pool — set once, carried by the system (#774)

`crew login` sets one member's credential. The **pool** sets a credential once
on the host, assigns it to members, and carries it to every box it is
assigned to. A crew of three on one Claude subscription is one
`claude setup-token` paste, and its rotation is one more:

```bash
crew creds add gh dan-claude-bot             # a PAT on stdin; the login it answers as is recorded
crew creds add agent max-1 claude            # the profile's first kind (oauth-token for claude)
crew creds assign builder-1 gh:dan-claude-bot,agent:max-1
crew creds assign reviewer-1 gh:reviewer-bot,agent:max-1
crew creds list                              # names, kinds, logins, who holds what — never a value
crew creds rotate agent:max-1                # the new value; every running member gets it now
crew creds unassign reviewer-1 agent:max-1
crew creds rm agent:max-1                    # refused while any member is assigned it
crew creds chat -1001234567890               # the fleet's Telegram group chat, set once
crew creds add tg alerts                     # a bot token on stdin; the bot it answers as is recorded
crew creds assign builder-1 tg:alerts        # any number of members may share one bot
```

- **Where it lives.** It lives under `<config>/credentials/`, mode 0700,
  with every file 0600.
  - Each entry keeps its value, plus a record: kind, agent, the gh login,
    when it was set, and a digest of the value.
  - Per member, the pool records which value it holds and its last verdict.
  - Nothing reads a value back: not the listing, the journal, the floor or
    any reply.
- **Assignment is a roster line's.** `crew creds assign` writes
  `creds=gh:<name>,agent:<name>` at the end of the member's line, keeping
  every other line as it was.
  - A member holds one gh entry and one agent entry, and assigning a new one
    of a kind replaces the old.
  - The floor's roster editor shows the assignment and keeps it through a
    save.
- **From the floor (#780).** The **Credentials** overlay manages the pool: it
  adds, rotates and removes entries, and assigns and clears them per member.
  - Every action is this same `crew creds`, run by the collector against its
    fleet definition with the value on stdin. So the rules below are checked
    in one place, and a refusal reaches the page in the CLI's own words.
  - The listing the overlay shows is `crew creds list --json`.
- **When it is carried.** A member gets its entries:
  - when it is hired;
  - when the host tick wakes it, if an entry changed while it slept;
  - after every `crew reset`, whatever the carry brought back;
  - at once, on every running member, when an entry is rotated.

  Each delivery goes through the same credentials shell as `crew login`, with
  the secret on stdin and the box's verdict recorded.
- **gh is per repository.** One gh entry may feed several members only while
  their repositories do not overlap.
  - A member's repositories are its `repos.d/<box>.txt` selection, or the
    fleet's `repos.txt` when it has none.
  - The engine keys claims, "my PRs" and the panel on the login, and GitHub
    refuses an author's own review. So two members answering as one login on
    one repository read each other's work as their own, and cannot review it.
  - The refusal names the other member and the repositories they share.
  - An agent entry may feed any number of members.
- **A shared login sees the fleet's demands (#794).** `attention` demands are
  fetched by assignee, so members on one login each see every member's. Each
  box is staged `~/duty/fleet-repos.txt`, the repositories the other members
  work (refreshed on every `crew hire` and `crew upgrade`). A demand there is
  logged as carried by the fleet and not alerted; only a demand no member
  carries reaches the chat, once per demand rather than once per update.
- **A refused entry is said once.** When the verdict on an entry is a refusal
  on some member, `crew creds list` names the entry once, lists every member
  it feeds, and says how to rotate it.
- **Telegram is a service too (#788).** A `tg:<name>` entry is a bot token,
  the operator channel a box alerts through (`~/.tg_bot_token` and
  `~/.tg_chat_id`, read by `shared/bin/notify.sh`).
  - The pool holds as many bots as you like. Each member is assigned one, and
    any number of members may share one, whatever their agent or
    repositories.
  - The **chat is the fleet's**, not the entry's: one group chat, set once
    with `crew creds chat <chat-id>` (digits, negative for a group) and
    delivered with whichever bot a member holds. It is not a secret, and
    lives beside the entries as `credentials/tg-chat`.
  - Changing the chat reaches every running bot holder at once; a stopped one
    gets it when it is next up. A bot assigned before the chat is set is
    refused at the box, by name, until it is.
  - `crew creds add` and `rotate` ask Telegram's `getMe` from the host and
    record the bot's username. The box asks `getMe` again for its verdict.
    The token reaches `curl` on its config (stdin), so it is never in a
    process listing.
  - The floor's pool section offers `tg` on Add, a telegram column on
    Assign, and the group chat field.
- **Another fleet definition.** `CREW_CREDENTIALS_DIR` points one at an
  existing pool. `crew creds push <box> --entries …` reaches a box no roster
  names. The drill uses both: `drill/rehearsal-all.sh --creds
  gh:<name>,agent:<name>[,tg:<name>]` logs its boxes in from your pool, after the
  creds-free rows have read them logged out, and never writes the pool. With a
  `tg` entry the notify leg reads a real channel; the round refuses it at the
  start if the pool has no group chat.

## The host tick — `crew tick` (#759)

A board the host cannot read holds every idle stop for that tick — a blind
tick must not read a dead board as a quiet fleet. A board unreadable for
`TICK_BLIND_TICKS` ticks running (3) is a repository the host cannot read at
all — renamed, private to this login, gone — and is set aside instead: said
on every tick, and no longer holding the fleet up. Fix the registry or the
host's login; the count clears on the first readable tick.

The host's cron runs `crew tick` every five minutes (`shared/host-crontab.example`).
A tick reads each registered board once — issues, pull requests, discussions —
and, for every roster member, compares the board to what that member last saw.
A member's box is started only when the board moved **and** the move names
work its roles own (a ready issue nobody holds for a builder, a review request
for a reviewer, anything at all for triage, an `attention` demand for anyone)
**and** the store's memory of that member does not already answer it: an item
its seen-ledgers hold at that timestamp, a lane whose breaker is tripped, a
lane whose session budget is spent. A running box's ledgers are read live off
the box for that veto (the store's copy is as old as its last drain or poll;
a box that does not answer leaves the store's copy as the answer), and the
labels are read by the names `fleet.conf` gives them. Each refusal is logged
by name (`veto <reason>:<why>`), so a wake that is missing is never silent.

A stopped member with work is a candidate: the host pass (below) starts it
when the host has room, or holds it, by name and reason, and it is
re-evaluated next tick. `FLEET_MAX_RUNNING` stays a ceiling per fleet. A running box that bought no
session for `IDLE_TICKS_BEFORE_STOP` consecutive ticks is drained to the store
(`crew drain`) and stopped. A started box is handed its reason in
`~/duty/.wake-reason` and ticked at once; every `SESSION END` that tick
writes carries it as `why=`.

A wake launches the box's own `tick.sh` in the background and returns at
once, so a wake that starts an hour-long build never holds the host's lock
across the next five-minute boundaries, the daily restart or the weekly
reset. Before an idle box is stopped its duty lock is probed: a box whose own
cron started a session since its idle counter was written is busy, and busy
is never stopped. Triage's coarse "the board moved" reason is set aside once
the box was woken for it `IDLE_TICKS_BEFORE_STOP` times and bought nothing.
A reason that names an item is set aside only by its item and timestamp: the
host remembers what it woke a member for (`<config>/store/wake/<box>.woken`),
and a reason it woke the member for at that very timestamp, which the member
then idled through to `IDLE_TICKS_BEFORE_STOP`, is `passed` — the builder's
own open PR with no round owed, a ready issue it cannot take while that PR
holds its slot. The item moving (a review posted) is a new reason, and so is
what it rested on changing: the PR turning conflicting or its checks red
(the board's PR row carries both; GitHub's `UNKNOWN` while it recomputes is
read as the PR's last definite state, and pending and green are one answer),
or the member's own PR merging or closing for a ready issue it passed on. A running
box's waits and due cuts are read live off the box, not from the store's
copy, and a reason a budget or a breaker vetoed leaves that board unmarked,
so it is read again once the lane opens even if nothing moves. A breaker tripped in the store's copy vetoes a
lane only while the box runs: a stopped box is started for the work and its
own gate — the one thing that can clear the breaker — decides.

## The boards the engine keeps — `driver=crew` (#985)

A repository whose `.github/labels.conf` says `driver=crew` hands its
bookkeeping and housekeeping to crew's engine: labels and the board, gated
reruns, merges under the repository's own policy, and the `release-label`
check run. Ceremony states the rules (`bin/ceremony-maintain`, ceremony
`0.8.0` and later); the engine runs them, on the host, as its GitHub App.

- **Every five minutes, on its own unit**: `crew-maintain.timer` fires
  `crew maintain` two minutes off the tick's grid, as its own oneshot, never
  inside the tick. Waking never waits on GitHub, the step never takes the
  host maintenance lock, and systemd never starts one while the last still
  runs. Each `driver=crew` repository of every scheduled fleet gets one
  `ceremony-maintain --repo` pass, resumed from the cursor the last pass
  printed: incremental, and full when there is no cursor or once an hour.
  The step has a **deadline of 4 minutes** from its start. Everything it
  does comes out of that deadline: the token, the settings, yq, the tag's
  commit, the archive, the fetch lock, and the cost reads. A pass starts only
  with 20 s left (after a reserve for the cost read), gets at most 3 minutes,
  and is killed at the deadline. Repositories run least recently attempted
  first, and one the deadline cut off goes first next time (`deferred to the
  next step, first in line`). The tags' commits are re-checked within the
  same deadline when 10 s are left, whatever the repositories did. Each
  repository's hourly full pass is asked for (`--full`) in its own
  five-minute slot of the hour, so they do not all land on one step. A fleet
  off the host schedule (`HOST_SCHEDULE=off`) is not maintained by the
  timer; `crew maintain --fleet <id>` still reaches it.
- **At once, for an outbox ask**: an accepted bus message whose `repo` and
  `ref` (`pr/N`, `issue/N`, or `#N`) name an item of this fleet's registry
  runs `--pr N` or `--issue N` from the floor within seconds. A repository
  outside the fleet's registry is not run.
- **Within a minute, for the release guard**: the floor looks at each
  `driver=crew` repository's open pull requests every 30 s
  (`CREW_MAINTAIN_WATCH_S`, `0` turns it off), one conditional request
  each (`floor/releaseguard.py`). An unchanged list costs no rate limit. A
  pull request whose head moved, whose `release` label came or went, that
  was retargeted, or that is new to the list gets its `--pr` pass at once,
  queued after any outbox ask, and the pass posts the `release-label`
  check run. A read GitHub refuses for a moment (a 5xx, a rate limit, a
  timeout) loses nothing: the next good list is compared with the last. So a release label
  taken off (or put on) never leaves a stale verdict standing until the
  next five-minute step. Other label changes wait for the step. Whether a
  repository is `driver=crew` is re-read every 5 minutes.
- **When the engine is down, the sentinel says so**: there is no automatic
  fallback and no heartbeat to GitHub. Each step notes, per fleet, that it
  ran and which repositories it was given, and, per repository it
  attempted, whether its pass ran (exit 0, or 1: a step failed but the
  board was walked) and, if not, why and how many attempts in a row
  (`maintain/health.json`). A `driver=crew` repository of a scheduled fleet
  opens the sentinel's critical **`engine-down`** finding when no pass has
  run on it for **20 minutes** (`CREW_MAINTAIN_DOWN_S`, 15 minutes, plus
  one step) **and** one of: its last **3 attempts** failed, however far
  apart (two lock-held exits never open it); **every attempt in its fleet**
  failed for those 20 minutes, 3 or more of them (an outage that slows the
  step so each repository is reached rarely still alerts in about 20
  minutes); or **no step of its fleet** has run for those 20 minutes. Each
  fleet's step is its own: a hand-run `crew maintain` for one fleet never
  stands in for another's. It alerts once through the fleet's
  `FLEET_FLOOR_ALERT_CHANNEL`, stands in Needs you, and clears (and alerts
  again) once a pass runs. That covers a refused or failing pass (no App,
  no token, GitHub unreachable, no `yq`, no or an old pin, a killed pass)
  and a step that stopped altogether (the timer stopped, a step hung, the
  App removed: the notes stop). Notes the file cannot give back open
  `engine-blind` and keep the open `engine-down` findings; the next step
  moves the file aside and starts afresh, judging again 20 minutes later.
  A repository no fleet's last step was given (out of the registry, or its
  fleet off the schedule) is not judged, and starts afresh when a step is
  given it again; a note unattempted for a week is dropped. A fleet that
  stopped stepping no longer speaks for its repositories through the
  fleet-wide rule, and its entry is dropped after a week. **The limit:** a
  repository the engine has never attempted has no note, so it cannot
  alert; a brand-new `driver=crew` repository the App is not installed on
  is refused before its driver is read. The safeguard is the dry run in
  Operator setup (step 4) before moving a repository. Its text names the two ways out: **dispatch the sweep** from
  the repository's Actions tab, or **set `driver=actions`** in its
  `labels.conf` to hand it back. A host that is down cannot alert from
  itself.
- **At once, for a builder's rerun ask**: a builder that judges a red run
  infrastructure and cannot rerun it itself posts its evidence comment
  (`🔁 rerun owed at head <full-sha>`), then `crew-post.sh rerun --repo R
  --ref pr/N --set head=<sha> --set run=<run id>`, and waits for the answer
  with `wait-for.sh reply <id>`. Only a member whose roles include `builder`
  may send it. The floor (`floor/rerun.py`) checks, in order:
  - the sender's GitHub login, from the host's credential pool only (a gh
    entry naming the box). What a box writes about itself is never read.
  - the repository is this fleet's and `driver=crew`, and the pull request
    is the sender's, still at the head named.
  - the named run: at that head, triggered by the pull request (`pull_request`
    or `pull_request_target`), a concluded `failure` on its first attempt,
    and not a shipping workflow: `release`, `deploy`, `publish`, `pages`,
    `housekeeping` or `ship` anywhere in its name or file name, or `cd` as a
    word, in any case. That refuses some innocent names too
    (`membership-tests`, `prerelease-lint`); such a run is rerun by hand.

  Then, under the repository's maintain lock, it reads the comments (every
  page). It refuses when a Bot or the App already posted
  `🔁 rerun started at head` for this head, or when the author's newest
  evidence does not name it. It works out the run ceremony's `pick_run`
  would choose and refuses unless that is the named run. Only then does it
  set `rerun-owed` (if the builder has not) and run the pinned ceremony's
  `actions/ci-rerun/ci-rerun.sh` as the App, with the sender's login as
  `ACTOR`. The script checks gates 1–4, reruns the failed jobs, removes the
  label and comments on the PR. A label the engine set is removed again
  whenever the script did not remove it. The builder's inbox gets
  `<id>.reply`: `started`, `refused` (with the gate, 1–4) or `error`. A run
  other than the named one is never answered `started`.

  **Limits**, read from the event log (`kind='rerun-outcome'`): a started
  rerun, or gate 4 (the run is past its first attempt), spends the head (one
  per head) and the pull request's day (3). Everything else the engine did
  work for (its own refusals, the retryable gates 2 and 3, errors) spends
  only the sender's hour (4 per box). So no builder can lock another's pull
  request out. A malformed or limited ask spends nothing. A floor restart
  re-queues every accepted ask not yet answered; one older than a day is
  answered `error`. Before the engine sets `rerun-owed` it logs that it is
  about to (`kind='rerun-label'`), so a label a crash left up is removed
  before the ask is answered after the restart. Reruns need the App's Actions write; without it the
  reply is `error` and names the refused API call.
- **At once, for the maintainer's merge approval**: the maintainer posts
  `crew-post.sh merge-approved --repo R --ref pr/N --set head=<full sha>`
  for the head it judged. Only a member whose roles include `maintainer`
  may send it. No crew role profile is called that yet (the maintainer role
  arrives with #986), so today nothing can. **By default it merges
  nothing:** the operator merges. The repository's `.github/labels.conf`
  hands the press to the maintainer with `maintainer_merge` (ordinary pull
  requests) and `maintainer_merge_release` (those labelled `release`), each
  `off` unless set to a merge method (`merge`, `squash`, `rebase`), and
  `maintainer=` names the maintainer's GitHub login. The floor
  (`floor/merge.py`) takes the sender's login from the host's credential
  pool and needs a `driver=crew` repository and the App's contents write.
  Under the repository's maintain lock it resolves the default branch to
  one commit, reads `labels.conf` and the ceremony pin at that commit, and
  runs that ceremony's `bin/ceremony-merge-gate` as the App on those
  bytes, which checks the sender, the
  setting, that the pull request is open, not a draft, at
  `state:needs-human` and still at the judged head. On `merge` the engine
  presses merge with the setting's method and the judged head as the merge
  API's `sha`, so a push in between fails the merge. Branch protection
  still applies. The maintainer's inbox gets `<id>.reply`: `merged`,
  `refused` (the gate's or GitHub's reason) or `error`. A merge queues the
  pull request's pass at once. 20 approvals per box per hour; asks not yet
  answered survive a floor restart.
- **Which ceremony**: the repository's own pin, the ref on its
  `uses: heavy-duty/ceremony/.github/workflows/release.yml@<tag>` line. A pin
  below `0.8.0`, or one that is not a release tag, is refused and named on
  every step (`ceremony pin 0.7.14 is older than 0.8.0`). Each tag is
  resolved to its commit, and that commit fetched once, without a token
  (ceremony is public), into a cached checkout **stored by commit**
  (`ceremony/<sha>/`), and reused. A pass runs from its commit's directory
  to its end: nothing renames or removes a checkout a pass may still be
  running from. A pinned commit no pass has used for a day is pruned by a
  step that read every repository; one no tag names any more, after an hour
  unused (longer than any pass). One fetch at a time across the timer's and
  the floor's processes. A by-tag checkout from before this layout is never
  used again and is pruned after an hour.
- **A tag is the commit it first named.** The first fetch records tag →
  commit in `maintain/ceremony/.pins.json` and checks that the archive is
  that commit; the tag is re-resolved hourly and on every re-fetch. A tag
  that now names another commit is refused on every pass with
  `CEREMONY TAG MOVED: …` (ceremony's code runs as the account that holds
  the App's key). Check the tag on heavy-duty/ceremony. To accept the new
  commit, delete the tag's entry from `.pins.json`: the next pass resolves
  the tag, fetches the commit it names now into its own directory, and pins
  it. A pass still running from the old commit finishes from it; that
  directory is pruned an hour after its last use. Archives are always
  fetched by the commit the tag resolved to, never by the tag's name, and a
  download is held to the step's deadline as a whole.
- **One pass per repository at a time**: every pass names the same lock
  file, so an outbox pass and the timer's pass never overlap. The timer's
  pass waits up to 60 s for it (never past the deadline) and then retries
  next step; an outbox pass waits ten minutes.

Each pass is one line in the step's output (`journalctl -u crew-maintain`)
and in the host job log, with its cost:

```text
  heavy-duty/crew: maintain incremental repo (ceremony 0.8.0) ok in 14.2s — API core 38, graphql 6
  heavy-duty/gig: not maintained — ceremony pin 0.7.14 is older than 0.8.0: ceremony-maintain ships at 0.8.0 — …
```

The API numbers are what the App's installation used across the pass, read
from `/rate_limit` (free). The installation's budget is shared with the board
reads, so a pass measured while the floor also reads is an upper bound.

Under the host state dir (`~/.local/state/crew`, or the service's
`/var/lib/crew/state`), `maintain/` holds:

| path | what |
| --- | --- |
| `passes.log` | one JSON line per pass: repository, scope, mode, ceremony tag and commit, exit, failed steps, seconds, API core and GraphQL used (rotated at 1 MB) |
| `last/<owner>.<name>.{repo,item}.log` | the whole output of the repository's last pass of each kind |
| `cursors/<owner>.<name>` | ceremony's opaque cursor; delete it to force the next pass full |
| `ceremony/<sha>/` | the cached checkout of each pinned commit (~4 MB each) |
| `ceremony/.pins.json` | tag → commit, recorded on first fetch; a `moved` entry is a refused tag |
| `attempts.json`, `full/` | the step's rotation order, and each repository's last full pass |
| `trees/<owner>.<name>/.github/labels.conf` | the default branch's labels.conf, re-read every pass: the only file ceremony-maintain reads from its tree |
| `locks/` | the per-repository lock |

By hand: `python3 <crew>/fleet-floor/server/floor/maintain.py pass
<owner/name> [--pr N | --issue N] [--full] [--dry-run]` runs one pass,
`… tick --dry-run <owner/name>...` says what a step would run, and `… prune`
drops unused tags. `crew maintain --dry-run` says it for every scheduled
fleet's repositories. `crew tick` runs no pass.

### Operator setup

The App is the engine's App above (Credentials → Engine, or `crew engine
set`); ceremony-maintain never runs as a person. Its private key stays on the
engine host (`maintain/`'s sibling `engine/app.pem`, 0600, never read back),
and its installation tokens are minted there, one per repository, kept in
memory until five minutes before they expire, and never written anywhere.

1. **Extend the App's permissions** on its settings page (Permissions &
   events), then accept them on each installation. The maintainer's token
   asks for: Issues, Pull requests and Checks — read and write; Contents
   and Actions — read at least (write for merges and reruns); Metadata —
   read; Commit statuses — read, if you can. A missing required grant
   refuses the pass and names it; a missing write on Contents or Actions, or
   no Commit statuses, runs the pass degraded and says what it cannot do on
   every line.
2. **Install the App** on every `driver=crew` repository. Ceremony's tags are
   fetched without a token, because heavy-duty/ceremony is public: the App
   need not be installed there for this.
3. **Give the engine the App** if it has none: `sudo crew engine set
   <app-id> < key.pem`. The installation is looked up per repository; to pin
   one, add `--installation <owner>=<id>` (the number in the installation's
   settings URL), once per owner.
4. **Check a repository** before moving it: `python3 …/maintain.py tick
   --dry-run <owner/name>` says whether it is `driver=crew`, which ceremony it
   pins, and whether the App can mint for it.
5. **Move the repository** to ceremony `0.8.0` and `driver=crew` (ceremony's
   docs, "Moving a repository to `driver=crew`"). The next step maintains it.

**A host set up before #985** has no `crew-maintain` unit: re-run `sudo crew
service setup` to write and start it. Until then,
`crew service check` reports it as drift, and no repository is maintained.

The engine needs `bash`, `gh`, `jq`, `flock`, `openssl` and **mikefarah's
`yq` v4** on the host, on the PATH the service runs with: ceremony's
labels-scope reads `.github/labeler.yml` with `yq -o=json` (the Python `yq`
of the same name will not do). Without it every pass is refused, by name
(`the engine host needs mikefarah yq v4 for labels-scope`), and `crew
service setup` warns.

## The host's scheduler and its policy (#934)

A host carries more members than it keeps awake. Who wakes is decided once
per tick for the whole host, by resources and by the work's priority, under
one policy file — never a count per fleet.

**The policy** is `host.conf` in the service's data dir, one per host. `crew
policy` shows every key, its value, where it came from (`default`, `file`, or
`invalid` — a value the key does not take, read as its default and said), and
the budget it yields; `crew policy set KEY=VALUE…` validates every pair before
it writes any. The floor's Host tab edits the same file through the same
command.

| Key | Default | |
| --- | --- | --- |
| `HOST_MEMORY_RESERVE` / `_PCT` | `2GiB` / `10` | the host's own; awake boxes share the rest |
| `HOST_CPU_RATIO_PCT` | `200` | CPUs shared in time, up to this |
| `HOST_DISK_RESERVE` | `20GiB` | kept free on the pool; `crew new` refuses a disk past it (`--force`) |
| `HOST_MAX_RUNNING` | none | an optional ceiling on awake boxes |
| `HOST_SHARES` | none | `<fleet>=<weight> …`, 1 each |
| `HOST_AGING_TICKS` | `6` | held ticks per priority step gained |
| `HOST_MIN_STAY_TICKS` | `2` | a started box is not stopped for room sooner |
| `HOST_LIMITED_RETRY_S` | `3600` | a LIMITED login with no reset named is tried this often |
| `PLANNER_AUTONOMY` | `propose` | the planner proposes (`propose`) or acts (`direct`) |
| `PLANNER_PLAN_HOUR` | `06` | the planner's daily pass, host time |
| `TRUSTED_MINTERS` | none | logins every triage treats as its own (the planner's) |
| `MECHANIC_AUTONOMY` | `propose` | the mechanic's remedies wait for approval, or ring 1 runs at once (`ring1`) |
| `FLEET_DAILY_TOKENS` | none | `<fleet>=<tokens> …`: a daily token ceiling per fleet |
| `DISK_WARN_PCT` | `75` | the storage pool's warn mark: the disk guard prunes snapshots (#993) |
| `DISK_CRITICAL_PCT` | `90` | its critical mark: nothing admitted, no snapshot cut, the operator told (#993) |
| `DISK_TRIM_HOURS` | `24` | running guests are trimmed this often; `0` is off (#993) |

**Admission.** A candidate starts when, with it awake, the memory limits of
every awake box — running or frozen, every fleet — fit the budget, CPUs fit the
ratio, and the ceilings hold. A box counts at the larger of what it carries and
what its line asks, so a pending resize counts before it lands. A member whose
login reads LIMITED (the floor's own reading, `store.py limited`) waits for
the reset its limit named, or with none named is tried once an hour.

**The ranking**, in order: the class of its reason (0 a person waits —
`attention`; 1 finishing started work — `wait`, `pr`, `review`, `release` and
the planner's reasons; 2 new work — `ready`, `triage`; 3 the board sweep), the
priority of the item behind it (`priority:p0`…`p3`, p2 when unlabelled; a pull
request by its own label or the issue it closes), lifted a step every
`HOST_AGING_TICKS` held; the fleet furthest under its share of the budget;
how long it has waited; roster and fleet order.

**Making room.** When the best candidate does not fit, idle boxes ranked
clearly below it — a class lower, or two priority steps — are drained and
stopped, lowest first, until it does. Never a box in a session, the planner's,
one started in the last `HOST_MIN_STAY_TICKS` ticks or woken this tick, or one
started by hand. The same, with no candidate, when the host is over its budget.

**The operator's Start** (`crew start`, the floor's Start, `up`, a restart that
applies a larger size) is never refused: it says where the host stands with
the box awake, and past the budget the next tick makes room.

The host pass prints `host: memory X of Y awake …` and one line per decision;
`$HOST_STATE_DIR/sched/last.json` keeps the last one, which `crew policy
--json` and the floor's Host tab (THE QUEUE) read.

## The planner (#938)

One member per host above the fleets: `crew planner init [--repo owner/repo]
[--agent a] [--name n] [--size s] [--login gh-login]` makes the reserved fleet
`planner` and its member (role `planner`), its own repository first in its
`repos.txt`. It reads every project fleet's repositories beside it (derived
at each tick and staged to its box as `planner-repos.txt`), and writes intent:
cross-repo plans in its repository, `Blocked by owner/repo#N` between their
children, priorities, the order of releases, and where escalated work belongs.
It never makes an issue ready, assigns, reviews, merges, cuts a release, or
touches a box, a credential or the policy.

- **Its wake:** `escalation#<repo>#<n>` (an issue labelled `cross-repo` in any
  fleet's repository — what a triage leaves for work in a repository its fleet
  does not own), `log#<repo>#<n>` (its own repository moving: a request, a
  proposal labelled `approved`), `plan#daily` (from `PLANNER_PLAN_HOUR`, once a
  day; Mondays write the weekly digest), and Messages from the floor.
- **Its slot:** admitted first, never stopped for room or idleness, its memory
  off the budget before the fleets'.
- **Proposals:** with `PLANNER_AUTONOMY=propose` a plan, a child in another
  repository or a priority move of more than one step is an issue in its
  repository labelled `proposal`; the operator approves it (`approved`, on
  GitHub or the floor's dock), and its next wake carries it out. Every call it
  makes leaves a `decision` issue: what, why, what it read.
- **Trusted:** `--login` adds its login to `TRUSTED_MINTERS`, staged to every
  fleet's boxes, so triage brings its issues to the contract.

## The sentinel, the mechanic, and what needs you (#941–#944)

The planner's two siblings, chairs like it (`crew sentinel init`, `crew
mechanic init`; `shared/docs/roles.md` has the whole cast). After every host
pass the tick runs the sentinel's **instruments** (`fleet-floor/server/floor/
sentinel.py`): eleven detectors over every fleet's store, the scheduler,
the backups and the engine's maintain notes, no session. A finding opens once, alerts once through the fleet's
`FLEET_FLOOR_ALERT_CHANNEL`, and clears once; `crew sentinel` lists what is
open. A new finding wakes the **sentinel** chair, which is staged the finding's
evidence and writes a read-only **diagnosis**; one labelled `needs-action`
wakes the **mechanic**, which reads that diagnosis alone and answers with one
`crew-action:` line. **The host runs it** (`remedy_pass`, after the
sentinel): only `hold`, `restart`, `restage` or `drain`, only on a box a
project fleet lists, once the issue is `approved` — or at once under
`MECHANIC_AUTONOMY=ring1` — and it comments the outcome and closes the issue.

**Needs you** gathers what waits on the operator — planner proposals, mechanic
remedies, findings that need a person — at the top of every fleet's dock, with
Approve and Dismiss.

**Spend.** `crew usage --json` reads every fleet's store: 24 h and 7 d by
fleet, member, role and account, tokens by class, cost by the rate card, each
account's limit history. The floor shows it on the Host tab; the planner's
weekly digest carries it. `FLEET_DAILY_TOKENS="<fleet>=<tokens> …"` in
`host.conf`, off by default, holds a fleet's candidates once its last 24 h pass
the ceiling, never an `attention`.

**Pressure.** Every host pass is kept in `$HOST_STATE_DIR/sched/history.sqlite`
(30 days). `crew pressure [--hours n]` says how much the host's limits slowed
the work — box-hours held by cause, time to wake by class, awake and idle
memory against the budget, stops for room, boot time — and each login's
headroom against the week it last hit its limit. `crew flow` reads merged PRs
in 7 days through the engine's App: lead time from `ready`, review rounds, CI
wait, cost per merged PR. The Host tab's Pressure panel draws both. Memory
held most of the time means the budget is the bottleneck (a larger host or a
smaller reserve); `caps` means `HOST_MAX_RUNNING` or a fleet's
`FLEET_MAX_RUNNING`; `login limited` means an account, not the host.

### A member's intent (#898)

What the operator wants of a member is its **intent**, one file per member
under `<config>/store/intent/`, and the host tick obeys it: it never starts
a member that is not on duty, so a stop the operator chose is never read as
the tick's own sleep (asleep).

| verb | intent | what happens |
| --- | --- | --- |
| `crew stop <box> [--force]` | stopped | Held off, keeping its claims. It finishes the run it is in (`stopping`), then the tick drains and stops it; `--force` ends the session now. Only `crew start` lifts it. |
| `crew start <box>` | on duty | The box comes up with its crontab live, owed login removals and rotated pool entries applied, and its fleet definition re-staged. No session is started: the tick wakes it when its board has work. |
| `crew pause <box>` | paused | The running box is frozen in place (`incus pause`). `crew resume <box>` continues the same session, however long from now. A frozen box keeps its memory, so it counts against `FLEET_MAX_RUNNING`; a freeze does not survive a host restart, and the member then reads stopped and says so. |
| `crew unhire <box> [--logout]` | off duty | Its claims go back to the board (an issue whose work is already its pull request is kept and named), its cron is disarmed, its box is drained, stopped and kept. `--logout` also removes its logins. `crew hire <box>` puts it back on duty. A member on duty is not removed from the roster on the floor: Unhire first. |
| `crew logout <box> gh\|agent\|tg` | — | The login is deleted from the box and its pool entry unassigned. The tick does not wake a member with no gh or agent login; setting one again (`crew login`, the pool) lifts it. A box that is off gets the removal at its next start. |

The floor's Stop (with a "Force stop" checkbox), Start, Pause/Resume, Unhire
and a pool service set to *none* run these same verbs, so the console and the
CLI hold a member the same way. `crew status` and the floor lead with the
hold's own sentence. A member paused before #898 (the old
`<config>/store/paused/<box>` marker, which held it off) reads as stopped;
`crew resume` on it lifts it as `crew start` does. `crew up` and `crew
hire-all` leave every held member alone. `crew tick --dry-run` prints every
decision and changes nothing.

## The disk guard (#993)

A stopped box keeps its whole disk, and a full btrfs pool takes every box on
the host down with it. #993 keeps two problems apart (D14). **Box rules** (A)
are one box's own disk: its cap, cleanup inside it, reset, and trim, which is
how space a box frees reaches the pool. **Host rules** (B) are the pool's
capacity, climbed as a ladder from the step that loses nothing: B1 reclaim
what nobody needs, B2 deep sleep, B3 run less, B4 tell the operator.

Every host pass reads the pool (`incus storage info`) against two marks in the
policy:

| Level | At | What the guard does |
| --- | --- | --- |
| warn | `DISK_WARN_PCT`, 75% | **B1, host reclaim:** deletes each member's snapshots outside the keep list (`armed`, `bootstrapped`, `pristine` and every `gold-*`). This is the host taking back pool space, not a cleanup inside the box. The sentinel opens `disk-warn` |
| critical | `DISK_CRITICAL_PCT`, 90% | **B3, run less:** the host pass admits nothing and makes no room (every candidate is held, `disk:`); `crew reset --cut` and `crew gold` refuse; `crew new`, `crew create-all` and `crew up` create no box; `crew up`, `crew start`, `crew resume`, `crew restart` and `crew upgrade` start no stopped box, nor do the floor's Restart and wake (a running one is left running; `crew up` and `create-all` hold that box and go on with the rest). Two verbs start a stopped box at critical **on purpose**, because they help recovery: `crew reset` (a restore only shrinks a disk) and `crew unhire` (it starts the box to hand its claims back, then stops it). **B4, tell the operator:** the sentinel opens `disk-critical`, which alerts and lands in Needs you |

B1 here deletes snapshots only. Orphaned volumes and unused cached images are
itemized by `pool-holders.sh` (below) and left for the operator to delete,
because finding them needs root.

**B2, deep sleep (D8).** A member idle past `DEEP_SLEEP_AFTER` (7 days; a
roster line's `sleep=<n>d` or `sleep=<n>h` overrides it, and `sleep=never`,
`sleep=0` or `DEEP_SLEEP_AFTER=0` turns it off for that member, warn-ahead
sleeps included) is put into cold storage on every pass, at any level. The
sleep puts the disk back to the checkpoint, so **nothing may live only on
that disk first**:

1. **Its memory and its work are somewhere else.** A drain counts the work
   held nowhere else: in every worktree under `~/duty/trees` and clone under
   `~/duty/work`, uncommitted or untracked changes, a git operation in
   progress, a HEAD (on a branch or detached) with commits no remote ref has;
   and in each repository, every stash entry and every local branch checked
   out nowhere with commits no remote has (uncommitted work whose capture a
   `wip/` ref holds does not count, but only once `git ls-remote` confirms
   the remote still has that commit; offline, it counts). A drain
   right before a stop also takes the box's duty lock (or reuses a hold
   already standing) and keeps it until the stop ends the guest, so no duty
   starts between the count and the stop; any failure to stop lets it go. If
   the box's last stop was one crew made right after such a drain that
   counted nothing, within 300s of the drain's start (the hold lasts a
   minute longer), and the box has not started since (incus's
   `last_used_at`), the store already has everything. Otherwise
   (`crew down --force`, a host reboot, a crashed guest, a drain that counted
   work), the box is **started** first. In the guest, every piece of that
   work is pushed to a `wip/` ref, never forced, and recorded in
   `~/duty/.sleep-preserved`. The preservation takes the duty lock and hands
   it on, unbroken, to the drain and the stop: from the first tree read to
   the stop no duty runs, and the drain must count nothing left. That start is not asked of the disk guard: it grows nothing, and
   it is the way to the sleep that frees the disk. It is weighed against the
   memory budget like any admission, though, and a host short of the room
   skips the member this pass. If any step fails (a push, a secret, the
   drain, work the drain still counts, a merge or rebase in progress in some
   tree), the member is **not** slept, and the reason is said. A duty that
   took the lock before the hold is a skip, not a failure: it is tried again
   next pass. A failed member is not tried again for `DEEP_SLEEP_RETRY_AFTER` (24h), so a box that always fails
   is neither booted every pass nor first in line every pass. The failure
   does not count against the pass's cap, and the sentinel shows it as a
   `sleep-failed` finding until a sleep of it lands.

   **What is never preserved:**
   - **Secrets.** A `wip/` ref goes to the bot's remote, often a public fork.
     Every push is read first, for new secret-shaped paths (`.env*` other
     than `.env.example`, `.env.sample` and `.env.template`; `.npmrc`,
     `.netrc`, `.pypirc`, `.yarnrc.yml`, `.pgpass`, `*.tfvars`; keys,
     certificates and keystores; `*credentials*`; anything under `.ssh/`,
     `.aws/` or `.config/gh/`; `.docker/config.json`, `.kube/config`) and for
     token-shaped added lines (GitHub, npm, Anthropic, OpenAI-style, Stripe,
     Google, GitLab, Slack tokens and webhooks, AWS keys and secrets, npm and
     docker auth values, private key blocks), commit messages included.
     Binary files, files a `.gitattributes` marks `-diff` and textconv
     drivers hide nothing. A value that is plainly a placeholder (one
     character repeated, or a placeholder word as the whole value, such as
     `xxxx…` or `changeme`) is not a token; a keyed value is weighed whole; there is no in-tree allow list, since a checkout holds
     PR-written code. A hit is not pushed, and fails the preservation, so the
     box does not sleep. The builder's release of a done worktree goes
     through the same gate and keeps the tree.
   - **Ignored files.** `.gitignore` says they are re-derivable
     (`node_modules`, build output) or never to be pushed (a local `.env`),
     and the restore drops them. What each tree drops is counted per
     top-level entry in `~/duty/.sleep-preserved`.
2. The store **holds** its memory, the same hold a reset takes.
3. While the box is stopped (read again just before), its disk goes back to
   its own `armed` checkpoint. On btrfs that re-clones the instance from the
   snapshot, copy-on-write, so every block written since the cut goes back to
   the pool.
4. A record under `<state>/sleep/asleep/<box>` says since when and why.

The box itself is kept. Removing the instance would free nothing more,
because the checkpoint it would be re-cloned from has to stay and holds the
same blocks. It would also destroy the snapshots the keep list protects.

A member sleeps only if all of these hold: it is on duty, its box is stopped,
it is not a chair, it has no work in this very pass (a candidate is left be),
its `armed` checkpoint passes the reset's own checks (the label is there, and
the version recorded beside it is a version and not stale), its store holds
its memory, and no reset write-back is owed. Idleness counts from the latest
of: its newest session in the store, its last wake, and the first pass that
saw it. A per-box lock under `<state>/sleep/lock/` keeps a sleep and a start
of the same box from crossing: the tick's admission and `crew start` wait
for it, and the floor's starts are refused while it is held.

**Past the warn mark** the longest-idle members sleep first, ahead of their
own threshold, down to `DEEP_SLEEP_WARN_AFTER` (24h). These warn-ahead sleeps
stop once the pool reads back under the mark's margin. A `sleep=never` line is
named and kept, and so is a member deep sleep is off for. At most `DEEP_SLEEP_PER_PASS` (2) members sleep per pass. This
runs **ahead of the B1 prune**: a sleep loses nothing but ignored files,
while a prune deletes a rollback point. A sleep only shrinks a disk, so it also runs at critical and
on a blind pool.

**Waking needs no separate decision.** The tick reads the board for a sleeper
as for any stopped member. The host pass admits at most
`DEEP_SLEEP_WAKES_PER_PASS` (1) sleepers per pass, so a fleet that wakes all at
once is spread out. A sleeper's stored waits and due release cuts are read
like any stopped member's (its store copy was drained just before it slept),
so it is woken for them on time. Once the guest answers, and before its first
duty:

1. its pool credentials go back;
2. its memory is written back from the store under its duty lock. This is the
   reset's own write-back. The checkpoint carries `.memory-pending`, so the
   box's cron holds until it is done. The write-back applies only while that
   marker still stands. A box whose own duty already ran past the marker's
   grace ran from its checkpoint, without its memory. What it has is not
   derived from the store's, so the store's copy stays authoritative and
   held:
   - its trees are pushed as `wip/` refs;
   - its `~/duty` state is set aside on the host under
     `<state>/sleep/superseded/` (removed after 30 days, never while the
     member is still diverged);
   - it is stopped again, still asleep, and its wakes are held.

   The sentinel opens `sleep-diverged`, which needs a human.
   `crew disk restore-superseded <box> --yes` puts its disk back to `armed`
   and wakes it with the store's memory. It fails closed: it refuses unless
   the preservation's output proves every tree was pushed and the set-aside
   `box-duty.tar` is a non-empty tar that lists, and without `--yes` it asks
   (or, with no terminal, refuses).

Only the tick's admission, `crew start` (the floor's Start) and `crew reset`
wake a sleeper. Starts that would not write its memory back refuse one:
`crew restart`, the floor's Restart and wake (both ask `crew disk gate`), and
`crew upgrade`, which skips it. `crew up` leaves it asleep. A sleeper found
running by some other route is finished by the next tick. A write-back that
fails stops the box again, still asleep. A wake grows a disk, so at critical
the host pass holds it and `crew start` refuses, like any other start.

A sleeper shows as `deep-sleep` in `crew status`, with a `deep sleep:` line in
`crew status <box>`. `crew host --json` lists sleepers under `asleep`, and each
box carries `asleep`. Credentials set on the box since its checkpoint was cut,
by anything other than the pool, cannot be carried across a sleep: they live
only on the box's disk (#765), and a stopped box cannot be read. Re-cut with
`crew reset --cut <box>` after such a change.

A level clears only two points under its mark (critical at 90% holds until
the pool reads under 88%), so a pool at the edge does not flap. A pool that
cannot be read is not back under: a critical level stays in force, the open
disk findings stay open, and `disk-blind` opens beside them.

A critical level held that way is shown as **HELD** — in `crew disk` ("held
at critical since <time>: pool unreadable"), in `crew host --json` and `crew
disk --json` (`held: true`, `held_since`), and in every refusal. If the pool
stays unreadable for a reason that is not a full pool (it was renamed,
`CREW_DISK_POOL` is wrong, the incus grant changed), fix that, or release the
hold:

    crew disk release

It clears the held level and logs who and when in `<state>/disk/release.log`;
the gates pass until the pool can be read again, and the sentinel keeps
`disk-blind` open, saying who released it. A pool that reads needs no
release: its level is read from it.

A release needs proof that **the host tick itself** is blind, not just the
shell running it: your shell may read the pool differently from the service
(its own `CREW_DISK_POOL`, its own incus grant). An old level file is no
proof either, because a tick SKIPPED for the maintenance lock (`restart
--all`, `reset --all`, a resize) never reads the pool and leaves the file
just as old. A `crew tick` typed in a shell doesn't count either. For a
member of the crew group it re-runs as the service account through sudo,
with a reset environment, so it reads the pool as the service would. But it
is a pass someone chose to run, as often as they like, and run as root it
keeps that shell's own environment (`CREW_DISK_POOL` included). The guard therefore counts only the
**service timer's** own blind passes in `<state>/disk/blind`: the
`crew-tick` unit sets `CREW_TICK_SOURCE=timer`, and each of its passes that
cannot read the pool adds one. A pass from any source that reads the pool
removes the file. A manual blind pass neither adds nor clears, and a skipped
tick or a dry run touches nothing. `crew disk release` refuses until there
are two timer blind passes in a row. Anything else in that file, an overlong
count included, refuses. This counts passes, not seconds, so it does not
depend on the timer's interval.

**After upgrading crew, re-run `sudo crew service setup`** (or check with
`sudo crew service check`, which exits 1 on drift). Unit files are written
only by `service setup`; install and upgrade don't rewrite them. A host whose
`crew-tick` unit predates this line never counts a blind pass, so `crew disk
release` refuses with "(0 so far)" and names this check. A root operator who
sets `CREW_TICK_SOURCE=timer` on purpose bypasses the count. That is by
design: root can already rewrite the unit, or the state directory itself.

`crew disk gate <box>` answers what the gates would: rc 1 and a line with
`REFUSED`. The floor asks it before it starts a box itself (Restart of a
stopped box, the wake-silent start). The floor **fails open**: only rc 1 with
`REFUSED` blocks. A gate that times out, crashes or answers anything else
lets the start go ahead, because a gate that hangs means `box start` would
hang too, and each box's own disk cap and the reset ceiling still apply. The
CLI's verbs ask the gate in-process and never fail open that way.

**Trim (A, the bridge to the host).** Running members are trimmed (`fstrim
-av` as the guest's root, through the host's `box incus` exec) every
`DISK_TRIM_HOURS` and before every snapshot crew cuts, so space a guest freed
reaches the pool. At most two are trimmed per host pass, the longest untrimmed
first; the rest are taken in the passes after. `crew disk trim <box>` trims one
now.

After a box cleanup, the engine writes `~/duty/.trim-owed` ("epoch bytes"),
which reaches the store with every full pull (`probe.sh` carries it). A box whose `.trim-owed` is newer
than its last trim is trimmed first, whether or not it is due.

**Cleanup inside the box (A).** The engine cleans up what its own sessions
leave behind:

- **Review checkouts.** `review.txt` asks the session to remove
  `review-<N>` after the verdict, and the tick already reclaims a *clean*
  leftover. A *dirty* one, though, was moved to `kept-review-<N>-<sha>` and
  kept for as long as it stayed dirty, along with its `node_modules` and build
  output. This is the likeliest filler of the 35 GiB reviewer. Now every
  reviewer tick removes a checkout that is done and **clean**: its PR is
  closed or merged, the reviewer's verdict stands at the PR's current head, or
  it is older than `REVIEW_WT_MAX_HOURS` (24). A done checkout that is
  **dirty is never removed** (D3 stands). It is kept and said once, with its
  size, so the operator can look at it and remove it by hand. A deep sleep
  pushes its dirt to a `wip/` ref before the disk goes back. A live detached
  run protects its repository's checkouts, and a git operation in progress
  protects its own.
- **Parked-run outputs.** A `run_detached` stamp and log that no park owns
  (the session never declared one) and that is not running goes once it is
  older than the same cap.
- **Builder worktrees.** These go with their branch once its PR is merged or
  closed (`_wt_release`, every tick, so a PR merged while the box was asleep
  is caught on its first tick). `node_modules` and ignored build output go
  with the tree.
- **The daily reaper.** On top of transcripts and caches by last use, it now
  covers bun's, pnpm's and yarn's stores, caps every cache root together at
  `REAPER_CACHE_MAX_MB` (8192), least recently used first, and removes session
  logs older than `REAPER_LOG_DAYS` (14). The cap evicts by unit: a cache
  root's child, or, for one bigger than an eighth of the cap (pnpm's
  `store/v3`, npm's `_cacache`, `ms-playwright`), its own children, down to
  shards, packages or browser versions. It holds while a session is live,
  while a detached run (a parked test run) may still be running, and on a root
  whose atimes do not advance.

**Visibility (C).** `crew disk` (and the disk block of `crew status`, `crew host`, and `crew host
--json`, which the floor reads) shows the pool, its level, and the **gap**: pool
used less every box's disk and its snapshots. `crew disk` and `crew status`
read it live. `crew host` carries the survey the last host pass wrote (at
most one pass old, with its own `at`), because the floor polls it and a live
survey asks every box again on each poll. The gates always read the pool
live. A large gap is space nothing crew
sees accounts for. Itemize it as root, read-only:

    sudo bash /opt/crew/current/shared/lib/host/pool-holders.sh [--json] [--record <state>/disk]

It lists every instance, snapshot, image, custom volume and orphaned volume
with what it references and what deleting it alone gives back, the untrimmed
bytes in each running VM, the filesystem's allocated-but-unfilled chunks, and
what is left unexplained. `--record` writes `holders.json` where `crew disk`
picks up snapshot sizes incus cannot give.

The real-host drill is `sudo bash drill/disk-guard.sh [--trim-box <box>]`: it
fills a 4GiB test pool through ok, warn and critical and checks the readings,
the sentinel's findings and the held admission, then removes the pool. Deep
sleep has its own, `sudo bash drill/deep-sleep.sh --box <member>`: it puts a
member to sleep, checks that its disk went back to `armed` and that its
memory is held, wakes it, and checks that its memory is back before its first
duty runs.

## Backups (#984)

`crew backup` copies the host's stores and config to a restic repository in a
Hetzner Object Storage bucket, encrypted, daily, keeping 7 daily, 4 weekly and
6 monthly snapshots. Plans are not published anywhere; this is the only copy of
crew's store that leaves the host.

**What a snapshot holds.** One snapshot covers the whole host:

| path in the snapshot | from | what |
| --- | --- | --- |
| `fleets/<id>/` | `$CREW_DATA_DIR/fleets/<id>/` | each fleet's definition and its `store/`: `fleet.sqlite` (sessions, duty log, event log, collected outbox messages), wake digests, intent |
| `state/` | the host state dir | the scheduler's `sched/history.sqlite`, the sentinel's findings, the host job log |
| `host/` | `host.conf`, `/etc/crew/service.conf` | the host's policy and the service's own settings |
| `MANIFEST.json` | written by the run | each database's row count per table at the moment of the copy |

Every SQLite database is copied with SQLite's online backup, the same as the
`sqlite3` shell's `.backup`, into a staging dir first. The copy is one
consistent state even while the tick or the floor writes, and it includes
rows still in the `-wal`. A live file copy is never taken. Secrets are left
out: each fleet's `credentials/`, the engine's App key (`state/engine/`), any
`*.pem`, `floor.env` and `backup.env`. The tick's per-run scratch dirs
(`state/sched/run.*`) are skipped, and so is any file that vanishes while the
run walks the tree. A run that finds no fleets tree, or no database, fails. After a restore the operator sets them
again (Credentials on the floor, `crew engine set`).

**Setting it up**, once per host, as root:

1. Make a bucket in Hetzner Object Storage and an S3 access key for it.
2. Write the repository's password to a file only root reads:
   `install -m 600 /dev/null /etc/crew/backup.password`, then put a long
   random password in it. Keep a copy off the host too: without it no snapshot
   can be read.
3. Write `/etc/crew/backup.env`, mode 600, owned by root. It holds restic's
   own environment and nothing else:

   ```
   RESTIC_REPOSITORY=s3:https://fsn1.your-objectstorage.com/<bucket>/crew
   RESTIC_PASSWORD_FILE=/etc/crew/backup.password
   AWS_ACCESS_KEY_ID=<access key>
   AWS_SECRET_ACCESS_KEY=<secret key>
   ```

   Use your bucket's region endpoint (`fsn1`, `nbg1` or `hel1`). The file is
   read, never sourced. Any other key is refused, and so is a file or
   password file that group or others can read.
4. `sudo crew backup run`. The first run creates the repository.
5. `sudo crew service setup` again. It enables `crew-backup.timer` (daily,
   03:32) and `crew-backup-check.timer` (Sunday 03:50: prune, then check), both
   running as root. Until `backup.env` exists, setup leaves them off and says
   so, and `crew service check` notes it.

The credentials live only on the crew host. They reach restic's environment
and nowhere else: never argv, `status.json`, the backup log or the journal, and
restic output that echoes one is masked.

**The verbs.** All run as root on a service host, except `status`.

| verb | what it does |
| --- | --- |
| `crew backup run` | stage, then `restic backup`; records the outcome |
| `crew backup prune` | `restic forget --keep-daily 7 --keep-weekly 4 --keep-monthly 6`, then `restic prune` |
| `crew backup check` | `restic check` |
| `crew backup snapshots` | lists the repository's snapshots: id, time and host |
| `crew backup restore --to <dir> [--snapshot <id> \| --host <name>]` | restores this host's latest snapshot, another host's latest (`--host`), or one snapshot (`--snapshot`) into a new or empty dir of the caller's, then verifies it. The dir must not be a symlink, its parent must exist, and it must be outside the live data |
| `crew backup status [--json]` | the last success and its age, and each operation's last outcome |

One backup operation runs at a time (`state/backup/.lock`). A second one
exits 4 and records nothing. The backup never takes the host maintenance
lock, so a long upload does not make the tick skip.

**When it fails.** Each outcome lands in `state/backup/status.json`, which the
sentinel reads after every host pass. A failed run or check, or no successful
run in 26 hours, opens a critical `backup:*` finding. A failed prune, or a
weekly prune or check that has not run in 8 days, opens a warning that needs a
person. The finding alerts once through the fleet's alert
channel, sits in Needs you until it clears, and clears on the next success.
`crew backup status` exits 1 in the same cases, and the log is
`state/backup/backup.log`.

**The restore drill.** Run it after setting backups up, and at every release
drill:

```
sudo crew backup restore --to "$(sudo mktemp -d /var/tmp/crew-restore.XXXXXX)"
```

The scratch dir is the store in clear, so it comes from `mktemp -d`, never a
predictable path. `restore` refuses a dir another user owns and makes it 0700.
It restores this host's latest snapshot and checks every database in it. Each one must
pass `PRAGMA integrity_check` and hold exactly the rows `MANIFEST.json`
recorded at backup time. The live store's row count is printed beside each,
since the live store has grown since the backup. Any failure exits 1 and opens
nothing, so read the `FAIL` line. Delete the scratch dir afterwards.
`shared/test/cli-backup.sh` runs the same drill against a local repository in
CI, with a real restic (#991). The release drill's `backup` leg
(`drill/rehearsal-backup.sh`, `shared/docs/rehearsal.md`) runs `run`, this
restore, `prune` and `check` against a real drill bucket and records the
outcome in the drill record. Its snapshots are tagged `crew-drill` under the
host `crew-drill-<hostname>` (`CREW_BACKUP_DRILL=1`), so this host's `prune`,
`restore` and `snapshots`, which all select `--tag crew`, never touch one.
Drill mode is refused unless `backup.drill`, beside `backup.env`, is the
caller's, writable by its owner alone, and names exactly the repository
`backup.env` sets. Every drill op prints `DRILL MODE`, and `status.json`
records each op's tag. Drill records are kept apart, under `drill`: they
never count as the host's last success and open no finding, so a drill run
cannot silence a real alert. A refused drill-mode op is recorded as the
host's own (tag `crew`), so it does alert.

**Restoring a host for real.** Set up `/etc/crew/backup.env` and the password
file on the new host as above. Stop the service: `systemctl stop 'crew-*.timer' crew-floor.service`. A replacement
machine usually has a new hostname, and `restore` takes this host's latest
snapshot by default. So `sudo crew backup snapshots` first: it lists every
snapshot with the host that took it. Then restore the old machine's latest:

```
sudo crew backup restore --to "$(sudo mktemp -d /var/tmp/crew-restore.XXXXXX)" --host <old-hostname>
```

A restore that finds no snapshot for the host prints the same list and
exits 1. When the restore verifies, move
`fleets/` into `$CREW_DATA_DIR/fleets/` and `state/` into the state dir, owned
by the `crew` account (`chown -R crew:crew`). Put `host/host.conf` back as
`$CREW_DATA_DIR/host.conf`. Set the credentials again, then `sudo crew service
setup`.
