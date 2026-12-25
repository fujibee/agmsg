#!/usr/bin/env python3
"""Drive `remote.sh account new-lock` against a real controlling pty, answering (or not
answering) its y/N confirmation.

Unlike a plain pipe, a pty exercises the actual /dev/tty read remote.sh now does in bash with
`read -r -t`. The master side here is drained continuously while waiting (select(), not a
poll-then-read-once loop) -- an earlier version of a similar fixture in this tree only read the
master side after detecting the child had exited, which starves the child's own write() to a
full pty output buffer and looks exactly like a hang from the outside, even for a trivial
`echo hi; exit 0`. Draining throughout is what actually lets a short-lived child end on its own.
"""

from __future__ import annotations

import fcntl
import os
import pty
import select
import subprocess
import sys
import termios
import time

TIMEOUT_SECONDS = 15


def main() -> int:
    if len(sys.argv) < 3:
        raise RuntimeError("usage: run_new_lock_confirm_tty.py SCRIPT TEAM [ANSWER|eof-partial-y]")
    script, team = sys.argv[1], sys.argv[2]
    answer = sys.argv[3] if len(sys.argv) > 3 else None

    master_fd, slave_fd = pty.openpty()

    def make_controlling_tty() -> None:
        os.setsid()
        fcntl.ioctl(slave_fd, termios.TIOCSCTTY, 0)

    process = subprocess.Popen(
        ["bash", script, "account", "new-lock", team],
        stdin=slave_fd, stdout=slave_fd, stderr=slave_fd,
        close_fds=True, pass_fds=(slave_fd,), preexec_fn=make_controlling_tty, env=os.environ,
    )
    os.close(slave_fd)

    output = bytearray()
    answer_sent = answer is None  # nothing to send counts as already "sent"
    start = time.monotonic()
    while time.monotonic() - start < TIMEOUT_SECONDS:
        readable, _, _ = select.select([master_fd], [], [], 0.05)
        if readable:
            try:
                chunk = os.read(master_fd, 65536)
            except OSError:
                chunk = b""
            if not chunk:
                if process.poll() is not None:
                    break
            else:
                output.extend(chunk)
        if not answer_sent and b"Continue? (y/N) " in output:
            if answer == "eof-partial-y":
                # "y" with no Enter, then end of input (two Ctrl-D) -- the exact shape a
                # real-machine run found breaking the read's own failure status: bash's read
                # returns failure on EOF but still assigns the partial "y" it already saw, and
                # that partial text alone must never be read as a yes.
                os.write(master_fd, b"y")
                os.write(master_fd, b"\x04\x04")
            else:
                os.write(master_fd, f"{answer}\n".encode())
            answer_sent = True
        if process.poll() is not None and not readable:
            break

    if process.poll() is None:
        process.kill()
        process.wait()
        os.close(master_fd)
        raise RuntimeError(f"process did not exit within {TIMEOUT_SECONDS}s -- the hang is back")

    try:
        while True:
            chunk = os.read(master_fd, 65536)
            if not chunk:
                break
            output.extend(chunk)
    except OSError:
        pass
    os.close(master_fd)

    sys.stdout.buffer.write(output)
    return process.returncode


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except Exception as error:
        print(f"new-lock confirm pty fixture failed: {error}", file=sys.stderr)
        raise SystemExit(1)
