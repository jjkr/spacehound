# SpaceHound Settings JSON Schema

## Purpose

This document defines the canonical shared `settings.json` contract for SpaceHound.

It should be treated as the target schema for:

- `~/work/spacehound` as the GUI/editor and primary writer
- `~/work/spacehound-core` as the daemon/runtime reader

## Naming Convention

The canonical config format uses `camelCase` for config fields:

- top-level fields use `camelCase`
- nested object fields use `camelCase`
- hotkey action ids remain stable string identifiers and currently use `snake_case`

This keeps the JSON config aligned with common JSON conventions and with the current app structure, while avoiding a disruptive rename of the existing hotkey action ids.

## Current Implementation Note

The current AppKit menu bar app writes this file through `SHSettingsStore`, and
the in-process C++ runtime reads it through `spacehound::settings`. Both sides
use `camelCase` for the top-level fields documented here.

## File Location

The settings file path remains:

- `~/Library/Application Support/SpaceHound/settings.json`

The runtime also keeps compatibility with older XDG-style config locations when
it is launched outside the app.

## Format Summary

- encoding: UTF-8 JSON object
- current schema version string: `"1.0"`
- canonical field style: `camelCase`

## Top-Level Shape

```json
{
  "version": "1.0",
  "workspaceWrap": false,
  "displayWrap": false,
  "trayScroll": true,
  "trayScrollInverted": false,
  "hotkeys": {
    "switch_space_left": {
      "key": "a",
      "modifiers": ["option"],
      "enabled": true
    }
  },
  "fastSwipe": true,
  "workspaceTargetsFocusedDisplay": true,
  "moveCursorToTargetDisplay": true,
  "keyboardNavigation": {
    "enabled": false
  }
}
```

## Field Definitions

### `version`

- type: string
- required: yes
- current value: `"1.0"`

Writers should always emit the current schema version. Readers should reject unsupported major versions and may apply compatibility handling for older known versions.

### `workspaceWrap`

- type: boolean
- required: yes
- default when generating a fresh file: `false`

Controls whether workspace navigation wraps from first to last or last to first.

### `displayWrap`

- type: boolean
- required: yes
- default when generating a fresh file: `false`

Controls whether display navigation wraps across the left/right edge.

### `trayScroll`

- type: boolean
- required: yes
- default when generating a fresh file: `true`

Controls whether scrolling over the tray icon switches workspaces.

### `trayScrollInverted`

- type: boolean
- required: yes
- default when generating a fresh file: `false`

Controls tray-scroll direction inversion.

### `hotkeys`

- type: object
- required: yes
- value type: `hotkeySetting | null`

Maps stable action ids to either:

- a hotkey binding object
- `null`, meaning the action is unbound/disabled

Writers should emit the complete set of known action ids. Readers should tolerate unknown ids and missing ids.

### `fastSwipe`

- type: boolean
- required: yes
- default when generating a fresh file: `true`

Controls fast gesture activation for swipe-based actions.

### `workspaceTargetsFocusedDisplay`

- type: boolean
- required: no (readers default to `true` when absent)
- default when generating a fresh file: `true`

Controls which display a workspace switch (`switch_space_*`) targets when
displays have separate Spaces. When `true`, the Space changes on the display
that owns the focused window; the synthetic gesture is reported at that display
so the cursor is never moved. When `false`, the Space changes on whichever
display the cursor is currently on. Wrapping and numbered targets are computed
against the chosen display either way. The setting has no effect when displays
share a single set of Spaces.

### `moveCursorToTargetDisplay`

- type: boolean
- required: no (readers default to `true` when absent)
- default when generating a fresh file: `true`

Controls whether a display switch (`switch_display_*`) moves the cursor onto the
destination display. When `true`, the cursor is warped to the top centre of the
target display before it is activated. When `false`, the cursor is left where it
is and the target display is activated by focusing its frontmost window. If the
target display has no windows, it is activated with a synthetic click on the
centre of its menu bar; the cursor is warped there and back within a few
milliseconds, below a single frame, so it does not visibly move.

### `keyboardNavigation`

- type: object
- required: no (readers use the defaults below when absent)

Settings for Keyboard Navigation (Vimium-style keys across macOS; see
`docs/keyboard-navigation.md` at the repository root). Unlike the rest of the
document, this object is read leniently: a missing or invalid field takes its
default, an invalid binding list keeps the action's default, and an invalid app
rule is dropped. Only a `keyboardNavigation` value that is not an object makes
the document invalid.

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

| Field | Type | Default | Notes |
| --- | --- | --- | --- |
| `enabled` | boolean | `false` | Master switch; the Keyboard Navigation hotkeys are only active while it is `true`. The menu bar's Keyboard Navigation item writes it. A missing value means `false`, so an existing settings file keeps the feature off; the file SpaceHound creates on a new install sets it to `true` |
| `hintCharacters` | string | `"sadfjklewcmpgh"` | At least two unique, printable, non-space characters, no uppercase ASCII |
| `scrollStep` | number | `60` | Points per `j`/`k` step; clamped to 10–400 |
| `smoothScroll` | boolean | `true` | |
| `newTabInBackground` | boolean | `true` | `O` opens links with ⌘-click (`true`) or ⌘⇧-click (`false`) |
| `restoreCursorAfterClick` | boolean | `true` | |
| `uncertainFocus` | string | `"passthrough"` | `"passthrough"` or `"normal"`: what keys do when the focused element cannot be read |
| `enableChromiumAccessibility` | boolean | `true` | Sets `AXManualAccessibility` on Chromium and Electron apps, and `AXEnhancedUserInterface` on Chromium browsers that refuse it (Chrome) until SpaceHound stops or this is turned off |
| `bindings` | object | as above | Action id to a list of key sequences. A sequence is one or two printable characters, as typed in the current keyboard layout (`"G"` means Shift-G). An empty list unbinds the action. Missing actions keep their defaults; unknown ids are preserved and ignored. A sequence that repeats another or is a prefix of another (`g` with `gg`) is ignored at runtime |
| `appRules` | array | `[]` | User rules, checked before the built-in ones (terminals, editors, remote desktops). See below |

An app rule:

| Field | Type | Required | Notes |
| --- | --- | --- | --- |
| `match` | string | yes | A bundle id, or a prefix ending in `*` (`"com.jetbrains.*"`). Case-insensitive |
| `mode` | string | no (`"enabled"`) | `"enabled"` or `"passthrough"` |
| `urlPattern` | string | no | A glob (`*`, `?`) over the page URL in browsers. A rule with a matching URL pattern wins over one without |
| `passKeys` | string | no | Characters that reach the app even in normal mode |

## `hotkeySetting`

```json
{
  "key": "a",
  "modifiers": ["option"],
  "enabled": true
}
```

### Fields

#### `key`

- type: string
- required: yes

Accepted values in the current implementation:

- single letters: `"a"` through `"z"` or uppercase equivalents
- single digits: `"0"` through `"9"`
- special keys:
  - `"escape"` or `"esc"`
  - `"return"` or `"enter"`
  - `"space"`
  - `"tab"`
  - `"delete"` or `"backspace"`
  - `"left"` or `"arrowleft"`
  - `"right"` or `"arrowright"`
  - `"up"` or `"arrowup"`
  - `"down"` or `"arrowdown"`
  - `"["` or `"leftbracket"`
  - `"]"` or `"rightbracket"`
  - `"-"` or `"minus"`
  - `"="` or `"equal"`

For compatibility, writers should prefer the canonical forms already used in defaults:

- lowercase letters and digits
- `"Tab"` for tab

#### `modifiers`

- type: array of strings
- required: yes
- items may appear in any order

Accepted modifier strings in the current implementation:

- `"ctrl"`
- `"option"`
- `"alt"`
- `"cmd"`
- `"command"`
- `"meta"`
- `"shift"`

Recommended canonical output values:

- `"ctrl"`
- `"option"`
- `"cmd"`
- `"shift"`

#### `enabled`

- type: boolean
- required: yes

If `false`, the binding must be treated as disabled even if `key` and `modifiers` are present.

## Known Hotkey Action IDs

These are the stable v1 action ids.

### Workspace navigation

- `switch_space_left`
- `switch_space_right`
- `switch_space_1`
- `switch_space_2`
- `switch_space_3`
- `switch_space_4`
- `switch_space_5`
- `switch_space_6`
- `switch_space_7`
- `switch_space_8`
- `switch_space_9`
- `switch_space_10`

### Display navigation

- `switch_display_left`
- `switch_display_right`
- `switch_display_1`
- `switch_display_2`
- `switch_display_3`
- `switch_display_4`
- `switch_display_5`
- `switch_display_6`
- `switch_display_7`
- `switch_display_8`
- `switch_display_9`
- `switch_display_10`

### Window focus

- `window_focus_next`
- `window_focus_prev`

### System actions

- `mission_control_toggle`
- `expose_toggle`

### Keyboard navigation

- `keynav_leave_insert`: leave insert mode, and move focus out of the focused text field, so
  normal-mode keys work again (either or both)
- `keynav_scroll_down`, `keynav_scroll_up`: scroll in any app, including terminals and other
  passthrough apps and while typing in a text field; hold to scroll continuously
- `keynav_hints`, `keynav_hints_new_tab`: show link hints in any app and mode (as `o` and `O`
  do in normal mode)

## Default Values

The canonical default document is:

```json
{
  "version": "1.0",
  "workspaceWrap": false,
  "displayWrap": false,
  "trayScroll": true,
  "trayScrollInverted": false,
  "hotkeys": {
    "switch_space_left": { "key": "a", "modifiers": ["option"], "enabled": true },
    "switch_space_right": { "key": "d", "modifiers": ["option"], "enabled": true },
    "switch_space_1": { "key": "1", "modifiers": ["option"], "enabled": true },
    "switch_space_2": { "key": "2", "modifiers": ["option"], "enabled": true },
    "switch_space_3": { "key": "3", "modifiers": ["option"], "enabled": true },
    "switch_space_4": { "key": "4", "modifiers": ["option"], "enabled": true },
    "switch_space_5": { "key": "5", "modifiers": ["option"], "enabled": true },
    "switch_space_6": { "key": "6", "modifiers": ["option"], "enabled": true },
    "switch_space_7": { "key": "7", "modifiers": ["option"], "enabled": true },
    "switch_space_8": { "key": "8", "modifiers": ["option"], "enabled": true },
    "switch_space_9": { "key": "9", "modifiers": ["option"], "enabled": true },
    "switch_space_10": { "key": "0", "modifiers": ["option"], "enabled": true },
    "switch_display_left": { "key": "a", "modifiers": ["option", "ctrl"], "enabled": true },
    "switch_display_right": { "key": "d", "modifiers": ["option", "ctrl"], "enabled": true },
    "switch_display_1": { "key": "1", "modifiers": ["option", "ctrl"], "enabled": true },
    "switch_display_2": { "key": "2", "modifiers": ["option", "ctrl"], "enabled": true },
    "switch_display_3": { "key": "3", "modifiers": ["option", "ctrl"], "enabled": true },
    "switch_display_4": { "key": "4", "modifiers": ["option", "ctrl"], "enabled": true },
    "switch_display_5": { "key": "5", "modifiers": ["option", "ctrl"], "enabled": true },
    "switch_display_6": { "key": "6", "modifiers": ["option", "ctrl"], "enabled": true },
    "switch_display_7": { "key": "7", "modifiers": ["option", "ctrl"], "enabled": true },
    "switch_display_8": { "key": "8", "modifiers": ["option", "ctrl"], "enabled": true },
    "switch_display_9": { "key": "9", "modifiers": ["option", "ctrl"], "enabled": true },
    "switch_display_10": { "key": "0", "modifiers": ["option", "ctrl"], "enabled": true },
    "window_focus_next": { "key": "Tab", "modifiers": ["option"], "enabled": true },
    "window_focus_prev": { "key": "Tab", "modifiers": ["option", "shift"], "enabled": true },
    "mission_control_toggle": { "key": "w", "modifiers": ["option"], "enabled": true },
    "expose_toggle": { "key": "s", "modifiers": ["option"], "enabled": true },
    "keynav_leave_insert": { "key": "]", "modifiers": ["option"], "enabled": true },
    "keynav_scroll_down": { "key": "j", "modifiers": ["option"], "enabled": true },
    "keynav_scroll_up": { "key": "k", "modifiers": ["option"], "enabled": true },
    "keynav_hints": { "key": "f", "modifiers": ["option"], "enabled": true },
    "keynav_hints_new_tab": { "key": "f", "modifiers": ["option", "shift"], "enabled": true }
  },
  "fastSwipe": true,
  "workspaceTargetsFocusedDisplay": true,
  "moveCursorToTargetDisplay": true,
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
    "appRules": []
  }
}
```

## Disabled Action Semantics

An action may be disabled in either of these forms:

### `null`

```json
{
  "hotkeys": {
    "mission_control_toggle": null
  }
}
```

### `enabled: false`

```json
{
  "hotkeys": {
    "mission_control_toggle": {
      "key": "w",
      "modifiers": ["option"],
      "enabled": false
    }
  }
}
```

Both should be treated as disabled by readers. Writers should prefer one representation consistently. The simpler representation is `null`.

## Compatibility Rules

### Recommended reader behavior

Readers should behave like this:

- unknown top-level fields are ignored
- the retired `telemetryEnabled` top-level field is ignored for compatibility
  with existing settings files and should be removed by writers
- unknown fields inside hotkey objects are ignored
- unknown hotkey action ids are preserved or ignored safely
- missing known hotkey action ids are backfilled with defaults where appropriate
- one invalid hotkey binding should not invalidate the entire file if the rest of the config is usable

## Normative Validation Rules

Readers should enforce at least these rules:

- top-level value must be an object
- `version` must be a string
- `workspaceWrap`, `displayWrap`, `trayScroll`, `trayScrollInverted`, `fastSwipe`, `workspaceTargetsFocusedDisplay`, and `moveCursorToTargetDisplay` must be booleans
- `hotkeys` must be an object
- each `hotkeys` value must be either `null` or a valid `hotkeySetting`
- `hotkeySetting.key` must be a non-empty string
- `hotkeySetting.modifiers` must be an array of strings
- `hotkeySetting.enabled` must be a boolean
- `keyboardNavigation`, when present, must be an object (its fields are read leniently, see above)

Readers may be stricter for runtime use by rejecting unsupported key names or modifier names.

## JSON Schema Draft

This is a practical draft schema for validation tooling. It encodes the canonical `camelCase` form.

```json
{
  "$schema": "https://json-schema.org/draft/2020-12/schema",
  "$id": "https://spacehound.app/schemas/settings-1.0.json",
  "title": "SpaceHound Settings",
  "type": "object",
  "required": [
    "version",
    "workspaceWrap",
    "displayWrap",
    "trayScroll",
    "trayScrollInverted",
    "hotkeys",
    "fastSwipe"
  ],
  "properties": {
    "version": {
      "type": "string",
      "const": "1.0"
    },
    "workspaceWrap": { "type": "boolean" },
    "displayWrap": { "type": "boolean" },
    "trayScroll": { "type": "boolean" },
    "trayScrollInverted": { "type": "boolean" },
    "fastSwipe": { "type": "boolean" },
    "workspaceTargetsFocusedDisplay": { "type": "boolean" },
    "moveCursorToTargetDisplay": { "type": "boolean" },
    "keyboardNavigation": {
      "type": "object",
      "properties": {
        "enabled": { "type": "boolean" },
        "hintCharacters": { "type": "string", "minLength": 2 },
        "scrollStep": { "type": "number", "minimum": 10, "maximum": 400 },
        "smoothScroll": { "type": "boolean" },
        "newTabInBackground": { "type": "boolean" },
        "restoreCursorAfterClick": { "type": "boolean" },
        "uncertainFocus": { "enum": ["passthrough", "normal"] },
        "enableChromiumAccessibility": { "type": "boolean" },
        "bindings": {
          "type": "object",
          "additionalProperties": {
            "type": "array",
            "items": { "type": "string", "minLength": 1 }
          }
        },
        "appRules": {
          "type": "array",
          "items": {
            "type": "object",
            "required": ["match"],
            "properties": {
              "match": { "type": "string", "minLength": 1 },
              "mode": { "enum": ["enabled", "passthrough"] },
              "urlPattern": { "type": "string" },
              "passKeys": { "type": "string" }
            },
            "additionalProperties": true
          }
        }
      },
      "additionalProperties": true
    },
    "hotkeys": {
      "type": "object",
      "additionalProperties": {
        "anyOf": [
          { "type": "null" },
          {
            "type": "object",
            "required": ["key", "modifiers", "enabled"],
            "properties": {
              "key": { "type": "string", "minLength": 1 },
              "modifiers": {
                "type": "array",
                "items": { "type": "string" }
              },
              "enabled": { "type": "boolean" }
            },
            "additionalProperties": true
          }
        ]
      }
    }
  },
  "additionalProperties": true
}
```

## Recommendations For Writers

- always emit the complete document, not sparse patches
- emit canonical `camelCase` field names
- prefer canonical modifier names: `ctrl`, `option`, `cmd`, `shift`
- prefer `null` instead of `enabled: false` if you want a single canonical disabled representation
- write atomically using temp-file plus rename

## Recommendations For Readers

- tolerate unknown fields unless the schema version changes incompatibly
- tolerate unknown hotkey action ids so forward-compatible config files do not break older builds
- log invalid bindings clearly and continue when possible rather than failing the whole config for one bad hotkey
