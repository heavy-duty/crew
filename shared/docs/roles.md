# Crew's roles

Who does what on a crew host, what each one may read and write, how it wakes,
and how it looks on the floor. The design reference for the floor and its
prototypes. Epic heavy-duty/crew#934; the chairs come from #697.

## The layering

The operator decides **strategy** and does not micromanage below it.
**Operations** turn strategy into a plan and keep it running; **tactics** are
the work inside one repository; **sustainment** keeps the machine healthy
underneath.

| Layer | Role | Clock | Embodiment |
| --- | --- | --- | --- |
| strategy | the operator | — | — |
| operations: the plan | **planner** | daily, and on approvals | the planner droid, at its desk in the **planner** building of Fleet World |
| operations: the day | **foreman** (0.1.5) | minutes | a projection in every view, full-screen on the wall: no droid, no room |
| tactics | **triage, builder, reviewer** | the tick | one role droid per member (a triage, a builder, a reviewer: the role picks the droid, never the vendor), in its fleet's room — one repository per room, one role per member |
| sustainment | **instruments** (code) | every tick | the sentinel's gauges: no unit |
| sustainment | **sentinel** | on a finding | the sentinel droid, in the **sentinel** building |
| sustainment | **mechanic** | on a diagnosis that needs action | the mechanic droid, in the **mechanic** building |

## The chairs

The planner, the sentinel and the mechanic are **chairs**: the one member of a
reserved, host-level fleet named after it (`crew planner|sentinel|mechanic
init`). A chair is not a project fleet: it has no share of the host and no
fleet cap, the scheduler admits it first, never stops it for room or
idleness, and its memory comes off the budget before the fleets'. Each one's
own repository goes first in its `repos.txt` (heavy-duty/log by default; the
chairs tell their records apart by label). Every chair is a full member
otherwise: hire, credentials and the pool, its member console in the world, Messages.

### Planner (#938)

- **Reads:** its repository, and every project fleet's repositories.
- **Writes:** intent only. Cross-repo plans (an epic in its repository,
  children filed `needs-triage` in each repository with `Blocked by
  owner/repo#N` between them), follow-ups when one repository breaks or
  unblocks another, `priority:p0`–`p3` moves, the order of releases, routing
  `cross-repo` items into the repository that owns them, a weekly digest with
  the week's spend, and a `decision` record for every call.
- **Never:** makes an issue `ready`, assigns, reviews, merges, cuts a release,
  or touches a box, a credential or the policy.
- **Wakes on:** `escalation#` (an issue labelled `cross-repo` in any fleet's
  repository), `log#` (its own repository moving: a request, an `approved`
  proposal), `plan#daily` (from `PLANNER_PLAN_HOUR`), Messages.
- **Autonomy:** `PLANNER_AUTONOMY=propose` (default): a plan, a cross-repo
  child or a priority move of more than one step is a `proposal` until
  `approved`. `direct` lifts that for plans and routing.
- Routing `cross-repo` items and answering Messages move to the foreman in 0.1.5.

### Instruments (#941)

Code in the host tick, after its host pass (`fleet-floor/server/floor/
sentinel.py`); no session. Each finding is `kind:subject` with a severity,
since, evidence, and whether it needs a person; one alert when it opens and
one when it clears, never per tick.

| Finding | Fires when |
| --- | --- |
| `limited` | a login is LIMITED: its lane, its reset |
| `budget-spent` | a lane's last run skipped for budget |
| `dying-at-launch` | five or more sessions on a box in 24 h ended in under 10 s |
| `silent` | an awake box's last tick is over 15 minutes old |
| `held-long` | a candidate held for 24 host passes (about two hours) |
| `unreachable` | a box's pulls failed for 30 minutes |
| `board-unreadable` | a repository unreadable for `TICK_BLIND_TICKS` ticks |
| `over-budget` | the host's awake memory over its budget |
| `spend-spike` | a member's 24 h tokens over 3× its daily median, and over 1M |
| `account-near-limit` | an account's 7-day tokens at 90% of what it had used when it last hit its limit |

### Sentinel (#941)

- **Reads:** everything the host stages for it with a finding: the box's duty
  log and sessions, the account's spend and limit history, the scheduler's
  reason.
- **Writes:** one **diagnosis** per finding (an issue labelled `diagnosis`):
  what is wrong, what it checked and ruled out, and a verdict, `no-action` or
  **`needs-action`** with the remedy it recommends, or `needs-human`.
- **Never:** acts, or has access to an action.
- **Wakes on:** `finding#<kind>:<subject>`, new or changed.
- **As a service** (#994): its own MCP server (one tool, `diagnose`), no
  shell, its own unix user; the engine opens or updates each diagnosis as
  its App — [role-services.md](role-services.md).

### Mechanic (#942)

- **Reads:** only diagnoses labelled `needs-action`: their text, no metric,
  log or store.
- **Writes:** one remedy per diagnosis, ending in one line from a fixed list:
  `crew-action: hold <box> <lane> until <time>`, `restart <box>`, `restage
  <box>`, `drain <box>`, or `none`.
- **Never:** runs anything itself. **The host runs the action**
  (`remedy_pass`), checked against the list and the project fleets' rosters,
  once the diagnosis is `approved` (`MECHANIC_AUTONOMY=propose`, the default)
  or at once under `ring1`; it comments what happened and closes the issue.
- **Wakes on:** `remedy#<repo>#<n>`.
- **As a service** (#994): its own MCP server, no shell, its own unix user —
  [role-services.md](role-services.md).

### Foreman (0.1.5)

The operator's single contact: speaks **Needs you**, prepares merges, takes
rulings, and can act on the host as an operator can. Not built yet.

## The project fleets

Unchanged by #934, except that triage resolves `Blocked by owner/repo#N` in
another repository, labels work that belongs elsewhere `cross-repo` instead of
acting there, and treats `TRUSTED_MINTERS` (the planner's login) as its own.

## Needs you (#943)

One list, at the top of every fleet's dock: planner proposals, mechanic
remedies awaiting approval, and sentinel findings that need a person, each
with its source, a link and **Approve** or **Dismiss** (a finding stays
dismissed until it clears and opens again). The foreman will speak it.

## Spend (#944)

`crew usage --json` reads every fleet's store: 24 h and 7 d by fleet, member,
role and account, tokens by class, cost by the rate card (unpriced apart),
each account's limit history, and sessions dying at launch. The agents run on
subscription accounts, so an account's **weekly limit** is what stops work;
dollars are the rate card's reading. The floor shows it on the Host tab, in a
member's console and on a building's console; `FLEET_DAILY_TOKENS` (off by default)
holds a fleet's candidates past its daily tokens, never `attention`.

## Pressure (#945-#948)

Every host pass is history (`sched/history.sqlite`, 30 days). `crew pressure`
and the Host tab's **Pressure** panel read it: box-hours held by what held
them (memory, CPU, a box cap, a fleet's daily tokens, a LIMITED login), time
from a reason to its member awake by class, awake and idle memory against the
budget, stops for room and boot time; beside each login's headroom, this
week's tokens against the week it last hit its limit. `crew flow` adds the
work's own pace off the engine's App: lead time from `ready` to merged,
review rounds, CI wait and cost per merged PR. The foreman will read the same
numbers; the sentinel's `held-long` and `account-near-limit` are their alarms.
