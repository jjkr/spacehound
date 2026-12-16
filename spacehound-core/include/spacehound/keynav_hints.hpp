// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

// Keyboard navigation link hints: the pure parts. Labels, reading order,
// de-duplication of targets, and the hint-mode input state machine. See
// docs/keyboard-navigation.md §2.3 and §6.

#pragma once

#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <unordered_set>
#include <vector>

#include <spacehound/keynav.hpp>

namespace spacehound::keynav {

inline constexpr std::u32string_view default_hint_characters = U"sadfjklewcmpgh";

// Hint characters as configured: lowercased, at least two, unique, printable,
// not space. nullopt when the set is unusable.
[[nodiscard]] auto normalize_hint_characters(std::u32string_view characters) -> std::optional<std::u32string>;

// Vimium's labels: prefix-free, lengths differing by at most one, spread so
// that the first character varies first. `characters` must be normalized.
[[nodiscard]] auto generate_labels(std::size_t count, std::u32string_view characters)
    -> std::vector<std::u32string>;

// A frame in global top-left-origin coordinates (accessibility's).
struct hint_rect final {
  double x = 0.0;
  double y = 0.0;
  double width = 0.0;
  double height = 0.0;

  [[nodiscard]] auto operator==(const hint_rect &) const -> bool = default;
};

// Reading order: rows top to bottom (frames whose tops are within
// `row_tolerance` share a row), left to right within a row. Returns indices.
[[nodiscard]] auto reading_order(const std::vector<hint_rect> &frames, double row_tolerance = 8.0)
    -> std::vector<std::size_t>;

// The indices to keep, in order: drops empty frames and any frame within
// `tolerance` of one already kept (the earlier, outer element wins). Also
// drops any frame inside another frame marked in `encloses` (text inputs and
// pop-up buttons, whose inner parts are not targets of their own). `encloses`
// is empty, or has one entry per frame.
[[nodiscard]] auto dedupe_frames(const std::vector<hint_rect> &frames, double tolerance = 2.0,
                                 const std::vector<bool> &encloses = {}) -> std::vector<std::size_t>;

enum class hint_outcome {
  none,      // nothing to do (key buffered, ignored, or no change)
  update,    // the typed prefix changed: refilter the labels
  activate,  // `index` was chosen; hint mode has ended
  cancel,    // hint mode has ended without a choice
};

struct hint_step final {
  bool swallow = false;
  hint_outcome outcome = hint_outcome::none;
  std::size_t index = 0;
  // Not for hint mode (a direction key in a menu session): the key goes on
  // to the engine, and the labels stay.
  bool through = false;

  [[nodiscard]] auto operator==(const hint_step &) const -> bool = default;
};

inline constexpr std::uint16_t backspace_key_code = 51;

// Hint-mode input. While collecting, keys are buffered; once labels arrive
// they are replayed. Every key-down in hint mode is swallowed except chords
// with ⌘ or ⌃, which end hint mode and pass (⌘Tab, ⌃←). The key-ups of
// swallowed key-downs are swallowed too, even after hint mode ends.
//
// In a menu session the direction keys go through (the menu moves while the
// labels stay up; menu labels never use those keys), and any other key that
// is not part of a label ends hint mode and passes, so Return chooses the
// highlighted item and Esc closes the menu.
class hint_input final {
 public:
  void begin();
  // After begin(): whether this session hints a menu, and the keys bound to
  // the four directions there.
  void set_menu(bool menu, std::u32string directions = {});
  [[nodiscard]] auto menu() const -> bool { return menu_; }
  // Ends hint mode (no outcome); swallowed key-downs still swallow their ups.
  void end();
  // The collected labels, in target order. Applies buffered keys. Empty
  // labels end hint mode with `cancel`.
  auto set_labels(std::vector<std::u32string> labels) -> hint_step;

  auto on_key_down(const key_event &event) -> hint_step;
  // True when the key-up belongs to a key-down hint mode swallowed.
  auto on_key_up(std::uint16_t key_code) -> bool;

  [[nodiscard]] auto active() const -> bool { return state_ != state::idle; }
  [[nodiscard]] auto collecting() const -> bool { return state_ == state::collecting; }
  [[nodiscard]] auto typed() const -> const std::u32string & { return typed_; }
  // Whether label `index` still matches what has been typed.
  [[nodiscard]] auto matches(std::size_t index) const -> bool;

 private:
  enum class state { idle, collecting, showing };

  auto apply(const key_event &event) -> hint_step;

  state state_ = state::idle;
  std::vector<std::u32string> labels_;
  std::u32string typed_;
  std::vector<key_event> buffered_;
  std::unordered_set<std::uint16_t> swallowed_downs_;
  bool menu_ = false;
  std::u32string directions_;
  std::u32string alphabet_;  // the characters the labels use
};

}  // namespace spacehound::keynav
