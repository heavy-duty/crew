"""The fleet definition's one lock and its one way to replace a file (#1015).

Every writer of a fleet's fleet.conf or fleet.roster — the CLI's `config`,
`resize`, `creds`, `box rm` and the mechanic's switch, and here the floor's
roster editor and panel — takes the same flock(2) on `<fleet>/.config.lock`
(shared/lib/host/fleetconf.sh fleetconf_with_lock is the shell half), so no
two of them interleave a read and a rename. A file is replaced through the
link it may be (its target is written), keeping its mode, owner and group,
fsynced before the rename and its directory after.

The managed block (MARK) at the end of fleet.conf is crew config's: a writer
here that adds a line puts it above the mark, never below.
"""

import contextlib
import fcntl
import os
import stat
import tempfile
import time

MARK = "# --- managed by crew config (do not edit below) ---"


class Busy(Exception):
    """Another writer held the fleet's lock past the wait."""


def _wait_s():
    try:
        return max(0.0, float(os.environ.get("CREW_CONFIG_LOCK_WAIT_S", "10")))
    except ValueError:
        return 10.0


@contextlib.contextmanager
def fleet_lock(config_dir):
    """Hold `<config_dir>/.config.lock`, or raise Busy."""
    path = os.path.join(config_dir, ".config.lock")
    # Read-only (flock needs no more), created when missing, and never
    # inherited by a child the holder runs.
    fd = os.open(path, os.O_RDONLY | os.O_CREAT | os.O_CLOEXEC, 0o644)
    try:
        deadline = time.monotonic() + _wait_s()
        while True:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                break
            except BlockingIOError:
                if time.monotonic() >= deadline:
                    raise Busy("another change to this fleet's definition holds %s — nothing written; "
                               "try again" % path)
                time.sleep(0.05)
        yield
    finally:
        os.close(fd)


def replace_file(path, text):
    """Write `text` over the file `path` resolves to, atomically. Raises
    OSError; PermissionError when the owner or group would change."""
    target = os.path.realpath(path)
    try:
        st = os.stat(target)
    except FileNotFoundError:
        st = None
    d = os.path.dirname(target) or "."
    fd, tmp = tempfile.mkstemp(dir=d, prefix="." + os.path.basename(target) + ".")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        if st is not None:
            os.chmod(tmp, stat.S_IMODE(st.st_mode))
            try:
                os.chown(tmp, st.st_uid, st.st_gid)
            except OSError:
                pass
            nst = os.stat(tmp)
            if (nst.st_uid, nst.st_gid) != (st.st_uid, st.st_gid):
                raise PermissionError("%s belongs to uid %d gid %d, and this write would change that — "
                                      "nothing written" % (target, st.st_uid, st.st_gid))
        os.replace(tmp, target)
        dfd = os.open(d, os.O_RDONLY)
        try:
            os.fsync(dfd)
        finally:
            os.close(dfd)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def above_mark(lines, new):
    """`lines` with `new` inserted just above the managed block's mark (or
    at the end when there is none)."""
    try:
        i = lines.index(MARK)
    except ValueError:
        return lines + new
    return lines[:i] + new + lines[i:]
