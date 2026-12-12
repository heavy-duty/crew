# crew

Crew is a general tool for running a fleet of role-focused coding agents. The
engine ships in this repository; the fleet definition belongs to the operator.
An operator can initialize a definition, edit it outside the checkout, and run
the same upstream engine without maintaining a fork:

```sh
crew init
$EDITOR "${XDG_CONFIG_HOME:-$HOME/.config}/crew/fleet.roster"
$EDITOR "${XDG_CONFIG_HOME:-$HOME/.config}/crew/fleet.conf"  # FLEET_REPO ships EMPTY — name the fleet's one repository
crew up
```

`crew init` is not optional. Without an operator definition crew falls back to
the shipped `examples/` directory, and there it refuses to create a box or arm
cron — it will only report, and it says so on every read-only verb. A scaffold
is a thing to read, not a fleet to run, so `FLEET_REPO` ships empty and the
fleet is aimed at nothing until you name its repository (#216).

A fleet works exactly ONE repository: `FLEET_REPO=owner/name` in its
`fleet.conf` (#1014). Another repository is another fleet
(`crew init --fleet <id> --repo <owner/name>`); a fleet may still *notify*
other repositories (`notify-repos.txt`). A definition from before #1014 names
its work in `repos.txt` and does not run until `crew fleet migrate-repo` moves
it to `FLEET_REPO`; one that lists several repositories is split first.

The operator definition owns fleet membership, participants, its repository,
agent profiles, and the doctrine paths named in prompts. Shipped files under
`examples/` are compatibility defaults and scaffolding, not heavy-duty policy
compiled into the engine.

A new agent profile is configuration. A new role changes the engine and its
duty lifecycle; see [#71](https://github.com/heavy-duty/crew/issues/71) for
that boundary.

`crew init [config-dir]` creates `fleet.roster`, `fleet.conf`,
`notify-repos.txt`, `doctrine.conf`, and an optional `agents/` directory. It
never overwrites an existing path. Its login list is a static reading of every
roster row; live authentication remains a manual, per-box step reported by
`crew up`.

Operator agent profiles resolve today: a profile in the config dir's
`agents/` is found by every reader (`crew profiles`, `crew new`, the console),
wins over a same-named shipped profile, and is transported to the box before
`install.sh` validates it — so a box can be hired with a vendor CLI crew has
never shipped, without forking the tree. The precedence is the point: an
operator `claude.conf` beats the shipped one, or a fleet could never adjust a
vendor it did not invent.

## Install

crew is **one service per machine** (#822). Every channel runs the same
`install.sh` as root, which lays `crew` out under `/opt/crew/versions/<version>/`,
points `current` at one, and links `/usr/local/bin/crew` through it, so releases
coexist and `crew use` switches between them. box must be installed the same
way, system-wide (box's installer run as root: `/usr/local/bin/box`), because
the `crew` account and its units run it too; setup refuses a box that is only
on your own PATH (#837). Then, once per machine:

```sh
sudo crew service setup               # the crew account and group, its box grant
                                      # (box 0.11.0), /var/lib/crew, the floor and
                                      # the schedule as systemd units — no fleet
sudo usermod -aG crew <you>           # then log in again
```

The engine — what reads the boards from the host — reads as **a GitHub App**,
never a person's login (#864). Give it one on the floor, under **Credentials →
Engine**: *Create GitHub App* runs GitHub's manifest flow (read-only
permissions; GitHub sends you back to the floor with the App and its key), and
*use an existing App* takes its ID and private key. From a shell:
`sudo crew engine set <app-id> < key.pem`. Then install the App on the fleet's
repositories. Members keep their own credentials; the App reads, it never acts.

A crew server starts with **no fleets** (#831). Open the floor (the address and
password are in `/etc/crew/floor.env`): it is **Fleet World** (#932), the host
as one place, a building per fleet. Its builder places the **Planner HQ**, the
**Sentinel watch** and the **Mechanic shop**, and a **New room** per
repository: a fleet that works that one repository. Train its members into
the room's seats. `crew init --fleet <id> --repo <owner/repo>` does the same
from a shell. On a phone, `/phone/` is the same fleets as a list. Until a
fleet exists, a verb that needs one says so and names both ways.

Everything a fleet owns belongs to the `crew` account: the definitions, stores
and credentials under `/var/lib/crew`, the boxes in its own box project, the
floor (`crew-floor.service`) and the schedule (`crew-tick`, `crew-restart` and
`crew-reset` timers). A member of the `crew` group runs `crew <verb>` as usual;
it re-runs itself as the account. `sudo crew service check` reads it all back
and `sudo crew service teardown` removes it (keeping the data). There is no
per-user mode.

- **From a checkout** — for development: run `cli/crew` against fixtures
  (`CREW_CONFIG_DIR`, `CREW_FLEETS_DIR`), as the suites and the drill do. A fleet
  that runs is installed and served by the service.

- **From the scp-able artifact** — *primary; offline, no `gh`, no `curl`, no
  network.* Each release publishes `crew-<version>.sh`: a stub with the whole
  tree appended, small enough to email
  ([#98](https://github.com/heavy-duty/crew/issues/98)), and
  `crew-<version>.sh.sha256` beside it. Copy it to the target and run it:

  ```sh
  scp crew-<version>.sh box:/tmp/     # or a USB stick, or a chat paste
  ./crew-<version>.sh                 # verifies its checksum, then installs
  ./crew-<version>.sh --check         # verify only, install nothing
  ./crew-<version>.sh --version       # identify the file without running it
  sha256sum -c crew-<version>.sh.sha256   # check the download against the release
  ```

  It verifies the payload's sha256 **before** unpacking, so a truncated or
  mangled copy refuses with a re-copy instruction before anything is written.
  `dist/make-installer.sh` builds one from any tree.

- **From a local tree or tarball** — CI and the drill install the code under
  review directly:

  ```sh
  CREW_INSTALL_SOURCE=<a crew tree or tarball> bash install.sh
  ```

- **Via `gh`** — a convenience where an authenticated `gh` is already present:
  `dist/fetch.sh [--ref latest|TAG]` resolves a release and fetches its source
  tarball through `gh` (uses the caller's existing credentials, no anonymous
  URL), then installs it.

<!-- BEGIN github-hosted channel (#171) — delete this block when crew moves off GitHub -->
- **Via `curl | bash`** — anonymous, no `gh` and no token. **This channel exists
  only while crew is hosted on GitHub**, and is removed when crew moves off it
  after `0.1.0`:

  ```sh
  curl -fsSL https://raw.githubusercontent.com/heavy-duty/crew/main/dist/curl-install.sh | bash
  CREW_REF=0.1.0 curl -fsSL … | bash   # that release, instead of the latest
  CREW_REF=main  curl -fsSL … | bash   # the development tip, a -dev version
  ```

  Unset, `CREW_REF` means the latest published release, resolved off GitHub's
  own `releases/latest` redirect — so the same command installs the same crew
  for everyone. If it cannot resolve one it refuses and says so; it never falls
  back to `main` behind your back. It asks before downloading anything, and
  `CREW_INSTALL_SOURCE` still short-circuits the network entirely.
<!-- END github-hosted channel (#171) -->


`install.sh` installs into `/opt/crew` plus `/usr/local/bin` and refuses a
non-root caller unless both `CREW_HOME` and `CREW_BIN` name a scratch prefix
(CI, the suites, the drill). The fleet is the service's, not the installer's or
any caller's. Re-running the same
version changes nothing; a new version becomes the default and names the hired
boxes to converge onto it with `crew upgrade --all` (it names them; it does not
inspect each box's engine version). `CREW_HOME` / `CREW_BIN` override either
layout; `CREW_YES=1` drives it non-interactively.

See [examples/README.md](examples/README.md) for configuration discovery and
file ownership, and [shared/README.md](shared/README.md) for engine internals.
