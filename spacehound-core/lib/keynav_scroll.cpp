// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#include <spacehound/keynav_scroll.hpp>

#include <algorithm>
#include <cmath>

namespace spacehound::keynav {
namespace {

// Time constant of the ease-out: ~95 % of a step lands within 3τ (90 ms).
constexpr double ease_tau_seconds = 0.03;
// A released hold glides this long's worth of its velocity.
constexpr double glide_seconds = 0.06;
// Below this, what remains of a step is emitted at once.
constexpr double settle_pixels = 0.5;
constexpr double fallback_viewport_steps = 8.0;

auto is_zero(scroll_vector value) -> bool {
  return value.x == 0.0 && value.y == 0.0;
}

}  // namespace

auto is_scroll_action(action act) noexcept -> bool {
  switch (act) {
    case action::scroll_down:
    case action::scroll_up:
    case action::scroll_left:
    case action::scroll_right:
    case action::scroll_half_page_down:
    case action::scroll_half_page_up:
    case action::scroll_to_top:
    case action::scroll_to_bottom:
      return true;
    case action::link_hints:
    case action::link_hints_new_tab:
    case action::enter_insert_mode:
      return false;
  }
  return false;
}

auto plan_scroll(action act, int step, double viewport_height) -> std::optional<scroll_request> {
  const double pixels = static_cast<double>(step);
  const double half_page = viewport_height > 0.0 ? std::round(viewport_height / 2.0)
                                                 : pixels * fallback_viewport_steps / 2.0;
  switch (act) {
    case action::scroll_down:
      return scroll_request{.delta = {.y = -pixels}};
    case action::scroll_up:
      return scroll_request{.delta = {.y = pixels}};
    case action::scroll_left:
      return scroll_request{.delta = {.x = pixels}};
    case action::scroll_right:
      return scroll_request{.delta = {.x = -pixels}};
    case action::scroll_half_page_down:
      return scroll_request{.delta = {.y = -half_page}};
    case action::scroll_half_page_up:
      return scroll_request{.delta = {.y = half_page}};
    case action::scroll_to_top:
      return scroll_request{.kind = scroll_kind::jump_top};
    case action::scroll_to_bottom:
      return scroll_request{.kind = scroll_kind::jump_bottom};
    case action::link_hints:
    case action::link_hints_new_tab:
    case action::enter_insert_mode:
      return std::nullopt;
  }
  return std::nullopt;
}

auto hold_velocity(action act, int step) -> std::optional<scroll_vector> {
  const double speed = static_cast<double>(step) * hold_steps_per_second;
  switch (act) {
    case action::scroll_down:
      return scroll_vector{.y = -speed};
    case action::scroll_up:
      return scroll_vector{.y = speed};
    case action::scroll_left:
      return scroll_vector{.x = speed};
    case action::scroll_right:
      return scroll_vector{.x = -speed};
    default:
      return std::nullopt;
  }
}

void scroll_animator::add_distance(scroll_vector distance) {
  remaining_.x += distance.x;
  remaining_.y += distance.y;
}

void scroll_animator::set_velocity(scroll_vector velocity) {
  velocity_ = velocity;
}

void scroll_animator::release() {
  remaining_.x += velocity_.x * glide_seconds;
  remaining_.y += velocity_.y * glide_seconds;
  velocity_ = {};
}

void scroll_animator::cancel() {
  remaining_ = {};
  velocity_ = {};
  carry_ = {};
  cancelled_ = in_gesture_;
}

auto scroll_animator::active() const -> bool {
  return in_gesture_ || !is_zero(remaining_) || !is_zero(velocity_);
}

auto scroll_animator::tick(double dt) -> std::vector<scroll_frame> {
  std::vector<scroll_frame> frames;
  if (cancelled_) {
    cancelled_ = false;
    in_gesture_ = false;
    frames.push_back({.phase = scroll_phase::ended});
    return frames;
  }
  if (!active()) {
    return frames;
  }
  if (!in_gesture_) {
    in_gesture_ = true;
    frames.push_back({.phase = scroll_phase::began});
  }

  scroll_vector emit;
  const bool settle = std::fabs(remaining_.x) < settle_pixels && std::fabs(remaining_.y) < settle_pixels;
  if (!smooth_ || settle) {
    emit = remaining_;
  } else {
    const double fraction = 1.0 - std::exp(-std::max(dt, 0.0) / ease_tau_seconds);
    emit = {.x = remaining_.x * fraction, .y = remaining_.y * fraction};
    if (std::fabs(remaining_.x - emit.x) < settle_pixels && std::fabs(remaining_.y - emit.y) < settle_pixels) {
      emit = remaining_;
    }
  }
  remaining_.x -= emit.x;
  remaining_.y -= emit.y;
  if (std::fabs(remaining_.x) < 1e-9 && std::fabs(remaining_.y) < 1e-9) {
    remaining_ = {};
  }
  emit.x += velocity_.x * dt;
  emit.y += velocity_.y * dt;

  const bool finishing = is_zero(remaining_) && is_zero(velocity_);
  double total_x = emit.x + carry_.x;
  double total_y = emit.y + carry_.y;
  // On the last frame, round what is left instead of dropping it.
  const double whole_x = finishing ? std::round(total_x) : std::trunc(total_x);
  const double whole_y = finishing ? std::round(total_y) : std::trunc(total_y);
  carry_ = finishing ? scroll_vector{} : scroll_vector{.x = total_x - whole_x, .y = total_y - whole_y};
  if (whole_x != 0.0 || whole_y != 0.0) {
    frames.push_back({.dx = static_cast<std::int32_t>(whole_x),
                      .dy = static_cast<std::int32_t>(whole_y),
                      .phase = scroll_phase::changed});
  }
  if (finishing) {
    in_gesture_ = false;
    frames.push_back({.phase = scroll_phase::ended});
  }
  return frames;
}

}  // namespace spacehound::keynav
