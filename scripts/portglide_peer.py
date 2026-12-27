"""Authorize a TCP loopback peer using the kernel's socket table and user consent."""
import ctypes
import os
import subprocess
import threading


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


def prompt(path, cancelled):
    script = '''on run argv
        display dialog ("Разрешить приложению подключаться через PortGlide?" & return & item 1 of argv) with title "Доступ к прокси PortGlide" buttons {"Запретить", "Разрешить"} default button "Запретить" cancel button "Запретить" giving up after 40
        return button returned of result
    end run'''
    child = None
    try:
        child = subprocess.Popen(["/usr/bin/osascript", "-e", script, path], stdout=subprocess.PIPE,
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
    def __init__(self, trusted_pid=None):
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
        if identity != self.trusted:
            ask = False
            with self.condition:
                if self.pending == identity:
                    self.condition.wait_for(lambda: self.pending != identity or self.cancelled.is_set(), timeout=45)
                if self.cancelled.is_set():
                    return False
                if identity not in self.decisions:
                    if self.pending is not None:
                        return False
                    if len(self.decisions) >= 128:
                        self.decisions.clear()
                    self.pending = identity
                    ask = True
            if ask:
                allowed = prompt(identity[3], self.cancelled)
                with self.condition:
                    self.decisions[identity] = allowed
                    self.pending = None
                    self.condition.notify_all()
            with self.condition:
                if not self.decisions.get(identity, False):
                    return False
        return not self.cancelled.is_set() and process_identity(peer_pid(peer, local)) == identity
