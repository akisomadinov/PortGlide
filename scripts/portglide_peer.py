"""Authorize a TCP loopback peer using the kernel's socket table and user consent."""
import ctypes
import hashlib
import os
from pathlib import Path
import re
import stat
import subprocess
import threading
import uuid


def socket_owner(output, source_port, destination_port, uid):
    expected = f"127.0.0.1:{source_port}->127.0.0.1:{destination_port}"
    owners = set()
    pid = owner = None
    for line in output.splitlines():
        if line.startswith("p"):
            pid, owner = line[1:], None
        elif line.startswith("u"):
            owner = line[1:]
        elif line == "n" + expected and owner == str(uid) and pid and pid.isdecimal():
            owners.add(int(pid))
    return next(iter(owners)) if len(owners) == 1 else None


def peer_pid(peer, local):
    if not peer or not local or peer[0] != "127.0.0.1" or local[0] != "127.0.0.1":
        return None
    try:
        result = subprocess.run(["/usr/sbin/lsof", "-nP", "-a", "-u", str(os.getuid()),
                                 f"-iTCP@127.0.0.1:{peer[1]}", "-sTCP:ESTABLISHED", "-Fpun"],
                                capture_output=True, timeout=3, text=True)
        if result.returncode == 0:
            return socket_owner(result.stdout, peer[1], local[1], os.getuid())
    except (OSError, ValueError, subprocess.SubprocessError):
        pass
    return None


class BSDInfo(ctypes.Structure):
    # Darwin struct proc_bsdinfo (PROC_PIDTBSDINFO). Includes microsecond start time.
    _fields_ = [("fields", ctypes.c_uint32 * 12), ("comm", ctypes.c_char * 16),
                ("name", ctypes.c_char * 32), ("details", ctypes.c_uint32 * 6),
                ("seconds", ctypes.c_uint64), ("microseconds", ctypes.c_uint64)]


def process_identity(pid):
    if not pid or pid <= 1:
        return None
    try:
        library = ctypes.CDLL("/usr/lib/libproc.dylib")
        info = BSDInfo()
        size = ctypes.sizeof(info)
        if library.proc_pidinfo(pid, 3, 0, ctypes.byref(info), size) != size or info.fields[3] != pid or info.fields[5] != os.getuid():
            return None
        buffer = ctypes.create_string_buffer(4096)
        if library.proc_pidpath(pid, buffer, len(buffer)) <= 0:
            return None
        path = os.fsdecode(buffer.value)
        if path.startswith("/"):
            return pid, info.seconds, info.microseconds, path
    except (OSError, ValueError):
        pass
    return None


# The account's private configuration is shared by the Swift and Python listeners.
# Scope separates ordinary proxy access from the dedicated RDP listener.
APPROVALS = Path.home() / "Library/Application Support/PortGlide/peer-approvals"


def trusts_current_user():
    # This is local account configuration, not a credential supplied by a TCP peer.
    try:
        directory = os.open(APPROVALS.parent, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
        try:
            info = os.fstat(directory)
            if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
                return False
            fd = os.open("proxy-access-policy", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC,
                         dir_fd=directory)
            try:
                info = os.fstat(fd)
                return (stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and info.st_nlink == 1 and
                        stat.S_IMODE(info.st_mode) == 0o600 and os.read(fd, 64) == b"trust-current-user\n")
            finally:
                os.close(fd)
        finally:
            os.close(directory)
    except OSError:
        return False


def signed_approval_key(identity, scope):
    if identity is None or ".app/Contents/" not in identity[3] or not scope or not re.fullmatch(r"(?:proxy|rdp):[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", scope):
        return None
    pid, _, _, path = identity
    try:
        verify = subprocess.run(["/usr/bin/codesign", "--verify", "--strict", str(pid)],
                                capture_output=True, timeout=3)
        details = subprocess.run(["/usr/bin/codesign", "--display", "--verbose=4", str(pid)],
                                 capture_output=True, timeout=3, text=True)
        if verify.returncode or details.returncode:
            return None
        fields = dict(line.split("=", 1) for line in details.stderr.splitlines() if "=" in line)
        team = fields.get("TeamIdentifier", "")
        identifier = fields.get("Identifier", "")
        digest = fields.get("CDHash", "")
        runtime = any(line.startswith("CodeDirectory ") and "runtime" in line for line in details.stderr.splitlines())
        if not (runtime and re.fullmatch(r"[A-Z0-9]{10}", team) and identifier and
                re.fullmatch(r"[0-9a-f]{40}", digest)) or process_identity(pid) != identity:
            return None
        return scope.split(":", 1)[0] + "-" + hashlib.sha256("\0".join((scope, path, team, identifier, digest)).encode()).hexdigest()
    except (OSError, ValueError, UnicodeError, subprocess.SubprocessError):
        return None


def approval_directory(create=False):
    if create:
        APPROVALS.mkdir(mode=0o700, exist_ok=True)
    fd = os.open(APPROVALS, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW | os.O_CLOEXEC)
    info = os.fstat(fd)
    if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
        os.close(fd)
        raise PermissionError("Unsafe approval directory")
    return fd


def approved(key):
    if not key:
        return False
    try:
        directory = approval_directory()
        try:
            fd = os.open(key, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK | os.O_CLOEXEC, dir_fd=directory)
            try:
                info = os.fstat(fd)
                return (stat.S_ISREG(info.st_mode) and info.st_uid == os.getuid() and info.st_nlink == 1 and
                        stat.S_IMODE(info.st_mode) == 0o600 and os.read(fd, 7) == b"allow\n")
            finally:
                os.close(fd)
        finally:
            os.close(directory)
    except OSError:
        return False


def remember_approval(key):
    if not key:
        return False
    try:
        directory = approval_directory(create=True)
        temporary = ".portglide-" + uuid.uuid4().hex
        try:
            fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW | os.O_CLOEXEC,
                         0o600, dir_fd=directory)
            try:
                if os.write(fd, b"allow\n") != 6:
                    return False
                os.fsync(fd)
            finally:
                os.close(fd)
            os.replace(temporary, key, src_dir_fd=directory, dst_dir_fd=directory)
            return True
        finally:
            try:
                os.unlink(temporary, dir_fd=directory)
            except FileNotFoundError:
                pass
            os.close(directory)
    except OSError:
        return False


def prompt(path, cancelled, remember=False):
    script = '''on run argv
        display dialog ("Разрешить приложению подключаться через PortGlide?" & return & item 1 of argv & return & item 2 of argv) with title "Доступ к прокси PortGlide" buttons {"Запретить", "Разрешить"} default button "Запретить" cancel button "Запретить" giving up after 40
        return button returned of result
    end run'''
    child = None
    try:
        child = subprocess.Popen(["/usr/bin/osascript", "-e", script, path, "Разрешение сохранится для этой версии приложения." if remember else "Разрешение действует до завершения процесса."], stdout=subprocess.PIPE,
                                 stderr=subprocess.DEVNULL, text=True)
        for _ in range(450):
            if cancelled.wait(.1):
                return False
            if child.poll() is not None:
                return child.returncode == 0 and child.stdout.read().strip() == "Разрешить"
        return False
    except (OSError, subprocess.SubprocessError):
        return False
    finally:
        if child:
            if child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=1)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait(timeout=1)
            if child.stdout:
                child.stdout.close()


class PeerAuthority:
    def __init__(self, trusted_pid=None, scope=None):
        self.scope = scope
        self.trusted = process_identity(trusted_pid)
        self.decisions = {}
        self.condition = threading.Condition()
        self.pending = None
        self.cancelled = threading.Event()

    def cancel(self):
        self.cancelled.set()
        with self.condition:
            self.condition.notify_all()

    def authorize(self, peer, local):
        identity = process_identity(peer_pid(peer, local))
        if not identity or self.cancelled.is_set():
            return False
        if identity != self.trusted and not trusts_current_user():
            approval = signed_approval_key(identity, self.scope)
            decision = approval or identity
            ask = False
            with self.condition:
                if self.pending == decision:
                    self.condition.wait_for(lambda: self.pending != decision or self.cancelled.is_set(), timeout=45)
                if self.cancelled.is_set():
                    return False
                if approved(approval):
                    pass
                elif self.decisions.get(identity) is not True:
                    if identity in self.decisions or self.pending is not None:
                        return False
                    if len(self.decisions) >= 128:
                        self.decisions.clear()
                    self.pending = decision
                    ask = True
            if ask:
                allowed = prompt(identity[3], self.cancelled, remember=bool(approval))
                allowed = allowed and not self.cancelled.is_set() and process_identity(peer_pid(peer, local)) == identity
                if allowed and approval:
                    allowed = signed_approval_key(identity, self.scope) == approval
                with self.condition:
                    remembered = allowed and remember_approval(approval)
                    if not remembered:
                        self.decisions[identity] = allowed
                    self.pending = None
                    self.condition.notify_all()
                if not allowed:
                    return False
            elif not approved(approval) and self.decisions.get(identity) is not True:
                return False
            if approval and signed_approval_key(identity, self.scope) != approval:
                return False
        return not self.cancelled.is_set() and process_identity(peer_pid(peer, local)) == identity
