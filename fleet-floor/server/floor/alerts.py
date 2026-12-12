"""Out-of-band reachability and engine notices emitted by the floor process.

The channel is an operator-configured host command. One UTF-8 message is
written to its stdin for each reachability edge; an empty command is a silent
no-op. Keeping the transport as a command lets an operator choose the service
without putting service credentials or a third-party client in crew. From the
console the choice is a wrapper shipped with crew and its destination (#1015:
FLEET_ALERT_NOTIFIER, FLEET_ALERT_DEST); the raw command is file-only.
"""

import json
import os
import shlex
import subprocess

from floor import ping
from floor.ping import log, run


ALERT_TIMEOUT_S = 15
RESOLVE_TIMEOUT_S = 30


NOTIFY_SH = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.abspath(__file__))))), "shared", "lib", "host", "alert-notify.sh")


# The real CLI beside this checkout, never a stub: the alert's rule is its.
CLI = os.path.normpath(os.path.join(os.path.dirname(NOTIFY_SH), "..", "..", "..", "cli", "crew"))


def _ask(env, host_only=False):
    """(answer, why): `crew config alert default --json`, or (None, why)."""
    argv = ["bash", CLI, "config", "alert", "default", "--json"] + (["--host-only"] if host_only else [])
    rc, out, err = ping.run(argv, RESOLVE_TIMEOUT_S, env=env)
    if rc != 0:
        detail = err.strip().splitlines()
        return None, detail[-1] if detail else "crew config alert exited %d" % rc
    try:
        got = json.loads(out)
    except ValueError:
        return None, "crew config alert did not answer JSON"
    return (got, "") if isinstance(got, dict) else (None, "crew config alert did not answer an object")


def alert_argv(config_dir):
    """(argv, error): where this fleet's alerts go NOW, asked of the CLI on
    every call (`crew config alert default --json`), so a console change
    takes effect at the next alert with no restart, and the floor and the
    sentinel follow one rule (#1015): the raw FLEET_FLOOR_ALERT_CHANNEL
    (file-only, the operator's) wins; else the wrapper FLEET_ALERT_NOTIFIER
    names, a webhook only while its host is on host.conf ALERT_WEBHOOK_HOSTS;
    else the host's own HOST_ALERT_*; else nothing. A refusal is logged."""
    env = dict(os.environ)
    env["CREW_CONFIG_DIR"] = config_dir
    # This fleet's directory names the fleet: never one the floor's own
    # environment names (front.py and jobs.py drop it the same way).
    for k in ("CREW_ACTOR", "CREW_FLEET"):
        env.pop(k, None)
    # Its own process group, killed whole on a timeout (ping.run).
    got, why = _ask(env)
    if got is None:
        # The fleet's own could not be read (it timed out, or failed): the
        # host's own alert gets it, and the log says why.
        host, why2 = _ask(env, host_only=True)
        if host is None:
            return [], "cannot read the alert of %s: %s; nor the host's: %s" % (config_dir, why, why2)
        argv = [a for a in host.get("argv", []) if isinstance(a, str)]
        return argv, "cannot read the alert of %s (%s) — the host's alert gets it" % (config_dir, why)
    note = got.get("note", "") or ""
    channel = got.get("channel")
    if isinstance(channel, str) and channel.strip():
        # The raw FLEET_FLOOR_ALERT_CHANNEL, split here as it always was on
        # the floor: with shlex, so a quoted argument stays one word.
        try:
            return shlex.split(channel), note
        except ValueError as exc:
            return [], "invalid alert channel: %s" % exc
    argv = [a for a in got.get("argv", []) if isinstance(a, str)]
    return argv, note


def _duration(seconds):
    seconds = max(0, int(seconds))
    if seconds >= 3600:
        return "%dh %02dm" % (seconds // 3600, (seconds % 3600) // 60)
    if seconds >= 60:
        return "%dm %02ds" % (seconds // 60, seconds % 60)
    return "%ds" % seconds


class ReachabilityAlerts:
    """Hold the edge-triggered unreachable state and deliver its two edges."""

    def __init__(self, command, threshold):
        self.threshold = threshold
        self.unreachable = {}                 # box -> first failed ping time
        self.last_ticks = {}                  # box -> last observed tick string
        self.command_error = ""
        self.sent_events = set()
        self.dropped_events = {}
        # A callable is read per alert (#1015: server.py passes alert_argv
        # for its fleet); a string is a fixed command, as before.
        self.resolve = command if callable(command) else None
        if self.resolve is not None:
            self.command = self.resolve
            return
        try:
            self.command = shlex.split(command) if command else []
        except ValueError as exc:
            self.command = []
            self.command_error = "invalid alert channel: %s" % exc
            log(self.command_error)

    def _argv(self):
        if self.resolve is None:
            return self.command
        argv, err = self.resolve()
        if err and err != self.command_error:
            log(err)
        self.command_error = err
        return argv

    def _send(self, message):
        argv = self._argv()
        if not argv:
            return False
        rc, _, err = run(argv, ALERT_TIMEOUT_S, message + "\n")
        if rc != 0:
            log("alert channel failed (rc=%d): %s" %
                (rc, err.strip() or "no error text"))
            return False
        return True

    def observe_floor_events(self, units):
        """Deliver each durable box event once during this floor process."""
        current_events = set()
        authoritative_boxes = set()
        for unit in sorted(units, key=lambda u: u.get("box", "")):
            box = unit.get("box", "")
            role = unit.get("room", "unknown")
            dropped = unit.get("limit_dropped")
            # A successful current probe always carries the cumulative drop
            # counter, even when both it and the spool are empty. None means
            # the box did not answer (or predates this wire section), so its
            # empty event list is not evidence that durable events vanished.
            if dropped is not None:
                authoritative_boxes.add(box)
            previous = self.dropped_events.get(box, 0)
            if dropped is None:
                pass
            elif dropped > previous:
                message = ("crew floor: %s (%s) lost %d operating-limit event(s); "
                           "cumulative dropped=%d" %
                           (box or "unknown", role, dropped - previous, dropped))
                if not self.command or self._send(message):
                    self.dropped_events[box] = dropped
            elif dropped < previous:
                self.dropped_events[box] = dropped
            for event in unit.get("floor_events", []):
                event_id = event.get("id", "")
                event_key = (box, event_id)
                current_events.add(event_key)
                if not event_id or event_key in self.sent_events:
                    continue
                message = ("crew floor: %s (%s) %s operating limit %s "
                           "measured=%s limit=%s subject=%s at %s; cause=%s" % (
                               box or "unknown", role, event.get("severity", ""),
                               event.get("name", ""), event.get("measured", ""),
                               event.get("limit", ""), event.get("subject", ""),
                               event.get("timestamp", ""), event.get("cause", "")))
                if self._send(message):
                    self.sent_events.add(event_key)
        self.sent_events = {
            event_key for event_key in self.sent_events
            if (event_key[0] not in authoritative_boxes
                or event_key in current_events)
        }

    def observe(self, pings, roster, units):
        """Consume one complete ping round and emit only state transitions."""
        roles = {u["box"]: u.get("room", "unknown") for u in roster}
        contexts = {u["box"]: u for u in units}

        for name, ping in sorted(pings.items()):
            unit = contexts.get(name, {})
            last_tick = (unit.get("cron") or {}).get("last")
            if last_tick:
                self.last_ticks[name] = last_tick
            last_tick = self.last_ticks.get(name, "unknown")
            role = roles.get(name, unit.get("room", "unknown"))
            down = not ping["ok"] and ping["fails"] >= self.threshold
            was_down = name in self.unreachable

            if down and not was_down:
                since = ping.get("down_since") or ping["ts"]
                self.unreachable[name] = since
                self._send(
                    "crew floor: %s (%s) unreachable for %s; "
                    "last observed tick %s" %
                    (name, role, _duration(ping["ts"] - since), last_tick))
            elif ping["ok"] and was_down:
                since = self.unreachable.pop(name)
                self._send(
                    "crew floor: %s (%s) recovered after %s unreachable; "
                    "last observed tick %s" %
                    (name, role, _duration(ping["ts"] - since), last_tick))
