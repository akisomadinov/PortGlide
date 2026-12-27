# Architecture

PortGlide is a native SwiftUI macOS application with three layers:

- `Models` defines validated server profiles, supported applications, and SSH argument builders.
- `Services` owns persistence, process execution, tunnel lifecycle, and status checks.
- `Views` renders profiles and explicit user actions.

## Connection boundaries

SOCKS5 and RDP listeners belong to PortGlide-owned child processes and immutable profile snapshots. Each local TCP client is matched to its actual loopback socket owner and explicitly approved for that process lifetime. Transfers use separate OpenSSH direct forwarding streams, with connection sharing disabled and concurrent SSH handshakes bounded. No reusable SOCKS backend or SSH control socket is published.

The system proxy is a per-profile local HTTP/HTTPS bridge layered over that profile’s SOCKS5 process. It authorizes the socket owner and checks the exact connected upstream peer before sending data. HTTP CONNECT preserves its end-to-end TLS payload. Ordinary HTTP forwards one validated request at a time with consistent authority and bounded framing; subsequent requests reconnect. PortGlide snapshots the active macOS network service before applying Web Proxy and Secure Web Proxy through the standard administrator authorization dialog. The snapshot is persisted until a verified restore succeeds.

Stopping SOCKS5 first triggers restoration of the system proxy. Profiles with an active system-proxy session cannot be edited or removed, and normal application termination is blocked so macOS is not intentionally left pointing at a stopped in-process bridge.

The WhatsApp bridge listens only on 127.0.0.1. Chat traffic on port 5222 goes to g.whatsapp.net on port 5222, and media traffic on port 7777 goes to whatsapp.net on port 443. Each connection verifies the SOCKS5 process and profile before sending any bytes. PortGlide passes the destination name to SOCKS5 and closes failed connections without a direct fallback. It does not log the traffic or terminate media TLS. The only persisted WhatsApp preference is a local profile UUID.

Remote OpenVPN controls call a validated service name through `sudo -n systemctl start|stop`. Starting OpenVPN does not start RDP. Opening an RDP client is a separate user action.

The optional device-local VPN uses the Mac’s OpenVPN Connect profile. The native client prompts for the password. A loopback listener forwards encrypted datagrams over the SSH session to a fixed public VPN gateway. The desktop socket opens on the interface reported by that native session.

Supported desktop applications receive proxy environment variables and a Chromium-compatible `--proxy-server` argument. Running applications are detected through LaunchServices and are never restarted automatically.

## Storage

Application Support contains private connection metadata and the previous network proxy settings. Profile files and their recovery copy are readable only by the current user and must stay outside Git. OpenSSH manages SSH keys. In server VPN mode PortGlide reads the owner's protected local profile and sends its client private key and TLS authentication key over SSH stdin. In device-local mode OpenVPN Connect handles the client profile.

For server profiles with separate personal and work SSH aliases, the registered work hostnames, RDP target and private IP or local names select the work SSH backend. Public destinations select the personal backend. Configured work requests never fall back to the personal connection; register all split-horizon work names explicitly. Firewall rules restrict configured work addresses to the dedicated VPN device and block forwarding to the VPN from other interfaces. The HTTP CONNECT listener on the Mac remains available with the system proxy switch off. The RDP button starts the remote VPN when needed and opens an SSH local forward to the configured desktop.
