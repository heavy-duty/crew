#!/usr/bin/env python3
"""The engine is down (#985), offline: the tick's notes (maintain.health_step,
maintain.health_note) and the sentinel's engine-down finding
(maintain.findings, sentinel.run). Beyond the list below: the three rules
(misses however far apart, the fleet-wide all-failed rule for 8, 44 and 100
repositories, no step of the fleet), a healthy big fleet never alerting,
staleness by each fleet's reach, and each fleet's step its own.

Covered: what a note records for a pass that ran (exit 0 or 1), one that
did not (2, 4, killed), a refusal with and without its driver, another
driver, and exit 3; a note that cannot be written never raising; which
repositories are judged (a scheduled fleet's registry, last read as
driver=crew; never a fleet with HOST_SCHEDULE=off, another driver, or a
repository gone from the registry); the threshold, from the last pass that
ran or, never having run, from the first failure; the reason said (the
pass's error, or no step at all); the finding critical, needing a human,
naming its fleet and the two ways out; and through sentinel.run, opened
once, kept, and cleared when a pass runs.
"""

import json
import os
import shutil
import sys
import tempfile
import time

TMP = tempfile.mkdtemp(prefix="crew-enginedown-test.")
STATE = os.path.join(TMP, "state")
os.environ["CREW_HOST_STATE_DIR"] = STATE
os.environ["CREW_ENGINE_DIR"] = os.path.join(STATE, "engine")
os.environ.pop("CREW_MAINTAIN_DIR", None)
os.environ["CREW_CONFIG_DIR"] = os.path.join(TMP, "config")
os.environ["CREW_FLEETS_DIR"] = os.path.join(TMP, "no-fleets")
os.environ["CREW_ETC_DIR"] = os.path.join(TMP, "etc")
os.makedirs(os.environ["CREW_CONFIG_DIR"])
for name in ("fleet.roster", "fleet.conf"):
    open(os.path.join(os.environ["CREW_CONFIG_DIR"], name), "w").close()

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(os.path.dirname(HERE), "server"))
from floor import maintain, sentinel  # noqa: E402

failures = []
passed = 0


def t(name, want, got):
    global passed
    if want == got:
        passed += 1
        print("ok   enginedown: " + name)
    else:
        failures.append(name)
        print("FAIL enginedown: %s  — expected [%r] got [%r]" % (name, want, got))


# What each fixture fleet's timer reaches, by its directory. A fleet works ONE
# repository (#1014), so `scheduled_repos` reads one per fleet — asserted on
# real definitions below. The engine-down rules themselves are over a mapping
# of repositories to fleets, and the cases after that drive them with several
# repositories to one fleet (the fleet-wide rule at scale), so the mapping is
# handed to them from here rather than from definitions that can no longer
# say it.
REACH = {}


def fleet(name, repos, conf=""):
    d = os.path.join(TMP, "fleets", name)
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, "fleet.conf"), "w") as f:
        f.write(conf + ("FLEET_REPO=%s\n" % repos[0] if repos else ""))
    REACH[d] = (repos, "HOST_SCHEDULE=off" in conf and not conf.lstrip().startswith("#"))
    return d


def reach_map(fleets):
    """{repo (lower): fleet} over REACH, first fleet by name, as scheduled_repos
    orders it."""
    out = {}
    for name, d in sorted(fleets.items()):
        repos, off = REACH.get(d, ([], False))
        if off:
            continue
        for r in repos:
            out.setdefault(r.split("#", 1)[0].strip().lower(), name)
    return out


def rec(exit_code, repo="acme/site"):
    return {"repo": repo, "scope": "repo", "mode": "incremental", "ceremony": "0.8.0", "exit": exit_code,
            "result": maintain.EXIT_WORDS.get(exit_code, "killed"), "secs": 1, "api_core": 1,
            "api_graphql": 0, "failed_steps": []}


def first(found):
    """The first finding, or an empty one: a missing finding fails its
    assertion instead of crashing the suite."""
    return found[0] if found else {"what": "", "evidence": {}, "kind": None, "severity": None, "human": None,
                                   "fleet": None, "subject": None}


def reset():
    shutil.rmtree(os.path.join(STATE, "maintain"), ignore_errors=True)


T0 = 1_800_000_000
DOWN = maintain.ENGINE_DOWN_S


def main():
    # --- the notes ------------------------------------------------------------------------
    reset()
    maintain.health_note("Acme/Site", T0, rec=rec(0))
    n = maintain.health()["acme/site"]
    t("note-a-pass-that-ran", {"repo": "Acme/Site", "attempt": T0, "ran": T0, "driver": "crew"}, n)
    maintain.health_note("acme/site", T0 + 60, rec=rec(1))
    t("note-exit-1-ran-too", T0 + 60, maintain.health()["acme/site"]["ran"])
    for code in (2, 4, 124):
        reset()
        maintain.health_note("acme/site", T0, rec=rec(0))
        maintain.health_note("acme/site", T0 + 60, rec=rec(code))
        n = maintain.health()["acme/site"]
        t("note-exit-%d-did-not-run" % code, (T0, T0 + 60, T0 + 60, True),
          (n.get("ran"), n.get("attempt"), n.get("failing_since"), n.get("error", "").startswith("acme/site: maintain")))
    maintain.health_note("acme/site", T0 + 120, error="GitHub could not be reached")
    n = maintain.health()["acme/site"]
    t("note-failing-since-holds-the-first-failure", (T0 + 60, "GitHub could not be reached", "crew"),
      (n["failing_since"], n["error"], n["driver"]))
    maintain.health_note("acme/site", T0 + 180, rec=rec(0))
    n = maintain.health()["acme/site"]
    t("note-a-pass-that-ran-clears-the-failure", (T0 + 180, None, None),
      (n["ran"], n.get("error"), n.get("failing_since")))

    reset()
    maintain.health_note("acme/new", T0, driver="crew", error="ceremony pin 0.7.14 is older than 0.8.0")
    maintain.health_note("acme/unread", T0, error="could not read .github/labels.conf (503: x)")
    maintain.health_note("acme/actions", T0, rec={"repo": "acme/actions", "skipped": "driver=actions"})
    maintain.health_note("acme/three", T0, rec=rec(3, "acme/three"))
    h = maintain.health()
    t("note-a-refusal-with-its-driver", ("crew", None, T0), (h["acme/new"]["driver"], h["acme/new"].get("ran"),
                                                             h["acme/new"]["failing_since"]))
    t("note-a-refusal-without-a-driver-names-none", None, h["acme/unread"].get("driver"))
    t("note-another-driver", ("actions", None), (h["acme/actions"]["driver"], h["acme/actions"].get("error")))
    t("note-exit-3-is-not-crew", True, h["acme/three"]["driver"].startswith("not crew"))
    maintain.health_note("acme/site", T0, rec=rec(0))
    maintain.health_note("acme/site", T0 + 60, error="x" * 1000)
    t("note-an-error-is-capped", maintain.HEALTH_ERROR_MAX, len(maintain.health()["acme/site"]["error"]))
    maintain.health_note("acme/site", T0 + 120, error="the token was not minted")
    t("note-a-refusal-keeps-the-driver-read-before", "crew", maintain.health()["acme/site"]["driver"])

    reset()
    os.makedirs(os.path.join(STATE, "maintain"))
    os.makedirs(os.path.join(STATE, "maintain", "health.json"))       # a directory: the write fails
    try:
        maintain.health_note("acme/site", T0, rec=rec(0))
        t("note-that-cannot-be-written-never-raises", True, True)
    except Exception as e:                                              # noqa: BLE001
        t("note-that-cannot-be-written-never-raises", True, repr(e))
    reset()

    # --- misses: attempts in a row without a pass -----------------------------------------
    reset()
    maintain.health_note("acme/site", T0, rec=rec(0))
    for i, code in enumerate((4, 2)):
        maintain.health_note("acme/site", T0 + 300 * (i + 1), rec=rec(code))
    t("note-misses-count-attempts", 2, maintain.health()["acme/site"]["misses"])
    maintain.health_note("acme/site", T0 + 900, rec=rec(0))
    t("note-a-pass-resets-misses", None, maintain.health()["acme/site"].get("misses"))

    # --- which repositories are judged ------------------------------------------------------
    one = {"alpha": fleet("one-alpha", ["Acme/Site"]),
           "beta": fleet("one-beta", ["beta/off"], conf="HOST_SCHEDULE=off\n"),
           "gamma": fleet("one-gamma", ["gamma/web"], conf="# HOST_SCHEDULE=off is not set here\n"),
           "zeta": fleet("one-zeta", ["acme/site"])}
    t("scheduled-repos-one-per-scheduled-fleet-first-fleet-by-name",
      {"acme/site": "alpha", "gamma/web": "gamma"}, maintain.scheduled_repos(one))
    fleets = {"alpha": fleet("alpha", ["acme/site", "Acme/New  # moved last week", "acme/actions", "both/repo"]),
              "beta": fleet("beta", ["beta/off"], conf="HOST_SCHEDULE=off\n"),
              "gamma": fleet("gamma", ["gamma/web"], conf="# HOST_SCHEDULE=off is not set here\n"),
              "zeta": fleet("zeta", ["both/repo"])}
    maintain.scheduled_repos = reach_map
    t("reach-map-of-scheduled-fleets-first-fleet-by-name",
      {"acme/site": "alpha", "acme/new": "alpha", "acme/actions": "alpha", "both/repo": "alpha", "gamma/web": "gamma"},
      maintain.scheduled_repos(fleets))

    def ids(now):
        return sorted(f["subject"] for f in maintain.findings(STATE, fleets, now))

    def steps(first, last, repo="acme/site", every=1, outcome=None, fleet="alpha", reach=None):
        """A step of FLEET every STEP_S from FIRST to LAST, given REACH (REPO
        alone by default); REPO attempted on every EVERY-th."""
        for i, at in enumerate(range(first, last + 1, maintain.STEP_S)):
            maintain.health_step(fleet, reach if reach is not None else [repo], at)
            if i % every == 0:
                note(repo, at, outcome(at) if outcome else rec(0))

    def note(repo, at, o):
        if isinstance(o, dict):
            maintain.health_note(repo, at, rec=o)
        else:
            maintain.health_note(repo, at, driver="crew", error=o)

    M = maintain.DOWN_MARGIN_S
    t("margin-is-down-plus-a-step", maintain.ENGINE_DOWN_S + maintain.STEP_S, M)

    # Healthy, every step and every third step: nothing, ever.
    reset()
    steps(T0, T0 + 6 * 3600)
    t("healthy-every-step-never-opens", [], ids(T0 + 6 * 3600 + 299))
    reset()
    flaps = set()
    for at in range(T0, T0 + 6 * 3600, maintain.STEP_S):
        maintain.health_step("alpha", ["acme/site"], at)
        if (at - T0) // maintain.STEP_S % 3 == 0:
            maintain.health_note("acme/site", at, rec=rec(0))
        for probe in (at, at + 150, at + 299):
            flaps.update(ids(probe))
    t("a-third-step-rotation-repository-never-flaps", set(), flaps)

    # Two exit-4s (a --pr burst holding the lock): never opens, whatever the clock says.
    reset()
    steps(T0, T0 + 900, outcome=lambda at: rec(0) if at == T0 else rec(4) if at in (T0 + 300, T0 + 600) else rec(0))
    t("two-exit-4s-never-open", [], ids(T0 + 600 + M))
    reset()
    steps(T0, T0 + 600, outcome=lambda at: rec(0) if at == T0 else rec(4))
    maintain.health_step("alpha", ["acme/site"], T0 + 900)
    maintain.health_step("alpha", ["acme/site"], T0 + 1200)
    maintain.health_step("alpha", ["acme/site"], T0 + 1500)
    t("two-misses-past-the-margin-still-do-not-open", [], ids(T0 + 1500))

    # Three failed attempts in a row AND the margin.
    reset()
    steps(T0, T0 + 1200, outcome=lambda at: rec(0) if at == T0 else "GitHub could not be reached (timed out)")
    t("three-misses-within-the-margin-do-not-open", [], ids(T0 + M - 1))
    f = maintain.findings(STATE, fleets, T0 + M)
    t("misses-and-the-margin-open", ["acme/site"], [x["subject"] for x in f])
    f = first(f)
    t("finding-critical-for-a-human-in-its-fleet", ("engine-down", "critical", True, "alpha"),
      (f["kind"], f["severity"], f["human"], f["fleet"]))
    t("finding-says-the-attempts-and-the-reason", True,
      "its last 4 attempts failed, the last: GitHub could not be reached (timed out)" in f["what"])
    t("finding-names-both-ways-out", (True, True),
      ("dispatch the sweep from its Actions tab" in f["what"], "set driver=actions" in f["what"]))
    t("finding-says-how-long", True, "not maintained acme/site for 20 min" in f["what"])
    t("finding-evidence", {"last_ran": T0, "last_attempt": T0 + 1200, "last_step": T0 + 1200,
                           "failing_since": T0 + 300, "misses": 4, "fleet_failures": 4,
                           "error": "GitHub could not be reached (timed out)", "down_after_s": M}, f["evidence"])

    # Misses count however far apart the attempts are (a slow rotation).
    reset()
    steps(T0, T0 + 4 * 3600, every=12, outcome=lambda at: rec(0) if at == T0 else rec(2),
          reach=["acme/site", "acme/new"])
    t("misses-an-hour-apart-still-count", ["acme/site"], ids(T0 + 3 * 3600 + 1))

    # No step at all: the notes stop; opens on time alone.
    reset()
    steps(T0, T0)
    t("no-step-within-the-margin", [], ids(T0 + M - 1))
    f = maintain.findings(STATE, fleets, T0 + M)
    t("no-step-past-the-margin-opens", (["acme/site"], True, True),
      ([x["subject"] for x in f], "no maintain step has run for it for 20 min" in first(f)["what"],
       "crew-maintain.timer" in first(f)["what"]))
    reset()
    maintain.health_note("acme/site", T0, driver="crew", error="x")
    maintain.health_note("acme/site", T0 + 1, driver="crew", error="x")
    maintain.health_note("acme/site", T0 + 2, driver="crew", error="x")
    t("notes-with-no-step-ever-are-not-judged", [], ids(T0 + 10 * M))

    # Never ran since it moved: from its first failure.
    reset()
    steps(T0, T0 + 900, repo="acme/new", outcome=lambda at: "ceremony pin 0.7.14 is older than 0.8.0")
    got = maintain.findings(STATE, fleets, T0 + M)
    t("never-ran-opens-from-the-first-failure", (["acme/new"], True, True),
      ([x["subject"] for x in got], "never maintained acme/new" in first(got)["what"],
       "older than 0.8.0" in first(got)["what"]))

    # Not judged: another driver, an unscheduled fleet, a repository gone from the registry.
    reset()
    for repo, o, fl in (("acme/actions", {"repo": "acme/actions", "skipped": "driver=actions"}, "alpha"),
                        ("beta/off", "x", "beta"), ("gone/away", "x", "gone")):
        steps(T0, T0 + 1500, repo=repo, outcome=lambda at, o=o: o, fleet=fl)
    t("not-judged-other-driver-unscheduled-or-gone", [], ids(T0 + 1500 + M))
    t("findings-no-notes-no-findings", [], maintain.findings(os.path.join(TMP, "nowhere"), fleets, T0))

    # --- an outage that slows the step: the fleet-wide rule -------------------------------
    for n_repos, per_step in ((8, 2), (44, 11), (100, 11)):
        reset()
        repos = ["acme/r%03d" % i for i in range(n_repos)]
        big = {"big": fleet("big", repos)}
        maintain.health_step("big", repos, T0)
        for r in repos:
            maintain.health_note(r, T0, rec=rec(0, r))
        nxt, opened_at, said = 0, None, ""
        for at in range(T0 + 300, T0 + 3 * 3600, maintain.STEP_S):
            maintain.health_step("big", repos, at)
            for _ in range(per_step):
                maintain.health_note(repos[nxt % n_repos], at, driver="crew",
                                     error="GitHub could not be reached (timed out)")
                nxt += 1
            found = maintain.findings(STATE, big, at + 299)
            if opened_at is None and len(found) == n_repos:
                opened_at, said = at + 299, first(found)["what"]
        t("outage-%d-repos-all-alert-within-25-min" % n_repos, True,
          opened_at is not None and opened_at - (T0 + 300) <= 25 * 60)
        t("outage-%d-repos-says-the-fleet" % n_repos, True,
          opened_at is not None and "every attempt in its fleet has failed for" in said)

    reset()
    repos = ["acme/r%03d" % i for i in range(100)]
    big = {"big": fleet("big", repos)}
    flaps, nxt = set(), 0
    for at in range(T0, T0 + 6 * 3600, maintain.STEP_S):
        maintain.health_step("big", repos, at)
        for _ in range(8):                                  # each repository reached about once an hour
            maintain.health_note(repos[nxt % 100], at, rec=rec(0, repos[nxt % 100]))
            nxt += 1
        flaps.update(f["subject"] for f in maintain.findings(STATE, big, at + 299))
    t("a-healthy-big-fleet-reaching-each-repo-hourly-never-alerts", set(), flaps)

    reset()
    big = {"big": fleet("big", ["acme/r000", "acme/r001"])}
    maintain.health_step("big", ["acme/r000", "acme/r001"], T0)
    maintain.health_note("acme/r000", T0, rec=rec(0, "acme/r000"))
    maintain.health_note("acme/r001", T0, rec=rec(0, "acme/r001"))
    for at in range(T0 + 300, T0 + 3600, maintain.STEP_S):
        maintain.health_step("big", ["acme/r000", "acme/r001"], at)
        maintain.health_note("acme/r000", at, driver="crew", error="x")
        maintain.health_note("acme/r001", at, rec=rec(0, "acme/r001"))
    t("one-pass-anywhere-in-the-fleet-keeps-the-fleet-rule-shut", ["acme/r000"],
      sorted(f["subject"] for f in maintain.findings(STATE, big, T0 + 3600)
             if "its last" in f["what"]))
    t("and-only-the-failing-repository-opens", ["acme/r000"],
      sorted(f["subject"] for f in maintain.findings(STATE, big, T0 + 3600)))

    # The fleet rule waits the margin too: an outage minutes old opens nothing,
    # even for repositories the rotation last reached an hour ago.
    reset()
    repos = ["acme/r%03d" % i for i in range(100)]
    big = {"big": fleet("big", repos)}
    nxt = 0
    for at in range(T0, T0 + 2 * 3600, maintain.STEP_S):
        maintain.health_step("big", repos, at)
        for _ in range(8):
            maintain.health_note(repos[nxt % 100], at, rec=rec(0, repos[nxt % 100]))
            nxt += 1
    for at in range(T0 + 2 * 3600, T0 + 2 * 3600 + 601, maintain.STEP_S):
        maintain.health_step("big", repos, at)
        for _ in range(8):
            maintain.health_note(repos[nxt % 100], at, driver="crew", error="x")
            nxt += 1
    t("an-outage-minutes-old-opens-nothing", [], [f["subject"] for f in maintain.findings(STATE, big, T0 + 2 * 3600 + 700)])

    # Another driver's skip is no evidence about the engine: it never resets the fleet rule.
    reset()
    repos = ["acme/r%03d" % i for i in range(20)] + ["acme/actions"]
    big = {"big": fleet("big", repos)}
    maintain.health_step("big", repos, T0)
    for r in repos[:20]:
        maintain.health_note(r, T0, rec=rec(0, r))
    for i, at in enumerate(range(T0 + 300, T0 + 2400, maintain.STEP_S)):
        maintain.health_step("big", repos, at)
        maintain.health_note(repos[i], at, driver="crew", error="x")
        maintain.health_note("acme/actions", at, rec={"repo": "acme/actions", "skipped": "driver=actions"})
    t("another-driver's-skip-never-resets-the-fleet-rule", 20, len(maintain.findings(STATE, big, T0 + 2400)))

    # A repository in two fleets: the live fleet's step decides, not the dead one's.
    reset()
    maintain.health_step("alpha", ["both/repo"], T0)
    maintain.health_step("zeta", ["both/repo"], T0)
    maintain.health_note("both/repo", T0 - 60, rec=rec(0, "both/repo"))
    maintain.health_note("both/repo", T0, driver="crew", error="x")
    for at in range(T0 + 300, T0 + 2 * M, maintain.STEP_S):          # zeta's timer died; alpha's steps go on
        maintain.health_step("alpha", ["both/repo", "acme/site"], at)
        maintain.health_note("acme/site", at, rec=rec(0))
    t("a-repository-in-two-fleets-follows-the-live-step", [], ids(T0 + 2 * M))

    # A repository moved from a fleet in an outage (then off the schedule) to a
    # healthy one: the stopped fleet's counters no longer speak for it.
    reset()
    moved = {"a": fleet("a", ["acme/moved", "acme/ok"]), "b": fleet("b", ["acme/other"])}
    maintain.health_step("b", ["acme/moved", "acme/other"], T0)
    maintain.health_note("acme/moved", T0, rec=rec(0, "acme/moved"))
    for at in range(T0 + 300, T0 + 1800, maintain.STEP_S):          # b's outage
        maintain.health_step("b", ["acme/moved", "acme/other"], at)
        maintain.health_note("acme/other", at, driver="crew", error="x")
    later = T0 + 1500 + M                                             # b stopped stepping after T0 + 1500
    for at in range(T0 + 1500, later, maintain.STEP_S):
        maintain.health_step("a", ["acme/ok"], at)
        maintain.health_note("acme/ok", at, rec=rec(0, "acme/ok"))
    maintain.health_note("acme/other", later - 60, driver="crew", error="x")   # health_note still counts it in b
    maintain.health_step("a", ["acme/ok", "acme/moved"], later)       # acme/moved joins healthy a
    t("a-repository-moved-to-a-healthy-fleet-does-not-alert-on-its-first-step", [],
      [f["subject"] for f in maintain.findings(STATE, moved, later + 1) if f["subject"] == "acme/moved"])
    t("while-b-still-stepped-its-outage-spoke-for-it", ["acme/moved"],
      [f["subject"] for f in maintain.findings(STATE, moved, T0 + 1500 + 60) if f["subject"] == "acme/moved"])
    maintain.health_step("a", ["acme/ok", "acme/moved"], later + 8 * 86400)
    t("reach-unstepped-for-a-week-is-dropped", ["a"], sorted(maintain.health_doc()["reach"]))

    # A fleet's first step keeps the notes it finds.
    reset()
    maintain.health_note("acme/site", T0, driver="crew", error="x")
    maintain.health_step("alpha", ["acme/site"], T0 + 1)
    t("a-fleet's-first-step-keeps-the-notes", 1, (maintain.health().get("acme/site") or {}).get("misses"))

    # --- staleness by reach, not time --------------------------------------------------------
    reset()
    steps(T0, T0 + 600, outcome=lambda at: "x", reach=["acme/site", "acme/new"])
    for at in range(T0 + 900, T0 + 6 * 3600, maintain.STEP_S):   # the registry dropped acme/site
        maintain.health_step("alpha", ["acme/new"], at)
        maintain.health_note("acme/new", at, rec=rec(0, "acme/new"))
    t("a-repository-out-of-its-fleet's-reach-is-not-judged", [], ids(T0 + 6 * 3600))
    maintain.health_step("alpha", ["acme/site", "acme/new"], T0 + 6 * 3600 + 300)
    n = maintain.health().get("acme/site")
    t("back-in-the-reach-starts-afresh", ({"driver": "crew", "attempt": T0 + 600, "repo": "acme/site"}, []),
      (n, ids(T0 + 6 * 3600 + 301)))
    maintain.health_note("acme/site", T0 + 6 * 3600 + 300, driver="crew", error="x")
    n = maintain.health().get("acme/site") or {}
    t("back-in-the-reach-counts-from-one", (1, T0 + 6 * 3600 + 300, None),
      (n.get("misses"), n.get("failing_since"), n.get("ran")))

    reset()
    steps(T0, T0 + 600, outcome=lambda at: rec(0) if at == T0 else "x")
    maintain.health_step("alpha", ["acme/site"], T0 + 600 + M)          # the fleet's step back after a gap
    t("a-fleet-back-after-the-margin-keeps-its-notes-and-restarts-its-counters",
      (2, T0, 0, None), (maintain.health()["acme/site"].get("misses"), maintain.health()["acme/site"].get("ran"),
                         maintain.health_doc()["reach"]["alpha"]["failures"],
                         maintain.health_doc()["reach"]["alpha"]["failing_since"]))
    t("a-fleet-back-is-judged-at-once-on-its-notes-not-its-old-counters", [], ids(T0 + 600 + M + 1))

    reset()
    maintain.health_step("alpha", ["acme/site"], T0)
    maintain.health_note("acme/site", T0, rec=rec(0))
    maintain.health_step("alpha", ["acme/site"], T0 + 2 * 86400)
    t("a-note-two-days-unattempted-is-kept", True, "acme/site" in maintain.health())
    maintain.health_step("alpha", ["acme/site"], T0 + 8 * 86400)
    t("a-note-unattempted-for-a-week-is-dropped", [], sorted(maintain.health()))

    # --- each fleet's step is its own ---------------------------------------------------------
    reset()
    shutil.rmtree(os.path.join(STATE, "sentinel"), ignore_errors=True)
    two = {"alpha": fleets["alpha"], "gamma": fleets["gamma"]}
    maintain.health_step("alpha", ["acme/site"], T0)
    maintain.health_step("gamma", ["gamma/web"], T0)
    maintain.health_note("acme/site", T0, rec=rec(0))
    maintain.health_note("gamma/web", T0, rec=rec(0, "gamma/web"))
    out, opened, _ = sentinel.run(two, STATE, {}, now=T0 + M)       # the timer died after T0
    t("timer-dead-both-fleets-open", ["engine-down:acme/site", "engine-down:gamma/web"], sorted(out))
    for at in (T0 + M + 60, T0 + M + 360):                           # hand runs: crew maintain, fleet alpha
        maintain.health_step("alpha", ["acme/site"], at)
        maintain.health_note("acme/site", at, rec=rec(0))
    out, opened, cleared = sentinel.run(two, STATE, {}, now=T0 + M + 400)
    t("a-hand-run-for-one-fleet-clears-only-it", (["engine-down:acme/site"], ["engine-down:gamma/web"]),
      ([f["id"] for f in cleared], sorted(out)))
    t("the-other-fleet-keeps-its-alert-state", ([], "%s" % out.get("engine-down:gamma/web", {}).get("since")),
      ([f["id"] for f in opened], "%s" % out.get("engine-down:gamma/web", {}).get("since")))

    # --- every refusal after a crew read carries the driver -------------------------------
    saved = (maintain.read_file, maintain.engine.repo_token)

    def fake_read(rel):
        def read(repo, path, token, deadline=None, ref=None):
            if path.endswith("labels.conf"):
                return "driver=crew\n"
            if isinstance(rel, Exception):
                raise rel
            return rel
        return read
    pin = "uses: heavy-duty/ceremony/.github/workflows/release.yml@%s\n"
    cases = (("a-missing-pin", "name: release\n"), ("two-pins", pin % "0.8.0" + pin % "0.8.1"),
             ("an-old-pin", pin % "0.7.14"),
             ("an-unreadable-release-yml", maintain.Unread("could not read release.yml (503: x)", 503)),
             ("github-unreachable", maintain.engine.EngineError("GitHub could not be reached (timed out)")))
    maintain.engine.repo_token = lambda repo, deadline=None: {"token": "t", "lost": [], "actor": "a[bot]"}
    for name, rel in cases:
        maintain.read_file = fake_read(rel)
        try:
            maintain.run("acme/site")
            got = ("NOT REFUSED", None)
        except maintain.Refused as e:
            got = ("Refused", e.driver)
        t("refusal-%s-carries-crew" % name, ("Refused", "crew"), got)
        reset()
        for k in range(4):
            import io
            maintain.tick(["acme/site"], out=io.StringIO())
        h = maintain.health()["acme/site"]
        began = h["failing_since"]
        maintain.health_step("", ["acme/site"], began + 600)
        t("refusal-%s-alerts-after-the-threshold" % name, (4, ["acme/site"]), (h["misses"], ids(began + M)))
    maintain.read_file, maintain.engine.repo_token = saved

    # --- unreadable notes go blind, never clear ---------------------------------------------
    reset()
    shutil.rmtree(os.path.join(STATE, "sentinel"), ignore_errors=True)
    os.makedirs(os.path.join(STATE, "sched"), exist_ok=True)
    with open(os.path.join(STATE, "sched", "last.json"), "w") as fh:
        json.dump({"memory": {"awake_bytes": 2, "budget_bytes": 1}}, fh)
    steps(T0, T0 + 1200, outcome=lambda at: rec(0) if at == T0 else "x")
    out, opened, _ = sentinel.run(fleets, STATE, {}, now=T0 + M)
    t("sentinel-opens-engine-down", True, "engine-down:acme/site" in out)
    with open(os.path.join(STATE, "maintain", "health.json"), "w") as fh:
        fh.write("{not json")
    t("health-of-unreadable-notes-is-empty", {}, maintain.health())
    for shape in ("[]", '{"repos": []}'):
        with open(os.path.join(STATE, "maintain", "health.json.shape"), "w") as fh:
            fh.write(shape)
        os.replace(os.path.join(STATE, "maintain", "health.json"), os.path.join(STATE, "maintain", "health.keep"))
        os.replace(os.path.join(STATE, "maintain", "health.json.shape"), os.path.join(STATE, "maintain", "health.json"))
        try:
            got = [f["kind"] for f in maintain.findings(STATE, fleets, T0)]
        except Exception as e:                                          # noqa: BLE001
            got = repr(e)
        t("wrong-shaped-notes-%s-go-blind" % shape, ["engine-blind"], got)
        os.replace(os.path.join(STATE, "maintain", "health.keep"), os.path.join(STATE, "maintain", "health.json"))
    try:
        maintain.health_doc()
        t("health-doc-raises-for-unreadable-notes", "raised", "returned")
    except maintain.HealthUnreadable:
        t("health-doc-raises-for-unreadable-notes", "raised", "raised")
    out, opened, cleared = sentinel.run(fleets, STATE, {}, now=T0 + M + 300)
    t("unreadable-notes-keep-engine-down-and-open-engine-blind",
      (True, ["engine-blind:health"], []), ("engine-down:acme/site" in out, [f["id"] for f in opened],
                                             [f["id"] for f in cleared]))
    t("unreadable-notes-keep-the-other-detectors", True, "over-budget:host" in out)
    t("engine-blind-keeps-the-fleet", "alpha", (out.get("engine-down:acme/site") or {}).get("fleet"))
    maintain.health_note("acme/site", T0 + M + 400, rec=rec(0))
    aside = [x for x in os.listdir(os.path.join(STATE, "maintain")) if x.startswith("health.json.unreadable-")]
    t("a-note-moves-unreadable-notes-aside", (1, True), (len(aside), "reset_at" in maintain.health_doc()))
    out, opened, cleared = sentinel.run(fleets, STATE, {}, now=time.time() + 60)
    t("fresh-notes-stay-blind-for-the-margin", (True, True), ("engine-blind:health" in out, "engine-down:acme/site" in out))
    out, opened, cleared = sentinel.run(fleets, STATE, {}, now=time.time() + M + 60)
    t("after-the-margin-fresh-notes-judge", (False, False),
      ("engine-blind:health" in out, "engine-down:acme/site" in out))

    # A wrong-typed note is skipped alone.
    reset()
    steps(T0, T0 + 1200, outcome=lambda at: rec(0) if at == T0 else "x")
    doc = maintain.health_doc()
    doc["repos"]["gamma/web"] = "junk"
    doc["repos"]["acme/new"] = {"driver": "crew", "attempt": "yesterday", "misses": 9}
    with open(os.path.join(STATE, "maintain", "health.json"), "w") as fh:
        json.dump(doc, fh)
    try:
        t("a-bad-note-is-skipped-alone", ["acme/site"], ids(T0 + M))
    except Exception as e:                                              # noqa: BLE001
        t("a-bad-note-is-skipped-alone", ["acme/site"], repr(e))
    shutil.rmtree(os.path.join(STATE, "sentinel"), ignore_errors=True)
    try:
        out, _, _ = sentinel.run(fleets, STATE, {}, now=T0 + M)
        t("a-bad-note-never-stops-the-sentinel", (True, True), ("engine-down:acme/site" in out, "over-budget:host" in out))
    except Exception as e:                                              # noqa: BLE001
        t("a-bad-note-never-stops-the-sentinel", (True, True), repr(e))
    maintain.health_step("alpha", ["acme/site"], T0 + M)
    t("a-step-drops-a-bad-note", False, "gamma/web" in maintain.health())
    doc = maintain.health_doc()
    doc["repos"]["acme/new"] = {"driver": "crew", "attempt": "yesterday", "misses": 9}
    with open(os.path.join(STATE, "maintain", "health.json"), "w") as fh:
        json.dump(doc, fh)
    maintain.health_note("acme/new", T0 + M, driver="crew", error="x")
    t("a-bad-note-noted-again-starts-afresh", (T0 + M, 1), (maintain.health().get("acme/new", {}).get("attempt"),
                                                           maintain.health().get("acme/new", {}).get("misses")))

    # --- through the sentinel: opened once, cleared when a pass runs ------------------------
    reset()
    shutil.rmtree(os.path.join(STATE, "sentinel"), ignore_errors=True)
    os.remove(os.path.join(STATE, "sched", "last.json"))
    steps(T0, T0 + 1200, outcome=lambda at: rec(0) if at == T0 else "the engine's App lacks checks")
    _o, opened, _c = sentinel.run(fleets, STATE, {}, now=T0 + M - 1)
    t("sentinel-nothing-within-the-margin", [], [f["id"] for f in opened])
    out, opened, _c = sentinel.run(fleets, STATE, {}, now=T0 + M)
    t("sentinel-opens-engine-down-for-a-human-in-its-fleet", (["engine-down:acme/site"], True, "alpha"),
      ([f["id"] for f in opened], (out.get("engine-down:acme/site") or {}).get("needs_human"),
       (out.get("engine-down:acme/site") or {}).get("fleet")))
    _o, opened, _c = sentinel.run(fleets, STATE, {}, now=T0 + M + 60)
    t("sentinel-opens-it-once", [], [f["id"] for f in opened])
    maintain.health_step("alpha", ["acme/site"], T0 + M + 100)
    maintain.health_note("acme/site", T0 + M + 100, rec=rec(0))
    out, _o, cleared = sentinel.run(fleets, STATE, {}, now=T0 + M + 120)
    t("sentinel-clears-it-when-a-pass-runs", (["engine-down:acme/site"], False),
      ([f["id"] for f in cleared], "engine-down:acme/site" in out))
    log = [json.loads(ln)["event"] for ln in open(os.path.join(STATE, "sentinel", "log.jsonl"))]
    t("sentinel-logs-the-two-edges", ["opened", "cleared"], log)

if __name__ == "__main__":
    try:
        main()
    finally:
        shutil.rmtree(TMP, ignore_errors=True)
    print("enginedown: passed %d, failed %d" % (passed, len(failures)))
    sys.exit(1 if failures else 0)
