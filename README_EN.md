<p align="center">
  <img src="assets/OwlockIcon.svg" width="96" height="96" alt="Owlock Logo" />
</p>

<h1 align="center">Owlock</h1>

<p align="center">
  <strong>Native macOS Bluetooth Proximity Auto-Unlock & Auto-Lock on Leave (No Phone App Required)</strong><br/>
  100% Local & Offline · Multi-Key Support (iPhone / Apple Watch) · Anti-False-Lock Guards, Shortcuts Automation & Terminal <code>sudo</code> Auth
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-blue.svg" alt="License: MIT" /></a>
  <img src="https://img.shields.io/badge/Platform-macOS%2014%2B-black.svg" alt="Platform: macOS 14+" />
  <img src="https://img.shields.io/badge/Swift-Native-orange.svg" alt="Swift Native" />
  <a href="https://github.com/hurbai/Owlock/actions/workflows/ci.yml"><img src="https://github.com/hurbai/Owlock/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
</p>

<p align="center">
  <a href="README.md">简体中文</a> ·
  <strong>English</strong> ·
  <a href="CHANGELOG.md">Changelog</a> ·
  <a href="CONTRIBUTING.md">Contributing</a> ·
  <a href="LICENSE">MIT License</a>
</p>

---

## Core Features

- **No Phone App Required · Multi-Key Proximity & Hardware Detection**: Pair up to 3 personal Bluetooth keys (iPhone, Apple Watch, or backup phone) directly from your Mac—your Mac stays unlocked while any key is nearby and locks automatically only when all keys leave. Built-in GATT `0x180A / 0x2A24` model probing and full SF Symbols hardware icons identify even custom-named devices, paired with a two-segment device filter (`Phone/Watch` | `All`).
- **Walk-Up Auto-Wake & Touch-to-Unlock**:
  - **Walk-up Auto-Unlock**: Walk back to your desk without touching the keyboard or mouse—Owlock wakes the display and unlocks to the desktop in ~1.0s, supporting external monitor wake verification, approach trend fast-detection, Intel timing adaptation, and unattended boundary anti-loop protection.
  - **Touch Keyboard/Mouse Unlock**: Kernel-level `IOHIDSystem` input detection, `AXSecureTextField` focus probing, and 60Hz frame-synchronized password entry (compatible with third-party screensavers such as Fliqlo).
  - **Fine-Grained Distance Control**: Integer dBm sliders (defaults: `-64 dBm` unlock / `-74 dBm` lock), narrow-gap (`< 6 dB`) one-click spacing warning, guided walk-away calibration, and a live 60-second RSSI chart.
- **Smart Anti-False-Lock & Leave Automation**:
  - Prevents accidental locking during videos/meetings (IOKit display-sleep assertion detection) or audio playback (CoreAudio output detection); supports Quiet Hours (default `23:00–08:00`), Strict Manual Lock, and Pause Until Next Lock.
  - Choose from **Lock Only / Lock & Sleep Display / Start Screensaver** on leave, optionally auto-pause media, and trigger macOS **Shortcuts** on both leave and return.
- **Multi-Mac Desk Collaboration over Local LAN (Optional, Off by Default)**: Uses pure local Bonjour (`_owlock._tcp`) to alert you when multiple Macs claim the same Bluetooth key and optionally share real-time RSSI over your LAN with RSSI master election, local BLE yielding, weak-signal handoff, and `ping`/`pong` heartbeats.
- **Structured Multilingual Logs & Self-Diagnostics**: Inspect live structured logs (`mac_events.jsonl` / `mac_events.log`) right inside the popover with instant Simplified Chinese / Traditional Chinese / English switching, local unlock statistics, and proactive notifications if Accessibility or Bluetooth permissions are revoked.
- **Terminal `sudo` Proximity Auth (Optional)**: Powered by native macOS `/etc/pam.d/sudo_local` and a locally compiled universal (`arm64` + `x86_64`) `pam_owlock.so`. Authorizes `sudo` instantly while your key is nearby and falls back cleanly to password entry when away.
- **Native In-App Updates & Local Signing**: Built-in GitHub Releases update checker with strict SHA-256 verification and atomic replacement. Uses a local 20-year self-signed certificate (`Owlock Local Signer`) to preserve Accessibility, Bluetooth, and Keychain continuity across updates without a paid Apple Developer account.
- **Offline Privacy First**: Zero telemetry, zero analytics, zero cloud servers. Network activity is strictly limited to user-controllable GitHub Releases update checks and opt-in local-network Bonjour sharing. Your login password is stored exclusively in the local macOS Keychain.

---

## Installation

### Requirements
- macOS 14.0 (Sonoma) or later (Universal binary for Apple Silicon & Intel Macs)
- Building from source requires Xcode 15+ (Xcode 16+ recommended)

### Option 1: One-Line Installer (Recommended)

Downloads the latest release from [`hurbai/Owlock` Releases](https://github.com/hurbai/Owlock/releases), verifies its SHA-256 checksum, and configures a local 20-year code-signing certificate (`Owlock Local Signer`) so Gatekeeper stays out of your way and future in-app updates preserve your permissions:

```bash
zsh -c "$(curl -fsSL https://raw.githubusercontent.com/hurbai/Owlock/main/scripts/install_owlock.sh)"
```

### Option 2: Download `.dmg` from GitHub Releases

1. Download the latest **`Owlock-v*.dmg`** (not `Source code`) from [`hurbai/Owlock` Releases](https://github.com/hurbai/Owlock/releases).
2. Open the `.dmg` and drag `Owlock.app` into `Applications`.
3. Clear the quarantine attribute once before first launch:
   ```bash
   xattr -cr /Applications/Owlock.app
   ```
4. On first launch, Owlock guides you through one-time local certificate setup (one system password prompt) and relaunches automatically so subsequent updates preserve your Accessibility, Bluetooth, and Keychain permissions.

### Option 3: Build from Source

The repository defaults to local **ad-hoc signing**, so it builds out of the box without an Apple Developer account:

```bash
xcodebuild -project Owlock.xcodeproj -scheme OwlockMac -configuration Release clean build
```

You can also open `Owlock.xcodeproj` in Xcode, select the `OwlockMac` scheme, and build or run directly. To package a Universal (`arm64` + `x86_64`) `.dmg`, `.zip`, and `.sha256` checksum bundle into `dist/`, run `./scripts/package_release.sh`.

> **Optional signing override**: To preserve macOS Accessibility, Bluetooth, and Keychain permissions across local rebuilds using your own Apple Development Team (without modifying tracked repository files):
> ```bash
> xcodebuild -project Owlock.xcodeproj -scheme OwlockMac -configuration Release \
>   DEVELOPMENT_TEAM=<YOUR_TEAM_ID> CODE_SIGN_STYLE=Automatic CODE_SIGN_IDENTITY="Apple Development" build
> ```
> See [CONTRIBUTING.md](CONTRIBUTING.md) for full build and development notes.

### First-Time Setup

1. Click the owl icon in the menu bar:
   - Grant **Accessibility** and **Bluetooth** permissions;
   - Enter your Mac login password (encrypted locally in your macOS Keychain; never modifies your system password);
   - Select your **iPhone** or **Apple Watch** from the nearby Bluetooth list (add up to 3 keys).

### Optional: Enable Terminal `sudo` Proximity Auth

No precompiled binaries are committed to the repository. Release `.dmg` bundles already ship `scripts/install_sudo_pam.sh`, `scripts/uninstall_sudo_pam.sh`, and [`OwlockPAM/pam_owlock.c`](OwlockPAM/pam_owlock.c) inside `Owlock.app/Contents/Resources/`, so you do not need to clone the repo—just copy the command from Owlock's Settings page or run:

```bash
# For .dmg / direct-install users (no git clone required)
sudo zsh /Applications/Owlock.app/Contents/Resources/scripts/install_sudo_pam.sh

# From a local source checkout
sudo ./scripts/install_sudo_pam.sh
```

The script invokes your local `clang` toolchain to compile a universal (`arm64` + `x86_64`) `pam_owlock.so` on the spot and installs it into `/usr/local/lib/pam/pam_owlock.so` and `/etc/pam.d/sudo_local`.

---

## Security Model & FAQ

### 1. Why does opening the `.dmg` prompt to create and trust a local `Owlock Local Signer` certificate?
Owlock is an independent open-source project without a $99/year Apple Developer account. With temporary ad-hoc signing, every in-app update changes the binary's code identity, causing macOS to revoke Accessibility and Bluetooth permissions. Generating a machine-local 20-year self-signed certificate (`Owlock Local Signer`, stored in `~/Library/Application Support/Owlock/signer.keychain-db`) and adding it as a user-level code-signing trust root (`trustRoot` / `codeSign`) gives future in-app updates a consistent identity on your Mac so your permissions stay intact. Note: this is an explicit trade-off for unsigned open-source distribution that adds a local code-signing trust root on your Mac; run `./scripts/uninstall_all.sh` at any time to completely remove the certificate and its trust settings.

### 2. Where is my login password stored, and is it safe?
Your password is stored exclusively in your local **macOS Login Keychain** via native Keychain APIs with a strict Access Control List (ACL) restricted to Owlock. It is **never written to disk files, never logged**, and **never transmitted over the network**—even when optional LAN signal sharing is enabled (off by default; intended for trusted private LANs only, exchanging only RSSI readings and device identifiers; both approach auto-unlock and terminal `sudo` authorization strictly require local Bluetooth measurements, and `sudo` additionally requires an unlocked desktop plus PAM peer UID and trusted code-signature verification `identifier "com.hurbai.owlock.mac" and anchor trusted`. Note that under unsigned self-signing, the local signer keychain passphrase remains readable by your own user account; if your threat model includes same-UID malware privilege escalation, keep passwordless `sudo` disabled).

### 3. Why might macOS ask me to click "Always Allow" once on the desktop after an update (without an Apple Developer account)?
Without a paid Apple Developer certificate, macOS `securityd` requires a single explicit desktop confirmation after an updated binary accesses a strictly-scoped Keychain item. Clicking **"Always Allow"** once lets Owlock complete strict ownership handoff to the new version, ensuring lock-screen auto-unlock runs with zero prompts thereafter.

### 4. How do I perform a 100% clean uninstall with zero leftovers?
Run the complete uninstaller to remove `Owlock.app`, the Keychain password entry, the local `Owlock Local Signer` certificate and trust record, preferences, TCC privacy entries, the `sudo` PAM module, and all caches/logs:

```bash
# From a local checkout
./scripts/uninstall_all.sh

# Or run directly without cloning
zsh -c "$(curl -fsSL https://raw.githubusercontent.com/hurbai/Owlock/main/scripts/uninstall_all.sh)"
```

> **Note**: If you only want to remove runtime logs, the temporary `sudo` socket, and the `sudo` PAM module while **keeping** your `Owlock Local Signer` certificate and `/Applications/Owlock.app`, use `./scripts/cleanup_owlock.sh` instead.

---

## Uninstall

To completely remove Owlock and every associated Keychain entry, local signing certificate, preference, cache, and `sudo` PAM configuration:

```bash
./scripts/uninstall_all.sh
```

---

## License

Owlock is open-source software licensed under the [MIT License](LICENSE).
