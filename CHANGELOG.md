# Changelog

## 1.4.0

- Offer a one-time choice to trust applications of the current macOS account or approve applications individually. Remember approvals for verified signed application versions and profiles.
- Verify local peer ownership for proxy and RDP access; use private direct SSH streams without reusable control sockets.
- Isolate profile bridges, fail closed on upstream loss, validate single-transaction HTTP framing, and route registered work destinations only through the work backend.
- Verify Discord helper resources before administrative authorization, secure local profile and proxy state files, remove deleted profiles’ Keychain entries, and bound process and VPN helper operations.
- Preserve legacy profiles during validation changes and allow recovery of saved network settings even when a profile is unavailable.

- Launch a single Discord client with the local HTTP bridge and an on-demand SSH relay for voice and Go Live. Check the client signature and verify UDP discovery replies before forwarding media.
- Add a dedicated WhatsApp switch for local chat and media forwarding through a verified SOCKS5 tunnel.
- Add device-local VPN relaying and private server VPN sessions with credentials supplied over SSH stdin.
- Add configurable work-host routing, application ordering, visibility, color scheme, and compact window layouts.
- Launch supported managed applications through LaunchServices with proxy settings.
- Preserve profile recovery and user installation while restricting profile files to the current user.
- Replace infrastructure-specific test fixtures and scan public Git history for secrets and private connection metadata.
- Restore JetBrains Rider in the managed application list and make the main window fully resizable.
- Reliably stop the running bundle before replacement so every rebuild opens the new executable.
- Add a restorable macOS HTTP/HTTPS system proxy backed by the selected SOCKS5 tunnel.
- Add a localhost-only HTTP proxy bridge for Rider, NuGet, browsers, and other system-proxy-aware applications.
- Keep managed-application status synchronized with the actual macOS process state.
- Distinguish applications launched through PortGlide from applications opened elsewhere.
- Add OpenVPN credential rotation backed by macOS Keychain and SSH stdin.
- Refresh SOCKS5, RDP, and remote OpenVPN status from their real state every five seconds.
- Revalidate the complete OpenVPN and RDP path immediately before opening Windows App.
- Explicitly disable Remote Desktop Gateway for localhost SSH-tunnel connections.
- Recreate the generated app bundle before signing to avoid stale Finder/iCloud metadata.
- Move OpenVPN and RDP into a separate bottom `Удалённый доступ` section.
- Add persistent interface settings for hiding individual services and sections.

## 0.1.0

- Initial open-source release.
- Multi-profile SSH, SOCKS5, OpenVPN, and RDP controls.
- Per-application SOCKS5 launcher.
- Native macOS interface and signed local build workflow.
