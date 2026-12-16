// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#pragma once

#include <cstddef>
#include <expected>
#include <filesystem>
#include <memory>
#include <optional>
#include <string>

namespace spacehound::daemon {

enum class error_code {
  settings_error,
  permission_denied,
  state_unavailable,
  runtime_error,
  already_running,
  not_running,
};

struct error final {
  error_code code = error_code::runtime_error;
  std::string message;

  [[nodiscard]] auto operator==(const error &) const -> bool = default;
};

struct workspace_state final {
  std::size_t current_space = 0;
  std::size_t num_spaces = 0;

  [[nodiscard]] auto operator==(const workspace_state &) const -> bool = default;
};

using active_space_change_callback = void (*)(const workspace_state &, void *);

// Keyboard Navigation's insert mode (the `i` key) started or ended. `pid` is
// the app it applies to, 0 when it ended (Esc, another app came forward, or
// the settings changed). Called on any thread, in order.
using keyboard_navigation_insert_callback = void (*)(int pid, void *);

struct observer final {
  active_space_change_callback active_space_changed = nullptr;
  keyboard_navigation_insert_callback keyboard_navigation_insert_changed = nullptr;
  void *context = nullptr;

  [[nodiscard]] auto operator==(const observer &) const -> bool = default;
};

// A link hint to draw: the target's visible frame in global top-left-origin
// coordinates (accessibility's), and its label (UTF-8, lowercase).
struct hint_view final {
  double x = 0.0;
  double y = 0.0;
  double width = 0.0;
  double height = 0.0;
  std::string label;
};

// Draws Keyboard Navigation's link hints. Called from any thread, in order;
// the app hops to its main thread. Unset members are skipped.
struct hint_presenter final {
  void (*show_hints)(const hint_view *hints, std::size_t count, void *context) = nullptr;
  // Dims the typed prefix (UTF-8) and hides labels that no longer match.
  void (*filter_hints)(const char *typed, void *context) = nullptr;
  void (*hide_hints)(void *context) = nullptr;
  // A brief message (e.g. "No hints") near a frame, top-left-origin coordinates.
  void (*show_message)(const char *text, double x, double y, double width, double height, void *context) = nullptr;
  void *context = nullptr;
};

struct options final {
  std::optional<std::filesystem::path> settings_path_override;
  observer observer{};
  hint_presenter hint_presenter{};
};

class runtime final {
 public:
  runtime() noexcept;
  runtime(runtime &&other) noexcept;
  auto operator=(runtime &&other) noexcept -> runtime &;

  runtime(const runtime &) = delete;
  auto operator=(const runtime &) -> runtime & = delete;

  ~runtime();

  [[nodiscard]] auto start(const options &options) -> std::expected<void, error>;
  void stop() noexcept;

  [[nodiscard]] auto reload_settings() -> std::expected<void, error>;
  [[nodiscard]] auto current_workspace_state() const -> std::expected<workspace_state, error>;

  // Suspends or resumes interception of global input (hotkeys and gestures)
  // without tearing down the runtime. Used so shortcut editors can capture a
  // key combination without the runtime acting on it. No-op when not running.
  void set_input_suspended(bool suspended) noexcept;

  [[nodiscard]] auto running() const noexcept -> bool;

 private:
  class impl;
  std::unique_ptr<impl> impl_{};
};

}  // namespace spacehound::daemon
