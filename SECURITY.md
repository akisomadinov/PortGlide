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
