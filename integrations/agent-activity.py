#!/usr/bin/python3
"""Translate local harness lifecycle events into system-idle sleep assertions."""

import contextlib
import ctypes as C
from datetime import date, timedelta
import fcntl
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import time
import uuid

HARNESS_NAMES = {
    "antigravity": "Antigravity",
    "codex": "Codex CLI",
    "hana": "HanaAgent",
    "qoder-cn": "Qoder CN",
    "zcode": "ZCode",
}
STATE = Path(os.environ.get("LIDSLEEP_ACTIVITY_DIR", "")) if os.environ.get("LIDSLEEP_ACTIVITY_DIR") else (
    Path.home() / "Library" / "Application Support" / "LidSleep" / "harness-activity"
)
SHELL_WRAPPERS = {"sh", "zsh", "bash", "dash", "fish", "env", "arch", "sandbox-exec", "timeout", "gtimeout"}
HANA_HOME = Path.home() / ".hanako"
ZCODE_LOGS = Path.home() / ".zcode" / "cli" / "log"
HANA_WORK_COUNTS = (
    "streamingSessions", "activeBackgroundTasks", "activeRemoteJobs", "activeCronRuns", "activeRuntimeWork",
)
libproc = C.CDLL("/usr/lib/libproc.dylib")
libproc.proc_pidinfo.argtypes = (C.c_int, C.c_int, C.c_uint64, C.c_void_p, C.c_int)
libproc.proc_pidpath.argtypes = (C.c_int, C.c_void_p, C.c_uint32)


class ProcessInfo(C.Structure):
    # Darwin sys/proc_info.h: struct proc_bsdinfo, PROC_PIDTBSDINFO = 3.
    _fields_ = [
        ("flags", C.c_uint32), ("status", C.c_uint32), ("xstatus", C.c_uint32),
        ("pid", C.c_uint32), ("ppid", C.c_uint32), ("uid", C.c_uint32),
        ("gid", C.c_uint32), ("ruid", C.c_uint32), ("rgid", C.c_uint32),
        ("svuid", C.c_uint32), ("svgid", C.c_uint32), ("reserved", C.c_uint32),
        ("comm", C.c_char * 16), ("name", C.c_char * 32),
        ("details", C.c_uint32 * 6),
        ("start_seconds", C.c_uint64), ("start_microseconds", C.c_uint64),
    ]

    @property
    def identity(self):
        return [self.pid, self.start_seconds, self.start_microseconds]


def process_info(pid):
    if type(pid) is not int or pid <= 1:
        return None
    info = ProcessInfo()
    if libproc.proc_pidinfo(pid, 3, 0, C.byref(info), C.sizeof(info)) != C.sizeof(info):
        return None
    if info.uid != os.getuid() or info.status == 5:  # SZOMB
        return None
    return info


def is_live(identity):
    info = process_info(identity[0])
    return info is not None and info.identity == identity


def process_path(pid):
    path = C.create_string_buffer(4096)
    libproc.proc_pidpath(pid, path, len(path))
    return os.fsdecode(path.value)


def hook_owner():
    pid = os.getppid()
    for _ in range(8):
        info = process_info(pid)
        if info is None:
            return None
        name = os.path.basename(process_path(pid)) or os.fsdecode(info.comm)
        if name not in SHELL_WRAPPERS:
            return info.identity
        pid = info.ppid
    return None


@contextlib.contextmanager
def locked_state():
    STATE.mkdir(mode=0o700, parents=True, exist_ok=True)
    with (STATE / ".lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        yield


def read_state(path):
    try:
        return json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError):
        return None


def write_state(path, record):
    temporary = path.with_suffix(".tmp")
    temporary.write_text(json.dumps(record), encoding="utf-8")
    temporary.replace(path)


def session_key(harness, session):
    return hashlib.sha256(f"{harness}\0{session}".encode()).hexdigest()


def display_name(harness):
    if harness.startswith("custom:"):
        label = harness[7:]
        if re.fullmatch(r"[^\W_][\w ._()+-]{0,63}", label):
            return label
    return HARNESS_NAMES.get(harness)


def mark(harness, action, event):
    session = event.get("session_id") or event.get("sessionId") or event.get("conversationId") or event.get("session") or event.get("thread_id")
    if not isinstance(session, str) or not session or len(session) > 4096:
        return
    if action == "stop" and harness == "antigravity" and event.get("fullyIdle") is False:
        return
    turn = event.get("turn_id") or event.get("turnId") or event.get("turn")
    turn = turn if isinstance(turn, str) and len(turn) <= 4096 else None
    key = session_key(harness, session)
    path = STATE / (key + ".json")

    with locked_state():
        current = read_state(path)
        if action in {"stop", "end"}:
            if current and (action == "end" or not turn or not current["turn"] or turn == current["turn"]):
                path.unlink(missing_ok=True)
            return

        owner = hook_owner()
        if owner is None:
            return
        if current and current["owner"] == owner and is_live(current["worker"]):
            if turn and turn != current["turn"]:
                write_state(path, dict(current, turn=turn))
            return

        generation = uuid.uuid4().hex
        worker = subprocess.Popen(
            [sys.executable, str(Path(__file__).resolve()), "hold", harness, key, generation],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            start_new_session=True,
        )
        info = process_info(worker.pid)
        if info is not None:
            write_state(path, {"owner": owner, "worker": info.identity, "generation": generation, "turn": turn})


@contextlib.contextmanager
def inhibit_idle_sleep(label):
    cf = C.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
    iokit = C.CDLL("/System/Library/Frameworks/IOKit.framework/IOKit")
    cf.CFStringCreateWithCString.argtypes = (C.c_void_p, C.c_char_p, C.c_uint32)
    cf.CFStringCreateWithCString.restype = C.c_void_p
    cf.CFRelease.argtypes = (C.c_void_p,)
    iokit.IOPMAssertionCreateWithName.argtypes = (C.c_void_p, C.c_uint32, C.c_void_p, C.POINTER(C.c_uint32))
    iokit.IOPMAssertionRelease.argtypes = (C.c_uint32,)
    assertion = C.c_uint32()
    kind = cf.CFStringCreateWithCString(None, b"PreventUserIdleSystemSleep", 0x08000100)
    name = cf.CFStringCreateWithCString(None, label.encode(), 0x08000100)
    try:
        result = iokit.IOPMAssertionCreateWithName(kind, 255, name, C.byref(assertion))
        if result != 0:
            raise OSError(f"IOPMAssertionCreateWithName: {result:#x}")
    finally:
        cf.CFRelease(kind)
        cf.CFRelease(name)
    try:
        yield
    finally:
        iokit.IOPMAssertionRelease(assertion)


def zcode_turn_ended(key, turn, checked):
    if not turn:
        return False
    today = date.today()
    for day in (today, today - timedelta(days=1)):
        log = ZCODE_LOGS / f"zcode-{day.isoformat()}.jsonl"
        try:
            info = log.stat()
            version = (info.st_ino, info.st_mtime_ns, info.st_size, turn)
            if checked.get(log) == version:
                continue
            with log.open("rb") as stream:
                stream.seek(max(0, info.st_size - 131_072))
                lines = stream.read(131_072).splitlines()
            checked[log] = version
        except OSError:
            continue
        for line in reversed(lines):
            if b"turn.failed" not in line and b"turn.completed" not in line:
                continue
            try:
                entry = json.loads(line)
            except ValueError:
                continue
            if (isinstance(entry, dict) and entry.get("event") in {"turn.failed", "turn.completed"}
                    and entry.get("turnId") == turn and session_key("zcode", entry.get("sessionId")) == key):
                return True
    return False


def hold(harness, key, generation):
    path = STATE / (key + ".json")
    try:
        with locked_state():  # The launching hook commits the worker record first.
            state = read_state(path)
            if not state or state["generation"] != generation or not is_live(state["owner"]):
                return
        checked_logs = {}
        next_log_check = 0
        with inhibit_idle_sleep(f"LidSleep Agent: {display_name(harness)}"):
            while True:
                state = read_state(path)
                if not state or state["generation"] != generation or not is_live(state["owner"]):
                    return
                if harness == "zcode" and time.monotonic() >= next_log_check:
                    if zcode_turn_ended(key, state["turn"], checked_logs):
                        # A new turn can reuse this worker while its old log is read.
                        with locked_state():
                            latest = read_state(path)
                            if not latest or latest["generation"] != generation:
                                return
                            if latest["turn"] == state["turn"]:
                                path.unlink(missing_ok=True)
                                return
                        continue
                    next_log_check = time.monotonic() + 1
                time.sleep(0.5)
    finally:
        with locked_state():
            state = read_state(path)
            if state and state["generation"] == generation:
                path.unlink(missing_ok=True)


def hana_activity():
    try:
        with (HANA_HOME / "server-info.json").open("rb") as record:
            info = os.fstat(record.fileno())
            if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
                return None
            server = json.loads(record.read(16_384))
        if server["host"] not in ("127.0.0.1", "::1") or server["networkMode"] != "loopback":
            return None
        pid = server["pid"]
        owner = process_info(pid)
        if owner is None or (HANA_HOME / "artifacts" / "server") not in Path(process_path(pid)).parents:
            return None
        port = server["port"]
        if type(port) is not int or not 1024 <= port <= 65535:
            return None

        with contextlib.closing(http.client.HTTPConnection(server["host"], port, timeout=1)) as connection:
            connection.request("GET", "/api/runtime/activity",
                               headers={"Authorization": "Bearer " + server["token"]})
            response = connection.getresponse()
            if response.status != 200:
                return None
            counts = json.loads(response.read(16_384))["counts"]
        if not isinstance(counts, dict) or not is_live(owner.identity):
            return None
        return any(type(counts.get(key)) is int and counts[key] > 0 for key in HANA_WORK_COUNTS)
    except (OSError, ValueError, TypeError, KeyError, http.client.HTTPException):
        return None


def observe_hana():
    last_active = 0
    with contextlib.ExitStack() as assertion:
        held = False
        while True:
            active = hana_activity()
            if active:
                last_active = time.monotonic()
            if active and not held:
                assertion.enter_context(inhibit_idle_sleep(f"LidSleep Agent: {HARNESS_NAMES['hana']}"))
                held = True
            elif held and (active is False or time.monotonic() - last_active >= 15):
                assertion.close()
                held = False
            time.sleep(3 if active is None else 1)


def main(arguments):
    if arguments == ["observe-hana"]:
        observe_hana()
        return
    if len(arguments) == 2 and arguments[0] == "stream":
        label = display_name("custom:" + arguments[1])
        if not label:
            raise SystemExit("Invalid harness name")
        with inhibit_idle_sleep("LidSleep Agent: " + label):
            while os.read(0, 4096):
                pass
        return
    if len(arguments) == 3 and arguments[0] == "hook":
        arguments = ["custom:" + arguments[1], arguments[2]]
    if (len(arguments) == 4 and arguments[0] == "hold" and display_name(arguments[1])
            and re.fullmatch("[0-9a-f]{64}", arguments[2])):
        hold(*arguments[1:])
        return
    if len(arguments) != 2 or not display_name(arguments[0]) or arguments[1] not in {"start", "stop", "end"}:
        return
    try:
        event = json.load(sys.stdin)
        if isinstance(event, dict):
            mark(arguments[0], arguments[1], event)
    except (OSError, ValueError, KeyError):
        # Hooks are observers. Local failures must never block agent work.
        pass
    print("{}")


if __name__ == "__main__":
    main(sys.argv[1:])
