#!/usr/bin/env python3
"""
QEMU runtime command probe for MINIX/riscv64.

Boots a kernel, reaches shell prompt, runs a fixed command set, and fails on:
- fatal signatures (panic/SIGSEGV/assertion/pagefault+coredump signatures)
- command non-zero exit status
- command timeout or missing prompt/markers
"""

from __future__ import annotations

import argparse
import json
import os
import pty
import re
import select
import signal
import subprocess
import sys
import time

SKIP_RC = 2

FATAL_RE = re.compile(
    r"\bpanic\b|SIGSEGV|Segmentation fault|assertion failed|"
    r"kernel panic|PM: coredump signal|Illegal instruction|\bsigill\b",
    re.IGNORECASE,
)


def log(msg: str) -> None:
    print(msg, flush=True)


def log_tail(buf: str, label: str, limit: int = 4000) -> None:
    tail = buf[-limit:] if buf else ""
    log(f"{label} output tail:\n{tail}")


def read_serial(io: ProcIO, nbytes: int = 4096) -> str | None:
    """Read serial bytes. None means the PTY closed (QEMU exited)."""
    try:
        data = os.read(io.read_fd, nbytes)
    except OSError as e:
        log(f"serial read failed: {e}")
        return None
    if not data:
        return None
    return data.decode(errors="ignore")


def drain_serial(io: ProcIO, quiet: float = 0.5, max_wait: float = 1.5) -> str:
    """After a fatal signature, keep reading serial output briefly so the
    kernel finishes printing diagnostics (e.g. stacktrace pc/sp/ra)."""
    buf = ""
    deadline = time.time() + max_wait
    last_rx = time.time()
    while time.time() < deadline and (time.time() - last_rx) < quiet:
        rlist, _, _ = select.select([io.read_fd], [], [], 0.2)
        if io.read_fd in rlist:
            chunk = read_serial(io)
            if chunk is None:
                break
            buf += chunk
            last_rx = time.time()
    return buf


class ProcIO:
    def __init__(self, proc: subprocess.Popen, read_fd: int, write_fd: int):
        self.proc = proc
        self.read_fd = read_fd
        self.write_fd = write_fd


def spawn(cmd: list[str]) -> ProcIO:
    try:
        master_fd, slave_fd = pty.openpty()
    except OSError:
        proc = subprocess.Popen(
            cmd,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            close_fds=True,
            bufsize=0,
        )
        if proc.stdin is None or proc.stdout is None:
            raise RuntimeError("failed to open pipes for QEMU")
        return ProcIO(proc, proc.stdout.fileno(), proc.stdin.fileno())

    proc = subprocess.Popen(
        cmd,
        stdin=slave_fd,
        stdout=slave_fd,
        stderr=slave_fd,
        close_fds=True,
    )
    os.close(slave_fd)
    return ProcIO(proc, master_fd, master_fd)


def send(io: ProcIO, data: str) -> None:
    os.write(io.write_fd, data.encode())


def read_until(
    io: ProcIO,
    patterns: list[re.Pattern[str]],
    timeout: float,
) -> tuple[str, re.Pattern[str] | None]:
    buf = ""
    deadline = time.time() + timeout

    while time.time() < deadline:
        rlist, _, _ = select.select([io.read_fd], [], [], 0.2)
        if io.read_fd in rlist:
            chunk = read_serial(io)
            if chunk is None:
                break
            buf += chunk
            for pat in patterns:
                if pat.search(buf):
                    return buf, pat
    return buf, None


def run_command(
    io: ProcIO,
    cmd_name: str,
    cmd: str,
    timeout: int,
) -> bool:
    rc_pat = re.compile(rf"__RUNTIME_RC__{re.escape(cmd_name)}:(\d+)")

    send(io, cmd + "\n")
    send(io, f"echo __RUNTIME_RC__{cmd_name}:$?\n")

    buf, _ = read_until(io, [rc_pat, FATAL_RE], timeout)
    if FATAL_RE.search(buf):
        buf += drain_serial(io)
        log_tail(buf, f"Fatal signature while running {cmd_name}")
        return False

    m = rc_pat.search(buf)
    if m is None:
        log_tail(buf, f"Missing return marker for {cmd_name}")
        return False

    rc = int(m.group(1))
    if rc != 0:
        log_tail(buf, f"Command {cmd_name} failed (rc={rc})")
        return False

    log(f"[PASS] runtime cmd={cmd_name}")
    return True


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--qemu-script", required=True)
    parser.add_argument("--kernel", required=True)
    parser.add_argument("--destdir", required=True)
    parser.add_argument("--disk")
    parser.add_argument("--timeout", type=int, default=120)
    parser.add_argument("--cmd-timeout", type=int, default=45)
    parser.add_argument("--require-disk-node", action="store_true")
    parser.add_argument(
        "--cmd",
        action="append",
        default=[],
        metavar="NAME=COMMAND",
        help="append extra runtime command check (can be repeated)",
    )
    parser.add_argument(
        "--only-custom-cmds",
        action="store_true",
        help="run only custom --cmd checks and skip default meminfo/ps/srv checks",
    )
    parser.add_argument(
        "--cmd-file",
        help="JSON file with a list of [NAME, COMMAND] pairs appended after --cmd entries",
    )
    parser.add_argument(
        "--network",
        action="store_true",
        help="enable QEMU user networking (-n); default NET_HOSTFWD=none",
    )
    args = parser.parse_args()

    if not os.path.exists(args.qemu_script):
        log("SKIP: qemu script not found")
        return SKIP_RC
    if not os.path.exists(args.kernel):
        log("SKIP: kernel not found")
        return SKIP_RC
    if not os.path.isdir(args.destdir):
        log("SKIP: destdir not found")
        return SKIP_RC

    qemu_cmd = [
        args.qemu_script,
        "-s",
        "-m",
        os.environ.get("QEMU_MEMORY", "512M"),
        "-k",
        args.kernel,
        "-B",
        args.destdir,
    ]
    if args.disk:
        qemu_cmd.extend(["-i", args.disk])
    if args.network:
        qemu_cmd.append("-n")
        if "NET_HOSTFWD" not in os.environ:
            os.environ["NET_HOSTFWD"] = "none"

    log("Starting QEMU runtime probe...")
    io = spawn(qemu_cmd)
    proc = io.proc

    try:
        login_pat = re.compile(r"login:", re.IGNORECASE)
        passwd_pat = re.compile(r"password:", re.IGNORECASE)
        prompt_pat = re.compile(r"\n.*[#\\$] ")

        buf, _ = read_until(io, [login_pat, prompt_pat, FATAL_RE], args.timeout)
        if FATAL_RE.search(buf):
            buf += drain_serial(io)
            log_tail(buf, "Fatal signature before prompt")
            return 1

        if login_pat.search(buf):
            send(io, "root\n")
            buf, pat = read_until(io, [passwd_pat, prompt_pat, FATAL_RE], args.timeout)
            if FATAL_RE.search(buf):
                buf += drain_serial(io)
                log_tail(buf, "Fatal signature during login")
                return 1
            if pat == passwd_pat:
                send(io, "\n")
                buf, _ = read_until(io, [prompt_pat, FATAL_RE], args.timeout)
                if FATAL_RE.search(buf):
                    buf += drain_serial(io)
                    log_tail(buf, "Fatal signature after password")
                    return 1

        if not prompt_pat.search(buf):
            log_tail(buf, "Shell prompt not detected")
            return 1

        commands: list[tuple[str, str]] = []

        if not args.only_custom_cmds:
            commands.extend(
                [
                    (
                        "meminfo",
                        "PATH=/sbin:/bin:/usr/bin; cat /proc/meminfo >/dev/null 2>&1",
                    ),
                    (
                        "ps_aux",
                        "PATH=/sbin:/bin:/usr/bin; ps -aux >/dev/null 2>&1",
                    ),
                    (
                        "srv_status",
                        "PATH=/sbin:/bin:/usr/bin; /sbin/minix-service sysctl srv_status >/dev/null 2>&1",
                    ),
                ]
            )
            if args.network:
                commands.extend(
                    [
                        (
                            "vio_up",
                            "PATH=/sbin:/bin:/usr/bin; /sbin/ifconfig vio0 >/dev/null 2>&1",
                        ),
                        (
                            "ping6_lo",
                            "PATH=/sbin:/bin:/usr/bin; /sbin/ping6 -c 1 ::1 >/dev/null 2>&1",
                        ),
                        (
                            "ping_gw",
                            "PATH=/sbin:/bin:/usr/bin; /sbin/ping -c 2 10.0.2.2 >/dev/null 2>&1",
                        ),
                    ]
                )

        if args.require_disk_node:
            commands.append(
                (
                    "disk_node",
                    "PATH=/sbin:/bin:/usr/bin; test -e /dev/c0d0",
                )
            )

        for raw in args.cmd:
            if "=" not in raw:
                log(f"Invalid --cmd (missing '='): {raw}")
                return 1
            name, command = raw.split("=", 1)
            name = name.strip()
            command = command.strip()
            if not name or not command:
                log(f"Invalid --cmd (empty name or command): {raw}")
                return 1
            commands.append((name, command))

        if args.cmd_file:
            try:
                with open(args.cmd_file, encoding="utf-8") as fh:
                    file_cmds = json.load(fh)
            except (OSError, ValueError) as exc:
                log(f"Invalid --cmd-file {args.cmd_file}: {exc}")
                return 1
            for entry in file_cmds:
                name, command = entry
                commands.append((str(name), str(command)))

        if not commands:
            log("SKIP: no runtime commands configured")
            return SKIP_RC

        for name, command in commands:
            if not run_command(io, name, command, args.cmd_timeout):
                return 1

        send(io, "echo __RUNTIME_OK__\n")
        buf, _ = read_until(io, [re.compile(r"__RUNTIME_OK__"), FATAL_RE], args.cmd_timeout)
        if FATAL_RE.search(buf):
            buf += drain_serial(io)
            log_tail(buf, "Fatal signature at probe tail")
            return 1
        if "__RUNTIME_OK__" not in buf:
            log_tail(buf, "Probe completion marker missing")
            return 1

        log("PASS: qemu runtime probe")
        return 0
    finally:
        try:
            send(io, "\x01x")
        except OSError:
            pass
        try:
            proc.send_signal(signal.SIGTERM)
            proc.wait(timeout=5)
        except Exception:
            proc.kill()


if __name__ == "__main__":
    sys.exit(main())
