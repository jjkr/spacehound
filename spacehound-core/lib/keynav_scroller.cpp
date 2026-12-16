// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#include "internal/keynav_scroller.hpp"

#include <ApplicationServices/ApplicationServices.h>
#include <dlfcn.h>
#include <unistd.h>

#include <chrono>
#include <cmath>
#include <cstdint>
#include <optional>
#include <tuple>
#include <string>
#include <utility>
#include <vector>

#include <spacehound/ax.hpp>
#include <spacehound/cf.hpp>
#include <spacehound/keynav_scroll.hpp>

#include "internal/control_internal.hpp"
#include "internal/keynav_ax.hpp"
#include "internal/logging.hpp"

namespace spacehound::keynav {
namespace {

namespace diagnostics = spacehound::diagnostics;
using clock = std::chrono::steady_clock;
using detail::copy_element;
using detail::copy_frame;
using detail::copy_role;
using detail::element_timeout_seconds;
using detail::frame_from;
using detail::is_element;
using detail::to_utf8;

constexpr double frame_interval_seconds = 1.0 / 120.0;
// A resolved target is reused while focus stays on the same element.
constexpr auto target_lifetime = std::chrono::seconds{2};
constexpr int max_ancestor_depth = 40;
constexpr std::size_t max_search_nodes = 600;
constexpr int max_search_depth = 14;
// gg/G without a settable scroll bar: a burst of scroll events, encoded by
// target (measured in docs/keyboard-navigation-spikes.md, "Phase 2"):
// - web content (and unknown windows): one phased gesture. Firefox caps an
//   unphased burst at ~2,400 px; Chrome and Safari take either.
// - native scroll areas: unphased pixel events. A phased burst rubber-bands
//   past the end, and a jump sent during the bounce is mostly absorbed.
// Never large line deltas: past ~1,000 lines they overflow and invert.
constexpr int jump_phased_events = 20;
constexpr int jump_phased_pixels = 5000;
constexpr int jump_wheel_events = 40;
constexpr int jump_wheel_pixels = 1000;

const auto vertical_scroll_bar_attribute = cf::string_view{kAXVerticalScrollBarAttribute};
const auto value_attribute = cf::string_view{kAXValueAttribute};

auto center(CGRect rect) -> CGPoint {
  return CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect));
}

// Below the menu bar's level: normal, floating and modal windows, which take
// scroll events. Higher levels are menus, overlays and the like.
constexpr std::int64_t max_scroll_window_layer = 23;

auto pointer_location() -> CGPoint {
  CGEventRef event = CGEventCreate(nullptr);
  if (event == nullptr) {
    return CGPointMake(-1.0, -1.0);
  }
  const CGPoint location = CGEventGetLocation(event);
  CFRelease(event);
  return location;
}

auto near(CGPoint lhs, CGPoint rhs) -> bool {
  return std::fabs(lhs.x - rhs.x) <= 1.0 && std::fabs(lhs.y - rhs.y) <= 1.0;
}

// The frontmost window under `point` that can take a scroll, of `pid` alone
// when it is not 0.
auto window_at(const std::vector<control::detail::window_record> &windows, CGPoint point, pid_t pid = 0)
    -> const control::detail::window_record * {
  for (const auto &window : windows) {
    if (window.layer >= 0 && window.layer <= max_scroll_window_layer && window.alpha > 0.0 &&
        (pid == 0 || window.pid == pid) && CGRectContainsPoint(window.bounds, point)) {
      return &window;
    }
  }
  return nullptr;
}

// Posting a scroll straight to the app, so it never passes the window
// server's pointer: the event must name its window and its location in that
// window, as the window server would. Neither is public: the window is
// integer field 51 (the one AppKit reads into -[NSEvent windowNumber]), and
// the location is set by CGEventSetWindowLocation (CoreGraphics exports it
// from SkyLight). Without them AppKit gets no window and drops the event.
// Measured in docs/keyboard-navigation-spikes.md, "Scrolling moved the
// pointer".
constexpr auto window_number_field = static_cast<CGEventField>(51);
using set_window_location_fn = void (*)(CGEventRef, CGPoint);

auto set_window_location() -> set_window_location_fn {
  static const auto function =
      reinterpret_cast<set_window_location_fn>(dlsym(RTLD_DEFAULT, "CGEventSetWindowLocation"));
  return function;
}

// Where scroll events go.
struct aim_point final {
  CGPoint at{};  // global, top-left origin
  pid_t pid = 0;
  // Not 0: posted to `pid`, located in this window (whose top-left corner is
  // `window_origin`), and the pointer never moves. 0: posted at the HID tap,
  // which takes the pointer to `at`.
  CGWindowID window = 0;
  CGPoint window_origin{};

  [[nodiscard]] auto same_as(const aim_point &other) const -> bool {
    return near(at, other.at) && pid == other.pid && window == other.window;
  }
};

struct scroll_target final {
  pid_t pid = 0;
  CGRect frame{};
  CGPoint point{};
  ax::ui_element scroll_bar;  // a vertical scroll bar whose value can be set
  bool native = false;        // an AppKit scroll area, not web content
  const char *kind = "none";
};

// The largest visible scroll area of a window, else its largest web area.
struct search_result final {
  ax::ui_element scroll_area;
  CGRect scroll_frame{};
  ax::ui_element web_area;
  CGRect web_frame{};
};

auto visible_area(CGRect frame, CGRect clip) -> double {
  const CGRect visible = CGRectIsNull(clip) ? frame : CGRectIntersection(frame, clip);
  return CGRectIsNull(visible) ? 0.0 : visible.size.width * visible.size.height;
}

auto search_window(ax::ui_element_view window, CGRect window_frame) -> search_result {
  static const CFStringRef names[] = {kAXRoleAttribute, kAXPositionAttribute, kAXSizeAttribute,
                                      kAXChildrenAttribute};
  const auto attributes = detail::attribute_array(names);
  search_result result;
  double best_scroll = 0.0;
  double best_web = 0.0;
  std::vector<std::pair<ax::ui_element, int>> queue;
  queue.emplace_back(ax::ui_element::retain(window), 0);
  for (std::size_t index = 0; index < queue.size() && index < max_search_nodes; ++index) {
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
    const auto frame = frame_from(CFArrayGetValueAtIndex(array, 1), CFArrayGetValueAtIndex(array, 2));
    const double area = frame ? visible_area(*frame, window_frame) : 0.0;
    if (role == "AXScrollArea") {
      if (area > best_scroll) {
        best_scroll = area;
        result.scroll_area = ax::ui_element::retain(element);
        result.scroll_frame = *frame;
      }
      continue;  // the largest is the outermost
    }
    if (role == "AXWebArea") {
      if (area > best_web) {
        best_web = area;
        result.web_area = ax::ui_element::retain(element);
        result.web_frame = *frame;
      }
      continue;  // page content: thousands of nodes, no native scroll areas
    }
    if (role == "AXTable" || role == "AXOutline" || role == "AXList" || role == "AXBrowser") {
      continue;  // rows and cells
    }
    const auto children = CFArrayGetValueAtIndex(array, 3);
    if (depth >= max_search_depth || children == nullptr || CFGetTypeID(children) != CFArrayGetTypeID()) {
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
  return result;
}

auto settable_scroll_bar(ax::ui_element_view scroll_area) -> ax::ui_element {
  auto bar = copy_element(scroll_area, vertical_scroll_bar_attribute);
  bool settable = false;
  if (!bar || bar.view().is_attribute_settable(value_attribute, settable) != kAXErrorSuccess || !settable) {
    return {};
  }
  (void)bar.view().set_messaging_timeout(element_timeout_seconds);
  return bar;
}

auto phase_value(scroll_phase phase) -> std::int64_t {
  switch (phase) {
    case scroll_phase::began:
      return kCGScrollPhaseBegan;
    case scroll_phase::changed:
      return kCGScrollPhaseChanged;
    case scroll_phase::ended:
      return kCGScrollPhaseEnded;
  }
  return kCGScrollPhaseChanged;
}

}  // namespace

struct scroller::state final {
  dispatch_queue_t ax_queue = nullptr;  // not owned
  dispatch_queue_t scroll_queue = nullptr;
  dispatch_source_t timer = nullptr;
  CGEventSourceRef source = nullptr;

  // AX queue only.
  ax::ui_element system_wide = ax::ui_element::create_system_wide();
  std::optional<scroll_target> target;
  ax::ui_element target_focus;
  clock::time_point target_time{};

  // Scroll queue only.
  scroll_animator animator;
  bool stopped = false;
  bool timer_running = false;
  bool has_point = false;
  aim_point point{};
  // Where the pointer was before a scroll aimed elsewhere carried it off
  // (a located scroll event moves the pointer to its location).
  std::optional<CGPoint> pointer_home;
  // Scroll events posted, and the window server's count of applied ones,
  // when `pointer_home` was set: to tell when the last has landed.
  std::uint64_t posted_events = 0;
  std::uint64_t posted_at_home = 0;
  std::uint32_t applied_at_home = 0;
  clock::time_point last_tick{};

  ~state() {
    if (timer != nullptr) {
      dispatch_release(timer);
    }
    if (scroll_queue != nullptr) {
      dispatch_release(scroll_queue);
    }
    if (source != nullptr) {
      CFRelease(source);
    }
  }

  // --- AX queue -----------------------------------------------------------

  // What to scroll: the scroll area around the focused element, else the
  // window's largest scroll area, else its largest web area (Electron), else
  // the window itself (terminals without a scroll area).
  auto resolve_target() -> const scroll_target * {
    if (detail::own_process_active()) {
      return nullptr;
    }
    (void)system_wide.view().set_messaging_timeout(0.0F);
    auto focused = copy_element(system_wide.view(), ax::focused_ui_element_attribute);
    pid_t pid = 0;
    if (!focused || focused.view().get_pid(pid) != kAXErrorSuccess || pid == getpid()) {
      return nullptr;
    }
    const auto now = clock::now();
    if (target && target->pid == pid && target_focus && now - target_time < target_lifetime &&
        CFEqual(target_focus.get(), focused.get())) {
      target_time = now;
      return &*target;
    }
    (void)focused.view().set_messaging_timeout(element_timeout_seconds);

    scroll_target found{.pid = pid};
    const auto window = copy_element(focused.view(), ax::window_attribute);
    const CGRect window_frame = window ? copy_frame(window.view()).value_or(CGRectNull) : CGRectNull;

    auto current = ax::ui_element::retain(focused.view());
    bool in_web = false;
    for (int depth = 0; depth < max_ancestor_depth && current; ++depth) {
      (void)current.view().set_messaging_timeout(element_timeout_seconds);
      const auto role = copy_role(current.view());
      if (role == "AXWindow" || role == "AXApplication") {
        break;
      }
      in_web = in_web || role == "AXWebArea";
      if (role == "AXScrollArea") {
        if (const auto frame = copy_frame(current.view())) {
          found.frame = *frame;
          found.scroll_bar = settable_scroll_bar(current.view());
          found.native = !in_web;
          found.kind = "focused-scroll-area";
        }
        break;
      }
      current = copy_element(current.view(), ax::parent_attribute);
    }
    if (std::string_view{found.kind} == "none" && window) {
      auto search = search_window(window.view(), window_frame);
      if (search.scroll_area) {
        found.frame = search.scroll_frame;
        found.scroll_bar = settable_scroll_bar(search.scroll_area.view());
        found.native = !search.web_area;
        found.kind = "largest-scroll-area";
      } else if (search.web_area) {
        found.frame = search.web_frame;
        found.kind = "web-area";
      } else if (!CGRectIsNull(window_frame)) {
        found.frame = window_frame;
        found.kind = "window";
      }
    }
    if (std::string_view{found.kind} == "none") {
      return nullptr;
    }
    if (!CGRectIsNull(window_frame)) {
      const CGRect visible = CGRectIntersection(found.frame, window_frame);
      if (!CGRectIsNull(visible) && !CGRectIsEmpty(visible)) {
        found.frame = visible;
      }
    }
    found.point = center(found.frame);
    target = std::move(found);
    target_focus = std::move(focused);
    target_time = now;
    return &*target;
  }

  // gg/G by setting the scroll bar: exact and instant where it works.
  auto jump_with_scroll_bar(const scroll_target &resolved, scroll_kind kind) -> bool {
    if (!resolved.scroll_bar) {
      return false;
    }
    const double value = kind == scroll_kind::jump_top ? 0.0 : 1.0;
    const cf::retained<CFNumberRef> number =
        cf::adopt(CFNumberCreate(kCFAllocatorDefault, kCFNumberDoubleType, &value));
    return resolved.scroll_bar.view().set_attribute_value(value_attribute, cf::type_view{number.get()}) ==
           kAXErrorSuccess;
  }

  // --- scroll queue -------------------------------------------------------

  // Sends `event` as aimed: straight to the app when the aim names a window,
  // else through the HID tap.
  void send(const aim_point &aim, CGEventRef event) {
    CGEventSetLocation(event, aim.at);
    CGEventSetFlags(event, 0);
    if (aim.window != 0) {
      CGEventSetIntegerValueField(event, window_number_field, aim.window);
      set_window_location()(event, CGPointMake(aim.at.x - aim.window_origin.x, aim.at.y - aim.window_origin.y));
      CGEventPostToPid(aim.pid, event);
      return;
    }
    CGEventPost(kCGHIDEventTap, event);
    ++posted_events;
  }

  void post(const aim_point &aim, scroll_frame frame) {
    CGEventRef event =
        CGEventCreateScrollWheelEvent2(source, kCGScrollEventUnitPixel, 2, frame.dy, frame.dx, 0);
    if (event == nullptr) {
      return;
    }
    CGEventSetIntegerValueField(event, kCGScrollWheelEventIsContinuous, 1);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventScrollPhase, phase_value(frame.phase));
    send(aim, event);
    CFRelease(event);
  }

  // Points the animation at `at`, ending a gesture aimed elsewhere first.
  // `home` is where to put the pointer back once scrolling stops, when `at`
  // takes it away from there.
  void aim(const aim_point &at, std::optional<CGPoint> home) {
    if (has_point && !at.same_as(point) && animator.active()) {
      animator.cancel();
      for (const auto &frame : animator.tick(0.0)) {
        post(point, frame);
      }
    }
    point = at;
    has_point = true;
    if (home && !pointer_home) {
      set_home(*home);  // an earlier hop's home stays the one to return to
    }
  }

  static auto applied_scroll_events() -> std::uint32_t {
    return CGEventSourceCounterForEventType(kCGEventSourceStateHIDSystemState, kCGEventScrollWheel);
  }

  void set_home(CGPoint home) {
    pointer_home = home;
    posted_at_home = posted_events;
    applied_at_home = applied_scroll_events();
  }

  // Once scrolling stops: puts the pointer back where it was, unless the user
  // has moved it since.
  void return_pointer() {
    if (!pointer_home) {
      return;
    }
    const CGPoint home = *pointer_home;
    pointer_home.reset();
    // Wait (briefly) until the window server has applied every event posted
    // since: a burst is posted at once, and an event still on its way would
    // carry the pointer off again.
    const auto posted = static_cast<std::uint32_t>(posted_events - posted_at_home);
    const auto deadline = clock::now() + std::chrono::milliseconds{100};
    while (static_cast<std::uint32_t>(applied_scroll_events() - applied_at_home) < posted &&
           clock::now() < deadline) {
      usleep(1000);
    }
    if (!near(pointer_location(), point.at)) {
      return;  // the user moved it
    }
    if (CGWarpMouseCursorPosition(home) == kCGErrorSuccess) {
      // A warp otherwise holds back the user's own mouse moves for ~0.25 s.
      (void)CGAssociateMouseAndMouseCursorPosition(true);
    }
  }

  void start_timer() {
    if (timer_running) {
      return;
    }
    timer_running = true;
    last_tick = clock::now();
    dispatch_resume(timer);
  }

  void on_tick() {
    const auto now = clock::now();
    const double dt = std::min(std::chrono::duration<double>(now - last_tick).count(), 0.05);
    last_tick = now;
    for (const auto &frame : animator.tick(dt)) {
      post(point, frame);
    }
    if (!animator.active()) {
      timer_running = false;
      dispatch_suspend(timer);
      return_pointer();
    }
  }

  void jump_burst(const aim_point &at, std::optional<CGPoint> home, scroll_kind kind, bool native) {
    if (animator.active()) {
      animator.cancel();
      for (const auto &frame : animator.tick(0.0)) {
        post(point, frame);
      }
    }
    point = at;
    has_point = true;
    if (home && !pointer_home) {
      set_home(*home);
    }
    burst(at, kind, native);
    if (!animator.active()) {
      return_pointer();
    }
  }

  void burst(const aim_point &at, scroll_kind kind, bool native) {
    const std::int32_t sign = kind == scroll_kind::jump_top ? 1 : -1;
    if (!native) {
      post(at, {.phase = scroll_phase::began});
      for (int i = 0; i < jump_phased_events; ++i) {
        post(at, {.dy = sign * jump_phased_pixels, .phase = scroll_phase::changed});
      }
      post(at, {.phase = scroll_phase::ended});
      return;
    }
    for (int i = 0; i < jump_wheel_events; ++i) {
      CGEventRef event =
          CGEventCreateScrollWheelEvent2(source, kCGScrollEventUnitPixel, 1, sign * jump_wheel_pixels, 0, 0);
      if (event == nullptr) {
        return;
      }
      send(at, event);
      CFRelease(event);
    }
  }
};

namespace {

using state_ptr = std::shared_ptr<scroller::state>;

template <typename Fn>
struct job final {
  state_ptr state;
  Fn fn;
};

// Runs `fn(state_ptr&)` on `queue`; the job keeps the state alive.
template <typename Fn>
void run_on(dispatch_queue_t queue, state_ptr state, Fn fn) {
  dispatch_async_f(queue, new job<Fn>{std::move(state), std::move(fn)}, [](void *raw) {
    std::unique_ptr<job<Fn>> work{static_cast<job<Fn> *>(raw)};
    work->fn(work->state);
  });
}

}  // namespace

scroller::scroller(dispatch_queue_t ax_queue) : state_(std::make_shared<state>()) {
  state_->ax_queue = ax_queue;
  const auto attributes =
      dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
  state_->scroll_queue = dispatch_queue_create("com.jjkr.spacehound.keyboard-navigation.scroll", attributes);
  state_->source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
  if (state_->source != nullptr) {
    CGEventSourceSetUserData(state_->source, detail::synthetic_event_marker);
  }
  state_->timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, state_->scroll_queue);
  const auto interval = static_cast<std::uint64_t>(frame_interval_seconds * NSEC_PER_SEC);
  dispatch_source_set_timer(state_->timer, dispatch_time(DISPATCH_TIME_NOW, 0), interval, NSEC_PER_MSEC);
  // The timer only runs between start_timer() and the destructor's cancel,
  // while this object holds the state.
  dispatch_set_context(state_->timer, state_.get());
  dispatch_source_set_event_handler_f(state_->timer, [](void *raw) { static_cast<state *>(raw)->on_tick(); });
  // Created suspended; start_timer() resumes it.
}

scroller::~scroller() {
  // Stop the timer on its own queue, so no tick runs after this, and end any
  // gesture in flight. Jobs still queued find `stopped` set.
  dispatch_sync_f(state_->scroll_queue, state_.get(), [](void *raw) {
    auto *self = static_cast<state *>(raw);
    if (self->animator.active()) {
      self->animator.cancel();
      for (const auto &frame : self->animator.tick(0.0)) {
        self->post(self->point, frame);
      }
    }
    self->return_pointer();
    self->stopped = true;
    dispatch_source_cancel(self->timer);
    if (!self->timer_running) {
      dispatch_resume(self->timer);  // a suspended source must not be released
    }
    self->timer_running = true;  // never resume it again
  });
}

void scroller::scroll(action act, int step, bool smooth) {
  run_on(state_->ax_queue, state_, [act, step, smooth](state_ptr &self) {
    const auto start = clock::now();
    const scroll_target *resolved = self->resolve_target();
    const double ms = std::chrono::duration<double, std::milli>(clock::now() - start).count();
    if (resolved == nullptr) {
      os_log_info(diagnostics::keyboard_navigation_log(), "Scroll: no target (action=%{public}s)",
                  action_id(act).data());
      return;
    }
    const auto request = plan_scroll(act, step, resolved->frame.size.height);
    if (!request) {
      return;
    }
    os_log_debug(diagnostics::keyboard_navigation_log(),
                 "Scroll (action=%{public}s target=%{public}s native=%{public}d bar=%{public}d ms=%{public}.2f)",
                 action_id(act).data(), resolved->kind, resolved->native ? 1 : 0, resolved->scroll_bar ? 1 : 0, ms);
    if (request->kind != scroll_kind::step && self->jump_with_scroll_bar(*resolved, request->kind)) {
      return;
    }
    // Scroll events go to the window under their location, and through the
    // window server they take the pointer there. So:
    // - pointer over the target (in a window of its app): aim at the pointer,
    //   through the HID tap, like a trackpad. Nothing moves.
    // - otherwise: aim at the target's centre, posted straight to the app
    //   (see `window_number_field`), so the pointer stays and nothing under
    //   it sees a move. Without that route, through the HID tap, with the
    //   pointer put back once the scroll stops.
    const CGPoint pointer = pointer_location();
    std::vector<control::detail::window_record> windows;
    (void)control::detail::load_on_screen_windows(windows);
    aim_point at{.at = resolved->point, .pid = resolved->pid};
    std::optional<CGPoint> home;
    const auto *under_pointer = window_at(windows, pointer);
    if (CGRectContainsPoint(resolved->frame, pointer) && under_pointer != nullptr &&
        under_pointer->pid == resolved->pid) {
      at.at = pointer;
    } else if (const auto *window = set_window_location() != nullptr
                                        ? window_at(windows, resolved->point, resolved->pid)
                                        : nullptr) {
      at.window = window->window_id;
      at.window_origin = window->bounds.origin;
    } else {
      home = pointer;
    }
    if (request->kind != scroll_kind::step) {
      run_on(self->scroll_queue, self,
             [at, home, kind = request->kind, native = resolved->native](state_ptr &target) {
               if (!target->stopped) {
                 target->jump_burst(at, home, kind, native);
               }
             });
      return;
    }
    run_on(self->scroll_queue, self, [at, home, distance = request->delta, smooth](state_ptr &target) {
      if (target->stopped) {
        return;
      }
      target->aim(at, home);
      target->animator.set_smooth(smooth);
      target->animator.add_distance(distance);
      target->start_timer();
    });
  });
}

void scroller::hold(action act, int step) {
  const auto velocity = hold_velocity(act, step);
  if (!velocity) {
    return;
  }
  // Through the AX queue, so it lands after the key-down's scroll.
  run_on(state_->ax_queue, state_, [velocity = *velocity](state_ptr &self) {
    run_on(self->scroll_queue, self, [velocity](state_ptr &target) {
      if (target->stopped || !target->has_point) {
        return;
      }
      target->animator.set_velocity(velocity);
      target->start_timer();
    });
  });
}

void scroller::release() {
  run_on(state_->ax_queue, state_, [](state_ptr &self) {
    run_on(self->scroll_queue, self, [](state_ptr &target) {
      if (target->stopped) {
        return;
      }
      target->animator.release();
      if (target->animator.active()) {
        target->start_timer();
      }
    });
  });
}

}  // namespace spacehound::keynav
