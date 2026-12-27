# Security Policy

## Reporting a vulnerability

Please use GitHub's private vulnerability reporting for security issues. Do not open a public issue containing credentials, server addresses, private keys, or exploit details.

## Secrets

PortGlide does not need repository-stored credentials. Keep these files outside the repository:

- OpenVPN profiles (`.ovpn`)
- SSH and TLS private keys
- PKCS#12 bundles (`.p12`, `.pfx`)
- Local profile exports and logs
- Profile recovery copies, system proxy state, `.env` files, and SSH configuration
- Server-specific VPN peer, OpenVPN, and firewall configuration
- RDP files, packet captures, and diagnostic exports

Profile JSON contains private connection metadata even though credentials live separately in Keychain. Both the main file and its recovery copy are restricted to the current user. Keep real hostnames, aliases, usernames, addresses, profile IDs, and certificate paths out of source, tests, documentation, and screenshots. Use `example.com`, `.example`, and documentation networks such as `192.0.2.0/24` for examples.

Before publishing, run `gitleaks git --log-opts=--all --redact=100`. CI checks all reachable commits, including deleted files. Ignore rules only prevent accidental additions; they do not clean existing Git history. Revoke exposed credentials before cleaning history. Removing public history cannot remove independent clones or forks.

Remote service control uses non-interactive `sudo -n`. Configure the narrowest possible sudoers rule for the exact `systemctl start` and `systemctl stop` commands required by a profile.

The optional device-local VPN authenticates inside OpenVPN Connect on the Mac. The profile disables password saving. SSH carries the encrypted VPN packets to the configured public gateway.

In the server VPN mode, the client authenticates to the VPN gateway on the private VPS. PortGlide sends the password and client TLS key material via authenticated SSH stdin. The root-owned helper uses tmpfs and systemd service credentials. It rejects hosts with active swap. Stopping the service releases its credentials. The running VPS and its privileged administrators can access the active session’s secrets. After successful authentication, PortGlide stores the password on the Mac with `WhenUnlockedThisDeviceOnly`.

## Local socket and privileged-operation boundaries

PortGlide authorizes the actual local TCP peer (UID, PID and process identity) before forwarding. At first launch, the user selects whether to trust every application of the current account or to require individual application approval. The individual approval mode requests per-process user approval for unsigned or ad hoc executables. The optional “Trust current user” setting permits every verified loopback connection owned by the current macOS account, including connections to the local RDP listener while it is active. The setting is shared by the application and its helpers for new connections. Connections belonging to other accounts or with an unverifiable owner are rejected in both modes. For a hardened, dynamically verified signed app bundle, an approval can be remembered for its exact executable path, team, identifier, code-directory hash and profile-specific proxy or RDP scope. A new code version requires a fresh approval. These grants are private local account configuration and can be reset from PortGlide’s menu. SSH forwarding uses separate connections with ControlMaster disabled so there is no shared mux socket to bypass the listener. The operating system account remains a trust boundary: software already controlling the account can use its own SSH credentials or change files and applications owned by that account. PortGlide does not sandbox other macOS applications.

Before Discord requests administrator authorization, the running application's signature and resource seal are verified, and its embedded hashes are matched to the exact Python source passed to the interpreter. For local builds the normal ad hoc signature and integrity checks protect against resource modification during execution. Distributed builds should use a trusted Developer ID signing identity (`PORTGLIDE_SIGN_IDENTITY`) and notarization. The Discord route is adaptive; its first discovery can be direct and a strict traffic kill switch requires platform-level network enforcement. Do not treat the feature as a full VPN.

The local proxy is fail-closed when an owned upstream or its specific connected socket cannot be verified. PortGlide attempts to reserve the saved system proxy endpoint on restart and offers network restoration even if its profile is unavailable. A forced termination can leave macOS pointing at a local port until the application is relaunched or the settings are restored.

For ordinary HTTP the bridge accepts one unambiguous request per connection. HTTPS uses CONNECT; plain HTTP protocol upgrades are not forwarded. To update the server-side VPN input deadline and control locking, install the new version of `scripts/remote/portglide-work-vpn` on the designated VPS using the existing root-owned installation procedure.
