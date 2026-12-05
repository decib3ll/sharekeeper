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
| **Recovery** | Wake-from-sleep, network changes, stale mounts, and exponential backoff |
| **Security** | Login Keychain credentials and optional guest/anonymous access |
| **Interface** | Menu bar status, mount/unmount actions, Finder shortcuts, optional notifications |
| **Startup** | Launch at Login through `SMAppService`, with no helper daemon |
| **Logs** | Bounded 50-entry in-memory history |

> **Note:** macOS mounts FTP volumes as read-only. SMB server-only URLs open the macOS share picker. Ports can be set in the Port field or inline in the host (`server:8443`).

## Memory efficiency

| Technique | How it helps |
| :--- | :--- |
| **Shared snapshots** | One `AsyncStream` with `bufferingNewest(1)` drops stale state instead of queueing it, and publishes only when something changes. |
| **Lazy UI** | The popover and Settings window are built on demand and fully released when closed; controllers cancel tasks and observers in `deinit`. |
| **Bounded data** | Logs are capped at 50 entries, with no unbounded history, cache, or event queue. |
| **Event-driven** | One configurable watchdog (15/30/60s) plus network, wake, and workspace events. No timer per share. |
| **Time-bounded I/O** | Blocking NetFS and volume calls run on utility queues with 2s/4s timeouts, so a stuck server cannot freeze the UI. |
| **Coalesced passes** | A reconciliation gate merges concurrent mount requests, and the location manager exists only during an SSID lookup. |

## Requirements

- **macOS** 27.0 or later
- **Xcode** 27 or later
- A share reachable over SMB, FTP, NFS, WebDAV, or WebDAVS

The deployment target is macOS 27.0. To support an older release, lower `MACOSX_DEPLOYMENT_TARGET` and verify the APIs used by the app.

## Install

### Homebrew

```sh
brew install --cask decib3ll/tap/sharekeeper
```

The cask installs `ShareKeeper.app` into `/Applications`.

### Download a release

1. Download `ShareKeeper-1.0.0.zip` from [Codeberg](https://codeberg.org/bell/sharekeeper/releases) or the [GitHub mirror](https://github.com/decib3ll/sharekeeper/releases).
2. Unzip it and move `ShareKeeper.app` to `/Applications`.
3. Because the app is self-signed and not notarized, macOS will quarantine it. Remove the quarantine flag and launch it:

```sh
xattr -dr com.apple.quarantine /Applications/ShareKeeper.app
open /Applications/ShareKeeper.app
```

Only run this for a build you trust. Alternatively, try to open the app once, then go to **System Settings → Privacy & Security** and click **Open Anyway**.

The published build targets macOS 27.0 or later on Apple Silicon (`arm64`).

### Build from source

```sh
git clone https://codeberg.org/bell/sharekeeper.git
cd sharekeeper
open sharekeeper.xcodeproj
```

In Xcode, select the **ShareKeeper** scheme and press **Run** (`⌘R`).

The project uses manual signing with the self-signed `ShareKeeper Signing` certificate so local Release builds work without an Apple Developer account. To build on another Mac, create a self-signed code-signing certificate with that name in Keychain Access, or change `CODE_SIGN_IDENTITY` to an identity available in your keychain (`-` selects ad-hoc signing).

<details>
<summary><strong>Build from the command line</strong></summary>

```sh
xcodebuild \
  -project sharekeeper.xcodeproj \
  -scheme ShareKeeper \
  -configuration Release \
  build

mkdir -p dist
ditto -c -k --sequesterRsrc --keepParent build/Release/ShareKeeper.app dist/ShareKeeper-1.0.0.zip
open build/Release/ShareKeeper.app
```

This produces a locally signed, non-notarized build. Distributing it to other Macs requires either removing the quarantine flag as shown above or a Developer ID Application certificate plus notarization.

</details>

ShareKeeper is a menu bar app with no Dock icon (`LSUIElement`). It is hardened at runtime and not sandboxed so it can manage network volumes.

## Usage

1. Click the ShareKeeper icon in the menu bar and open **Settings** (`⌘,`).
2. On the **Shares** tab, click **+** and choose a protocol.
3. Enter the host, optional port, and share/export path.
4. Add credentials or enable **Guest / Anonymous**.
5. Optionally set a Wi-Fi SSID filter, then use **Test Connection** and save.

The menu bar popover shows each share's status and provides **Mount All**, **Settings**, and **Quit**, plus per-share mount/unmount and open-in-Finder actions.

| Event | Behavior |
| :--- | :--- |
| Watchdog | Checks shares every 15, 30, or 60 seconds (default 30). |
| Network change | Reconciles about one second later. |
| Wake from sleep | Waits three seconds for network interfaces, then reconciles. |
| Mount failure | Backs off at 5s, 15s, 30s, then 60s; notifies after three consecutive failures. |
| Manual unmount | Stays unmounted until mounted again or **Mount All** is used. |
| Duplicate destination | Rejected by `protocol + host + port + path`. |

## Privacy

- Passwords live in the macOS Login Keychain, never in app files.
- Share definitions and preferences are stored in `~/Library/Application Support/ShareKeeper/` as atomically written, `0600` JSON files. Corrupt files are quarantined rather than overwritten.
- No telemetry or analytics. ShareKeeper only connects to servers you configure.
- Location access is used only to read the current Wi-Fi SSID for network filters.

## Troubleshooting

<details>
<summary><strong>A share won't mount</strong></summary>

- Use **Test Connection** in the share editor.
- Confirm the host, port, and share/export path.
- Check the **Logs** tab for the NetFS error code and message.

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

## Releasing

Run the **Release** workflow from GitHub Actions and enter a semantic version such as `1.0.0`. The workflow creates the `v1.0.0` tag, builds the app on the `xcode-27` runner, publishes the GitHub and Codeberg releases, and updates the `decib3ll/homebrew-tap` cask. Do not push release tags manually.

Configure these repository secrets for a complete release:

- `HOMEBREW_TAP_TOKEN` — fine-grained token with `contents: write` on `decib3ll/homebrew-tap`
- `CODEBERG_TOKEN` — token with write access to `bell/sharekeeper`
- `MACOS_CERTIFICATE_P12`, `MACOS_CERTIFICATE_PASSWORD`, and `MACOS_SIGNING_IDENTITY` — optional signing certificate; without them the release is ad-hoc signed

## License

ShareKeeper is licensed under the **GNU General Public License, version 3 or later** (GPL-3.0-or-later). See [LICENSE](LICENSE) for the full text.

> Copyright (C) 2026 belle.  
> This program comes with **absolutely no warranty**; see the license for details.

<p align="center"><sub>Not affiliated with Apple. Apple and macOS are trademarks of Apple Inc.</sub></p>
