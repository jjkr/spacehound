# Keyboard Navigation: Phase 0 Spike Results

Companion to [keyboard-navigation.md](keyboard-navigation.md) §8, Phase 0.
Run on December 15, 2026: macOS 27.0 (26A428), Apple Silicon, US keyboard layout.

The probe is `spacehound-core/examples/keynav_probe/` (build target
`KeyNavProbe`). It is a fixed launcher app that you grant Accessibility once,
plus a dylib it loads, so the probe can be rebuilt without re-granting.
`run.sh` launches it through LaunchServices so it runs with its own grant
rather than the terminal's. The probe prints only roles, counts, timings and
AX error codes, never text from other apps.

Fixtures:

- `fixtures/page.html`, with `?heavy=1` adding ~6,000 links and buttons, served
  from `localhost`
- a 4,000-line TextEdit document
- a Finder folder of 400 files

## Summary

| Spike | Answer | Design impact |
| --- | --- | --- |
| 1. Scroll delivery | **Location-tagged scroll events work everywhere tested** (Safari, Chrome, Firefox, TextEdit, Finder) with the cursor parked elsewhere. Posting to the app's process ID does nothing. AppKit needs *phased* (continuous) events | Use method A. Drop warp/restore. Always send phased events (§7.2, §7.3) |
| 2. Hint collection | The search predicate collects 600–1,100 visible web targets in **28–40 ms** (Safari/Chrome) and **182 ms** (Firefox). Visible rows cut a Finder list from **9 s to 22 ms**. Every app tested is under budget | Predicate for web, visible rows for tables. Parallel walking adds nothing (§6.1) |
| 2b. Web actionable signal | Chrome advertises **no** actions on web links; Firefox advertises `AXPress` on **every** static text | Role allowlist plus predicate; never use advertised actions on the web (§6.2) |
| 3. Focus | Notifications arrive in 0–53 ms. A synchronous focus check costs **0.2 ms** (p95 ≤ 0.54 ms), and a hung app is cut off at the timeout (26 ms at 25 ms). Classification is correct for every input type, but "selection settable" is a false positive on Chrome's `<select>` | Classify synchronously on each candidate keystroke; the cache becomes a fallback (§4.3). Drop the selection heuristic (§5.2) |
| 4. Menus | The overlay sits above open menus and the menu stays open (6 of 7 runs). `AXPress` opens menus in 0.1 ms. Items are readable during tracking. Pressing a submenu item opens it; pressing a leaf runs it | Menu hinting and chained hints are viable as designed |
| 4b. Status items | A full scan of 268 processes takes 1.7 s serially, but re-checking only the 8 owner apps takes **6 ms** | Cache the owners (as designed) |
| 5. Tap thread | Tap on a background thread: **0.08 ms** callbacks, unaffected by a blocked main thread. Tap on the main thread: a 1.2 s stall delayed the first key by 1.2 s, and **9 of 10 keys never arrived** within 1.5 s after it | Move the tap off the main thread (as designed). This is now a requirement, not an option |

**Exit criteria met.** Mechanism A is chosen. Collection is under the §6.1
budgets on every app and page tested; the slowest was Firefox on the heavy
page at 182 ms against a 300 ms budget. Menu hinting is confirmed.

## Spike 1: Scroll delivery

The page fixture reports its scroll position in its title. Native apps were
measured through the scroll bar's `AXValue` (0–1). Each test posts a −240 px
scroll at the centre of the largest `AXScrollArea`, with the cursor parked
over the Apple menu.

| Method | Safari | Chrome | Firefox | TextEdit | Finder |
| --- | --- | --- | --- | --- | --- |
| A: location-tagged, HID tap | ✅ 240 px | ✅ 240 px | ✅ 240 px | ✅ | ✅ |
| A2: location-tagged, session tap | ✅ | ✅ | ✅ | ✅ | ✅ |
| C: `CGEventPostToPid` | ❌ | ❌ | ❌ | ❌ | ❌ |
| B: warp, scroll, warp back | ✅ | ✅ | ✅ | ✅ | ✅ |
| Smooth: 10 phased events | ✅ 216/216 px | ✅ | ✅ | ✅ | ✅ |
| 10 small *non-phased* events | ✅ | ✅ | ✅ | ❌ ~0 | ❌ ~0 |

- **Location routing is enough.** The window server routes by the event's
  location, and every app hit-tests with it. Warping kept the cursor away for
  0.6 ms (no wait) or ~18 ms (with a 16 ms wait), and it isn't needed.
  **Correction (after Phase 3):** posting a located scroll event moves the
  pointer to that location. This spike never looked at the pointer; see
  [Scrolling moved the pointer](#scrolling-moved-the-pointer).
- **Nested scroll box**: in Chrome, a location-tagged event at the inner box
  scrolled the box (120 px) and not the page. On Safari and Firefox the result
  is inconclusive, because the fixture's page-reset step didn't reliably
  return to the top. Check this in Phase 2.
- **AppKit ignores small non-phased pixel deltas** (TextEdit moved 0.000,
  Finder 0.001), while phased began/changed/ended events scroll correctly
  everywhere. Every synthetic scroll must carry phases and
  `kCGScrollWheelEventIsContinuous`.
- **`gg`/`G`**: the scroll bar's `AXValue` is settable in Safari, TextEdit and
  Finder (0 → 1 works instantly). Chrome and Firefox expose no vertical scroll
  bar for the page, so they need a large phased scroll.
- **No `AXScrollArea`** exists in Obsidian (Electron) or kitty. Target the web
  area, else the window's centre.

## Spike 2: Hint collection

Median of 3 runs. Number of targets in parentheses.

| Window | Naive walk* | Batched | Batched + pruned | + Search predicate |
| --- | --- | --- | --- | --- |
| Safari, fixture | 15.7 | 3.6 | 3.4 (21) | **2.8** (23) |
| Chrome, fixture | 23.2 | 6.3 | 6.2 (60) | **5.4** (60) |
| Safari, heavy page | 580 | 205 | 189 (613) | **27.8** (615) |
| Chrome, heavy page | 683 | 236 | 205 (1,094) | **39.9** (1,094) |
| Firefox, heavy page | 842 | 347 | 323 (1,149) | **182** (1,150) |
| Finder, 400-file list | 9,020 | 1,923 | **21.8** (70)† | 21.3 |
| Keychain Access | 29 | 14 | **11.7** (39) | 11.7 |
| TextEdit | 4.5 | 1.3 | **1.3** (8) | 1.4 |
| Obsidian, before `AXManualAccessibility` | 8.6 | — | 1.0 (**3**) | — |
| Obsidian, after | 453 | 118 | 118 (15) | **3.9** (89) |
| kitty | 6.4 | 1.2 | **1.0** (4) | — |
| App menu bar (7–9 items) | | | 0.6–1.1 | |

\* One attribute per call, every child, `AXPress` checked on every node.
† Uses `AXVisibleRows`.

- **The search predicate is the web path.**
  `AXUIElementsForSearchPredicate`, with an array of search keys and
  `AXVisibleOnly`, returned only on-screen targets in one call on Safari,
  Chrome and Electron.
- **Firefox ignores `AXVisibleOnly` and `AXResultsLimit`.** It returned 10,013
  results (5,009 unique), so the probe had to read each result's frame. The
  call plus dedupe took 36 ms and the frame reads ~145 ms. Dedupe needs a hash
  set: the first naive version was quadratic and took 720 ms.
- **Visibility pruning alone barely helps on web pages.** The heavy content is
  one big group that intersects the viewport. Chrome's `overflow: auto` box
  isn't an `AXScrollArea`, so the pruned walk hinted a link scrolled out of
  view; the predicate did not.
- **Parallel subtree walking didn't help** (Safari fixture 2.8 → 1.9 ms; Chrome
  heavy 39.9 → 39.9 ms). Each app answers AX requests on its main thread, so
  requests to one app serialize. Remove it from the design.
- **Fixture coverage** (Safari and Chrome, predicate path): found all of link,
  button, input, checkbox, select, textarea, contenteditable, `role=button`,
  `tabindex=0` div, inner-box link, iframe link and iframe input. The
  `tabindex` div was found **only** through the predicate's focusable search
  key. The **JS-only clickable span was found by no strategy in any engine**,
  confirming the known gap. Firefox coverage wasn't measured; its fixture was
  a tab in an existing window.
- **Finder tables**: each visible row produced both an `AXRow` and its name
  cell's `AXTextField`, which would give two hints per file. Hint rows only
  inside tables and outlines (keep buttons and disclosure triangles in cells).
- **Electron needs `AXManualAccessibility`.** Before it was set, Obsidian
  exposed only the 3 window buttons. Afterwards, the predicate's focusable
  search key returned 82 `AXGroup`s (likely file-tree items). Whether those
  make good hints needs a visual check in Phase 3. Firefox rejects the
  attribute (−25205) and doesn't need it. Chrome built its tree without it,
  most likely because the probe's queries switched it on.

### Which roles advertise `AXPress`

| Engine | Links | Buttons | Static text | Checkbox / text area |
| --- | --- | --- | --- | --- |
| Safari | 2,386/2,386 | 1,198/1,199 | 0 | — |
| Chrome (web content) | **0/5** | browser buttons only | 0 | **0** (no actions at all) |
| Firefox | — | — | **2,394/2,394** | — |

The advertised action is useless as a signal on the web, so use roles and the
predicate. Not yet tested: whether `AXPress` *works* on a Chrome link that
doesn't advertise it. Phase 3 activation must try it and fall back to a click.

## Spike 3: Focus notifications and classification

The probe set `AXFocused` on each fixture element, waited for
`AXFocusedUIElementChanged`, then classified the system-wide focused element.

| App | Notification latency | Classification |
| --- | --- | --- |
| Safari | 0–10 ms | All correct |
| Chrome | 0–14 ms | All correct; `<select>` has a settable selection range |
| Firefox | 1–53 ms (text fields ~50 ms) | All correct; contenteditable is `AXTextArea/AXApplicationGroup` |
| Obsidian (after `AXManualAccessibility`) | 0–9 ms | Editor is `AXTextArea` with an editable ancestor → text input |
| Finder | 3 ms | List is `AXOutline` → non-text |
| TextEdit, kitty | — (already focused) | `AXTextArea` → text input |

- Inputs, text areas, contenteditable regions and iframe inputs classify as
  `text_input` in all three engines. Links, buttons and selects classify as
  `non_text`.
- `AXEditableAncestor` is set on Chrome and Firefox inputs but not on Safari's,
  so role checks come first. `AXEditable` was never set.
- **A settable `AXSelectedTextRange` is a false positive** (Chrome `<select>`).
  Use it only for native elements whose role is unknown, if at all.
- **kitty exposes an `AXTextArea`**, so auto-insert already treats it as typing.
  The terminal passthrough list is still needed for terminals that don't.
- **Synchronous cost**: fetching the system-wide focused element takes p50
  0.06–0.09 ms; fetch plus classify takes p50 0.19–0.31 ms, p95 ≤ 0.54 ms, max
  3.1 ms. Inside the tap callback, on the tap thread, it took p50 0.60 ms and
  max 1.5 ms.
- **Hung app**: an app whose main thread was blocked returned
  `kAXErrorCannotComplete` after 26.2 ms with a 25 ms timeout, and after
  250.1 ms with a 250 ms timeout. Timeouts are honored precisely.
- **Not tested**: Spotlight, Raycast and the out-of-process Save panel.
- **The hung app here was not the focused one.** The Phase 1 follow-up below
  shows that a timeout can't bound the system-wide read when the *focused*
  app hangs, which changed the design.

Because notifications can lag a keystroke by up to ~50 ms, and a synchronous
check costs ~0.2 ms, the tap should **classify synchronously on every key it
might swallow** (bound key, no ⌘/⌃/⌥), with a 25 ms timeout. The cached
snapshot from notifications is still used for menu state, URL rules, and as a
circuit breaker: skip the check for an app that recently timed out.

## Spike 4: Overlay over open menus, and status items

| Menu | Opens after `AXPress` | Menu window seen | `AXMenuOpened` | Items read during tracking | Open under overlay after 1.2 s | Overlay above menu |
| --- | --- | --- | --- | --- | --- | --- |
| Finder › View (1st run) | 0.1 ms | 59 ms | 11 ms | 20 in 2.3 ms | **no** | — |
| Finder › View (rerun) | | 66 ms | 14 ms | | yes | yes |
| Finder › Go | | 78 ms | 17 ms | | yes | yes |
| TextEdit › Format | 0.1 ms | 92 ms | 43 ms | 9 in 1.2 ms | yes | yes |
| Chrome › View | 0.1 ms | 66 ms | 31 ms | 17 in 2.3 ms | yes | yes |
| Safari › View | | 70 ms | 29 ms | | yes | yes |

- The panel (non-activating, `kCGAssistiveTechHighWindowLevel`, ignores mouse
  events, shown with `orderFrontRegardless`) never changed the frontmost app.
  In the one run where the menu closed, the probe had just pulled Finder
  forward from Firefox's full-screen Space. It didn't recur. Watch for it in
  Phase 4.
- `AXPress` on a menu bar item **returns at once** and doesn't block while the
  menu tracks.
- `AXPress` on a **submenu item** (TextEdit › Format › Font) opened the submenu:
  2 menu windows. `AXPress` on a **leaf item** (Wrap to Page/Window) ran it,
  confirmed by the item's title flipping. `AXCancel` on the menu closes it.
  Chained hints are viable.
- An open-menu check through `CGWindowListCopyWindowInfo` costs 1.0 ms.
- **Status items**: 268 processes, of which 8 apps own 12 extras. A full
  serial scan takes 1,655 ms; the slowest was a WebKit content process that hit
  the 250 ms timeout. A parallel scan takes 261 ms. Re-checking only the
  owners takes **6.2 ms**.
- **Not tested**: overlays over status-item menus (owned by other processes),
  and pop-up button menus.

## Spike 5: Event tap on a background thread

The probe ran an active tap at `kCGHIDEventTap` and posted tagged keys into the
TextEdit fixture. Your real input passed through untouched.

| Case | Callback latency | Keys delivered |
| --- | --- | --- |
| Background-thread tap, idle main thread | p50 0.08 ms, max 0.65 ms | swallow 0/5 ✅, pass 5/5 ✅ |
| Background-thread tap, main thread blocked 1.2 s | p50 0.07 ms, max 0.08 ms | 10/10 |
| Background-thread tap, AX check in callback | key p50 0.08 ms; check adds 0.6–1.5 ms; hung app adds 26 ms | 10/10 |
| **Main-thread tap, main thread blocked 1.2 s** | **1,200 ms** for the 1 key seen | **1/10** within 1.5 s after the stall |

- Swallowing works from the background thread, and `keyUp` can be matched.
- With the tap on the main thread (SpaceHound's current setup), a main-thread
  stall stops all keyboard input on the Mac, and 9 of 10 keys were still
  missing 1.5 s after the stall ended. No `kCGEventTapDisabledByTimeout`
  arrived. Moving the tap is a prerequisite for doing any real work near it.
- `CGEventKeyboardGetUnicodeString` returned the expected characters for the
  US layout. Other layouts weren't tested.
- **Not tested**: SpaceHound's existing hotkeys and fast swipe running on a
  background-thread tap inside the real daemon. That's the first task of
  Phase 1.

## Other observations

- **`AXWindows` only lists windows on the current Space.** Chrome and Safari
  reported 0 windows while Firefox's full-screen Space was active. This
  doesn't matter for the focused window, but future window hints (`gw`)
  can't rely on it.
- **Activating apps**: under cooperative activation, the probe used
  `AXFrontmost` rather than `NSRunningApplication activate`.
  `AXManualAccessibility` stays on in Obsidian until it quits.

## Phase 1 follow-ups

Found while building Phase 1, with two new probe commands: `swhang` and
`runtime` (with `fixture`).

### The system-wide read when the focused app hangs

`hang 25 PIDFILE --window` opens a window with a text field, takes keyboard
focus, then blocks its main thread. `swhang` then reads focus three ways:

| Read | Result |
| --- | --- |
| System-wide `AXFocusedApplication` | `kAXErrorCannotComplete` after **1,512 ms** |
| System-wide `AXFocusedUIElement` | `kAXErrorCannotComplete` after **1,501 ms** |
| The hung app's element, 25 ms element timeout | `kAXErrorCannotComplete` after 26 ms |

- A timeout set on the system-wide element is the **process-wide** default
  for every AX call, which would cut short every existing AX call in
  SpaceHound. It can't be set per element there.
- Reading through the frontmost app instead loses the system-wide element's
  main advantage: it follows panels that take keys without activating their
  app (Spotlight, Raycast, open and save panels).
- **Decision:** the read stays system-wide but runs on a private serial queue.
  The tap waits for it at most 25 ms. While the queue is still stuck on the
  hung app, later reads return `busy` at once, and after a timeout keys skip
  the read for 3 s. A hung app costs one keystroke at most 25 ms. Keys whose
  focus is unknown follow `uncertainFocus` (pass through by default).

### The first system-wide call in a process fails

In a fresh process, the first system-wide read fails at once with
`kAXErrorCannotComplete` (-25204), whatever app is in front. Later reads
succeed (the first took 9.7 ms, then ~0.1 ms). The focus reader makes one
read when it starts so that no key pays for this.

### AX calls on our own elements run in-process

An AX call on an element of the calling process doesn't go through IPC. It
runs AppKit code on the calling thread. During the first `runtime` run, the
focus queue set `AXFocused` inside the probe's own window from a background
thread. That left the window's lock held, and the main thread deadlocked on it
in `-[NSWindow _realMakeFirstResponder:]`. SpaceHound would hit this whenever
its own Settings window had focus.

- **Decision:** the focus reader never reads SpaceHound's own UI. While
  SpaceHound is the active app (or the focused element is ours), keys pass
  through: its windows get every key. The live check now drives a window in a
  separate `fixture` process.
- `runtime_check` arms a 120 s watchdog that exits the process, so a hang
  can't leave a key-swallowing tap installed.

### Live runtime check

`runtime` starts the real `daemon::runtime` from a scratch settings file:
Keyboard Navigation on, every other hotkey null so a running SpaceHound
doesn't double-fire. It then posts synthetic keys at the HID tap, and a
listen-only session tap records which ones got through. All 27 checks pass:

- `j`, held `j` (autorepeat), `gg`, and `G` are swallowed, down and up, on a
  table.
- `x`, ⌘J, and ⌃J pass. A `g` followed by `x` drops the `g` and passes the `x`.
- In a text field, `j` and `f` type.
- `i` enters insert mode (`j` passes) and `Esc` leaves it. A bare `Esc` in
  normal mode passes.
- ⌥V pauses and resumes. ⌥⎋ moves focus from the text field to the table.
- A passthrough app rule passes `j`; a `passKeys` rule passes `k` and still
  swallows `j`.
- Focus reads, end to end on the queue (system-wide read, three attributes,
  and the menu window-list check): p50 1.4 ms, max 1.6 ms. No timeouts.

Notes for synthetic-key tests:

- Post `flagsChanged` events around modifier chords. Without them, the window
  server keeps ⌃/⌥ set on the next key.
- Set the character string with `CGEventKeyboardSetUnicodeString`. A synthetic
  event's characters are fixed when it is created, so setting ⇧ in its flags
  afterwards still types `g`.

## Phase 2: Scrolling

### Live checks

The fixture now has two 200-row tables, one with a vertical scroller and one
without. The check reads how far each table has scrolled from the table's
`AXPosition` against its scroll area. All 52 checks pass, run several times:

| Check | Result |
| --- | --- |
| `j` / `k` | +63 / −63 px (60 px step) |
| Held `j`, 10 autorepeats over 0.3 s | +345 px |
| `d` / `u` | +83 / −83 px (half of a 160 px view) |
| `G` / `gg`, no scroller | bottom / top (unphased pixel burst) |
| `G` / `gg`, scroller | bottom / top (scroll bar `AXValue`) |
| ⌥J / ⌥K from the text field | scrolls the window's table |
| Passthrough rule: `j`, then held ⌥J | `j` passes and does not scroll; ⌥J scrolls +345 px |
| Spotlight (`--spotlight`): `j` | passes into the search field |

Target resolution took 0.2–0.4 ms on the AX queue with a focused table or a
cached target, and 1.3–1.7 ms when it searched the window (focus in the text
field).

AppKit lands a phased gesture ~3 px past its total in both directions;
browsers land it exactly. The top of a table with a header is at −27 px: the
scroll area includes the header.

`browsers` opens the page fixture in each browser and drives it with the real
runtime:

| | Safari | Chrome | Firefox |
| --- | --- | --- | --- |
| `j`, `k` | 60 px, back | 60 px, back | 60 px, back |
| `d` (half the view) | 516 px | 584 px | 611 px |
| Held `j`, 0.3 s | +343 px | +343 px | +343 px |
| `G`, `gg` | bottom, top (scroll bar) | bottom, top (phased burst) | bottom, top (phased burst) |
| ⌥J | 60 px | 60 px | 60 px |
| Inner scroll box | never moved | never moved | never moved |

### Encoding a `gg`/`G` burst

`jumps` posts six encodings, down and then up, at a point on the page.
"Start" is where the page was before the burst; ✅ means the burst reached
the end.

| Burst | Safari | Chrome | Firefox |
| --- | --- | --- | --- |
| 20 × 2,000 lines | ❌ wrong way | ❌ wrong way | ❌ wrong way |
| 40 × 100 lines | ✅ | ✅ | ❌ ~2,400 px |
| 60 × 30 lines | ✅ | ✅ down, ❌ up 1,168 px | ❌ ~2,900 px |
| 20 × 5,000 px, unphased | ✅ | ✅ | ❌ ~2,400 px |
| 40 × 1,000 px, unphased | ✅ | ✅ | ❌ ~2,200 px |
| 20 × 5,000 px, phased | ✅ | ✅ | ✅ |

Later (after Phase 5), the same experiment with the events spaced out, using
the fixture page's position at the end of each burst:

| Burst | Safari | Chrome | Firefox |
| --- | --- | --- | --- |
| 40 × 1,000 px, unphased, 8 ms apart | ✅ | ✅ | ✅ |
| 20 × 5,000 px, unphased, 16 ms apart | ✅ | ✅ | ✅ |
| 10 × 5,000 px, unphased, 50 ms apart | ✅ | ✅ | ❌ 11,890 px |
| End / Home keys | ✅ | ✅ | ✅ |

Firefox takes ~1,190 px from each spaced event. None of the browsers reports
a rubber band in `scrollY`, so the bounce itself was judged by eye.

In the native fixture, the phased burst overshot into a rubber-band bounce
(4,680 px against a 4,661 px end). A `gg` sent 0.4 s later moved only
~175 px. Unphased pixel bursts stop at the end without bouncing. So jumps are
phased for web content and unknown windows, and unphased for native scroll
areas (§7.2 of the design).

## Phase 3: Link hints

### Native fixture

The `runtime` check passes a recording presenter to the real runtime. It
learns which label sits on which target, types it, and checks the effect.
The fixture window now has a button and a checkbox too.

| Check | Result |
| --- | --- |
| `f` | 18 labels in 22 ms from key-down (collection 7–12 ms) |
| Button label | pressed (`AXPress`, ~100 ms: AppKit animates the press before replying) |
| Text field label | focused, verified; then `j` types |
| Row label | row selected (`AXSelected`) |
| Checkbox label | toggled |
| `x` (no label) | swallowed, hint mode stays |
| `Esc`, ⌘J, a click | each ends hint mode; ⌘J passes |
| `f` + label typed before the labels appear | buffered, then applied (labels shown once) |
| ⌥F from a text field | shows labels |

67 checks pass. Five fail only because a running SpaceHound with Keyboard
Navigation on sat behind the probe's tap: it swallowed the keys the probe
correctly passed (insert mode, paused, passthrough rules).

### Browsers

The fixture page, with the probe finding targets by `AXDOMIdentifier`:

| | Safari | Chrome | Firefox |
| --- | --- | --- | --- |
| `f` | 24 labels, 22 ms | 57 labels, 21 ms | 89 labels, 32 ms |
| Collection | 5–18 ms | 5–16 ms | 15–22 ms |
| Checkbox, `role=button`, iframe link, inner-box link | ✅ | ✅ | ✅ |
| `tabindex=0` div, `contenteditable` | ✅ | ✅ | ❌ not returned by its predicate |
| Hidden inner link, off-screen link | no label ✅ | no label ✅ | no label ✅ |
| Input label | focused (`AXFocused`) | focused (click) | focused (click) |
| Link label (`f`) | followed (`AXPress`) | followed (click) | followed (`AXPress`) |
| Link label (`F`) | ⌘-click, page stays (tabs not countable) | new tab, page stays | new tab, page stays |

- **Chrome's `AXPress` on a web link returns success and does nothing.**
  Chrome advertises no actions in web content, so web elements are pressed
  only when they advertise `AXPress`; Safari and Firefox do, and follow it.
- Setting `AXFocused` on a web input didn't stick in Chrome or Firefox; the
  click fallback focused it.
- Safari draws its tab bar as web content (`AXTabGroup` › groups › scroll area
  › `AXWebArea`), so its tabs can't be counted through accessibility.

### On screen

Seen in Safari with the dev app. AppKit resets the `geometryFlipped` of a
layer-backed view's own layer, so the overlay keeps its labels in a flipped
sublayer of its own. Without that, every label was mirrored vertically
about the screen.

Two targets nested inside another stacked their labels: Safari's inner
editor group in a `<textarea>` and Chrome's `<select>` menu item. Parts of
text inputs and pop-up buttons are now dropped. Small buttons inside
Firefox's vertical tabs keep their labels, since they're separate controls.

### Native apps

The `collect` command runs the real collector on an app's raised window
without activating anything (median of 3):

| App | Targets | Nodes | ms |
| --- | --- | --- | --- |
| Finder (list view) | 60: 27 buttons, 32 rows, search | 307 | 21 |
| Keychain Access | 23 | 81 | 15 |
| Preview | 18 | 219 | 13 |
| TextEdit | 1 (the text) | 12 | 4 |
| kitty | 1 (the text) | 7 | 2 |

Finder's name cells (`AXTextField` inside rows) get no hints of their own, as
designed. The Phase 0 walker found 88 targets there, 20 of them those cells.
With Finder's desktop focused there are no targets, and `f` shows "No hints".

## Scrolling moved the pointer

Found in use after Phase 3: `j` in Safari took the pointer from (480, 463) to
(1030, 729), the web area's centre. A listen-only tap showed only the
scroller's phased scroll events and no mouse moves. From the probe (which,
like SpaceHound, has Accessibility access), a phased 10-event stream at the
same point:

| Posted | Pointer moves | Page scrolls |
| --- | --- | --- |
| HID tap | yes | yes |
| Session tap | yes | yes |
| `CGEventPostToPid` | no | no (Safari) |

The same posts from a binary without Accessibility access moved nothing and
scrolled nothing: the window server dropped them, which is easy to mistake
for a pass.

First fix: aim at the pointer when it is over the target, else at the
centre and return the pointer once the scroll stops. In use the trip was
very visible, and the return woke hover effects and tooltips where the
pointer had been.

### Posting to the app instead

With `KN_LOG_SCROLLS=1` the fixture logs what AppKit receives. Events
posted with `CGEventPostToPid` do arrive, but with `windowNumber` 0 and the
location in screen coordinates, so AppKit has no window to give them to
(Phase 0's ❌). An event through the window server carries the window
number in integer field 51 (found by dumping every field), and its
in-window location separately: with only field 51 set, `locationInWindow`
came out as the window's corner. `CGEventSetWindowLocation` (private,
re-exported by CoreGraphics from SkyLight) sets that location. The public
`kCGMouseEventWindowUnderMousePointer` fields (91 and 92) change nothing.

| `post-test` (10 phased events, 80 px) | Pointer moves | Fixture table | Safari | Chrome | Firefox |
| --- | --- | --- | --- | --- | --- |
| `CGEventPostToPid` | no | no | no | no | no |
| + fields 91, 92 | no | | no | no | no |
| + field 51 | no | no (wrong location) | | | |
| + field 51 + `CGEventSetWindowLocation` | **no** | **yes**, same distance as HID | **80 px** | **80 px** | **80 px** |
| HID tap with `CGAssociateMouseAndMouseCursorPosition(false)` | yes | | yes | yes | yes |
| Session tap with fields 91, 92 | yes | | yes | yes | yes |

Fix (§7.2): with the pointer over the target, aim at it through the HID
tap; otherwise post straight to the app with field 51 and the window
location. The pointer-return path stays as the fallback. The `runtime`
check now checks the pointer, including a sample 40 ms into the scroll:

| Check | Fixture | Safari | Chrome | Firefox |
| --- | --- | --- | --- | --- |
| Pointer over the target: `j` scrolls, pointer stays | ✅ | ✅ | ✅ | ✅ |
| Pointer elsewhere: `j` scrolls, pointer never moves (mid-scroll too) | ✅ | ✅ | ✅ | ✅ |
| Held `j` and a `G` burst, pointer elsewhere | ✅ | | | |

"Elsewhere" is beside the window, or the menu bar when the window fills the
screen. While the return path was the only one, a native `G` burst (40
events posted at once) carried the pointer off again after its return,
until the scroller waited for the events to be applied first.

Not yet checked with posting to the app: Electron apps and terminals
(Phase 5, with the rest of their scrolling), and apps that don't use
AppKit's event dispatch.

## Phase 4: Menus and status items

### Spike

The probe's `menus` command (`menu_spike.mm`) opens menus through AX and
reports what it finds:

- `AXPress` on a **menu bar item** returns at once (0.1 ms), as in Phase 0.
  On a **status item** it can block. SpaceHound's own, pressed from the probe,
  returned `kAXErrorCannotComplete` after the full timeout (251 ms at 250 ms,
  61 ms at 60 ms) with its menu open: the app runs the menu before it
  replies.
- Open menus are **not** children of the app. TextEdit's `AXChildren` lists no
  `AXMenu` while its Format menu is open. The menu bar item's child `AXMenu`
  has the items. Focus **doesn't move** into a menu: the system-wide focus
  stays on the window's element (`AXOutline` in TextEdit). So a focus read
  can't tell a menu is open. The window list can: every menu is a window at
  layer 101.
- **Context menus**: `AXShowMenu` opens them in 0.2 ms. TextEdit's
  context-menu window belongs to a **different process** than the app.
- **Finding the menu**: a hit test (`AXUIElementCopyElementAtPosition`) at a
  point inside each menu window returns an `AXMenuItem` whose parent is the
  `AXMenu`, in 0.2–1.1 ms. This held for menu bar menus, submenus, context
  menus (Finder: 35 items) and status-item menus, asked of the system-wide
  element.
- **Status items**: 248 processes, 8 owners, 12 items. Control Center's are
  `AXGroup`s with no actions (they're clicked). The others are
  `AXMenuBarItem`s with `AXPress`. A full scan took 1.1 s, 0.7 s of it 7 WebKit
  content processes timing out at 100 ms. The cache remembers those and skips
  them.
- Without Screen Recording, the window list shows only ~9 windows here, and
  none at the status-item layer (25). So status items are found through AX
  only.
- **Page URL**: when the page has focus, the focused element is the
  `AXWebArea` itself in Safari, Chrome and Firefox, and `AXURL` is set
  (0.1 ms). Only Chrome also sets the window's `AXDocument`.

### Live checks

The fixture now has an Actions menu (a disabled item, a separator, and a More
submenu), a pop-up button and a status item. Menu items report what was
chosen in the window title, which the check reads.

| Check | Result |
| --- | --- |
| `f` from the table | 36 labels in 21 ms, including the menu bar and status items |
| Actions' label | menu opens, hints follow: 3 labels (disabled item and separator skipped) |
| More's label | submenu opens, hints follow on both menus: 5 labels |
| Deep's label | chosen; menus close |
| Menu mode: `j j` Return / `j j k` Return | Second / First |
| Menu mode: `j j j l j` Return | Deeper (↓ skips the disabled item and the separator) |
| Menu mode: held `j` (one autorepeat) | moves twice |
| Menu mode: `d`, `Esc` | pass (type-select; `Esc` closes the menu) |
| Menu mode: `f` | hints the menu (3), no label using `h`/`j`/`k`/`l` |
| Hints on a menu: `j j` | the highlight moves; the labels stay |
| Hints on a menu: Return / `Esc` | passes: chooses Second / closes the menu; hint mode ends |
| Hints on a menu: `j j j l` | the submenu opens and both menus are hinted anew (5); a label still chooses |
| Context menu (the text field's): `j`, `f` | ↓; 15 labels |
| Pop-up button's label | its menu opens, 3 labels follow; Three chosen |
| Status item's label | its menu opens (60 ms press timeout), 2 labels follow; item chosen |

117 checks pass. The same five fail only because a running SpaceHound sat
behind the probe's tap (§Phase 3). In the browser check, a URL rule for the
fixture page matched in all three browsers: the probe's focus read logged
`rule=user url=1` in 1.3–1.6 ms. A rule for another page left `j` bound. The
"j passes" check fails for the same reason as those five.

### Native apps

The `collect` command now includes the menu bar and the cached status items
(median of 3; 8 menu bar items and 11 status items in each):

| App | Targets | ms |
| --- | --- | --- |
| Finder | 46 (27 in the window) | 15–34 |
| TextEdit | 45 (26 in the window) | 15–37 |
| TextEdit, Format menu open | 2 (its enabled items only) | 3–8 |
| Finder, View menu open | 16 | 3–5 |

Synthetic hovering didn't bring up a tooltip, so whether tooltips sit at the
menu level wasn't settled. It no longer matters: a window there counts as a
menu only when it holds an `AXMenu`.

### Electron apps before their first hint

Obsidian did nothing at all, not even in reading mode. A freshly launched
Electron app reports no focused element (`kAXErrorNoValue`) even while it's in
front, until a client sets `AXManualAccessibility`. Phase 3 set it only when
collecting hints, and `f` passed through like every other key on an unknown
focus. The probe's `electron` command checks the fix. With the runtime
running, it brings a freshly launched app forward and presses no keys:

| balenaEtcher, freshly launched | Focus |
| --- | --- |
| Brought forward, no runtime | none, still after 8 s |
| Brought forward with the runtime | `AXWebArea`: switched on from the activation notification |

The first attempt used AX's focused application inside the notification
handler. That still named the previous app (TextEdit), so the handler now
takes the pid of the new frontmost app from `NSWorkspace`. ArchiveWeb.page
was tried first and dropped: it didn't come forward reliably.

## Still to verify (moved into later phases)

| Item | Phase |
| --- | --- |
| Fast swipe on the input-thread tap (needs a real trackpad). Hotkey matching there is verified by the keynav hotkeys | 5 |
| System-wide focus in Raycast and the Save panel (Spotlight passes) | 5 |
| Non-US and non-Latin layouts through `CGEventKeyboardGetUnicodeString` (needs another input source selected) | 5 |
| Scrolling in Electron (Obsidian, VS Code) and terminals at the window or web-area centre, with the real app | 5 |
| SpaceHound's own non-activating panels with key focus (the system-wide read itself may run in-process). The hint overlay never takes key focus | 5 |
| A nested scroll box under the target's centre takes the scroll (Chrome, Phase 0); pick another point | 6 |
| Hints in Electron with the real app; Obsidian's focusable `AXGroup`s as targets (visual check); Obsidian after a restart picks up its tree on activation | 5 |
| Real heavy sites (the fixture is synthetic); hints across multiple displays | 5 |
| Firefox `tabindex` elements and `contenteditable` regions (not in its predicate results) | 6 |
| Overlays on status-item and pop-up button menus, on screen with the dev app (the checks used the recording presenter) | 5 |
| Status items behind the notch or hidden by a menu bar manager: no hint, by design; check the real menu bar | 5 |
