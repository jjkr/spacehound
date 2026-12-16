// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#include <gtest/gtest.h>

#include <array>
#include <vector>

#include <spacehound/keynav.hpp>

namespace {

namespace keynav = spacehound::keynav;
using keynav::action;
using keynav::mode;

// --- helpers ---------------------------------------------------------------

constexpr std::uint16_t code_for(char32_t ch) {
  return static_cast<std::uint16_t>(100 + (ch & 0x3F));
}

auto down(char32_t ch) -> keynav::key_event {
  return keynav::key_event{.down = true, .character = ch, .key_code = code_for(ch)};
}

auto up(char32_t ch) -> keynav::key_event {
  return keynav::key_event{.down = false, .character = ch, .key_code = code_for(ch)};
}

auto escape_down() -> keynav::key_event {
  return keynav::key_event{.down = true, .character = 0x1B, .key_code = keynav::escape_key_code};
}

auto page(pid_t pid = 42) -> keynav::focus_context {
  return keynav::focus_context{.pid = pid, .kind = keynav::focus_kind::non_text, .rule = {}};
}

auto text_field(pid_t pid = 42) -> keynav::focus_context {
  return keynav::focus_context{.pid = pid, .kind = keynav::focus_kind::text_input, .rule = {}};
}

class engine_test : public ::testing::Test {
 protected:
  auto key(const keynav::key_event &event,
           const keynav::focus_context &focus,
           keynav::uncertain_policy policy = keynav::uncertain_policy::passthrough)
      -> keynav::decision {
    return engine.on_key(event, focus, keys, policy);
  }

  // A full press: key-down then key-up; returns the key-down decision.
  auto press(char32_t ch, const keynav::focus_context &focus) -> keynav::decision {
    auto result = key(down(ch), focus);
    (void)key(up(ch), focus);
    return result;
  }

  keynav::keymap keys = keynav::keymap::defaults();
  keynav::engine engine;
};

// --- actions and UTF-8 -----------------------------------------------------

TEST(keynav_tests, action_ids_round_trip) {
  for (int value = 0; value < static_cast<int>(keynav::action_count); ++value) {
    const auto act = static_cast<action>(value);
    EXPECT_EQ(keynav::parse_action_id(keynav::action_id(act)), act);
  }
  EXPECT_FALSE(keynav::parse_action_id("scroll_sideways").has_value());
}

TEST(keynav_tests, utf8_round_trips_and_rejects_bad_input) {
  const std::u32string text = U"jé€😀";
  const auto encoded = keynav::encode_utf8(text);
  EXPECT_EQ(keynav::decode_utf8(encoded), text);
  EXPECT_FALSE(keynav::decode_utf8("\xC3").has_value());
  EXPECT_FALSE(keynav::decode_utf8("\xC0\xAF").has_value());  // overlong
  EXPECT_FALSE(keynav::decode_utf8("\xED\xA0\x80").has_value());  // surrogate
}

// --- keymap ----------------------------------------------------------------

TEST(keynav_tests, default_keymap_has_every_action) {
  const auto keys = keynav::keymap::defaults();
  EXPECT_EQ(keys.bindings().size(), keynav::action_count);
  EXPECT_EQ(keys.lookup(U"j").kind, keynav::match_kind::complete);
  EXPECT_EQ(keys.lookup(U"j").act, action::scroll_down);
  EXPECT_EQ(keys.lookup(U"g").kind, keynav::match_kind::prefix);
  EXPECT_EQ(keys.lookup(U"gg").act, action::scroll_to_top);
  EXPECT_EQ(keys.lookup(U"G").act, action::scroll_to_bottom);
  EXPECT_EQ(keys.lookup(U"F").act, action::link_hints_new_tab);
  EXPECT_EQ(keys.lookup(U"x").kind, keynav::match_kind::none);
  EXPECT_EQ(keys.lookup(U"gx").kind, keynav::match_kind::none);
  EXPECT_TRUE(keys.starts_binding(U'g'));
  EXPECT_FALSE(keys.starts_binding(U'x'));
}

TEST(keynav_tests, keymap_rejects_conflicts_and_bad_sequences) {
  const std::array<keynav::binding, 7> bindings = {{
      {action::scroll_to_top, U"gg"},
      {action::scroll_down, U"g"},     // prefix of gg
      {action::scroll_up, U"ggx"},     // too long
      {action::scroll_left, U""},      // empty
      {action::scroll_right, U"\t"},   // not printable
      {action::link_hints, U"gg"},     // duplicate
      {action::link_hints_new_tab, U"ö"},
  }};
  std::vector<keynav::rejected_binding> rejected;
  const auto keys = keynav::keymap::build(bindings, &rejected);

  ASSERT_EQ(keys.bindings().size(), 2U);
  EXPECT_EQ(keys.lookup(U"ö").act, action::link_hints_new_tab);
  ASSERT_EQ(rejected.size(), 5U);
  EXPECT_EQ(rejected[0].action_id, "scroll_down");
  EXPECT_EQ(rejected[0].reason, "prefix conflict with scroll_to_top");
  EXPECT_EQ(rejected[1].reason, "too long");
  EXPECT_EQ(rejected[2].reason, "empty");
  EXPECT_EQ(rejected[3].reason, "not printable");
  EXPECT_EQ(rejected[4].reason, "duplicate of scroll_to_top");
}

// --- app rules -------------------------------------------------------------

TEST(keynav_tests, glob_matches_case_insensitively) {
  EXPECT_TRUE(keynav::glob_match("https://docs.google.com/*", "https://DOCS.google.com/doc/1"));
  EXPECT_TRUE(keynav::glob_match("*://mail.*/*", "https://mail.example.com/inbox"));
  EXPECT_TRUE(keynav::glob_match("a?c", "abc"));
  EXPECT_TRUE(keynav::glob_match("*", ""));
  EXPECT_FALSE(keynav::glob_match("a?c", "ac"));
  EXPECT_FALSE(keynav::glob_match("https://x.com/*", "https://y.com/"));
}

TEST(keynav_tests, rule_matches_exact_and_prefix_bundle_ids) {
  const keynav::app_rule exact{.match = "com.apple.Terminal"};
  const keynav::app_rule prefix{.match = "com.jetbrains.*"};
  const keynav::app_rule any{.match = "*"};
  EXPECT_TRUE(keynav::rule_matches_app(exact, "com.apple.terminal"));
  EXPECT_FALSE(keynav::rule_matches_app(exact, "com.apple.TerminalX"));
  EXPECT_TRUE(keynav::rule_matches_app(prefix, "com.jetbrains.intellij"));
  EXPECT_FALSE(keynav::rule_matches_app(prefix, "com.jetbrain"));
  EXPECT_TRUE(keynav::rule_matches_app(any, "com.apple.Safari"));
  EXPECT_FALSE(keynav::rule_matches_app(any, ""));
}

TEST(keynav_tests, builtin_rules_pass_terminals_through) {
  const auto builtins = keynav::builtin_rules();
  const auto terminal = keynav::resolve_rules({}, builtins, "com.apple.Terminal", "");
  EXPECT_TRUE(terminal.matched);
  EXPECT_TRUE(terminal.builtin);
  EXPECT_EQ(terminal.mode, keynav::app_mode::passthrough);
  EXPECT_EQ(keynav::resolve_rules({}, builtins, "com.jetbrains.pycharm", "").mode,
            keynav::app_mode::passthrough);

  const auto safari = keynav::resolve_rules({}, builtins, "com.apple.Safari", "https://example.com/");
  EXPECT_FALSE(safari.matched);
  EXPECT_EQ(safari.mode, keynav::app_mode::enabled);

  const auto docs =
      keynav::resolve_rules({}, builtins, "com.apple.Safari", "https://docs.google.com/document/d/1");
  EXPECT_EQ(docs.mode, keynav::app_mode::passthrough);
}

TEST(keynav_tests, user_rules_win_and_url_rules_beat_app_rules) {
  const std::vector<keynav::app_rule> user = {
      {.match = "com.apple.Terminal", .mode = keynav::app_mode::enabled},
      {.match = "com.google.Chrome", .mode = keynav::app_mode::enabled, .pass_keys = U"jk"},
      {.match = "com.google.Chrome",
       .url_pattern = "https://mail.google.com/*",
       .mode = keynav::app_mode::passthrough},
  };
  const auto builtins = keynav::builtin_rules();

  const auto terminal = keynav::resolve_rules(user, builtins, "com.apple.Terminal", "");
  EXPECT_EQ(terminal.mode, keynav::app_mode::enabled);
  EXPECT_FALSE(terminal.builtin);

  const auto mail =
      keynav::resolve_rules(user, builtins, "com.google.Chrome", "https://mail.google.com/mail/u/0");
  EXPECT_EQ(mail.mode, keynav::app_mode::passthrough);

  const auto other = keynav::resolve_rules(user, builtins, "com.google.Chrome", "https://example.com/");
  EXPECT_EQ(other.mode, keynav::app_mode::enabled);
  EXPECT_EQ(other.pass_keys, U"jk");
}

// --- classification --------------------------------------------------------

TEST(keynav_tests, classify_focus_roles) {
  using keynav::focus_kind;
  auto attrs = [](std::string role, std::string subrole = {}, bool editable = false) {
    return keynav::focus_attributes{
        .readable = true, .role = std::move(role), .subrole = std::move(subrole), .has_editable_ancestor = editable};
  };
  EXPECT_EQ(keynav::classify({}), focus_kind::unknown);
  EXPECT_EQ(keynav::classify(attrs("AXTextField")), focus_kind::text_input);
  EXPECT_EQ(keynav::classify(attrs("AXTextArea")), focus_kind::text_input);
  EXPECT_EQ(keynav::classify(attrs("AXComboBox")), focus_kind::text_input);
  EXPECT_EQ(keynav::classify(attrs("AXTextField", "AXSecureTextField")), focus_kind::text_input);
  // contenteditable in Chrome and Safari reports a group inside an editable.
  EXPECT_EQ(keynav::classify(attrs("AXGroup", "", true)), focus_kind::text_input);
  EXPECT_EQ(keynav::classify(attrs("AXWebArea")), focus_kind::non_text);
  EXPECT_EQ(keynav::classify(attrs("AXButton")), focus_kind::non_text);
  // Chrome's <select> reports a settable selection range; role decides.
  EXPECT_EQ(keynav::classify(attrs("AXPopUpButton")), focus_kind::non_text);
  EXPECT_EQ(keynav::classify(attrs("AXMenuItem")), focus_kind::menu);
  EXPECT_EQ(keynav::classify(attrs("AXApplication")), focus_kind::unknown);
  EXPECT_EQ(keynav::classify(attrs("")), focus_kind::unknown);
}

// --- engine ----------------------------------------------------------------

TEST_F(engine_test, bound_key_runs_and_swallows_down_and_up) {
  const auto result = key(down(U'j'), page());
  EXPECT_TRUE(result.swallow);
  EXPECT_EQ(result.command, action::scroll_down);
  EXPECT_EQ(result.effective, mode::normal);

  const auto repeat = key(keynav::key_event{.down = true, .character = U'j', .key_code = code_for(U'j'), .autorepeat = true},
                          page());
  EXPECT_TRUE(repeat.swallow);
  EXPECT_TRUE(repeat.repeat);
  EXPECT_FALSE(repeat.command.has_value());

  const auto release = key(up(U'j'), page());
  EXPECT_TRUE(release.swallow);
  EXPECT_EQ(release.released, action::scroll_down);
}

TEST_F(engine_test, unbound_keys_and_their_ups_pass) {
  EXPECT_FALSE(engine.needs_focus(down(U'x'), keys));
  EXPECT_FALSE(key(down(U'x'), page()).swallow);
  EXPECT_FALSE(key(up(U'x'), page()).swallow);
}

TEST_F(engine_test, modifier_chords_pass_without_focus) {
  auto event = down(U'j');
  event.command = true;
  EXPECT_FALSE(engine.needs_focus(event, keys));
  EXPECT_FALSE(key(event, page()).swallow);
  event.command = false;
  event.option = true;
  EXPECT_FALSE(key(event, page()).swallow);
  event.option = false;
  event.shift = true;
  event.character = U'G';
  EXPECT_EQ(key(event, page()).command, action::scroll_to_bottom);
}

TEST_F(engine_test, text_input_passes_bound_keys) {
  const auto result = key(down(U'j'), text_field());
  EXPECT_FALSE(result.swallow);
  EXPECT_EQ(result.effective, mode::insert_auto);
  EXPECT_FALSE(key(up(U'j'), text_field()).swallow);
}

TEST_F(engine_test, passthrough_rule_passes_bound_keys) {
  auto focus = page();
  focus.rule = keynav::rule_result{.mode = keynav::app_mode::passthrough, .matched = true};
  const auto result = key(down(U'f'), focus);
  EXPECT_FALSE(result.swallow);
  EXPECT_EQ(result.effective, mode::passthrough);
}

TEST_F(engine_test, pass_keys_reach_the_app) {
  auto focus = page();
  focus.rule = keynav::rule_result{.pass_keys = U"j", .matched = true};
  EXPECT_FALSE(key(down(U'j'), focus).swallow);
  EXPECT_EQ(key(down(U'k'), focus).command, action::scroll_up);
}

TEST_F(engine_test, uncertain_focus_follows_policy) {
  keynav::focus_context focus{.pid = 7, .kind = keynav::focus_kind::unknown};
  const auto passed = key(down(U'j'), focus, keynav::uncertain_policy::passthrough);
  EXPECT_FALSE(passed.swallow);
  EXPECT_EQ(passed.effective, mode::uncertain);

  const auto handled = key(down(U'k'), focus, keynav::uncertain_policy::normal);
  EXPECT_TRUE(handled.swallow);
  EXPECT_EQ(handled.command, action::scroll_up);
}

TEST_F(engine_test, menu_focus_passes_keys) {
  keynav::focus_context focus{.pid = 7, .kind = keynav::focus_kind::menu};
  const auto result = key(down(U'j'), focus);
  EXPECT_FALSE(result.swallow);
  EXPECT_EQ(result.effective, mode::menu);
}

TEST_F(engine_test, gg_waits_then_completes) {
  const auto first = press(U'g', page());
  EXPECT_TRUE(first.swallow);
  EXPECT_FALSE(first.command.has_value());
  EXPECT_EQ(first.effective, mode::pending);
  EXPECT_EQ(engine.pending(), U"g");

  EXPECT_TRUE(engine.needs_focus(down(U'g'), keys));
  const auto second = key(down(U'g'), page());
  EXPECT_EQ(second.command, action::scroll_to_top);
  EXPECT_TRUE(engine.pending().empty());
}

TEST_F(engine_test, broken_prefix_reinterprets_the_next_key) {
  (void)press(U'g', page());
  // `gj` is not bound: the `g` is dropped and `j` runs on its own.
  EXPECT_TRUE(engine.needs_focus(down(U'x'), keys));
  const auto result = key(down(U'j'), page());
  EXPECT_EQ(result.command, action::scroll_down);

  (void)press(U'g', page());
  const auto unbound = key(down(U'x'), page());
  EXPECT_FALSE(unbound.swallow);
  EXPECT_TRUE(engine.pending().empty());
}

TEST_F(engine_test, pending_prefix_is_dropped_on_app_switch_or_text_focus) {
  (void)press(U'g', page(1));
  EXPECT_EQ(key(down(U'g'), page(2)).effective, mode::pending);  // a new prefix in app 2
  (void)key(up(U'g'), page(2));
  EXPECT_FALSE(key(down(U'g'), text_field(2)).swallow);
  EXPECT_TRUE(engine.pending().empty());
}

TEST_F(engine_test, modifier_chord_cancels_pending) {
  (void)press(U'g', page());
  auto event = down(U'c');
  event.command = true;
  EXPECT_FALSE(key(event, page()).swallow);
  EXPECT_TRUE(engine.pending().empty());
}

TEST_F(engine_test, explicit_insert_until_escape) {
  const auto enter = press(U'i', page());
  EXPECT_TRUE(enter.swallow);
  EXPECT_EQ(enter.command, action::enter_insert_mode);
  EXPECT_EQ(engine.explicit_insert_pid(), 42);

  const auto typed = key(down(U'j'), page());
  EXPECT_FALSE(typed.swallow);
  EXPECT_EQ(typed.effective, mode::insert_explicit);
  (void)key(up(U'j'), page());

  EXPECT_TRUE(engine.needs_focus(escape_down(), keys));
  const auto leave = key(escape_down(), page());
  EXPECT_TRUE(leave.swallow);
  EXPECT_FALSE(engine.explicit_insert_pid().has_value());
  EXPECT_TRUE(key(keynav::key_event{.down = false, .key_code = keynav::escape_key_code}, page()).swallow);

  EXPECT_TRUE(key(down(U'j'), page()).swallow);
}

TEST_F(engine_test, escape_passes_when_not_in_explicit_insert) {
  EXPECT_FALSE(engine.needs_focus(escape_down(), keys));
  EXPECT_FALSE(key(escape_down(), page()).swallow);
}

TEST_F(engine_test, explicit_insert_ends_when_the_app_changes) {
  (void)press(U'i', page(1));
  EXPECT_TRUE(key(down(U'j'), page(2)).swallow);
  EXPECT_FALSE(engine.explicit_insert_pid().has_value());
}

TEST_F(engine_test, lost_key_up_does_not_stick) {
  (void)key(down(U'j'), page());
  // The key-up never arrived (e.g. the tap was disabled); a fresh press works.
  const auto again = key(down(U'j'), page());
  EXPECT_TRUE(again.swallow);
  EXPECT_EQ(again.command, action::scroll_down);
}

TEST_F(engine_test, key_up_after_focus_moves_to_text_is_still_swallowed) {
  (void)key(down(U'f'), page());
  // Hint mode would move focus to a text field; the f key-up must not leak.
  EXPECT_TRUE(key(up(U'f'), text_field()).swallow);
}

TEST_F(engine_test, reset_clears_state) {
  (void)press(U'g', page());
  (void)press(U'i', page(9));
  (void)key(down(U'j'), page());
  engine.reset();
  EXPECT_TRUE(engine.pending().empty());
  EXPECT_FALSE(engine.explicit_insert_pid().has_value());
  EXPECT_FALSE(key(up(U'j'), page()).swallow);
}

}  // namespace
