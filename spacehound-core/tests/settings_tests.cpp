// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#include <gtest/gtest.h>

#include <cstdlib>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

#include <spacehound/settings.hpp>

namespace {

namespace fs = std::filesystem;
namespace settings = spacehound::settings;

std::mutex env_lock;

class scoped_env_var final {
 public:
  scoped_env_var(const char *name, const std::optional<std::string> &value)
      : name_(name), old_value_(read(name)) {
    if (value.has_value()) {
      if (setenv(name_, value->c_str(), 1) != 0) {
        std::abort();
      }
    } else if (unsetenv(name_) != 0) {
      std::abort();
    }
  }

  ~scoped_env_var() {
    if (old_value_.has_value()) {
      if (setenv(name_, old_value_->c_str(), 1) != 0) {
        std::abort();
      }
    } else if (unsetenv(name_) != 0) {
      std::abort();
    }
  }

  scoped_env_var(const scoped_env_var &) = delete;
  auto operator=(const scoped_env_var &) -> scoped_env_var & = delete;

 private:
  static auto read(const char *name) -> std::optional<std::string> {
    const char *value = std::getenv(name);
    if (value == nullptr) {
      return std::nullopt;
    }

    return std::string{value};
  }

  const char *name_;
  std::optional<std::string> old_value_;
};

auto make_temp_dir() -> fs::path {
  static std::uint64_t counter = 0;

  const auto path = fs::temp_directory_path() /
                    ("spacehound-settings-tests-" + std::to_string(++counter));
  fs::remove_all(path);
  fs::create_directories(path);
  return path;
}

void write_file(const fs::path &path, std::string_view contents) {
  fs::create_directories(path.parent_path());
  std::ofstream output(path, std::ios::binary);
  ASSERT_TRUE(output.is_open());
  output << contents;
  ASSERT_TRUE(output.good());
}

TEST(settings_tests, loads_document_with_legacy_telemetry_field) {
  const auto temp_dir = make_temp_dir();
  const auto path = temp_dir / "settings.json";
  write_file(
      path,
      R"json({
        "version": "1.0",
        "workspaceWrap": true,
        "displayWrap": false,
        "trayScroll": false,
        "trayScrollInverted": true,
        "hotkeys": {
          "switch_space_left": { "key": "h", "modifiers": ["option"], "enabled": true },
          "custom_action": { "key": "x", "modifiers": ["cmd", "shift"], "enabled": false }
        },
        "fastSwipe": false,
        "workspaceTargetsFocusedDisplay": false,
        "moveCursorToTargetDisplay": false,
        "telemetryEnabled": false
      })json");

  const auto loaded = settings::load(path);
  ASSERT_TRUE(loaded.has_value()) << loaded.error().message;

  EXPECT_EQ(loaded->version, "1.0");
  EXPECT_TRUE(loaded->workspace_wrap);
  EXPECT_FALSE(loaded->display_wrap);
  EXPECT_FALSE(loaded->tray_scroll);
  EXPECT_TRUE(loaded->tray_scroll_inverted);
  EXPECT_FALSE(loaded->fast_swipe);
  EXPECT_FALSE(loaded->workspace_targets_focused_display);
  EXPECT_FALSE(loaded->move_cursor_to_target_display);
  ASSERT_TRUE(loaded->hotkeys.contains("switch_space_left"));
  ASSERT_TRUE(loaded->hotkeys.at("switch_space_left").has_value());
  EXPECT_EQ(loaded->hotkeys.at("switch_space_left")->key, "h");
  EXPECT_EQ(
      loaded->hotkeys.at("switch_space_left")->modifiers,
      std::vector<std::string>({"option"}));
  ASSERT_TRUE(loaded->hotkeys.contains("custom_action"));
  ASSERT_TRUE(loaded->hotkeys.at("custom_action").has_value());
  EXPECT_FALSE(loaded->hotkeys.at("custom_action")->enabled);
}

TEST(settings_tests, missing_file_returns_file_not_found_error) {
  const auto temp_dir = make_temp_dir();
  const auto missing_path = temp_dir / "missing.json";

  const auto loaded = settings::load(missing_path);
  ASSERT_FALSE(loaded.has_value());
  EXPECT_EQ(loaded.error().code, settings::error_code::file_not_found);
  EXPECT_EQ(loaded.error().path, missing_path);
}

TEST(settings_tests, invalid_json_returns_error) {
  const auto temp_dir = make_temp_dir();
  const auto path = temp_dir / "settings.json";
  write_file(path, "{ this is not valid json");

  const auto loaded = settings::load(path);
  ASSERT_FALSE(loaded.has_value());
  EXPECT_EQ(loaded.error().code, settings::error_code::invalid_json);
}

TEST(settings_tests, invalid_schema_returns_error) {
  const auto temp_dir = make_temp_dir();
  const auto path = temp_dir / "settings.json";
  write_file(
      path,
      R"json({
        "version": "1.0",
        "workspaceWrap": "true",
        "displayWrap": false,
        "hotkeys": {}
      })json");

  const auto loaded = settings::load(path);
  ASSERT_FALSE(loaded.has_value());
  EXPECT_EQ(loaded.error().code, settings::error_code::invalid_schema);
}

TEST(settings_tests, unsupported_version_returns_error) {
  const auto temp_dir = make_temp_dir();
  const auto path = temp_dir / "settings.json";
  write_file(
      path,
      R"json({
        "version": "2.0",
        "workspaceWrap": false,
        "displayWrap": false,
        "hotkeys": {}
      })json");

  const auto loaded = settings::load(path);
  ASSERT_FALSE(loaded.has_value());
  EXPECT_EQ(loaded.error().code, settings::error_code::unsupported_version);
}

TEST(settings_tests, missing_optional_booleans_use_compatibility_defaults) {
  const auto temp_dir = make_temp_dir();
  const auto path = temp_dir / "settings.json";
  write_file(
      path,
      R"json({
        "version": "1.0",
        "workspaceWrap": false,
        "displayWrap": true,
        "hotkeys": {}
      })json");

  const auto loaded = settings::load(path);
  ASSERT_TRUE(loaded.has_value()) << loaded.error().message;
  EXPECT_TRUE(loaded->tray_scroll);
  EXPECT_FALSE(loaded->tray_scroll_inverted);
  EXPECT_TRUE(loaded->fast_swipe);
  EXPECT_TRUE(loaded->workspace_targets_focused_display);
  EXPECT_TRUE(loaded->move_cursor_to_target_display);
}

// An existing settings file that predates Keyboard Navigation, or that sets
// other fields of it, keeps the feature off: only new installs, whose file
// the app writes with "enabled": true, start with it on.
TEST(settings_tests, keyboard_navigation_is_off_unless_enabled) {
  const auto temp_dir = make_temp_dir();
  const auto path = temp_dir / "settings.json";
  write_file(path, R"json({
        "version": "1.0",
        "workspaceWrap": false,
        "displayWrap": true,
        "hotkeys": {},
        "keyboardNavigation": {"hintCharacters": "asdf"}
      })json");
  const auto loaded = settings::load(path);
  ASSERT_TRUE(loaded.has_value()) << loaded.error().message;
  EXPECT_FALSE(loaded->keyboard_navigation.enabled);
  EXPECT_EQ(loaded->keyboard_navigation.hint_characters, "asdf");
}

TEST(settings_tests, retired_keynav_hotkeys_are_dropped) {
  const auto temp_dir = make_temp_dir();
  const auto path = temp_dir / "settings.json";
  write_file(path, R"json({
        "version": "1.0",
        "workspaceWrap": false,
        "displayWrap": true,
        "hotkeys": {
          "keynav_toggle": { "key": "v", "modifiers": ["option"], "enabled": true },
          "keynav_exit_text_field": { "key": "escape", "modifiers": ["option"], "enabled": false }
        }
      })json");
  const auto loaded = settings::load(path);
  ASSERT_TRUE(loaded.has_value()) << loaded.error().message;
  EXPECT_FALSE(loaded->hotkeys.contains("keynav_toggle"));
  EXPECT_FALSE(loaded->hotkeys.contains("keynav_exit_text_field"));
  // Its replacement gets its default.
  ASSERT_TRUE(loaded->hotkeys.at("keynav_leave_insert").has_value());
  EXPECT_EQ(loaded->hotkeys.at("keynav_leave_insert")->key, "]");
  EXPECT_EQ(loaded->hotkeys.at("keynav_leave_insert")->modifiers, std::vector<std::string>{"option"});
  EXPECT_TRUE(loaded->hotkeys.at("keynav_leave_insert")->enabled);
}

TEST(settings_tests, expose_defaults_to_option_s) {
  const auto temp_dir = make_temp_dir();
  const auto path = temp_dir / "settings.json";
  write_file(path, R"json({ "version": "1.0", "workspaceWrap": false, "displayWrap": true, "hotkeys": {} })json");
  const auto loaded = settings::load(path);
  ASSERT_TRUE(loaded.has_value()) << loaded.error().message;
  ASSERT_TRUE(loaded->hotkeys.at("expose_toggle").has_value());
  EXPECT_EQ(loaded->hotkeys.at("expose_toggle")->key, "s");
  EXPECT_EQ(loaded->hotkeys.at("expose_toggle")->modifiers, std::vector<std::string>{"option"});
}

TEST(settings_tests, hint_characters_validation_is_public) {
  EXPECT_TRUE(settings::is_valid_hint_characters("sadfjkl"));
  EXPECT_FALSE(settings::is_valid_hint_characters("s"));
  EXPECT_FALSE(settings::is_valid_hint_characters("ss"));
  EXPECT_FALSE(settings::is_valid_hint_characters("sA"));
  EXPECT_FALSE(settings::is_valid_hint_characters("s d"));
}

TEST(settings_tests, missing_keyboard_navigation_uses_defaults) {
  const auto temp_dir = make_temp_dir();
  const auto path = temp_dir / "settings.json";
  write_file(
      path,
      R"json({
        "version": "1.0",
        "workspaceWrap": false,
        "displayWrap": true,
        "hotkeys": {}
      })json");

  const auto loaded = settings::load(path);
  ASSERT_TRUE(loaded.has_value()) << loaded.error().message;
  const auto &keynav = loaded->keyboard_navigation;
  EXPECT_EQ(keynav, settings::default_keynav_settings());
  EXPECT_FALSE(keynav.enabled);
  EXPECT_EQ(keynav.hint_characters, "sadfjklewcmpgh");
  EXPECT_EQ(keynav.scroll_step, 60);
  EXPECT_EQ(keynav.uncertain_focus, settings::keynav_uncertain_focus::passthrough);
  EXPECT_EQ(keynav.bindings.size(), 11U);
  EXPECT_EQ(keynav.bindings.at("scroll_to_top"), std::vector<std::string>{"gg"});
  EXPECT_TRUE(keynav.app_rules.empty());
}

TEST(settings_tests, keyboard_navigation_fields_are_parsed) {
  const auto temp_dir = make_temp_dir();
  const auto path = temp_dir / "settings.json";
  write_file(
      path,
      R"json({
        "version": "1.0",
        "workspaceWrap": false,
        "displayWrap": true,
        "hotkeys": {},
        "keyboardNavigation": {
          "enabled": true,
          "hintCharacters": "asdf",
          "scrollStep": 120,
          "smoothScroll": false,
          "newTabInBackground": false,
          "restoreCursorAfterClick": false,
          "uncertainFocus": "normal",
          "enableChromiumAccessibility": false,
          "bindings": {
            "scroll_down": ["j", "n"],
            "link_hints": [],
            "future_action": ["zz"]
          },
          "appRules": [
            { "match": "com.apple.mail", "mode": "enabled", "passKeys": "jk" },
            { "match": "com.google.Chrome", "urlPattern": "https://mail.google.com/*", "mode": "passthrough" }
          ]
        }
      })json");

  const auto loaded = settings::load(path);
  ASSERT_TRUE(loaded.has_value()) << loaded.error().message;
  const auto &keynav = loaded->keyboard_navigation;
  EXPECT_TRUE(keynav.enabled);
  EXPECT_EQ(keynav.hint_characters, "asdf");
  EXPECT_EQ(keynav.scroll_step, 120);
  EXPECT_FALSE(keynav.smooth_scroll);
  EXPECT_FALSE(keynav.new_tab_in_background);
  EXPECT_FALSE(keynav.restore_cursor_after_click);
  EXPECT_EQ(keynav.uncertain_focus, settings::keynav_uncertain_focus::normal);
  EXPECT_FALSE(keynav.enable_chromium_accessibility);
  EXPECT_EQ(keynav.bindings.at("scroll_down"), (std::vector<std::string>{"j", "n"}));
  EXPECT_TRUE(keynav.bindings.at("link_hints").empty());
  EXPECT_EQ(keynav.bindings.at("future_action"), std::vector<std::string>{"zz"});
  EXPECT_EQ(keynav.bindings.at("scroll_up"), std::vector<std::string>{"k"});
  ASSERT_EQ(keynav.app_rules.size(), 2U);
  EXPECT_EQ(keynav.app_rules[0].match, "com.apple.mail");
  EXPECT_EQ(keynav.app_rules[0].pass_keys, "jk");
  EXPECT_EQ(keynav.app_rules[1].url_pattern, "https://mail.google.com/*");
  EXPECT_EQ(keynav.app_rules[1].mode, settings::keynav_rule_mode::passthrough);
}

TEST(settings_tests, invalid_keyboard_navigation_fields_fall_back_to_defaults) {
  const auto temp_dir = make_temp_dir();
  const auto path = temp_dir / "settings.json";
  write_file(
      path,
      R"json({
        "version": "1.0",
        "workspaceWrap": false,
        "displayWrap": true,
        "hotkeys": {},
        "keyboardNavigation": {
          "enabled": "yes",
          "hintCharacters": "aab",
          "scrollStep": 9000,
          "uncertainFocus": "sometimes",
          "bindings": { "scroll_down": "j", "scroll_up": [1] },
          "appRules": [
            42,
            { "mode": "passthrough" },
            { "match": "com.example.App", "mode": "sideways" },
            { "match": "com.example.Ok" }
          ]
        }
      })json");

  const auto loaded = settings::load(path);
  ASSERT_TRUE(loaded.has_value()) << loaded.error().message;
  const auto &keynav = loaded->keyboard_navigation;
  EXPECT_FALSE(keynav.enabled);
  EXPECT_EQ(keynav.hint_characters, "sadfjklewcmpgh");
  EXPECT_EQ(keynav.scroll_step, 400);
  EXPECT_EQ(keynav.uncertain_focus, settings::keynav_uncertain_focus::passthrough);
  EXPECT_EQ(keynav.bindings.at("scroll_down"), std::vector<std::string>{"j"});
  EXPECT_EQ(keynav.bindings.at("scroll_up"), std::vector<std::string>{"k"});
  ASSERT_EQ(keynav.app_rules.size(), 1U);
  EXPECT_EQ(keynav.app_rules[0].match, "com.example.Ok");
  EXPECT_EQ(keynav.app_rules[0].mode, settings::keynav_rule_mode::enabled);
}

TEST(settings_tests, keyboard_navigation_must_be_an_object) {
  const auto temp_dir = make_temp_dir();
  const auto path = temp_dir / "settings.json";
  write_file(
      path,
      R"json({
        "version": "1.0",
        "workspaceWrap": false,
        "displayWrap": true,
        "hotkeys": {},
        "keyboardNavigation": true
      })json");

  const auto loaded = settings::load(path);
  ASSERT_FALSE(loaded.has_value());
  EXPECT_EQ(loaded.error().code, settings::error_code::invalid_schema);
}

TEST(settings_tests, missing_known_hotkeys_are_backfilled_from_defaults) {
  const auto temp_dir = make_temp_dir();
  const auto path = temp_dir / "settings.json";
  write_file(
      path,
      R"json({
        "version": "1.0",
        "workspaceWrap": false,
        "displayWrap": false,
        "hotkeys": {}
      })json");

  const auto loaded = settings::load(path);
  ASSERT_TRUE(loaded.has_value()) << loaded.error().message;
  ASSERT_TRUE(loaded->hotkeys.contains("switch_space_left"));
  ASSERT_TRUE(loaded->hotkeys.at("switch_space_left").has_value());
  EXPECT_EQ(loaded->hotkeys.at("switch_space_left")->key, "a");
  EXPECT_EQ(
      loaded->hotkeys.at("switch_space_left")->modifiers,
      std::vector<std::string>({"option"}));
  ASSERT_TRUE(loaded->hotkeys.contains("window_focus_next"));
  ASSERT_TRUE(loaded->hotkeys.at("window_focus_next").has_value());
  EXPECT_EQ(loaded->hotkeys.at("window_focus_next")->key, "Tab");
}

TEST(settings_tests, unknown_valid_hotkeys_are_preserved) {
  const auto temp_dir = make_temp_dir();
  const auto path = temp_dir / "settings.json";
  write_file(
      path,
      R"json({
        "version": "1.0",
        "workspaceWrap": false,
        "displayWrap": false,
        "hotkeys": {
          "future_action": { "key": "k", "modifiers": ["ctrl"], "enabled": true }
        }
      })json");

  const auto loaded = settings::load(path);
  ASSERT_TRUE(loaded.has_value()) << loaded.error().message;
  ASSERT_TRUE(loaded->hotkeys.contains("future_action"));
  ASSERT_TRUE(loaded->hotkeys.at("future_action").has_value());
  EXPECT_EQ(loaded->hotkeys.at("future_action")->key, "k");
  EXPECT_EQ(
      loaded->hotkeys.at("future_action")->modifiers,
      std::vector<std::string>({"ctrl"}));
}

TEST(settings_tests, invalid_known_hotkey_falls_back_and_invalid_unknown_hotkey_is_dropped) {
  const auto temp_dir = make_temp_dir();
  const auto path = temp_dir / "settings.json";
  write_file(
      path,
      R"json({
        "version": "1.0",
        "workspaceWrap": false,
        "displayWrap": false,
        "hotkeys": {
          "switch_space_left": { "key": 1, "modifiers": ["option"], "enabled": true },
          "future_action": { "key": "k", "modifiers": [1], "enabled": true }
        }
      })json");

  const auto loaded = settings::load(path);
  ASSERT_TRUE(loaded.has_value()) << loaded.error().message;
  ASSERT_TRUE(loaded->hotkeys.contains("switch_space_left"));
  ASSERT_TRUE(loaded->hotkeys.at("switch_space_left").has_value());
  EXPECT_EQ(loaded->hotkeys.at("switch_space_left")->key, "a");
  EXPECT_FALSE(loaded->hotkeys.contains("future_action"));
}

TEST(settings_tests, default_path_prefers_lowercase_xdg_directory) {
  const std::lock_guard<std::mutex> lock(env_lock);
  const auto temp_dir = make_temp_dir();
  const auto home_dir = temp_dir / "home";
  const auto xdg_dir = temp_dir / "xdg";
  fs::create_directories(home_dir);
  fs::create_directories(xdg_dir / "spacehound");
  fs::create_directories(xdg_dir / "SpaceHound");
  const scoped_env_var home("HOME", home_dir.string());
  const scoped_env_var xdg("XDG_CONFIG_HOME", xdg_dir.string());

  const auto path = settings::default_path();
  ASSERT_TRUE(path.has_value()) << path.error().message;
  EXPECT_EQ(*path, xdg_dir / "spacehound" / "settings.json");
}

TEST(settings_tests, default_path_uses_uppercase_xdg_directory_when_only_uppercase_exists) {
  const std::lock_guard<std::mutex> lock(env_lock);
  const auto temp_dir = make_temp_dir();
  const auto home_dir = temp_dir / "home";
  const auto xdg_dir = temp_dir / "xdg";
  fs::create_directories(home_dir);
  fs::create_directories(xdg_dir / "SpaceHound");
  const scoped_env_var home("HOME", home_dir.string());
  const scoped_env_var xdg("XDG_CONFIG_HOME", xdg_dir.string());

  const auto path = settings::default_path();
  ASSERT_TRUE(path.has_value()) << path.error().message;
  EXPECT_EQ(*path, xdg_dir / "SpaceHound" / "settings.json");
}

TEST(settings_tests, default_path_falls_back_to_macos_application_support) {
  const std::lock_guard<std::mutex> lock(env_lock);
  const auto temp_dir = make_temp_dir();
  const auto home_dir = temp_dir / "home";
  const auto xdg_dir = temp_dir / "xdg";
  fs::create_directories(home_dir);
  fs::create_directories(xdg_dir);
  const scoped_env_var home("HOME", home_dir.string());
  const scoped_env_var xdg("XDG_CONFIG_HOME", xdg_dir.string());

  const auto path = settings::default_path();
  ASSERT_TRUE(path.has_value()) << path.error().message;
  EXPECT_EQ(
      *path,
      home_dir / "Library" / "Application Support" / "SpaceHound" / "settings.json");
}

}  // namespace
