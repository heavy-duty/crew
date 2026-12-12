# Judgment roles as services (#994)

A role that only judges (it reads and writes text, and never runs code) runs as
a process with **only its own tools**, not as an agent with a shell in a VM of
its own. This note answers #994's open questions under the operator's rulings
D1–D7 and the 2026-12-09 amendment. Those rulings are settled and this note
doesn't reopen them.

| ruling | what it fixes |
|---|---|
| D1 | each role gets its own MCP server offering only that role's actions; the engine executes them and holds the tokens; the CLIs' built-in allow-lists are not the boundary |
| D2 | no shell, plus a separate unix user and state folder for each role and fleet |
| D3, amended | a **host box** runs planner, sentinel and mechanic; one **fleet box** per fleet runs that fleet's maintainer, triage, quarantine and inspector; builder and forensics keep their own VMs |
| D4 | the mechanic moves first |
| D5 | the inspector is a read-only service: a checkout with read, grep and diff tools |
| D6 | release cuts: the maintainer decides and triggers, a CI workflow builds and tests |
| D7 | roles are spread across accounts through agent profiles, as today |

## 1. Restricted tools, per agent CLI

The question: can each CLI run headless with **only** a given MCP server's
tools (no shell, no file read or edit, no web) on a subscription login?
Checked on 2026-12-10. **Verified** means seen in the CLI's own `--help`, its
docs or its source on that date. **Live** means also watched in a real
headless run. **Unverified** means inferred and not seen.

### Claude Code: yes (live)

Checked against `claude --help` of 2.1.340, then in two live headless runs on a
claude.ai subscription login (`authMethod: claude.ai`, `apiKeySource: none`).
The `init` event of each run listed exactly
`mcp__crew-mechanic__remedy, mcp__crew-mechanic__no_remedy`. Told to "list
files with any shell tool", the model answered that it had none. A call with an
action outside the vocabulary reached the server and was refused there: the
CLI does not enforce the schema's `enum`, so the server must.

```
claude --tools "" --strict-mcp-config --mcp-config <file> \
  --allowedTools mcp__<server> --permission-mode dontAsk --setting-sources "" \
  --disable-slash-commands --no-session-persistence \
  --output-format stream-json --verbose [--model M] -p < prompt-file
```

| flag | why |
|---|---|
| `--tools ""` | no built-in tool at all ("" for none, per `--help`). This flag is what takes the shell away. It is not an allow-list that a later setting could widen. |
| `--strict-mcp-config` + `--mcp-config` | only the role's server; no user, project or plugin server |
| `--allowedTools mcp__<server>` + `--permission-mode dontAsk` | the server's tools run unasked and anything else is denied, never prompted. There is no `--dangerously-skip-permissions`. |
| `--setting-sources ""` | no settings file is loaded, so no settings hook (a hook is a shell command) and no permission rule from disk |
| `--disable-slash-commands`, `--no-session-persistence` | no skills; every wake starts clean |

- **Not `--bare`.** Its help says Anthropic auth becomes "strictly
  ANTHROPIC_API_KEY or apiKeyHelper (OAuth and keychain are never read)",
  which rules out the subscription.
- **Not `--restricted`.** It removes the code-running tools and WebFetch, but
  `--tools ""` already removes everything.
- **Subscription:** the live runs used a claude.ai login. A
  `claude setup-token` token in `CLAUDE_CODE_OAUTH_TOKEN` (the credential kind
  `shared/conf/agents/claude.conf` already lists) is the same OAuth path.
  None of the flags above touches auth.
- **Unverified here:** a run on `CLAUDE_CODE_OAUTH_TOKEN` itself, since this
  box holds no setup-token. The drill (`drill/mechanic-service.sh`) runs on
  exactly that token.

This call is the profile's `bot_cli_service_cmd`. It is deliberately not built
from `BOT_CLI_CMD`, which carries `--dangerously-skip-permissions`.

### Codex: not yet

OpenAI codex-cli. Its `--help` was read at 0.175.0; our boxes observed 0.146.0.

| claim | status |
|---|---|
| `-c mcp_servers.<name>.command=… / .args=[…]` adds a server for one run, with per-server `enabled_tools` and `disabled_tools` (config reference) | verified |
| `-c` is marked deprecated in 0.175's help, with `-p <profile>` and `--ignore-user-config` as the alternatives | verified |
| `--disable shell_tool` (plus `view_image`, `multi_agent`, `apps`, and `web_search="disabled"`) removes those built-ins (`codex features list`) | verified |
| **`apply_patch`, the file-edit tool, cannot be turned off by config**: it is registered by the model's own tool type, whatever `shell_tool` says (`codex-rs/core/src/tools/spec_plan.rs`, main) | verified, in source |
| `--sandbox read-only` with `approval_policy=never` would auto-reject its writes | unverified |
| which `default_tools_approval_mode` value runs MCP tools unasked | unverified |
| ChatGPT-login compatibility: these are local registry settings, apart from auth | inferred |

A service must have no built-in tool, so `codex.conf` declines
`bot_cli_service_cmd` and the wake refuses (exit 3).

### Kimi: probably, not yet

The legacy Python kimi-cli 1.50.0, the one `kimi.conf` drives.

| claim | status |
|---|---|
| `--mcp-config <json>` / `--mcp-config-file F` add servers for one run, and either one skips `~/.kimi/mcp.json` (`cli/__init__.py`) | verified |
| `--agent-file` with `agent: {extend: default, tools: [], subagents: {}}` leaves no built-in tool; MCP tools are added after the list and survive (`load_agent_spec` parsed it; `soul/agent.py`) | verified, offline |
| `--afk` auto-approves, which is safe once the built-ins are absent rather than gated | verified |
| works the same on the OAuth login | inferred |
| a logged-in run showing that tool list | not done |

The CLI's successor, Kimi Code 2.x (npm), has neither `--afk` nor
`--mcp-config`, so this launch shape has no future there. `kimi.conf` declines
for now.

### Grok: not yet

xAI's Grok Build CLI (xai-org/grok-build).

| claim | status |
|---|---|
| no per-run MCP flag: servers live in `$GROK_HOME/config.toml`, a trusted folder's `.grok/config.toml`, or `.mcp.json` | verified |
| `--tools <allow-list>` / `--disallowed-tools …`, `--disable-web-search`, `--no-subagents` remove built-ins in headless runs, and "MCP meta-tools remain available" | verified |
| MCP tools reach the model only through the `search_tool` / `use_tool` meta-tools | verified |
| an empty `--tools ""` is accepted, and the full list of built-in IDs | unverified |
| `grok login` (OAuth) is used ahead of `XAI_API_KEY`; plan gating of tool filtering | verified; gating inferred |

A per-run `GROK_HOME` would also need `auth.json` copied in. `grok.conf`
declines for now.

**Rule:** a profile turns `bot_cli_service_cmd` on only after a logged-in run
whose reported tool list is the role's server alone: Codex `--json`, Kimi
`--print --output-format stream-json`, Grok `--output-format streaming-json`.
That is the same rule `grok.conf` already states for model flags.

## 2. Isolation inside a box

"No shell" is not enough alone, and D2 adds the unix boundary. Inside the host
box (and later each fleet box):

- **One system user per role and fleet:** `crew-svc-<role>-<fleet>`, no login
  shell, no password (`shared/lib/services.sh`). It must be a *system* uid
  (below 1000). `box_in` enters a box as its one regular user, and a second
  regular user would make every box door refuse.
- **One folder per user, which root owns.** It sits under
  `/var/lib/crew-services/<fleet>/`, whose parents are root's with mode 0711,
  so a role cannot list the other roles' folders. It can still learn which
  roles exist (from `/etc/passwd` or `/proc`), but cannot reach their state.
  - The folder itself and its `outbox/` are root's with the role's group,
    mode 0750. The role can read in them but never create, rename or replace
    an entry, so root never writes through a path the role could have
    redirected.
  - The role owns only the leaves it writes, each 0700: `home/`, an empty
    `work/`, `tmp/`, `run/` (the wake's own files) and the outbox's `tmp/`,
    `new/` and `cur/`.
  - What the engine stages (`agent`, `credential` holding the model login
    only, and the role's input) is root's, 0640: the role reads it and cannot
    change it. Staging writes a temp file in the folder and renames it over
    the old one.
  - Provisioning refuses a symlink, or a file where a folder goes, before it
    runs `install` or `chown`, which follow symlinks.
- **No credential but the model's in the role's processes.**
  - **The engine MUST start the wake with a clean environment**, as root:
    `env -i runuser -u <user> -- crew-service-wake.sh …` (or
    `setpriv --reset-env`). `runuser` without `-l` passes root's environment
    through. From the moment the wake is a process of the role's uid until
    its first line runs, another process of that uid can read its
    environment in `/proc/<pid>/environ`. Nothing inside the script can close
    that window; only the caller can. The drill starts it this way.
  - As a backstop, the wake runs as `bash -p` (its `#!` line), so `BASH_ENV`,
    `ENV` and exported functions are never read. It refuses to go on if it was
    started some other way with `BASH_ENV` or `ENV` set. Then it re-executes
    itself under `env -i` unless its environment is already the allow-list,
    so it does not keep a caller's secrets for the length of the wake.
  - The CLI is exec'd through `env -i` with HOME, PATH, LANG, TMPDIR and the
    profile's switches. A fixed `bash -c` reads the model login from the
    staged file just before the exec, so it is never on a command line.
  - The MCP server starts under `env -i` and re-executes itself empty.
  - A `gh`/git/netrc credential in the role's home refuses the wake.
- **Nothing the role could have changed is run.** PATH is
  `/usr/local/bin:/usr/bin:/bin` alone, never the profile's
  `BOT_PATH_PREPEND` (the role's own home). The CLI, `timeout`, `env`,
  `bash`, `python3` and every crew file the wake reads must be root's and not
  writable by the role user, and so must their folders. Otherwise a single
  injected wake could plant a binary that every later wake runs.
- **One wake per role at a time, for as long as any of its processes
  lives.** The wake's lock descriptor stays open in `timeout`, the CLI and
  the server. A lock on an open file is held while any descriptor of it is
  open, so even a wake killed with `-9` keeps a second wake out until its
  orphans exit. A wake sent TERM, INT or HUP ends the CLI's process group
  first.
- **The prompt comes on stdin,** from a 0600 file in `run/`. `claude -p` reads
  stdin when no prompt argument is given (checked live). The staged text is in
  no process's argv, where any user of the box could read it in
  `/proc/<pid>/cmdline`.
- **The engine holds the tokens.** The server never calls GitHub. It writes one
  bus message per accepted call into its own outbox. The engine's half does not
  exist yet (see the message contract below).

What an injection can still do: call that role's own tools, inside their
checks. For the mechanic, that means propose one vocabulary action per staged
diagnosis, on a staged box, which waits for a person's `approved` under the
default `MECHANIC_AUTONOMY=propose`. The model login sits in the CLI's
environment (and in the environment of `timeout`, which starts it), and a
process of the same uid could read it. The only other processes of that uid
are the wake, which is clean, and the role's own server, which is clean too
and has no tool that reads files or the environment. No cgroup or container per role is added now. A per-role cgroup
for memory (systemd `--scope` or a slice) belongs with question 3, as a budget
rather than as isolation.

## 3. Sizing and availability, per box kind

The amendment fixes the shapes:

| box | runs | concurrency | if it is down |
|---|---|---|---|
| host box | planner, sentinel, mechanic | one wake per role at a time (each role's own lock), and one wake per box: the host starts a role's wake only while no other role's is in flight there (`svc_box_busy`) | the host-wide roles stop. Project fleets keep working, and remedies and plans wait. |
| fleet box | that fleet's judgment roles | one wake per role at a time | only that fleet's judgment roles stop. It deep-sleeps as a whole (#993) when its fleet is idle. |

- **Size.** A wake is one CLI process plus one small Python server: no VM boot
  and no checkout. The drill measures the real figure (below). Until it has, a
  host box keeps today's chair size (2 CPU, 4 GiB) and runs at most its three
  roles at once.
- **Restart.** The host tick starts the box like any member, so a box that
  died is up again on the next pass. A wake that dies costs only that wake: its
  ledger is not committed, and the next tick wakes it again, exactly as
  `run_session` does today. Messages already in the outbox are not lost (#984
  re-sends anything unacked).

## 4. Memory and continuity

Per-member memory lives in the store (#758) and stays there. A service member
keeps the member's name, ledger and store rows. Only where its wake runs
changes. The mechanic needs no session memory: each wake answers what was
staged, and `--no-session-persistence` keeps it that way. A role that does need
continuity (the planner, later) gets it from the store, staged as input like
the diagnoses, never from a CLI session file.

## 5. Migration, role by role

1. **The mechanic (this PR, part 1):** its MCP server, the wake, the user and
   folder, the tests, and the drill.
2. **The mechanic (part 2):** the engine's half and the cut-over:
   - the floor's `remedy` bus type: comment the reason and the `crew-action:`
     line, label `remedied`/`proposal` as the App (PR A);
   - the host tick staging diagnoses into the service folder and waking it in
     the host box instead of the mechanic box, started clean
     (`env -i runuser -u <user> -- …`, a MUST: see question 2);
   - the bus collecting a service user's outbox in a shared box, under the
     MUSTs in the message contract below (PR A);
   - `crew mechanic init` making a service, not a box;
   - the mechanic box retired.
3. **The sentinel:** read-only input (the staged evidence) and one tool,
   `diagnose`.
4. **Triage, the planner, then the maintainer:** each gets its own server.
   They move to fleet boxes per the amendment.
5. **The inspector (D5)** gets read, grep and diff tools over a checkout.

**The decision on which roles move** is filed as follow-ups once the drill's
before/after is recorded.

## The mechanic's message contract

Each accepted call writes one JSON object to `outbox/new/<id>`. It is
crew-post-shaped, so the bus takes it as it is:

```json
{"type": "remedy", "repo": "<home>", "ref": "issue/<n>",
 "action": "hold|restart|restage|drain|none", "target": "<box>",
 "lane": "<lane, hold only>", "until": "<YYYY-MM-DDTHH:MMZ, hold only>",
 "line": "crew-action: …", "body": "<the reason>", "id": "…", "posted_at": "…"}
```

- **`target`, never `box`.** The bus ignores sender-like fields (`box`,
  `sender`, …), so the box a remedy is for must not travel in one.
- **No `crew-action:` line in `body`.** `remedy_pass` acts on the last such
  line of the thread, so the server refuses a reason that carries one.

**How the engine collects them (part 2, PR A).** The MUSTs part 1 set, and
how each is met:

- **The sender's identity and authority come from the role's unix user,
  never from the box.** `fleet-floor/server/floor/services.py` runs one
  service stream per configured service. It enters the box as the role's own
  user (`box exec --user crew-svc-mechanic-host`, so box 0.11.0 or later)
  and runs the watcher from a clean environment
  (`/usr/bin/env -i PATH=/usr/bin:/bin /usr/bin/python3 -I`), from the box's
  root-owned crew tree, `/opt/crew`. The event log stores the sender as
  `<box>/<user>`. Its one role is the one the floor configured for that user
  (`mechanic` for `crew-svc-mechanic-host`), whatever the box's roster says.
- **`remedy` is a service type.** `bus.register_type(…, via="service")`: the
  bus takes it only from a service stream and only for the mechanic role. A
  box stream that sends one is refused. That covers today's mechanic box,
  whose roster role is `mechanic`, and anything else sharing the host box.
  An injected sentinel there is another unix user: it can write neither the
  mechanic's outbox nor a stream the floor reads as the mechanic's.
- **Outboxes are read without following links, as the role.** The watcher,
  `shared/bin/crew-service-outbox-watch.py`, refuses to run as root. It
  opens the service folder and `outbox/` (root's, not writable by the role)
  and `outbox/new/` and `cur/` (the role's, 0700) once, `O_DIRECTORY |
  O_NOFOLLOW`, and holds them. Each entry is opened `O_NOFOLLOW` and sent
  only when it is a regular file owned by the role with one link. A symlink,
  a hard link, a FIFO or anything else is skipped and left where it is. It
  speaks the box watcher's protocol, so the host's `bus.serve_stream` reads
  it unchanged. Replies go to the role's `run/replies/`, because a service
  has no inbox.
- **`remedy` is in `bus.TYPES` and in maintain's `OWN_SERVICE`**, so an
  accepted remedy never also queues a maintain pass for its issue.
- **The engine validates the message again** (`floor/remedy.py`), against
  its own facts and never the box's:
  - the repo is the mechanic's home (the first entry of its chair fleet's
    `repos.txt`);
  - the issue is in the host's own copy of what it staged
    (`<mechanic fleet>/service/mechanic-staged.json`, written beside the
    staging in PR B);
  - the action is in the vocabulary;
  - the target is a box the host staged and, read now, a project fleet's
    member;
  - a hold's lane and time are well formed;
  - the reason has no control character and no `crew-action:` line. This is
    the MCP server's own rule, and a test holds the two in agreement, so
    what the server says is queued is never refused later.
  The `crew-action:` line is rebuilt from those fields; the message's own
  `line` is never posted.
- **The engine posts as the App, and the approver sees the action the host
  will run.** The issue must be open, `needs-action` and not `remedied`. The
  comment starts with the rebuilt action in a fixed visible form,
  `**Action:** `drain b1``. The reason comes after it, as a fenced code block
  longer than any run of backticks in the reason, so nothing in it renders:
  no markdown, HTML, mention or image. It cannot open a construct (an
  unclosed `<details>`) that hides what follows, and a lookalike
  `crew‐action:` line is plainly part of the quoted reason. The marker with
  the message id and the machine `crew-action:` line come last, outside
  anything the reason could open. The issue is then labelled `remedied`,
  plus `proposal` unless `MECHANIC_AUTONOMY` is `ring1` (an unreadable
  policy counts as propose).
- **Exactly one action per issue.** The engine knows its own comments by
  author (the App's exact bot login, and a Bot; an account named after the
  App is neither) and by tail (marker, then line). A restart that finds its
  own comment only labels. A second message for an issue that already
  carries an engine comment never labelled finishes that one, but only
  while that comment's own message is still unanswered. Once that message
  has been answered, the comment either lost its labels to a person's "no"
  or failed for good. It is never re-armed: the new message is refused and
  the thread is left for a person. The engine's own comment is never
  labelled again once a person has had a hand in it. That is the case when
  needs-action is gone, or when the issue's label events (every page) show
  `remedied` put on or taken off after the comment. A label whose answer
  was lost, or a floor that fell over before recording the outcome, can
  leave exactly that. Label events not read whole are retried, never taken
  as "safe to label". GitHub not answering (no status, a 5xx,
  a timeout, a rate limit) is retried on the worker with backoff, up to five
  attempts. Only then is it an `error`. Every outcome (`posted`, `refused`, `error`) is recorded once
  with its reply, and a floor restart re-queues what was accepted and not
  yet answered.
- **`remedy_pass` runs only a trusted line.** It reads every page of the
  thread (`gh api --paginate`). A thread it cannot read whole is left for a
  person, because a partial read could hold only an older action. From the
  engine's App (a Bot with its exact login) it takes only the line that ends
  an engine remedy comment, right after the `<!-- crew-remedy … -->` marker.
  A line the App quotes anywhere else (a log in a finding, later) is never
  an action. From a mechanic box's own login (the store's `.identity`, as
  the tick reads it) it takes any `crew-action:` line, as today. A line
  anyone else writes is never the action. With neither login known, the
  issue is left for a person.
- **The crew tree in the box is checked before every stream.** Over the
  same door, as root, with the box's own `stat`, the floor checks every
  folder from `/` down to the watcher, and the watcher itself. Each must be
  root's, not group- or other-writable, and no link. Otherwise no stream
  starts. The watcher imports only the standard library (`python3 -I`
  leaves its own folder off `sys.path`).

**It is off until a host opts in.** The service streams run only in the floor
of the fleet whose `fleet.conf` sets `MECHANIC_SERVICE_BOX=<box>` (the
mechanic's chair fleet). Unset, nothing in this section runs, and the
mechanic box answers diagnoses as before.

## Running the mechanic as a service (part 2, PR B)

The host's half lives in `shared/lib/host/rolesvc.sh`, the role-agnostic
layer every host chair's service shares (the switch, staging, the wake and
its watcher, backoff and give-up, the KillMode fallback, init, retire and
the way back, as `svc_* <role>`), and `shared/lib/host/mechsvc.sh`, the
mechanic's descriptor and hooks on it: what it answers (the open
diagnoses), what it stages (`diagnoses.json`) and its wake's own argument
(`--autonomy`). A later role plugs in with its own descriptor and hooks
(the contract is in `rolesvc.sh`'s header). Two parts of the layer serve
a role that answers items one by one:
- **The ledger** (`SVC_LEDGER=1`). A wake's exit 0 never marks an item
  answered: the floor does, when it accepts that item's answer
  (`floor/services.py` `mark_handed`). An item a wake was handed and left
  unanswered stays eligible, and that wake counts as a failed one for the
  backoff.
- **One wake a box**: roles sharing a box never wake side by side, and
  `init --service` reinstalls `/opt/crew` only while no wake runs from it.

The switch is written under the fleet definition's `.config.lock`, as
every `fleet.conf` writer does. The operator's steps are three
`crew mechanic` verbs. It stays opt-in per host. The default
flips only once the drill's numbers are recorded on #994.

**`crew mechanic init --service [--box <b>]`** (default box `crew-host`)
sets the service up on a host whose mechanic chair exists. A chair that does
not exist yet is made first, with the same options as a plain `init`. In
order:

1. **It refuses before anything runs in a box** when any of these holds:
   - the member's agent has no verified restricted call (only claude has
     one today);
   - box is older than 0.11.0 (`box exec --user`);
   - `--box` names a box on any fleet's roster (the mechanic's own, a
     project member, another chair);
   - `--box` names a box that exists but that crew did not mint for the
     service. Root installs into the box and the service's login lives
     there, so only a box crew made for this is used;
   - the tick's systemd unit (`<prefix>-tick.service`) is loaded and is
     not `KillMode=process`. Under a oneshot's default kill mode, systemd
     kills everything the tick started when it ends, the wake included.
     The refusal names the fix: `sudo crew service setup`. A host with no
     such unit (ticks from cron) kills nothing and passes.
2. **It mints the box when it is absent.** The box gets the agent's tenant,
   2 CPU, 4 GiB of memory and 20 GiB of disk (`box_mint_fresh`, as the drill
   does). The mint is recorded in `<mechanic fleet>/service/minted`, with
   the box's identity (its creation time, from `box info`) in
   `minted.<box>.id`. A later run (an upgrade) uses only a box recorded
   there **whose identity still matches**. A box removed and made again by
   hand under the same name is refused, and the stale record is pruned, as
   is the record of a box that is gone. A record from before identities
   were kept is trusted once and takes the box's identity then. **The roles
   share this trust:** any service role's record lets another role's init
   use the box, and that role copies the record into its own. A stopped box
   is started.
3. **It installs crew's files at `/opt/crew` through the root door**
   (`box root`, the script on stdin).
   - Every folder above the tree (`/`, `/usr`, `/usr/local`,
     `/usr/local/bin`) must be root's and not group- or other-writable;
     otherwise nothing is installed.
   - The files ship as a tar: the wake, the role's server, the floor's
     watcher, the root helper, `services.sh`, the agent profiles, the
     prompt and `VERSION`. Nothing else of crew's is copied.
   - The tar is extracted into `/opt/crew.new` with no owner or mode of its
     own, then made `root:root` and `go-w`. Two renames swap it in: the
     old tree moves to `/opt/crew.old`, then the new one to `/opt/crew`.
     Between them there is a moment with no `/opt/crew`, so the install
     never runs while any wake does: it is refused while a wake of any role
     on that box is in flight, and it holds the host maintenance lock, so no
     tick starts one meanwhile.
4. **It puts the agent's CLI on the system PATH.** The tenant's
   `~/.local/bin/claude` becomes `/usr/local/bin/claude`, root's, mode
   0755. Two safeguards apply:
   - It is used only if it resolves to a regular file inside the tenant's
     home that the tenant owns and that has no other name (no hard link).
     A link that leads anywhere else refuses the install.
   - It is read as the tenant (`runuser -u claude -- cat`), never as root.
     A link swapped in after the checks can only read what the tenant
     could already read.
5. **It provisions the service user and folder and stages the agent's
   name.** It uses `shared/bin/crew-service-root.sh`, root's helper in the
   box, which does only `provision` and `stage` (both from `services.sh`).
6. **It sends the login.** The mechanic member's own `agent:` pool entry
   goes over stdin into the folder's `credential`. Its kind must be the one
   the wake exports: claude's `oauth-token`. If the mechanic box exists, it
   answers diagnoses today. Without a login that is assigned, of that kind
   and staged, init stops here, the switch stays unset, and the box keeps
   answering. (A chair made by this same command has no box yet. It gets
   the switch, and the tick sends the login once one is assigned.)
7. **Only then does it set the switch,** `MECHANIC_SERVICE_BOX=<box>` in the
   mechanic fleet's `fleet.conf`. An install that fails leaves the switch as
   it was.
8. **It stands the mechanic box down.** A running box is staged its fleet
   definition, which now carries the switch. Its own `duty_mechanic` stands
   down while that is set (no session). The box is then drained to the
   store and stopped. A box in the middle of a run is left to finish, and
   the tick stops it once it is idle.

**Restart the floor afterwards** (`systemctl restart crew-floor.service`).
The mechanic fleet's floor reads the switch when it starts, and only then
collects the service's outbox.

**Each tick, while the switch is set:**

- **The mechanic box is never woken and never a candidate.** A mechanic box
  found up (started by hand) is staged the switch, then drained and stopped
  once no duty holds its lock. A chair's box is otherwise never stopped for
  idleness.
- **When both mechanics answered one diagnosis,** with an App remedy line
  and a mechanic box's line both present, `remedy_pass` decides like this:
  - **A person approved after the newest answer:** that answer runs.
    The issue must still carry `approved`, and its last `approved` label
    event must be newer than the newest of the two lines. Each side's line
    is its last in the thread; editing an older comment never makes its
    line the action. The time compared with the approval is the newest
    creation or edit of any answer comment, so an edit after the approval
    makes it stale. A line holding a tab or another control character is
    never an action. If the label
    events cannot be read, the issue is left as it is for that tick and
    nothing is written.
  - **Otherwise, an issue already labelled `ambiguous` waits for a
    person.** Only an approval as above, with both answers read, releases
    it. The switch coming on later does not. Neither does an approval when
    one of the two answers is no longer read (the App unconfigured, a
    login unread, a comment deleted): what the person approved (the newest
    of two) cannot be told, so it waits, whatever the approval. A person
    who removes the `ambiguous` label has the usual rules apply. If it still carries `approved` (taking it off failed, or an
    answer came after the approval), the host takes `approved` off again.
  - **Otherwise, the switch is set and the App's line is the newer:** the
    App's line runs, and the outcome says the box's line was set aside.
  - **Otherwise the issue is ambiguous**, because the box's line is the
    newer or the service is off. The host says so once on the issue,
    naming the newest answer, labels it `ambiguous` and takes `approved`
    off. Needs you then lists it under propose and ring1 alike
    (`floor/queue.py`). Approving it there runs the newest answer;
    rejecting it closes it.

  This rule keeps an App remedy that a person rejected before turning the
  service off from running later, after the box answers.
- **The host pass (`svc_passes`, after the sentinel's pass and before
  `remedy_pass`) does the rest:**
  - It reads the home's open diagnoses: labelled `needs-action`, not
    `remedied`.
  - It writes the host's own copy (`<mechanic fleet>/service/mechanic-staged.json`,
    0600) first, then stages the same JSON into the folder through the root
    helper. The JSON holds the home, the project boxes (never the chairs)
    and each diagnosis's number, title and body.
  - It sends the login again only when the box does not hold its current
    value. The digest is kept per box and forgotten at each install.
  - It wakes the mechanic in the background, run directly, as root in the
    box, into the role's user, from a clean environment:

    ```
    box exec <box> -- /usr/bin/env -i PATH=/usr/local/bin:/usr/bin:/bin LANG=C.UTF-8 \
      /usr/sbin/runuser -u crew-svc-mechanic-host -- \
      /opt/crew/shared/bin/crew-service-wake.sh mechanic host --autonomy <propose|ring1>
    ```

    The background wake closes every descriptor the tick holds (the host
    maintenance lock among them) before it starts. It runs under a watcher
    whose pid the tick records before it goes on. The tick's unit is
    `KillMode=process`, so the wake outlives the tick that started it.
- **It wakes once per set of diagnoses** (their numbers and `updatedAt`),
  never while a wake runs, and never on a home it could not read. A set
  counts as handed only when its wake ends 0: the watcher writes
  `woken.digest` and `last-wake.rc`.
- **A wake that fails is retried with backoff.** A failed wake can cost a
  whole session on the subscription (a timeout is 15 minutes), so it is
  never retried every tick or forever:
  - Failures are counted **in a row, for the service**
    (`service/wake.failures`), whatever diagnoses each wake was handed. The
    sentinel updates its diagnoses in place, so a count per set would buy
    every update a fresh run of sessions.
  - The waits after the 1st to 4th failure are 5 minutes, 15 minutes, 1
    hour and 4 hours. After the 5th failure the host gives up: NO MECHANIC
    ANSWERS.
  - The give-up shows in the tick, in `crew mechanic service` and in Needs
    you (`service/gave-up`). Dismissing it there runs
    `crew mechanic service retry`.
  - Only a wake that ends 0 clears the count (and a give-up) on its own.
    A person clears it with `crew mechanic service retry`,
    `crew mechanic init --service` or `crew mechanic service off`. If the
    lock cannot be had, these say so, naming it, and fail.
  - Every write of the count and the give-up holds
    `service/.failures.lock`. The tick writes a give-up only if the count
    still calls for one under that lock, so a retry that lands while a
    tick decides is not undone.
- **While the tick's unit has the wrong kill mode, the mechanic box
  answers.** Each tick checks `KillMode` again. While it is not `process`,
  the service is not woken and the tick says what to run.
  - The box path resumes as if the switch were unset: the box is woken and
    is a candidate, and a stopped box is started on a diagnosis.
  - Every staging of the box (its start, its wake, and at once when it is
    up) ends its `fleet.conf` with `MECHANIC_SERVICE_BOX=`, so its own
    duty answers rather than standing down.
  - An up box is re-staged once, and only while on duty. The tick marks it
    with `service/restaged.<box>`, and the marks go once the kill mode is
    right again or the service is off.
  - `retire` is refused.
- **The service's box is started when it is down,** like any member.
- **The remedies come back through PR A:** the floor posts them as the App,
  and `remedy_pass` runs them once approved.

**`crew mechanic retire`** drains each mechanic box to the store and stops
it (init has usually done so already), then records the box as retired. It
is refused unless the switch is set, so the host never ends up with no
mechanic. If a box cannot be stopped (mid-run, a failed drain or stop), it
says NOT retired, records nothing and exits 1; re-run it. Nothing is
removed: the roster line, the store and the box stay.

**The way back is `crew mechanic service off`.** It unsets the switch.
From the next tick the mechanic box is a chair candidate again, started on
the next diagnosis, a retired box included. Restart the floor so the
mechanic fleet stops collecting the service. The service's box, tree and
user stay, and `crew mechanic init --service` turns the service back on.
`crew mechanic service` says where it stands, and `crew mechanic service
retry` clears failed wakes and a give-up.

**Upgrades are manual** while upgrade convergence is off (crew#1001). After
crew is upgraded on the host, re-run `crew mechanic init --service`. It
installs the tree again, whole (built beside the old one, then swapped in
by two renames), refreshes the system CLI from the tenant's copy, and sends
the login again. The service runs from
`/opt/crew`, never from the host's crew, so until that re-run it runs the
version it was installed with.

## Running the sentinel as a service

The sentinel is the second host chair on the role-agnostic layer
(`shared/lib/host/rolesvc.sh`); its descriptor and hooks are
`shared/lib/host/sentsvc.sh`. Everything above for the mechanic holds for it,
word for word, with `sentinel` for `mechanic`. The steps, the box rules, the
tree, the login, the KillMode fallback, the backoff and give-up, `retire` and
`service off` all work the same way. What differs:

- **The switch** is `SENTINEL_SERVICE_BOX=<box>` in the sentinel chair
  fleet's `fleet.conf`. It is unset by default, and its default flips only
  after the drill's numbers are recorded on #994, as the mechanic's does.
  The two switches are independent: either role can run as a service while
  the other keeps its box.
- **One host box for the chairs.** `crew sentinel init --service` accepts a
  box crew minted for any host chair's service (`service/minted` of any of
  them), so with the default `crew-host` the sentinel shares the mechanic's
  box. Each role has its own user (`crew-svc-sentinel-host`) and folder. The
  tree at `/opt/crew` holds every service role's files, so installing for
  one role never removes another's.
- **What it is handed:** the instruments' open findings
  (`sentinel_pass`, run just before in the same host section) whose opening
  (`<id> <since>`, the box's `.seen-sentinel` rule) no diagnosis has been
  accepted for. The layer's ledger records an opening in `service/handed`
  when the floor accepts its diagnosis, never from a wake's exit code. A
  finding a wake left unanswered is staged again, and that wake counts as
  failed for the backoff. At most 8 findings go to one wake, and the rest
  wait for the next. A finding whose id the service could never name (not
  `kind:subject`) is left out and said in the tick; it never stops the
  service.
  Each finding's evidence is bounded: the last 40 duty-log lines, each cut
  to 300 characters, at most 8 sessions, and the instrument's own evidence
  to 2000 characters. It is staged as `findings.json`
  (`{home, wake, boxes, findings}`). The host keeps its own copy as
  `<sentinel fleet>/service/sentinel-staged.json`, and a copy for each of
  the last 24 wakes in `service/staged.d/<wake>.json`.
- **The wake** takes no `--autonomy` (the sentinel never acts), and the wake
  refuses one. The evidence goes into the prompt on stdin. The server has no
  read tool.
- **Its one tool**, `diagnose` (`shared/bin/crew-mcp-sentinel.py`):
  `{finding, verdict, summary, analysis, remedy?, target?}`.
  - `verdict` is one of `no-action`, `needs-action` or `needs-human`.
  - `remedy` is one of `hold`, `restart`, `restage` or `drain`. It goes with
    `needs-action` and with nothing else. It is the recommendation the
    mechanic reads, not an action.
  - `target` is optional, goes only with a remedy, and must be one of the
    staged project boxes.
  - The server refuses, writing nothing:
    - a finding that is not staged, or a second diagnosis of one finding in
      a wake;
    - anything outside the vocabulary;
    - a two-line summary;
    - text with a `crew-action:` line, a `<!-- crew-` marker or a control
      character;
    - more calls than findings staged.
- **The message** is
  `{"type": "diagnosis", "repo", "wake", "finding", "verdict", "remedy"?, "target"?, "summary", "body"}`.
  The bus takes it only from the sentinel's service stream. A stream's role
  is the one *this floor* switched on for that box and user
  (`services.roles_for`): the mechanic fleet's floor gives a sentinel stream
  no role, and the reverse.
- **The engine** (`fleet-floor/server/floor/diagnosis.py`) checks each
  message again against the host's copy **of the wake the message names**
  (so a retry, or a floor restart, after the next wake loses nothing) and
  the rosters read now. It marks the finding's opening handed, then acts as
  its App:
  - It opens `diagnosis: <finding>`, labelled `diagnosis` and the verdict.
  - Or it updates the open one **the App itself opened** (its exact bot
    login, a Bot) **or a sentinel box opened** as its own login (the
    store's `.identity` of a box on the sentinel fleet's roster). So
    switching the service on takes over the box's issue and never leaves a
    second beside it: the mechanic sees one issue per finding. The body is
    rewritten, because the mechanic reads the body, and the verdict label
    is swapped. An issue anyone else opened under that title is never
    touched, and the App opens its own.
  - An older message never overwrites a newer one: the marker names the
    message, and message ids carry the time they were written.
  - A diagnosis labelled `remedied` gets the new diagnosis as a comment,
    with its body and labels kept. A remedy approved on what it said is not
    changed under it. One that is `remedied` and `done` (the host ran or
    refused its remedy) is finished: the next diagnosis is a new issue.
  - The sentinel's words are fenced. The post ends with
    `<!-- crew-diagnosis <id> -->`, never `crew-remedy`, so `remedy_pass`
    never reads an action out of a diagnosis.
  - The marker makes a retry finish its own post, never post twice.
- **Needs you** lists its give-up as a `sentinel` item. Dismiss there runs
  `crew sentinel service retry`.

**What an injected sentinel can do:** write a wrong diagnosis for a finding
the host staged. It cannot reach a credential, a shell or another role's
folder. The mechanic still answers that diagnosis with its own two tools,
and under `propose` a person approves the remedy. That is today's chain,
minus the shell and the token.

## Measured: before and after

`drill/mechanic-service.sh` is operator-run on a real host. It reports memory
at wake, disk, time to first action and subscription usage for the mechanic as
a service, and, with `--before-box`, today's mechanic box. Its output is
recorded here once it has run.
