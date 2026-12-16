// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

// Keyboard navigation: the pure parts (key bindings, app rules, focus
// classification and the mode state machine). Nothing here talks to the
// window server or accessibility, so all of it is unit-testable. See
// docs/keyboard-navigation.md.

#pragma once

#include <sys/types.h>

#include <cstdint>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <unordered_map>
#include <vector>

namespace spacehound::keynav {

// ---------------------------------------------------------------------------
// Actions and key sequences

enum class action {
  scroll_down,
  scroll_up,
  scroll_left,
  scroll_right,
  scroll_half_page_down,
  scroll_half_page_up,
  scroll_to_top,
  scroll_to_bottom,
  link_hints,
  link_hints_new_tab,
  enter_insert_mode,
};

inline constexpr std::size_t action_count = 11;

// The settings id of an action, e.g. "scroll_down".
[[nodiscard]] auto action_id(action value) noexcept -> std::string_view;
[[nodiscard]] auto parse_action_id(std::string_view id) noexcept -> std::optional<action>;

// A key sequence is the characters the keys produce in the current layout.
using sequence = std::u32string;

// Decodes UTF-8; nullopt when the input is not valid UTF-8.
[[nodiscard]] auto decode_utf8(std::string_view text) -> std::optional<sequence>;
[[nodiscard]] auto encode_utf8(std::u32string_view text) -> std::string;

// ---------------------------------------------------------------------------
// Keymap

struct binding final {
  action act = action::scroll_down;
  sequence keys;

  [[nodiscard]] auto operator==(const binding &) const -> bool = default;
};

struct rejected_binding final {
  std::string action_id;
  std::string keys;  // UTF-8
  std::string reason;

  [[nodiscard]] auto operator==(const rejected_binding &) const -> bool = default;
};

enum class match_kind {
  none,      // no binding starts with the sequence
  prefix,    // a longer binding starts with it
  complete,  // it is a whole binding
};

struct match final {
  match_kind kind = match_kind::none;
  std::optional<action> act;
};

class keymap final {
 public:
  // Maximum length of a key sequence.
  static constexpr std::size_t max_sequence_length = 2;

  // The Vimium-style defaults (docs/keyboard-navigation.md §2.2).
  [[nodiscard]] static auto defaults() -> keymap;

  // Builds a keymap from bindings in order. A binding is rejected (and
  // reported) when it is empty, too long, contains a non-printable character,
  // repeats an earlier sequence, or is a prefix of an earlier one or has an
  // earlier one as its prefix (`g` and `gg` cannot both be bound).
  [[nodiscard]] static auto build(std::span<const binding> bindings,
                                  std::vector<rejected_binding> *rejected = nullptr) -> keymap;

  [[nodiscard]] auto lookup(std::u32string_view keys) const -> match;
  // Whether any binding starts with `key`.
  [[nodiscard]] auto starts_binding(char32_t key) const -> bool;
  [[nodiscard]] auto bindings() const -> std::span<const binding> { return bindings_; }

  [[nodiscard]] auto operator==(const keymap &) const -> bool = default;

 private:
  std::vector<binding> bindings_;
};

// ---------------------------------------------------------------------------
// App rules

enum class app_mode {
  enabled,
  passthrough,
};

struct app_rule final {
  // Bundle id, or a prefix ending in `*` ("com.jetbrains.*"). Case-insensitive.
  std::string match;
  // Optional glob (`*`, `?`) over the page URL in browsers. Case-insensitive.
  std::string url_pattern;
  app_mode mode = app_mode::enabled;
  // Keys that pass through to the app even in normal mode.
  sequence pass_keys;

  [[nodiscard]] auto operator==(const app_rule &) const -> bool = default;
};

struct rule_result final {
  app_mode mode = app_mode::enabled;
  sequence pass_keys;
  bool matched = false;
  bool builtin = false;

  [[nodiscard]] auto operator==(const rule_result &) const -> bool = default;
};

// Terminals, editors with their own key handling, remote/VM viewers, and
// canvas web apps (Google Docs, Sheets and Slides, Figma) in the browsers.
[[nodiscard]] auto builtin_rules() -> std::span<const app_rule>;

// Bundle ids of the web browsers the built-in URL rules cover.
[[nodiscard]] auto browser_bundle_ids() -> std::span<const std::string_view>;

// Whether resolving rules for this app can depend on the page URL: some user
// or built-in rule with a URL pattern matches it.
[[nodiscard]] auto rules_need_url(std::span<const app_rule> user_rules,
                                  std::span<const app_rule> builtins,
                                  std::string_view bundle_id) -> bool;

[[nodiscard]] auto glob_match(std::string_view pattern, std::string_view text) -> bool;
[[nodiscard]] auto rule_matches_app(const app_rule &rule, std::string_view bundle_id) -> bool;

// User rules win over built-ins; within each, a rule with a matching URL
// pattern wins over an app-wide one; otherwise the first match in order.
[[nodiscard]] auto resolve_rules(std::span<const app_rule> user_rules,
                                 std::span<const app_rule> builtins,
                                 std::string_view bundle_id,
                                 std::string_view url) -> rule_result;

// ---------------------------------------------------------------------------
// Focus classification

enum class focus_kind {
  text_input,  // keys must reach the app
  non_text,    // normal mode applies
  menu,        // a menu has keyboard focus
  unknown,     // could not tell: the uncertain-focus policy applies
};

[[nodiscard]] auto focus_kind_name(focus_kind kind) noexcept -> std::string_view;

// What one accessibility read of the focused element returned.
struct focus_attributes final {
  bool readable = false;
  std::string role;
  std::string subrole;
  bool has_editable_ancestor = false;
};

[[nodiscard]] auto classify(const focus_attributes &attributes) -> focus_kind;

// ---------------------------------------------------------------------------
// Engine

enum class mode {
  off,               // feature disabled
  passthrough,       // app rule says hands off
  normal,            // bound keys are handled
  pending,           // waiting for the rest of a sequence (`g` of `gg`)
  insert_auto,       // focus is a text input
  insert_explicit,   // the user pressed `i`
  menu,              // a menu is open: j/k/h/l are arrow keys, f hints its items
  uncertain,         // focus unknown and the policy passes keys through
};

[[nodiscard]] auto mode_name(mode value) noexcept -> std::string_view;

enum class uncertain_policy {
  passthrough,
  normal,
};

struct key_event final {
  bool down = true;
  char32_t character = 0;  // what the key types in the current layout; 0 if none
  std::uint16_t key_code = 0;
  bool command = false;
  bool control = false;
  bool option = false;
  bool shift = false;
  bool autorepeat = false;
};

// The focus as seen for one key.
struct focus_context final {
  pid_t pid = 0;
  focus_kind kind = focus_kind::unknown;
  rule_result rule;
};

struct decision final {
  bool swallow = false;
  // Set when a binding completed on this key-down.
  std::optional<action> command;
  // Set on the key-up of a key whose key-down ran `command` (ends a held scroll).
  std::optional<action> released;
  // An autorepeat of a held, swallowed key.
  bool repeat = false;
  // On a repeat: the action the key's key-down ran, if any.
  std::optional<action> repeating;
  mode effective = mode::off;

  [[nodiscard]] auto operator==(const decision &) const -> bool = default;
};

inline constexpr std::uint16_t escape_key_code = 53;

// In menu mode only these bindings run (the scroll directions as arrow keys,
// and hints on the menu's items); every other key goes to the menu.
[[nodiscard]] auto is_menu_action(action value) noexcept -> bool;

// The arrow key a scroll direction means in a menu; 0 for other actions.
[[nodiscard]] auto menu_arrow_key_code(action value) noexcept -> std::uint16_t;

class engine final {
 public:
  // Whether this key-down needs the focus to be decided. Keys that can never
  // be swallowed (modifier chords, keys with no binding while nothing is
  // pending or held) are passed without the accessibility read.
  [[nodiscard]] auto needs_focus(const key_event &event, const keymap &keys) const -> bool;

  // Decides a key. `focus` is only read when needs_focus() was true for a
  // key-down; key-ups never need it.
  auto on_key(const key_event &event,
              const focus_context &focus,
              const keymap &keys,
              uncertain_policy policy) -> decision;

  // The feature was turned off or reconfigured: drop all transient state.
  void reset();

  [[nodiscard]] auto pending() const -> std::u32string_view { return pending_; }
  [[nodiscard]] auto explicit_insert_pid() const -> std::optional<pid_t> { return insert_pid_; }
  // Ends insert mode: the keynav_leave_insert hotkey, or another app came
  // forward (insert mode ends even if the user comes back before typing).
  void leave_insert() { insert_pid_.reset(); }

 private:
  auto decide_down(const key_event &event,
                   const focus_context &focus,
                   const keymap &keys,
                   uncertain_policy policy) -> decision;
  auto run_binding(const key_event &event, const focus_context &focus, const keymap &keys) -> decision;
  auto run_menu_binding(const key_event &event, const keymap &keys) -> decision;

  sequence pending_;
  pid_t pending_pid_ = 0;
  std::optional<pid_t> insert_pid_;
  // Key codes whose key-down was swallowed, until their key-up, with the
  // action the key-down ran (if any).
  std::unordered_map<std::uint16_t, std::optional<action>> held_;
  // Of those, the ones whose key-down ran in menu mode.
  std::unordered_map<std::uint16_t, bool> held_in_menu_;
};

}  // namespace spacehound::keynav
