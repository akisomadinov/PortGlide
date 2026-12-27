<p align="center">
  <img src="Assets/AppIcon.png" width="160" alt="PortGlide app icon">
</p>

<h1 align="center">PortGlide</h1>

<p align="center">
  A native macOS switchboard for SSH tunnels, SOCKS5 proxies, remote OpenVPN services, and RDP connections.
</p>

PortGlide keeps multi-server connection workflows in one place. Select a server profile, start only the services you need, and see their state without opening Terminal.

## Features

- Multiple server and country profiles
- SSH connectivity checks
- Managed SOCKS5 tunnels with safe process ownership checks
- Local chat and media proxy for WhatsApp Desktop through the selected SOCKS5 tunnel
- One-click macOS HTTP/HTTPS proxy through the selected SOCKS5 tunnel
- Independent remote OpenVPN start/stop controls
- Server-side OpenVPN, a password update dialog, and device-only macOS Keychain storage
- Independent RDP tunnel switch for an existing desktop client
- Launch supported desktop applications, including JetBrains Rider, through the selected SOCKS5 proxy
- Local `.ovpn` handoff to an installed VPN client
- Certificate files remain outside the repository and application profile store

## Download macOS app

Download the application archive from [GitHub Releases](https://github.com/akisomadinov/PortGlide/releases/latest), extract `PortGlide.app`, and place it in Applications. Configure your own SSH aliases and connection profiles after installation. No connection profiles or credentials are bundled.

The downloadable app uses an ad hoc code signature and is not Apple-notarized. macOS may require additional verification before launch.

## Requirements

- macOS 14 or newer
- Apple Command Line Tools with Python 3 for the local proxy helpers
- Swift 5.10 or newer (for building from source)
- SSH aliases configured in `~/.ssh/config`
- Optional: Windows App or another `.rdp` client
- Optional: an OpenVPN client associated with `.ovpn` files

## Build and run

Double-click `RUN-PORTGLIDE.command`, or run:

```bash
./scripts/build-app.sh
```

The signed development bundle is created at `build/PortGlide.app`.

To install independently of the source checkout:

```bash
./scripts/install-user.sh
```

This creates `~/Applications/PortGlide.app`. Removing the checkout does not remove the installed application or its profiles.

For development:

```bash
swift run PortGlide
swift test
python3 -B -m unittest discover -s Tests -p 'test_*.py' -v
```

## Configuration

PortGlide stores local connection profiles in:

```text
~/Library/Application Support/PortGlide/profiles.json
~/Library/Application Support/PortGlide/profiles.backup.json
```

Connection profiles contain private infrastructure metadata and stay outside Git. SSH hostnames, users, ports, and identity files remain in `~/.ssh/config`. VPN profiles and private keys are never copied into the repository or application profile store. Profile files and their recovery copy are readable only by the current user.

For server-side OpenVPN, enter the current password in **Обновить пароль**. PortGlide saves it to the device-only Mac Keychain after successful authentication. The VPS uses the credentials and client keys in memory while connected. The optional device-local profile uses OpenVPN Connect on the Mac.

The `Системный HTTP/HTTPS proxy` action starts a local HTTP bridge and applies it to the active macOS network service. macOS asks for administrator confirmation when the setting is enabled or disabled. PortGlide restores the previous proxy configuration when the action is turned off.

See [Configuration](docs/configuration.md) and [Architecture](docs/architecture.md) for details.

## Security

Never commit credentials, server addresses, local connection profiles, VPN certificates, private keys, or network captures. Use reserved example domains and documentation addresses in fixtures. PortGlide passes commands as argument arrays without constructing local shell commands from profile values.

GitHub Actions scans the complete Git history with Gitleaks and additional checks for private network hosts, personal home paths, and local connection state. Run `gitleaks git --log-opts=--all --redact=100` before publishing changes; `.gitignore` does not remove files already tracked by Git.

Please report vulnerabilities according to [SECURITY.md](SECURITY.md).

## License

PortGlide is free and open source under the [MIT License](LICENSE).
