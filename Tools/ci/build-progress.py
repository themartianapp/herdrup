#!/usr/bin/env python3
"""Streams a long, quiet build command's output and prints a progress line only while the
build is actively burning CPU. Linux-testable: Tools/ci/test_ci_helpers.py.

    build-progress.py --label NAME --interval SECONDS [--match SUBSTR] -- COMMAND...

settings-stack runs `xcodebuild build-for-testing -configuration Distribution`, whose
whole-module SwiftCompile of target Herdr emits nothing for 4-10+ minutes on a loaded Mac
and trips macserve's 10m0s stall watchdog (e.g. j_99824224, j_7d74484e). A blind heartbeat
would mask a genuinely wedged build, so this only prints when cumulative CPU time across
the command's descendant tree (plus any process whose args contain SUBSTR, for XPC-hosted
SWBBuildService/swift-frontend workers) increased since the previous check.
"""
import argparse
import datetime
import os
import select
import signal
import subprocess
import sys
import time


def parse_cputime(text):
    """Parse POSIX/BSD ps `time` (`[[dd-]hh:]mm:ss[.ff]`) to seconds, or None."""
    text = text.strip()
    if not text:
        return None
    days = 0
    if "-" in text:
        day_part, _, text = text.partition("-")
        try:
            days = int(day_part)
        except ValueError:
            return None
    parts = text.split(":")
    try:
        if len(parts) == 2:
            hours = 0
            minutes = int(parts[0])
            seconds = float(parts[1])
        elif len(parts) == 3:
            hours = int(parts[0])
            minutes = int(parts[1])
            seconds = float(parts[2])
        else:
            return None
    except ValueError:
        return None
    return days * 86400 + hours * 3600 + minutes * 60 + seconds


def parse_ps_output(output):
    """Return list of (pid, ppid, cpu_seconds, args) from `ps -axo pid=,ppid=,time=,args=`."""
    rows = []
    for raw in output.splitlines():
        fields = raw.split(None, 3)
        if len(fields) < 3:
            continue
        try:
            pid = int(fields[0])
            ppid = int(fields[1])
        except ValueError:
            continue
        cpu = parse_cputime(fields[2])
        if cpu is None:
            continue
        args = fields[3] if len(fields) == 4 else ""
        rows.append((pid, ppid, cpu, args))
    return rows


def select_build_cpu(rows, root_pid, match=None, self_pid=None):
    """Return {pid: cpu_seconds} for root_pid, its descendants, and any process matching SUBSTR."""
    children = {}
    for pid, ppid, _, _ in rows:
        children.setdefault(ppid, []).append(pid)
    tree = set()
    stack = [root_pid]
    while stack:
        pid = stack.pop()
        if pid in tree:
            continue
        tree.add(pid)
        stack.extend(children.get(pid, ()))

    result = {}
    for pid, _, cpu, args in rows:
        if self_pid is not None and pid == self_pid:
            continue
        if pid in tree or (match and match in args):
            result[pid] = cpu
    return result


def sample_cpu(root_pid, match=None):
    """Sample {pid: cpu_seconds} for the build's processes; empty dict on ps failure."""
    try:
        proc = subprocess.run(
            ["ps", "-axo", "pid=,ppid=,time=,args="],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return {}
    if proc.returncode != 0:
        return {}
    return select_build_cpu(parse_ps_output(proc.stdout), root_pid, match=match, self_pid=os.getpid())


def cpu_delta(previous, current):
    """Sum positive CPU-time advances per PID between two samples."""
    return sum(max(0.0, cpu - previous.get(pid, 0.0)) for pid, cpu in current.items())


def format_elapsed(seconds):
    total = max(0, int(seconds))
    minutes, secs = divmod(total, 60)
    return "%dm%02ds" % (minutes, secs)


def parse_args(argv):
    parser = argparse.ArgumentParser(description="Stream build output with CPU-gated progress lines.")
    parser.add_argument("--label", required=True, help="Prefix label for progress lines.")
    parser.add_argument("--interval", type=float, default=120.0,
                        help="Seconds of silence before emitting a CPU-gated progress line.")
    parser.add_argument("--match", default=None,
                        help="Substring matched against process args (e.g. derivedDataPath) "
                             "to include XPC-hosted compiler workers.")
    parser.add_argument("command", nargs=argparse.REMAINDER, help="Command after `--`.")
    args = parser.parse_args(argv)
    if args.command and args.command[0] == "--":
        args.command = args.command[1:]
    if not args.command:
        parser.error("missing command after --")
    if args.interval <= 0:
        parser.error("--interval must be positive")
    return args


def main(argv):
    args = parse_args(argv)
    child = subprocess.Popen(
        args.command,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
    )

    def forward(signum, _frame):
        if child.poll() is None:
            try:
                child.send_signal(signum)
            except ProcessLookupError:
                pass

    signal.signal(signal.SIGINT, forward)
    signal.signal(signal.SIGTERM, forward)

    start = time.monotonic()
    last_output = start
    last_progress = start
    prev_cpu = sample_cpu(child.pid, match=args.match)
    need_newline = False
    fd = child.stdout.fileno()
    poll_timeout = min(1.0, args.interval)
    out = sys.stdout.buffer

    try:
        while True:
            ready, _, _ = select.select([fd], [], [], poll_timeout)
            if ready:
                chunk = os.read(fd, 65536)
                if not chunk:
                    break
                out.write(chunk)
                out.flush()
                need_newline = not chunk.endswith(b"\n")
                now = time.monotonic()
                last_output = now
                last_progress = now
                continue

            now = time.monotonic()
            if now - last_output >= args.interval and now - last_progress >= args.interval:
                current_cpu = sample_cpu(child.pid, match=args.match)
                delta = cpu_delta(prev_cpu, current_cpu)
                prev_cpu = current_cpu
                last_progress = now
                if delta > 0.0:
                    stamp = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
                    prefix = "\n" if need_newline else ""
                    line = "%s%s [%s] compiling (elapsed %s, active=%d, cpu=+%.1fs)\n" % (
                        prefix, stamp, args.label, format_elapsed(now - start), len(current_cpu), delta
                    )
                    out.write(line.encode("utf-8"))
                    out.flush()
                    need_newline = False
    finally:
        child.stdout.close()

    code = child.wait()
    if code < 0:
        return 128 + (-code)
    return code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
