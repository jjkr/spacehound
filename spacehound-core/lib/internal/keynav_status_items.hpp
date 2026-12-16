// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

// Status items (menu bar extras) of every running app, for link hints. Each
// app's AXExtrasMenuBar is found once and its items kept, so `f` only reads
// their frames. Scanning runs on its own background queue: a scan touches
// every running app and can take a second, which must never delay a key.
// See docs/keyboard-navigation.md §6.

#pragma once

#include <memory>
#include <vector>

#include <spacehound/ax.hpp>

namespace spacehound::keynav {

using status_item_list = std::vector<ax::ui_element>;

class status_items final {
 public:
  status_items();
  ~status_items();
  status_items(const status_items &) = delete;
  auto operator=(const status_items &) -> status_items & = delete;

  // Any thread. Starts the periodic scan for new apps; idempotent.
  void start();
  // Any thread. Stops it and drops what was found.
  void stop();
  // Any thread. Re-reads the items of the apps known to have them (as when
  // hints start, so the next session sees items that came and went).
  void refresh();
  // Any thread. The items as of the last scan; never null.
  [[nodiscard]] auto snapshot() const -> std::shared_ptr<const status_item_list>;

  struct state;  // public for the queue jobs in the implementation

 private:
  std::shared_ptr<state> state_;
};

}  // namespace spacehound::keynav
