// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

// Hint mode at runtime: one session from `f` to activation or cancel. Keys
// arrive on the input thread; collection and activation run on the AX queue;
// drawing goes through the app's presenter. A mutex orders all three, so the
// presenter sees show, filter and hide in the order they happened.

#pragma once

#include <dispatch/dispatch.h>

#include <atomic>
#include <memory>
#include <optional>
#include <string>

#include <spacehound/daemon.hpp>
#include <spacehound/keynav.hpp>

#include "keynav_status_items.hpp"

namespace spacehound::keynav {

struct hint_settings final {
  std::u32string characters;
  bool chromium_accessibility = true;
  bool new_tab_in_background = true;
  bool restore_cursor = true;
  // Menu bar extras to hint (null: none).
  std::shared_ptr<const status_item_list> status_items;
  // The keys bound to the four scroll directions (h/j/k/l by default). On a
  // menu they move the highlight while the labels stay, so menu labels never
  // use them.
  std::u32string menu_directions;
};

class hint_mode final {
 public:
  explicit hint_mode(dispatch_queue_t ax_queue);
  ~hint_mode();
  hint_mode(const hint_mode &) = delete;
  auto operator=(const hint_mode &) -> hint_mode & = delete;

  // Before the first start(); not thread-safe against sessions.
  void set_presenter(const daemon::hint_presenter &presenter);

  // Input thread. Starts a session (ending one in progress). A target that
  // opens a menu starts another session on that menu by itself.
  void start(bool new_tab, const hint_settings &settings);
  // Input thread. nullopt when hint mode has nothing to do with the key (a
  // direction key on a menu included); otherwise whether to swallow it.
  auto on_key(const key_event &event) -> std::optional<bool>;
  // Any thread: ends a session in progress (mouse click, app switch, hotkey).
  void cancel(const char *reason);
  [[nodiscard]] auto active() const -> bool;

  struct state;  // public for the queue jobs in the implementation

 private:
  std::shared_ptr<state> state_;
};

}  // namespace spacehound::keynav
