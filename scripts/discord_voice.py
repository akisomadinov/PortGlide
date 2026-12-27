"""User-side owner. Keep SSH, its credentials and all profile data out of the admin helper."""
import os
from pathlib import Path
import re
import select
import shlex
import socket
import struct
import subprocess
import sys
import tempfile
import time


def stop(child):
    if child.poll() is None:
        child.terminate()
        try:
            child.wait(timeout=3)
        except subprocess.TimeoutExpired:
            child.kill()
            child.wait()


def connect(listener, admin, deadline):
    while time.monotonic() < deadline and admin.poll() is None:
        ready, _, _ = select.select([0, listener], [], [], 0.3)
        if 0 in ready:
            raise EOFError
        if listener in ready:
            peer, _ = listener.accept()
            # macOS xucred starts with a version and the peer's effective UID.
            # Only the authorized route helper may obtain the SSH transport.
            if struct.unpack_from("=II", peer.getsockopt(0, socket.LOCAL_PEERCRED, 256)) == (0, 0):
                return peer
            peer.close()
    raise RuntimeError("Authorization cancelled")


def start(alias):
    if not re.fullmatch(r"[a-zA-Z0-9][a-zA-Z0-9_.-]*", alias):
        raise ValueError("Invalid alias")
    folder = Path(__file__).parent
    remote = (folder / "discord_relay.py").read_text()
    helper = (folder / "discord_route.py").read_text()
    # Read both resources before prompting. The elevated interpreter opens no
    # scripts, configuration, SSH key, or other file from a user-writable path.
    prompt = '''on run argv
        set command to "/usr/bin/python3 -I -S -B -c " & quoted form of (item 1 of argv) & " " & quoted form of (item 2 of argv)
        do shell script command with prompt "PortGlide: временный маршрут для голоса и видео Discord" with administrator privileges
    end run'''
    with tempfile.TemporaryDirectory(prefix="pgv-", dir="/private/tmp") as tmp, socket.socket(socket.AF_UNIX) as listener:
        path = tmp + "/voice"
        listener.bind(path)
        listener.listen(2)
        admin = subprocess.Popen(["/usr/bin/osascript", "-e", prompt, helper, path],
                                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            deadline = time.monotonic() + 120
            with connect(listener, admin, deadline) as control, connect(listener, admin, deadline) as stream:
                listener.close()
                ssh = subprocess.Popen([
                    "/usr/bin/ssh", "-T", "-a", "-x", "-o", "ClearAllForwardings=yes",
                    "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ConnectTimeout=8",
                    "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=2", "--", alias,
                    "/usr/bin/python3 -I -S -B -u -c " + shlex.quote(remote)
                ], stdin=stream, stdout=stream, stderr=subprocess.DEVNULL)
                stream.close()
                try:
                    while True:
                        ready, _, _ = select.select([0, control], [], [], 1)
                        if 0 in ready or ssh.poll() is not None or admin.poll() is not None:
                            break
                        if control in ready:
                            status = control.recv(128)
                            if not status:
                                break
                            os.write(1, status)
                finally:
                    control.close()
                    stop(ssh)
        finally:
            try:
                admin.wait(timeout=2)
            except subprocess.TimeoutExpired:
                stop(admin)


if __name__ == "__main__":
    start(sys.argv[1])
