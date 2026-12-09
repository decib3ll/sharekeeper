<p align="center">
  <img src="icon.png" alt="ShareKeeper app icon" width="128" height="128">
</p>

<h1 align="center">ShareKeeper</h1>

<p align="center">
  <strong>Keep network shares mounted. Automatically.</strong><br>
  A lightweight macOS menu bar utility that reconnects your NAS and server shares after sleep,<br>
  Wi-Fi changes, and unexpected unmounts — built with AppKit and Apple's native <code>NetFS</code> stack.<br>
  Free and open source: no trials, no helper daemons, no paid feature tiers.
</p>

<p align="center">
  <a href="#requirements"><img src="https://img.shields.io/badge/macOS-27%2B-black?logo=apple&logoColor=white" alt="macOS 27 or later"></a>
  <a href="#requirements"><img src="https://img.shields.io/badge/Swift-5-F05138?logo=swift&logoColor=white" alt="Swift 5"></a>
  <a href="#memory-efficiency"><img src="https://img.shields.io/badge/RAM-~20MB%20idle%20%C2%B7%20%3C60MB%20GUI-2ea44f" alt="About 20 MB idle, under 60 MB with UI open"></a>
  <a href="#features"><img src="https://img.shields.io/badge/UI-AppKit-6E56CF" alt="AppKit"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-GPL--3.0--or--later-2F81F7" alt="GPL-3.0-or-later"></a>
</p>

<p align="center">
  <a href="https://codeberg.org/bell/sharekeeper">Codeberg</a> ·
  <a href="https://github.com/decib3ll/sharekeeper">GitHub mirror</a>
</p>

---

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
| **Updates** | Opt-in in-app update checks against Codeberg (GitHub mirror fallback), with install-aware actions: copy the exact `brew upgrade --cask` command for Homebrew installs or download the zip for manual installs |

> **Note:** macOS mounts FTP volumes as read-only. SMB server-only URLs open the macOS share picker. Ports can be set in the Port field or inline in the host (`server:8443`).

## Why ShareKeeper

Mount managers for macOS tend to be paid apps that split core capabilities — custom mount points, mount-event scripts, robust automation — across in-app purchases, or free tools that stop at "mount and hope." ShareKeeper keeps your NAS, server, and shared-folder mounts alive in the background and adds what those apps don't: connection diagnostics that name the exact failing stage and what to do next, per-share retry policies with pause and retry-now, and encrypted configuration migration between Macs.

Everything is free under GPL-3.0. No trials, no upgrade prompts, no telemetry. It runs as a single menu bar app — hardened runtime, no privileged helper daemon, unlike commercial options that require one just to mount into `/Volumes`.

### Memory efficiency

ShareKeeper uses roughly **20 MB of RAM at idle** and stays **under 60 MB with the menu bar popover or Settings windows open**. It reaches that with a small set of deliberate engineering choices:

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

The beta cask tracks the latest build from `main`. Install either the stable cask or the beta cask, not both. Beta builds identify themselves in **Settings → General → About** with the Beta channel, source branch, short commit hash, and build date; tagged stable builds show their release tag.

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

## Usage

1. Click the ShareKeeper icon in the menu bar and open **Settings** (`⌘,`).
2. On the **Shares** tab, click **+**, choose a protocol, and enter the host, optional port, and share/export path.
3. Add credentials or enable **Guest / Anonymous**, optionally set a Wi-Fi SSID filter and retry behavior, then use **Test Connection** and save.

After that, ShareKeeper works on its own:

- The **menu bar popover** shows each share's status with **Mount All**, per-share mount/unmount, open-in-Finder, pause/resume, and **Retry Immediately** controls. Right-click a share for quick actions.
- When a share fails, hover its row (or check the **Connection Diagnostics** section in the share editor) for the failing stage and a recommended next step, with a secret-safe **Copy Diagnostic Report** action.
- **Settings → Logs** is a searchable event browser with filters, full-history JSON export, and a mirror in Unified Logging under `org.codeberg.bell.sharekeeper`.
- **Settings → General → Configuration** exports and imports shares and preferences as versioned JSON. Passwords are excluded by default and can be included in an explicitly confirmed, passphrase-encrypted export.
- **Settings → General → About** has a **Check for Updates** button, a "Last checked" line, and the **Automatically check for updates** toggle (off by default). With automatic checks on, ShareKeeper looks for a newer release once a day and shows a passive "Update available" badge in the menu bar popover; clicking it opens the same dialog the Settings button shows. Automatic checks never open windows or dialogs on their own.

| Event | Behavior |
| :--- | :--- |
| Watchdog | Checks shares every 15, 30, or 60 seconds (default 30). |
| Network change | Reconciles about one second later. |
| Wake from sleep | Waits three seconds for network interfaces, then reconciles. |
| Mount failure | Classifies DNS, reachability, auth, share-path, protocol, and conflict failures; follows the share's retry policy (progressive, exponential, or fixed) with an optional retry limit. Notifies after three consecutive failures. |
| Paused share | Skips automatic reconnects until resumed; manual mount, **Mount All**, and **Retry Immediately** still work. |
| Manual unmount | Stays unmounted until mounted again or **Mount All** is used. |

## Privacy

- ShareKeeper is a menu bar-only app with no Dock icon (`LSUIElement`). It uses the hardened runtime and is intentionally not sandboxed, because managing network volumes requires it; it only connects to servers you configure.
- Passwords live in the macOS Login Keychain, never in app files.
- Configuration export excludes credentials by default. Optional encrypted exports use PBKDF2-HMAC-SHA256 and AES-256-GCM, require explicit confirmation, and never store the passphrase.
- Share definitions and preferences are stored in `~/Library/Application Support/ShareKeeper/` as atomically written, `0600` JSON files. Corrupt files are quarantined rather than overwritten.
- Event history persists locally under `~/Library/Application Support/ShareKeeper/History/` in size- and age-bounded `0600` JSON Lines files, skipping corrupt lines safely without overwriting valid events.
- Copying a diagnostic report or exporting event history is always user-initiated and automatically redacts passwords, passphrases, Keychain values, encrypted credential blobs, tokens, and URL userinfo (`user:password@host`). Reports and exports may still include configured server hosts, share paths, and usernames for support.
- Unified Logging uses the `org.codeberg.bell.sharekeeper` subsystem. Event messages and share names are logged as private data; only stable metadata such as level, protocol, category, diagnostic stage, and status code is public. No passwords, passphrases, or Keychain values are written to `os.Logger`.
- No telemetry, analytics, or cloud uploads.
- Update checks are opt-in (**Automatically check for updates** is off by default) and are the app's only self-initiated outbound network requests. They are anonymous HTTPS GETs to the hardcoded Codeberg releases API (GitHub mirror as fallback), or to the static beta manifest for beta builds. Version numbers and release pages only: no identifiers, credentials, share names, hosts, or network configuration are sent. Manual checks use the same anonymous requests.
- Location access is used only to read the current Wi-Fi SSID for network filters.

## Troubleshooting

<details>
<summary><strong>A share won't mount</strong></summary>

- Check the **Connection Diagnostics** section in the share editor (or hover the share row in the popover) for the failing stage and recommended next step.
- Use **Test Connection** in the share editor to test DNS resolution, network reachability, and credentials directly.
- Confirm the host, port, and share/export path.
- For live diagnostics, open Console.app or run:
  `log stream --style compact --level debug --predicate 'subsystem == "org.codeberg.bell.sharekeeper"'`
  Event messages and share names are private by default; enable private data only when needed.

</details>

<details>
<summary><strong>Authentication keeps failing</strong></summary>

- Re-enter the password and save the share; use **Test Connection** to confirm credentials.
- Allow Keychain access if macOS prompts.
- Check the server's SMB protocol version and account restrictions.
- If the account is domain-based, try the `user@domain` form in the username field.

</details>

<details>
<summary><strong>A share stopped reconnecting</strong></summary>

- The share may be **paused** — resume it from the popover or use **Retry Immediately**.
- A retry limit may have been reached; **Retry Immediately**, a manual mount, or a wake/network change resets it.
- A Wi-Fi SSID filter may be excluding the current network; hover the share row to confirm the failing stage.

</details>

<details>
<summary><strong>A mounted volume appears frozen</strong></summary>

- ShareKeeper health-checks mounts and force-unmounts/remounts stale volumes.
- A down server stays unreachable and retries with backoff rather than freezing Finder.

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
