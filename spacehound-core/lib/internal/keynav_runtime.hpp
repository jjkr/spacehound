// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

// Keyboard navigation inside the daemon: compiled settings, the focus reader,
// and the per-key controller the event tap calls on the input thread.

#pragma once

#include <ApplicationServices/ApplicationServices.h>
#include <dispatch/dispatch.h>
#include <sys/types.h>

#include <atomic>
#include <chrono>
#include <cstdint>
#include <memory>
#include <string>
#include <unordered_map>
#include <vector>

#include <spacehound/cg.hpp>
#include <spacehound/keynav.hpp>
#include <spacehound/settings.hpp>

#include "keynav_hint_mode.hpp"
#include "keynav_scroller.hpp"

namespace spacehound::keynav {

// The keyboardNavigation settings, ready for the input thread.
struct runtime_settings final {
  bool enabled = false;
  keymap keys;
  std::vector<app_rule> user_rules;
  uncertain_policy policy = uncertain_policy::passthrough;
  int scroll_step = settings::default_scroll_step;
  bool smooth_scroll = true;
  std::u32string hint_characters;
  bool new_tab_in_background = true;
  bool restore_cursor_after_click = true;
  bool chromium_accessibility = true;

  [[nodiscard]] auto operator==(const runtime_settings &) const -> bool = default;
};

[[nodiscard]] auto compile_settings(const settings::keynav_settings &source,
                                    std::vector<rejected_binding> *rejected = nullptr)
    -> runtime_settings;

// What a key event means, from its modifier flags and typed character.
[[nodiscard]] auto make_key_event(bool down,
                                  std::uint16_t key_code,
                                  CGEventFlags flags,
                                  bool autorepeat,
                                  std::u16string_view typed) -> key_event;

// ---------------------------------------------------------------------------
// Focus reader
//
// Reads the system-wide focused element on a private serial queue and waits
// for the answer for at most a deadline. The system-wide element follows
// out-of-process panels (Spotlight, Raycast, open/save panels), but a call to
// it blocks for ~1.5 s when the focused app hangs, and a per-element timeout
// cannot be set on it without changing every AX call in the process. Waiting
// off-thread bounds the cost to one deadline; while the queue is still stuck
// on the hung app, later reads return `busy` at once.

struct focus_read final {
  enum class status {
    ok,
    failed,    // the element could not be read (no focus, no AX tree, error)
    timeout,   // no answer within the deadline
    busy,      // an earlier read is still blocked
  };

  status result = status::failed;
  pid_t pid = 0;
  std::string bundle_id;
  focus_attributes attributes;
  // The page URL, read only when a URL rule could apply to the app. Never
  // logged.
  std::string url;
  bool menu_open = false;
  // SpaceHound itself is active. Its own elements are never read: an AX call
  // on an element of the calling process runs AppKit on the calling thread.
  bool own_process = false;
  AXError error = kAXErrorSuccess;
  double elapsed_ms = 0.0;
};

[[nodiscard]] auto focus_read_status_name(focus_read::status value) noexcept -> std::string_view;

class focus_reader final {
 public:
  focus_reader();
  ~focus_reader();
  focus_reader(const focus_reader &) = delete;
  auto operator=(const focus_reader &) -> focus_reader & = delete;

  // Input thread only. `settings` decides whether the page URL is wanted.
  [[nodiscard]] auto read(std::chrono::milliseconds deadline,
                          const std::shared_ptr<const runtime_settings> &settings) -> focus_read;

  // Runs `job` on the reader's queue (where AX work for keyboard navigation
  // happens), after any read in flight.
  void async(void (*job)(void *), void *context) const;

  // The queue itself, for other AX work that must stay in order with reads.
  [[nodiscard]] auto queue() const -> dispatch_queue_t;

 private:
  struct shared_state;
  std::shared_ptr<shared_state> state_;
};

// ---------------------------------------------------------------------------
// Controller: the per-key entry point (input thread).

class controller final {
 public:
  controller();
  // Clears AXEnhancedUserInterface from the Chromium browsers it was set on.
  ~controller();
  controller(const controller &) = delete;
  auto operator=(const controller &) -> controller & = delete;

  // Returns true when the event must be swallowed. `settings` is the current
  // compiled settings; a change of object resets transient state.
  auto on_key_event(cg::event_view event,
                    CGEventType type,
                    const std::shared_ptr<const runtime_settings> &settings) -> bool;

  // Told the app in insert mode (0: none) whenever that changes. Set once,
  // before the tap starts.
  void set_insert_listener(void (*listener)(int pid, void *context), void *context);
  // Another app came forward (main thread): insert mode ends.
  void app_switched(pid_t pid);

  // The keynav_leave_insert hotkey (input thread): ends insert mode if it's
  // on, and moves focus out of a text field if one has it. Either or both.
  void leave_insert_and_text_field();

  // The keynav_scroll_down/up hotkeys (input thread). They scroll in every
  // mode, including passthrough apps such as terminals; holding one scrolls
  // continuously until its key-up.
  void hotkey_scroll(action act, std::uint16_t key_code, const runtime_settings &settings);
  // Link hints: the f/F commands and the keynav_hints(_new_tab) hotkeys
  // (input thread); cancel_hints from any thread (mouse, app switch, hotkey).
  void set_hint_presenter(const daemon::hint_presenter &presenter);
  void start_hints(bool new_tab, const runtime_settings &settings);
  void cancel_hints(const char *reason);

  // Another app came forward (any thread). A Chromium or Electron app gets
  // its accessibility tree switched on now, so its first keys can be read.
  // `pid` 0: the app AX reports as focused.
  void app_activated(const runtime_settings &settings, pid_t pid = 0);

  // An autorepeat of a held scroll hotkey: true when it is ours (swallow it).
  auto hotkey_repeat(std::uint16_t key_code, const runtime_settings &settings) -> bool;
  // A key-up: true when it ends a held scroll hotkey (swallow it).
  auto hotkey_up(std::uint16_t key_code) -> bool;

 private:
  void sync_state(const std::shared_ptr<const runtime_settings> &settings);
  void repeat_scroll(action act, const runtime_settings &settings);
  auto focus_for(const std::shared_ptr<const runtime_settings> &settings) -> focus_context;
  // Menu mode: a scroll direction is an arrow key for the open menu.
  void post_arrow(action act);

  engine engine_;
  focus_reader reader_;
  scroller scroller_{reader_.queue()};
  hint_mode hints_{reader_.queue()};
  status_items status_items_;
  // Scroll hotkeys held down, by key code (input thread only).
  std::unordered_map<std::uint16_t, action> held_hotkeys_;
  // Insert mode as last reported (0: none), and a request from the main
  // thread for the engine to leave it on the next key.
  void publish_insert(pid_t pid);
  std::atomic<pid_t> insert_published_{0};
  std::atomic<bool> leave_insert_{false};
  void (*insert_listener_)(int, void *) = nullptr;
  void *insert_listener_context_ = nullptr;
  std::shared_ptr<const runtime_settings> settings_seen_;
  mode last_mode_ = mode::off;
  // Circuit breaker: after a timeout, keys pass for a while without reading.
  std::chrono::steady_clock::time_point backoff_until_{};
  // Marked, so the tap passes what it posts (menu-mode arrow keys).
  cg::event_source key_source_;
};

}  // namespace spacehound::keynav
