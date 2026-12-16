// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#include "internal/keynav_runtime.hpp"

#include <unistd.h>

#include <array>
#include <mutex>
#include <optional>
#include <utility>

#include <spacehound/ax.hpp>
#include <spacehound/cf.hpp>
#include <spacehound/ns.hpp>

#include <spacehound/keynav_hints.hpp>
#include <spacehound/keynav_scroll.hpp>

#include "internal/keynav_ax.hpp"
#include "internal/keynav_hinter.hpp"
#include "internal/logging.hpp"

namespace spacehound::keynav {
namespace {

namespace diagnostics = spacehound::diagnostics;
using clock = std::chrono::steady_clock;

constexpr auto focus_deadline = std::chrono::milliseconds{25};
constexpr auto timeout_backoff = std::chrono::seconds{3};
constexpr std::size_t max_bundle_cache = 256;
constexpr int max_ancestor_depth = 40;
constexpr int max_url_ancestor_depth = 30;

using detail::copy_element;
using detail::copy_role;
using detail::element_timeout_seconds;
using detail::is_element;
using detail::own_process_active;
using detail::to_utf8;

// Role, subrole and editable ancestor in one round trip.
auto read_attributes(ax::ui_element_view element, AXError &error) -> focus_attributes {
  static const std::array<CFStringRef, 3> names = {
      kAXRoleAttribute,
      kAXSubroleAttribute,
      CFSTR("AXEditableAncestor"),
  };
  const cf::retained<CFArrayRef> attributes = cf::adopt(CFArrayCreate(
      kCFAllocatorDefault,
      reinterpret_cast<const void **>(const_cast<CFStringRef *>(names.data())),
      static_cast<CFIndex>(names.size()),
      &kCFTypeArrayCallBacks));
  cf::type values;
  error = element.copy_multiple_attribute_values(
      cf::view<CFArrayRef>{attributes.get()}, false, values);
  focus_attributes result;
  if (error != kAXErrorSuccess || !values.is<CFArrayRef>()) {
    return result;
  }
  const auto array = values.cast<CFArrayRef>();
  if (CFArrayGetCount(array.get()) != static_cast<CFIndex>(names.size())) {
    return result;
  }
  result.readable = true;
  result.role = to_utf8(CFArrayGetValueAtIndex(array.get(), 0));
  result.subrole = to_utf8(CFArrayGetValueAtIndex(array.get(), 1));
  result.has_editable_ancestor = is_element(CFArrayGetValueAtIndex(array.get(), 2));
  return result;
}

// The page URL around the focused element: the element itself when it is a
// web area (as when the page has focus), else its nearest web area ancestor.
// Empty outside web content.
auto read_page_url(ax::ui_element_view focused, std::string_view role) -> std::string {
  const auto url_of = [](ax::ui_element_view web_area) -> std::string {
    cf::type value;
    if (web_area.copy_attribute_value(cf::string_view{kAXURLAttribute}, value) != kAXErrorSuccess ||
        value.get() == nullptr || CFGetTypeID(value.get()) != CFURLGetTypeID()) {
      return {};
    }
    return to_utf8(CFURLGetString(static_cast<CFURLRef>(value.get())));
  };
  if (role == "AXWebArea") {
    return url_of(focused);
  }
  static const std::array<CFStringRef, 2> names = {kAXRoleAttribute, kAXParentAttribute};
  const cf::retained<CFArrayRef> attributes = cf::adopt(CFArrayCreate(
      kCFAllocatorDefault, reinterpret_cast<const void **>(const_cast<CFStringRef *>(names.data())),
      static_cast<CFIndex>(names.size()), &kCFTypeArrayCallBacks));
  auto current = copy_element(focused, ax::parent_attribute);
  for (int depth = 0; depth < max_url_ancestor_depth && current; ++depth) {
    (void)current.view().set_messaging_timeout(element_timeout_seconds);
    cf::type values;
    if (current.view().copy_multiple_attribute_values(cf::view<CFArrayRef>{attributes.get()}, false, values) !=
            kAXErrorSuccess ||
        !values.is<CFArrayRef>()) {
      return {};
    }
    const auto array = values.cast<CFArrayRef>().get();
    const auto ancestor_role = to_utf8(CFArrayGetValueAtIndex(array, 0));
    if (ancestor_role == "AXWebArea") {
      return url_of(current.view());
    }
    if (ancestor_role == "AXWindow" || ancestor_role == "AXApplication") {
      return {};
    }
    const CFTypeRef parent = CFArrayGetValueAtIndex(array, 1);
    if (!is_element(parent)) {
      return {};
    }
    current = ax::ui_element::retain(ax::ui_element_view{static_cast<AXUIElementRef>(parent)});
  }
  return {};
}

}  // namespace

// ---------------------------------------------------------------------------
// Settings

auto compile_settings(const settings::keynav_settings &source,
                      std::vector<rejected_binding> *rejected) -> runtime_settings {
  runtime_settings result;
  result.enabled = source.enabled;
  result.scroll_step = source.scroll_step;
  result.smooth_scroll = source.smooth_scroll;
  result.new_tab_in_background = source.new_tab_in_background;
  result.restore_cursor_after_click = source.restore_cursor_after_click;
  result.chromium_accessibility = source.enable_chromium_accessibility;
  result.hint_characters = std::u32string{default_hint_characters};
  if (const auto decoded = decode_utf8(source.hint_characters)) {
    if (auto normalized = normalize_hint_characters(*decoded)) {
      result.hint_characters = std::move(*normalized);
    } else if (rejected != nullptr) {
      rejected->push_back({.action_id = "hintCharacters", .keys = source.hint_characters,
                           .reason = "needs two or more distinct printable characters"});
    }
  }
  result.policy = source.uncertain_focus == settings::keynav_uncertain_focus::normal
                      ? uncertain_policy::normal
                      : uncertain_policy::passthrough;

  // Actions in their declared order, so conflicts resolve the same way on
  // every load whatever order the file lists them in.
  std::vector<binding> bindings;
  for (std::size_t index = 0; index < action_count; ++index) {
    const auto act = static_cast<action>(index);
    const auto found = source.bindings.find(std::string{action_id(act)});
    if (found == source.bindings.end()) {
      continue;
    }
    for (const auto &text : found->second) {
      auto keys = decode_utf8(text);
      if (!keys) {
        if (rejected != nullptr) {
          rejected->push_back({.action_id = found->first, .keys = text, .reason = "invalid UTF-8"});
        }
        continue;
      }
      bindings.push_back(binding{.act = act, .keys = std::move(*keys)});
    }
  }
  result.keys = keymap::build(bindings, rejected);

  for (const auto &rule : source.app_rules) {
    result.user_rules.push_back(app_rule{
        .match = rule.match,
        .url_pattern = rule.url_pattern,
        .mode = rule.mode == settings::keynav_rule_mode::passthrough ? app_mode::passthrough
                                                                     : app_mode::enabled,
        .pass_keys = decode_utf8(rule.pass_keys).value_or(sequence{}),
    });
  }
  return result;
}

auto make_key_event(bool down,
                    std::uint16_t key_code,
                    CGEventFlags flags,
                    bool autorepeat,
                    std::u16string_view typed) -> key_event {
  char32_t character = 0;
  if (typed.size() == 1 && (typed[0] < 0xD800 || typed[0] > 0xDFFF)) {
    character = typed[0];
  } else if (typed.size() == 2 && typed[0] >= 0xD800 && typed[0] <= 0xDBFF && typed[1] >= 0xDC00 &&
             typed[1] <= 0xDFFF) {
    character = 0x10000 + ((static_cast<char32_t>(typed[0]) - 0xD800) << 10) +
                (static_cast<char32_t>(typed[1]) - 0xDC00);
  }
  return key_event{
      .down = down,
      .character = character,
      .key_code = key_code,
      .command = (flags & kCGEventFlagMaskCommand) != 0,
      .control = (flags & kCGEventFlagMaskControl) != 0,
      .option = (flags & kCGEventFlagMaskAlternate) != 0,
      .shift = (flags & kCGEventFlagMaskShift) != 0,
      .autorepeat = autorepeat,
  };
}

// ---------------------------------------------------------------------------
// Focus reader

auto focus_read_status_name(focus_read::status value) noexcept -> std::string_view {
  switch (value) {
    case focus_read::status::ok:
      return "ok";
    case focus_read::status::failed:
      return "failed";
    case focus_read::status::timeout:
      return "timeout";
    case focus_read::status::busy:
      return "busy";
  }
  return "unknown";
}

struct focus_reader::shared_state final {
  dispatch_queue_t queue = nullptr;
  std::atomic<bool> busy{false};
  // Queue only.
  ax::ui_element system_wide;
  std::unordered_map<pid_t, std::string> bundle_ids;

  ~shared_state() {
    if (queue != nullptr) {
      dispatch_release(queue);
    }
  }

  auto bundle_id(pid_t pid) -> std::string {
    if (const auto found = bundle_ids.find(pid); found != bundle_ids.end()) {
      return found->second;
    }
    if (bundle_ids.size() >= max_bundle_cache) {
      bundle_ids.clear();
    }
    auto id = ns::running_application::with_process_identifier(pid).bundle_identifier();
    bundle_ids.emplace(pid, id);
    return id;
  }

  // Runs on the queue.
  auto read_focus(const runtime_settings *settings = nullptr) -> focus_read {
    const auto start = clock::now();
    focus_read result;
    auto finish = [&] {
      result.elapsed_ms = std::chrono::duration<double, std::milli>(clock::now() - start).count();
      return result;
    };
    if (own_process_active()) {
      result.result = focus_read::status::ok;
      result.own_process = true;
      result.pid = getpid();
      return finish();
    }
    const auto focused = copy_element(system_wide.view(), ax::focused_ui_element_attribute);
    if (!focused) {
      cf::type ignored;
      result.error = system_wide.view().copy_attribute_value(ax::focused_ui_element_attribute, ignored);
    } else {
      (void)focused.view().get_pid(result.pid);
      if (result.pid == getpid()) {
        // A panel of ours has focus without the app being active.
        result.result = focus_read::status::ok;
        result.own_process = true;
        return finish();
      }
      (void)focused.view().set_messaging_timeout(element_timeout_seconds);
      result.attributes = read_attributes(focused.view(), result.error);
      if (result.pid != 0) {
        result.bundle_id = bundle_id(result.pid);
      }
      // A URL rule only changes how non-text keys are handled: a text input
      // gets every key either way.
      if (settings != nullptr && result.attributes.readable && !result.bundle_id.empty() &&
          classify(result.attributes) != focus_kind::text_input &&
          rules_need_url(settings->user_rules, builtin_rules(), result.bundle_id)) {
        result.url = read_page_url(focused.view(), result.attributes.role);
      }
    }
    result.menu_open = detail::menu_open(system_wide.view());
    result.result = result.attributes.readable ? focus_read::status::ok : focus_read::status::failed;
    return finish();
  }
};

namespace {

struct read_slot final {
  dispatch_semaphore_t done = dispatch_semaphore_create(0);
  focus_read result;

  read_slot() = default;
  read_slot(const read_slot &) = delete;
  auto operator=(const read_slot &) -> read_slot & = delete;
  ~read_slot() { dispatch_release(done); }
};

template <typename State>
struct read_job final {
  std::shared_ptr<State> state;
  std::shared_ptr<read_slot> slot;
  std::shared_ptr<const runtime_settings> settings;
};

}  // namespace

focus_reader::focus_reader() : state_(std::make_shared<shared_state>()) {
  const auto attributes =
      dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
  state_->queue = dispatch_queue_create("com.jjkr.spacehound.keyboard-navigation", attributes);
  state_->system_wide = ax::ui_element::create_system_wide();
  // The first system-wide call in a process fails at once (-25204) while the
  // accessibility connection is set up; make that call now, not on a key.
  async(
      [](void *raw) {
        auto *state = static_cast<std::shared_ptr<shared_state> *>(raw);
        (void)(*state)->read_focus();
        delete state;
      },
      new std::shared_ptr<shared_state>(state_));
}

focus_reader::~focus_reader() = default;

void focus_reader::async(void (*job)(void *), void *context) const {
  dispatch_async_f(state_->queue, context, job);
}

auto focus_reader::queue() const -> dispatch_queue_t {
  return state_->queue;
}

auto focus_reader::read(std::chrono::milliseconds deadline,
                        const std::shared_ptr<const runtime_settings> &settings) -> focus_read {
  bool expected = false;
  if (!state_->busy.compare_exchange_strong(expected, true)) {
    return focus_read{.result = focus_read::status::busy};
  }
  auto slot = std::make_shared<read_slot>();
  async(
      [](void *raw) {
        std::unique_ptr<read_job<shared_state>> job{static_cast<read_job<shared_state> *>(raw)};
        job->slot->result = job->state->read_focus(job->settings.get());
        job->state->busy.store(false);
        dispatch_semaphore_signal(job->slot->done);
      },
      new read_job<shared_state>{.state = state_, .slot = slot, .settings = settings});
  const auto wait_ns = std::chrono::duration_cast<std::chrono::nanoseconds>(deadline).count();
  if (dispatch_semaphore_wait(slot->done, dispatch_time(DISPATCH_TIME_NOW, wait_ns)) != 0) {
    return focus_read{.result = focus_read::status::timeout};
  }
  return slot->result;
}

// ---------------------------------------------------------------------------
// Controller

controller::controller() : key_source_(cg::event_source::create(kCGEventSourceStateHIDSystemState)) {
  if (key_source_) {
    key_source_.set_user_data(detail::synthetic_event_marker);
  }
}

controller::~controller() {
  release_enhanced_accessibility();
}

void controller::post_arrow(action act) {
  const auto code = menu_arrow_key_code(act);
  if (code == 0) {
    return;
  }
  for (const bool down : {true, false}) {
    CGEventRef event = CGEventCreateKeyboardEvent(key_source_.get(), code, down);
    if (event == nullptr) {
      return;
    }
    // Arrow keys carry these flags from a real keyboard; menus don't mind
    // either way, but text views do.
    CGEventSetFlags(event, kCGEventFlagMaskNumericPad | kCGEventFlagMaskSecondaryFn);
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
  }
}

void controller::set_insert_listener(void (*listener)(int, void *), void *context) {
  insert_listener_ = listener;
  insert_listener_context_ = context;
}

void controller::publish_insert(pid_t pid) {
  if (insert_published_.exchange(pid) == pid) {
    return;
  }
  os_log_debug(diagnostics::keyboard_navigation_log(), "Insert mode %{public}s",
               pid != 0 ? "started" : "ended");
  if (insert_listener_ != nullptr) {
    insert_listener_(static_cast<int>(pid), insert_listener_context_);
  }
}

void controller::app_switched(pid_t pid) {
  const pid_t current = insert_published_.load();
  if (current != 0 && current != pid) {
    leave_insert_.store(true);
    publish_insert(0);
  }
}

void controller::sync_state(const std::shared_ptr<const runtime_settings> &settings) {
  if (leave_insert_.exchange(false)) {
    engine_.leave_insert();
  }
  if (settings != settings_seen_) {
    engine_.reset();
    hints_.cancel("settings");
    settings_seen_ = settings;
    if (settings && settings->enabled) {
      status_items_.start();
    } else {
      status_items_.stop();
    }
    if (!settings || !settings->enabled || !settings->chromium_accessibility) {
      reader_.async([](void *) { release_enhanced_accessibility(); }, nullptr);
    }
    publish_insert(0);
  }
}

auto controller::focus_for(const std::shared_ptr<const runtime_settings> &settings) -> focus_context {
  focus_context focus;
  const auto now = clock::now();
  if (now < backoff_until_) {
    return focus;  // unknown, no rule: the uncertain-focus policy applies
  }
  const auto read = reader_.read(focus_deadline, settings);
  if (read.result == focus_read::status::timeout) {
    backoff_until_ = now + timeout_backoff;
    os_log_info(diagnostics::keyboard_navigation_log(),
                "Focus read timed out; passing keys for %{public}lld s",
                static_cast<long long>(timeout_backoff.count()));
    return focus;
  }
  focus.pid = read.pid;
  if (read.own_process) {
    // SpaceHound's own windows get every key.
    focus.kind = focus_kind::non_text;
    focus.rule = rule_result{.mode = app_mode::passthrough, .matched = true, .builtin = true};
    return focus;
  }
  focus.kind = read.menu_open ? focus_kind::menu : classify(read.attributes);
  if (focus.kind == focus_kind::unknown) {
    // Perhaps an Electron app whose tree is not built yet (one that was in
    // front before SpaceHound started): the next key will find it.
    app_activated(*settings);
  }
  if (!read.bundle_id.empty()) {
    focus.rule = resolve_rules(settings->user_rules, builtin_rules(), read.bundle_id, read.url);
  }
  os_log_debug(diagnostics::keyboard_navigation_log(),
               "Focus read (status=%{public}s kind=%{public}s role=%{public}s rule=%{public}s "
               "url=%{public}d error=%{public}d ms=%{public}.2f)",
               focus_read_status_name(read.result).data(),
               focus_kind_name(focus.kind).data(),
               read.attributes.role.c_str(),
               !focus.rule.matched ? "none" : (focus.rule.builtin ? "builtin" : "user"),
               read.url.empty() ? 0 : 1,
               static_cast<int>(read.error),
               read.elapsed_ms);
  return focus;
}

auto controller::on_key_event(cg::event_view event,
                              CGEventType type,
                              const std::shared_ptr<const runtime_settings> &settings) -> bool {
  sync_state(settings);
  if (!settings || !settings->enabled) {
    return false;
  }

  std::array<UniChar, 4> buffer{};
  UniCharCount length = 0;
  CGEventKeyboardGetUnicodeString(event.get(), buffer.size(), &length, buffer.data());
  const auto key = make_key_event(
      type == kCGEventKeyDown,
      static_cast<std::uint16_t>(event.integer_field(kCGKeyboardEventKeycode)),
      event.flags(),
      event.integer_field(kCGKeyboardEventAutorepeat) != 0,
      std::u16string_view{reinterpret_cast<const char16_t *>(buffer.data()), length});

  // Hint mode takes every key while it runs (and the ups of what it took).
  if (const auto hinted = hints_.on_key(key)) {
    return *hinted;
  }

  const bool needs_focus = engine_.needs_focus(key, settings->keys);
  const auto focus = needs_focus ? focus_for(settings) : focus_context{};
  const auto decision = engine_.on_key(key, focus, settings->keys, settings->policy);
  publish_insert(engine_.explicit_insert_pid().value_or(0));

  if (needs_focus && decision.effective != last_mode_) {
    os_log_debug(diagnostics::keyboard_navigation_log(), "Mode %{public}s -> %{public}s",
                 mode_name(last_mode_).data(), mode_name(decision.effective).data());
    last_mode_ = decision.effective;
  }
  if (decision.effective == mode::menu) {
    // Menu mode: directions are arrow keys (each autorepeat one more), and
    // f hints the menu's items.
    if (decision.command) {
      os_log_debug(diagnostics::keyboard_navigation_log(), "Menu command (action=%{public}s)",
                   action_id(*decision.command).data());
      if (*decision.command == action::link_hints || *decision.command == action::link_hints_new_tab) {
        start_hints(false, *settings);
      } else {
        post_arrow(*decision.command);
      }
    } else if (decision.repeating) {
      post_arrow(*decision.repeating);
    }
    return decision.swallow;
  }
  if (decision.command) {
    os_log_debug(diagnostics::keyboard_navigation_log(), "Command (action=%{public}s)",
                 action_id(*decision.command).data());
    if (is_scroll_action(*decision.command)) {
      scroller_.scroll(*decision.command, settings->scroll_step, settings->smooth_scroll);
    } else if (*decision.command == action::link_hints || *decision.command == action::link_hints_new_tab) {
      start_hints(*decision.command == action::link_hints_new_tab, *settings);
    }
  }
  if (decision.repeating && is_scroll_action(*decision.repeating)) {
    repeat_scroll(*decision.repeating, *settings);
  }
  if (decision.released && is_scroll_action(*decision.released)) {
    scroller_.release();
  }
  return decision.swallow;
}

void controller::set_hint_presenter(const daemon::hint_presenter &presenter) {
  hints_.set_presenter(presenter);
}

void controller::start_hints(bool new_tab, const runtime_settings &settings) {
  status_items_.start();  // in case no key came first (a hint hotkey)
  // The single keys that move through a menu (menu mode's arrow keys).
  std::u32string directions;
  for (const auto &bound : settings.keys.bindings()) {
    if (bound.keys.size() == 1 && menu_arrow_key_code(bound.act) != 0) {
      directions.push_back(bound.keys.front());
    }
  }
  hints_.start(new_tab, hint_settings{.characters = settings.hint_characters,
                                      .chromium_accessibility = settings.chromium_accessibility,
                                      .new_tab_in_background = settings.new_tab_in_background,
                                      .restore_cursor = settings.restore_cursor_after_click,
                                      .status_items = status_items_.snapshot(),
                                      .menu_directions = std::move(directions)});
  status_items_.refresh();  // for the next session: this one has its snapshot
}

void controller::app_activated(const runtime_settings &settings, pid_t pid) {
  if (!settings.enabled || !settings.chromium_accessibility) {
    return;
  }
  // The pid rides in the context pointer.
  reader_.async(
      [](void *context) {
        auto pid = static_cast<pid_t>(reinterpret_cast<std::intptr_t>(context));
        if (pid == 0) {
          // AX can still report the previous app for a moment after a
          // switch, so callers that know the pid pass it.
          auto system_wide = ax::ui_element::create_system_wide();
          const auto app = copy_element(system_wide.view(), cf::string_view{kAXFocusedApplicationAttribute});
          if (!app || app.view().get_pid(pid) != kAXErrorSuccess) {
            // A Chromium browser without its tree isn't AX's focused
            // application either.
            pid = ns::workspace::shared().frontmost_application_pid().value_or(0);
          }
          if (pid == 0) {
            return;
          }
        }
        if (pid != getpid()) {
          (void)enable_manual_accessibility(pid);
        }
      },
      reinterpret_cast<void *>(static_cast<std::intptr_t>(pid)));
}

void controller::cancel_hints(const char *reason) {
  hints_.cancel(reason);
}

void controller::hotkey_scroll(action act, std::uint16_t key_code, const runtime_settings &settings) {
  held_hotkeys_[key_code] = act;
  scroller_.scroll(act, settings.scroll_step, settings.smooth_scroll);
}

auto controller::hotkey_repeat(std::uint16_t key_code, const runtime_settings &settings) -> bool {
  const auto held = held_hotkeys_.find(key_code);
  if (held == held_hotkeys_.end()) {
    return false;
  }
  repeat_scroll(held->second, settings);
  return true;
}

// Smooth: a held key scrolls continuously. Otherwise each repeat is a step.
void controller::repeat_scroll(action act, const runtime_settings &settings) {
  if (settings.smooth_scroll) {
    scroller_.hold(act, settings.scroll_step);
  } else if (!hold_velocity(act, settings.scroll_step)) {
    return;  // d u gg G do not repeat
  } else {
    scroller_.scroll(act, settings.scroll_step, false);
  }
}

auto controller::hotkey_up(std::uint16_t key_code) -> bool {
  if (held_hotkeys_.erase(key_code) == 0) {
    return false;
  }
  scroller_.release();
  return true;
}

// ---------------------------------------------------------------------------
// Leave the focused text field

namespace {

// The window's main content: the largest table, outline, list, browser,
// collection or web area whose focus can be set. Breadth-first, bounded.
auto find_content_element(ax::ui_element_view window) -> std::optional<ax::ui_element> {
  static const std::array<CFStringRef, 3> names = {kAXRoleAttribute, kAXSizeAttribute,
                                                   kAXChildrenAttribute};
  const cf::retained<CFArrayRef> attributes = cf::adopt(CFArrayCreate(
      kCFAllocatorDefault,
      reinterpret_cast<const void **>(const_cast<CFStringRef *>(names.data())),
      static_cast<CFIndex>(names.size()),
      &kCFTypeArrayCallBacks));
  constexpr std::size_t max_nodes = 400;
  constexpr int max_depth = 10;

  std::vector<std::pair<ax::ui_element, int>> queue;
  queue.emplace_back(ax::ui_element::retain(window), 0);
  std::optional<ax::ui_element> best;
  double best_area = 0.0;
  for (std::size_t index = 0; index < queue.size() && index < max_nodes; ++index) {
    const auto element = queue[index].first.view();
    const int depth = queue[index].second;
    (void)element.set_messaging_timeout(element_timeout_seconds);
    cf::type values;
    if (element.copy_multiple_attribute_values(cf::view<CFArrayRef>{attributes.get()}, false, values) !=
            kAXErrorSuccess ||
        !values.is<CFArrayRef>()) {
      continue;
    }
    const auto array = values.cast<CFArrayRef>().get();
    const auto role = to_utf8(CFArrayGetValueAtIndex(array, 0));
    if (role == "AXTable" || role == "AXOutline" || role == "AXList" || role == "AXBrowser" ||
        role == "AXCollection" || role == "AXWebArea") {
      CGSize size{};
      const auto size_value = CFArrayGetValueAtIndex(array, 1);
      if (size_value != nullptr && CFGetTypeID(size_value) == AXValueGetTypeID()) {
        (void)AXValueGetValue(static_cast<AXValueRef>(size_value), kAXValueTypeCGSize, &size);
      }
      bool settable = false;
      const double area = size.width * size.height;
      if (area > best_area &&
          element.is_attribute_settable(ax::focused_attribute, settable) == kAXErrorSuccess && settable) {
        best = ax::ui_element::retain(element);
        best_area = area;
      }
      continue;  // their children are rows and cells
    }
    const auto children = CFArrayGetValueAtIndex(array, 2);
    if (depth >= max_depth || children == nullptr || CFGetTypeID(children) != CFArrayGetTypeID()) {
      continue;
    }
    const auto list = static_cast<CFArrayRef>(children);
    for (CFIndex child = 0; child < CFArrayGetCount(list); ++child) {
      const auto value = CFArrayGetValueAtIndex(list, child);
      if (is_element(value)) {
        queue.emplace_back(ax::ui_element::retain(ax::ui_element_view{static_cast<AXUIElementRef>(value)}),
                           depth + 1);
      }
    }
  }
  return best;
}

void exit_text_field_job(void *raw) {
  std::unique_ptr<ax::ui_element> system_wide{static_cast<ax::ui_element *>(raw)};
  const auto start = clock::now();
  if (own_process_active()) {
    os_log_info(diagnostics::keyboard_navigation_log(), "Leave text field: SpaceHound is active");
    return;
  }
  auto focused = copy_element(system_wide->view(), ax::focused_ui_element_attribute);
  pid_t pid = 0;
  if (!focused || focused.view().get_pid(pid) != kAXErrorSuccess || pid == getpid()) {
    os_log_info(diagnostics::keyboard_navigation_log(), "Leave text field: no focused element");
    return;
  }
  (void)focused.view().set_messaging_timeout(element_timeout_seconds);
  AXError error = kAXErrorSuccess;
  if (classify(read_attributes(focused.view(), error)) != focus_kind::text_input) {
    os_log_info(diagnostics::keyboard_navigation_log(), "Leave text field: focus is not a text input");
    return;
  }

  // Web content: focus the page that holds the field.
  auto current = ax::ui_element::retain(focused.view());
  for (int depth = 0; depth < max_ancestor_depth; ++depth) {
    auto parent = copy_element(current.view(), ax::parent_attribute);
    if (!parent) {
      break;
    }
    (void)parent.view().set_messaging_timeout(element_timeout_seconds);
    const auto role = copy_role(parent.view());
    if (role == "AXWindow" || role == "AXApplication") {
      break;
    }
    if (role == "AXWebArea") {
      const AXError result =
          parent.view().set_attribute_value(ax::focused_attribute, cf::type_view{kCFBooleanTrue});
      os_log_info(diagnostics::keyboard_navigation_log(),
                  "Leave text field: focused the web area (error=%{public}d)", static_cast<int>(result));
      return;
    }
    current = std::move(parent);
  }

  // Native: focus the window's main content.
  const auto window = copy_element(focused.view(), ax::window_attribute);
  auto content = window ? find_content_element(window.view()) : std::nullopt;
  const double elapsed = std::chrono::duration<double, std::milli>(clock::now() - start).count();
  if (!content) {
    os_log_info(diagnostics::keyboard_navigation_log(),
                "Leave text field: no content element to focus (ms=%{public}.1f)", elapsed);
    return;
  }
  const AXError result =
      content->view().set_attribute_value(ax::focused_attribute, cf::type_view{kCFBooleanTrue});
  os_log_info(diagnostics::keyboard_navigation_log(),
              "Leave text field: focused the window content (role=%{public}s error=%{public}d "
              "ms=%{public}.1f)",
              copy_role(content->view()).c_str(), static_cast<int>(result), elapsed);
}

}  // namespace

void controller::leave_insert_and_text_field() {
  if (engine_.explicit_insert_pid()) {
    engine_.leave_insert();
    os_log_info(diagnostics::keyboard_navigation_log(), "Insert mode left by hotkey");
  }
  publish_insert(0);
  reader_.async(exit_text_field_job, new ax::ui_element(ax::ui_element::create_system_wide()));
}

}  // namespace spacehound::keynav
