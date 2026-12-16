// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#include <spacehound/keynav.hpp>

#include <algorithm>
#include <array>
#include <cctype>
#include <utility>

namespace spacehound::keynav {
namespace {

struct action_name final {
  action value;
  std::string_view id;
};

constexpr std::array<action_name, action_count> action_names = {{
    {action::scroll_down, "scroll_down"},
    {action::scroll_up, "scroll_up"},
    {action::scroll_left, "scroll_left"},
    {action::scroll_right, "scroll_right"},
    {action::scroll_half_page_down, "scroll_half_page_down"},
    {action::scroll_half_page_up, "scroll_half_page_up"},
    {action::scroll_to_top, "scroll_to_top"},
    {action::scroll_to_bottom, "scroll_to_bottom"},
    {action::link_hints, "link_hints"},
    {action::link_hints_new_tab, "link_hints_new_tab"},
    {action::enter_insert_mode, "enter_insert_mode"},
}};

auto ascii_lower(char ch) -> char {
  return static_cast<char>(std::tolower(static_cast<unsigned char>(ch)));
}

auto iequals(std::string_view lhs, std::string_view rhs) -> bool {
  return lhs.size() == rhs.size() &&
         std::equal(lhs.begin(), lhs.end(), rhs.begin(),
                    [](char a, char b) { return ascii_lower(a) == ascii_lower(b); });
}

auto is_printable(char32_t ch) -> bool {
  return ch >= 0x20 && ch != 0x7F && !(ch >= 0x80 && ch < 0xA0) && ch <= 0x10FFFF &&
         !(ch >= 0xD800 && ch <= 0xDFFF);
}

auto starts_with(std::u32string_view text, std::u32string_view prefix) -> bool {
  return text.size() >= prefix.size() && text.substr(0, prefix.size()) == prefix;
}

auto rule(std::string_view match, app_mode mode, std::string_view url = {}) -> app_rule {
  return app_rule{
      .match = std::string{match},
      .url_pattern = std::string{url},
      .mode = mode,
      .pass_keys = {},
  };
}

}  // namespace

// ---------------------------------------------------------------------------
// Actions and UTF-8

auto action_id(action value) noexcept -> std::string_view {
  for (const auto &entry : action_names) {
    if (entry.value == value) {
      return entry.id;
    }
  }
  return "unknown";
}

auto parse_action_id(std::string_view id) noexcept -> std::optional<action> {
  for (const auto &entry : action_names) {
    if (entry.id == id) {
      return entry.value;
    }
  }
  return std::nullopt;
}

auto decode_utf8(std::string_view text) -> std::optional<sequence> {
  sequence result;
  std::size_t index = 0;
  while (index < text.size()) {
    const auto lead = static_cast<unsigned char>(text[index]);
    std::size_t length = 0;
    char32_t value = 0;
    if (lead < 0x80) {
      length = 1;
      value = lead;
    } else if ((lead & 0xE0) == 0xC0) {
      length = 2;
      value = lead & 0x1F;
    } else if ((lead & 0xF0) == 0xE0) {
      length = 3;
      value = lead & 0x0F;
    } else if ((lead & 0xF8) == 0xF0) {
      length = 4;
      value = lead & 0x07;
    } else {
      return std::nullopt;
    }
    if (index + length > text.size()) {
      return std::nullopt;
    }
    for (std::size_t i = 1; i < length; ++i) {
      const auto continuation = static_cast<unsigned char>(text[index + i]);
      if ((continuation & 0xC0) != 0x80) {
        return std::nullopt;
      }
      value = (value << 6) | (continuation & 0x3F);
    }
    constexpr std::array<char32_t, 5> minimum = {0, 0, 0x80, 0x800, 0x10000};
    if (value < minimum[length] || value > 0x10FFFF || (value >= 0xD800 && value <= 0xDFFF)) {
      return std::nullopt;
    }
    result.push_back(value);
    index += length;
  }
  return result;
}

auto encode_utf8(std::u32string_view text) -> std::string {
  std::string result;
  for (const char32_t ch : text) {
    if (ch < 0x80) {
      result.push_back(static_cast<char>(ch));
    } else if (ch < 0x800) {
      result.push_back(static_cast<char>(0xC0 | (ch >> 6)));
      result.push_back(static_cast<char>(0x80 | (ch & 0x3F)));
    } else if (ch < 0x10000) {
      result.push_back(static_cast<char>(0xE0 | (ch >> 12)));
      result.push_back(static_cast<char>(0x80 | ((ch >> 6) & 0x3F)));
      result.push_back(static_cast<char>(0x80 | (ch & 0x3F)));
    } else {
      result.push_back(static_cast<char>(0xF0 | (ch >> 18)));
      result.push_back(static_cast<char>(0x80 | ((ch >> 12) & 0x3F)));
      result.push_back(static_cast<char>(0x80 | ((ch >> 6) & 0x3F)));
      result.push_back(static_cast<char>(0x80 | (ch & 0x3F)));
    }
  }
  return result;
}

// ---------------------------------------------------------------------------
// Keymap

auto keymap::defaults() -> keymap {
  static const std::array<binding, action_count> bindings = {{
      {action::scroll_down, U"j"},
      {action::scroll_up, U"k"},
      {action::scroll_left, U"h"},
      {action::scroll_right, U"l"},
      {action::scroll_half_page_down, U"d"},
      {action::scroll_half_page_up, U"u"},
      {action::scroll_to_top, U"gg"},
      {action::scroll_to_bottom, U"G"},
      {action::link_hints, U"f"},
      {action::link_hints_new_tab, U"F"},
      {action::enter_insert_mode, U"i"},
  }};
  return build(bindings);
}

auto keymap::build(std::span<const binding> bindings, std::vector<rejected_binding> *rejected)
    -> keymap {
  keymap result;
  auto reject = [&](const binding &value, std::string reason) {
    if (rejected != nullptr) {
      rejected->push_back(rejected_binding{
          .action_id = std::string{action_id(value.act)},
          .keys = encode_utf8(value.keys),
          .reason = std::move(reason),
      });
    }
  };
  for (const auto &value : bindings) {
    if (value.keys.empty()) {
      reject(value, "empty");
      continue;
    }
    if (value.keys.size() > max_sequence_length) {
      reject(value, "too long");
      continue;
    }
    if (!std::ranges::all_of(value.keys, is_printable)) {
      reject(value, "not printable");
      continue;
    }
    const auto conflict = std::ranges::find_if(result.bindings_, [&](const binding &existing) {
      return starts_with(existing.keys, value.keys) || starts_with(value.keys, existing.keys);
    });
    if (conflict != result.bindings_.end()) {
      reject(value, conflict->keys == value.keys ? "duplicate of " + std::string{action_id(conflict->act)}
                                                 : "prefix conflict with " +
                                                       std::string{action_id(conflict->act)});
      continue;
    }
    result.bindings_.push_back(value);
  }
  return result;
}

auto keymap::lookup(std::u32string_view keys) const -> match {
  if (keys.empty()) {
    return {};
  }
  match result;
  for (const auto &value : bindings_) {
    if (value.keys == keys) {
      return match{.kind = match_kind::complete, .act = value.act};
    }
    if (starts_with(value.keys, keys)) {
      result.kind = match_kind::prefix;
    }
  }
  return result;
}

auto keymap::starts_binding(char32_t key) const -> bool {
  return std::ranges::any_of(bindings_,
                             [&](const binding &value) { return value.keys.front() == key; });
}

// ---------------------------------------------------------------------------
// App rules

auto builtin_rules() -> std::span<const app_rule> {
  static const std::vector<app_rule> rules = {
      // Terminals
      rule("com.apple.Terminal", app_mode::passthrough),
      rule("com.googlecode.iterm2", app_mode::passthrough),
      rule("com.mitchellh.ghostty", app_mode::passthrough),
      rule("com.github.wez.wezterm", app_mode::passthrough),
      rule("org.alacritty", app_mode::passthrough),
      rule("net.kovidgoyal.kitty", app_mode::passthrough),
      rule("dev.warp.Warp-Stable", app_mode::passthrough),
      // Editors and IDEs with their own key handling (and vim modes)
      rule("com.microsoft.VSCode", app_mode::passthrough),
      rule("com.microsoft.VSCodeInsiders", app_mode::passthrough),
      rule("com.todesktop.230313mzl4w4u92", app_mode::passthrough),  // Cursor
      rule("dev.zed.Zed", app_mode::passthrough),
      rule("com.jetbrains.*", app_mode::passthrough),
      rule("org.vim.MacVim", app_mode::passthrough),
      rule("com.neovide.neovide", app_mode::passthrough),
      rule("org.gnu.Emacs", app_mode::passthrough),
      // Remote desktops and virtual machines
      rule("com.apple.ScreenSharing", app_mode::passthrough),
      rule("com.microsoft.rdc.macos", app_mode::passthrough),
      rule("com.parallels.desktop.console", app_mode::passthrough),
      rule("com.vmware.fusion", app_mode::passthrough),
      rule("com.utmapp.UTM", app_mode::passthrough),
  };
  static const std::vector<app_rule> all = [] {
    auto result = rules;
    // Canvas web apps whose focused element looks like a page: Google Docs,
    // Sheets and Slides (all under docs.google.com), and Figma. Per browser,
    // so other apps never pay for reading a URL.
    for (const auto bundle : browser_bundle_ids()) {
      result.push_back(rule(bundle, app_mode::passthrough, "https://docs.google.com/*"));
      result.push_back(rule(bundle, app_mode::passthrough, "https://www.figma.com/*"));
    }
    return result;
  }();
  return all;
}

auto browser_bundle_ids() -> std::span<const std::string_view> {
  static constexpr std::array<std::string_view, 17> ids = {
      "com.apple.Safari",
      "com.apple.SafariTechnologyPreview",
      "com.google.Chrome",
      "com.google.Chrome.beta",
      "com.google.Chrome.canary",
      "org.chromium.Chromium",
      "org.mozilla.firefox",
      "org.mozilla.firefoxdeveloperedition",
      "org.mozilla.nightly",
      "com.microsoft.edgemac",
      "com.brave.Browser",
      "company.thebrowser.Browser",  // Arc
      "company.thebrowser.dia",
      "com.vivaldi.Vivaldi",
      "com.operasoftware.Opera",
      "com.kagi.kagimacOS",  // Orion
      "app.zen-browser.zen",
  };
  return ids;
}

auto rules_need_url(std::span<const app_rule> user_rules,
                    std::span<const app_rule> builtins,
                    std::string_view bundle_id) -> bool {
  const auto needs = [&](std::span<const app_rule> rules) {
    return std::ranges::any_of(rules, [&](const app_rule &value) {
      return !value.url_pattern.empty() && rule_matches_app(value, bundle_id);
    });
  };
  return needs(user_rules) || needs(builtins);
}

auto glob_match(std::string_view pattern, std::string_view text) -> bool {
  std::size_t p = 0;
  std::size_t t = 0;
  std::size_t star = std::string_view::npos;
  std::size_t resume = 0;
  while (t < text.size()) {
    if (p < pattern.size() && (pattern[p] == '?' || ascii_lower(pattern[p]) == ascii_lower(text[t]))) {
      ++p;
      ++t;
    } else if (p < pattern.size() && pattern[p] == '*') {
      star = p++;
      resume = t;
    } else if (star != std::string_view::npos) {
      p = star + 1;
      t = ++resume;
    } else {
      return false;
    }
  }
  while (p < pattern.size() && pattern[p] == '*') {
    ++p;
  }
  return p == pattern.size();
}

auto rule_matches_app(const app_rule &value, std::string_view bundle_id) -> bool {
  if (value.match.empty() || bundle_id.empty()) {
    return false;
  }
  if (value.match.back() == '*') {
    const auto prefix = std::string_view{value.match}.substr(0, value.match.size() - 1);
    return bundle_id.size() >= prefix.size() && iequals(bundle_id.substr(0, prefix.size()), prefix);
  }
  return iequals(value.match, bundle_id);
}

auto resolve_rules(std::span<const app_rule> user_rules,
                   std::span<const app_rule> builtins,
                   std::string_view bundle_id,
                   std::string_view url) -> rule_result {
  auto find = [&](std::span<const app_rule> rules, bool with_url) -> const app_rule * {
    for (const auto &value : rules) {
      if (value.url_pattern.empty() == with_url || !rule_matches_app(value, bundle_id)) {
        continue;
      }
      if (with_url && (url.empty() || !glob_match(value.url_pattern, url))) {
        continue;
      }
      return &value;
    }
    return nullptr;
  };
  const std::array<std::pair<std::span<const app_rule>, bool>, 4> tiers = {{
      {user_rules, true},
      {user_rules, false},
      {builtins, true},
      {builtins, false},
  }};
  for (std::size_t tier = 0; tier < tiers.size(); ++tier) {
    if (const auto *found = find(tiers[tier].first, tiers[tier].second)) {
      return rule_result{
          .mode = found->mode,
          .pass_keys = found->pass_keys,
          .matched = true,
          .builtin = tier >= 2,
      };
    }
  }
  return {};
}

// ---------------------------------------------------------------------------
// Focus classification

auto focus_kind_name(focus_kind kind) noexcept -> std::string_view {
  switch (kind) {
    case focus_kind::text_input:
      return "text-input";
    case focus_kind::non_text:
      return "non-text";
    case focus_kind::menu:
      return "menu";
    case focus_kind::unknown:
      return "unknown";
  }
  return "unknown";
}

auto classify(const focus_attributes &attributes) -> focus_kind {
  if (!attributes.readable) {
    return focus_kind::unknown;
  }
  const auto &role = attributes.role;
  if (role == "AXTextField" || role == "AXTextArea" || role == "AXComboBox" ||
      role == "AXSearchField" || attributes.subrole == "AXSecureTextField" ||
      attributes.subrole == "AXSearchField" || attributes.has_editable_ancestor) {
    return focus_kind::text_input;
  }
  if (role == "AXMenu" || role == "AXMenuItem" || role == "AXMenuBarItem") {
    return focus_kind::menu;
  }
  if (role.empty() || role == "AXApplication") {
    return focus_kind::unknown;
  }
  return focus_kind::non_text;
}

// ---------------------------------------------------------------------------
// Engine

auto is_menu_action(action value) noexcept -> bool {
  switch (value) {
    case action::scroll_down:
    case action::scroll_up:
    case action::scroll_left:
    case action::scroll_right:
    case action::link_hints:
    case action::link_hints_new_tab:
      return true;
    default:
      return false;
  }
}

auto menu_arrow_key_code(action value) noexcept -> std::uint16_t {
  switch (value) {
    case action::scroll_down:
      return 125;  // kVK_DownArrow
    case action::scroll_up:
      return 126;  // kVK_UpArrow
    case action::scroll_left:
      return 123;  // kVK_LeftArrow
    case action::scroll_right:
      return 124;  // kVK_RightArrow
    default:
      return 0;
  }
}

auto mode_name(mode value) noexcept -> std::string_view {
  switch (value) {
    case mode::off:
      return "off";
    case mode::passthrough:
      return "passthrough";
    case mode::normal:
      return "normal";
    case mode::pending:
      return "pending";
    case mode::insert_auto:
      return "insert-auto";
    case mode::insert_explicit:
      return "insert-explicit";
    case mode::menu:
      return "menu";
    case mode::uncertain:
      return "uncertain";
  }
  return "unknown";
}

auto engine::needs_focus(const key_event &event, const keymap &keys) const -> bool {
  if (!event.down || event.command || event.control || event.option) {
    return false;
  }
  if (held_.contains(event.key_code)) {
    return false;
  }
  if (event.autorepeat) {
    return false;
  }
  return !pending_.empty() || (event.character != 0 && keys.starts_binding(event.character)) ||
         (insert_pid_.has_value() && event.key_code == escape_key_code);
}

auto engine::on_key(const key_event &event,
                    const focus_context &focus,
                    const keymap &keys,
                    uncertain_policy policy) -> decision {
  if (!event.down) {
    const auto held = held_.find(event.key_code);
    if (held == held_.end()) {
      return decision{.effective = mode::normal};
    }
    const bool in_menu = held_in_menu_.erase(event.key_code) > 0;
    decision result{.swallow = true, .released = held->second, .effective = in_menu ? mode::menu : mode::normal};
    held_.erase(held);
    return result;
  }

  if (const auto held = held_.find(event.key_code); held != held_.end()) {
    if (event.autorepeat) {
      return decision{.swallow = true,
                      .repeat = true,
                      .repeating = held->second,
                      .effective = held_in_menu_.contains(event.key_code) ? mode::menu : mode::normal};
    }
    held_.erase(held);  // its key-up was lost
    held_in_menu_.erase(event.key_code);
  }

  if (event.command || event.control || event.option) {
    pending_.clear();
    return decision{.effective = mode::normal};
  }
  if (event.autorepeat || !needs_focus(event, keys)) {
    return decision{.effective = insert_pid_ ? mode::insert_explicit : mode::normal};
  }
  return decide_down(event, focus, keys, policy);
}

auto engine::decide_down(const key_event &event,
                         const focus_context &focus,
                         const keymap &keys,
                         uncertain_policy policy) -> decision {
  if (focus.pid != pending_pid_) {
    pending_.clear();
  }
  if (insert_pid_.has_value() && *insert_pid_ != focus.pid) {
    insert_pid_.reset();
  }

  if (focus.kind == focus_kind::menu) {
    // An open menu has the keyboard, whatever the app's rule: even in a
    // terminal, j in a menu means down.
    return run_menu_binding(event, keys);
  }
  if (focus.rule.mode == app_mode::passthrough) {
    pending_.clear();
    return decision{.effective = mode::passthrough};
  }
  if (insert_pid_.has_value()) {
    if (event.key_code == escape_key_code) {
      insert_pid_.reset();
      held_[event.key_code] = std::nullopt;
      return decision{.swallow = true, .effective = mode::normal};
    }
    return decision{.effective = mode::insert_explicit};
  }
  switch (focus.kind) {
    case focus_kind::text_input:
      pending_.clear();
      return decision{.effective = mode::insert_auto};
    case focus_kind::menu:
      return run_menu_binding(event, keys);
    case focus_kind::unknown:
      if (policy == uncertain_policy::passthrough) {
        pending_.clear();
        return decision{.effective = mode::uncertain};
      }
      break;
    case focus_kind::non_text:
      break;
  }
  if (pending_.empty() && event.character != 0 &&
      focus.rule.pass_keys.find(event.character) != sequence::npos) {
    return decision{.effective = mode::normal};
  }
  return run_binding(event, focus, keys);
}

auto engine::run_binding(const key_event &event, const focus_context &focus, const keymap &keys)
    -> decision {
  if (event.character == 0) {
    pending_.clear();
    return decision{.effective = mode::normal};
  }
  sequence typed = pending_;
  typed.push_back(event.character);
  const auto found = keys.lookup(typed);
  switch (found.kind) {
    case match_kind::complete: {
      pending_.clear();
      held_[event.key_code] = found.act;
      if (found.act == action::enter_insert_mode) {
        insert_pid_ = focus.pid;
        return decision{.swallow = true, .command = found.act, .effective = mode::insert_explicit};
      }
      return decision{.swallow = true, .command = found.act, .effective = mode::normal};
    }
    case match_kind::prefix:
      pending_ = std::move(typed);
      pending_pid_ = focus.pid;
      held_[event.key_code] = std::nullopt;
      return decision{.swallow = true, .effective = mode::pending};
    case match_kind::none:
      if (!pending_.empty()) {
        // The pending prefix is abandoned; this key stands on its own.
        pending_.clear();
        return run_binding(event, focus, keys);
      }
      return decision{.effective = mode::normal};
  }
  return decision{.effective = mode::normal};
}

// One key, no sequences: a pending prefix is dropped, and keys that start a
// longer binding (g of gg) reach the menu, whose type-select wants letters.
auto engine::run_menu_binding(const key_event &event, const keymap &keys) -> decision {
  pending_.clear();
  if (event.character == 0) {
    return decision{.effective = mode::menu};
  }
  const auto found = keys.lookup(sequence{event.character});
  if (found.kind != match_kind::complete || !found.act || !is_menu_action(*found.act)) {
    return decision{.effective = mode::menu};
  }
  held_[event.key_code] = found.act;
  held_in_menu_[event.key_code] = true;
  return decision{.swallow = true, .command = found.act, .effective = mode::menu};
}

void engine::reset() {
  pending_.clear();
  pending_pid_ = 0;
  insert_pid_.reset();
  held_.clear();
  held_in_menu_.clear();
}

}  // namespace spacehound::keynav
