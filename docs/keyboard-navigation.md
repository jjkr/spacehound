# Keyboard Navigation: Spec, Design, and Implementation Plan

Status: Draft · December 2026

SpaceHound today moves you between Spaces, displays, and windows. Keyboard
Navigation extends that to *inside* the app you are using: Vimium-style keys
that scroll the focused area and click, focus, or open any visible control,
and that work in every macOS app, not just a browser.

---

## 1. Goals and non-goals

### Goals

1. **Scrolling** with `j`/`k` (and `h`/`l`, `d`/`u`, `gg`/`G`) in whatever
   scrollable area the frontmost app is showing.
2. **Link hints**: press `o`, a short label appears on every actionable
   element in the focused window, the app's menu bar, open menus, and menu bar
   extras. Type a label to activate that element: links open, text fields take
   focus, buttons press, menus open. `O` opens a link in a new tab.
3. **Stay out of the way while typing.** When focus is in a text input, keys
   pass straight through (automatic insert mode). Where typing can't be detected
   reliably (terminals, code editors, VMs), bare keys are never intercepted by
   default.
4. **Work system-wide**: native AppKit/SwiftUI apps, Safari/WebKit,
   Chromium-based browsers, Firefox, Electron apps, menus, and status items.
5. **Configurable**: global on/off, per-app rules, key bindings, hint
   characters, and scroll behavior. All of it lives in `settings.json` and the
   Settings window.

### Non-goals (for this feature)

- Vim-style text editing or a caret/visual mode inside text fields. This could
  be a future phase.
- Replacing an app's own vim mode (VS Code Vim, Xcode vim mode, IdeaVim).
- Page-level operations that need a browser extension's DOM access, such as
  hints on elements that exist only as JS click handlers with no accessibility
  role. These are best effort (see §6.4).
- Intel or pre-Sonoma support beyond what SpaceHound already supports.

### Decisions already made

| Question | Decision |
| --- | --- |
| Activation model | **Always on, with exclusions**, like Vimium: bound bare keys work whenever focus is not a text input. A global hotkey toggles the feature off and on. |
| Terminals and editors | **Passthrough plus modifier hotkeys.** A built-in list of terminals and IDEs never has its bare keys intercepted. `⌥O` (hints) and `⌥J`/`⌥K` (scroll) still work there. |
| Browsers | **SpaceHound handles browsers too**, through the accessibility tree. It is a replacement for the Vimium extension, not a companion to it. |
| Hint scope | Focused window **+** the app's menu bar and any open menus **+** menu bar extras (status items). Other apps' windows and the Dock are out of scope for v1. |

---

## 2. User-facing spec

### 2.1 Modes

At any moment, Keyboard Navigation is in exactly one *effective mode* for the
key being processed:

| Mode | When | What bare keys do |
| --- | --- | --- |
| **Off** | Feature disabled in Settings or from the menu bar | Nothing; everything passes through |
| **Passthrough** | Focused app matches a passthrough app rule (terminals, IDEs, VMs, games, …) | Pass through. Modifier hotkeys (`⌥O`, `⌥J`, …) still work |
| **Normal** | Focus is not a text input | Bound keys are handled and swallowed. **Unbound keys pass through** |
| **Insert (auto)** | Focus is a text input (field, text view, combo box, search field, web input, `contenteditable`) | Pass through |
| **Insert (explicit)** | User pressed `i` in Normal mode | Pass through, `Esc` included, until the `keynav_leave_insert` hotkey (⌥]) or until the user switches apps |
| **Menu** | A menu is open (menu bar menu, context menu, popup button menu, status item menu) | `j`/`k` → ↓/↑, `h`/`l` → ←/→, `o` → hints on menu items. Everything else, including `Esc` and `Return`, passes through |
| **Hint** | After `o`/`O`/`⌥O` until a hint is chosen or cancelled | **All** keys are captured (see §2.3) |
| **Pending** | After a prefix key such as `g` | Waits for the next key to complete `gg`. Any other key cancels and is itself processed normally |

Rules that apply in every mode:

- Keys with ⌘, ⌃, or ⌥ held are never treated as vim bindings, so ⌘C, ⌃A,
  and similar shortcuts always reach the app. (Shift is allowed: `O`, `G`.)
- SpaceHound's existing modifier hotkeys (Space and display switching,
  Mission Control, …) are checked **first**, exactly as today, in every mode.
- When SpaceHound cannot tell what has focus (AX error, timeout, an app with
  no accessibility tree), the key **passes through**. Eating a character the
  user meant to type is worse than a scroll that didn't happen. This can be
  changed in settings (`uncertainFocus`).
- Secure Event Input (password fields) withholds all keys from SpaceHound.
  Navigation is unavailable while it is on, and the existing menu bar warning
  already explains this.
- When Mission Control or App Exposé is showing, Keyboard Navigation is
  inactive. The existing overlay hotkeys own the keyboard there.

### 2.2 Default key bindings (Normal mode)

Bindings are matched against the **character** the key produces in the current
keyboard layout, not a physical key position, so Dvorak and Colemak users get
`j` where their `j` is.

| Keys       | Action                                                                             | Phase |
| ---------- | ---------------------------------------------------------------------------------- | ----- |
| `j` / `k`  | Scroll down / up by one step (default 60 pt). Holding the key scrolls continuously | 2     |
| `h` / `l`  | Scroll left / right by one step                                                    | 2     |
| `d` / `u`  | Scroll down / up by half the visible height                                        | 2     |
| `gg` / `G` | Scroll to top / bottom                                                             | 2     |
| `o`        | Link hints: activate (click / focus / open)                                        | 3     |
| `O`        | Link hints: open link in new tab (see §2.4)                                        | 3     |
| `i`        | Enter explicit insert mode for the current app                                     | 1     |
| `?`        | Show a help overlay listing the active bindings                                    | 6     |

Candidates for later phases (§8, Phase 6): `gi` (focus first text input),
`yf` (copy a link's URL), `H`/`L` (back/forward → ⌘[ / ⌘]), `J`/`K` or
`gT`/`gt` (previous/next tab), `/` (find → ⌘F), counts such as `5j`.

### 2.3 Hint mode behavior

1. `o` (or `⌥O` from anywhere) collects targets and shows a yellow label at the
   top-left corner of each one. Labels use the hint characters (default
   `sadfjklewcmpgh`, Vimium's home-row set). They are prefix-free and
   near-equal in length, assigned in reading order (top-to-bottom,
   left-to-right).
2. Typing narrows the visible labels. Already-typed characters are dimmed and
   labels that no longer match disappear. `Backspace` removes the last
   character. When exactly one label matches, it is activated immediately.
3. `Esc`, a mouse click anywhere, or switching apps or Spaces cancels hint
   mode. So does any chord with ⌘ or ⌃, which then passes through (⌘Tab
   still switches apps). A SpaceHound modifier hotkey cancels hint mode and
   then runs. Other keys that start no label are swallowed and ignored.
4. Keys typed **while targets are still being collected** are buffered and
   applied once the labels appear. Typing `o` `s` `a` quickly works even on a
   slow page.
5. Hints are case-insensitive. After `O`, the same labels are used.
6. If no targets are found, a brief "No hints" indicator shows and the mode
   exits.
7. **On a menu**, labels and menu navigation work together. Menu labels never
   use the keys bound to the four scroll directions (`h`/`j`/`k`/`l` by
   default). Those keys move through the menu while the labels stay up. If
   moving opens or closes a submenu, the open menus are hinted anew. Any other
   key that is not part of a label ends hint mode and reaches the menu, so
   `Return` chooses the highlighted item and `Esc` closes the menu.

### 2.4 What activating a hint does

| Element | `o` | `O` |
| --- | --- | --- |
| Link (`AXLink`) | Press it, which opens in place. In web content only when the link advertises `AXPress` (Safari, Firefox); otherwise click it (Chrome, whose `AXPress` reports success and does nothing) | **⌘-click**, which opens in a new background tab in every major browser. `newTabInBackground: false` uses ⌘⇧-click (foreground tab) |
| Text field / text area / search field / combo box / web input / contenteditable | **Focus it**, which puts the app in auto-insert mode so you can start typing | Same as `o` |
| Button, checkbox, radio button, tab, disclosure triangle | Press | Same as `o` |
| Pop-up button, menu button | Press, which opens its menu, then **automatically re-enters hint mode on that menu** | Same as `o` |
| Menu bar item | Open its menu, then re-enter hint mode on that menu | Same as `o` |
| Menu item | Choose it. If it has a submenu, open the submenu and re-enter hint mode | Same as `o` |
| Menu bar extra (status item) | Open it, then re-enter hint mode if it shows a menu | Same as `o` |
| Table/outline row, list item, collection cell | Select it (`AXSelected`), falling back to a click | Same as `o` |
| Anything else actionable | `AXPress`, falling back to a synthetic click | Same as `o` |

Because ⌘-click on a link means "new tab" everywhere it matters, `O` does not
need a browser list: in non-browser apps, links usually open in the default
browser either way.

Synthetic clicks warp the cursor to the element's center and, when
`restoreCursorAfterClick` is on (default), warp it back within a few
milliseconds. This is the same technique the display-switch code already uses
for menu bar clicks.

### 2.5 Scrolling behavior

- **Which area scrolls**: the scroll area containing the focused element. If
  there isn't one, the **largest visible scroll area** in the focused window
  (Vimium's rule). The chosen area is remembered while focus stays on the same
  element. This means `j` in Mail scrolls the message list if the list has
  focus, and the message body after you click into it. `d`/`u` move half the
  area's visible height.
- **⌥J/⌥K** scroll in every mode, so they work in terminals and other
  Passthrough apps, and while typing. Holding one scrolls continuously.
- **Smooth scrolling** (default on): each step is animated over ~100 ms, and a
  held key scrolls continuously at a constant speed until key-up, then eases
  out. With smooth scrolling off, each key repeat jumps one step.
- `gg`/`G` jump to the ends. When the area's scroll bar is settable through
  accessibility, they set it directly. Otherwise they post a large scroll.
- With nothing scrollable, the key is swallowed and nothing happens. This is
  Vimium's behavior and is less surprising than leaking a stray `j`.

### 2.6 App rules

An app rule matches the focused app by bundle identifier (exact, or a prefix
ending in `*`, such as `com.jetbrains.*`). In browsers, a rule can also match
the page by URL pattern, read from the web area's `AXURL`. This mirrors
Vimium's exclusion rules: Gmail, Google Docs, Figma, and YouTube all have
their own single-key shortcuts.

| Field | Meaning |
| --- | --- |
| `match` | Bundle id or `prefix*` |
| `urlPattern` | Optional; glob over the page URL in browsers (`https://mail.google.com/*`) |
| `mode` | `enabled` or `passthrough` |
| `passKeys` | Optional string of keys that pass through even in Normal mode (`"jk"` lets the app's own j/k work while `o` still hints) |

**Built-in rules** ship in code, not in the user's file, so new built-ins
reach existing users. A user rule for the same `match`/`urlPattern` overrides
the built-in. Initial built-in passthrough list (verify bundle ids during
Phase 1):

- **Terminals**: Terminal (`com.apple.Terminal`), iTerm2
  (`com.googlecode.iterm2`), Ghostty (`com.mitchellh.ghostty`), WezTerm
  (`com.github.wez.wezterm`), Alacritty (`org.alacritty`), kitty
  (`net.kovidgoyal.kitty`), Warp (`dev.warp.Warp-Stable`)
- **Editors/IDEs**: VS Code (`com.microsoft.VSCode`,
  `com.microsoft.VSCodeInsiders`), Cursor, Zed (`dev.zed.Zed`), JetBrains
  (`com.jetbrains.*`), MacVim (`org.vim.MacVim`), Neovide, Emacs
  (`org.gnu.Emacs`)
- **Remote/VMs**: Screen Sharing, Windows App/Remote Desktop, Parallels,
  VMware Fusion, UTM

Xcode is deliberately **not** on the list: its source editor is a real
`AXTextArea`, so auto-insert detects it correctly.

### 2.7 Scenario walkthrough

| Scenario | Expected behavior |
| --- | --- |
| Finder file list focused | Normal: `j`/`k` scroll the list. Unbound letters still reach Finder's type-to-select. Users who rely on type-select for bound letters can add `passKeys` or press `i` |
| Finder search field focused | Auto-insert: typing searches |
| Safari/Chrome page, nothing focused | Normal: identical to Vimium |
| Gmail compose, GitHub comment box, contenteditable | Auto-insert (web inputs and editable regions report an editable role or ancestor) |
| Google Docs/Sheets, Figma (canvas apps) | Risky: the focused element may look non-text. Ship built-in URL rules (`docs.google.com/*` → passthrough), and users add more. Vimium has the same problem |
| Slack/Discord (Electron) | After SpaceHound enables Electron's accessibility tree (§6.5), the composer is detected as editable → auto-insert. The **exit text field** hotkey moves focus out so `j`/`k` can scroll the channel |
| Terminal, iTerm2, Ghostty | Passthrough. `⌥O` hints tabs/toolbar/menus; `⌥J`/`⌥K` scroll the scrollback |
| VS Code with Vim extension | Passthrough. Its own vim mode is untouched |
| Spotlight, Raycast, Alfred | Their panel's search field is focused (detected through the *system-wide* focused element, not just the frontmost app) → auto-insert |
| Save/Open panel (out-of-process) | Same as above: system-wide focus finds the file name field |
| A menu is open | Menu mode: `j`/`k` move the highlight, `o` hints the items, `Esc` closes natively |
| Clicked into a field and typed immediately | The focus notification may lag the first key by a few ms. The tap does a bounded synchronous check (§6.2), and if that fails the key passes through, so typing is never eaten |
| Games, full-screen video players | Usually no AX focus → uncertain → pass through. Users can add passthrough rules |
| Non-Latin input source (Japanese, Russian) | Bindings match on the character produced, so with a non-Latin layout bare letters won't match and keys pass. A setting maps bindings through the last ASCII-capable layout instead (Phase 6) |
| Password field | Secure Event Input: SpaceHound sees no keys |

### 2.8 Global hotkeys (added to the existing Hotkeys list)

New section **Keyboard Navigation** in the Hotkeys list. These use the
existing modifier-hotkey machinery, so they work in every mode, including
Passthrough and Insert.

| Action id | Name | Default |
| --- | --- | --- |
| `keynav_hints` | Show Link Hints | ⌥O |
| `keynav_hints_new_tab` | Show Link Hints (New Tab) | ⌥⇧O |
| `keynav_scroll_down` | Scroll Down | ⌥J |
| `keynav_scroll_up` | Scroll Up | ⌥K |
| `keynav_leave_insert` | Leave Insert Mode or Text Field | ⌥] |

`keynav_leave_insert` does either or both: it ends explicit insert mode, and
if a text input has focus it moves focus to the window's primary scroll area
or web area, so Normal-mode keys work again. It is the OS-wide stand-in for
Vimium's "Esc blurs the input". A plain `Esc` cannot do this job because it
already means *cancel* in most text fields, so `Esc` always reaches the app,
in insert mode too.

*Changed after Phase 5:* this was `keynav_exit_text_field` (Leave Text Field,
unbound by default, suggested ⌥⎋), and `Esc` ended insert mode. Both are
replaced by `keynav_leave_insert` on ⌥], on by default. The old id was never
released: the parser drops it and the app removes it on save, so a file that
saved it gets the new default.

Caveat: with "Use Option as Meta" enabled in a terminal, the ⌥ hotkeys take
the key before the shell sees it. Terminal.app, iTerm2, and Ghostty all ship
with that option off.

*Changed after Phase 5:* the hint key is `o` (and `O`, ⌥O, ⌥⇧O) rather than
Vimium's `f`. Later sections keep `f` where they record what was built at the
time. Saved settings keep whatever keys they hold; only new files get `o`.

### 2.9 Mode indicator

There is no mode HUD (decided after Phase 4).

- **Hint mode**: the labels themselves. The typed prefix is dimmed on them,
  and a brief "No hints" message shows when nothing was found.
- **Explicit insert** (`i`): a 4 pt dot in the lower right of the menu bar
  item, in the menu bar's text colour. It is a subview of the status button,
  so it never moves the Space number or changes the item's width. The menu
  gains a line "Insert mode in *app*: press ⌥] to leave" (the configured
  `keynav_leave_insert` shortcut, or no hint when it's off), and the tooltip
  says the same. The runtime reports the app through
  `daemon::observer::keyboard_navigation_insert_changed` (0 when it ends).
  Insert mode ends on ⌥], on another app coming forward (at once, not on
  the next key, so the dot never outlives it), and on a settings change.
- **Automatic insert** (a text field has focus) and **passthrough apps** show
  nothing: the first changes with every click, and the second would always be
  on in a terminal.
- **Turned off** (in Settings or with the menu bar's **Keyboard Navigation**
  item, which writes `enabled`): the menu item is unchecked; no glyph.
- There is no pause: an earlier ⌥V hotkey (`keynav_toggle`) paused without
  saving, which overlapped with turning the feature off. It was removed before
  release; the parser drops the id and the app removes it from the file on
  save.

### 2.10 Settings

New top-level object in `settings.json`. All fields are optional: readers
default when absent, and older builds ignore unknown top-level fields, so
**no schema version bump** is needed.

```json
"keyboardNavigation": {
  "enabled": false,
  "hintCharacters": "sadfjklewcmpgh",
  "scrollStep": 60,
  "smoothScroll": true,
  "newTabInBackground": true,
  "restoreCursorAfterClick": true,
  "uncertainFocus": "passthrough",
  "enableChromiumAccessibility": true,
  "bindings": {
    "scroll_down": ["j"],
    "scroll_up": ["k"],
    "scroll_left": ["h"],
    "scroll_right": ["l"],
    "scroll_half_page_down": ["d"],
    "scroll_half_page_up": ["u"],
    "scroll_to_top": ["gg"],
    "scroll_to_bottom": ["G"],
    "link_hints": ["f"],
    "link_hints_new_tab": ["F"],
    "enter_insert_mode": ["i"]
  },
  "appRules": [
    { "match": "com.apple.mail", "mode": "enabled", "passKeys": "jk" },
    { "match": "com.google.Chrome", "urlPattern": "https://mail.google.com/*", "mode": "passthrough" }
  ]
}
```

| Field                         | Default                                             | Notes                                                                                                                     |
| ----------------------------- | --------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------- |
| `enabled`                     | `false` when absent; new installs write `true`      | Master switch. The menu bar's **Keyboard Navigation** item writes it. See below                                          |
| `hintCharacters`              | `sadfjklewcmpgh`                                    | ≥2 unique lowercase characters. Validated                                                                                 |
| `scrollStep`                  | `60`                                                | Points per `j`/`k` step. 10–400                                                                                           |
| `smoothScroll`                | `true`                                              |                                                                                                                           |
| `newTabInBackground`          | `true`                                              | `O` uses ⌘-click (`true`) or ⌘⇧-click (`false`)                                                                           |
| `restoreCursorAfterClick`     | `true`                                              |                                                                                                                           |
| `uncertainFocus`              | `"passthrough"`                                     | or `"normal"`                                                                                                             |
| `enableChromiumAccessibility` | `true`                                              | Sets `AXManualAccessibility` on Chromium/Electron apps, or `AXEnhancedUserInterface` on Chrome (§6.5)                     |
| `bindings`                    | as above                                            | Action id → list of key sequences. Sequences are 1–2 printable characters. An empty list unbinds. Unknown ids are ignored |
| `appRules`                    | `[]`                                                | User rules. Built-ins are in code (§2.6)                                                                                  |

The new modifier hotkeys go in the existing `hotkeys` map under the action ids
from §2.8, with the same backfill semantics as today.

**Default state** (decided after Phase 4):

- New installs start with the feature **on**: the settings file the app
  creates includes `"keyboardNavigation": {"enabled": true}`.
- An existing file without the object, or without `enabled`, keeps it
  **off**. The core's default is `false`, so an update never makes bare
  `j`/`k` start scrolling.
- There is no first-run notice.

**Settings window**: a new **Keyboard Navigation** section with:

- enable toggle
- hint characters field
- scroll speed slider
- smooth scrolling, new-tab-in-background, and restore-cursor toggles
- a **Key Bindings** table (action, key sequence text field, validation for
  duplicates and prefix collisions such as binding both `g` and `gg`)
- an **App Rules** table: app icon and name, mode popup, pass keys, and URL
  pattern. Built-in rules are shown with a "Built-in" tag and can be
  overridden but not deleted. **+** offers running apps or an
  Applications-folder picker

*Decided in Phase 5:* the window stays one scrolling page (open question 5).
Keyboard Navigation adds three headed cards after General (settings, keys,
app rules), and two rows to Advanced (`uncertainFocus`,
`enableChromiumAccessibility`). It lives in `SHKeyNavSettingsSection.mm`.

---

## 3. Architecture overview

```
                 ┌──────────────────────────── spacehound-core (C++) ───────────────────────────┐
 HID events ──►  │  Input thread (new)                AX thread (new)              Main thread   │
                 │  ┌─────────────────────┐  snapshot ┌─────────────────────┐                   │
                 │  │ CGEventTap          │◄──atomic──│ focus_tracker       │                   │
                 │  │  • modifier hotkeys │           │  • AXObservers      │                   │
                 │  │  • keynav::engine   │──cmds────►│  • classifier       │                   │
                 │  │    (state machine)  │           │ hint_collector      │──hints──►presenter│
                 │  └─────────────────────┘           │ actions / scroller  │                   │
                 │  listen-only mouse tap             └─────────────────────┘                   │
                 └───────────────────────────────────────────────────────────────────────────────┘
                                                                     presenter interface │
                 ┌──────────────────────────── SpaceHoundApp (Obj-C) ───────────────────▼──────┐
                 │ SHHintOverlayController (NSPanel per screen, CALayers) · SHModeIndicator    │
                 │ SHSettingsStore (+ keyboardNavigation) · Settings UI · menu bar toggle       │
                 └──────────────────────────────────────────────────────────────────────────────┘
```

Three principles drive the design:

1. **The tap callback never blocks on another process.** Today the tap runs on
   the main run loop and only matches hotkeys, which is cheap. Keyboard
   Navigation must decide synchronously whether to swallow a key, and that
   decision depends on accessibility state from *other* processes. A hung
   app's AX call can block for seconds, the system disables a tap that stalls,
   and while it stalls every keystroke on the Mac is delayed. So the decision
   reads a **cached focus snapshot**. AX IPC happens elsewhere, or in a
   strictly time-bounded fallback.
2. **The state machine is pure.** Mode transitions, key sequence matching, and
   hint filtering take plain values in and return plain values out, so they
   can be unit-tested exhaustively without a Mac UI.
3. **Rendering stays in AppKit.** Core decides *what* to show. The app
   draws it through a C-style presenter callback struct, mirroring the
   existing `daemon::observer` pattern.

---

## 4. Event pipeline

### 4.1 Threads

| Thread | Owns | Notes |
| --- | --- | --- |
| **Input thread** (new, `QOS_CLASS_USER_INTERACTIVE`, own `CFRunLoop`) | The active event tap (`keyDown`, `keyUp`, gesture, and since Phase 3 `leftMouseDown`/`rightMouseDown`/`otherMouseDown`, which always pass and only end hint mode) | Moving the tap off main also protects existing hotkeys from main-thread hiccups (Settings window, AppKit layout) |
| **AX thread** (new, own `CFRunLoop`) | `AXObserver` run loop sources, focus classification, hint collection, AX actions | All AX IPC happens here, with per-app messaging timeouts. *Built so far as a serial dispatch queue (`com.jjkr.spacehound.keyboard-navigation`): focus reads, leaving text fields, and scroll target resolution* |
| **Scroll queue** (serial dispatch queue, user-interactive) | The scroll animator and its 120 Hz timer; posts the scroll events | Separate from AX work, so a slow app never stutters an animation *(Phase 2)* |
| **Status items queue** (serial dispatch queue, utility) | The menu bar extras cache: scans running apps on a 10 s timer | Separate from the AX queue, because a full scan can take a second and focus reads must never wait on it *(Phase 4)* |
| **Main thread** | Overlay windows, settings, existing `control::` actions | Unchanged for existing hotkeys: they still `dispatch::to_main` |

Moving the tap means `runtime_context::config` is read on the input thread and
written by `reload_settings` on main. It is a `shared_ptr<const runtime_config>`
swapped whole on reload (behind a small mutex: libc++ has no
`atomic<shared_ptr>`). The tap loads it once per event. *(Done in Phase 1.)*

### 4.2 Per-key decision (input thread)

```
on keyDown(ev):
  if synthetic(ev)            → pass            // our own posted events
  if input_suspended          → pass            // shortcut recorder (existing)
  if matches modifier hotkey  → cancel hint mode; run hotkey; swallow   // existing behaviour
  if !keynav.active           → pass
  decision = keynav::engine.on_key(key_input{char, keycode, flags, autorepeat}, snapshot())
  if decision.swallow: remember keycode in swallowed_set
  enqueue decision.commands to AX thread
  return decision.swallow ? nullptr : ev

on keyUp(ev):
  if keycode ∈ swallowed_set → erase; notify engine (ends continuous scroll); swallow
  else pass
```

Swallowing the matching `keyUp` for every swallowed `keyDown` avoids orphan
key-ups reaching apps. Autorepeat key-downs (`kCGKeyboardEventAutorepeat`) of
a held scroll key are swallowed and ignored while the continuous-scroll
animation runs.

`key_input.character` comes from `CGEventKeyboardGetUnicodeString`, which
honors the current layout and Shift. Events with ⌘/⌃/⌥ never match bindings.

### 4.3 Focus reads

**Revised in Phase 1** ([findings](keyboard-navigation-spikes.md#phase-1-follow-ups)).
For every key the engine *might* swallow, the input thread reads the focus
afresh. Those are bound keys with no ⌘/⌃/⌥, a key that continues a pending
sequence, or `Esc` in explicit insert. Other keys never pay for it. Phase 0
showed that focus notifications can lag a keystroke by ~50 ms, so a cached
snapshot alone can't decide.

The read uses the **system-wide** `AXFocusedUIElement`, which follows
Spotlight, Raycast and open/save panels. It can't be bounded where it's made:
with the focused app hung it blocks ~1.5 s, and a timeout on the system-wide
element is the process-wide default for every AX call. So:

- The read runs on a private serial queue (`QOS_CLASS_USER_INTERACTIVE`). The
  tap waits **at most 25 ms** for the answer.
- While an earlier read is still blocked, reads return `busy` at once.
- After a timeout, keys skip the read for 3 s (the circuit breaker).
- An unanswered key follows `uncertainFocus`, which passes it through by
  default. A hung app costs one keystroke at most 25 ms.

One read covers the element's pid, `AXRole`, `AXSubrole`, and
`AXEditableAncestor` (one `AXUIElementCopyMultipleAttributeValues`). It also
covers the app's bundle id (cached per pid) and an open-menu check: a window
at the pop-up menu level that holds an `AXMenu` (Phase 4, §5.2). For an app
that a URL rule could match, it reads the page URL too (§5.3). It takes ~1.4 ms
end to end. The read never touches
SpaceHound's own UI: AX calls on our own elements run AppKit on the calling
thread. While SpaceHound is active, keys pass through.

The snapshot that an AX thread with `AXObserver`s would publish is no longer
needed. Phase 4 found that a single read covers the browser URL (the focused
element is the web area itself) and that menus are best found through the
window list (§5.2).

---

## 5. Focus tracking and classification

### 5.1 Tracking

- `NSWorkspaceDidActivateApplicationNotification` (already wrapped in `ns.mm`)
  → attach an `AXObserver` to the new frontmost pid for
  `kAXFocusedUIElementChangedNotification`,
  `kAXFocusedWindowChangedNotification`, `kAXMenuOpenedNotification`,
  `kAXMenuClosedNotification`, and `kAXUIElementDestroyedNotification`. Detach
  from the previous pid after a short grace period, so menu-closing
  notifications still arrive.
- Out-of-process panels (Spotlight, Raycast, save panels) don't activate their
  owner. Focus is always read from the **system-wide** element
  (`AXUIElementCreateSystemWide` → `AXFocusedUIElement`), which follows them.
  An observer is attached to whatever pid owns that element.
- Each notification triggers re-classification on the AX thread, which
  publishes a new snapshot.
- Menus opened in *other* processes (status items owned by ControlCenter,
  SystemUIServer, or third-party agents) are detected by a cheap
  `CGWindowListCopyWindowInfo` check for an on-screen window at the pop-up
  menu layer, run when the snapshot is reclassified and when `f` is pressed.
  The codebase already uses window-list checks for overlay detection.

### 5.2 Classification (pure function over an attribute snapshot)

Fetch with one `AXUIElementCopyMultipleAttributeValues` call: `AXRole`,
`AXSubrole`, `AXEditableAncestor`, and `AXEnabled`.

`text_input` if any of:

- role ∈ {`AXTextField`, `AXTextArea`, `AXComboBox`, `AXSearchField`} or subrole
  `AXSecureTextField`/`AXSearchField`
- `AXEditableAncestor` is non-null (Chrome and Firefox set it on inputs and
  contenteditable; Safari doesn't, but reports those as `AXTextField` or
  `AXTextArea`)

Phase 0 showed that a settable `AXSelectedTextRange` is a false positive: it is
settable on Chrome's `<select>`. `AXEditable` was never set in any engine.
Neither is used. Contenteditable regions report `AXTextArea` in all three
engines (Firefox adds subrole `AXApplicationGroup`).

`menu_open` if role is `AXMenu`/`AXMenuItem`, or a menu is open. Focus doesn't
move into a menu (it stays on the window's element), so the read checks the
window list instead. Menus of every kind and process are windows at
`kCGPopUpMenuWindowLevel`. A window there counts only when a hit test at a
point inside it, asked of the system-wide element, finds a menu item whose
parent is an `AXMenu` (~1 ms, and only while such a window is on screen). So
any other window at that level can't turn on menu mode. SpaceHound's own
menus count without asking.

`unknown` if the focused element can't be read (error, timeout, or the app has
no AX tree), **or** the element is the application itself with no focused
child. Games and many custom-drawn apps land here.

`non_text` otherwise.

The classifier takes a plain struct of the fetched attribute values, so unit
tests cover every role combination with fakes.

### 5.3 App rule resolution

`resolve_rules(user, builtins, bundle_id, url) → {mode, pass_keys}`. User
rules are checked first (URL-specific before app-wide), then built-ins.

**Revised in Phase 4.** The focus read fetches the URL only when some rule
with a URL pattern matches the app (`rules_need_url`), and only for a focused
element that isn't a text input, since a text input gets every key either way.
When the page has focus, the focused element is the `AXWebArea` itself in
Safari, Chrome and Firefox, and its `AXURL` costs 0.1 ms. Otherwise the read
walks up at most 30 ancestors to the nearest web area, with one batched read
per step. The built-in URL rules (Google Docs, Sheets and Slides under
`docs.google.com`, and Figma) are per browser (`browser_bundle_ids()`), so no
other app pays for a URL. URLs are never logged.

---

## 6. Hints

### 6.1 Collection

Collection runs on the AX thread when hint mode starts. Roots, in order:

1. The focused window (`AXFocusedWindow` of the focused app)
2. The app's `AXMenuBar` (menu bar items only; children of closed menus are skipped)
3. Any open menu. **Revised in Phase 4:** open menus aren't children of the
   app, and focus doesn't move into them. Each window at the pop-up menu level
   is hit-tested through the system-wide element to find its `AXMenu` (a
   context menu's window can belong to a helper process while its elements
   belong to the app). Then that menu's enabled `AXMenuItem`s are read,
   clipped to the window (long menus scroll). The front menu comes first, so
   a submenu's items get the first labels.
4. Menu bar extras: `AXExtrasMenuBar` of every running app that has one,
   **kept in a cache** (`keynav_status_items`) on its own utility queue.
   - Apps running at start are asked at once. A new app is asked 2 s and 30 s
     after it appears, since items appear once it has finished launching.
   - Every 10 minutes all apps are asked again. Every 2 minutes, and after
     each `f`, the known owners' items are read again (a few ms).
   - An app that times out (100 ms) is never asked again. On this Mac, 7
     WebKit content processes took 0.7 s of a 1.1 s full scan that way.
   - `f` uses the cached elements and reads only their frames. Items off
     screen (behind the notch, or hidden by a menu bar manager) drop out.
     SpaceHound's own status item is never read through AX.

When a menu is open, **only** the menu is hinted. That is what the user is
looking at, and it keeps labels short. A window at the menu level that holds
no readable menu is ignored, and the window is hinted as usual.

Traversal is breadth-first with these rules, designed to keep a typical native
window under ~50 ms and a heavy web page under ~300 ms:

- **Batched attributes**: one `AXUIElementCopyMultipleAttributeValues` per
  element for `AXRole`, `AXSubrole`, `AXPosition`, `AXSize`, `AXEnabled`,
  `AXChildren`.
- **Visibility pruning**: keep a clip rectangle, the intersection of the
  window frame, the screen, and every ancestor `AXScrollArea`'s frame, and skip
  subtrees whose frame doesn't intersect it.
- **Virtualized containers**: for `AXTable`, `AXOutline`, `AXList`, and
  `AXBrowser`, use `AXVisibleRows`/`AXVisibleChildren`/`AXVisibleCells`
  instead of `AXChildren`. Never walk a 50,000-row table.
- **Web areas**: for `AXWebArea`, use the parameterized attribute
  `AXUIElementsForSearchPredicate` (the API VoiceOver uses). Pass one call
  with an **array** of search keys (link, button, control, text field,
  checkbox, radio group, keyboard-focusable), plus `AXVisibleOnly: true` and a
  result limit. Do not walk into the web area. In Phase 0 this took 28 ms
  (Safari) and 40 ms (Chrome) for 600–1,100 visible targets, versus 200+ ms
  for a walk. **Firefox ignores `AXVisibleOnly` and the limit** and returns
  every match, so always filter by frame, and dedupe with a hash set (182 ms
  on the heavy page). Fall back to the tree walk if the attribute is
  unsupported.
- **Tables and outlines**: hint the visible **rows** only, plus buttons and
  disclosure triangles inside them. Finder's name cells are `AXTextField`s and
  would otherwise double every hint.
- **No parallel walking.** Phase 0 measured no gain: an app answers AX
  requests on its main thread, so requests to one app serialize.
- **Budgets**: per-app messaging timeout 250 ms, an overall deadline (~600 ms),
  and a cap (~1,500 targets). Whatever has been collected when a budget hits
  is shown.

### 6.2 What counts as actionable

- Roles: `AXButton`, `AXLink`, `AXCheckBox`, `AXRadioButton`,
  `AXPopUpButton`, `AXMenuButton`, `AXMenuItem`, `AXMenuBarItem`,
  `AXDisclosureTriangle`, `AXTextField`, `AXTextArea`, `AXComboBox`,
  `AXSearchField`, `AXSlider`, `AXIncrementor`, `AXRow`/`AXCell` inside
  visible tables, `AXTab`-subrole radio buttons, and `AXDockItem` (future).
- Native elements of other roles that advertise `AXPress`, `AXPick`,
  `AXConfirm`, or `AXOpen`.
- **Web content** uses the role allowlist plus the predicate's
  keyboard-focusable results (which catch `tabindex` elements), **never
  advertised actions**. In Phase 0, Chrome advertised no actions at all on web
  links, checkboxes and text areas, and Firefox advertised `AXPress` on every
  static text node.
- Excluded: `AXEnabled == false`, zero-sized or fully clipped elements, and
  the overlay's own windows.
- **Dedup**: drop descendants of an actionable web link (its text and image
  children). Among elements with nearly identical frames (±2 pt), keep the
  outermost actionable one.

### 6.3 Labels

Use Vimium's algorithm: generate a prefix-free set by repeatedly expanding the
first label in a queue with every hint character until there are enough
labels, so lengths differ by at most one. Sort targets in reading order (row
bucketing by Y, then X) and assign labels in that order. This is a pure
function and fully unit-tested.

### 6.4 Activation

Activation runs on the AX thread after the overlay is hidden (§2.4 has the
table). Implementation notes:

- **Focus a text input**: set `AXFocused = true`. Then confirm by re-reading
  the system-wide focused element. If focus didn't move (common for some web
  inputs), fall back to a synthetic click at the element's center.
- **Press**: `AXPress`, even when the element doesn't advertise it (Chrome web
  links advertise nothing). If it returns an error, or nothing observable
  changes, fall back to a synthetic click. Phase 3 must confirm which applies
  to Chrome links.
- **New tab (`F`)**: synthetic ⌘-click (or ⌘⇧-click) at the element's center.
  `AXPress` cannot carry modifiers.
- **Chained hints** (**revised in Phase 4**): after activating a menu bar item,
  pop-up button, menu button, submenu item, or status item, look for a new
  window at the pop-up menu level every 10 ms for up to 300 ms. Then wait
  20 ms for the items and re-enter hint mode on that menu.
  - The wait runs as `dispatch_after` steps on the AX queue, so a focus read
    (as for the `j` that follows) never waits behind it.
  - The chain is dropped if a new session started or hint mode is active
    meanwhile.
- **Menu presses** (Phase 4):
  - An app can run a status item's menu before it replies to `AXPress`. It
    then times out with the menu open. So a press that opens a menu uses a
    60 ms timeout. A timeout counts as pressed for menu bar items, status items
    and menu items, and for pop-up and menu buttons when a menu opened.
  - A menu item whose action runs before the reply (an Open… panel) is never
    clicked after a timeout either: the click would land on whatever the menu
    covered.
- **Synthetic events** use the existing marked `CGEventSource`
  (`synthetic_event_marker`), so the tap ignores them.
- **JS-only clickable elements** (a `div` with a click handler and no role) may
  not appear in the AX tree at all. This is a known gap versus Vimium,
  documented in the README.

### 6.5 Chromium and Electron

Chromium and Electron only build a full accessibility tree when they believe
assistive technology is running. On activation of such an app (detected by the
presence of `Electron Framework.framework` or `Chromium Embedded
Framework.framework` in the bundle, plus a list of Chromium browser bundle
ids), set `AXManualAccessibility = true` on the application element. This is
the attribute Electron documents for exactly this purpose. Phase 0 confirmed
it's required: Obsidian exposed only its 3 window buttons until it was set,
and 89 targets afterwards. Firefox rejects it (−25205) and doesn't need it.
Avoid
`AXEnhancedUserInterface`: it is known to break window animations and
positioning, and window managers have hit those bugs. Use it only if the spike
shows a Chromium browser ignores `AXManualAccessibility`. (Chrome does; see
below. It can't be limited to hint collection, because Chrome drops its tree
when the attribute is cleared and focus reads need the tree too.)

**Revised after Phase 4.** Phase 3 set the attribute only at an app's first
hint collection. That was a chicken-and-egg problem. Until the tree exists, a
focus read finds no focused element at all (`kAXErrorNoValue`). The focus is
then unknown, so every key passes, `f` included, and hints never ran to set
the attribute. Obsidian did nothing at all.

The attribute is now set, once per process (`enable_manual_accessibility`):

- **When an app comes forward**, with the pid of the new frontmost app from
  the activation notification. AX can still report the previous app at that
  moment.
- **When a focus read comes back unknown**, for an app that was already in
  front when SpaceHound started. The next key then finds the tree.
- **At hint collection** as before. It waits only for whatever remains of the
  300 ms the tree takes to build.

There's no bundle detection for `AXManualAccessibility`: other apps refuse
it at once (~0.1 ms).

**Revised after release (v0.6.0): Chrome refuses it.** Chrome 159 answers
`AXManualAccessibility` with `kAXErrorAttributeUnsupported` (−25205). A
freshly started Chrome then reports no focused element *and* no focused
application (`kAXErrorNoValue`, −25212), so every key passes and hints find
nothing. It worked during development only because the Chrome in use had
had its tree switched on earlier and kept it. Measured on fresh Chrome
processes (throwaway profiles; probe `chromeax PID walk|manual|enhanced|pulse|collect|spacehound`):

| Tried | Focus read afterwards |
| --- | --- |
| A tree walk (36 nodes), or the hint collector | still −25212 after 10 s |
| `AXManualAccessibility` | refused (−25205); still −25212 |
| `AXEnhancedUserInterface` | answers −25208 (not implemented), yet the page's `AXWebArea` is focused ~2–3 s later |
| … then cleared again | back to −25212 at once |

So when the Electron switch is refused and the app is Chromium (its bundle
has a `… Helper (Renderer).app`, in its framework's `Helpers` for browsers or
beside it for Electron), `enable_manual_accessibility` sets
`AXEnhancedUserInterface` and leaves it on: Chrome drops the tree as soon as
it is cleared. Nothing waits the ~2 s for it. `release_enhanced_accessibility`
clears it when the runtime stops (the controller's destructor) and when
`enabled` or `enableChromiumAccessibility` turns off; those apps are asked
again later. The known cost is the one above: window managers that animate
frames see slow moves and resizes of Chrome's windows while it is on.

Because AX names no focused application in that state, the hint collector
and the unknown-focus path fall back to the workspace's frontmost app pid.

Cost: enabling the tree adds renderer CPU and memory. The
`enableChromiumAccessibility` setting lets users opt out, at the price of
hints and focus detection degrading in those apps.

### 6.6 Overlay (app side)

- One borderless, transparent `NSPanel` per screen that has targets:
  `NSWindowStyleMaskNonactivatingPanel`, `ignoresMouseEvents = YES`, level
  `kCGAssistiveTechHighWindowLevel` (above pop-up menus and the menu bar),
  `collectionBehavior` = can join all Spaces + full-screen auxiliary +
  stationary, and hidden from accessibility. Shown with `orderFrontRegardless`,
  so **SpaceHound never activates and the target app never loses focus or its
  open menu**.
- Each hint is a `CALayer` with a `CATextLayer`: Vimium-style yellow gradient,
  1 pt border, bold monospaced uppercase, and typed prefix dimmed. A thousand
  layers render in well under a frame.
- AX frames use top-left-origin global coordinates. Convert to each
  `NSScreen`'s bottom-left-origin space using the primary screen height.
- Panels are created once and reused. Showing hints is a layer update plus
  `orderFrontRegardless`.

Presenter interface (core → app), C-style like `daemon::observer`:

```cpp
namespace spacehound::keynav {
struct hint_view { CGRect frame; std::string label; };
struct presenter {
  void (*show_hints)(const hint_view *hints, std::size_t count, void *ctx);
  void (*update_filter)(std::string_view typed, void *ctx);   // dims prefix, hides non-matches
  void (*hide_hints)(void *ctx);
  void (*show_indicator)(indicator kind, std::string_view text, CGRect near, void *ctx);
  void (*hide_indicator)(void *ctx);
  void *context = nullptr;
};
}
```

Core dispatches these onto the main queue. The app never calls back into AX.

---

## 7. Scrolling design

### 7.1 Target resolution (AX thread)

1. Walk up from the focused element to the nearest `AXScrollArea` (or
   `AXWebArea`, whose own scroll area is its parent).
2. Otherwise, find visible `AXScrollArea`s in the focused window (same pruned
   traversal, max depth ~12) and pick the **largest by visible area**.
3. With no `AXScrollArea` (Electron apps, terminals such as kitty), target the
   largest `AXWebArea`, else the window's centre.
4. Reuse the result while the focused element is unchanged (`CFEqual`) and
   it was last used under 2 s ago. Checking costs one system-wide focus read
   (~0.3 ms), so no `AXObserver`s are needed.

Measured on the scroll queue in Phase 2: 0.2–0.4 ms with a cached or
ancestor target, 1.3–1.7 ms with a window search.

### 7.2 Delivery

**Decided in Phase 0** ([spike results](keyboard-navigation-spikes.md#spike-1-scroll-delivery)):
**location-tagged scroll events**. Use `CGEventCreateScrollWheelEvent2` in
pixel units, `CGEventSetLocation`, and post at the HID tap from SpaceHound's
marked event source. This scrolled the right area in Safari, Chrome, Firefox,
TextEdit and Finder with the cursor parked elsewhere. In Chrome it also
scrolled a nested `overflow: auto` box rather than the page.
`CGEventPostToPid` had no effect anywhere, as tried then (see below).

**Changed after Phase 3:** a located scroll event posted by a trusted
process moves the pointer to its location, at the HID tap and the session
tap alike. Phase 0 only checked that the right area scrolled, so this went
unnoticed until the pointer kept jumping to the middle of the screen in use
([details](keyboard-navigation-spikes.md#scrolling-moved-the-pointer)). Now:

- When the pointer is over the target area, in a window of the target app
  (the frontmost window under it, from the window list), the events are
  located at the pointer and posted at the HID tap, like a trackpad's.
  Nothing moves.
- Otherwise they are located at the area's centre and **posted straight to
  the app** with `CGEventPostToPid`, naming the window as the window server
  would: integer field 51 holds the window number (what AppKit reads into
  `-[NSEvent windowNumber]`), and the private `CGEventSetWindowLocation`
  (exported by CoreGraphics from SkyLight) sets the location in the window.
  Phase 0's `CGEventPostToPid` failed because AppKit got window 0 and
  dropped the events. These never pass the window server's pointer, so the
  pointer doesn't move and nothing under it gets mouse moves or tooltips.
- Fallback, when `CGEventSetWindowLocation` is missing or no window of the
  app is under the centre: through the HID tap as before, putting the
  pointer back once the scroll stops (after the glide, a hold, or a
  `gg`/`G` burst), unless the user moved it meanwhile. Before deciding, the
  scroller waits up to 100 ms for the window server's scroll-event counter
  to show every posted event applied: a burst posted at once would
  otherwise carry the pointer off again. The first fix shipped only this
  path; in use the pointer's trip was very visible, and the return woke
  hover effects and tooltips where the pointer had been.

`gg`/`G`: when the scroll area's `AXVerticalScrollBar` has a settable
`AXValue` (Safari, TextEdit, Finder), set it to 0 or 1, which is exact and
instant. Otherwise post up to 60 unphased 5,000 px events, one per tick of
the 120 Hz scroll timer (about half a second), for every kind of target
([measurements](keyboard-navigation-spikes.md#encoding-a-ggg-burst)):

- Unphased events stop at the end the way a mouse wheel does. A phased
  gesture reaches the end too, but rubber-bands far past it, in proportion to
  how far past it the gesture goes. In native scroll areas a `gg` sent during
  that bounce is mostly absorbed.
- Firefox takes at most ~1,190 px from each unphased event and drops most of
  a burst posted all at once (~2,400 px in all), so the events are spaced a
  tick apart. That reaches ~70,000 px in Firefox; Safari, Chrome, and AppKit
  take each event whole.
- Any later scroll cancels the events still to come.
- Never large line deltas: past ~1,000 lines per event they overflow and
  scroll the wrong way in every browser.

*Changed after Phase 5:* web content and unknown windows used one phased
gesture of 20 × 5,000 px, and native scroll areas 40 unphased 1,000 px events
posted at once. The phased gesture overshot visibly in browsers.

### 7.3 Animation

A 120 Hz timer on the scroll queue posts pixel-delta scroll events with
proper `kCGScrollWheelEventScrollPhase` began/changed/ended values and
`kCGScrollWheelEventIsContinuous`. **Phases are required, not cosmetic.** In
Phase 0, AppKit (TextEdit, Finder) ignored small non-phased pixel deltas
almost entirely, while phased events scrolled correctly everywhere. With
phases, `NSScrollView` treats the scroll like trackpad input, including
rubber-banding at the edges. Each step uses an exponential ease-out
(τ = 30 ms, ~95 % within 90 ms), and a step that arrives mid-animation adds to
what remains, in the same gesture. A held key runs at constant velocity
(`scrollStep` × 12 per second) from its first autorepeat until key-up, then
glides 60 ms' worth of that velocity with the same ease-out. With
`smoothScroll` off, each step lands in one frame and each autorepeat is one
more step.

The animator (`keynav::scroll_animator`) is pure and unit-tested; it emits
whole pixels and carries the remainder. AppKit lands a phased gesture ~3 px
past its total (63 px for a 60 px step); browsers land it exactly.

---

## 8. Implementation plan

Each phase is shippable behind `keyboardNavigation.enabled` (default off) and
goes out through the existing beta channel first.

### Phase 0: Spikes (de-risk before committing to the design) — ✅ done

Results: [keyboard-navigation-spikes.md](keyboard-navigation-spikes.md). The
exit criteria are met, and the design sections above are updated. The probe
lives in `spacehound-core/examples/keynav_probe/`. Items the spikes couldn't
cover are listed at the end of the results doc, each assigned to a later
phase. The original plan:

1. **Scroll delivery**: A vs. B (§7.2) across Finder, Mail, Safari, Chrome,
   Firefox, Slack, System Settings, and Preview. Record which apps route by
   event location.
2. **AX traversal performance**: time to collect actionable elements in
   Finder, Mail, System Settings, Xcode, Safari and Chrome (on github.com and
   a news site), and Slack. Compare a tree walk, batched attributes, and
   `AXUIElementsForSearchPredicate`. Determine the actionable signal for web
   content per engine (does Chromium put `AXPress` on everything?).
3. **Focus notifications**: latency and reliability of
   `AXFocusedUIElementChanged` per app class. Does Chromium/Electron need
   `AXManualAccessibility` before it sends them? What does the system-wide
   focus report for Spotlight, Raycast, and the Save panel?
4. **Overlay over menus**: confirm a non-activating panel at the assistive-tech
   level can be ordered front while another process tracks an `NSMenu`
   without dismissing it, and that `AXPress` on menu items works during
   tracking.
5. **Tap on a background thread**: confirm the existing hotkeys and fast swipe
   behave identically with the tap on its own run-loop thread.

**Exit criteria**: a chosen scroll mechanism, measured hint-collection times
under the §6.1 budgets on the test matrix (or a revised budget and UX, such as
a "collecting…" indicator), and confirmed menu hinting.

### Phase 1: Foundations — ✅ done

Status:

- **Done:** settings (core) and schema docs; the input thread with the config
  swap and `keyUp` in the mask; the focus reader (§4.3); app rules; the
  engine and keymap; hotkeys; logging. Verified by 27 + 16 + 3 new unit
  tests and a live check that drives the real runtime with synthetic keys
  ([results](keyboard-navigation-spikes.md#live-runtime-check)).
- **Changed:**
  - The engine keeps the swallowed-key set itself (`held_`), with the action
    each key ran, so a key-up can end a held scroll.
  - The keynav hotkeys only exist while `keyboardNavigation.enabled` is true,
    so ⌥J and the hint hotkey (then ⌥F, now ⌥O) still type their
    characters for everyone else.
  - `keynav_exit_text_field` (now `keynav_leave_insert`, §2.8) focuses the page's `AXWebArea`, or else the
    window's largest table, outline, list, browser, or collection.
- **Deferred:**
  - **AX thread with `AXObserver`s** (to Phase 2, where scrolling needs a
    target cache). The focus reader's queue is the AX work queue for now.
  - **Browser URL** for `urlPattern` rules (Phase 2).
  - **Listen-only mouse tap**, which marks focus stale (Phase 3, with hints).
  - **App settings UI** for `keyboardNavigation` (Phase 5). The Settings
    window rebuilds the document from its controls, so `SHSettingsStore`
    leaves the object alone, and saving preserves it. The app gained the
    hotkey rows and a log category.

| Area | Work |
| --- | --- |
| Settings (core) | `settings::keynav_settings` in `settings::document`; parse/validate per §2.10; tests in `settings_tests.cpp` |
| Settings (app) | `SHSettingsStore`: defaults, read/write of `keyboardNavigation`, the new hotkey ids and section in `known_hotkeys` |
| Schema docs | Update `spacehound-core/docs/settings-json-schema.md` |
| Input thread | **First task**: move the tap to a dedicated thread and verify the existing hotkeys and fast swipe there (Phase 0 showed a main-thread stall loses keystrokes). Atomic config swap; add `keyUp`/`flagsChanged` to the mask; add a listen-only mouse tap; `swallowed_set` bookkeeping |
| AX thread | Thread + run loop + work queue; per-app messaging timeouts |
| `ax.hpp` | Add focused-UI-element, parent, enabled, URL, editable, visible-rows/children constants; `copy_multiple_attribute_values`; `set_messaging_timeout`; parameterized-attribute helper; `AXObserver` convenience for per-pid notifications |
| Focus tracker | Observers, system-wide focus, classifier (pure), snapshot publishing, stale/bounded-sync path |
| App rules | Built-in table, user rules, prefix and URL glob matching (pure, tested) |
| Engine | `keynav::engine` state machine (modes, pending prefixes, `i`/`Esc`, passKeys); keymap with prefix trie; collision validation |
| Hotkeys | `keynav_exit_text_field` (later `keynav_leave_insert`, §2.8; `keynav_toggle` was later removed, §2.9) |
| Logging | New `keyboard-navigation` category in `SHLogging` and `internal/logging.hpp`. **Never log typed characters, element titles, labels, or URLs**: only modes, counts, timings, and error codes |

Deliverable: modes switch correctly (verified by tests and debug logging), and
nothing visible changes yet. Bound keys are swallowed but their commands only
log until Phase 2.

### Phase 2: Scrolling — ✅ done

- Scroll target resolution and caching; delivery mechanism from Phase 0
- Smooth and continuous scroll animator with key-up handling
- Bindings `j k h l d u gg G`; hotkeys `keynav_scroll_down/up`
- Deliverable: scroll anywhere outside text fields; terminals scroll with ⌥J/⌥K

Status:

- **Done:**
  - `keynav_scroll.{hpp,cpp}`: what each action means in pixels, and the
    animator (pure, 6 new tests).
  - `keynav_scroller.{hpp,cpp}`: target resolution on the AX queue,
    animation and delivery on the scroll queue.
  - The engine now reports which action an autorepeat continues
    (`decision::repeating`), and the controller drives the scroller from
    commands, repeats, and key-ups.
  - `keynav_scroll_down`/`keynav_scroll_up` hotkeys (⌥J/⌥K, on by default
    while Keyboard Navigation is enabled). A held one scrolls until its
    key-up, which is swallowed too.
  - Verified live ([results](keyboard-navigation-spikes.md#phase-2-scrolling)):
    the fixture check now has 52 checks, including steps, holds, half pages,
    and both `gg`/`G` paths. A browser check covers Safari, Chrome, and
    Firefox, and a passthrough app scrolls with ⌥J.
- **Changed:**
  - The target cache is keyed on the focused element, not on
    `(pid, window)`, and needs no `AXObserver`s (§7.1).
  - `gg`/`G` pick their burst encoding by target (§7.2).
  - The AX helpers shared by the focus reader and the scroller live in
    `lib/internal/keynav_ax.hpp`, and so does the synthetic-event marker.
- **Deferred:**
  - Browser URL for `urlPattern` rules (Phase 3, which reads the web area for
    hints anyway).
  - Choosing a point that is not over a nested scroll box. Scrolling targets
    the pointer, or else the area's centre, so a map or `overflow: auto` box
    sitting there scrolls instead of the page, as with a trackpad
    (Phase 6).

### Phase 3: Link hints in the focused window

- `hint_collector` (native + web paths, pruning, budgets, dedup)
- `hint_labels` (pure)
- Overlay: `SHHintOverlayController`, presenter wiring, coordinate conversion,
  multi-display
- Hint-mode input: filtering, backspace, `Esc`, buffering during collection,
  cancellation on mouse, app switch, or hotkey
- Activation semantics (§2.4) and fallbacks; `F` ⌘-click; cursor restore
- Chromium/Electron `AXManualAccessibility`
- Hotkeys `keynav_hints`, `keynav_hints_new_tab`

Status: ✅ done.

- **Done:**
  - `keynav_hints.{hpp,cpp}` (pure, 8 new tests): Vimium's labels, reading
    order, dedup, and `hint_input`, the hint-mode key state machine with
    buffering during collection.
  - `keynav_hinter.{hpp,cpp}`: collection (batched BFS, clip pruning,
    visible rows, the search predicate for web areas, budgets) and
    activation, on the AX queue.
  - `keynav_hint_mode.{hpp,cpp}`: one session from `f` to activation or
    cancel, ordering keys, collection and presenter calls under one mutex.
  - `daemon::hint_presenter` and `SHHintOverlayController`: per-screen
    non-activating panels, Vimium's yellow labels, a "No hints" message.
  - Cancellation on `Esc`, ⌘/⌃ chords, mouse-down (added to the tap's mask),
    app activation (`NSWorkspaceDidActivateApplicationNotification`), Space
    changes, and any SpaceHound hotkey.
  - Hotkeys `keynav_hints` (⌥F) and `keynav_hints_new_tab` (⌥⇧F), on by
    default while Keyboard Navigation is enabled.
  - Verified live
    ([results](keyboard-navigation-spikes.md#phase-3-link-hints)).
- **Changed:**
  - Web content is pressed only when it advertises `AXPress`, and clicked
    otherwise (§2.4).
  - Inside a table only the visible rows and the header are walked:
    `AXChildren` of a table lists every row. Visible children of an
    `AXList` are hinted as items, like rows.
  - Window controls (close, minimize, zoom, full screen) get no hints.
  - Targets inside a text input or a pop-up button get no hints of their own
    (Safari's inner editor group in a `<textarea>`, Chrome's `<select>` menu
    items), so the labels don't stack.
  - `AXManualAccessibility` is tried once per app at its first collection,
    with no bundle detection. Apps that don't support it refuse it at once.
    When it is accepted, that first collection waits 300 ms for the tree.
  - The mouse-down events ride on the active tap (always passed) instead of
    a second, listen-only tap.
- **Deferred:**
  - The typed-characters HUD (§2.9) was later dropped: the dimmed prefix on
    the labels shows what was typed.
  - Native elements of other roles that advertise `AXPress` (§6.2). Checking
    actions costs one call per node, so this waits for a cheap signal
    (Phase 6).
  - Firefox `tabindex` elements and `contenteditable` regions: its search
    predicate does not return them. A walk would find them, at Firefox's
    walk cost (Phase 6).
  - URL rules, chained hints, and menus stay in Phase 4 as planned.

### Phase 4: Menus and status items

- Menu mode (`j`/`k` → arrows, `f` on menu items)
- Menu bar items as hint roots; chained hints after opening a menu
- Menu bar extras cache and hinting; out-of-process menu detection
- URL-based app rules for browsers, with built-in rules for Google
  Docs/Sheets/Slides and Figma

Status: ✅ done.

- **Done:**
  - Menu mode in the engine: with a menu open, only `j`/`k`/`h`/`l` and
    `f`/`F` run, as single keys. The runtime posts ↓/↑/←/→ (marked, so the
    tap passes them), one per key-down and autorepeat. Every other key reaches
    the menu: `Esc`, `Return`, and letters for type-select, including `g`. An
    open menu wins over app rules, so `j` moves in a terminal's menu too.
  - Hints on open menus only, found through the window list and a hit test
    (§6.1). Menu bar items, and status items from a background cache
    (`keynav_status_items.{hpp,cpp}`), are added to the window's targets.
  - Chained hints after a menu bar item, status item, pop-up or menu button,
    or submenu item (§6.4).
  - URL rules: the focus read fetches the page URL for apps a URL rule
    matches. The built-in rules for Google Docs, Sheets, Slides and Figma
    apply in 17 browsers (§5.3).
  - Probe: a `menus` command (the spike), and the `collect` command now
    reports menus, menu bar items and status items. The fixture has a menu bar
    (with a disabled item, a separator and a submenu), a pop-up button and a
    status item, and the runtime check drives them. The browser check adds URL
    rules.
  - Verified live
    ([results](keyboard-navigation-spikes.md#phase-4-menus-and-status-items)).
- **Changed:**
  - Menus are found through the window list and a hit test, not
    `kAXMenuOpenedNotification` or an `AXObserver` snapshot. Focus never
    moves into a menu, and the window list sees every process's menus.
  - The URL is read synchronously in the focus read, not cached from
    `AXTitleChanged` (§5.3).
  - A window at the menu level counts as a menu only when it holds an
    `AXMenu`.
  - The status item cache has no launch/terminate observers. It polls every
    10 s and asks each new app twice (§6.1).
  - After use: hint mode on a menu took every key, so `j`/`k` did nothing
    until `Esc` ended it. Now labels and direction keys work together on a
    menu (§2.3, item 7).
  - After use: nothing worked in Obsidian, because an Electron app's tree was
    switched on only by hints, which never ran. It is now switched on when
    the app comes forward (§6.5).
- **Deferred:**
  - SpaceHound's own status item gets no hint: AX calls on our own elements
    are unsafe off the main thread. A presenter callback could add it
    (Phase 5).
  - The overlay over status-item and pop-up button menus with the real app on
    screen. The checks used the recording presenter (Phase 5).
  - Hinting a menu bar manager's hidden items: they're off screen and drop
    out.

### Phase 5: Settings UI, docs, release

- Settings window section (or tabbed window): toggles, hint characters, key
  bindings table, app rules table with built-ins
- Menu bar **Keyboard Navigation** toggle item and off-state glyph
- README section (bindings, modes, app rules, known limitations),
  `DEVELOPMENT.md` architecture update, release notes
- No mode HUD and no first-run notice (decided after Phase 4)

Done. Changed from the plan:

- **One page, not tabs** (open question 5). The section is three headed cards
  after General, plus two Advanced rows.
- **Keys are text fields**, one per action, alternatives separated by spaces.
  Problems show in red under the action as you type, using the core's own
  `keymap::build` rules in the runtime's action order, and Save is refused
  until they're fixed. An action bound to a sequence containing a space is
  shown read-only (it can't be written as space-separated text).
- **App rules**: one table, your rules first, then the built-ins greyed and
  tagged "Built-in" ("Overridden" when a rule of yours has the same match and
  URL pattern). The per-browser Google Docs and Figma rules show as one
  "Web browsers" row each. **+** offers running apps, an app picker, a bundle
  ID (wildcards allowed), and, with a built-in selected, **Override**, which
  copies it into your rules. New rules start as Off (passthrough). The match
  can't be edited in place; remove the rule and add it again.
- **Saving** merges the `keyboardNavigation` object into the file, so unknown
  fields and bindings for unknown actions survive. `showModeIndicator` is
  dropped. `appRules` that failed to parse are not written back.
- **Menu bar**: after first use, pausing (⌥V) was removed, and the pause
  symbol, which widened the item, became a corner dot for insert mode (§2.9).
- **Release notes** are drafted as `release-notes/v0.6.0.md`; the version is
  a guess.
- **Checked** with an offscreen harness that renders the settings window and
  round-trips the section through the store against a scratch copy of
  `settings.json` (load, clash and bad-hint refusals, save, the menu's
  `enabled`-only write). The menu item and glyph were not checked on screen.

### Phase 6: Extras (pick by demand)

- `?` help overlay listing active bindings
- `gi`, `yf`, `H`/`L`, `gt`/`gT`, `/`, counts (`5j`)
- Hint variants: right-click (`AXShowMenu`), hover (move the cursor), and
  filter-by-text (type an element's title instead of its label)
- **Window hints** (`gw`): label every visible window across apps and
  displays, tying into SpaceHound's window-focus feature; Dock hints
- ASCII-layout fallback for non-Latin input sources
- Visual/caret mode for selecting text

### New and changed files

```
spacehound-core/include/spacehound/keynav.hpp        public engine API, presenter, settings view
spacehound-core/lib/keynav/engine.cpp                state machine (pure)
spacehound-core/lib/keynav/keymap.cpp                bindings, prefix trie, validation (pure)
spacehound-core/lib/keynav/app_rules.cpp             built-ins + user rules (pure)
spacehound-core/lib/keynav/classify.cpp              focus classification (pure)
spacehound-core/lib/keynav/focus_tracker.cpp         AX observers, snapshot
spacehound-core/lib/keynav_hints.cpp                 labels, order, dedup, hint input (pure; built in Phase 3)
spacehound-core/lib/keynav_hinter.cpp                collection and activation (built in Phase 3)
spacehound-core/lib/keynav_hint_mode.cpp             hint sessions, chained hints (Phases 3–4)
spacehound-core/lib/keynav_status_items.cpp          menu bar extras cache (built in Phase 4)
spacehound-core/lib/keynav_scroll.cpp                scroll amounts and animator (pure; built in Phase 2)
spacehound-core/lib/keynav_scroller.cpp              target resolution, delivery (built in Phase 2)
spacehound-core/lib/keynav/ax_thread.cpp             AX thread + work queue
spacehound-core/lib/daemon.cpp                       input thread, tap mask, keynav routing, atomic config
spacehound-core/lib/settings.cpp + settings.hpp      keyboardNavigation parsing
spacehound-core/include/spacehound/ax.hpp            new attributes/helpers
spacehound-core/examples/keynav_probe.cpp            Phase 0 spikes / diagnostics
spacehound-core/tests/keynav_*_tests.cpp             engine, keymap, app_rules, classify, labels
SpaceHoundApp/Sources/SHHintOverlayController.{h,mm}
SpaceHoundApp/Sources/SHModeIndicator.{h,m}
SpaceHoundApp/Sources/SHKeyNavSettingsView.{h,mm}    (or split SHSettingsWindowController into tabs)
SpaceHoundApp/Sources/SHSettingsStore.mm             new fields + hotkey ids
SpaceHoundApp/Sources/SHRuntimeHost.mm               presenter wiring
SpaceHoundApp/Sources/AppDelegate.m                  menu toggle item, off glyph
project.yml                                          add keynav sources to the app target
spacehound-core/CMakeLists.txt, tests/CMakeLists.txt
```

---

## 9. Testing

**Unit tests (GoogleTest, `-L unit`)**, the bulk of the coverage, all
without a UI:

- `keynav_engine_tests`: every mode transition, including: bound vs. unbound
  keys; Shift handling; modifier keys never matching; `g` → `gg` and `g` →
  other key; `i`/`Esc`; passKeys; hint filtering, backspace, unique-match
  activation, buffering during collection; cancellation causes; `keyUp`
  pairing; stale snapshot → uncertain policy.
- `keynav_keymap_tests`: parsing, collisions (`g` vs. `gg`), unknown ids, empty
  lists.
- `keynav_app_rules_tests`: exact, prefix, and URL glob matching; user
  overrides built-in; URL rule precedence.
- `keynav_classify_tests`: attribute fixtures for native fields, web inputs,
  contenteditable, menus, AX errors, and app-level focus.
- `keynav_hint_labels_tests`: prefix-freeness, length balance, reading order,
  custom alphabets, 1 and 1,000+ targets.
- `settings_tests`: defaults when absent, validation errors, round trip.

**Live tests** (`live_system_tests.cpp`, opt-in): open a TextEdit document and
a local HTML fixture in Safari (links, inputs, a contenteditable, an iframe, a
long scrollable page, a `select`). Assert hint collection finds the expected
counts within budget and that focus classification flips on field focus.

**Manual compatibility matrix**, recorded in `PRODUCTION_READINESS.md`:
Finder, Mail, Notes, Messages, System Settings, Xcode, Preview, Safari,
Chrome, Firefox, Arc, Slack, Discord, VS Code, Terminal, iTerm2, Ghostty,
Spotlight, Raycast, Save panel, menu bar menus, context menus, and status
items. Also multiple displays and a full-screen Space. Check every one on each
supported macOS version.

**Performance**: `keynav_probe --bench` prints p50/p95 collection time per
app. Track it before and after changes.

---

## 10. Risks

| Risk | Mitigation |
| --- | --- |
| Eating a keystroke the user meant to type | Pass through whenever uncertain. Bounded synchronous recheck. Passthrough built-ins. `i` |
| Tap stall slows all typing system-wide | No AX in the tap except the 25 ms bounded path. Tap on its own thread. Existing re-enable-on-timeout logic |
| Slow hint collection on heavy pages | Search predicate (measured 28–182 ms on a 6,000-control page), visible rows, budgets, key buffering |
| Web apps with their own single-key shortcuts (Gmail, Docs, Figma) | URL-based app rules, built-in rules for the worst offenders, `passKeys` |
| Chromium/Electron accessibility overhead and side effects | `AXManualAccessibility` only, never `AXEnhancedUserInterface` by default, plus a user opt-out |
| Synthetic scroll mis-routing | Resolved in Phase 0: location-tagged events route correctly in every app tested. Through the window server they also move the pointer, so scrolls aim at the pointer when it is over the target and are otherwise posted straight to the app, naming the window (§7.2). That route relies on a private field and function, detected at runtime with a fallback. Remaining: a nested scroller under that point takes the scroll (Phase 6) |
| Private-ish attributes (`AXManualAccessibility`, search predicates) changing | Feature-detect at runtime and degrade to the tree walk |
| Privacy: the feature sees every keystroke | Already true for hotkeys. Keys are classified and discarded, never stored or logged. Document this in the README |

---

## 11. Open questions

1. **Default state.** *Decided:* off for existing settings files, on for new
   installs, with no prompt (§2.10).
2. **Leaving a text field.** *Decided:* one hotkey, `keynav_leave_insert` on
   ⌥], leaves insert mode and the text field; plain `Esc` always goes to the
   app (§2.8).
3. **Default hint and scroll hotkeys.** *Decided:* ⌥O / ⌥⇧O / ⌥J / ⌥K,
   with `o`/`O` as the bare hint keys (§2.2). ⌥F was dropped along with `f`;
   it also collided with `forward-word` for Option-as-Meta terminal users.
4. **Should `f` include the Dock** (via its `AXList` of `AXDockItem`s) in
   v1, or wait for Phase 6 window hints?
5. **Settings window**: *Decided:* a section on the current single page.
6. **Hint style**: Vimium yellow, or a SpaceHound look that adapts to light/dark
   mode?
