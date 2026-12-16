// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

// Link hints at runtime, accessibility side: collecting the targets in the
// focused window and activating the chosen one. Everything here makes
// blocking AX calls and runs on the keyboard-navigation AX queue only. See
// docs/keyboard-navigation.md §6.

#pragma once

#include <ApplicationServices/ApplicationServices.h>
#include <sys/types.h>

#include <chrono>
#include <cstddef>
#include <memory>
#include <optional>
#include <unordered_set>
#include <vector>

#include <spacehound/ax.hpp>
#include <spacehound/cg.hpp>

#include "keynav_status_items.hpp"

namespace spacehound::keynav {

enum class target_kind {
  press,       // AXPress, else a click
  link,        // AXPress (⌘-click for a new tab), else a click
  text_input,  // focus it, else a click
  select,      // AXSelected (rows, list items), else a click
};

struct hint_target final {
  ax::ui_element element;
  CGRect frame{};  // the visible part, global top-left-origin coordinates
  target_kind kind = target_kind::press;
  bool web = false;  // found in web content (by the search predicate)
  // Opens a menu (a menu bar item, a status item, a pop-up or menu button,
  // a submenu): hints follow on the menu.
  bool opens_menu = false;
  // A menu bar item, status item or menu item: AXPress can block while the
  // app runs its menu, so a timeout means pressed, never a click.
  bool in_menu = false;
};

struct collect_options final {
  bool chromium_accessibility = true;
  // Menu bar extras to hint along with the focused window (null: none).
  std::shared_ptr<const status_item_list> status_items;
};

struct collect_result final {
  pid_t pid = 0;
  CGRect window = CGRectNull;     // the focused window's visible frame
  std::vector<hint_target> targets;  // in reading order
  std::size_t nodes = 0;
  std::size_t web_results = 0;
  bool used_search_predicate = false;
  bool capped = false;
  // Hinting open menus (only them: nothing else takes a click while a menu
  // is open). Otherwise the window, the menu bar and the status items.
  bool menus = false;
  std::size_t menu_bar_items = 0;
  std::size_t status_items = 0;
};

// AX queue only.
struct collector_state final {
  ax::ui_element system_wide = ax::ui_element::create_system_wide();
};

// Chromium and Electron apps build their accessibility tree only once a
// client sets AXManualAccessibility; until then a focus read finds nothing
// and every key passes. Asks each app once (other apps refuse at once, in
// ~0.1 ms); returns when the app accepted, so a caller can wait out the rest
// of the time the tree takes to build. A Chromium browser that refuses it
// (Chrome) gets AXEnhancedUserInterface instead, which stays on until
// release_enhanced_accessibility(). Any thread; the call blocks on the app.
[[nodiscard]] auto enable_manual_accessibility(pid_t pid) -> std::optional<std::chrono::steady_clock::time_point>;

// Clears AXEnhancedUserInterface wherever enable_manual_accessibility set it
// (it can slow other tools' window moves), and forgets those apps so they
// are asked again. Any thread.
void release_enhanced_accessibility();

// The items of the open menus, if any; otherwise the targets in the focused
// app's focused window, its menu bar, and the status items. Empty for
// SpaceHound's own windows. Bounded by an overall deadline and a target cap.
[[nodiscard]] auto collect_hints(collector_state &state, const collect_options &options) -> collect_result;

struct activate_options final {
  bool new_tab = false;
  bool new_tab_in_background = true;
  bool restore_cursor = true;
};

enum class activation {
  pressed,
  focused,
  selected,
  clicked,
  failed,
};

[[nodiscard]] auto activation_name(activation value) -> const char *;

[[nodiscard]] auto activate_hint(collector_state &state,
                                 const hint_target &target,
                                 const activate_options &options,
                                 cg::event_source_view source) -> activation;

}  // namespace spacehound::keynav
