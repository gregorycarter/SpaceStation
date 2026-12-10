# Security

SpaceStation is a local-only macOS menu bar utility that lets you name your
Spaces (virtual desktops) and switch between them. This document describes what
it does, what it needs, and how to report a problem. It reflects the source in
this repository; if the two disagree, the source wins, and please open an issue.

## Reporting a vulnerability

Please report security issues privately using GitHub's
["Report a vulnerability"](https://github.com/gregorycarter/SpaceStation/security/advisories/new)
button on the repository's Security tab (or email email@gregorycarter.net)
rather than opening a public issue.

## What the app does

- Reads the list of Spaces, the current Space, and whether WindowServer's live copy of a
  system shortcut is enabled using private WindowServer functions (`CGSMainConnectionID`,
  `CGSCopyManagedDisplaySpaces`, `CGSIsSymbolicHotKeyEnabled`). These are read-only queries.
- Reads the "Switch to Desktop N" shortcut settings from the system's
  `com.apple.symbolichotkeys` preferences (read-only).
- Stores the names you choose in `UserDefaults`
  (`~/Library/Preferences/com.gregorycarter.SpaceStation.plist`), keyed by
  Space ID.
- Optionally registers itself as a login item via `SMAppService`.
- Registers one global hotkey (default Control+Option+S; you can record another or turn it off in
  Settings, and Settings warns if it clashes with a macOS shortcut) with the
  public Carbon `RegisterEventHotKey` API to show the Space switcher. This only fires
  when that exact combination is pressed and needs no extra permission; it does not
  observe other keystrokes.
- Optionally (off by default) opens the switcher from a screen corner using a global
  mouse-moved monitor and `NSEvent.mouseLocation` (only polling at 20 ms while the pointer is near
  the corner, pausing on sleep). This needs no permission; the app only compares the position to
  the corner and does not record or store it.
- Switches Spaces by posting macOS's own "Switch to Desktop N" shortcut, or, for Spaces without
  one, by stepping with its "Move left/right a space" shortcuts. It only ever posts a shortcut that
  macOS currently has enabled, so a keystroke can't land in the frontmost app.
- Reads (read-only) the `com.apple.symbolichotkeys` and `com.apple.dock` preference domains: the
  first to know which shortcuts are enabled, the second to warn when a hot corner is already used
  by macOS.

- **Checks for updates** (the app's only network use). When you choose Check for Updates, or if you
  turn on "Check for updates automatically" in Settings (off by default; then at most once every
  24 hours at launch), it makes one anonymous HTTPS GET to GitHub's public
  `api.github.com/repos/gregorycarter/SpaceStation/releases/latest` and compares the release's tag
  with its own version. The request carries only a generic user agent (`SpaceStation/<version>`):
  no identifier, no cookies, no account and nothing stored between checks. GitHub, like any website,
  can see your IP address. It never downloads or installs anything: if a newer release exists it
  offers a link to its release page, and it only follows links that are `https://github.com/` pages
  of this repository (anything else falls back to the repository's Releases page).

## What the app does not do

- No analytics, telemetry, accounts or background network traffic. The single network feature
  is the update check described above: off unless you click Check for Updates or turn on
  automatic checks. The only URLs it opens are pages on this repository's GitHub (in your
  browser) and System Settings deep links.
- No file access beyond its own preferences: no `FileManager`, open/save panels
  or document handling.
- No event taps or keystroke capture. It only *posts* key events; it never
  *reads* your keyboard input or other apps' content.
- No screen recording, camera, microphone, location, contacts or keychain access.
- No dynamic code loading or AppleScript.

## Permissions and entitlements

| Item | Why |
|------|-----|
| Accessibility (user-granted in System Settings) | Required by macOS to post the Control+number key events that switch Spaces. |
| `com.apple.security.app-sandbox = false` | The private Space APIs and the system shortcut preferences are not available to sandboxed apps. |
| Hardened Runtime: enabled | Required for notarization; no exceptions are requested. |

Because the app is not sandboxed and holds Accessibility permission, it can
post keystrokes to any app. The code is limited to the single configured
Desktop shortcut and only runs on a click; the permission is the reason to
install only builds you trust (build from source, or use a notarized release).

## Subprocess use

SpaceStation runs three fixed Apple system utilities with no user-controlled input:

1. `/usr/bin/tccutil reset Accessibility <this app's bundle id>` — run by the "Reset & Try Again"
   button (or once after a signature change) to clear only SpaceStation's own stale Accessibility entry.
2. `/System/Library/PrivateFrameworks/SystemAdministration.framework/Resources/activateSettings -u`
   — run when WindowServer's live SymbolicHotKey table has drifted from `com.apple.symbolichotkeys`
   (e.g. after sleep/wake or display changes) to reload macOS's own shortcuts without restarting the Dock.
3. `/usr/bin/killall Dock` — run when the user clicks "Restart Dock" in Settings → General, or when
   the opt-in "Restart the Dock automatically if macOS ignores a shortcut" setting is enabled and
   macOS ignores a Space shortcut.

## Private APIs

The three CGS functions above are undocumented and may change in a macOS update.
That affects functionality (the app falls back to showing a single "Desktop 1"
placeholder, or skips live hotkey drift detection), not security. They are not
available to App Store apps, so the app cannot be distributed through the Mac App Store.

## Data

- Stored: your Space names and the Launch at Login state (held by the system,
  not by the app). Names are plain text and are not encrypted.
- Not collected: usage, analytics, crash reports, window or app contents.
- Logging uses `os.log`. Space names are not written to the log.

## Supply chain

No third-party dependencies; only Apple system frameworks (SwiftUI, AppKit,
ApplicationServices, ServiceManagement). Releases should be signed with a
Developer ID certificate and notarized. Do not follow advice to strip the
quarantine attribute (`xattr -cr`) from downloads of unknown origin.

## Verifying these claims

```bash
grep -rnE "URLSession|Network|socket" SpaceStation/Sources/          # only UpdateChecker.swift
grep -rn "api.github.com" SpaceStation/Sources/                       # the one endpoint it contacts
grep -rnE "FileManager|NSOpenPanel|NSSavePanel" SpaceStation/Sources/ # none
grep -rnE "Process\(|NSTask|/bin/" SpaceStation/Sources/              # tccutil, activateSettings, killall Dock only
grep -rnE "dlopen|performSelector|NSAppleScript" SpaceStation/Sources/ # none
```
