# ShareKeeper Roadmap

## Next priorities

- [x] Adopt already-mounted shares
  - [x] Detect active SMB, NFS, FTP, WebDAV, and WebDAVS mounts
  - [x] Review detected settings before saving
  - [x] Enter credentials and save one share at a time
- [x] Improve connection diagnostics
  - [x] Report DNS, reachability, authentication, and share-path failures
  - [x] Offer a clear next step for each failure
  - [x] Add a secret-safe diagnostic report copy action
- [x] Add per-share reconnect controls
  - [x] Pause automatic reconnect
  - [x] Retry immediately
  - [x] Customize retry behavior
- [x] Persist diagnostics and connection history
  - [x] Export event history
  - [x] Keep support-friendly logs beyond the bounded in-memory history
- [ ] Support Apple Shortcuts and automation
  - [ ] Add mount and unmount actions
  - [ ] Add test and status actions
  - [ ] Add shell-friendly status output or an XPC command interface
  - [ ] Add URL schemes for Settings and share testing

## Network and configuration

- [ ] Discover SMB, NFS, and WebDAV shares through Bonjour or nearby servers
- [ ] Add a guided share setup flow
- [ ] Cache discovery results for offline use
- [ ] Add named location profiles
  - [ ] Combine shares, Wi-Fi filters, mount delays, and notifications
  - [ ] Switch profiles automatically or from the menu bar
- [ ] Add mount scheduling
  - [ ] Mount during selected hours
  - [ ] Mount only while charging
  - [ ] Mount only on selected networks or interface up / route reachable
- [ ] Add a grace period before sleep or manual unmount
- [ ] Distinguish untrusted networks, captive portals, VPN transitions, and unavailable routes
- [x] Make retry delays and attempt limits configurable per share
- [ ] Make wake behavior configurable per share

## Share management

- [x] Support multiple share/export paths per share
- [ ] Add customs icons or groups
- [ ] Add Finder and Shortcuts bookmarks for frequently used folders
- [ ] Show volume capacity and free space where supported
- [ ] Add optional auto-unmount after inactivity or network changes
- [ ] Track latency, mount age, retry count, and last successful connection
- [ ] Warn before stale mounts become unusable
- [ ] Surface server reachability separately from authentication errors
- [x] Add configuration import and export
  - [x] Exclude credentials by default
  - [x] Support explicitly confirmed encrypted credential export
  - [x] Prompt for credentials or matching Keychain items on import
  - [x] Add setup validation and migration checklist
- [ ] Support multiple configuration profiles with user-tied Keychain credentials

## Rsync sync and backups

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

## Release and distribution

- [x] Publish beta builds to OpenArtifact with a separate Homebrew cask
- [x] Report GitHub Actions status to Codeberg

## Later consideration

- [ ] Run approved user-configured scripts after mount, unmount, success, or repeated failure
- [ ] Require explicit confirmation before adding scripts
- [ ] Run external actions out of process
