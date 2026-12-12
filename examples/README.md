# Fleet configuration

`crew` selects one fleet directory, never a mixture of files from several
directories. Search order is:

1. `CREW_CONFIG_DIR` (authoritative; an invalid value is an error)
2. `$XDG_CONFIG_HOME/crew`, or `~/.config/crew` when XDG is unset
3. the directory where `crew` was invoked
4. this shipped example directory

`fleet.roster` is the proof file. `fleet.roster` and `fleet.conf` are
required together in whichever directory is selected — this one included;
crew never borrows another fleet's participants or repository. Optional
behaviour files fall back to the matching file in this directory.

## This directory is not an operator definition

Step 4 is a **fallback**, and reaching it means nobody has configured this
host. crew says so and then does nothing irreversible (#216):

- **Mutating verbs refuse.** `new`, `create-all`, `hire`, `hire-all`, `up`,
  `down`, `upgrade` and `gold` exit non-zero naming `crew init`. Creating
  boxes and arming cron against a definition the operator never wrote is how
  an unconfigured host becomes a fleet aimed at somebody else's repositories.
- **`crew floor` refuses too**, in both processes — the CLI and `floor.py` run
  directly (#244). The console's buttons resume cron and start model sessions,
  so it belongs to the class above however much it reads like a view, and a
  `--roster` does not lift the refusal: that selects a roster file, not a
  fleet. `crew status` is the inspection surface on a host in this state.
- **Read-only verbs keep working**, because inspecting an unconfigured host is
  exactly what they are for. `crew status`, `crew profiles` and
  `crew up --dry-run` print a banner on stderr naming this directory as the
  source and stating it is not an operator definition.
- **`FLEET_REPO` here ships empty**, so even a mis-copied scaffold is aimed at
  nothing, and `fleet.conf`'s identities are illustrations marked REPLACE ME.

`crew init` seeds a new operator directory from these files; the seeded
`FLEET_REPO` is empty and the fleet stays aimed at nothing until the operator
names its repository (`crew init --fleet <id> --repo <owner/name>` names it
at once).

```text
fleet.roster              box name, agent, role, and optionally its model (model=<name>) and size (size=<size>)
fleet.conf                operator fleet values, FLEET_REPO (the fleet's one repository) among them
notify-repos.txt          additive cross-repo notification targets for a new triage box
agents/*.conf             optional operator agent profiles; same name overrides shipped
doctrine.conf             optional doctrine paths named in rendered prompts
```

## A member's model

A roster line may name the model its member runs, after the role:

```text
claude-builder   claude  builder  model=sonnet
claude-reviewer  claude  reviewer
```

- **Which duties.** Every duty the member's role does not tier itself. A role
  conf's `MODEL_<KIND>` keeps its own tier (`MODEL_HYGIENE=cheap` stays the
  small model on a member set to `opus`).
- **Which names.** Those the agent's profile offers in `BOT_CLI_MODELS`, and
  `BOT_CLI_MODEL_DEFAULT` when the line names none. `claude` offers `opus`,
  `sonnet` and `haiku`, with **`opus`** by default. Every other profile offers
  no choice yet: its members run the vendor CLI's own default, and a `model=`
  on their line is refused.
- **Where it is checked.** On a floor save, and by the box's installer at hire
  and upgrade, which refuses the install, writing nothing. A name that reaches
  a box unchecked (a hand edit staged by the tick) is never passed to the CLI:
  the member runs its default, and its log says why.
- **When it applies.** The box's engine reads its own line from the roster the
  host tick re-stages on every wake (#886), so a change reaches a hired member
  at its next wake, with no re-hire. A hire's output names the model.
- **From the floor.** A member's page sets it in **Edit**, and **Add member**
  sets it for a new one; each member card shows it.

## A member's size

A roster line may name its member's box size, after the role:

```text
claude-builder   claude  builder  size=l
claude-reviewer  claude  reviewer size=6/12GiB/80GiB
```

| preset | cpu | memory | disk | |
| --- | --- | --- | --- | --- |
| `s` | 2 | 4GiB | 30GiB | the triage role's default |
| `m` | 4 | 8GiB | 60GiB | builder and reviewer |
| `l` | 8 | 16GiB | 120GiB | |
| `xl` | 16 | 32GiB | 240GiB | |

- **A line with none** is sized by its role conf's `BOX_CPU`, `BOX_MEMORY` and
  `BOX_DISK`, as before. `crew new` mints at the line's size.
- **`crew resize <box>`** writes the line and applies it. A stopped box takes it
  at once. A running one reads PENDING until its next restart, or
  `--restart` runs one graceful restart now (a running duty finishes first).
  `crew restart` applies a pending size between its stop and its start.
- **Refused before anything is written:** a disk smaller than the box carries
  (no local driver shrinks a root), more CPUs than the host has, more memory for
  the running boxes than the host has, a disk past the whole pool. `--force`
  applies past the host anyway.
- **`crew host`** shows the host's CPUs, memory and pool beside what every box
  is allotted, and which members' sizes are pending.
- **From the floor:** a member's page has a **SIZE** section with the presets,
  custom figures, the graceful restart and the host's room.

## One fleet, one repository

A fleet works exactly one repository: `FLEET_REPO=owner/name` in its
`fleet.conf` (#1014). Every member works it — there is no per-member scope
(the `repos.d/` and `notify-repos.d/` selections are gone) — and every duty
module is bounded by it: the host writes each box's work registry,
`~/duty/repos.txt`, from `FLEET_REPO` at every hire, upgrade and wake.

Another repository is another fleet: `crew init --fleet <id> --repo
<owner/name>`. `crew init` and the floor refuse a second repository. A fleet
may still *notify* other repositories (`notify-repos.txt`); it only *works*
one.

`FLEET_REPO` replaced `repos.txt`. A fleet whose definition still carries one
does not run (`up`, `hire`, `tick` and the other verbs that start work refuse,
naming it) until `crew fleet migrate-repo` moves it: one entry moves as it is;
several are refused, naming them, until `--keep <owner/name>` picks the one the
fleet keeps and the others are made fleets of their own. A `FLEET_REPO` already
set wins: a `repos.txt` beside it that names anything else is refused the same
way until `--keep` names `FLEET_REPO`. A member with a scope of its own
(`repos.d/<box>.txt`, `notify-repos.d/<box>.txt`) would be widened to the
fleet's, so it is named and refused unless `--accept-widen`. Everything is
checked before anything is written. The old files are kept beside the
definition with a `.pre-1014` suffix.

Until then the host keeps the fleet under control rather than leaving it
working unsupervised: its tick is refused, but each running member is stopped
gracefully (its crontab commented at once, so it claims nothing new; stopped
once its run ends), and one alert is sent through the sentinel's channel.
The host's own hands — the disk guard's sleep, the memory eviction and the
mechanic's hold — still work. The migration puts the members the host stopped
back on duty; a member the operator stopped stays stopped.

The floor sets `FLEET_REPO` too, validating before it writes and recording
every write in `.registry-journal.log`. Nothing caches it: a hand edit is
picked up by the next tick and by the console without a restart.

The host atomically replaces `fleet.roster` and `fleet.conf` in a box on every
hire or upgrade. Registries follow the host only while their box copy remains
untouched. A divergent registry vetoes replacement and is named loudly.

`doctrine.conf` is resolved on the host and rides inside the staged runtime
`fleet.conf`; it does not require another box-side configuration file. Its
values are repository-relative paths used in prompts. Omitting it preserves
the shipped `AGENTS.md`, `TRIAGE.md`, `BUILDER.md`, and `REVIEWER.md` names.

`CREW_ROSTER` remains a roster-only override for drills and fixtures. It takes
precedence over the selected directory's roster but does not select a different
fleet context.

## A worked example: heavy-duty/la-familia-site

The fleet definition this engine was re-enabled for (#753, #762): a site
whose team files tickets in its admin and approves versions there, with the
operator touching nothing between the ruling and the approval. The
definition itself lives in the operator's config directory, never in this
tree; what follows is its shape, file by file, against the files the site
really has.

**`fleet.roster`** — three vendors on the panel the site declares, one triage
member, and as many builders per vendor as the subscription allows. The
site's `.github/labels.conf` names its panel (`panel=claude-bot-andresmgsl
codex-bot-andresmgsl kimi-bot-andresmgsl`) and its triage actor
(`triage-actors=dan-claude-bot`); every line here is one of those logins, one
box per identity:

```text
dan-triage        claude  triage
claude-builder-1  claude  builder
claude-builder-2  claude  builder
codex-builder     codex   builder
kimi-builder      kimi    builder
claude-reviewer   claude  reviewer
codex-reviewer    codex   reviewer
kimi-reviewer     kimi    reviewer
```

Two builders on one Claude subscription are hired into one credential pool,
`crew hire claude-builder-1 --pool claude-max` and the same for `-2` (#761),
so `crew usage --by pool` reads the quota where it is spent.

**`fleet.conf`** — its one board, the bench and the identities, and the two release tracks
the site's `release.yml` declares (`path: apps/site`, `tag-prefix: site-`;
`path: apps/admin`, `tag-prefix: admin-`). The site's cut is the engine's;
the admin's stays by hand, so its track is declared and held:

```bash
FLEET_REPO="heavy-duty/la-familia-site"
FLEET_BENCH="claude-bot-andresmgsl codex-bot-andresmgsl kimi-bot-andresmgsl"
FLEET_TRIAGE="dan-claude-bot"
FLEET_HUMAN="danmt"
RELEASE_TRACKS="heavy-duty/la-familia-site:apps/site:site- heavy-duty/la-familia-site:apps/admin:admin-:hold"
```

**`agents/`** — nothing: the shipped `shared/conf/agents/{claude,codex,kimi}.conf`
profiles are the three vendors the panel names, and the model tiers the
site's work runs at are the role confs' (`MODEL_HYGIENE=cheap`,
`MODEL_RELEASE=` top tier).

**`doctrine.conf`** — nothing: the site vendors ceremony's doctrine under the
shipped names (`AGENTS.md`, `TRIAGE.md`, `BUILDER.md`, `REVIEWER.md` in its
`.ceremony/`), at the pin its `release.yml` names, `0.7.11`.

What the site does after the engine's pull request merges is the site's,
not crew's, and the definition above assumes it is there:

- `apps/admin/lib/tickets.mjs` — a ticket's *Llevar a GitHub* opens the issue
  the triage member reads (`needs-triage` + `scope:site` or `scope:deploy`),
  and the avisos tick flips the ticket to `hecho` when the issue closes.
- `release-approve.yml` — *Publicar versión* in the admin, with the
  authenticator code, waits for CI on the release PR's bound head, merges
  it, and dispatches `build-images.yml` and `release.yml`.
- `release.yml` — ceremony's release workflow at `0.7.11`, one matrix leg
  per track, tags `site-X.Y.Z`, re-tags the image `:stable`, re-arms `main`.
- `deploy.yml` — production follows `:stable`; the release mail names the
  version once it boots.
- `apps/site/drills/README.md` — what the drill record the engine writes
  must say, and when a waiver is allowed; the approver reads that record.

The walk, door by door, with the three places a person rules, is
[shared/docs/release-cut.md](../shared/docs/release-cut.md).
