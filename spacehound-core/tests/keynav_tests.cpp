// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#include <gtest/gtest.h>

#include <algorithm>
#include <array>
#include <vector>

#include <spacehound/keynav.hpp>
#include <spacehound/keynav_hints.hpp>
#include <spacehound/keynav_scroll.hpp>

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
  EXPECT_EQ(keys.lookup(U"o").act, action::link_hints);
  EXPECT_EQ(keys.lookup(U"O").act, action::link_hints_new_tab);
  EXPECT_EQ(keys.lookup(U"f").kind, keynav::match_kind::none);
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
  EXPECT_EQ(keynav::resolve_rules({}, builtins, "com.google.Chrome", "https://www.figma.com/design/x").mode,
            keynav::app_mode::passthrough);
  EXPECT_EQ(keynav::resolve_rules({}, builtins, "org.mozilla.firefox", "https://docs.google.com/spreadsheets/d/2")
                .mode,
            keynav::app_mode::passthrough);
}

TEST(keynav_tests, only_browsers_and_url_rule_apps_need_a_url) {
  const auto builtins = keynav::builtin_rules();
  EXPECT_TRUE(keynav::rules_need_url({}, builtins, "com.apple.Safari"));
  EXPECT_TRUE(keynav::rules_need_url({}, builtins, "com.google.Chrome"));
  EXPECT_FALSE(keynav::rules_need_url({}, builtins, "com.apple.TextEdit"));
  EXPECT_FALSE(keynav::rules_need_url({}, builtins, "com.apple.Terminal"));
  // A built-in URL rule never fires in a non-browser, even with a URL.
  EXPECT_FALSE(keynav::resolve_rules({}, builtins, "md.obsidian", "https://docs.google.com/x").matched);

  const std::vector<keynav::app_rule> user = {
      {.match = "md.obsidian", .url_pattern = "app://*", .mode = keynav::app_mode::passthrough},
  };
  EXPECT_TRUE(keynav::rules_need_url(user, builtins, "md.obsidian"));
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
  EXPECT_EQ(repeat.repeating, action::scroll_down);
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
  const auto result = key(down(U'o'), focus);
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

TEST_F(engine_test, menu_mode_maps_directions_and_hints) {
  keynav::focus_context focus{.pid = 7, .kind = keynav::focus_kind::menu};
  const auto down_key = key(down(U'j'), focus);
  EXPECT_TRUE(down_key.swallow);
  EXPECT_EQ(down_key.command, action::scroll_down);
  EXPECT_EQ(down_key.effective, mode::menu);
  EXPECT_EQ(keynav::menu_arrow_key_code(*down_key.command), 125);

  const auto repeat = key(keynav::key_event{.down = true, .character = U'j', .key_code = code_for(U'j'), .autorepeat = true},
                          focus);
  EXPECT_TRUE(repeat.swallow);
  EXPECT_EQ(repeat.repeating, action::scroll_down);
  EXPECT_EQ(repeat.effective, mode::menu);
  const auto release = key(up(U'j'), focus);
  EXPECT_TRUE(release.swallow);
  EXPECT_EQ(release.effective, mode::menu);

  EXPECT_EQ(press(U'o', focus).command, action::link_hints);
  EXPECT_EQ(keynav::menu_arrow_key_code(action::link_hints), 0);
  EXPECT_EQ(press(U'l', focus).command, action::scroll_right);
}

TEST_F(engine_test, menu_mode_passes_everything_else) {
  keynav::focus_context focus{.pid = 7, .kind = keynav::focus_kind::menu};
  for (const char32_t ch : {U'g', U'G', U'd', U'u', U'i', U'x'}) {
    const auto result = key(down(ch), focus);
    EXPECT_FALSE(result.swallow) << static_cast<char>(ch);
    if (ch != U'x') {  // unbound keys pass without reading focus
      EXPECT_EQ(result.effective, mode::menu) << static_cast<char>(ch);
    }
    EXPECT_FALSE(key(up(ch), focus).swallow);
  }
  EXPECT_TRUE(engine.pending().empty());
}

TEST_F(engine_test, menu_mode_wins_over_passthrough_rules) {
  keynav::focus_context focus{.pid = 7, .kind = keynav::focus_kind::menu};
  focus.rule = keynav::rule_result{.mode = keynav::app_mode::passthrough, .matched = true};
  EXPECT_EQ(press(U'k', focus).command, action::scroll_up);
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

TEST_F(engine_test, explicit_insert_until_left) {
  const auto enter = press(U'i', page());
  EXPECT_TRUE(enter.swallow);
  EXPECT_EQ(enter.command, action::enter_insert_mode);
  EXPECT_EQ(engine.explicit_insert_pid(), 42);

  const auto typed = key(down(U'j'), page());
  EXPECT_FALSE(typed.swallow);
  EXPECT_EQ(typed.effective, mode::insert_explicit);
  (void)key(up(U'j'), page());

  // Esc goes to the app and insert mode stays.
  EXPECT_FALSE(engine.needs_focus(escape_down(), keys));
  EXPECT_FALSE(key(escape_down(), page()).swallow);
  EXPECT_EQ(engine.explicit_insert_pid(), 42);

  // The keynav_leave_insert hotkey ends it.
  engine.leave_insert();
  EXPECT_FALSE(engine.explicit_insert_pid().has_value());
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
  (void)key(down(U'o'), page());
  // Hint mode would move focus to a text field; the f key-up must not leak.
  EXPECT_TRUE(key(up(U'o'), text_field()).swallow);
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

// --- scrolling -------------------------------------------------------------

struct scroll_totals final {
  int dx = 0;
  int dy = 0;
  int began = 0;
  int ended = 0;
  int ticks = 0;
  std::vector<keynav::scroll_phase> phases;
};

// Runs the animator at 120 Hz until it stops (or `max_seconds` passes).
auto run(keynav::scroll_animator &animator, double max_seconds = 2.0) -> scroll_totals {
  scroll_totals totals;
  for (double t = 0.0; t < max_seconds && animator.active(); t += 1.0 / 120.0) {
    ++totals.ticks;
    for (const auto &frame : animator.tick(1.0 / 120.0)) {
      totals.dx += frame.dx;
      totals.dy += frame.dy;
      totals.began += frame.phase == keynav::scroll_phase::began ? 1 : 0;
      totals.ended += frame.phase == keynav::scroll_phase::ended ? 1 : 0;
      totals.phases.push_back(frame.phase);
    }
  }
  return totals;
}

TEST(keynav_tests, plan_scroll_maps_actions_to_pixels) {
  using keynav::scroll_kind;
  EXPECT_EQ(keynav::plan_scroll(action::scroll_down, 60, 800)->delta, (keynav::scroll_vector{.y = -60}));
  EXPECT_EQ(keynav::plan_scroll(action::scroll_up, 60, 800)->delta, (keynav::scroll_vector{.y = 60}));
  EXPECT_EQ(keynav::plan_scroll(action::scroll_left, 60, 800)->delta, (keynav::scroll_vector{.x = 60}));
  EXPECT_EQ(keynav::plan_scroll(action::scroll_right, 60, 800)->delta, (keynav::scroll_vector{.x = -60}));
  EXPECT_EQ(keynav::plan_scroll(action::scroll_half_page_down, 60, 801)->delta,
            (keynav::scroll_vector{.y = -401}));
  EXPECT_EQ(keynav::plan_scroll(action::scroll_half_page_up, 60, 0)->delta, (keynav::scroll_vector{.y = 240}));
  EXPECT_EQ(keynav::plan_scroll(action::scroll_to_top, 60, 800)->kind, scroll_kind::jump_top);
  EXPECT_EQ(keynav::plan_scroll(action::scroll_to_bottom, 60, 800)->kind, scroll_kind::jump_bottom);
  EXPECT_FALSE(keynav::plan_scroll(action::link_hints, 60, 800).has_value());
  EXPECT_EQ(keynav::hold_velocity(action::scroll_down, 60), (keynav::scroll_vector{.y = -720}));
  EXPECT_FALSE(keynav::hold_velocity(action::scroll_half_page_down, 60).has_value());
}

TEST(keynav_tests, animator_eases_a_step_with_phases) {
  keynav::scroll_animator animator;
  animator.add_distance({.y = -60});
  const auto totals = run(animator);
  EXPECT_EQ(totals.dy, -60);
  EXPECT_EQ(totals.dx, 0);
  EXPECT_EQ(totals.began, 1);
  EXPECT_EQ(totals.ended, 1);
  EXPECT_EQ(totals.phases.front(), keynav::scroll_phase::began);
  EXPECT_EQ(totals.phases.back(), keynav::scroll_phase::ended);
  EXPECT_GT(totals.ticks, 3);   // spread over frames
  EXPECT_LT(totals.ticks, 40);  // and done within ~a third of a second
  EXPECT_FALSE(animator.active());
}

TEST(keynav_tests, animator_merges_steps_into_one_gesture) {
  keynav::scroll_animator animator;
  animator.add_distance({.y = -60});
  int dy = 0;
  for (const auto &frame : animator.tick(1.0 / 120.0)) {
    dy += frame.dy;
  }
  animator.add_distance({.y = -60});
  const auto rest = run(animator);
  EXPECT_EQ(dy + rest.dy, -120);
  EXPECT_EQ(rest.began, 0);
  EXPECT_EQ(rest.ended, 1);
}

TEST(keynav_tests, animator_holds_a_velocity_then_glides_on_release) {
  keynav::scroll_animator animator;
  animator.add_distance({.y = -60});
  animator.set_velocity({.y = -720});
  int dy = 0;
  for (int i = 0; i < 60; ++i) {  // half a second
    for (const auto &frame : animator.tick(1.0 / 120.0)) {
      dy += frame.dy;
    }
  }
  EXPECT_NEAR(dy, -60 - 360, 2);
  EXPECT_TRUE(animator.active());
  animator.release();
  const auto glide = run(animator);
  EXPECT_NEAR(glide.dy, -43, 2);  // 720 px/s × 60 ms
  EXPECT_EQ(glide.ended, 1);
  EXPECT_FALSE(animator.active());
}

TEST(keynav_tests, animator_without_smoothing_moves_in_one_tick) {
  keynav::scroll_animator animator{false};
  animator.add_distance({.x = 30, .y = -60});
  const auto frames = animator.tick(1.0 / 120.0);
  ASSERT_EQ(frames.size(), 3U);
  EXPECT_EQ(frames[0].phase, keynav::scroll_phase::began);
  EXPECT_EQ(frames[1], (keynav::scroll_frame{.dx = 30, .dy = -60, .phase = keynav::scroll_phase::changed}));
  EXPECT_EQ(frames[2].phase, keynav::scroll_phase::ended);
  EXPECT_FALSE(animator.active());
}

TEST(keynav_tests, animator_cancel_ends_the_gesture) {
  keynav::scroll_animator animator;
  animator.add_distance({.y = -600});
  (void)animator.tick(1.0 / 120.0);
  animator.cancel();
  const auto frames = animator.tick(1.0 / 120.0);
  ASSERT_EQ(frames.size(), 1U);
  EXPECT_EQ(frames[0].phase, keynav::scroll_phase::ended);
  EXPECT_FALSE(animator.active());
  EXPECT_TRUE(animator.tick(1.0 / 120.0).empty());
}

// --- link hints ------------------------------------------------------------

auto key(char32_t character, std::uint16_t code = 0) -> keynav::key_event {
  return keynav::key_event{.down = true, .character = character, .key_code = code};
}

TEST(keynav_tests, hint_characters_are_normalized) {
  EXPECT_EQ(keynav::normalize_hint_characters(U"SadF"), std::u32string(U"sadf"));
  EXPECT_FALSE(keynav::normalize_hint_characters(U"a").has_value());
  EXPECT_FALSE(keynav::normalize_hint_characters(U"aba").has_value());
  EXPECT_FALSE(keynav::normalize_hint_characters(U"aA").has_value());
  EXPECT_FALSE(keynav::normalize_hint_characters(U"a b").has_value());
}

TEST(keynav_tests, labels_are_prefix_free_and_balanced) {
  for (const std::size_t count : {1U, 2U, 3U, 13U, 14U, 15U, 100U, 196U, 197U, 1500U}) {
    const auto labels = keynav::generate_labels(count, keynav::default_hint_characters);
    ASSERT_EQ(labels.size(), count);
    std::size_t shortest = SIZE_MAX;
    std::size_t longest = 0;
    for (std::size_t a = 0; a < labels.size(); ++a) {
      shortest = std::min(shortest, labels[a].size());
      longest = std::max(longest, labels[a].size());
      for (std::size_t b = 0; b < labels.size(); ++b) {
        if (a != b) {
          ASSERT_FALSE(labels[b].starts_with(labels[a])) << count;
        }
      }
    }
    EXPECT_LE(longest - shortest, 1U) << count;
  }
  // Few targets: the first characters of the set (the home row), sorted.
  EXPECT_EQ(keynav::generate_labels(3, U"sadf"), (std::vector<std::u32string>{U"a", U"d", U"s"}));
  // One more than the alphabet: one character expands, the first ones stay short.
  const auto five = keynav::generate_labels(5, U"sadf");
  EXPECT_EQ(five.size(), 5U);
  EXPECT_EQ(std::count_if(five.begin(), five.end(), [](const auto &l) { return l.size() == 1; }), 3);
}

TEST(keynav_tests, reading_order_buckets_rows) {
  const std::vector<keynav::hint_rect> frames = {
      {.x = 300, .y = 103, .width = 10, .height = 10},  // row 1, right
      {.x = 10, .y = 200, .width = 10, .height = 10},   // row 2
      {.x = 20, .y = 100, .width = 10, .height = 10},   // row 1, left
      {.x = 150, .y = 106, .width = 10, .height = 10},  // row 1, middle (within tolerance)
  };
  EXPECT_EQ(keynav::reading_order(frames), (std::vector<std::size_t>{2, 3, 0, 1}));
}

TEST(keynav_tests, dedupe_keeps_the_outer_frame) {
  const std::vector<keynav::hint_rect> frames = {
      {.x = 10, .y = 10, .width = 100, .height = 20},
      {.x = 11, .y = 10, .width = 99, .height = 21},  // same box, inner element
      {.x = 10, .y = 40, .width = 100, .height = 20},
      {.x = 10, .y = 40, .width = 0, .height = 20},   // empty
  };
  EXPECT_EQ(keynav::dedupe_frames(frames), (std::vector<std::size_t>{0, 2}));
}

TEST(keynav_tests, dedupe_drops_parts_of_enclosing_targets) {
  const std::vector<keynav::hint_rect> frames = {
      {.x = 388, .y = 338, .width = 152, .height = 33},  // a text area
      {.x = 394, .y = 341, .width = 140, .height = 14},  // its inner editor group
      {.x = 10, .y = 40, .width = 50, .height = 41},     // a tab
      {.x = 12, .y = 40, .width = 16, .height = 16},     // its close button
      {.x = 318, .y = 238, .width = 44, .height = 19},   // a pop-up button
      {.x = 318, .y = 238, .width = 44, .height = 5},    // its menu item
  };
  const std::vector<bool> encloses = {true, false, false, false, true, false};
  EXPECT_EQ(keynav::dedupe_frames(frames, 2.0, encloses), (std::vector<std::size_t>{0, 2, 3, 4}));
  EXPECT_EQ(keynav::dedupe_frames(frames).size(), 6U);
}

TEST(keynav_tests, hint_input_narrows_and_activates) {
  keynav::hint_input input;
  input.begin();
  EXPECT_TRUE(input.collecting());
  EXPECT_EQ(input.set_labels({U"sa", U"sd", U"a"}).outcome, keynav::hint_outcome::none);
  auto step = input.on_key_down(key(U's', 1));
  EXPECT_TRUE(step.swallow);
  EXPECT_EQ(step.outcome, keynav::hint_outcome::update);
  EXPECT_TRUE(input.matches(0));
  EXPECT_FALSE(input.matches(2));
  step = input.on_key_down(key(U'x', 7));  // no label: ignored
  EXPECT_TRUE(step.swallow);
  EXPECT_EQ(step.outcome, keynav::hint_outcome::none);
  step = input.on_key_down(key(0, keynav::backspace_key_code));
  EXPECT_EQ(step.outcome, keynav::hint_outcome::update);
  EXPECT_TRUE(input.typed().empty());
  step = input.on_key_down(key(U'S', 1));
  step = input.on_key_down(key(U'D', 2));  // case-insensitive
  EXPECT_EQ(step.outcome, keynav::hint_outcome::activate);
  EXPECT_EQ(step.index, 1U);
  EXPECT_FALSE(input.active());
  // The key-ups of what hint mode swallowed are swallowed too.
  EXPECT_TRUE(input.on_key_up(2));
  EXPECT_TRUE(input.on_key_up(1));
  EXPECT_FALSE(input.on_key_up(1));
  EXPECT_FALSE(input.on_key_down(key(U's', 1)).swallow);  // idle
}

TEST(keynav_tests, hint_input_activates_a_unique_prefix) {
  keynav::hint_input input;
  input.begin();
  (void)input.set_labels({U"s", U"a"});
  const auto step = input.on_key_down(key(U'a', 0));
  EXPECT_EQ(step.outcome, keynav::hint_outcome::activate);
  EXPECT_EQ(step.index, 1U);
}

TEST(keynav_tests, hint_input_buffers_keys_while_collecting) {
  keynav::hint_input input;
  input.begin();
  EXPECT_TRUE(input.on_key_down(key(U's', 1)).swallow);
  EXPECT_TRUE(input.on_key_down(key(U'd', 2)).swallow);
  const auto step = input.set_labels({U"sa", U"sd", U"a"});
  EXPECT_EQ(step.outcome, keynav::hint_outcome::activate);
  EXPECT_EQ(step.index, 1U);
  EXPECT_FALSE(step.swallow);
}

TEST(keynav_tests, hint_input_on_a_menu_lets_directions_through) {
  keynav::hint_input input;
  input.begin();
  input.set_menu(true, U"jkhl");
  // During collection a direction already moves; a label key is buffered.
  EXPECT_TRUE(input.on_key_down(key(U'j', 38)).through);
  EXPECT_TRUE(input.on_key_down(key(U's', 1)).swallow);
  EXPECT_EQ(input.set_labels({U"sa", U"sd", U"a"}).outcome, keynav::hint_outcome::update);

  auto step = input.on_key_down(key(U'k', 40));
  EXPECT_TRUE(step.through);
  EXPECT_FALSE(step.swallow);
  EXPECT_TRUE(input.active());
  EXPECT_EQ(input.typed(), U"s");  // the typed prefix stays
  auto repeat = key(U'k', 40);
  repeat.autorepeat = true;
  EXPECT_TRUE(input.on_key_down(repeat).through);
  EXPECT_FALSE(input.on_key_up(40));  // its up goes on too
  step = input.on_key_down(key(U'd', 2));
  EXPECT_EQ(step.outcome, keynav::hint_outcome::activate);
  EXPECT_EQ(step.index, 1U);
}

TEST(keynav_tests, hint_input_on_a_menu_passes_other_keys) {
  keynav::hint_input input;
  for (const auto &[character, code] : std::vector<std::pair<char32_t, std::uint16_t>>{
           {U'\r', 36}, {0, keynav::escape_key_code}, {U'x', 7}, {U'J', 38}}) {
    input.begin();
    input.set_menu(true, U"jkhl");
    (void)input.set_labels({U"sa", U"sd", U"a"});
    const auto step = input.on_key_down(key(character, code));
    EXPECT_FALSE(step.swallow) << code;
    EXPECT_FALSE(step.through) << code;
    EXPECT_EQ(step.outcome, keynav::hint_outcome::cancel) << code;
    EXPECT_FALSE(input.active());
    EXPECT_FALSE(input.on_key_up(code));
  }
  // A label key that matches nothing is still ignored, as off a menu.
  input.begin();
  input.set_menu(true, U"jkhl");
  (void)input.set_labels({U"sa", U"sd", U"a"});
  EXPECT_TRUE(input.on_key_down(key(U'd', 2)).swallow);
  EXPECT_TRUE(input.active());
  // Off a menu, j is an ordinary key.
  input.begin();
  (void)input.set_labels({U"sa", U"sd"});
  EXPECT_FALSE(input.on_key_down(key(U'j', 38)).through);
  EXPECT_TRUE(input.active());
}

TEST(keynav_tests, hint_input_cancels) {
  keynav::hint_input input;
  input.begin();
  (void)input.set_labels({U"sa", U"sd"});
  auto step = input.on_key_down(key(0, keynav::escape_key_code));
  EXPECT_TRUE(step.swallow);
  EXPECT_EQ(step.outcome, keynav::hint_outcome::cancel);
  EXPECT_FALSE(input.active());

  input.begin();
  auto chord = key(U'\t', 48);
  chord.command = true;
  step = input.on_key_down(chord);  // ⌘Tab ends hint mode and passes
  EXPECT_FALSE(step.swallow);
  EXPECT_EQ(step.outcome, keynav::hint_outcome::cancel);
  EXPECT_FALSE(input.on_key_up(48));

  input.begin();
  EXPECT_EQ(input.set_labels({}).outcome, keynav::hint_outcome::cancel);
  EXPECT_FALSE(input.active());

  input.begin();  // Esc while collecting
  EXPECT_EQ(input.on_key_down(key(0, keynav::escape_key_code)).outcome, keynav::hint_outcome::cancel);
  EXPECT_EQ(input.set_labels({U"a", U"s"}).outcome, keynav::hint_outcome::none);
  EXPECT_FALSE(input.active());
}

}  // namespace

