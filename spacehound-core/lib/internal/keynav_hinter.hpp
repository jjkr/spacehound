// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

// Link hints at runtime, accessibility side: collecting the targets in the
// focused window and activating the chosen one. Everything here makes
// blocking AX calls and runs on the keyboard-navigation AX queue only. See
// docs/keyboard-navigation.md §6.

#pragma once

#include <ApplicationServices/ApplicationServices.h>
#include <sys/types.h>

#include <cstddef>
#include <unordered_set>
#include <vector>

#include <spacehound/ax.hpp>
#include <spacehound/cg.hpp>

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
};

struct collect_options final {
  bool chromium_accessibility = true;
};

struct collect_result final {
  pid_t pid = 0;
  CGRect window = CGRectNull;     // the focused window's visible frame
  std::vector<hint_target> targets;  // in reading order
  std::size_t nodes = 0;
  std::size_t web_results = 0;
  bool used_search_predicate = false;
  bool capped = false;
};

// Remembers which apps had AXManualAccessibility switched on (AX queue only).
struct collector_state final {
  ax::ui_element system_wide = ax::ui_element::create_system_wide();
  std::unordered_set<pid_t> manual_accessibility_tried;
};

// The targets in the focused app's focused window. Empty for SpaceHound's own
// windows. Bounded by an overall deadline and a target cap.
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
