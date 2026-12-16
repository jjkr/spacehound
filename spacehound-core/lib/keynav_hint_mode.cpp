// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#include "internal/keynav_hint_mode.hpp"

#include <algorithm>
#include <chrono>
#include <cstdint>
#include <mutex>
#include <utility>
#include <vector>

#include <spacehound/cg.hpp>
#include <spacehound/keynav_hints.hpp>

#include "internal/keynav_ax.hpp"
#include "internal/keynav_hinter.hpp"
#include "internal/logging.hpp"

namespace spacehound::keynav {
namespace {

namespace diagnostics = spacehound::diagnostics;
using clock = std::chrono::steady_clock;

const char *const kind_names[] = {"press", "link", "text-input", "select"};

// After a target that opens a menu: how long to wait for the menu's window,
// how often to look, and how long its items get to appear after it does.
constexpr auto menu_wait = std::chrono::milliseconds{300};
constexpr auto menu_poll = std::chrono::milliseconds{10};
constexpr auto menu_settle = std::chrono::milliseconds{20};
// After a direction key on a hinted menu: when to look whether it opened or
// closed a submenu (and hint the menus anew).
constexpr auto submenu_check = std::chrono::milliseconds{150};

// The hint characters without the menu's direction keys, unless that leaves
// too few to make labels with.
auto menu_characters(const hint_settings &settings) -> std::u32string {
  std::u32string result;
  for (const char32_t character : settings.characters) {
    if (settings.menu_directions.find(character) == std::u32string::npos) {
      result.push_back(character);
    }
  }
  return result.size() >= 2 ? result : settings.characters;
}

auto menu_window_numbers() -> std::vector<CGWindowID> {
  std::vector<CGWindowID> result;
  for (const auto &window : detail::menu_windows()) {
    result.push_back(window.number);
  }
  return result;
}

auto kind_name(target_kind kind) -> const char * {
  return kind_names[static_cast<int>(kind)];
}

}  // namespace

struct hint_mode::state final {
  dispatch_queue_t ax_queue = nullptr;  // not owned
  daemon::hint_presenter presenter;

  std::atomic<bool> active{false};
  mutable std::mutex mutex;
  // Guarded by `mutex`.
  hint_input input;
  std::uint64_t session = 0;
  std::vector<hint_target> targets;
  bool new_tab = false;
  hint_settings settings;
  // The menu windows hinted in a menu session, and whether a check for a
  // submenu that came or went is already queued.
  std::vector<CGWindowID> menu_windows;
  bool submenu_check_queued = false;

  // AX queue only.
  collector_state collector;
  cg::event_source source = cg::event_source::create(kCGEventSourceStateHIDSystemState);

  state() {
    if (source) {
      source.set_user_data(detail::synthetic_event_marker);
    }
  }

  // --- presenter (callers hold `mutex`) ------------------------------------

  void hide() {
    if (presenter.hide_hints != nullptr) {
      presenter.hide_hints(presenter.context);
    }
  }

  void filter() {
    if (presenter.filter_hints != nullptr) {
      presenter.filter_hints(encode_utf8(input.typed()).c_str(), presenter.context);
    }
  }

  // Ends the session in the presenter after a step; returns a target to
  // activate, if one was chosen. Callers hold `mutex`.
  auto apply(const hint_step &step) -> std::optional<hint_target> {
    switch (step.outcome) {
      case hint_outcome::none:
        return std::nullopt;
      case hint_outcome::update:
        filter();
        return std::nullopt;
      case hint_outcome::cancel:
        hide();
        targets.clear();
        active.store(false);
        os_log_debug(diagnostics::keyboard_navigation_log(), "Hints cancelled");
        return std::nullopt;
      case hint_outcome::activate: {
        hide();
        std::optional<hint_target> chosen;
        if (step.index < targets.size()) {
          chosen = std::move(targets[step.index]);
        }
        targets.clear();
        active.store(false);
        return chosen;
      }
    }
    return std::nullopt;
  }
};

namespace {

using state_ptr = std::shared_ptr<hint_mode::state>;

template <typename Fn>
struct job final {
  state_ptr state;
  Fn fn;
};

template <typename Fn>
void run_on(dispatch_queue_t queue, state_ptr state, Fn fn) {
  dispatch_async_f(queue, new job<Fn>{std::move(state), std::move(fn)}, [](void *raw) {
    std::unique_ptr<job<Fn>> work{static_cast<job<Fn> *>(raw)};
    work->fn(work->state);
  });
}

template <typename Fn>
void run_after(dispatch_queue_t queue, state_ptr state, std::chrono::milliseconds delay, Fn fn) {
  dispatch_after_f(dispatch_time(DISPATCH_TIME_NOW, std::chrono::nanoseconds{delay}.count()), queue,
                   new job<Fn>{std::move(state), std::move(fn)}, [](void *raw) {
                     std::unique_ptr<job<Fn>> work{static_cast<job<Fn> *>(raw)};
                     work->fn(work->state);
                   });
}

void begin_session(const state_ptr &self, bool new_tab, const hint_settings &settings, bool menu);

// After a target that may open a menu: looks for a menu window that was not
// open before, every menu_poll until menu_wait has passed, without holding
// the AX queue in between (a focus read must never wait on this).
struct menu_watch final {
  std::vector<CGWindowID> before;
  std::uint64_t session = 0;
  hint_settings settings;
  clock::time_point started{};
  bool opened = false;
};

void watch_for_menu(const state_ptr &self, std::shared_ptr<menu_watch> watch, std::chrono::milliseconds delay) {
  run_after(self->ax_queue, self, delay, [watch](state_ptr &owner) {
    {
      const std::lock_guard lock{owner->mutex};
      if (owner->session != watch->session || owner->input.active()) {
        return;  // the user moved on meanwhile
      }
    }
    const double waited = std::chrono::duration<double, std::milli>(clock::now() - watch->started).count();
    if (watch->opened) {
      os_log_info(diagnostics::keyboard_navigation_log(), "Menu opened; hinting it (wait-ms=%{public}.1f)", waited);
      auto chained = watch->settings;
      chained.status_items.reset();
      begin_session(owner, false, chained, true);
      return;
    }
    for (const auto number : menu_window_numbers()) {
      if (std::find(watch->before.begin(), watch->before.end(), number) == watch->before.end()) {
        watch->opened = true;  // give its items a moment to appear
        watch_for_menu(owner, watch, menu_settle);
        return;
      }
    }
    if (clock::now() - watch->started >= menu_wait) {
      os_log_debug(diagnostics::keyboard_navigation_log(), "No menu opened (wait-ms=%{public}.1f)", waited);
      return;
    }
    watch_for_menu(owner, watch, menu_poll);
  });
}

void activate(const state_ptr &self, hint_target target, bool new_tab, const hint_settings &settings) {
  run_on(self->ax_queue, self,
         [target = std::move(target), new_tab, settings](state_ptr &owner) {
           const auto start = clock::now();
           std::uint64_t session = 0;
           {
             const std::lock_guard lock{owner->mutex};
             session = owner->session;
           }
           const auto before = target.opens_menu ? menu_window_numbers() : std::vector<CGWindowID>{};
           const auto result = activate_hint(owner->collector, target,
                                             activate_options{.new_tab = new_tab,
                                                              .new_tab_in_background = settings.new_tab_in_background,
                                                              .restore_cursor = settings.restore_cursor},
                                             owner->source.view());
           os_log_info(diagnostics::keyboard_navigation_log(),
                       "Hint activated (kind=%{public}s menu=%{public}d new-tab=%{public}d result=%{public}s "
                       "ms=%{public}.1f)",
                       kind_name(target.kind), target.opens_menu ? 1 : 0, new_tab ? 1 : 0, activation_name(result),
                       std::chrono::duration<double, std::milli>(clock::now() - start).count());
           if (!target.opens_menu || result == activation::failed) {
             return;
           }
           watch_for_menu(owner,
                          std::make_shared<menu_watch>(menu_watch{.before = before,
                                                                  .session = session,
                                                                  .settings = settings,
                                                                  .started = clock::now()}),
                          std::chrono::milliseconds{0});
         });
}

}  // namespace

hint_mode::hint_mode(dispatch_queue_t ax_queue) : state_(std::make_shared<state>()) {
  state_->ax_queue = ax_queue;
}

hint_mode::~hint_mode() {
  cancel("shutdown");
}

void hint_mode::set_presenter(const daemon::hint_presenter &presenter) {
  const std::lock_guard lock{state_->mutex};
  state_->presenter = presenter;
}

auto hint_mode::active() const -> bool {
  return state_->active.load(std::memory_order_relaxed);
}

void hint_mode::start(bool new_tab, const hint_settings &settings) {
  // Known now, so direction keys pressed during collection already move.
  begin_session(state_, new_tab, settings, !detail::menu_windows().empty());
}

namespace {

void begin_session(const state_ptr &state, bool new_tab, const hint_settings &settings, bool menu) {
  std::uint64_t session = 0;
  {
    const std::lock_guard lock{state->mutex};
    if (state->input.active()) {
      state->input.end();
      state->hide();
    }
    state->input.begin();
    state->input.set_menu(menu, settings.menu_directions);
    state->menu_windows.clear();
    state->submenu_check_queued = false;
    state->targets.clear();
    state->new_tab = new_tab;
    state->settings = settings;
    session = ++state->session;
    state->active.store(true);
  }
  run_on(state->ax_queue, state, [session, settings](state_ptr &self) {
    const auto start = clock::now();
    auto collected = collect_hints(self->collector, collect_options{.chromium_accessibility = settings.chromium_accessibility,
                                                                    .status_items = settings.status_items});
    const double ms = std::chrono::duration<double, std::milli>(clock::now() - start).count();
    auto shown_menus = collected.menus ? menu_window_numbers() : std::vector<CGWindowID>{};
    os_log_info(diagnostics::keyboard_navigation_log(),
                "Hints collected (targets=%{public}lu nodes=%{public}lu web=%{public}lu predicate=%{public}d "
                "capped=%{public}d menus=%{public}d menu-bar=%{public}lu status=%{public}lu ms=%{public}.1f)",
                static_cast<unsigned long>(collected.targets.size()), static_cast<unsigned long>(collected.nodes),
                static_cast<unsigned long>(collected.web_results), collected.used_search_predicate ? 1 : 0,
                collected.capped ? 1 : 0, collected.menus ? 1 : 0,
                static_cast<unsigned long>(collected.menu_bar_items),
                static_cast<unsigned long>(collected.status_items), ms);

    std::optional<hint_target> chosen;
    bool new_tab = false;
    hint_settings session_settings;
    {
      const std::lock_guard lock{self->mutex};
      if (self->session != session || !self->input.collecting()) {
        return;  // cancelled or superseded while collecting
      }
      if (collected.targets.empty()) {
        (void)self->input.set_labels({});
        self->active.store(false);
        if (self->presenter.show_message != nullptr) {
          const CGRect near = CGRectIsNull(collected.window) ? CGRectZero : collected.window;
          self->presenter.show_message("No hints", near.origin.x, near.origin.y, near.size.width,
                                       near.size.height, self->presenter.context);
        }
        return;
      }
      self->input.set_menu(collected.menus, self->settings.menu_directions);
      auto labels = generate_labels(collected.targets.size(),
                                    collected.menus ? menu_characters(self->settings) : self->settings.characters);
      if (self->presenter.show_hints != nullptr) {
        std::vector<daemon::hint_view> views;
        views.reserve(labels.size());
        for (std::size_t index = 0; index < labels.size(); ++index) {
          const CGRect frame = collected.targets[index].frame;
          views.push_back({.x = frame.origin.x,
                           .y = frame.origin.y,
                           .width = frame.size.width,
                           .height = frame.size.height,
                           .label = encode_utf8(labels[index])});
        }
        self->presenter.show_hints(views.data(), views.size(), self->presenter.context);
      }
      self->targets = std::move(collected.targets);
      self->menu_windows = std::move(shown_menus);
      const auto step = self->input.set_labels(std::move(labels));  // replays buffered keys
      chosen = self->apply(step);
      new_tab = self->new_tab;
      session_settings = self->settings;
    }
    if (chosen) {
      activate(self, std::move(*chosen), new_tab, session_settings);
    }
  });
}

// Callers hold `mutex`.
void check_submenus(const state_ptr &state, std::uint64_t session) {
  run_after(state->ax_queue, state, submenu_check, [session](state_ptr &self) {
    const auto now = menu_window_numbers();
    hint_settings settings;
    {
      const std::lock_guard lock{self->mutex};
      self->submenu_check_queued = false;
      if (self->session != session || !self->input.active() || !self->input.menu()) {
        return;
      }
      auto sorted_now = now;
      auto sorted_shown = self->menu_windows;
      std::ranges::sort(sorted_now);
      std::ranges::sort(sorted_shown);
      if (sorted_now == sorted_shown || now.empty()) {
        return;  // the same menus (or none: the session ends on its own)
      }
      settings = self->settings;
    }
    os_log_debug(diagnostics::keyboard_navigation_log(), "Menus changed; hinting them anew");
    settings.status_items.reset();
    begin_session(self, false, settings, true);
  });
}

}  // namespace

auto hint_mode::on_key(const key_event &event) -> std::optional<bool> {
  std::optional<hint_target> chosen;
  bool new_tab = false;
  hint_settings settings;
  bool swallow = false;
  {
    const std::lock_guard lock{state_->mutex};
    if (!event.down) {
      if (state_->input.on_key_up(event.key_code)) {
        return true;
      }
      return std::nullopt;
    }
    if (!state_->input.active()) {
      return std::nullopt;
    }
    const auto step = state_->input.on_key_down(event);
    if (step.through) {
      // A direction key on a menu: menu mode moves the highlight. If it
      // opened or closed a submenu, the menus are hinted anew.
      if (!state_->submenu_check_queued && !state_->input.collecting()) {
        state_->submenu_check_queued = true;
        check_submenus(state_, state_->session);
      }
      return std::nullopt;
    }
    swallow = step.swallow;
    chosen = state_->apply(step);
    new_tab = state_->new_tab;
    settings = state_->settings;
  }
  if (chosen) {
    activate(state_, std::move(*chosen), new_tab, settings);
  }
  return swallow;
}

void hint_mode::cancel(const char *reason) {
  if (!state_->active.load()) {
    return;
  }
  const std::lock_guard lock{state_->mutex};
  if (!state_->input.active()) {
    return;
  }
  state_->input.end();
  state_->targets.clear();
  state_->active.store(false);
  state_->hide();
  os_log_debug(diagnostics::keyboard_navigation_log(), "Hints cancelled (reason=%{public}s)", reason);
}

}  // namespace spacehound::keynav
