<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="logo.png">
    <img height="210" alt="SpaceHound logo" src="logo-light.png">
  </picture>
</p>

<h1 align="center">SpaceHound</h1>

<p align="center">Fast workspace navigation for macOS.</p>


SpaceHound lives in your menu bar and makes moving between macOS Spaces (desktops)
and displays instant. Jump straight to a numbered Space, step left or right, move
focus between windows, or trigger Mission Control — all from the keyboard, without
waiting on the built-in animations. The menu bar always shows which Space you're on.

## Install

1. Download the DMG from the [**latest release**](https://github.com/jjkr/spacehound/releases/latest).
2. Open the DMG and drag **SpaceHound** to your Applications folder.
3. Launch SpaceHound. It appears in the menu bar — there is no Dock icon or main
   window.

Every version, including beta pre-releases, is on the
[GitHub Releases page](https://github.com/jjkr/spacehound/releases).

**Requirements:** macOS 14 (Sonoma) or newer.

### Grant Accessibility access

SpaceHound needs macOS **Accessibility** access to switch Spaces and manage
windows. On first launch it will ask, and offer to open **System Settings ›
Privacy & Security › Accessibility** for you — turn on the toggle next to
SpaceHound.

You don't need to relaunch: SpaceHound starts working automatically the moment
access is granted. If you skip the prompt, the menu bar shows a ⚠️ badge and a
**Grant Accessibility Access…** item you can use later.

## Features

- **Instant Space switching** — jump to any of your first 10 Spaces by number, or
  step left/right, with a keystroke.
- **Display switching** — move to a specific display or step between displays.
- **Window focus** — cycle focus to the next or previous window. While Mission
  Control or App Exposé is showing, the same keys move the hover highlight
  between window thumbnails instead, and opening either with a SpaceHound
  hotkey highlights the focused window right away.
- **System shortcuts** — toggle Mission Control and App Exposé.
- **Menu bar indicator** — always shows the number of the Space you're currently
  on.
- **Scroll to switch** — scroll over the menu bar icon to move between Spaces.
- **Fully customizable hotkeys** — rebind or disable any shortcut in Settings.
- **Wrap-around navigation** — optionally loop from the last Space back to the
  first (and the same for displays).
- **Keyboard Navigation** — Vim-style keys in every app: scroll with `j`/`k`,
  and press `o` to click links, buttons, menus, and menu bar items by typing
  their labels. See [Keyboard Navigation](#keyboard-navigation).

## The menu bar

The menu bar shows the current Space number (for example, **3**). If SpaceHound
can't run, it shows a ⚠️ badge instead and the menu explains why. Click it for the
menu:

- **Grant Accessibility Access…** — shown only when access hasn't been granted yet.
- **Keyboard Navigation** — checked while it's on. Choosing it turns Keyboard
  Navigation on or off in your settings.
- **Insert mode in *app*: press ⌥] to leave** — shown while an app is in
  Keyboard Navigation's insert mode (`i`). A small dot in the lower right of
  the Space number shows it too.
- **Settings…** (⌘,) — open the Settings window.
- **Check for Updates…** — check the signed SpaceHound update feed immediately.
- **Quit SpaceHound** (⌘Q).

## Automatic updates

SpaceHound checks its signed update feed once per day. When a new version is
available, Sparkle shows the release notes and lets you install it. Automatic
installation is opt-in; you can enable it from Sparkle's update prompt.

Every update is Developer ID signed, notarized by Apple, and independently
signed with SpaceHound's Sparkle Ed25519 key. If the feed, archive, or signature
cannot be verified, the installed app is left unchanged.

## Crash reporting

Crash reporting is opt-in. On first launch SpaceHound asks whether it may send
crash reports to Sentry, and the choice can be changed at any time with
**Send crash reports** in Settings. Nothing is sent until you opt in.

When enabled, reports contain the crash signal or exception, native stack
trace, SpaceHound version/build, and basic macOS/device diagnostics. SpaceHound
does not send its settings file, user identity, screenshots, logs, analytics,
performance traces, or network activity to Sentry.

## Keyboard shortcuts

Every shortcut below is a default and can be changed or turned off in Settings.
The default modifier is **⌥ Option** (with **⌃ Control** added for display
actions).

### Workspace (Spaces)

| Action | Default shortcut |
| --- | --- |
| Switch Space Left | ⌥A |
| Switch Space Right | ⌥D |
| Switch to Space 1–9 | ⌥1 … ⌥9 |
| Switch to Space 10 | ⌥0 |

### Display

| Action | Default shortcut |
| --- | --- |
| Switch Display Left | ⌥⌃A |
| Switch Display Right | ⌥⌃D |
| Switch to Display 1–9 | ⌥⌃1 … ⌥⌃9 |
| Switch to Display 10 | ⌥⌃0 |

### Window focus

| Action | Default shortcut |
| --- | --- |
| Focus Next Window | ⌥Tab |
| Focus Previous Window | ⌥⇧Tab |

With Mission Control or App Exposé open, these step the highlight through the
visible thumbnails in reading order (left to right, top to bottom). When
SpaceHound opened the overlay (toggle shortcut or fast swipe), the focused
window is highlighted as soon as it appears and the keys step on from there
(swiping it open highlights nothing, since the mouse is in play then);
otherwise the first press lands on the focused window, or steps away from the
thumbnail under the cursor. Dismissing the overlay through SpaceHound brings
the highlighted window to the front. The display shortcuts move the highlight
to the frontmost thumbnail on the target display (in App Exposé, skipping
displays the app has no windows on), and inside Mission Control
the Space shortcuts highlight the frontmost window of the Space they switch
to (in App Exposé, left/right switch apps as they do natively).

### System

| Action | Default shortcut |
| --- | --- |
| Toggle Mission Control | ⌥W |
| Toggle App Exposé | ⌥S |

### Keyboard Navigation

These work in every app, including terminals and while you type, and only
while [Keyboard Navigation](#keyboard-navigation) is on.

| Action | Default shortcut |
| --- | --- |
| Show Link Hints | ⌥O |
| Show Link Hints (New Tab) | ⌥⇧O |
| Scroll Down (Any App) | ⌥J (hold to keep scrolling) |
| Scroll Up (Any App) | ⌥K |
| Leave Insert Mode or Text Field | ⌥] |

**Leave Insert Mode or Text Field** ends insert mode, and moves focus out of a
text field (such as a search box on a web page) to the page or list around
it, so the keys below work again. It does whichever applies, or both.

If you turn on Option as Meta in a terminal, SpaceHound's ⌥ hotkeys still win
over the shell's own ⌥ bindings there; change them under Settings › Hotkeys
if one gets in your way.

## Keyboard Navigation

Keyboard Navigation brings Vimium-style keys to every app. It's on for new
installs; if you're updating, turn it on from the menu bar or in Settings.

| Keys | Action |
| --- | --- |
| `j` / `k` | Scroll down / up. Hold to keep scrolling |
| `h` / `l` | Scroll left / right |
| `d` / `u` | Scroll down / up half a page |
| `gg` / `G` | Scroll to the top / bottom |
| `o` | Show link hints, then type a label to click it |
| `O` | Show link hints; the link opens in a new tab |
| `i` | Insert mode: send every key to the app, `Esc` included, until ⌥]. A dot shows in the lower right of the menu bar's Space number meanwhile |

The keys are the characters your keyboard layout types, so they follow
Dvorak, Colemak, and other layouts. You can change them in Settings.

**Link hints** label the links, buttons, text fields, and other controls in
the front window, plus the menu bar, open menus, and menu bar extras. Type a
label to click it (or focus a text field). `Esc`, a click, or switching apps
cancels. On an open menu, `h`/`j`/`k`/`l` move through the menu while the
labels stay up, and `Return` chooses the highlighted item.

**When keys go to the app instead:**

- While you type in a text field, search field, or editor, keys go to the app
  as usual. Leave the field with ⌥], or click elsewhere.
- Keys with ⌘, ⌃, or ⌥ are never used, so app shortcuts keep working.
- In insert mode (`i`), until you press ⌥] or switch apps.
- When an app doesn't say what has focus, keys go to it in case you're typing.
- In apps that have their own keys: terminals, code editors such as VS Code
  and JetBrains IDEs, Vim and Emacs, remote desktops and virtual machines, and
  Google Docs and Figma in web browsers. These are built-in **app rules**.

**App rules** (in Settings) turn Keyboard Navigation off in an app or on a
website, or let chosen keys through to an app while the rest still work; for
example, let `j` and `k` through to Mail. Your rules come before the built-in
ones, so you can override a built-in rule too.

**Known limitations:**

- Elements that a web page makes clickable only with JavaScript, with no link
  or button role, don't get hints.
- In Firefox, `tabindex` elements and editable regions don't get hints.
- Keyboard Navigation doesn't see keys while a password field has Secure
  Input on; the menu bar shows a warning then.
- It's inactive while Mission Control or App Exposé is showing.
- In Chrome and Electron apps (Slack, Obsidian, Discord, …), SpaceHound turns
  on the app's accessibility support so it can find links and text fields.
  That uses a little more memory in those apps; you can turn it off under
  **Advanced**.

## Settings

Open **Settings…** from the menu bar (or press ⌘, while SpaceHound is active).

### Hotkeys

Each action has its own row. Click the shortcut field to record a new key
combination — press the keys you want, or press **Escape** to cancel. Use the ✕
button to clear a shortcut, or the toggle on the left to turn an action off
without losing its binding.

### General

| Setting | What it does | Default |
| --- | --- | --- |
| **Launch at login** | Automatically open SpaceHound when you sign in. | Off |
| **Wrap workspace navigation** | Loop back to the first Space after the last (and vice-versa). | Off |
| **Wrap display navigation** | Loop across the left and right display edges. | Off |
| **Enable tray scroll switching** | Scroll over the menu bar icon to change Spaces. | On |
| **Invert tray scroll direction** | Reverse the scroll direction for switching. | Off |
| **Enable fast swipe** | Trigger swipe actions with a lighter, quicker gesture. | On |

### Keyboard Navigation

| Setting | What it does | Default |
| --- | --- | --- |
| **Enable Keyboard Navigation** | Turn the Vim-style keys on. | On for new installs, off after an update |
| **Hint characters** | The keys link hint labels are made from, easiest to reach first. At least two different keys, no capital letters or spaces. | `sadfjklewcmpgh` |
| **Scroll distance** | How far `j` and `k` move, in points (10–400). | 60 |
| **Smooth scrolling** | Animate each step instead of jumping. | On |
| **Open new tabs in the background** | With `O`, stay on the current page while the link opens in a new tab. | On |
| **Put the pointer back after a click** | Return the pointer to where it was after a hint clicks something. | On |

**Keyboard Navigation Keys** lists every action with its keys. A key can be one
or two characters (such as `gg`); separate alternatives with spaces, and leave
a field empty to turn that action off. Settings marks keys in red when they
can't be used, such as a key used twice, or `g` alongside `gg`, and won't save
until they're fixed.

**Keyboard Navigation App Rules** lists your rules, then the built-in ones.
Use **+** to add a rule for a running app, any app you choose, or a bundle ID
(end it with `*` to match a family of apps, such as `com.jetbrains.*`). Each
rule sets:

- **Website**: a URL pattern such as `https://mail.google.com/*`, for web
  browsers. Empty means every page.
- **Navigation**: **Off** turns Keyboard Navigation off; **On** keeps it on.
- **Keys Let Through**: with Navigation on, keys that still go to the app,
  such as `jk`.

Built-in rules can't be removed. To change one, select it and choose
**Override** from the **+** menu; this copies it into your rules, which come
first.

### Advanced

| Setting | What it does | Default |
| --- | --- | --- |
| **Receive beta updates** | Opt into beta releases, which ship before production releases and are signed and notarized the same way. | Off |
| **Send crash reports** | Send a report to Sentry when SpaceHound crashes. See [Crash reporting](#crash-reporting). | Off |
| **Switch workspaces on the focused display** | Change the Space on the display with the focused window (the cursor is not moved). When off, the Space changes on the display under the cursor. | On |
| **Move cursor to the target display** | Jump the cursor to the destination display when switching displays. When off, the cursor stays where it is. | On |
| **Use navigation keys when focus is unknown** | When an app doesn't report what has focus, use `j`, `k`, and `o` there anyway instead of letting keys through. | Off |
| **Turn on accessibility in Chrome and Electron apps** | Let Keyboard Navigation find links and text fields in those apps, at the cost of a little memory in them. In Chrome it uses the setting screen readers use, which can make window managers such as Rectangle move Chrome's windows more slowly; SpaceHound turns it off again when it quits or you turn this off. | On |

Changes take effect when you press **OK** (which also closes the window) or
**Apply** (which keeps it open). While there are edits you haven't saved, the
window shows **Unsaved changes** in its lower-left corner and asks whether to
save them before it closes, reloads, or the app quits. **Reload** discards
unsaved edits and re-reads the file from disk, and **Reveal in Finder** opens
the settings file's location.

The **Launch at login** setting is managed by macOS and does not live in
`settings.json`. If macOS requires approval, SpaceHound offers to open **System
Settings › General › Login Items**. **Receive beta updates** is likewise stored
outside `settings.json`, in the app's preferences.

## Where settings are stored

Your configuration lives in a plain JSON file:

```
~/Library/Application Support/SpaceHound/settings.json
```

SpaceHound creates it on first launch. You can edit it by hand if you prefer —
use **Reveal in Finder** in Settings to find it.

## Uninstall

1. Quit SpaceHound from the menu bar.
2. Move **SpaceHound** from Applications to the Trash.
3. Optionally remove your settings:
   `~/Library/Application Support/SpaceHound/`.
4. Remove SpaceHound from **System Settings › Privacy & Security ›
   Accessibility** if you like.

## Development

Building from source and architecture notes are documented in
[DEVELOPMENT.md](DEVELOPMENT.md). Maintainers should use
[RELEASING.md](RELEASING.md) when publishing a release.

## License

SpaceHound is licensed under the [Apache License, Version 2.0](LICENSE). See
[NOTICE](NOTICE) and [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for
attribution. "SpaceHound" and the SpaceHound logo are trademarks of Joe Kramer;
[TRADEMARKS.md](TRADEMARKS.md) explains what that means for forks and
redistribution.
