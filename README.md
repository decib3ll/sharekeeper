<p align="center">
  <img src="icon.png" alt="ShareKeeper app icon" width="128" height="128">
</p>

<h1 align="center">ShareKeeper</h1>

<p align="center">
  <strong>Keep network shares mounted. Automatically.</strong><br>
  A lightweight macOS menu bar utility built with AppKit and Apple's native <code>NetFS</code> stack.
</p>

<p align="center">
  <a href="#requirements"><img src="https://img.shields.io/badge/macOS-27%2B-black?logo=apple&logoColor=white" alt="macOS 27 or later"></a>
  <a href="#requirements"><img src="https://img.shields.io/badge/Swift-5-F05138?logo=swift&logoColor=white" alt="Swift 5"></a>
  <a href="#features"><img src="https://img.shields.io/badge/UI-AppKit-6E56CF" alt="AppKit"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0--or--later-2F81F7" alt="GPL-3.0-or-later"></a>
</p>

<p align="center">
  <a href="https://codeberg.org/bell/sharekeeper">Codeberg</a> ·
  <a href="https://github.com/decib3ll/sharekeeper">GitHub mirror</a>
</p>

---

> ShareKeeper watches your shares in the background and reconnects them after sleep, Wi-Fi changes, server hiccups, or unexpected unmounts.

## Features

| | |
| :--- | :--- |
| **Protocols** | SMB, FTP, NFS, WebDAV, and WebDAVS |
| **Recovery** | Wake-from-sleep, network changes, stale mounts, and per-share retry policies with pause and retry-now controls |
| **Diagnostics** | Stage-aware failure classification (configuration, Wi-Fi filter, DNS, network, reachability, authentication, authorization, share path, protocol, conflict) with concrete next steps and secret-safe report copy |
| **Security** | Login Keychain credentials and optional guest/anonymous access |
| **Interface** | Menu bar status, mount/unmount actions, Finder shortcuts, optional notifications |
| **Startup** | Launch at Login through `SMAppService`, with no helper daemon |
| **Portability** | Versioned JSON configuration import/export, with credentials excluded by default and optional passphrase-encrypted credentials |
| **Logs & History** | Searchable, filterable 50-entry event browser backed by persistent `0600` JSONL history, versioned JSON export, and a mirrored `os.Logger` stream in Unified Logging |

> **Note:** macOS mounts FTP volumes as read-only. SMB server-only URLs open the macOS share picker. Ports can be set in the Port field or inline in the host (`server:8443`).

## Memory efficiency

| Technique | How it helps |
| :--- | :--- |
| **Shared snapshots** | One `AsyncStream` with `bufferingNewest(1)` drops stale state instead of queueing it, and publishes only when something changes. |
| **Lazy UI** | The popover and Settings window are built on demand and fully released when closed; controllers cancel tasks and observers in `deinit`. |
| **Bounded data** | In-memory logs are capped at 50 entries and diagnostics at one per share; on-disk event history is bounded by file size (2 MB), rotated file count (3), and age (30 days) via a single serialized writer. |
| **Event-driven** | One configurable watchdog (15/30/60s) plus network, wake, and workspace events. No timer per share. |
| **Time-bounded I/O** | Blocking DNS, NetFS, and volume calls run on utility queues with 2s/4s timeouts, so a stuck server cannot freeze the UI. |
| **Coalesced passes** | A reconciliation gate merges concurrent mount requests, and the location manager exists only during an SSID lookup. |

## Requirements

- **macOS** 27.0 or later
- **Xcode** 27 or later
- A share reachable over SMB, FTP, NFS, WebDAV, or WebDAVS

## Install

### Homebrew

```sh
brew install --cask decib3ll/tap/sharekeeper
```

The cask installs `ShareKeeper.app` into `/Applications` and clears the quarantine flag.

### Homebrew (beta)

```sh
brew install --cask decib3ll/tap/sharekeeper@beta
```

The beta cask tracks the latest build from `main`, published to
`https://artifacts.quantumdev.org/repos/raw/forgejo-public/sharekeeper/beta/`.
Install either the stable cask or the beta cask, not both. Beta builds are gated
on `ShareKeeperTests` and identify themselves in **Settings → General → About**
with the **Beta** channel, source branch, short commit hash, and build date.
Stable tagged builds identify themselves with **Stable** and their release tag.

### Manual

Download `ShareKeeper.zip` from [Codeberg](https://codeberg.org/bell/sharekeeper/releases) or the [GitHub mirror](https://github.com/decib3ll/sharekeeper/releases). Move `ShareKeeper.app` to `/Applications`, then run:

```sh
xattr -dr com.apple.quarantine /Applications/ShareKeeper.app
open /Applications/ShareKeeper.app
```

### Build from source

```sh
git clone https://codeberg.org/bell/sharekeeper.git
cd sharekeeper
open sharekeeper.xcodeproj
```

Select the **ShareKeeper** scheme and press **Run** (`⌘R`). For a command-line build:

```sh
xcodebuild \
  -project sharekeeper.xcodeproj \
  -scheme ShareKeeper \
  -configuration Release \
  build

mkdir -p dist
ditto -c -k --sequesterRsrc --keepParent build/Release/ShareKeeper.app dist/ShareKeeper.zip
open build/Release/ShareKeeper.app
```

ShareKeeper is a menu bar app with no Dock icon (`LSUIElement`). It is hardened at runtime and not sandboxed so it can manage network volumes.

## Usage

1. Click the ShareKeeper icon in the menu bar and open **Settings** (`⌘,`).
2. On the **Shares** tab, click **+** and choose a protocol.
3. Enter the host, optional port, and share/export path.
4. Add credentials or enable **Guest / Anonymous**.
5. Optionally set a Wi-Fi SSID filter and customize retry behavior, then use **Test Connection** and save.

The menu bar popover shows each share's status and provides **Mount All**, **Settings**, and **Quit**, plus per-share mount/unmount and open-in-Finder actions. Each share also has controls to pause or resume automatic reconnect, retry immediately, and open its retry settings. When a share is disconnected or failing, hovering over a share row in the popover or sidebar shows its diagnostic summary and recommended next step, and the share editor displays a **Connection Diagnostics** section with the stage, timestamps, retry action, and **Copy Diagnostic Report**. Right-clicking a share in the popover or in **Settings → Shares** exposes the same quick actions.


**Settings → Logs** provides a native event browser with a live health summary, text search, and level, category, and share filters. It shows the 50 most recent events (hydrated from disk across restarts) in a multi-column table alongside **Copy Diagnostic Report**, **Export Event History…** (which writes the full retained history as a versioned JSON document), **Copy Logs** (copies the currently visible rows), and **Clear** (which clears both visible and persisted history after confirmation without modifying shares, preferences, or credentials). The same events are mirrored to the macOS Unified Logging System under the `org.codeberg.bell.sharekeeper` subsystem; **Open Console** and **Copy Command** make it easy to inspect the live stream with `log stream`.

**Settings → General → Configuration** exports and imports share definitions and preferences as versioned JSON. Saved passwords are excluded by default. Encrypted credential export requires an explicit warning confirmation and a passphrase; imports validate the file first, show a migration checklist with per-share conflict and credential status, and can reuse matching Keychain items or prompt for passwords before anything is saved.

**Settings → General → About** shows the application version and build, release channel, and build provenance. Beta builds show a link to the source commit; tagged stable builds show the release tag and link to the corresponding Codeberg release.

| Event | Behavior |
| :--- | :--- |
| Watchdog | Checks shares every 15, 30, or 60 seconds (default 30). |
| Network change | Reconciles about one second later. |
| Wake from sleep | Waits three seconds for network interfaces, then reconciles. |
| Mount failure | Classifies DNS, reachability, auth, share-path, protocol, and conflict failures; uses the share's retry policy: progressive by default (5s, 15s, 30s, then 60s), exponential, or fixed interval, with an optional retry limit. Notifies after three consecutive failures. |
| Paused share | Skips automatic reconnects until resumed. Manual mount, **Mount All**, and **Retry Immediately** still work. |
| Retry limit reached | Stops automatic attempts for that share until **Retry Immediately**, a manual mount, a wake or network change, or a settings change resets the backoff. |
| Manual unmount | Stays unmounted until mounted again or **Mount All** is used. |
| Duplicate destination | Rejected by `protocol + host + port + path`. |

## Privacy

- Passwords live in the macOS Login Keychain, never in app files.
- Configuration export excludes credentials by default. Optional encrypted exports use PBKDF2-HMAC-SHA256 and AES-256-GCM, require explicit confirmation, and never store the passphrase.
- Share definitions and preferences are stored in `~/Library/Application Support/ShareKeeper/` as atomically written, `0600` JSON files. Corrupt files are quarantined rather than overwritten.
- Event history persists locally under `~/Library/Application Support/ShareKeeper/History/` in size- and age-bounded `0600` JSON Lines files, skipping corrupt lines safely without overwriting valid events.
- Copying a diagnostic report or exporting event history is always user-initiated and automatically redacts passwords, passphrases, Keychain values, encrypted credential blobs, tokens, and URL userinfo (`user:password@host`). Reports and exports may still include configured server hosts, share paths, and usernames for support.
- Unified Logging uses the `org.codeberg.bell.sharekeeper` subsystem. Event messages and share names are logged as private data; only stable metadata such as level, protocol, category, diagnostic stage, and status code is public. No passwords, passphrases, or Keychain values are written to `os.Logger`.
- No telemetry, analytics, or cloud uploads. ShareKeeper only connects to servers you configure.
- Location access is used only to read the current Wi-Fi SSID for network filters.

## Troubleshooting

<details>
<summary><strong>A share won't mount</strong></summary>

- Check the **Connection Diagnostics** card in the share editor (or hover the share row) for the failure stage and recommended next step.
- Use **Test Connection** in the share editor to test DNS resolution, network reachability, and credentials directly.
- Confirm the host, port, and share/export path.
- Use **Copy Diagnostic Report** in the share editor or **Logs** tab, or **Export Event History…** in **Settings → Logs** to inspect retained mount events.
- For live Unified Logging diagnostics, open Console.app or run:
  `log stream --style compact --level debug --predicate 'subsystem == "org.codeberg.bell.sharekeeper"'`
  Event messages and share names are private by default; enable private data in Console or the `log` command only when needed.

</details>

<details>
<summary><strong>Authentication keeps failing</strong></summary>

- Re-enter the password and save the share.
- Allow Keychain access if macOS prompts.
- Check the server's SMB protocol version and account restrictions.

</details>

<details>
<summary><strong>A mounted volume appears frozen</strong></summary>

- ShareKeeper health-checks mounts and force-unmounts/remounts stale volumes.
- A down server stays unreachable and retries with backoff.

</details>

<details>
<summary><strong>Launch at Login or notifications do not work</strong></summary>

- Approve ShareKeeper in **System Settings > General > Login Items**.
- Allow notifications in **System Settings > Notifications > ShareKeeper**.

</details>

## Contributing

Codeberg is the canonical repository and GitHub is its mirror. Issues and pull requests are welcome at <https://codeberg.org/bell/sharekeeper>. Keep engine logic actor-isolated, UI on the main actor, and avoid unbounded queues or new dependencies.

Run the test suite locally before submitting:

```sh
xcodebuild test \
  -project sharekeeper.xcodeproj \
  -scheme ShareKeeperTests \
  -destination 'platform=macOS' \
  CODE_SIGN_IDENTITY=-
```

## License

ShareKeeper is licensed under the **GNU General Public License, version 3 or later** (GPL-3.0-or-later). See [LICENSE](LICENSE) for the full text.

> Copyright (C) 2026 belle.  
> This program comes with **absolutely no warranty**; see the license for details.

<p align="center"><sub>Not affiliated with Apple. Apple and macOS are trademarks of Apple Inc.</sub></p>
