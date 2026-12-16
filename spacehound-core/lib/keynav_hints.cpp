// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#include <spacehound/keynav_hints.hpp>

#include <algorithm>
#include <cmath>
#include <utility>

namespace spacehound::keynav {
namespace {

constexpr std::size_t max_buffered_keys = 16;

auto to_lower(char32_t character) -> char32_t {
  if (character >= U'A' && character <= U'Z') {
    return character + (U'a' - U'A');
  }
  return character;
}

auto starts_with(const std::u32string &label, const std::u32string &prefix) -> bool {
  return label.size() >= prefix.size() && std::equal(prefix.begin(), prefix.end(), label.begin());
}

}  // namespace

auto normalize_hint_characters(std::u32string_view characters) -> std::optional<std::u32string> {
  std::u32string result;
  for (const char32_t raw : characters) {
    const char32_t character = to_lower(raw);
    if (character <= U' ' || character == 0x7F) {
      return std::nullopt;
    }
    if (result.find(character) != std::u32string::npos) {
      return std::nullopt;
    }
    result.push_back(character);
  }
  if (result.size() < 2) {
    return std::nullopt;
  }
  return result;
}

auto generate_labels(std::size_t count, std::u32string_view characters) -> std::vector<std::u32string> {
  if (count == 0 || characters.size() < 2) {
    return {};
  }
  // Breadth-first expansion of the first unexpanded label, as Vimium does,
  // building reversed labels; sorting then reversing spreads first characters.
  std::vector<std::u32string> labels{U""};
  std::size_t offset = 0;
  while (labels.size() - offset < count || labels.size() == 1) {
    const std::u32string base = labels[offset++];
    for (const char32_t character : characters) {
      labels.push_back(std::u32string(1, character) + base);
    }
  }
  std::vector<std::u32string> result(labels.begin() + static_cast<std::ptrdiff_t>(offset),
                                     labels.begin() + static_cast<std::ptrdiff_t>(offset + count));
  std::sort(result.begin(), result.end());
  for (auto &label : result) {
    std::reverse(label.begin(), label.end());
  }
  return result;
}

auto reading_order(const std::vector<hint_rect> &frames, double row_tolerance) -> std::vector<std::size_t> {
  std::vector<std::size_t> order(frames.size());
  for (std::size_t index = 0; index < frames.size(); ++index) {
    order[index] = index;
  }
  std::stable_sort(order.begin(), order.end(), [&](std::size_t a, std::size_t b) {
    return frames[a].y < frames[b].y;
  });
  // Bucket into rows: a row starts at its first (highest) frame.
  std::vector<double> row_of(frames.size());
  double row_top = 0.0;
  bool first = true;
  for (const std::size_t index : order) {
    if (first || frames[index].y - row_top > row_tolerance) {
      row_top = frames[index].y;
      first = false;
    }
    row_of[index] = row_top;
  }
  std::stable_sort(order.begin(), order.end(), [&](std::size_t a, std::size_t b) {
    if (row_of[a] != row_of[b]) {
      return row_of[a] < row_of[b];
    }
    return frames[a].x < frames[b].x;
  });
  return order;
}

auto dedupe_frames(const std::vector<hint_rect> &frames, double tolerance, const std::vector<bool> &encloses)
    -> std::vector<std::size_t> {
  const auto inside = [tolerance](const hint_rect &inner, const hint_rect &outer) {
    return inner.x >= outer.x - tolerance && inner.y >= outer.y - tolerance &&
           inner.x + inner.width <= outer.x + outer.width + tolerance &&
           inner.y + inner.height <= outer.y + outer.height + tolerance;
  };
  std::vector<std::size_t> kept;
  for (std::size_t index = 0; index < frames.size(); ++index) {
    const auto &frame = frames[index];
    if (!(frame.width > 0.0) || !(frame.height > 0.0)) {
      continue;
    }
    bool enclosed = false;
    for (std::size_t other = 0; other < encloses.size() && other < frames.size() && !enclosed; ++other) {
      const auto &outer = frames[other];
      enclosed = other != index && encloses[other] && outer.width * outer.height > frame.width * frame.height &&
                 inside(frame, outer);
    }
    if (enclosed) {
      continue;
    }
    const bool duplicate = std::any_of(kept.begin(), kept.end(), [&](std::size_t other) {
      const auto &kept_frame = frames[other];
      return std::fabs(kept_frame.x - frame.x) <= tolerance && std::fabs(kept_frame.y - frame.y) <= tolerance &&
             std::fabs(kept_frame.width - frame.width) <= tolerance &&
             std::fabs(kept_frame.height - frame.height) <= tolerance;
    });
    if (!duplicate) {
      kept.push_back(index);
    }
  }
  return kept;
}

void hint_input::begin() {
  state_ = state::collecting;
  labels_.clear();
  typed_.clear();
  buffered_.clear();
  menu_ = false;
  directions_.clear();
  alphabet_.clear();
}

void hint_input::end() {
  state_ = state::idle;
  labels_.clear();
  typed_.clear();
  buffered_.clear();
  menu_ = false;
  directions_.clear();
  alphabet_.clear();
}

void hint_input::set_menu(bool menu, std::u32string directions) {
  if (state_ == state::idle) {
    return;
  }
  menu_ = menu;
  directions_ = menu ? std::move(directions) : std::u32string{};
}

auto hint_input::set_labels(std::vector<std::u32string> labels) -> hint_step {
  if (state_ != state::collecting) {
    return {};
  }
  if (labels.empty()) {
    end();
    return {.outcome = hint_outcome::cancel};
  }
  labels_ = std::move(labels);
  alphabet_.clear();
  for (const auto &label : labels_) {
    for (const char32_t character : label) {
      if (alphabet_.find(character) == std::u32string::npos) {
        alphabet_.push_back(character);
      }
    }
  }
  state_ = state::showing;
  hint_step result;
  auto buffered = std::move(buffered_);
  buffered_.clear();
  for (const auto &event : buffered) {
    const auto step = apply(event);
    if (step.outcome != hint_outcome::none) {
      result = step;
    }
    if (state_ != state::showing) {
      break;
    }
  }
  result.swallow = false;  // the buffered keys were swallowed when they arrived
  return result;
}

auto hint_input::matches(std::size_t index) const -> bool {
  return index < labels_.size() && starts_with(labels_[index], typed_);
}

auto hint_input::on_key_down(const key_event &event) -> hint_step {
  if (state_ == state::idle) {
    return {};
  }
  if (event.command || event.control) {
    end();
    return {.swallow = false, .outcome = hint_outcome::cancel};
  }
  if (menu_) {
    if (!event.option && event.character != 0 && directions_.find(event.character) != std::u32string::npos) {
      return {.through = true};  // autorepeats too: the engine holds the key
    }
    const bool label_key =
        event.key_code == backspace_key_code ||
        (!event.option && event.character >= U' ' &&
         (state_ == state::collecting || alphabet_.find(to_lower(event.character)) != std::u32string::npos));
    if (event.key_code == escape_key_code || !label_key) {
      end();
      return {.swallow = false, .outcome = hint_outcome::cancel};
    }
  }
  swallowed_downs_.insert(event.key_code);
  if (event.autorepeat) {
    return {.swallow = true};
  }
  if (event.key_code == escape_key_code) {
    end();
    return {.swallow = true, .outcome = hint_outcome::cancel};
  }
  if (state_ == state::collecting) {
    if (buffered_.size() < max_buffered_keys) {
      buffered_.push_back(event);
    }
    return {.swallow = true};
  }
  auto step = apply(event);
  step.swallow = true;
  return step;
}

auto hint_input::on_key_up(std::uint16_t key_code) -> bool {
  return swallowed_downs_.erase(key_code) > 0;
}

auto hint_input::apply(const key_event &event) -> hint_step {
  if (event.key_code == escape_key_code) {
    end();
    return {.outcome = hint_outcome::cancel};
  }
  if (event.key_code == backspace_key_code) {
    if (typed_.empty()) {
      return {};
    }
    typed_.pop_back();
    return {.outcome = hint_outcome::update};
  }
  if (event.character == 0) {
    return {};
  }
  std::u32string candidate = typed_;
  candidate.push_back(to_lower(event.character));
  std::size_t matching = 0;
  std::size_t last = 0;
  for (std::size_t index = 0; index < labels_.size(); ++index) {
    if (starts_with(labels_[index], candidate)) {
      ++matching;
      last = index;
    }
  }
  if (matching == 0) {
    return {};  // not a label: ignored
  }
  typed_ = std::move(candidate);
  if (matching == 1) {
    end();
    return {.outcome = hint_outcome::activate, .index = last};
  }
  return {.outcome = hint_outcome::update};
}

}  // namespace spacehound::keynav
