// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

// Keyboard-navigation scrolling at runtime: finds what to scroll (on the
// keyboard-navigation AX queue) and animates phased, location-tagged scroll
// events (on its own queue, so a slow app never stutters an animation).

#pragma once

#include <dispatch/dispatch.h>

#include <memory>

#include <spacehound/keynav.hpp>

namespace spacehound::keynav {

class scroller final {
 public:
  // `ax_queue` is where target resolution runs, in order with other AX work.
  explicit scroller(dispatch_queue_t ax_queue);
  ~scroller();
  scroller(const scroller &) = delete;
  auto operator=(const scroller &) -> scroller & = delete;

  // Any thread; the calls are handled in order.
  // A scroll action's key-down (or a scroll hotkey).
  void scroll(action act, int step, bool smooth);
  // An autorepeat of a held j/k/h/l: scroll continuously.
  void hold(action act, int step);
  // The held key was released: glide to a stop.
  void release();

  struct state;  // public for the queue jobs in the implementation

 private:
  std::shared_ptr<state> state_;
};

}  // namespace spacehound::keynav
