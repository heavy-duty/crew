# common/conf.sh — load_fleet_conf, load_conf, has_role, read_repo_list, render_prompt,
# panel_for_repo — the box's own configuration, and the files it reads to
# learn about a repository.
#
# A module of shared/lib/common.sh, which is the entry point: nothing sources
# this file directly.
#
# shellcheck shell=bash

# load_fleet_conf — shipped defaults first, operator values second. The board
# marks are a wire protocol and cannot be changed by an operator file.
# shellcheck disable=SC1091
load_fleet_conf() {
  source "$CONF_DIR/fleet.defaults.conf"
  local wire_reviewing="$MARK_REVIEWING" wire_pickup="$MARK_PICKUP"
  local wire_resume="$MARK_RESUME" wire_addressing="$MARK_ADDRESSING"
  local wire_answered="$MARK_ANSWERED" wire_handoff="$MARK_HANDOFF"
  [ ! -f "$CONF_DIR/fleet.conf" ] || source "$CONF_DIR/fleet.conf"
  MARK_REVIEWING="$wire_reviewing"
  MARK_PICKUP="$wire_pickup"
  MARK_RESUME="$wire_resume"
  MARK_ADDRESSING="$wire_addressing"
  MARK_ANSWERED="$wire_answered"
  MARK_HANDOFF="$wire_handoff"
}

# load_conf — source the box's configuration: fleet facts, then the
# instance resolution install.sh wrote (BOT_AGENT + BOT_ROLES, derived from
# fleet.roster and the box name), then the agent profile (the
# runtime) and one role profile per role (the shape of the work).
# shellcheck disable=SC1091
load_conf() {
  load_fleet_conf
  source "$CONF_DIR/instance.conf"
  # shellcheck disable=SC1090
  source "$CONF_DIR/agents/$BOT_AGENT.conf"
  local role
  for role in $BOT_ROLES; do
    # shellcheck disable=SC1090
    source "$CONF_DIR/roles/$role.conf"
  done
  export PATH="${BOT_PATH_PREPEND:+$BOT_PATH_PREPEND:}/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
  gh_shim_path
}

# gh_shim_path — a fleet that reads through the host (HOST_MIRROR=1, #1024)
# has `gh` first on PATH as crew-gh.sh: the reads it knows go to the engine
# as typed operations, the rest to the box's own gh.
# Off, the shim directory is gone and PATH is as it was.
gh_shim_path() {
  local shim="$DUTY_DIR/.gh-shim"
  if [ "${HOST_MIRROR:-}" != 1 ]; then
    rm -rf -- "$shim" 2>/dev/null || true
    return 0
  fi
  [ -x "$BIN_DIR/crew-gh.sh" ] || { warn "HOST_MIRROR=1 but $BIN_DIR/crew-gh.sh is missing — gh reads GitHub directly"; return 0; }
  mkdir -p "$shim" && ln -sfn "$BIN_DIR/crew-gh.sh" "$shim/gh" || return 0
  case ":$PATH:" in *":$shim:"*) ;; *) export PATH="$shim:$PATH" ;; esac
}

# roster_model_of ROSTER BOX — the `model=` token on BOX's roster line, or
# nothing (#915). It may stand anywhere after the role, as `creds=` does.
roster_model_of() {
  awk -v box="$2" '
    $1 == box && $1 !~ /^#/ {
      for (i = 4; i <= NF; i++) if ($i ~ /^model=/) { print substr($i, 7); exit }
      exit
    }' "$1" 2>/dev/null
}

# member_model_resolve — sets MEMBER_MODEL, the model this member's untiered
# sessions run (#915): the `model=` on its own roster line, read LIVE from the
# roster the host tick re-stages on every wake (#886), so a model changed on
# the floor applies at the next wake; else its profile's BOT_CLI_MODEL_DEFAULT.
# A member installed with no roster name (`crew new --agent … --role …`) reads
# the BOT_MODEL install.sh wrote instead. A name the profile does not offer is
# refused loudly, never passed to the CLI, and the member runs the default:
# a typo on the roster must not stop a member or buy a model nobody chose.
# Empty for a profile that declares no default and no models: its sessions
# keep the plain invocation, exactly as before #915.
# shellcheck disable=SC2034  # MEMBER_MODEL is read by session.sh's caller
member_model_resolve() {
  local named="" who="${BOT_BOX:-this member}"
  MEMBER_MODEL=""
  if [ -n "${BOT_BOX:-}" ] && [ -f "$DUTY_DIR/fleet.roster" ]; then
    named="$(roster_model_of "$DUTY_DIR/fleet.roster" "$BOT_BOX")"
  else
    named="${BOT_MODEL:-}"
  fi
  if [ -n "$named" ]; then
    if [ -z "${BOT_CLI_MODELS:-}" ]; then
      warn "member model: $who names model=$named, but agent profile ${BOT_AGENT:-unknown} offers no model choice — running its default invocation"
    else
      case " $BOT_CLI_MODELS " in
        *" $named "*) MEMBER_MODEL="$named"; return 0 ;;
      esac
      warn "member model: $who names model=$named, which agent profile ${BOT_AGENT:-unknown} does not offer ($BOT_CLI_MODELS) — running its default, ${BOT_CLI_MODEL_DEFAULT:-the plain invocation}"
    fi
  fi
  MEMBER_MODEL="${BOT_CLI_MODEL_DEFAULT:-}"
}

# report_profile_classifier_gaps BOOT_ID — once per profile per kernel boot,
# say which optional session classifiers the active profile does not provide.
# A missing hook used to look exactly like a clean signal: session_acted and
# session_terminal both degrade honestly, but nothing told the operator that
# their detectors were absent. The state records profiles as well as the boot
# because an operator can switch the profile without rebooting; switching back
# must not announce the same gap twice in one boot.
report_profile_classifier_gaps() {
  local boot_id="$1" profile="${BOT_AGENT:-unknown}"
  local state="$DUTY_DIR/.profile-classifier-hooks" tmp hook missing=""
  if [ "$(sed -n '1p' "$state" 2>/dev/null)" != "$boot_id" ]; then
    tmp="$state.tmp.$$"
    printf '%s\n' "$boot_id" >"$tmp"
    mv -f "$tmp" "$state"
  fi
  grep -Fxq "profile=$profile" "$state" 2>/dev/null && return 0
  for hook in bot_session_acted bot_session_terminal; do
    declare -F "$hook" >/dev/null 2>&1 || missing="${missing}${missing:+, }$hook"
  done
  if [ -n "$missing" ]; then
    warn "agent profile $profile missing classifier hook(s): $missing — corresponding session detector(s) disabled"
  fi
  printf 'profile=%s\n' "$profile" >>"$state"
}

has_role() {
  case " $BOT_ROLES " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

# read_repo_list FILE — one owner/repo per line; strips comments, blanks and
# whitespace; tolerates a missing trailing newline. Every consumer goes
# through here: the raw-`cat` fallback in the old notify.sh would have fed
# comment prose to `gh pr list -R` (dan-claude-bot's crew report, BAD #10).
read_repo_list() {
  [ -f "$1" ] || return 0
  # Comments stripped BEFORE whitespace: "o/r  # note" must yield "o/r",
  # not "o/r#note".
  sed -e 's/#.*$//' -e 's/[[:space:]]//g' -e '/^$/d' "$1"
}

# render_prompt FILE NAME=VALUE... — fill {{NAME}} slots in a prompt template.
# Caller pairs are applied first, so explicit values override doctrine defaults.
# Pure bash: boxes differ in installed tools (no node on kimi's, no shellcheck
# either), so the engine depends only on bash+gh+jq+git+flock+timeout.
render_prompt() {
  local file="$1" out pair name value doctrine_repo doctrine_outcome
  shift
  out="$(cat "$PROMPTS_DIR/$file")"
  doctrine_repo="${DOCTRINE_REPO:-}"
  doctrine_outcome=""
  if [ "$file" = triage.txt ] && [ -n "$doctrine_repo" ]; then
    if read_repo_list "$REPOS_FILE" | grep -Fx -- "$doctrine_repo" >/dev/null; then
      doctrine_outcome="$(render_prompt fragment-doctrine-upstream.txt \
        DOCTRINE_REPO="$doctrine_repo")"
    else
      doctrine_outcome="$(render_prompt fragment-doctrine-unlisted.txt \
        UNLISTED_DOCTRINE_REPO="$doctrine_repo")"
      # log() writes to stdout, while render_prompt is captured with $(...);
      # stderr keeps this warning in the duty log instead of in prompt prose.
      warn "doctrine upstream $doctrine_repo is absent from $REPOS_FILE; upstream duty not rendered" >&2
    fi
  fi
  # The planner's two clauses (#937): escalating work for another repository,
  # and the logins whose issues count as triage's own.
  local escalate_clause="" minters_clause=""
  if [ "$file" = triage.txt ]; then
    escalate_clause="$(render_prompt fragment-escalate.txt LABEL_CROSS_REPO="${LABEL_CROSS_REPO:-cross-repo}")"
    [ -z "${TRUSTED_MINTERS:-}" ] || minters_clause=" or by a trusted minter (${TRUSTED_MINTERS//,/, }), whose issues count as yours: bring those to the issue contract"
  fi
  # The judgment roles' rule for the bus's `ask` (#1016): when to ask
  # rather than guess, always with a recommendation.
  local ask_rules=""
  case "$file" in
    planner.txt|sentinel.txt|mechanic.txt|triage.txt)
      ask_rules="$(render_prompt fragment-ask.txt BIN="${BIN_DIR:-${DUTY_DIR:-$HOME/duty}/bin}" \
        INBOX="${DUTY_DIR:-$HOME/duty}/inbox/new")" ;;
  esac
  for pair in \
    "$@" \
    "ESCALATE_CLAUSE=$escalate_clause" \
    "TRUSTED_MINTERS_CLAUSE=$minters_clause" \
    "ASK_RULES=$ask_rules" \
    "DOCTRINE_REPO=" \
    "DOCTRINE_OUTCOME=$doctrine_outcome" \
    "DOCTRINE_ENTRYPOINT=${DOCTRINE_ENTRYPOINT:-AGENTS.md}" \
    "DOCTRINE_TRIAGE=${DOCTRINE_TRIAGE:-TRIAGE.md}" \
    "DOCTRINE_BUILDER=${DOCTRINE_BUILDER:-BUILDER.md}" \
    "DOCTRINE_REVIEWER=${DOCTRINE_REVIEWER:-REVIEWER.md}"; do
    name="${pair%%=*}"
    value="${pair#*=}"
    out="${out//"{{$name}}"/"$value"}"
  done
  printf '%s' "$out"
}

# panel_for_repo REPO DIR [AUTHOR] — the review panel of REPO as a JSON array
# of logins, author NOT yet subtracted.
#
# THE FLEET'S PANEL WINS (operator ruling on #879, 2026-11-26: "the reviewer
# panel configuration should be on the crew side, not the repo"). A non-empty
# FLEET_BENCH — the fleet's own setting, edited on the floor's Repositories
# page — is the panel for every repository the fleet works, and the
# repository's labels.conf is not read. An EMPTY FLEET_BENCH falls back to the
# repository, exactly as before #879:
#
# An optional `panel[AUTHOR]=` line wins
# over `panel=`; callers still subtract AUTHOR as a safety net.
# in the repo's own .github/labels.conf governs over any prose or hardcoded
# list — rig#120 shipped a kimi-less panel from a stale hardcoded roster.
# Resolution order: local clone (any default branch name), then the contents
# API (covers repos not yet cloned — the first tick must not run on the
# fallback bench when a panel= line exists), then FLEET_BENCH.
panel_for_repo() {
  local repo="$1" dir="$2" author="${3:-}" conf="" line=""
  local bench="${FLEET_BENCH:-}"
  if [ -n "${bench// /}" ]; then
    # shellcheck disable=SC2086  # word splitting of the bench list is the point
    printf '%s\n' $bench | jq -R . | jq -cs .
    return 0
  fi
  if [ -d "$dir/.git" ]; then
    conf="$(git -C "$dir" show 'origin/HEAD:.github/labels.conf' 2>/dev/null || true)"
    [ -n "$conf" ] || conf="$(git -C "$dir" show 'origin/main:.github/labels.conf' 2>/dev/null || true)"
  fi
  if [ -n "$author" ]; then
    line="$(printf '%s\n' "$conf" | awk -v key="panel[$author]=" 'index($0,key)==1 { print; exit }')"
  fi
  [ -n "$line" ] || line="$(printf '%s\n' "$conf" | grep -m1 '^panel=' || true)"
  if [ -z "$line" ]; then
    conf="$(gh api "repos/$repo/contents/.github/labels.conf" --jq .content 2>/dev/null \
      | base64 -d 2>/dev/null || true)"
    if [ -n "$author" ]; then
      line="$(printf '%s\n' "$conf" | awk -v key="panel[$author]=" 'index($0,key)==1 { print; exit }')"
    fi
    [ -n "$line" ] || line="$(printf '%s\n' "$conf" | grep -m1 '^panel=' || true)"
  fi
  if [ -n "$line" ]; then
    printf '%s' "${line#*=}" | tr ', ' '\n' | sed '/^$/d' | jq -R . | jq -cs .
  else
    # shellcheck disable=SC2086  # word splitting of the bench list is the point
    printf '%s\n' $FLEET_BENCH | jq -R . | jq -cs .
  fi
}
