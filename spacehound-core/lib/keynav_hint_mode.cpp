// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#include "internal/keynav_hint_mode.hpp"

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

void activate(const state_ptr &self, hint_target target, bool new_tab, const hint_settings &settings) {
  run_on(self->ax_queue, self,
         [target = std::move(target), new_tab, settings](state_ptr &owner) {
           const auto start = clock::now();
           const auto result = activate_hint(owner->collector, target,
                                             activate_options{.new_tab = new_tab,
                                                              .new_tab_in_background = settings.new_tab_in_background,
                                                              .restore_cursor = settings.restore_cursor},
                                             owner->source.view());
           os_log_info(diagnostics::keyboard_navigation_log(),
                       "Hint activated (kind=%{public}s new-tab=%{public}d result=%{public}s ms=%{public}.1f)",
                       kind_name(target.kind), new_tab ? 1 : 0, activation_name(result),
                       std::chrono::duration<double, std::milli>(clock::now() - start).count());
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
  std::uint64_t session = 0;
  {
    const std::lock_guard lock{state_->mutex};
    if (state_->input.active()) {
      state_->input.end();
      state_->hide();
    }
    state_->input.begin();
    state_->targets.clear();
    state_->new_tab = new_tab;
    state_->settings = settings;
    session = ++state_->session;
    state_->active.store(true);
  }
  run_on(state_->ax_queue, state_, [session, settings](state_ptr &self) {
    const auto start = clock::now();
    auto collected = collect_hints(self->collector, collect_options{.chromium_accessibility = settings.chromium_accessibility});
    const double ms = std::chrono::duration<double, std::milli>(clock::now() - start).count();
    os_log_info(diagnostics::keyboard_navigation_log(),
                "Hints collected (targets=%{public}lu nodes=%{public}lu web=%{public}lu predicate=%{public}d "
                "capped=%{public}d ms=%{public}.1f)",
                static_cast<unsigned long>(collected.targets.size()), static_cast<unsigned long>(collected.nodes),
                static_cast<unsigned long>(collected.web_results), collected.used_search_predicate ? 1 : 0,
                collected.capped ? 1 : 0, ms);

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
      auto labels = generate_labels(collected.targets.size(), self->settings.characters);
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
