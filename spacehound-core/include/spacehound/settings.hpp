// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#pragma once

#include <expected>
#include <filesystem>
#include <map>
#include <optional>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

namespace spacehound::settings {

struct hotkey_setting final {
  std::string key;
  std::vector<std::string> modifiers;
  bool enabled = false;

  [[nodiscard]] auto operator==(const hotkey_setting &) const -> bool = default;
};

using hotkey_map = std::unordered_map<std::string, std::optional<hotkey_setting>>;

/// What an app rule does to Keyboard Navigation in the apps it matches.
enum class keynav_rule_mode {
  enabled,
  passthrough,
};

/// What Keyboard Navigation does when it cannot tell what has focus.
enum class keynav_uncertain_focus {
  passthrough,
  normal,
};

/// One user entry of `keyboardNavigation.appRules`.
struct keynav_app_rule final {
  /// Bundle id, or a prefix ending in `*`.
  std::string match;
  /// Optional glob over the page URL in browsers; empty for none.
  std::string url_pattern;
  keynav_rule_mode mode = keynav_rule_mode::enabled;
  /// Keys (UTF-8) that pass through to the app even in normal mode.
  std::string pass_keys;

  [[nodiscard]] auto operator==(const keynav_app_rule &) const -> bool = default;
};

/// Action id to key sequences (UTF-8). Every known action is present after
/// loading; an empty list unbinds it.
using keynav_binding_map = std::map<std::string, std::vector<std::string>>;

inline constexpr std::string_view default_hint_characters = "sadfjklewcmpgh";
inline constexpr int default_scroll_step = 60;
inline constexpr int min_scroll_step = 10;
inline constexpr int max_scroll_step = 400;

/// The `keyboardNavigation` object. A field that is missing or invalid takes
/// its default, so a mistake here never stops the rest of the settings from
/// loading.
struct keynav_settings final {
  bool enabled = false;
  std::string hint_characters{default_hint_characters};
  int scroll_step = default_scroll_step;
  bool smooth_scroll = true;
  bool new_tab_in_background = true;
  bool restore_cursor_after_click = true;
  keynav_uncertain_focus uncertain_focus = keynav_uncertain_focus::passthrough;
  bool enable_chromium_accessibility = true;
  keynav_binding_map bindings;
  std::vector<keynav_app_rule> app_rules;

  [[nodiscard]] auto operator==(const keynav_settings &) const -> bool = default;
};

/// The settings a missing `keyboardNavigation` object stands for.
[[nodiscard]] auto default_keynav_settings() -> keynav_settings;

/// Whether `hintCharacters` would be accepted: at least two unique printable,
/// non-space characters, none of them uppercase ASCII.
[[nodiscard]] auto is_valid_hint_characters(std::string_view text) -> bool;

struct document final {
  std::string version;
  bool workspace_wrap = false;
  bool display_wrap = false;
  bool tray_scroll = true;
  bool tray_scroll_inverted = false;
  hotkey_map hotkeys;
  bool fast_swipe = true;
  bool workspace_targets_focused_display = true;
  bool move_cursor_to_target_display = true;
  keynav_settings keyboard_navigation = default_keynav_settings();

  [[nodiscard]] auto operator==(const document &) const -> bool = default;
};

enum class error_code {
  file_not_found,
  io_error,
  invalid_json,
  invalid_schema,
  unsupported_version,
};

struct error final {
  error_code code = error_code::io_error;
  std::string message;
  std::filesystem::path path;

  [[nodiscard]] auto operator==(const error &) const -> bool = default;
};

[[nodiscard]] auto load(const std::filesystem::path &path)
    -> std::expected<document, error>;

[[nodiscard]] auto default_path()
    -> std::expected<std::filesystem::path, error>;

}  // namespace spacehound::settings
