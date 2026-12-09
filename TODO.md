# ShareKeeper Roadmap

## Next priorities

- [ ] Support Apple Shortcuts and automation
  - [ ] Add mount and unmount actions
  - [ ] Add test and status actions
  - [ ] Add shell-friendly status output or an XPC command interface
  - [ ] Add URL schemes for Settings and share testing
- [x] Add in-app update checks
  - [x] Manual **Check for Updates** from the menu bar and Settings → General → About
  - [x] Optional automatic check on launch and daily, opening the release page for download
  - [ ] Render downloaded-zip verification instructions alongside the displayed SHA-256 (display-only for now)
  - [ ] Surface intermediate releases between the installed version and the newest tag
- [ ] Add a Configuration Assistant: guided setup that discovers SMB, NFS, and WebDAV servers via Bonjour, lists their shares for selection, and caches results for offline use

## Network and configuration

- [ ] Add Wake on LAN support
  - [ ] Store target MAC address, broadcast mask, and port per share
  - [ ] Send the magic packet before a mount attempt when the server is unreachable
  - [ ] Add a configurable wake-and-wait delay before mounting, plus a Test Wake on LAN action
- [ ] Expand mount conditions beyond Wi-Fi SSID
  - [ ] Match on IPv4 CIDR allowlists and default gateway (MAC or address), covering VPN interfaces
  - [ ] Detect VPN connectivity and Ethernet vs. Wi-Fi transitions
  - [ ] Mount on a specific network appearing (gateway change) rather than any network change
- [ ] Distinguish untrusted networks, captive portals, VPN transitions, and unavailable routes in diagnostics
- [ ] Add named location profiles
  - [ ] Combine shares, Wi-Fi filters, mount delays, and notifications
  - [ ] Switch profiles automatically or from the menu bar
- [ ] Add mount scheduling
  - [ ] Mount during selected hours
  - [ ] Mount only while charging
  - [ ] Mount only on selected networks or interface up / route reachable
- [ ] Add a fallback server per share, retried when the primary mount fails
- [ ] Add a grace period before sleep or manual unmount
- [ ] Make wake behavior configurable per share

## Share management

- [ ] Add per-share mount options
  - [ ] Mount read-only
  - [ ] Custom mount point (mount at or into a chosen folder)
  - [ ] Reveal in Finder on successful mount
- [ ] Support domain and UPN-style usernames (`user@domain`) for SMB
- [ ] Add custom icons or groups for menu and popover organization
- [ ] Allow drag-and-drop reordering of shares, persisted across launches
- [ ] Show volume capacity and free space where supported
- [ ] Add optional auto-unmount after inactivity or network changes
- [ ] Track latency, mount age, retry count, and last successful connection
- [ ] Warn before stale mounts become unusable
- [ ] Support multiple configuration profiles with user-tied Keychain credentials

## Rsync/Rclone sync and backups

- [ ] Add one-way sync or backup jobs between local folders and mounted shares
  - [ ] Associate jobs with a share and clearly label source and destination
  - [ ] Provide a guided setup for folders and common options
  - [ ] Support exclusions
  - [ ] Default to dry-run preview and keep deletion disabled unless explicitly enabled
- [ ] Add manual run controls for an individual job
- [ ] Show sync progress, completion status, transferred files, and errors
- [ ] Add optional sync notifications and troubleshooting logs
- [ ] Trigger jobs when a share mounts or remounts
- [ ] Add scheduled jobs that run only while the share is mounted
- [ ] Consider versioned backup snapshots and a restore interface
- [ ] Consider file-change detection to avoid unnecessary sync runs
- [ ] Consider exclusion templates reusable across jobs
- [ ] Consider post-sync hooks and a CLI for advanced automation

### Rsync scope and safety

- Rsync jobs operate on local folders and paths on an already-mounted share; rsync does not directly connect to SMB, FTP, or WebDAV.
- Start with one-way sync or backup jobs. Do not present rsync as a two-way conflict-resolving sync tool.
- Treat sync before unmount, sleep, or network loss as best-effort; do not promise completion or rollback.
- Keep credentials out of exported job definitions and logs. Use mounted-share authentication or an appropriate secure credential mechanism.

## Later consideration

- [ ] Run approved user-configured scripts on mount, unmount, success, or repeated failure (competitors gate this behind paid tiers; ship it free)
  - [ ] Pass run-time variables (share path, name, mount event) as arguments or environment
  - [ ] Require explicit confirmation before adding scripts
  - [ ] Run external actions out of process
- [ ] Open selected files or apps when a share mounts
- [ ] Hide the mounted volume from Finder and Desktop
- [ ] Consider iCloud or file-location-based config sync across Macs
- [ ] Consider Kerberos and managed-identity authentication options
