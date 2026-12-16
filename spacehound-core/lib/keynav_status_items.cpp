// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#include "internal/keynav_status_items.hpp"

#include <dispatch/dispatch.h>
#include <unistd.h>

#include <chrono>
#include <mutex>
#include <unordered_map>
#include <unordered_set>
#include <utility>

#include <spacehound/cf.hpp>
#include <spacehound/ns.hpp>

#include "internal/keynav_ax.hpp"
#include "internal/logging.hpp"

namespace spacehound::keynav {
namespace {

namespace diagnostics = spacehound::diagnostics;
using clock = std::chrono::steady_clock;

const auto extras_menu_bar_attribute = cf::string_view{CFSTR("AXExtrasMenuBar")};

// How often to look for new apps; how long after launch an app is first
// asked (status items appear once it has finished launching), and asked
// again; how often everything is asked again (an app can add an item at any
// time, as when its setting is switched on).
constexpr auto scan_interval = std::chrono::seconds{10};
constexpr auto first_ask_after = std::chrono::seconds{2};
constexpr auto second_ask_after = std::chrono::seconds{30};
constexpr auto full_rescan_interval = std::chrono::minutes{10};
constexpr auto refresh_interval = std::chrono::minutes{2};
// A busy or hung app is given up on after this, and never asked again: on a
// typical Mac a few helper processes never answer, and asking each of them
// every scan would cost far more than all the others together.
constexpr float ask_timeout_seconds = 0.1F;

struct app_entry final {
  clock::time_point first_seen{};
  int asks = 0;
  bool unresponsive = false;
  ax::ui_element extras;  // the AXExtrasMenuBar, when the app has one
  std::vector<ax::ui_element> items;
};

}  // namespace

struct status_items::state final {
  dispatch_queue_t queue = nullptr;
  dispatch_source_t timer = nullptr;  // queue only (and start/stop under `mutex`)

  mutable std::mutex mutex;
  std::shared_ptr<const status_item_list> published = std::make_shared<status_item_list>();  // guarded by `mutex`

  // Queue only.
  std::unordered_map<pid_t, app_entry> apps;
  bool first_scan = true;
  clock::time_point last_full_scan{};
  clock::time_point last_refresh{};

  state() {
    dispatch_queue_attr_t attributes =
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    queue = dispatch_queue_create("com.jjkr.spacehound.keyboard-navigation.status-items", attributes);
  }

  ~state() {
    if (queue != nullptr) {
      dispatch_release(queue);
    }
  }

  state(const state &) = delete;
  auto operator=(const state &) -> state & = delete;

  static void ask(pid_t pid, app_entry &entry) {
    ++entry.asks;
    auto app = ax::ui_element::create_application(pid);
    if (!app) {
      return;
    }
    (void)app.view().set_messaging_timeout(ask_timeout_seconds);
    cf::type value;
    const AXError error = app.view().copy_attribute_value(extras_menu_bar_attribute, value);
    if (error == kAXErrorCannotComplete) {
      entry.unresponsive = true;
      entry.extras = {};
      entry.items.clear();
      return;
    }
    if (error != kAXErrorSuccess || !detail::is_element(value.get())) {
      entry.extras = {};
      entry.items.clear();
      return;
    }
    entry.extras = ax::ui_element::retain(ax::ui_element_view{static_cast<AXUIElementRef>(value.get())});
    read_items(entry);
  }

  static void read_items(app_entry &entry) {
    entry.items.clear();
    (void)entry.extras.view().set_messaging_timeout(ask_timeout_seconds);
    cf::type children;
    if (entry.extras.view().copy_attribute_value(ax::children_attribute, children) != kAXErrorSuccess ||
        children.get() == nullptr || CFGetTypeID(children.get()) != CFArrayGetTypeID()) {
      return;
    }
    const auto array = static_cast<CFArrayRef>(children.get());
    for (CFIndex index = 0; index < CFArrayGetCount(array); ++index) {
      const CFTypeRef item = CFArrayGetValueAtIndex(array, index);
      if (detail::is_element(item)) {
        entry.items.push_back(ax::ui_element::retain(ax::ui_element_view{static_cast<AXUIElementRef>(item)}));
      }
    }
  }

  // `refresh_known`: re-read the items of apps that have them.
  void scan(bool refresh_known) {
    const auto start = clock::now();
    const auto pids = ns::workspace::shared().running_application_pids();
    const std::unordered_set<pid_t> alive(pids.begin(), pids.end());
    std::erase_if(apps, [&](const auto &entry) { return !alive.contains(entry.first); });

    const bool full = first_scan || start - last_full_scan >= full_rescan_interval;
    if (full) {
      last_full_scan = start;
    }
    if (refresh_known || start - last_refresh >= refresh_interval) {
      refresh_known = true;
      last_refresh = start;
    }
    int asked = 0;
    for (const pid_t pid : pids) {
      if (pid == getpid()) {
        continue;  // our own UI is never read through AX (keynav_ax.hpp)
      }
      auto [found, inserted] = apps.try_emplace(pid);
      auto &entry = found->second;
      if (inserted) {
        // Apps running when SpaceHound starts are asked at once.
        entry.first_seen = first_scan ? start - second_ask_after : start;
      }
      if (entry.unresponsive) {
        continue;
      }
      const auto age = start - entry.first_seen;
      const bool due = full || (entry.asks == 0 && age >= first_ask_after) ||
                       (entry.asks == 1 && age >= second_ask_after);
      if (due) {
        ask(pid, entry);
        ++asked;
      } else if (refresh_known && entry.extras) {
        read_items(entry);
        ++asked;
      }
    }
    first_scan = false;

    auto list = std::make_shared<status_item_list>();
    std::size_t with = 0;
    for (const auto &[pid, entry] : apps) {
      with += entry.items.empty() ? 0 : 1;
      for (const auto &item : entry.items) {
        list->push_back(ax::ui_element::retain(item.view()));
      }
    }
    if (asked > 0) {
      os_log_debug(diagnostics::keyboard_navigation_log(),
                   "Status items scanned (apps=%{public}lu asked=%{public}d with-items=%{public}lu "
                   "items=%{public}lu full=%{public}d ms=%{public}.1f)",
                   static_cast<unsigned long>(pids.size()), asked, static_cast<unsigned long>(with),
                   static_cast<unsigned long>(list->size()), full ? 1 : 0,
                   std::chrono::duration<double, std::milli>(clock::now() - start).count());
    }
    const std::lock_guard lock{mutex};
    if (timer != nullptr) {  // not stopped meanwhile
      published = std::move(list);
    }
  }
};

namespace {

using state_ptr = std::shared_ptr<status_items::state>;

template <typename Fn>
void run_on(const state_ptr &self, Fn fn) {
  struct job final {
    state_ptr state;
    Fn fn;
  };
  dispatch_async_f(self->queue, new job{self, std::move(fn)}, [](void *raw) {
    std::unique_ptr<job> work{static_cast<job *>(raw)};
    work->fn(*work->state);
  });
}

}  // namespace

status_items::status_items() : state_(std::make_shared<state>()) {}

status_items::~status_items() {
  stop();
}

void status_items::start() {
  const std::lock_guard lock{state_->mutex};
  if (state_->timer != nullptr) {
    return;
  }
  state_->timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, state_->queue);
  const auto interval = static_cast<std::uint64_t>(std::chrono::nanoseconds{scan_interval}.count());
  // Generous leeway: nothing here is urgent, and the system can batch it.
  dispatch_source_set_timer(state_->timer, dispatch_time(DISPATCH_TIME_NOW, 0), interval, interval / 2);
  // The timer's context is a weak reference, so stop() can drop the state.
  auto *weak = new std::weak_ptr<state>(state_);
  dispatch_set_context(state_->timer, weak);
  dispatch_source_set_event_handler_f(state_->timer, [](void *context) {
    if (const auto self = static_cast<std::weak_ptr<state> *>(context)->lock()) {
      self->scan(false);
    }
  });
  dispatch_source_set_cancel_handler_f(state_->timer, [](void *context) {
    delete static_cast<std::weak_ptr<state> *>(context);
  });
  dispatch_resume(state_->timer);
}

void status_items::stop() {
  dispatch_source_t timer = nullptr;
  {
    const std::lock_guard lock{state_->mutex};
    timer = std::exchange(state_->timer, nullptr);
    state_->published = std::make_shared<status_item_list>();
  }
  if (timer == nullptr) {
    return;
  }
  dispatch_source_cancel(timer);
  dispatch_release(timer);
  run_on(state_, [](state &self) {
    self.apps.clear();
    self.first_scan = true;
  });
}

void status_items::refresh() {
  {
    const std::lock_guard lock{state_->mutex};
    if (state_->timer == nullptr) {
      return;
    }
  }
  run_on(state_, [](state &self) { self.scan(true); });
}

auto status_items::snapshot() const -> std::shared_ptr<const status_item_list> {
  const std::lock_guard lock{state_->mutex};
  return state_->published;
}

}  // namespace spacehound::keynav
