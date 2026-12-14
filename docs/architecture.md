# Architecture

PortGlide is a native SwiftUI macOS application with three layers:

- `Models` defines validated server profiles, supported applications, and SSH argument builders.
- `Services` owns persistence, process execution, tunnel lifecycle, and status checks.
- `Views` renders profiles and explicit user actions.

## Connection boundaries

SOCKS5 and RDP tunnels are separate SSH processes. Before stopping a listener, PortGlide verifies the PID command contains the expected SSH alias, forwarding mode, endpoint, and port. An unrelated process is never terminated.

The system proxy is a local HTTP/HTTPS bridge layered over the selected SOCKS5 tunnel. It accepts HTTP CONNECT and ordinary HTTP proxy requests only on `127.0.0.1`, negotiates the destination through SOCKS5, and relays bytes without inspecting TLS payloads. PortGlide snapshots the active macOS network service before applying Web Proxy and Secure Web Proxy through the standard administrator authorization dialog. The snapshot is persisted until a verified restore succeeds.

Stopping SOCKS5 first triggers restoration of the system proxy. Profiles with an active system-proxy session cannot be edited or removed, and normal application termination is blocked so macOS is not intentionally left pointing at a stopped in-process bridge.

The WhatsApp bridge listens only on 127.0.0.1. Chat traffic on port 5222 goes to g.whatsapp.net on port 5222, and media traffic on port 7777 goes to whatsapp.net on port 443. Each connection verifies the SOCKS5 process and profile before sending any bytes. PortGlide passes the destination name to SOCKS5 and closes failed connections without a direct fallback. It does not log the traffic or terminate media TLS. The only persisted WhatsApp preference is a local profile UUID.

Remote OpenVPN controls call a validated service name through `sudo -n systemctl start|stop`. Starting OpenVPN does not start RDP. Opening an RDP client is a separate user action.

The optional device-local VPN uses the Mac’s OpenVPN Connect profile. The native client prompts for the password. A loopback listener forwards encrypted datagrams over the SSH session to a fixed public VPN gateway. The desktop socket opens on the interface reported by that native session.

Supported desktop applications receive proxy environment variables and a Chromium-compatible `--proxy-server` argument. Running applications are detected through LaunchServices and are never restarted automatically.

## Storage

Application Support contains private connection metadata and the previous network proxy settings. Profile files and their recovery copy are readable only by the current user and must stay outside Git. OpenSSH manages SSH keys. In server VPN mode PortGlide reads the owner's protected local profile and sends its client private key and TLS authentication key over SSH stdin. In device-local mode OpenVPN Connect handles the client profile.

For the private server profile, an OpenSSH dynamic forward carries browser and application requests. The VPS resolves configured work names locally. Firewall rules restrict configured work addresses to the dedicated VPN device and block forwarding to the VPN from other interfaces. The HTTP CONNECT listener on the Mac remains available with the system proxy switch off. The RDP button starts the remote VPN when needed and opens an SSH local forward to the configured desktop.
