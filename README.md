<p align="center"><img src="docs/icon.png" width="128" alt="DuoInput icon"></p>

# DuoInput

**One keyboard and mouse for your Windows PC and your Mac.** Push the cursor off the edge of one screen and it appears on the other. Your keyboard, clipboard and files follow it.

[中文说明](README.zh-CN.md) · [Usage guide (Chinese)](docs/USAGE.zh-CN.md) · [Protocol](protocol/PROTOCOL.zh-CN.md)

## Why another one?

Tools like this already exist. DuoInput was built with a few rules of its own:

- **Zero dependencies.** The Windows side is plain C# 5 compiled with the `csc.exe` that ships inside Windows. The Mac side is plain Swift. No runtimes, no frameworks, no package managers, no installer. The Windows build is a single ~250 KB `.exe`.
- **Every byte is readable.** About 8,000 lines in total (≈4,200 C#, ≈3,900 Swift). The wire protocol is written down byte by byte, with test vectors both sides check against.
- **Works where the others give up.**
  - The Windows lock screen, the password prompt and UAC dialogs, through a small SYSTEM-level helper.
  - The Mac lock screen: it wakes the display and lets you type the password from the PC keyboard.
  - Elevated (admin) windows.
- **End-to-end encrypted.** Each machine has an ECDSA P-256 identity. Every connection runs an ECDH key exchange, and you pair once by comparing a 6-digit code on both screens. Traffic is AES-256-CBC + HMAC-SHA256.

## Features

| | |
|---|---|
| Control | Both directions (PC → Mac and Mac → PC), push across the edge, hotkey switch, panic hotkey to pull input back |
| Keyboard | Full scan-code mapping, left/right modifiers, Ctrl ↔ ⌘ swap, media keys |
| Clipboard | Text, images, files and whole folders, both ways |
| Files | Drag a file to the screen edge and drop it on the blue strip. It lands in the other machine's Downloads folder. Large transfers resume after a dropped connection and yield bandwidth to your mouse. |
| Lock screen | Use the Mac while the PC is locked. Unlock the Mac from the PC keyboard. Operate the PC's password prompt and UAC dialogs from the Mac. |
| Network | LAN first, Tailscale address as fallback, automatic reconnect |

## Requirements

- Windows 10 / 11 (x64) with .NET Framework 4.8, which is built in.
- macOS 13 or later (Apple silicon or Intel).
- Both machines on the same network, or reachable through Tailscale.
- Today: one PC + one Mac. The interface is in Chinese for now; English UI is planned.

## Install

### Windows

1. Download `DuoInput.exe` from [Releases](../../releases) and run it. The file is not code-signed yet. If SmartScreen appears, click *More info → Run anyway*.
2. Right-click the tray icon → **开机自启（装到本机）** (start at login / install), then click *Yes* on the UAC prompt. This installs to `C:\Program Files\DuoInput` and creates two scheduled tasks: the main app, which runs elevated so it can control admin windows, and a SYSTEM helper for the lock screen and UAC.
3. On first run the settings window opens. Enter the Mac's address, which the Mac menu bar shows under **本机地址**.

### Mac

1. Download `DuoInput-mac.zip` from [Releases](../../releases), unzip it and move `DuoInput.app` to `/Applications`.
2. Open it. It lives in the menu bar.
3. Grant **Accessibility** and **Input Monitoring** in *System Settings → Privacy & Security*.
4. Optional: menu → **开机自启** (start at login).

### Pair

The first time the two machines connect, both show a 6-digit code. If the codes match, click **一样，配对** (match, pair) on both. You only do this once.

## Use

- **PC → Mac:** push the cursor past the screen edge that faces the Mac (the right edge by default). Push back to return.
- **Panic:** `Ctrl+Alt+Shift+Esc` (Mac: `⌃⌥⇧Esc`) pulls keyboard and mouse back to the local machine.
- **Switch:** `Ctrl+Alt+Shift+Space`.
- **Copy and paste** anything on one side, then paste it on the other.
- **Drag files:** drag to the edge, wait for the blue strip, drop.

More in the [usage guide](docs/USAGE.zh-CN.md).

## Build from source

Neither side needs anything you don't already have.

```bat
:: Windows: uses the C# compiler that ships with Windows
windows\build.cmd
:: → build\DuoInput.exe
```

```bash
# macOS: needs the Swift compiler (Xcode or the Command Line Tools)
cd mac && ./build.sh            # ad-hoc signed build/DuoInput.app (arm64 + x86_64)
./build.sh --install            # also copies it to /Applications and starts it
# Sign with your own identity: DUOINPUT_SIGN_IDENTITY="Developer ID Application: …" ./build.sh
# Notarized release (uses the Apple ID signed in to Xcode): DUOINPUT_TEAM_ID=XXXXXXXXXX ./notarize.sh
```

## How it works

- **Connection:** the Mac listens on TCP 24810 and Windows connects to it, so Windows never opens a port.
- **Capture:** Windows captures input with low-level hooks, plus a SYSTEM helper that hooks the secure desktop. The Mac uses a `CGEventTap` and injects events with `CGEventPost`.
- **Channels:** one channel carries input, another carries files. Large transfers pause while you are moving the mouse across machines.
- **Details:** see [the protocol spec](protocol/PROTOCOL.zh-CN.md).

## License

MIT © 2026 VIATREE LLC
