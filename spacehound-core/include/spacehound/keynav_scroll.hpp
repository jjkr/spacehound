// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

// Keyboard navigation scrolling: the pure parts. What a scroll action means
// in pixels, and the animator that turns steps and held keys into a stream
// of phased scroll-wheel deltas. See docs/keyboard-navigation.md §7.

#pragma once

#include <cstdint>
#include <optional>
#include <vector>

#include <spacehound/keynav.hpp>

namespace spacehound::keynav {

// Pixels in scroll-wheel convention: positive y moves the content down (shows
// what is above), positive x shows what is to the left.
struct scroll_vector final {
  double x = 0.0;
  double y = 0.0;

  [[nodiscard]] auto operator==(const scroll_vector &) const -> bool = default;
};

enum class scroll_kind {
  step,         // move by `delta`
  jump_top,     // gg
  jump_bottom,  // G
};

struct scroll_request final {
  scroll_kind kind = scroll_kind::step;
  scroll_vector delta;

  [[nodiscard]] auto operator==(const scroll_request &) const -> bool = default;
};

// Held j/k/h/l scroll at `step` × this many pixels per second.
inline constexpr double hold_steps_per_second = 12.0;

[[nodiscard]] auto is_scroll_action(action act) noexcept -> bool;

// What a scroll action does. `viewport_height` is the visible height of the
// target, for half pages; a non-positive height falls back to 8 steps.
[[nodiscard]] auto plan_scroll(action act, int step, double viewport_height)
    -> std::optional<scroll_request>;

// The velocity (pixels per second) of a held key, for actions that repeat
// (j k h l); nullopt for the others.
[[nodiscard]] auto hold_velocity(action act, int step) -> std::optional<scroll_vector>;

enum class scroll_phase : std::uint8_t {
  began,
  changed,
  ended,
};

struct scroll_frame final {
  std::int32_t dx = 0;
  std::int32_t dy = 0;
  scroll_phase phase = scroll_phase::changed;

  [[nodiscard]] auto operator==(const scroll_frame &) const -> bool = default;
};

// Turns steps and held keys into whole-pixel deltas, one tick at a time.
//
// A step's distance is emitted with an exponential ease-out (most of it in the
// first ~90 ms); a step that arrives mid-animation adds to what remains. A
// held key adds a constant velocity; releasing it turns the velocity into a
// short glide. A gesture starts with a zero-delta `began` frame and ends with
// a zero-delta `ended` frame: AppKit ignores small unphased pixel deltas.
class scroll_animator final {
 public:
  explicit scroll_animator(bool smooth = true) : smooth_(smooth) {}

  void set_smooth(bool smooth) { smooth_ = smooth; }
  void add_distance(scroll_vector distance);
  void set_velocity(scroll_vector velocity);
  // Stops a held scroll, gliding to a stop.
  void release();
  // Ends the gesture now (e.g. to retarget): the next tick emits `ended`.
  void cancel();

  // Advances by `dt` seconds and returns the frames to post (possibly none).
  auto tick(double dt) -> std::vector<scroll_frame>;

  // Whether tick() still has frames to produce.
  [[nodiscard]] auto active() const -> bool;

 private:
  bool smooth_ = true;
  bool in_gesture_ = false;
  bool cancelled_ = false;
  scroll_vector remaining_;
  scroll_vector velocity_;
  scroll_vector carry_;  // sub-pixel remainder
};

}  // namespace spacehound::keynav
