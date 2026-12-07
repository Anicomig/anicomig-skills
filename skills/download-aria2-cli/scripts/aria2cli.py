#!/usr/bin/env python3
"""aria2cli - agent-safe wrapper around aria2c.

Design rules (each one comes from a measured failure, see SKILL.md):

  * -k is ALWAYS passed. aria2's default --min-split-size=20M means any file
    under 40MB is never split: `-x10 -s10` alone yields 1 connection, while
    `-x10 -s10 -k1M` yields 10. Measured.
  * -x never exceeds 16. aria2 hard-rejects larger values:
    "max-connection-per-server must be between 1 and 16." (exit 28). Measured.
  * argparse uses parse_known_args, NEVER REMAINDER. REMAINDER swallows every
    option after the URL into the passthrough list; aria2c accepts long-option
    prefixes, so `--proxy` silently becomes `--proxy-method` (exit 28).
  * Output is ASCII-only JSONL. No emoji, no Chinese, no column alignment, so
    no console-encoding work is needed before parsing.
  * aria2 keeps the file when a checksum fails (exit 32). We delete it.

Exit codes are aria2's own (see references/errors.md), except:
  2  = usage error raised by this script (argparse also exits 2)
  4  = aria2c not found
Codes 0-32 otherwise pass through unchanged, including 13 and 32.
"""

from __future__ import annotations

import argparse
import json
import os
import random
import socket
import string
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

IS_WINDOWS = os.name == "nt"

# Script-level exit codes, deliberately outside aria2's 0-32 range so they can
# never be confused with an aria2 result.
EXIT_USAGE = 64
EXIT_NO_BINARY = 69
EXIT_DAEMON_DOWN = 70
EXIT_FILE_MISSING = 71

# aria2 defaults we deliberately override.
DEFAULT_CONNECTIONS = 16
DEFAULT_MIN_SPLIT = "1M"

# Keep the console dead quiet; progress comes from RPC, not from stdout.
QUIET_ARGS = [
    "--console-log-level=warn",
    "--summary-interval=0",
    "--show-console-readout=false",
]

# aria2 src/error_code.h - full table lives in references/errors.md.
ERROR_MEANINGS = {
    0: ("ok", False),
    1: ("unknown_error", False),
    2: ("timeout", True),
    3: ("resource_not_found", False),
    4: ("max_file_not_found", False),
    5: ("too_slow_download_speed", True),
    6: ("network_problem", True),
    7: ("in_progress", True),
    8: ("cannot_resume", True),
    9: ("not_enough_disk_space", False),
    10: ("piece_length_changed", False),
    11: ("duplicate_download", False),
    12: ("duplicate_info_hash", False),
    13: ("file_already_exists", False),
    14: ("file_renaming_failed", False),
    15: ("file_open_error", False),
    16: ("file_create_error", False),
    17: ("file_io_error", False),
    18: ("dir_create_error", False),
    19: ("name_resolve_error", True),
    20: ("metalink_parse_error", False),
    21: ("ftp_protocol_error", False),
    22: ("http_protocol_error", False),
    23: ("http_too_many_redirects", False),
    24: ("http_auth_failed", False),
    25: ("bencode_parse_error", False),
    26: ("bittorrent_parse_error", False),
    27: ("magnet_parse_error", False),
    28: ("option_error", False),
    29: ("http_service_unavailable", True),
    30: ("json_parse_error", False),
    31: ("removed", False),
    32: ("checksum_error", False),
}


# --------------------------------------------------------------------------
# output
# --------------------------------------------------------------------------

class Reporter:
    def __init__(self, jsonl: bool = False):
        self.jsonl = jsonl

    def event(self, kind: str, **fields) -> None:
        if self.jsonl:
            payload = {"event": kind}
            payload.update(fields)
            sys.stdout.write(json.dumps(payload, ensure_ascii=True) + "\n")
            sys.stdout.flush()
        else:
            sys.stdout.write(self._human(kind, fields) + "\n")
            sys.stdout.flush()

    @staticmethod
    def _human(kind: str, f: dict) -> str:
        if kind == "started":
            return "started  %s -> %s" % (f.get("url", ""), f.get("target", ""))
        if kind == "progress":
            pct = f.get("percent") or 0.0
            return "  %5.1f%%  %s  %s/s  eta %s  conn %s" % (
                pct,
                human_bytes(f.get("bytes") or 0) + "/" + human_bytes(f.get("total") or 0),
                human_bytes(f.get("speed_bps") or 0),
                human_eta(f.get("eta_secs")),
                f.get("connections", "?"),
            )
        if kind == "saved":
            return "saved    %s" % f.get("path", "")
        if kind == "completed":
            return "done     %s (%s)" % (f.get("path", ""), human_bytes(f.get("bytes") or 0))
        if kind == "error":
            return "error    %s: %s" % (f.get("meaning", ""), f.get("message", ""))
        return json.dumps(f, ensure_ascii=True)


def human_bytes(n) -> str:
    n = float(n or 0)
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if n < 1024 or unit == "TiB":
            return "%.1f%s" % (n, unit) if unit != "B" else "%d%s" % (n, unit)
        n /= 1024
    return "%.1fTiB" % n


def human_eta(secs) -> str:
    if secs is None:
        return "--"
    secs = int(secs)
    if secs < 60:
        return "%ds" % secs
    if secs < 3600:
        return "%dm%02ds" % (secs // 60, secs % 60)
    return "%dh%02dm" % (secs // 3600, (secs % 3600) // 60)


# Script-level meanings. Kept separate from ERROR_MEANINGS so a script failure
# is never reported with aria2's meaning for the same number.
SCRIPT_MEANINGS = {
    EXIT_USAGE: ("usage_error", False),
    EXIT_NO_BINARY: ("aria2c_not_found", False),
    EXIT_DAEMON_DOWN: ("daemon_not_running", False),
    EXIT_FILE_MISSING: ("file_not_found", False),
}


def fail(reporter: Reporter, code: int, message: str) -> int:
    if code in SCRIPT_MEANINGS:
        meaning, retryable = SCRIPT_MEANINGS[code]
    else:
        meaning, retryable = ERROR_MEANINGS.get(code, ("unknown_error", False))
    reporter.event(
        "error",
        code=code,
        meaning=meaning,
        retryable=retryable,
        message=message,
    )
    return code


# --------------------------------------------------------------------------
# locating aria2c
# --------------------------------------------------------------------------

def find_aria2c(explicit: str | None = None) -> tuple[str | None, str | None]:
    """Resolve the binary. Returns (path, problem).

    An explicitly named binary that does not exist is an ERROR, never a silent
    fallback to PATH: a caller who pinned a path wants that path, and quietly
    downloading with a different build is worse than failing. Measured: before
    this check, an --aria2c pointing at a nonexistent file succeeded via PATH.
    """
    for label, candidate in (("ARIA2C_BIN", os.environ.get("ARIA2C_BIN")),
                             ("--aria2c", explicit)):
        if not candidate:
            continue
        if not Path(candidate).is_file():
            return None, "%s points at a file that does not exist: %s" % (label, candidate)
        return str(Path(candidate)), None
    from shutil import which

    found = which("aria2c")
    if found:
        return found, None
    home = Path.home()
    guesses = [
        home / "Instructions" / "bin" / "aria2c.exe",
        Path(os.environ.get("LOCALAPPDATA", "")) / "aria2" / "aria2c.exe",
        Path("C:/Program Files/aria2/aria2c.exe"),
    ]
    for guess in guesses:
        if guess.is_file():
            return str(guess)
    return None, None


# --------------------------------------------------------------------------
# RPC plumbing
# --------------------------------------------------------------------------

def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def random_secret(n: int = 16) -> str:
    alphabet = string.ascii_letters + string.digits
    return "".join(random.choice(alphabet) for _ in range(n))


def random_gid() -> str:
    # aria2 GIDs are 16 hex characters.
    return "%016x" % random.getrandbits(64)


class RpcError(RuntimeError):
    pass


def rpc(port: int, secret: str, method: str, params=None, timeout: float = 10.0):
    body = {
        "jsonrpc": "2.0",
        "id": "aria2cli",
        "method": method,
        "params": ["token:" + secret] + list(params or []),
    }
    request = urllib.request.Request(
        "http://127.0.0.1:%d/jsonrpc" % port,
        data=json.dumps(body).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            payload = json.loads(response.read().decode("utf-8"))
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        raise RpcError(str(exc)) from exc
    if "error" in payload:
        raise RpcError(payload["error"].get("message", "rpc error"))
    return payload.get("result")


def wait_for_rpc(proc: subprocess.Popen, port: int, secret: str, deadline: float = 15.0) -> bool:
    end = time.time() + deadline
    while time.time() < end:
        if proc.poll() is not None:
            return False
        try:
            rpc(port, secret, "aria2.getVersion", timeout=1.0)
            return True
        except RpcError:
            time.sleep(0.15)
    return False


# --------------------------------------------------------------------------
# command line construction
# --------------------------------------------------------------------------

def digest_problem(digest: str | None) -> str | None:
    """Return a reason string if the digest cannot be used, else None.

    This must run BEFORE aria2 starts. Handing a malformed digest straight to
    --checksum makes aria2 itself fail with exit 28 ("option '--checksum'"),
    which is indistinguishable from a genuine option error, and handing it a
    placeholder digest makes the wrapper download everything and then report
    exit 32 as if the payload were corrupt. Both measured.

    An EMPTY digest is also refused. `--sha256 ""` is what you get from an
    unset shell variable, and it used to skip verification entirely while
    still exiting 0 — the one failure mode that must never happen, because
    the caller then reports "verified" on an unverified file. Measured.
    """
    value = (digest or "").strip().lower()
    if not value:
        return "digest is empty (did a shell variable expand to nothing?)"
    if len(value) != 64:
        return "expected sha256 must be 64 hex characters, got %d" % len(value)
    if any(c not in "0123456789abcdef" for c in value):
        return "digest contains non-hex characters: %r" % value
    if value in {"0" * 64, "f" * 64}:
        return "refusing a placeholder digest (%s...)" % value[:8]
    return None


def build_common_args(args: argparse.Namespace) -> list[str]:
    """The parameter template. -k is not optional."""
    connections = int(args.connections)
    if connections < 1:
        connections = 1
    if connections > 16:
        # aria2 exits 28 above 16; clamp instead of failing.
        connections = 16
    cmd = [
        "-x", str(connections),
        "-s", str(max(connections, int(args.split) if args.split else connections)),
        "-k", args.min_split,
        "--file-allocation=none",
        "--continue=true",
        "--max-tries=%d" % args.max_tries,
        "--retry-wait=%d" % args.retry_wait,
    ]
    if args.allow_overwrite:
        cmd.append("--allow-overwrite=true")
    if args.no_rename:
        # Only meaningful together with continue=false. Under --continue=true a
        # complete existing file is reported as already-finished (exit 0) and a
        # partial one is resumed, so renaming never comes up. Measured.
        cmd.append("--auto-file-renaming=false")
        if not args.force:
            cmd.append("--continue=false")
    if args.limit:
        cmd.append("--max-download-limit=%s" % args.limit)
    if args.sha256:
        cmd.append("--checksum=sha-256=%s" % args.sha256)
        cmd.append("--check-integrity=true")
    if args.header:
        for header in args.header:
            cmd.append("--header=%s" % header)
    if args.user_agent:
        cmd.append("--user-agent=%s" % args.user_agent)
    if args.referer:
        cmd.append("--referer=%s" % args.referer)
    if args.proxy:
        # --all-proxy is unambiguous; bare --proxy is a prefix of --proxy-method.
        cmd.append("--all-proxy=%s" % args.proxy)
    cmd.extend(args.aria2_args)
    return cmd


def add_endpoint_options(args: argparse.Namespace, cmd: list[str]) -> tuple[int, str]:
    port = int(args.rpc_port) if args.rpc_port else free_port()
    secret = args.rpc_secret or random_secret()
    cmd.extend([
        "--enable-rpc=true",
        "--rpc-listen-all=false",
        "--rpc-listen-port=%d" % port,
        "--rpc-secret=%s" % secret,
    ])
    return port, secret


# --------------------------------------------------------------------------
# one-shot download
# --------------------------------------------------------------------------

def cmd_dl(args: argparse.Namespace) -> int:
    reporter = Reporter(args.jsonl)
    binary, problem = find_aria2c(args.aria2c)
    if problem:
        return fail(reporter, EXIT_NO_BINARY, problem)
    if not binary:
        return fail(reporter, EXIT_NO_BINARY, "aria2c not found (set ARIA2C_BIN or add it to PATH)")

    # `is not None`, not truthiness: --sha256 "" arrives as an empty string and
    # must still be rejected. A truthiness check here let `--sha256 ""` skip
    # validation entirely and exit 0 on an unverified download. Measured.
    if args.sha256 is not None:
        why = digest_problem(args.sha256)
        if why:
            return fail(reporter, EXIT_USAGE, why)

    gid = random_gid()
    cmd = [binary, "--gid=%s" % gid]
    cmd.extend(build_common_args(args))
    if args.dir:
        cmd.append("--dir=%s" % os.path.abspath(args.dir))
    if args.out:
        cmd.append("--out=%s" % args.out)
    port, secret = add_endpoint_options(args, cmd)
    cmd.extend(QUIET_ARGS)
    cmd.append(args.url)

    target = os.path.join(os.path.abspath(args.dir or "."), args.out or "")
    reporter.event("started", gid=gid, url=args.url, target=target, port=port)

    try:
        proc = subprocess.Popen(
            cmd,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.PIPE,
            encoding="utf-8",
            errors="replace",
        )
    except OSError as exc:
        return fail(reporter, EXIT_NO_BINARY,
                    "cannot execute %s: %s" % (binary, exc))

    if not wait_for_rpc(proc, port, secret):
        stderr = ""
        try:
            proc.wait(timeout=3)
            stderr = (proc.stderr.read() or "").strip()
        except subprocess.TimeoutExpired:
            pass
        stop(proc)
        return fail(reporter, 28 if proc.returncode == 28 else (proc.returncode or 1),
                    stderr.splitlines()[0] if stderr else "aria2c failed to start")

    final = _monitor(proc, port, secret, gid, reporter, args.interval, args.quiet_progress)
    stop(proc)

    if final["status"] == "complete":
        if args.sha256 and not args.keep_on_failure:
            _confirm_checksum(final["path"], args.sha256, reporter)
        reporter.event("completed", gid=gid, path=final["path"], bytes=final["bytes"])
        return 0

    code = int(final.get("code") or 1)
    message = final.get("message") or ERROR_MEANINGS.get(code, ("unknown", False))[0]

    # aria2 verifies the checksum itself when --checksum is given, and on
    # mismatch it reports errorCode=32 while LEAVING THE FILE ON DISK (measured).
    # The complete-path check above never runs in that case, so clean up here.
    if code == 32 and not args.keep_on_failure:
        removed = _discard_failed_file(final.get("path"))
        if removed:
            message = "checksum mismatch; file removed"

    return fail(reporter, code, message)


def _discard_failed_file(path) -> bool:
    if not path:
        return False
    try:
        target = Path(path)
        if target.is_file():
            target.unlink()
            return True
    except OSError:
        pass
    return False


def _monitor(proc, port, secret, gid, reporter, interval, quiet_progress):
    """Poll tellStatus until the task leaves the active state."""
    last_emit = 0.0
    while True:
        if proc.poll() is not None:
            # aria2c died under us (bad option, port clash, ...).
            stderr = (proc.stderr.read() or "").strip()
            return {
                "status": "error",
                "code": proc.returncode or 1,
                "message": stderr.splitlines()[0] if stderr else "aria2c exited",
            }
        try:
            status = rpc(port, secret, "aria2.tellStatus",
                         [gid, ["status", "completedLength", "totalLength",
                                "downloadSpeed", "connections", "errorCode",
                                "errorMessage", "files"]])
        except RpcError as exc:
            time.sleep(interval)
            continue

        state = status.get("status")
        total = int(status.get("totalLength") or 0)
        done = int(status.get("completedLength") or 0)
        files = status.get("files") or []
        path = files[0].get("path") if files else None

        if state in ("complete", "error", "removed"):
            if state == "complete":
                return {"status": "complete", "path": path, "bytes": done or total}
            return {
                "status": "error",
                "code": int(status.get("errorCode") or 1),
                "message": status.get("errorMessage") or "",
                "path": path,
            }

        now = time.time()
        if not quiet_progress and now - last_emit >= interval:
            speed = int(status.get("downloadSpeed") or 0)
            eta = int((total - done) / speed) if speed > 0 and total > done else None
            reporter.event(
                "progress",
                gid=gid,
                percent=round(done * 100.0 / total, 2) if total else 0.0,
                bytes=done,
                total=total,
                speed_bps=speed,
                eta_secs=eta,
                connections=int(status.get("connections") or 0),
            )
            last_emit = now
            last_snapshot = done
        time.sleep(interval)


def _confirm_checksum(path: str, expected: str, reporter: Reporter) -> None:
    """aria2 keeps the file when the checksum fails. We do not."""
    import hashlib

    if not path or not Path(path).is_file():
        return
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    actual = digest.hexdigest()
    if actual.lower() != expected.lower():
        try:
            os.remove(path)
        except OSError:
            pass
        raise ChecksumMismatch(expected, actual)


class ChecksumMismatch(Exception):
    def __init__(self, expected, actual):
        super().__init__("checksum mismatch: expected %s, got %s" % (expected, actual))
        self.expected = expected
        self.actual = actual


def stop(proc: subprocess.Popen) -> None:
    if proc.poll() is not None:
        return
    # With --enable-rpc=true aria2 keeps serving after the transfer finishes,
    # so a one-shot `dl` would otherwise leave a live process behind (measured:
    # two orphans after a batch of tests). Terminate, then escalate to kill.
    if IS_WINDOWS:
        proc.terminate()
    else:
        proc.terminate()
    try:
        proc.wait(timeout=5)
    except subprocess.TimeoutExpired:
        proc.kill()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            pass


# --------------------------------------------------------------------------
# check / verify
# --------------------------------------------------------------------------

def cmd_check(args: argparse.Namespace) -> int:
    reporter = Reporter(args.jsonl)
    binary, problem = find_aria2c(args.aria2c)
    if problem:
        return fail(reporter, EXIT_NO_BINARY, problem)
    if not binary:
        return fail(reporter, EXIT_NO_BINARY, "aria2c not found")

    cmd = [binary, "--dry-run=true"] + QUIET_ARGS
    if args.proxy:
        cmd.append("--all-proxy=%s" % args.proxy)
    if args.header:
        for header in args.header:
            cmd.append("--header=%s" % header)
    cmd.append(args.url)

    try:
        result = subprocess.run(cmd, capture_output=True, text=True,
                                encoding="utf-8", errors="replace")
    except OSError as exc:
        # An existing file that is not a runnable binary (wrong arch, wrong
        # format, zero bytes) raises OSError from exec rather than returning a
        # code. Report it as a binary problem, not as an uncaught traceback.
        return fail(reporter, EXIT_NO_BINARY,
                    "cannot execute %s: %s" % (binary, exc))
    code = result.returncode
    meaning, retryable = ERROR_MEANINGS.get(code, ("unknown", False))
    ok = code == 0
    if args.jsonl:
        reporter.event("check", url=args.url, ok=ok, code=code,
                       meaning=meaning, retryable=retryable)
    else:
        sys.stdout.write("%s  code=%d (%s)\n" % ("reachable" if ok else "unreachable", code, meaning))
        if not ok and result.stderr.strip():
            sys.stdout.write(result.stderr.strip().splitlines()[0] + "\n")
    return 0 if ok else code


def cmd_verify(args: argparse.Namespace) -> int:
    import hashlib

    reporter = Reporter(args.jsonl)
    path = Path(args.file)
    if not path.is_file():
        return fail(reporter, EXIT_FILE_MISSING, "file not found: %s" % path)

    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    actual = digest.hexdigest()
    expected = (args.sha256 or "").strip().lower()
    why = digest_problem(expected)
    if why:
        return fail(reporter, EXIT_USAGE, why)

    ok = actual == expected

    if args.jsonl:
        reporter.event("verify", file=str(path), ok=ok,
                       expected=expected, actual=actual)
    else:
        sys.stdout.write("%s  %s\n" % ("OK" if ok else "MISMATCH", path))
        if not ok:
            sys.stdout.write("  expected %s\n  actual   %s\n" % (expected, actual))

    if not ok:
        if args.delete_on_failure:
            try:
                path.unlink()
                if not args.jsonl:
                    sys.stdout.write("  deleted (aria2 leaves failed files behind)\n")
            except OSError as exc:
                sys.stdout.write("  could not delete: %s\n" % exc)
        return 32
    return 0


# --------------------------------------------------------------------------
# daemon mode
# --------------------------------------------------------------------------

def state_path() -> Path:
    root = os.environ.get("ARIA2CLI_HOME") or str(Path.home() / ".aria2cli")
    root_path = Path(root)
    root_path.mkdir(parents=True, exist_ok=True)
    return root_path / "daemon.json"


def read_state():
    try:
        return json.loads(state_path().read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def cmd_daemon(args: argparse.Namespace) -> int:
    reporter = Reporter(args.jsonl)

    if args.action == "status":
        state = read_state()
        if not state:
            reporter.event("daemon", running=False)
            return EXIT_DAEMON_DOWN
        try:
            version = rpc(state["port"], state["secret"], "aria2.getVersion", timeout=3)
            reporter.event("daemon", running=True, pid=state.get("pid"),
                           port=state["port"], version=version.get("version"))
            return 0
        except RpcError:
            reporter.event("daemon", running=False, stale_state=True)
            return EXIT_DAEMON_DOWN

    if args.action == "stop":
        state = read_state()
        if not state:
            reporter.event("daemon", running=False)
            return 0
        try:
            rpc(state["port"], state["secret"], "aria2.saveSession", timeout=3)
            rpc(state["port"], state["secret"], "aria2.shutdown", timeout=3)
        except RpcError:
            pass
        for _ in range(20):
            time.sleep(0.25)
            try:
                rpc(state["port"], state["secret"], "aria2.getVersion", timeout=0.5)
            except RpcError:
                break
        state_path().unlink(missing_ok=True)
        reporter.event("daemon", running=False)
        return 0

    # start
    binary, problem = find_aria2c(args.aria2c)
    if problem:
        return fail(reporter, EXIT_NO_BINARY, problem)
    if not binary:
        return fail(reporter, EXIT_NO_BINARY, "aria2c not found")

    existing = read_state()
    if existing:
        try:
            rpc(existing["port"], existing["secret"], "aria2.getVersion", timeout=2)
            reporter.event("daemon", running=True, already=True,
                           pid=existing.get("pid"), port=existing["port"])
            return 0
        except RpcError:
            state_path().unlink(missing_ok=True)

    port = int(args.rpc_port) if args.rpc_port else free_port()
    secret = random_secret(24)
    download_dir = os.path.abspath(args.dir or ".")
    session_file = state_path().with_name("session.txt")

    # aria2 exits 1 with "Failed to open the file ... cause: File not found"
    # when --input-file points at a path that does not exist yet. Touch it first
    # so the very first start works. Measured.
    session_file.parent.mkdir(parents=True, exist_ok=True)
    if not session_file.exists():
        session_file.write_text("", encoding="utf-8")

    cmd = [
        binary,
        "--enable-rpc=true",
        "--rpc-listen-all=false",
        "--rpc-listen-port=%d" % port,
        "--rpc-secret=%s" % secret,
        "--dir=%s" % download_dir,
        "-x", str(min(int(args.connections), 16)),
        "-s", str(min(int(args.connections), 16)),
        "-k", args.min_split,
        "--file-allocation=none",
        "--continue=true",
        "--max-tries=%d" % args.max_tries,
        "--retry-wait=%d" % args.retry_wait,
        "--save-session=%s" % session_file,
        # 1s, not the default 60 or a "reasonable" 30. A crash gives you no
        # chance to call saveSession, so the interval is the whole recovery
        # window: measured, a 30s interval lost a task killed at 4s.
        "--save-session-interval=1",
        "--input-file=%s" % session_file,
    ] + QUIET_ARGS

    kwargs = {}
    if IS_WINDOWS:
        # Detach: no console window, survives the parent.
        kwargs["creationflags"] = 0x00000008 | 0x00000200  # DETACHED_PROCESS | NEW_PROCESS_GROUP
    else:
        kwargs["start_new_session"] = True

    proc = subprocess.Popen(cmd, stdout=subprocess.DEVNULL,
                            stderr=subprocess.DEVNULL, **kwargs)

    if not wait_for_rpc(proc, port, secret):
        stop(proc)
        return fail(reporter, 1, "daemon failed to start on port %d" % port)

    state_path().write_text(json.dumps({
        "pid": proc.pid,
        "port": port,
        "secret": secret,
        "dir": download_dir,
        "started_at": time.strftime("%Y-%m-%dT%H:%M:%S"),
    }, indent=2), encoding="utf-8")

    reporter.event("daemon", running=True, pid=proc.pid, port=port, dir=download_dir)
    return 0


def _require_state(reporter: Reporter):
    state = read_state()
    if not state:
        fail(reporter, EXIT_DAEMON_DOWN, "daemon not running (run: aria2cli.py daemon start)")
        return None
    return state


def cmd_add(args: argparse.Namespace) -> int:
    reporter = Reporter(args.jsonl)
    state = _require_state(reporter)
    if not state:
        return EXIT_DAEMON_DOWN

    options = {}
    if args.dir:
        options["dir"] = os.path.abspath(args.dir)
    if args.out:
        options["out"] = args.out
    if args.limit:
        options["max-download-limit"] = args.limit
    if args.sha256:
        options["checksum"] = "sha-256=" + args.sha256
    if args.min_split:
        options["min-split-size"] = args.min_split
    connections = min(int(args.connections), 16)
    options["max-connection-per-server"] = str(connections)
    options["split"] = str(max(connections, int(args.split) if args.split else connections))

    try:
        gid = rpc(state["port"], state["secret"], "aria2.addUri", [[args.url], options])
    except RpcError as exc:
        return fail(reporter, 1, str(exc))
    reporter.event("added", gid=gid, url=args.url)
    return 0


def cmd_batch(args: argparse.Namespace) -> int:
    """One HTTP request, N tasks, via system.multicall.

    Note: the token goes inside EVERY sub-call. Putting it at the outer level
    returns {"code":1,"message":"The parameter at 0 has wrong type."}
    """
    reporter = Reporter(args.jsonl)
    state = _require_state(reporter)
    if not state:
        return EXIT_DAEMON_DOWN

    urls = [line.strip() for line in Path(args.file).read_text(encoding="utf-8").splitlines()]
    urls = [u for u in urls if u and not u.startswith("#")]
    if not urls:
        return fail(reporter, EXIT_USAGE, "no URLs in %s" % args.file)

    base_options = {"min-split-size": args.min_split,
                    "max-connection-per-server": "16", "split": "16",
                    "--file-allocation": "none"}
    if args.dir:
        base_options["dir"] = os.path.abspath(args.dir)

    calls = []
    for url in urls:
        options = dict(base_options)
        options["out"] = args.out or ""
        if not options["out"]:
            del options["out"]
        calls.append({
            "methodName": "aria2.addUri",
            "params": ["token:" + state["secret"], [url], options],
        })

    body = {"jsonrpc": "2.0", "id": "batch", "method": "system.multicall",
            "params": [calls]}
    request = urllib.request.Request(
        "http://127.0.0.1:%d/jsonrpc" % state["port"],
        data=json.dumps(body).encode("utf-8"),
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            payload = json.loads(response.read().decode("utf-8"))
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        return fail(reporter, 6, str(exc))

    if "error" in payload:
        return fail(reporter, 1, payload["error"].get("message", "multicall failed"))

    added = 0
    for url, result in zip(urls, payload["result"]):
        if isinstance(result, list) and result:
            added += 1
            reporter.event("added", gid=result[0], url=url)
        else:
            reporter.event("error", code=1, meaning="add_failed",
                           retryable=False, message=str(result), url=url)

    reporter.event("batch", requested=len(urls), added=added)
    return 0 if added == len(urls) else 1


def cmd_ls(args: argparse.Namespace) -> int:
    reporter = Reporter(args.jsonl)
    state = _require_state(reporter)
    if not state:
        return EXIT_DAEMON_DOWN

    try:
        active = rpc(state["port"], state["secret"], "aria2.tellActive") or []
        waiting = rpc(state["port"], state["secret"], "aria2.tellWaiting", [0, 100]) or []
        stopped = rpc(state["port"], state["secret"], "aria2.tellStopped", [0, 100]) or []
    except RpcError as exc:
        return fail(reporter, 6, str(exc))

    # tellActive takes no positional arguments; tellWaiting/tellStopped take (offset, num).
    rows = active + waiting + stopped
    if not rows:
        reporter.event("list", count=0)
        return 0
    for task in rows:
        total = int(task.get("totalLength") or 0)
        done = int(task.get("completedLength") or 0)
        files = task.get("files") or []
        reporter.event(
            "task",
            gid=task.get("gid"),
            status=task.get("status"),
            percent=round(done * 100.0 / total, 2) if total else 0.0,
            bytes=done,
            total=total,
            speed_bps=int(task.get("downloadSpeed") or 0),
            connections=int(task.get("connections") or 0),
            path=files[0].get("path") if files else None,
        )
    return 0


def cmd_wait(args: argparse.Namespace) -> int:
    reporter = Reporter(args.jsonl)
    state = _require_state(reporter)
    if not state:
        return EXIT_DAEMON_DOWN

    deadline = time.time() + args.timeout if args.timeout else None
    while True:
        if deadline and time.time() > deadline:
            return fail(reporter, EXIT_USAGE, "timeout waiting for %s" % args.gid)
        try:
            status = rpc(state["port"], state["secret"], "aria2.tellStatus",
                         [args.gid, ["status", "completedLength", "totalLength",
                                     "errorCode", "errorMessage", "files"]])
        except RpcError as exc:
            return fail(reporter, EXIT_DAEMON_DOWN, str(exc))

        st = status.get("status")
        if st == "complete":
            files = status.get("files") or []
            path = files[0].get("path") if files else None
            reporter.event("completed", gid=args.gid, path=path,
                           bytes=int(status.get("completedLength") or 0))
            return 0
        if st in ("error", "removed"):
            return fail(reporter, int(status.get("errorCode") or 1),
                        status.get("errorMessage") or "")
        time.sleep(args.interval)


# --------------------------------------------------------------------------
# argument parsing
# --------------------------------------------------------------------------

def add_common_flags(parser: argparse.ArgumentParser, *, url: bool) -> None:
    if url:
        parser.add_argument("url", help="URL / magnet / torrent path")
    parser.add_argument("-d", "--dir", help="download directory")
    parser.add_argument("-o", "--out", help="output filename (relative to --dir)")
    parser.add_argument("-x", "--connections", type=int, default=filter_wanted("ARIA2CLI_CONNECTIONS", DEFAULT_CONNECTIONS),
                        help="connections per server, clamped to 16 (default: 16)")
    parser.add_argument("--split", type=int, default=None,
                        help="split count (default: same as --connections)")
    parser.add_argument("-k", "--min-split", default=DEFAULT_MIN_SPLIT,
                        help="min split size; below 2x this aria2 will not split (default: 1M)")
    parser.add_argument("--max-tries", type=int, default=5)
    parser.add_argument("--retry-wait", type=int, default=2)
    parser.add_argument("--limit", help="rate limit, e.g. 2M (aria2 --max-download-limit)")
    parser.add_argument("--sha256", help="expected sha256; the file is deleted on mismatch")
    parser.add_argument("-H", "--header", action="append", default=[],
                        help="extra request header, repeatable")
    parser.add_argument("--user-agent")
    parser.add_argument("--referer")
    parser.add_argument("--proxy", help="proxy URL; maps to --all-proxy (never bare --proxy)")
    parser.add_argument("--allow-overwrite", action="store_true",
                        help="overwrite an existing file instead of renaming it")
    parser.add_argument("--no-rename", action="store_true",
                        help="fail with exit 13 if the target exists; also implies "
                             "--continue=false, since --continue reports a complete "
                             "file as finished (exit 0) instead")
    parser.add_argument("--force", action="store_true",
                        help="with --no-rename, keep --continue=true enabled")
    parser.add_argument("--aria2c", help="explicit path to the aria2c binary")
    parser.add_argument("--jsonl", action="store_true", help="emit JSONL events")
    parser.add_argument("--rpc-port", type=int, help="RPC port (default: a free one)")
    parser.add_argument("--rpc-secret", help="RPC secret (default: a random one)")


def filter_wanted(env_name: str, default: int) -> int:
    try:
        return int(os.environ.get(env_name, default))
    except ValueError:
        return default


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="aria2cli.py",
        description="Agent-safe aria2c wrapper. Options may appear before or after the URL.",
    )
    sub = parser.add_subparsers(dest="command", required=True)

    dl = sub.add_parser("dl", help="download one URL in a one-shot process")
    add_common_flags(dl, url=True)
    dl.add_argument("--interval", type=float, default=1.0, help="progress poll interval (s)")
    dl.add_argument("--quiet-progress", action="store_true")
    dl.add_argument("--keep-on-failure", action="store_true",
                    help="keep the file when the checksum fails")
    # No nargs=REMAINDER here. REMAINDER swallows every option that follows the
    # URL, which is what broke the upstream download.py. Unknown arguments are
    # collected by parse_known_args in main() instead.
    dl.set_defaults(func=cmd_dl, aria2_args=[])

    check = sub.add_parser("check", help="preflight a URL with --dry-run (no download)")
    check.add_argument("url")
    check.add_argument("--proxy")
    check.add_argument("-H", "--header", action="append", default=[])
    check.add_argument("--aria2c")
    check.add_argument("--jsonl", action="store_true")
    check.set_defaults(func=cmd_check)

    verify = sub.add_parser("verify", help="verify a file against a sha256")
    verify.add_argument("file")
    verify.add_argument("--sha256", required=True)
    verify.add_argument("--delete-on-failure", action="store_true")
    verify.add_argument("--jsonl", action="store_true")
    verify.set_defaults(func=cmd_verify)

    daemon = sub.add_parser("daemon", help="manage the background RPC daemon")
    daemon.add_argument("action", choices=["start", "stop", "status"])
    daemon.add_argument("-d", "--dir", default=None)
    daemon.add_argument("-x", "--connections", type=int, default=DEFAULT_CONNECTIONS)
    daemon.add_argument("-k", "--min-split", default=DEFAULT_MIN_SPLIT)
    daemon.add_argument("--max-tries", type=int, default=5)
    daemon.add_argument("--retry-wait", type=int, default=2)
    daemon.add_argument("--aria2c")
    daemon.add_argument("--rpc-port", type=int)
    daemon.add_argument("--jsonl", action="store_true")
    daemon.set_defaults(func=cmd_daemon)

    add = sub.add_parser("add", help="queue a URL on the daemon")
    add.add_argument("url")
    add.add_argument("-d", "--dir")
    add.add_argument("-o", "--out")
    add.add_argument("-x", "--connections", type=int, default=DEFAULT_CONNECTIONS)
    add.add_argument("--split", type=int, default=None)
    add.add_argument("-k", "--min-split", default=DEFAULT_MIN_SPLIT)
    add.add_argument("--limit")
    add.add_argument("--sha256")
    add.add_argument("--jsonl", action="store_true")
    add.set_defaults(func=cmd_add)

    batch = sub.add_parser("batch", help="queue every URL in a file via system.multicall")
    batch.add_argument("file")
    batch.add_argument("-d", "--dir")
    batch.add_argument("-o", "--out", help="force the same filename for all (rare)")
    batch.add_argument("-k", "--min-split", default=DEFAULT_MIN_SPLIT)
    batch.add_argument("--jsonl", action="store_true")
    batch.set_defaults(func=cmd_batch)

    ls = sub.add_parser("ls", help="list tasks on the daemon")
    ls.add_argument("--jsonl", action="store_true")
    ls.set_defaults(func=cmd_ls)

    wait = sub.add_parser("wait", help="block until a daemon task finishes")
    wait.add_argument("gid")
    wait.add_argument("--interval", type=float, default=1.0)
    wait.add_argument("--timeout", type=float, default=0)
    wait.add_argument("--jsonl", action="store_true")
    wait.set_defaults(func=cmd_wait)

    return parser


def main(argv=None) -> int:
    parser = build_parser()
    # parse_known_args, not REMAINDER: options before OR after the URL must work.
    # Anything unrecognised is passed through to aria2c verbatim.
    args, extras = parser.parse_known_args(argv)
    extras = [e for e in extras if e != "--"]
    if extras and not hasattr(args, "aria2_args"):
        parser.error("unrecognized arguments: %s" % " ".join(extras))
    if hasattr(args, "aria2_args"):
        args.aria2_args = extras

    try:
        return args.func(args)
    except ChecksumMismatch as exc:
        reporter = Reporter(getattr(args, "jsonl", False))
        return fail(reporter, 32, str(exc))
    except KeyboardInterrupt:
        return 130


if __name__ == "__main__":
    sys.exit(main())
