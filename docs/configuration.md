# Configuration

## SSH alias

Create a normal OpenSSH alias before adding a PortGlide profile:

```sshconfig
Host my-vps
    HostName example.com
    User deploy
    IdentityFile ~/.ssh/id_ed25519
    IdentitiesOnly yes
    ServerAliveInterval 15
    ServerAliveCountMax 4
```

PortGlide references `my-vps`; it does not duplicate the hostname, user, or key path.

On the first connection from an unfamiliar local process, PortGlide asks whether that process may use its proxy or desktop tunnel. Approve only the application you intentionally launched. Approval lasts for the lifetime of that process, and clients under other macOS accounts are rejected. PortGlide keeps the existing SOCKS5, HTTP, WhatsApp and RDP ports. Each forwarded TCP stream uses an independent authenticated SSH connection, with limited concurrent handshakes. This can add connection latency relative to older releases.

For a separate personal SSH alias on a server VPN profile, enter all work DNS names in **Рабочие хосты через запятую** (the `serverWorkHosts` profile field). The RDP target, private IPs and local names also use the main work alias. Public names not on the work list use the personal alias, so explicitly list any work name resolvable in public DNS. The Mac-local VPN continues to use `deviceVPN.workHosts` and `workAliases`.

Before upgrading from an older release, disable the old proxy/RDP and system proxy in that release and close it. The new version accepts only its own verified listeners. Existing profile IDs, ports and paths are retained.

## System HTTP/HTTPS proxy

Each profile has two independent local proxy ports:

- `SOCKS5 proxy` is the SSH dynamic-forwarding endpoint, for example `127.0.0.1:1089`.
- `Системный HTTP/HTTPS proxy` is the local HTTP bridge used by macOS applications, for example `127.0.0.1:11089`.

Press `Включить` in the system proxy row. PortGlide starts SOCKS5 automatically when necessary, starts the HTTP bridge, and applies it as Web Proxy and Secure Web Proxy to the active network service. Confirm the standard macOS administrator dialog. Browser extensions such as FoxyProxy are not required after that.

Before changing the network service or using another VPN/proxy, press `Выключить`. PortGlide restores the Web Proxy, Secure Web Proxy, SOCKS, PAC, auto-discovery, and bypass state captured before activation. It refuses to overwrite an already enabled external proxy or a saved authenticated proxy.

PortGlide keeps loopback and local names in the macOS proxy exceptions. The selected server or device-local profile routes its configured work addresses and hostnames through its own OpenVPN interface. Public web requests use the SSH proxy on the VPS.

Keep PortGlide open while the system proxy is active. Normal application termination is blocked until the setting is disabled; after a forced termination, reopen PortGlide to resume the bridge and then disable it normally.

## Discord

Choose **Приложения через SOCKS5 → Discord → Запустить**. Keep PortGlide open. This starts SOCKS5 if needed and launches Discord with the local HTTP bridge for HTTPS and WebSockets. The system proxy can stay off. Confirm the macOS prompt for the temporary voice route. When the status reads **Голос готов**, join or rejoin the channel. **Чат через прокси · Медиа активно** means the relay has received UDP replies.

If Discord is already open, **Подключить с прокси** reuses a client with the correct proxy or requests a normal quit and waits for it to exit before reopening. If Discord declines, quit it with **⌘Q** and launch it from PortGlide. Launching from Finder or the Dock after quitting Discord does not apply the proxy settings.

Voice and Go Live use the same switch. The relay requires Python 3 on both the Mac and the user's SSH server. It runs in a separate SSH session as the profile user, without a public listener, firewall changes or server installation. Only the local route helper requests administrator privileges. It uses macOS packet metadata and a running process signature check to detect Discord IPv4 discovery requests. UDP **destination** ports 19294–19344 and 50000–65535 are eligible. No range is opened for inbound traffic. It does not record packets. The first discovery request can leave directly. This is not a full VPN or an IP privacy guarantee.

Up to eight simultaneous flows can use separate UDP ports, even on one server. Each relay socket is connected to its specific public IP and port. The relay checks the discovery response and stream identifier before passing media. Unanswered requests are retried for up to seven seconds on the Mac. The corresponding unconfirmed server socket times out after eight seconds. Activity on one stream does not confirm another. A successful voice status alone does not confirm video delivery.

The temporary host route targets the detected media server. Only matching UDP flows go to the relay. If unrelated traffic uses that address, the helper releases the route and a packet may be lost. Routes expire after 40 seconds without outbound media traffic. Closing Discord, quitting PortGlide or stopping SOCKS5 stops the relay. If permission is denied or the relay fails, the status explicitly indicates that media may use the ordinary network. Chat remains proxied while its HTTP bridge is available. Reconnect from the same Discord row to retry.

## WhatsApp Desktop

Choose a profile in PortGlide and click **Включить** next to **WhatsApp** under **Подключения**. This starts SOCKS5 if necessary. Only one profile can own the two local ports at a time.

In WhatsApp, open **Настройки → Хранилище и данные → Прокси-сервер**. Enter these values once.

| Field | Value |
| --- | --- |
| Адрес прокси-сервера | 127.0.0.1 |
| Порт чата | 5222 (leave the local TLS switch off) |
| Порт медиа | 7777 |

Save and enable the proxy in WhatsApp. Keep PortGlide open. It remembers the enabled profile on this Mac and restores the proxy when you reopen PortGlide. Switching off WhatsApp or SOCKS5 clears that preference. To stop using the proxy altogether, turn it off in WhatsApp as well.

The [WhatsApp proxy](https://github.com/WhatsApp/proxy) handles chats and media. It does not cover calls. Other applications and system proxy settings are unaffected.

## Remote OpenVPN

Specify the systemd unit in the profile, for example `openvpn-client@client`. If remote start/stop is required, allow only the exact commands through sudoers:

```sudoers
deploy ALL=(root) NOPASSWD: /bin/systemctl start openvpn-client@client, /bin/systemctl stop openvpn-client@client
```

Adapt the username, systemctl path, and unit to your server. Do not grant unrestricted passwordless sudo.

## Private server VPN with password updates

Use `portglide-work-vpn.service` and set `remoteVPNIdentityPath` to the owner's local `.ovpn` file with mode `0600`. The VPS needs the two units and credential helper in `scripts/remote`, a fixed root-owned OpenVPN configuration with the public certificates and gateway checks, and firewall rules for the registered work addresses. The client's private key and the TLS authentication key are supplied to the service at connection time. The server requires tmpfs at `/run` and no active swap.

After applying the reviewed `/etc/portglide/work-vpn.nft` rules, store the SHA-256 of the byte output of `/usr/sbin/nft --stateless --numeric list table inet portglide_work` in the root-owned file `/etc/portglide/work-firewall.sha256`. The helper checks the live table before accepting credentials. Update this reference together with an intentional firewall policy change. OpenVPN reports readiness to systemd early, so PortGlide also waits for the dedicated VPN interface to receive its IPv4 address.

Select **Обновить пароль** and enter the current VPN login. A successful connection saves the password to macOS Keychain. **Включить** on RDP will start the server VPN if needed, then publish the loopback SSH forward. Public applications can start their proxy without a work VPN session. ChatGPT uses the loopback HTTP CONNECT proxy for HTTPS and WebSockets. The system proxy switch controls other Mac applications separately.

## VPN on the Mac through a private VPS

Import the client profile into OpenVPN Connect on the Mac. Use a single loopback UDP endpoint, keep the original gateway certificate checks, and include `auth-user-pass`, `auth-nocache` and `setenv ALLOW_PASSWORD_SAVE 0`. Add a host route for the desktop through the VPN. The managed profile in PortGlide takes the imported profile ID and the local UDP port under `deviceVPN`.

Install `scripts/portglide-vpn-relay` as root at `/usr/local/libexec/portglide-vpn-relay`. Its root-owned `/etc/portglide/vpn-peer.json` contains the official public VPN gateway's `host` and UDP `port`. The unprivileged process uses the authenticated SSH session for input and output and opens one outgoing UDP socket. The client certificate and private key stay in OpenVPN Connect on the Mac.

Select **Подключить** and enter the VPN credentials in OpenVPN Connect. Enable **RDP-туннель** to use the saved loopback address in your desktop client. The desktop socket binds to the interface reported by the authenticated VPN. Starting SOCKS5 also opens the local HTTP endpoint. For a work website add its IPv4 address to `deviceVPN.workHosts` and map its DNS name to that address under `deviceVPN.workAliases`. Both proxies select the VPN locally for those names, including when a browser sends a hostname in an HTTPS CONNECT request. TLS certificate verification uses the original hostname. Access to these sites requires the VPN and works independently of the RDP switch.

## Local VPN profile

Selecting an `.ovpn` file stores its path only. Opening it delegates to the VPN client registered in macOS.

## Interface visibility

Use the `Вид` button in a country header to hide services that are not needed on the main screen. Visibility is stored globally for PortGlide and persists between launches.

The following items can be controlled independently:

- SSH
- SOCKS5 Proxy
- system HTTP/HTTPS proxy
- WhatsApp proxy
- applications launched through SOCKS5
- local VPN profile
- remote OpenVPN
- RDP tunnel

Hiding a running service does not stop it. Use `Показать всё` to restore the default layout.
