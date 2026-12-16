// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

// Phase 0 spikes for keyboard navigation (docs/keyboard-navigation.md §8).
// Loaded by the KeyNavProbe.app host; run through examples/keynav_probe/run.sh.
//
// Output never includes element titles, values or URLs from other apps: only
// roles, counts, timings, AX error codes and the fixture's own element ids.
//
//   hints BUNDLE [--window PREFIX] [--runs N] [--fixture] [--manual-ax] [--menubar]
//         Time hint-target collection strategies on the app's window.
//   audit BUNDLE [--window PREFIX] [--manual-ax]
//         Which roles advertise AXPress in the window (web press signal).
//   focus BUNDLE [--window PREFIX] [--hung-pid PID]
//         Focus notifications, latency and classification per element kind.
//   scroll BUNDLE [--window PREFIX] [--web]
//         Scroll delivery: location-tagged, post-to-pid, warp; smooth; gg/G.
//   menu BUNDLE MENU_TITLE [ITEM_TITLE]
//         Open a menu bar menu, overlay hints at the assistive-tech level,
//         check the menu survives, then press ITEM_TITLE or cancel.
//   extras
//         Enumerate menu bar extras of every running app, serial and parallel.
//   tap BUNDLE [--window PREFIX] [--hung-pid PID]
//         Event tap on a background thread vs. the main thread.
//   windows BUNDLE / close BUNDLE TITLE_PREFIX
//         List an app's windows (fixture titles only) / close fixture windows.
//   hang SECONDS PIDFILE [--window]
//         Become an app whose main thread blocks (target for timeouts);
//         --window takes keyboard focus first.
//   swhang PIDFILE [--global]
//         System-wide vs. per-app focus reads while the focused app hangs.
//   fixture [SECONDS]
//         A window with a text field and a table, for `runtime`.
//   runtime SETTINGS_PATH FIXTURE_PID [--spotlight]
//         Run the real runtime with keyboard navigation on (runtime_check.mm).
//   browsers SETTINGS_PATH URL BUNDLE...
//         Open the fixture page in each browser and check scrolling there.
//   jumps BUNDLE...
//         Compare encodings of a gg/G scroll burst on the fixture page
//         (served at http://127.0.0.1:8765/page.html).
//   chromeax PID walk|manual|enhanced|pulse|collect|spacehound
//         How a (fresh) Chromium browser's accessibility tree gets switched
//         on: the system-wide focus read before and after each way.
//   collect BUNDLE...
//         Run the real hint collector on each app's raised window (counts and
//         timings only; nothing is activated).
//   tabs BUNDLE
//         Count the tabs in an app's focused window, as `browsers` does.
//   press KEYCODE
//         Post one key press at the HID level, as a keyboard would.
//   listen [SECONDS]
//         Print the scroll and mouse-moved events seen at the HID level.
//   post-test MODE X Y [PID]
//         Post a short phased scroll at X,Y and report whether the pointer
//         moved and the page scrolled. MODE: hid, session, disassoc, pid,
//         or pid plus `51` (window field), `win` (public window fields) and
//         `loc` (window location), e.g. pid51loc. Run the fixture with
//         KN_LOG_SCROLLS=1 (and KN_DUMP=1) to see what AppKit receives.
//   electron SETTINGS BUNDLE
//         Brings a freshly launched Electron app forward with the runtime
//         running: its accessibility tree must come on without a key.
//   menus SUBCOMMAND ...
//         Phase 4 spike on menus and status items (see menu_spike.mm).

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <QuartzCore/QuartzCore.h>
#include <ApplicationServices/ApplicationServices.h>
#include <dispatch/dispatch.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <mutex>
#include <optional>
#include <set>
#include <string>
#include <thread>
#include <utility>
#include <vector>

namespace {

// ---------------------------------------------------------------------------
// Basics

using steady = std::chrono::steady_clock;

auto ms_since(steady::time_point start) -> double {
  return std::chrono::duration<double, std::milli>(steady::now() - start).count();
}

void out(const char *format, ...) __attribute__((format(printf, 1, 2)));
void out(const char *format, ...) {
  va_list args;
  va_start(args, format);
  std::vprintf(format, args);
  va_end(args);
  std::fflush(stdout);
}

void spin(double seconds) {
  CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false);
}

void sleep_ms(double ms) {
  std::this_thread::sleep_for(std::chrono::microseconds(static_cast<long long>(ms * 1000)));
}

template <typename T>
class cf final {
 public:
  cf() = default;
  explicit cf(T ref) : ref_(ref) {}
  cf(const cf &other) : ref_(other.ref_) {
    if (ref_ != nullptr) {
      CFRetain(ref_);
    }
  }
  cf(cf &&other) noexcept : ref_(std::exchange(other.ref_, nullptr)) {}
  auto operator=(cf other) noexcept -> cf & {
    std::swap(ref_, other.ref_);
    return *this;
  }
  ~cf() {
    if (ref_ != nullptr) {
      CFRelease(ref_);
    }
  }
  static auto retain(T ref) -> cf {
    if (ref != nullptr) {
      CFRetain(ref);
    }
    return cf{ref};
  }
  [[nodiscard]] auto get() const -> T { return ref_; }
  explicit operator bool() const { return ref_ != nullptr; }

 private:
  T ref_ = nullptr;
};

using element = cf<AXUIElementRef>;

struct stats final {
  std::vector<double> samples;
  void add(double value) { samples.push_back(value); }
  [[nodiscard]] auto pct(double p) const -> double {
    if (samples.empty()) {
      return 0;
    }
    auto sorted = samples;
    std::sort(sorted.begin(), sorted.end());
    const auto index = static_cast<std::size_t>(std::lround(p * static_cast<double>(sorted.size() - 1)));
    return sorted[index];
  }
  [[nodiscard]] auto max() const -> double {
    return samples.empty() ? 0 : *std::max_element(samples.begin(), samples.end());
  }
};

// ---------------------------------------------------------------------------
// AX helpers

std::atomic<long> g_ax_calls{0};

auto copy_attr(AXUIElementRef el, CFStringRef attr, AXError *error = nullptr) -> cf<CFTypeRef> {
  g_ax_calls.fetch_add(1, std::memory_order_relaxed);
  CFTypeRef value = nullptr;
  const AXError result = AXUIElementCopyAttributeValue(el, attr, &value);
  if (error != nullptr) {
    *error = result;
  }
  return result == kAXErrorSuccess ? cf<CFTypeRef>{value} : cf<CFTypeRef>{};
}

auto to_string(CFTypeRef value) -> std::string {
  if (value == nullptr || CFGetTypeID(value) != CFStringGetTypeID()) {
    return {};
  }
  const auto string = static_cast<CFStringRef>(value);
  const CFIndex length = CFStringGetLength(string);
  std::string buffer(static_cast<std::size_t>(CFStringGetMaximumSizeForEncoding(length, kCFStringEncodingUTF8)) + 1, '\0');
  if (!CFStringGetCString(string, buffer.data(), static_cast<CFIndex>(buffer.size()), kCFStringEncodingUTF8)) {
    return {};
  }
  buffer.resize(std::strlen(buffer.c_str()));
  return buffer;
}

auto string_attr(AXUIElementRef el, CFStringRef attr) -> std::string {
  return to_string(copy_attr(el, attr).get());
}

auto is_ax_error_value(CFTypeRef value) -> bool {
  return value != nullptr && CFGetTypeID(value) == AXValueGetTypeID() &&
         AXValueGetType(static_cast<AXValueRef>(value)) == kAXValueTypeAXError;
}

auto bool_of(CFTypeRef value, bool fallback) -> bool {
  if (value == nullptr) {
    return fallback;
  }
  if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
    return CFBooleanGetValue(static_cast<CFBooleanRef>(value)) != 0;
  }
  if (CFGetTypeID(value) == CFNumberGetTypeID()) {
    int number = 0;
    CFNumberGetValue(static_cast<CFNumberRef>(value), kCFNumberIntType, &number);
    return number != 0;
  }
  return fallback;
}

auto double_of(CFTypeRef value) -> std::optional<double> {
  if (value == nullptr || CFGetTypeID(value) != CFNumberGetTypeID()) {
    return std::nullopt;
  }
  double number = 0;
  CFNumberGetValue(static_cast<CFNumberRef>(value), kCFNumberDoubleType, &number);
  return number;
}

auto point_of(CFTypeRef value) -> std::optional<CGPoint> {
  if (value == nullptr || CFGetTypeID(value) != AXValueGetTypeID()) {
    return std::nullopt;
  }
  CGPoint point{};
  if (AXValueGetValue(static_cast<AXValueRef>(value), kAXValueTypeCGPoint, &point) == 0) {
    return std::nullopt;
  }
  return point;
}

auto size_of(CFTypeRef value) -> std::optional<CGSize> {
  if (value == nullptr || CFGetTypeID(value) != AXValueGetTypeID()) {
    return std::nullopt;
  }
  CGSize size{};
  if (AXValueGetValue(static_cast<AXValueRef>(value), kAXValueTypeCGSize, &size) == 0) {
    return std::nullopt;
  }
  return size;
}

auto frame_of(AXUIElementRef el) -> std::optional<CGRect> {
  const auto position = point_of(copy_attr(el, kAXPositionAttribute).get());
  const auto size = size_of(copy_attr(el, kAXSizeAttribute).get());
  if (!position || !size) {
    return std::nullopt;
  }
  return CGRect{*position, *size};
}

auto has_area(const CGRect &rect) -> bool {
  return rect.size.width > 0.5 && rect.size.height > 0.5;
}

auto area(const CGRect &rect) -> double {
  return rect.size.width * rect.size.height;
}

auto center(const CGRect &rect) -> CGPoint {
  return CGPoint{CGRectGetMidX(rect), CGRectGetMidY(rect)};
}

auto action_names(AXUIElementRef el) -> std::set<std::string> {
  g_ax_calls.fetch_add(1, std::memory_order_relaxed);
  CFArrayRef names = nullptr;
  std::set<std::string> result;
  if (AXUIElementCopyActionNames(el, &names) != kAXErrorSuccess || names == nullptr) {
    return result;
  }
  for (CFIndex i = 0; i < CFArrayGetCount(names); ++i) {
    result.insert(to_string(CFArrayGetValueAtIndex(names, i)));
  }
  CFRelease(names);
  return result;
}

auto children_of(CFTypeRef value) -> std::vector<element> {
  std::vector<element> result;
  if (value == nullptr || CFGetTypeID(value) != CFArrayGetTypeID()) {
    return result;
  }
  const auto array = static_cast<CFArrayRef>(value);
  const CFIndex count = CFArrayGetCount(array);
  result.reserve(static_cast<std::size_t>(count));
  for (CFIndex i = 0; i < count; ++i) {
    const auto child = CFArrayGetValueAtIndex(array, i);
    if (child != nullptr && CFGetTypeID(child) == AXUIElementGetTypeID()) {
      result.push_back(element::retain(static_cast<AXUIElementRef>(const_cast<void *>(child))));
    }
  }
  return result;
}

// One CopyMultipleAttributeValues round trip for the attributes traversal needs.
struct node final {
  std::string role;
  std::string subrole;
  std::optional<CGRect> frame;
  bool enabled = true;
  std::string dom_id;
  cf<CFTypeRef> children;
  bool ok = false;
};

auto fetch_node(AXUIElementRef el, bool with_children, bool with_dom_id) -> node {
  node result;
  std::vector<CFStringRef> names = {kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute,
                                    kAXSizeAttribute, kAXEnabledAttribute};
  if (with_children) {
    names.push_back(kAXChildrenAttribute);
  }
  if (with_dom_id) {
    names.push_back(CFSTR("AXDOMIdentifier"));
  }
  cf<CFArrayRef> attributes{CFArrayCreate(kCFAllocatorDefault,
                                          reinterpret_cast<const void **>(names.data()),
                                          static_cast<CFIndex>(names.size()), &kCFTypeArrayCallBacks)};
  g_ax_calls.fetch_add(1, std::memory_order_relaxed);
  CFArrayRef values = nullptr;
  if (AXUIElementCopyMultipleAttributeValues(el, attributes.get(), 0, &values) != kAXErrorSuccess ||
      values == nullptr) {
    return result;
  }
  cf<CFArrayRef> owned{values};
  auto value_at = [&](std::size_t index) -> CFTypeRef {
    if (static_cast<CFIndex>(index) >= CFArrayGetCount(values)) {
      return nullptr;
    }
    const CFTypeRef value = CFArrayGetValueAtIndex(values, static_cast<CFIndex>(index));
    return is_ax_error_value(value) ? nullptr : value;
  };
  result.ok = true;
  result.role = to_string(value_at(0));
  result.subrole = to_string(value_at(1));
  const auto position = point_of(value_at(2));
  const auto size = size_of(value_at(3));
  if (position && size) {
    result.frame = CGRect{*position, *size};
  }
  result.enabled = bool_of(value_at(4), true);
  std::size_t next = 5;
  if (with_children) {
    result.children = cf<CFTypeRef>::retain(value_at(next++));
  }
  if (with_dom_id) {
    result.dom_id = to_string(value_at(next));
  }
  return result;
}

auto pid_for_bundle(const std::string &bundle_id) -> pid_t {
  NSArray<NSRunningApplication *> *apps =
      [NSRunningApplication runningApplicationsWithBundleIdentifier:@(bundle_id.c_str())];
  return apps.count > 0 ? apps.firstObject.processIdentifier : 0;
}

auto app_element(pid_t pid) -> element {
  return element{AXUIElementCreateApplication(pid)};
}

auto window_title_matches(AXUIElementRef window, const std::string &prefix) -> bool {
  return prefix.empty() || string_attr(window, kAXTitleAttribute).rfind(prefix, 0) == 0;
}

// The window to probe: the first whose title starts with `prefix`, else the
// focused window.
auto find_window(AXUIElementRef app, const std::string &prefix) -> element {
  if (!prefix.empty()) {
    for (auto &window : children_of(copy_attr(app, kAXWindowsAttribute).get())) {
      if (window_title_matches(window.get(), prefix)) {
        return window;
      }
    }
    return {};
  }
  for (CFStringRef attr : {kAXFocusedWindowAttribute, kAXMainWindowAttribute}) {
    auto window = copy_attr(app, attr);
    if (window && CFGetTypeID(window.get()) == AXUIElementGetTypeID()) {
      return element::retain(static_cast<AXUIElementRef>(const_cast<void *>(window.get())));
    }
  }
  auto windows = children_of(copy_attr(app, kAXWindowsAttribute).get());
  return windows.empty() ? element{} : windows.front();
}

auto system_wide() -> element {
  return element{AXUIElementCreateSystemWide()};
}

auto focused_app_pid() -> pid_t {
  auto sw = system_wide();
  auto app = copy_attr(sw.get(), kAXFocusedApplicationAttribute);
  pid_t pid = 0;
  if (app && CFGetTypeID(app.get()) == AXUIElementGetTypeID()) {
    AXUIElementGetPid(static_cast<AXUIElementRef>(const_cast<void *>(app.get())), &pid);
  }
  return pid;
}

// Brings the app and window forward. NSRunningApplication activation from a
// background agent can be refused (cooperative activation), so AXFrontmost and
// AXRaise do the work.
auto bring_forward(pid_t pid, AXUIElementRef window) -> bool {
  auto app = app_element(pid);
  AXUIElementSetAttributeValue(app.get(), kAXFrontmostAttribute, kCFBooleanTrue);
  if (window != nullptr) {
    AXUIElementSetAttributeValue(window, kAXMainAttribute, kCFBooleanTrue);
    AXUIElementPerformAction(window, kAXRaiseAction);
  }
  for (int i = 0; i < 40; ++i) {
    if (focused_app_pid() == pid) {
      sleep_ms(250);
      return true;
    }
    sleep_ms(25);
  }
  [[NSRunningApplication runningApplicationWithProcessIdentifier:pid]
      activateWithOptions:NSApplicationActivateAllWindows];
  sleep_ms(400);
  return focused_app_pid() == pid;
}

auto set_manual_accessibility(pid_t pid) -> void {
  auto app = app_element(pid);
  const AXError manual =
      AXUIElementSetAttributeValue(app.get(), CFSTR("AXManualAccessibility"), kCFBooleanTrue);
  out("  AXManualAccessibility=true -> err=%d\n", manual);
  sleep_ms(800);
}

// ---------------------------------------------------------------------------
// Hint collection strategies

const std::set<std::string> &actionable_roles() {
  static const std::set<std::string> roles = {
      "AXButton",        "AXLink",       "AXCheckBox",  "AXRadioButton",        "AXPopUpButton",
      "AXMenuButton",    "AXMenuItem",   "AXMenuBarItem", "AXDisclosureTriangle", "AXTextField",
      "AXTextArea",      "AXComboBox",   "AXSlider",    "AXIncrementor",        "AXRow",
      "AXDockItem",      "AXColorWell",  "AXSearchField",
  };
  return roles;
}

struct target final {
  element ref;
  std::string role;
  CGRect frame{};
  std::string dom_id;
};

struct collect_options final {
  bool batched = true;
  bool prune = true;
  bool visible_rows = true;
  bool predicate = false;
  bool parallel = false;
  bool naive_actions = false;  // naive: also ask every node for its actions
  bool dom_ids = false;
  std::size_t max_nodes = 40000;
  double deadline_ms = 20000;
};

struct collect_result final {
  double ms = 0;
  long ax_calls = 0;
  std::size_t nodes = 0;
  std::size_t web_areas = 0;
  std::size_t predicate_results = 0;
  std::string predicate_note;
  bool capped = false;
  std::vector<target> targets;
};

class collector final {
 public:
  explicit collector(collect_options options) : options_(options) {}

  auto run(AXUIElementRef root, CGRect clip) -> collect_result {
    const long calls_before = g_ax_calls.load();
    start_ = steady::now();
    if (options_.parallel) {
      walk_parallel(root, clip);
    } else {
      walk(root, clip, 0);
    }
    result_.ms = ms_since(start_);
    result_.ax_calls = g_ax_calls.load() - calls_before;
    result_.nodes = nodes_.load();
    return std::move(result_);
  }

 private:
  auto over_budget() -> bool {
    if (nodes_.load(std::memory_order_relaxed) >= options_.max_nodes ||
        ms_since(start_) > options_.deadline_ms) {
      capped_.store(true);
      result_.capped = true;
      return true;
    }
    return false;
  }

  auto load(AXUIElementRef el) -> node {
    if (options_.batched) {
      return fetch_node(el, true, options_.dom_ids);
    }
    node result;
    result.ok = true;
    result.role = string_attr(el, kAXRoleAttribute);
    result.subrole = string_attr(el, kAXSubroleAttribute);
    result.frame = frame_of(el);
    result.enabled = bool_of(copy_attr(el, kAXEnabledAttribute).get(), true);
    result.children = copy_attr(el, kAXChildrenAttribute);
    if (options_.dom_ids) {
      result.dom_id = string_attr(el, CFSTR("AXDOMIdentifier"));
    }
    return result;
  }

  void add_target(AXUIElementRef el, const node &info) {
    std::lock_guard lock{mutex_};
    result_.targets.push_back(target{element::retain(el), info.role,
                                     info.frame.value_or(CGRectZero), info.dom_id});
  }

  auto is_actionable(AXUIElementRef el, const node &info) -> bool {
    if (!info.enabled && info.role != "AXRow") {
      return false;
    }
    if (actionable_roles().contains(info.role)) {
      return true;
    }
    if (options_.naive_actions) {
      return action_names(el).contains("AXPress");
    }
    return false;
  }

  auto visible_children(AXUIElementRef el, const node &info) -> std::vector<element> {
    if (options_.visible_rows) {
      CFStringRef visible = nullptr;
      if (info.role == "AXTable" || info.role == "AXOutline") {
        visible = kAXVisibleRowsAttribute;
      } else if (info.role == "AXList" || info.role == "AXGrid" || info.role == "AXBrowser") {
        visible = kAXVisibleChildrenAttribute;
      }
      if (visible != nullptr) {
        auto value = copy_attr(el, visible);
        if (value) {
          auto rows = children_of(value.get());
          if (info.role == "AXTable" || info.role == "AXOutline") {
            // Keep the non-row children (header, scroll bars) too.
            for (auto &child : children_of(info.children.get())) {
              const auto role = string_attr(child.get(), kAXRoleAttribute);
              if (role != "AXRow" && role != "AXColumn") {
                rows.push_back(child);
              }
            }
          }
          return rows;
        }
      }
    }
    return children_of(info.children.get());
  }

  void walk(AXUIElementRef el, CGRect clip, int depth) {
    if (depth > 60 || over_budget()) {
      return;
    }
    nodes_.fetch_add(1, std::memory_order_relaxed);
    const node info = load(el);
    if (!info.ok) {
      return;
    }
    if (options_.prune && info.frame && has_area(*info.frame) &&
        !CGRectIntersectsRect(*info.frame, clip)) {
      return;
    }
    CGRect child_clip = clip;
    if (info.role == "AXScrollArea" && info.frame && has_area(*info.frame)) {
      child_clip = CGRectIntersection(clip, *info.frame);
    }
    if (is_actionable(el, info)) {
      if (!options_.prune || (info.frame && CGRectIntersectsRect(*info.frame, clip))) {
        add_target(el, info);
      }
      if (info.role == "AXLink") {
        return;  // a link's children are its text and images
      }
    }
    if (info.role == "AXWebArea") {
      ++result_.web_areas;
      if (options_.predicate && collect_with_predicate(el, child_clip)) {
        return;
      }
    }
    for (auto &child : visible_children(el, info)) {
      walk(child.get(), child_clip, depth + 1);
    }
  }

  void walk_parallel(AXUIElementRef root, CGRect clip) {
    // Two levels serially, then the rest of each subtree on its own worker.
    nodes_.fetch_add(1);
    const node info = load(root);
    std::vector<element> frontier;
    for (auto &child : visible_children(root, info)) {
      nodes_.fetch_add(1);
      const node child_info = load(child.get());
      if (!child_info.ok) {
        continue;
      }
      if (is_actionable(child.get(), child_info)) {
        add_target(child.get(), child_info);
      }
      for (auto &grandchild : visible_children(child.get(), child_info)) {
        frontier.push_back(grandchild);
      }
    }
    dispatch_apply(frontier.size(), dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0),
                   ^(size_t index) {
                     walk(frontier[index].get(), clip, 2);
                   });
  }

  auto collect_with_predicate(AXUIElementRef web_area, CGRect clip) -> bool {
    static CFStringRef keys[] = {CFSTR("AXLinkSearchKey"), CFSTR("AXButtonSearchKey"),
                                 CFSTR("AXControlSearchKey"), CFSTR("AXTextFieldSearchKey"),
                                 CFSTR("AXCheckBoxSearchKey"), CFSTR("AXRadioGroupSearchKey"),
                                 CFSTR("AXKeyboardFocusableSearchKey")};
    auto search = [&](CFTypeRef key, AXError &error) -> std::vector<element> {
      const int limit = 3000;
      cf<CFNumberRef> limit_number{CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &limit)};
      const void *dict_keys[] = {CFSTR("AXSearchKey"), CFSTR("AXResultsLimit"),
                                 CFSTR("AXDirection"), CFSTR("AXVisibleOnly"),
                                 CFSTR("AXImmediateDescendantsOnly")};
      const void *dict_values[] = {key, limit_number.get(), CFSTR("AXDirectionNext"),
                                   kCFBooleanTrue, kCFBooleanFalse};
      cf<CFDictionaryRef> predicate{CFDictionaryCreate(
          kCFAllocatorDefault, dict_keys, dict_values, 5, &kCFTypeDictionaryKeyCallBacks,
          &kCFTypeDictionaryValueCallBacks)};
      g_ax_calls.fetch_add(1);
      CFTypeRef found = nullptr;
      error = AXUIElementCopyParameterizedAttributeValue(
          web_area, CFSTR("AXUIElementsForSearchPredicate"), predicate.get(), &found);
      cf<CFTypeRef> owned{found};
      return error == kAXErrorSuccess ? children_of(found) : std::vector<element>{};
    };

    cf<CFArrayRef> all_keys{CFArrayCreate(kCFAllocatorDefault, reinterpret_cast<const void **>(keys),
                                          std::size(keys), &kCFTypeArrayCallBacks)};
    AXError error = kAXErrorSuccess;
    auto found = search(all_keys.get(), error);
    std::string note = "array-key err=" + std::to_string(error) + " n=" + std::to_string(found.size());
    if (found.empty()) {
      // Try each key on its own and merge.
      note += " | per-key:";
      for (CFStringRef key : keys) {
        AXError key_error = kAXErrorSuccess;
        auto part = search(key, key_error);
        note += " " + to_string(key).substr(2, 6) + "=" +
                (key_error == kAXErrorSuccess ? std::to_string(part.size()) : "e" + std::to_string(key_error));
        for (auto &el : part) {
          found.push_back(el);
        }
      }
    }
    result_.predicate_note = note;
    if (found.empty()) {
      return false;
    }
    // Dedupe.
    std::vector<element> unique;
    cf<CFMutableSetRef> seen{CFSetCreateMutable(kCFAllocatorDefault, 0, &kCFTypeSetCallBacks)};
    for (auto &el : found) {
      if (!CFSetContainsValue(seen.get(), el.get())) {
        CFSetAddValue(seen.get(), el.get());
        unique.push_back(el);
      }
    }
    result_.predicate_note += " unique=" + std::to_string(unique.size()) + " call+dedupe=" +
                              std::to_string(static_cast<int>(ms_since(start_))) + "ms";
    result_.predicate_results += unique.size();
    for (auto &el : unique) {
      nodes_.fetch_add(1);
      const node info = fetch_node(el.get(), false, options_.dom_ids);
      if (!info.ok || !info.frame || !CGRectIntersectsRect(*info.frame, clip)) {
        continue;
      }
      if (!info.enabled) {
        continue;
      }
      add_target(el.get(), info);
    }
    return true;
  }

  collect_options options_;
  collect_result result_;
  steady::time_point start_;
  std::atomic<std::size_t> nodes_{0};
  std::atomic<bool> capped_{false};
  std::mutex mutex_;
};

auto screen_union() -> CGRect {
  CGRect bounds = CGRectNull;
  uint32_t count = 0;
  CGDirectDisplayID displays[16];
  CGGetActiveDisplayList(16, displays, &count);
  for (uint32_t i = 0; i < count; ++i) {
    bounds = CGRectUnion(bounds, CGDisplayBounds(displays[i]));
  }
  return bounds;
}

const std::vector<std::string> fixture_expected = {
    "kn-link", "kn-button", "kn-input", "kn-checkbox", "kn-select", "kn-textarea", "kn-ce",
    "kn-div-click", "kn-role-button", "kn-tabindex", "kn-inner-link", "kn-iframe-link",
    "kn-iframe-input"};
const std::vector<std::string> fixture_hidden = {"kn-inner-hidden-link", "kn-offscreen-link"};

void print_result(const char *name, const collect_result &result, bool fixture) {
  std::map<std::string, int> roles;
  for (const auto &t : result.targets) {
    ++roles[t.role];
  }
  out("  %-18s %8.1f ms  ax=%-6ld nodes=%-6zu targets=%-5zu%s%s\n", name, result.ms,
      result.ax_calls, result.nodes, result.targets.size(), result.capped ? " CAPPED" : "",
      result.web_areas > 0 ? (" webareas=" + std::to_string(result.web_areas)).c_str() : "");
  if (!result.predicate_note.empty()) {
    out("      predicate: %s\n", result.predicate_note.c_str());
  }
  std::string role_line;
  std::vector<std::pair<int, std::string>> sorted;
  for (auto &[role, count] : roles) {
    sorted.emplace_back(count, role);
  }
  std::sort(sorted.rbegin(), sorted.rend());
  for (std::size_t i = 0; i < sorted.size() && i < 10; ++i) {
    role_line += " " + sorted[i].second.substr(2) + "=" + std::to_string(sorted[i].first);
  }
  out("      roles:%s\n", role_line.c_str());
  if (fixture) {
    std::set<std::string> ids;
    for (const auto &t : result.targets) {
      if (!t.dom_id.empty()) {
        ids.insert(t.dom_id);
      }
    }
    std::string found;
    std::string missing;
    std::string leaked;
    for (const auto &id : fixture_expected) {
      (ids.contains(id) ? found : missing) += " " + id.substr(3);
    }
    for (const auto &id : fixture_hidden) {
      if (ids.contains(id)) {
        leaked += " " + id.substr(3);
      }
    }
    out("      fixture found:%s\n      fixture MISSING:%s\n      hidden but hinted:%s\n",
        found.c_str(), missing.empty() ? " -" : missing.c_str(), leaked.empty() ? " -" : leaked.c_str());
  }
}

// ---------------------------------------------------------------------------
// Argument parsing

struct args final {
  std::vector<std::string> positional;
  std::map<std::string, std::string> options;
  [[nodiscard]] auto flag(const std::string &name) const -> bool { return options.contains(name); }
  [[nodiscard]] auto get(const std::string &name, const std::string &fallback = "") const -> std::string {
    auto it = options.find(name);
    return it == options.end() ? fallback : it->second;
  }
};

auto parse_args(int argc, char **argv, int first) -> args {
  args result;
  for (int i = first; i < argc; ++i) {
    std::string arg = argv[i];
    if (arg.rfind("--", 0) == 0) {
      std::string value;
      if (i + 1 < argc && std::string(argv[i + 1]).rfind("--", 0) != 0 &&
          (arg == "--window" || arg == "--runs" || arg == "--hung-pid")) {
        value = argv[++i];
      }
      result.options[arg.substr(2)] = value;
    } else {
      result.positional.push_back(arg);
    }
  }
  return result;
}

struct app_target final {
  pid_t pid = 0;
  element app;
  element window;
};

auto resolve_target(const args &a, bool raise) -> std::optional<app_target> {
  if (a.positional.empty()) {
    out("missing bundle id\n");
    return std::nullopt;
  }
  app_target t;
  t.pid = pid_for_bundle(a.positional[0]);
  if (t.pid == 0) {
    out("%s is not running\n", a.positional[0].c_str());
    return std::nullopt;
  }
  t.app = app_element(t.pid);
  AXUIElementSetMessagingTimeout(t.app.get(), 2.0f);
  if (a.flag("manual-ax")) {
    set_manual_accessibility(t.pid);
  }
  t.window = find_window(t.app.get(), a.get("window"));
  if (!t.window && raise) {
    // AXWindows lists only windows on the current Space: activate first.
    bring_forward(t.pid, nullptr);
    sleep_ms(700);
    t.window = find_window(t.app.get(), a.get("window"));
  }
  if (!t.window) {
    out("no matching window in %s\n", a.positional[0].c_str());
    return std::nullopt;
  }
  if (raise && !bring_forward(t.pid, t.window.get())) {
    out("warning: could not bring %s forward\n", a.positional[0].c_str());
  }
  return t;
}

// ---------------------------------------------------------------------------
// hints

auto cmd_hints(const args &a) -> int {
  auto t = resolve_target(a, true);
  if (!t) {
    return 1;
  }
  const int runs = std::max(1, std::atoi(a.get("runs", "3").c_str()));
  const bool fixture = a.flag("fixture");
  const auto window_frame = frame_of(t->window.get()).value_or(CGRectZero);
  const CGRect clip = CGRectIntersection(window_frame, screen_union());
  out("== hints %s pid=%d window=%.0fx%.0f runs=%d\n", a.positional[0].c_str(), t->pid,
      window_frame.size.width, window_frame.size.height, runs);

  struct strategy {
    const char *name;
    collect_options options;
  };
  std::vector<strategy> strategies = {
      {"naive", {.batched = false, .prune = false, .visible_rows = false, .naive_actions = true}},
      {"batched", {.batched = true, .prune = false, .visible_rows = false}},
      {"batched+pruned", {.batched = true, .prune = true, .visible_rows = true}},
      {"+predicate", {.batched = true, .prune = true, .visible_rows = true, .predicate = true}},
      {"+parallel", {.batched = true, .prune = true, .visible_rows = true, .predicate = true, .parallel = true}},
  };
  for (auto &s : strategies) {
    s.options.dom_ids = fixture;
    stats times;
    collect_result last;
    for (int run = 0; run < runs; ++run) {
      collector c{s.options};
      last = c.run(t->window.get(), clip);
      times.add(last.ms);
      if (std::string(s.name) == "naive" && last.ms > 8000) {
        break;  // one slow naive run is enough
      }
    }
    last.ms = times.pct(0.5);
    print_result(s.name, last, fixture);
    if (times.samples.size() > 1) {
      out("      runs: min=%.1f median=%.1f max=%.1f ms\n", times.pct(0), times.pct(0.5), times.max());
    }
  }

  if (a.flag("menubar")) {
    auto menu_bar = copy_attr(t->app.get(), kAXMenuBarAttribute);
    if (menu_bar) {
      const auto start = steady::now();
      const long calls = g_ax_calls.load();
      auto items = children_of(copy_attr(static_cast<AXUIElementRef>(const_cast<void *>(menu_bar.get())),
                                         kAXChildrenAttribute).get());
      std::size_t with_frame = 0;
      for (auto &item : items) {
        if (fetch_node(item.get(), false, false).frame) {
          ++with_frame;
        }
      }
      out("  menubar: items=%zu framed=%zu %.1f ms ax=%ld\n", items.size(), with_frame,
          ms_since(start), g_ax_calls.load() - calls);
    }
  }
  return 0;
}

// ---------------------------------------------------------------------------
// audit: which roles advertise AXPress

auto cmd_audit(const args &a) -> int {
  auto t = resolve_target(a, true);
  if (!t) {
    return 1;
  }
  out("== audit %s\n", a.positional[0].c_str());
  std::map<std::string, std::pair<int, int>> roles;  // role -> (total, with press)
  std::map<std::string, std::set<std::string>> role_actions;
  std::vector<element> stack{t->window};
  int visited = 0;
  while (!stack.empty() && visited < 6000) {
    auto el = stack.back();
    stack.pop_back();
    ++visited;
    const node info = fetch_node(el.get(), true, false);
    if (!info.ok) {
      continue;
    }
    auto &entry = roles[info.role + (info.subrole.empty() ? "" : "/" + info.subrole)];
    ++entry.first;
    const auto actions = action_names(el.get());
    if (actions.contains("AXPress")) {
      ++entry.second;
    }
    auto &known = role_actions[info.role + (info.subrole.empty() ? "" : "/" + info.subrole)];
    for (const auto &action : actions) {
      if (action != "AXShowMenu" && action != "AXScrollToVisible") {
        known.insert(action.substr(2));
      }
    }
    for (auto &child : children_of(info.children.get())) {
      stack.push_back(child);
    }
  }
  out("  visited=%d%s\n", visited, visited >= 6000 ? " (capped)" : "");
  std::vector<std::pair<int, std::string>> sorted;
  for (auto &[role, counts] : roles) {
    sorted.emplace_back(counts.first, role);
  }
  std::sort(sorted.rbegin(), sorted.rend());
  for (std::size_t i = 0; i < sorted.size() && i < 30; ++i) {
    const auto &counts = roles[sorted[i].second];
    std::string actions;
    for (const auto &action : role_actions[sorted[i].second]) {
      actions += " " + action;
    }
    out("  %-40s total=%-5d press=%-5d actions:%s\n", sorted[i].second.c_str(), counts.first,
        counts.second, actions.c_str());
  }
  return 0;
}

// ---------------------------------------------------------------------------
// focus: notifications and classification

struct classification final {
  const char *kind = "unknown";
  std::string role;
  std::string subrole;
  bool editable_ancestor = false;
  bool editable_attr = false;
  bool text_range_settable = false;
  AXError error = kAXErrorSuccess;
};

auto classify(AXUIElementRef el) -> classification {
  classification c;
  if (el == nullptr) {
    return c;
  }
  const node info = fetch_node(el, false, false);
  if (!info.ok) {
    c.error = kAXErrorCannotComplete;
    return c;
  }
  c.role = info.role;
  c.subrole = info.subrole;
  c.editable_ancestor = static_cast<bool>(copy_attr(el, CFSTR("AXEditableAncestor")));
  c.editable_attr = bool_of(copy_attr(el, CFSTR("AXEditable")).get(), false);
  Boolean settable = false;
  if (AXUIElementIsAttributeSettable(el, kAXSelectedTextRangeAttribute, &settable) == kAXErrorSuccess) {
    c.text_range_settable = settable != 0;
  }
  static const std::set<std::string> text_roles = {"AXTextField", "AXTextArea", "AXComboBox",
                                                    "AXSearchField"};
  if (text_roles.contains(c.role) || c.subrole == "AXSecureTextField" || c.subrole == "AXSearchField" ||
      c.editable_ancestor || c.editable_attr) {
    c.kind = "text_input";
  } else if (c.role == "AXMenu" || c.role == "AXMenuItem") {
    c.kind = "menu_open";
  } else if (c.role.empty() || c.role == "AXApplication") {
    c.kind = "unknown";
  } else {
    c.kind = "non_text";
  }
  return c;
}

auto describe(const classification &c) -> std::string {
  return std::string(c.kind) + " role=" + c.role + (c.subrole.empty() ? "" : "/" + c.subrole) +
         " editableAncestor=" + (c.editable_ancestor ? "y" : "n") + " AXEditable=" +
         (c.editable_attr ? "y" : "n") + " selRangeSettable=" + (c.text_range_settable ? "y" : "n");
}

auto system_focused_element(float timeout) -> element {
  static auto sw = system_wide();
  AXUIElementSetMessagingTimeout(sw.get(), timeout);
  auto value = copy_attr(sw.get(), kAXFocusedUIElementAttribute);
  if (!value || CFGetTypeID(value.get()) != AXUIElementGetTypeID()) {
    return {};
  }
  return element::retain(static_cast<AXUIElementRef>(const_cast<void *>(value.get())));
}

struct notification_log final {
  std::mutex mutex;
  std::vector<std::pair<std::string, steady::time_point>> entries;
};

void observer_callback(AXObserverRef, AXUIElementRef, CFStringRef name, void *context) {
  auto *log = static_cast<notification_log *>(context);
  std::lock_guard lock{log->mutex};
  log->entries.emplace_back(to_string(name), steady::now());
}

// Finds web fixture elements by DOM id, or native candidates by role.
auto find_candidates(AXUIElementRef window) -> std::vector<std::pair<std::string, element>> {
  std::vector<std::pair<std::string, element>> found;
  std::set<std::string> wanted = {"kn-input", "kn-textarea", "kn-ce", "kn-link", "kn-button",
                                  "kn-select", "kn-div-click", "kn-iframe-input"};
  std::set<std::string> native_roles = {"AXTextArea", "AXTextField", "AXOutline", "AXTable",
                                        "AXButton", "AXList", "AXWebArea"};
  std::vector<element> stack{element::retain(window)};
  int visited = 0;
  while (!stack.empty() && visited < 8000) {
    auto el = stack.back();
    stack.pop_back();
    ++visited;
    const node info = fetch_node(el.get(), true, true);
    if (!info.ok) {
      continue;
    }
    if (!info.dom_id.empty() && wanted.contains(info.dom_id)) {
      found.emplace_back(info.dom_id, el);
      wanted.erase(info.dom_id);
    } else if (info.dom_id.empty() && native_roles.contains(info.role)) {
      found.emplace_back("native:" + info.role, el);
      native_roles.erase(info.role);
    }
    auto children = children_of(info.children.get());
    for (auto it = children.rbegin(); it != children.rend(); ++it) {
      stack.push_back(*it);
    }
  }
  return found;
}

auto cmd_focus(const args &a) -> int {
  auto t = resolve_target(a, true);
  if (!t) {
    return 1;
  }
  out("== focus %s pid=%d\n", a.positional[0].c_str(), t->pid);

  notification_log log;
  AXObserverRef observer = nullptr;
  AXError error = AXObserverCreate(t->pid, observer_callback, &observer);
  if (error != kAXErrorSuccess) {
    out("  AXObserverCreate err=%d\n", error);
    return 1;
  }
  CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), kCFRunLoopDefaultMode);
  for (CFStringRef name : {kAXFocusedUIElementChangedNotification, kAXFocusedWindowChangedNotification,
                           kAXMenuOpenedNotification, kAXMenuClosedNotification,
                           kAXValueChangedNotification}) {
    const AXError add = AXObserverAddNotification(observer, t->app.get(), name, &log);
    if (add != kAXErrorSuccess) {
      out("  add %s err=%d\n", to_string(name).c_str(), add);
    }
  }

  out("  initial focus: %s\n", describe(classify(system_focused_element(0.25f).get())).c_str());

  for (auto &[label, el] : find_candidates(t->window.get())) {
    {
      std::lock_guard lock{log.mutex};
      log.entries.clear();
    }
    const auto start = steady::now();
    const AXError set = AXUIElementSetAttributeValue(el.get(), kAXFocusedAttribute, kCFBooleanTrue);
    const double set_ms = ms_since(start);
    double notified_ms = -1;
    while (ms_since(start) < 600) {
      spin(0.005);
      std::lock_guard lock{log.mutex};
      auto it = std::find_if(log.entries.begin(), log.entries.end(), [](auto &e) {
        return e.first == "AXFocusedUIElementChanged";
      });
      if (it != log.entries.end()) {
        notified_ms = std::chrono::duration<double, std::milli>(it->second - start).count();
        break;
      }
    }
    spin(0.05);
    auto focused = system_focused_element(0.25f);
    const bool moved = focused && CFEqual(focused.get(), el.get());
    out("  %-22s setFocused err=%-6d %.1fms notify=%s moved=%s\n      now: %s\n", label.c_str(),
        set, set_ms,
        notified_ms < 0 ? "none" : (std::to_string(static_cast<int>(notified_ms)) + "ms").c_str(),
        moved ? "yes" : "no", describe(classify(focused.get())).c_str());
    const std::string title = string_attr(t->window.get(), kAXTitleAttribute);
    if (title.rfind("KN ", 0) == 0) {
      out("      page: %s\n", title.substr(title.find("F=")).c_str());
    }
  }

  stats sync;
  stats sync_fetch;
  for (int i = 0; i < 100; ++i) {
    const auto start = steady::now();
    auto focused = system_focused_element(0.025f);
    sync_fetch.add(ms_since(start));
    (void)classify(focused.get());
    sync.add(ms_since(start));
  }
  out("  sync focused-element fetch: p50=%.2f p95=%.2f max=%.2f ms\n", sync_fetch.pct(0.5),
      sync_fetch.pct(0.95), sync_fetch.max());
  out("  sync fetch+classify:        p50=%.2f p95=%.2f max=%.2f ms\n", sync.pct(0.5), sync.pct(0.95),
      sync.max());

  if (a.flag("hung-pid")) {
    const pid_t hung = std::atoi(a.get("hung-pid").c_str());
    auto hung_app = app_element(hung);
    for (float timeout : {0.025f, 0.25f}) {
      AXUIElementSetMessagingTimeout(hung_app.get(), timeout);
      const auto start = steady::now();
      AXError hung_error = kAXErrorSuccess;
      (void)copy_attr(hung_app.get(), kAXFocusedUIElementAttribute, &hung_error);
      out("  hung app (timeout %.0fms): err=%d after %.1f ms\n", timeout * 1000, hung_error,
          ms_since(start));
    }
  }

  CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), kCFRunLoopDefaultMode);
  CFRelease(observer);
  return 0;
}

// ---------------------------------------------------------------------------
// scroll

auto title_number(const std::string &title, const char *key) -> std::optional<double> {
  const auto at = title.find(key);
  if (at == std::string::npos) {
    return std::nullopt;
  }
  return std::atof(title.c_str() + at + std::strlen(key));
}

struct scroll_probe final {
  element window;
  element area;          // scroll area to target
  element scroll_bar;    // its vertical scroll bar, if any
  CGRect frame{};
  CGPoint inner_center{};
  bool web = false;
};

auto read_position(const scroll_probe &p, bool inner = false) -> std::optional<double> {
  if (p.web) {
    return title_number(string_attr(p.window.get(), kAXTitleAttribute), inner ? "I=" : "Y=");
  }
  if (!p.scroll_bar) {
    return std::nullopt;
  }
  return double_of(copy_attr(p.scroll_bar.get(), kAXValueAttribute).get());
}

auto make_source() -> CGEventSourceRef {
  CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
  CGEventSourceSetUserData(source, 0x4B4E50524F4245LL);  // "KNPROBE"
  CGEventSourceSetLocalEventsSuppressionInterval(source, 0);
  return source;
}

auto scroll_event(CGEventSourceRef source, int32_t dy, CGPoint location, int phase = 0) -> CGEventRef {
  CGEventRef event = CGEventCreateScrollWheelEvent2(source, kCGScrollEventUnitPixel, 1, dy, 0, 0);
  CGEventSetLocation(event, location);
  if (phase != 0) {
    CGEventSetIntegerValueField(event, kCGScrollWheelEventIsContinuous, 1);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventScrollPhase, phase);
  }
  return event;
}

auto cursor_position() -> CGPoint {
  CGEventRef event = CGEventCreate(nullptr);
  const CGPoint point = CGEventGetLocation(event);
  CFRelease(event);
  return point;
}

auto cmd_scroll(const args &a) -> int {
  auto t = resolve_target(a, true);
  if (!t) {
    return 1;
  }
  scroll_probe p;
  p.window = t->window;
  p.web = a.flag("web");

  if (p.web) {
    // Reset the page to the top so the inner box is on screen.
    const auto window_frame = frame_of(t->window.get()).value_or(CGRectZero);
    CGEventSourceRef reset_source = make_source();
    for (int i = 0; i < 80; ++i) {
      CGEventRef e = scroll_event(reset_source, 4000, center(window_frame));
      CGEventPost(kCGHIDEventTap, e);
      CFRelease(e);
    }
    CFRelease(reset_source);
    sleep_ms(600);
  }

  // Largest scroll area in the window, and for the fixture the inner box.
  double best = 0;
  std::vector<std::pair<element, int>> stack{{t->window, 0}};
  int visited = 0;
  while (!stack.empty() && visited < 6000) {
    auto [el, depth] = stack.back();
    stack.pop_back();
    ++visited;
    const node info = fetch_node(el.get(), true, p.web);
    if (!info.ok) {
      continue;
    }
    if (info.role == "AXScrollArea" && info.frame && area(*info.frame) > best) {
      best = area(*info.frame);
      p.area = el;
      p.frame = *info.frame;
    }
    const bool inner_sized = info.frame && info.role == "AXScrollArea" && info.frame->size.width > 400 &&
                             info.frame->size.width < 440 && info.frame->size.height > 160 &&
                             info.frame->size.height < 200;
    if ((info.dom_id == "kn-inner" || inner_sized) && info.frame) {
      p.inner_center = center(*info.frame);
    }
    if (depth < 40) {
      auto children = children_of(info.children.get());
      for (auto it = children.rbegin(); it != children.rend(); ++it) {
        stack.emplace_back(*it, depth + 1);
      }
    }
  }
  if (!p.area) {
    // Electron and terminals: no AXScrollArea. Fall back to the window.
    p.area = t->window;
    p.frame = frame_of(t->window.get()).value_or(CGRectZero);
    out("  no AXScrollArea: targeting the window centre\n");
  }
  auto bar = copy_attr(p.area.get(), kAXVerticalScrollBarAttribute);
  if (bar && CFGetTypeID(bar.get()) == AXUIElementGetTypeID()) {
    p.scroll_bar = element::retain(static_cast<AXUIElementRef>(const_cast<void *>(bar.get())));
  }
  Boolean bar_settable = false;
  if (p.scroll_bar) {
    AXUIElementIsAttributeSettable(p.scroll_bar.get(), kAXValueAttribute, &bar_settable);
  }
  const CGPoint target = center(p.frame);
  out("== scroll %s area=%.0fx%.0f vbar=%s settable=%s\n", a.positional[0].c_str(),
      p.frame.size.width, p.frame.size.height, p.scroll_bar ? "yes" : "no",
      bar_settable ? "yes" : "no");

  CGEventSourceRef source = make_source();
  const CGPoint original_cursor = cursor_position();
  // Park the cursor over the Apple menu so it is not over the target.
  const CGPoint park = CGPointMake(CGDisplayBounds(CGMainDisplayID()).origin.x + 12,
                                   CGDisplayBounds(CGMainDisplayID()).origin.y + 6);

  auto measure = [&](const char *name, auto &&post, bool inner = false) {
    const auto before = read_position(p, inner);
    post();
    sleep_ms(450);
    const auto after = read_position(p, inner);
    if (before && after) {
      out("  %-34s before=%-9.3f after=%-9.3f delta=%+.3f %s\n", name, *before, *after,
          *after - *before, std::fabs(*after - *before) > 1e-6 ? "MOVED" : "no effect");
    } else {
      out("  %-34s position unreadable\n", name);
    }
  };

  if (p.scroll_bar && bar_settable) {
    const auto start = steady::now();
    const AXError top = AXUIElementSetAttributeValue(p.scroll_bar.get(), kAXValueAttribute,
                                                     (__bridge CFTypeRef) @0.0);
    out("  gg via AXValue=0: err=%d %.1fms -> %.3f\n", top, ms_since(start),
        read_position(p).value_or(-1));
  }

  CGWarpMouseCursorPosition(park);
  sleep_ms(100);
  if (p.web && (p.inner_center.x != 0 || p.inner_center.y != 0)) {
    measure("A  location-tagged at inner box", [&] {
      CGEventRef e = scroll_event(source, -120, p.inner_center);
      CGEventPost(kCGHIDEventTap, e);
      CFRelease(e);
    }, true);
    measure("B  warp at inner box", [&] {
      CGWarpMouseCursorPosition(p.inner_center);
      CGEventRef e = scroll_event(source, -120, p.inner_center);
      CGEventPost(kCGHIDEventTap, e);
      CFRelease(e);
      CGWarpMouseCursorPosition(park);
    }, true);
  }

  measure("A  location-tagged @HID, cursor away", [&] {
    CGEventRef e = scroll_event(source, -240, target);
    CGEventPost(kCGHIDEventTap, e);
    CFRelease(e);
  });
  measure("A2 location-tagged @session", [&] {
    CGEventRef e = scroll_event(source, -240, target);
    CGEventPost(kCGSessionEventTap, e);
    CFRelease(e);
  });
  measure("C  post-to-pid, location-tagged", [&] {
    CGEventRef e = scroll_event(source, -240, target);
    CGEventPostToPid(t->pid, e);
    CFRelease(e);
  });
  for (int restore_ms : {0, 16}) {
    const std::string name = "B  warp/scroll/restore " + std::to_string(restore_ms) + "ms";
    measure(name.c_str(), [&] {
      const auto start = steady::now();
      CGWarpMouseCursorPosition(target);
      CGEventRef e = scroll_event(source, -240, target);
      CGEventPost(kCGHIDEventTap, e);
      CFRelease(e);
      if (restore_ms > 0) {
        sleep_ms(restore_ms);
      }
      CGWarpMouseCursorPosition(park);
      out("     (cursor away for %.2f ms)\n", ms_since(start));
    });
  }
  measure("S  smooth (phases) location-tagged", [&] {
    for (int i = 0; i < 10; ++i) {
      const int phase = i == 0 ? kCGScrollPhaseBegan : (i == 9 ? kCGScrollPhaseEnded : kCGScrollPhaseChanged);
      CGEventRef e = scroll_event(source, i == 9 ? 0 : -24, target, phase);
      CGEventPost(kCGHIDEventTap, e);
      CFRelease(e);
      sleep_ms(11);
    }
  });
  measure("S2 smooth (phases) warp", [&] {
    CGWarpMouseCursorPosition(target);
    for (int i = 0; i < 10; ++i) {
      const int phase = i == 0 ? kCGScrollPhaseBegan : (i == 9 ? kCGScrollPhaseEnded : kCGScrollPhaseChanged);
      CGEventRef e = scroll_event(source, i == 9 ? 0 : -24, target, phase);
      CGEventPost(kCGHIDEventTap, e);
      CFRelease(e);
      sleep_ms(11);
    }
    CGWarpMouseCursorPosition(park);
  });
  measure("S3 plain small steps (no phase)", [&] {
    for (int i = 0; i < 10; ++i) {
      CGEventRef e = scroll_event(source, -24, target);
      CGEventPost(kCGHIDEventTap, e);
      CFRelease(e);
      sleep_ms(11);
    }
  });

  if (p.scroll_bar && bar_settable) {
    const AXError bottom = AXUIElementSetAttributeValue(p.scroll_bar.get(), kAXValueAttribute,
                                                        (__bridge CFTypeRef) @1.0);
    sleep_ms(200);
    out("  G  via AXValue=1: err=%d -> %.3f\n", bottom, read_position(p).value_or(-1));
    AXUIElementSetAttributeValue(p.scroll_bar.get(), kAXValueAttribute, (__bridge CFTypeRef) @0.0);
  }

  CGWarpMouseCursorPosition(original_cursor);
  CFRelease(source);
  return 0;
}

// ---------------------------------------------------------------------------
// menu: overlay over an open menu

auto menu_windows(pid_t pid) -> std::vector<std::pair<CGWindowID, int>> {
  std::vector<std::pair<CGWindowID, int>> result;  // (window, front-to-back index)
  CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
  NSArray *windows = CFBridgingRelease(list);
  int index = 0;
  for (NSDictionary *info in windows) {
    const int layer = [info[(id)kCGWindowLayer] intValue];
    const pid_t owner = [info[(id)kCGWindowOwnerPID] intValue];
    if (owner == pid && layer == kCGPopUpMenuWindowLevel) {
      result.emplace_back([info[(id)kCGWindowNumber] unsignedIntValue], index);
    }
    ++index;
  }
  return result;
}

auto window_index(CGWindowID window) -> int {
  CFArrayRef list = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
  NSArray *windows = CFBridgingRelease(list);
  int index = 0;
  for (NSDictionary *info in windows) {
    if ([info[(id)kCGWindowNumber] unsignedIntValue] == window) {
      return index;
    }
    ++index;
  }
  return -1;
}

auto to_cocoa(CGRect ax) -> NSRect {
  const CGFloat primary_height = NSScreen.screens.firstObject.frame.size.height;
  return NSMakeRect(ax.origin.x, primary_height - ax.origin.y - ax.size.height, ax.size.width,
                    ax.size.height);
}

auto make_overlay(CGRect ax_bounds, const std::vector<CGRect> &hints) -> NSPanel * {
  const NSRect frame = to_cocoa(ax_bounds);
  NSPanel *panel = [[NSPanel alloc] initWithContentRect:frame
                                              styleMask:NSWindowStyleMaskBorderless |
                                                        NSWindowStyleMaskNonactivatingPanel
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
  panel.level = CGWindowLevelForKey(kCGAssistiveTechHighWindowLevelKey);
  panel.opaque = NO;
  panel.backgroundColor = NSColor.clearColor;
  panel.hasShadow = NO;
  panel.ignoresMouseEvents = YES;
  panel.hidesOnDeactivate = NO;
  panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                             NSWindowCollectionBehaviorFullScreenAuxiliary |
                             NSWindowCollectionBehaviorStationary |
                             NSWindowCollectionBehaviorIgnoresCycle;
  panel.accessibilityElement = NO;
  NSView *content = panel.contentView;
  content.wantsLayer = YES;
  const char *alphabet = "sadfjklewcmpgh";
  int index = 0;
  for (const auto &hint : hints) {
    CATextLayer *label = [CATextLayer layer];
    char text[3] = {static_cast<char>(std::toupper(alphabet[index % 14])),
                    static_cast<char>(std::toupper(alphabet[(index / 14) % 14])), 0};
    label.string = @(text);
    label.fontSize = 11;
    label.font = (__bridge CFTypeRef)[NSFont boldSystemFontOfSize:11];
    label.foregroundColor = NSColor.blackColor.CGColor;
    label.backgroundColor = [NSColor colorWithRed:1 green:0.85 blue:0.2 alpha:1].CGColor;
    label.borderColor = [NSColor colorWithRed:0.7 green:0.55 blue:0 alpha:1].CGColor;
    label.borderWidth = 1;
    label.cornerRadius = 3;
    label.alignmentMode = kCAAlignmentCenter;
    label.contentsScale = NSScreen.mainScreen.backingScaleFactor;
    const NSRect local = to_cocoa(hint);
    label.frame = CGRectMake(local.origin.x - frame.origin.x + 4,
                             local.origin.y - frame.origin.y + (local.size.height - 16) / 2, 22, 16);
    [content.layer addSublayer:label];
    ++index;
  }
  return panel;
}

auto cmd_menu(const args &a) -> int {
  if (a.positional.size() < 2) {
    out("usage: menu BUNDLE MENU_TITLE [ITEM_TITLE]\n");
    return 1;
  }
  [NSApplication sharedApplication];
  [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
  [NSApp finishLaunching];

  auto t = resolve_target(a, true);
  if (!t) {
    return 1;
  }
  auto menu_bar_value = copy_attr(t->app.get(), kAXMenuBarAttribute);
  if (!menu_bar_value) {
    out("no menu bar\n");
    return 1;
  }
  element bar_item;
  for (auto &item : children_of(copy_attr(static_cast<AXUIElementRef>(const_cast<void *>(menu_bar_value.get())),
                                          kAXChildrenAttribute).get())) {
    if (string_attr(item.get(), kAXTitleAttribute) == a.positional[1]) {
      bar_item = item;
    }
  }
  if (!bar_item) {
    out("menu '%s' not found\n", a.positional[1].c_str());
    return 1;
  }

  notification_log log;
  AXObserverRef observer = nullptr;
  AXObserverCreate(t->pid, observer_callback, &observer);
  CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), kCFRunLoopDefaultMode);
  AXObserverAddNotification(observer, t->app.get(), kAXMenuOpenedNotification, &log);
  AXObserverAddNotification(observer, t->app.get(), kAXMenuClosedNotification, &log);

  out("== menu %s '%s'\n", a.positional[0].c_str(), a.positional[1].c_str());
  AXUIElementSetMessagingTimeout(bar_item.get(), 0.5f);
  auto start = steady::now();
  const AXError press = AXUIElementPerformAction(bar_item.get(), kAXPressAction);
  const double press_ms = ms_since(start);
  double window_ms = -1;
  double notify_ms = -1;
  while (ms_since(start) < 1500 && (window_ms < 0 || notify_ms < 0)) {
    spin(0.003);
    if (window_ms < 0 && !menu_windows(t->pid).empty()) {
      window_ms = ms_since(start);
    }
    std::lock_guard lock{log.mutex};
    for (auto &[name, when] : log.entries) {
      if (name == "AXMenuOpened" && notify_ms < 0) {
        notify_ms = std::chrono::duration<double, std::milli>(when - start).count();
      }
    }
  }
  out("  AXPress(menu bar item) err=%d returned after %.1f ms\n", press, press_ms);
  out("  menu window visible after %.1f ms, AXMenuOpened after %.1f ms\n", window_ms, notify_ms);

  // Items of the open menu.
  auto menus = children_of(copy_attr(bar_item.get(), kAXChildrenAttribute).get());
  if (menus.empty()) {
    out("  open menu not reachable through AX\n");
    return 1;
  }
  AXUIElementSetMessagingTimeout(menus.front().get(), 0.5f);
  start = steady::now();
  auto items = children_of(copy_attr(menus.front().get(), kAXChildrenAttribute).get());
  std::vector<CGRect> frames;
  element press_target;
  CGRect bounds = CGRectNull;
  for (auto &item : items) {
    const node info = fetch_node(item.get(), false, false);
    if (info.frame && has_area(*info.frame) && info.frame->size.height > 12) {
      frames.push_back(*info.frame);
      bounds = CGRectUnion(bounds, *info.frame);
    }
    if (a.positional.size() > 2 && string_attr(item.get(), kAXTitleAttribute) == a.positional[2]) {
      press_target = item;
    }
  }
  out("  menu items=%zu framed=%zu read in %.1f ms (during tracking)\n", items.size(), frames.size(),
      ms_since(start));

  NSPanel *panel = make_overlay(CGRectInset(bounds, -30, -10), frames);
  [panel orderFrontRegardless];
  [CATransaction flush];
  spin(1.2);
  const auto menus_after = menu_windows(t->pid);
  const int overlay_index = window_index(static_cast<CGWindowID>(panel.windowNumber));
  out("  after 1.2s with overlay: menu still open=%s, overlay index=%d, menu index=%d -> overlay %s menu\n",
      menus_after.empty() ? "NO" : "yes", overlay_index,
      menus_after.empty() ? -1 : menus_after.front().second,
      (!menus_after.empty() && overlay_index >= 0 && overlay_index < menus_after.front().second) ? "ABOVE"
                                                                                                : "not above");
  out("  frontmost app still target=%s\n", focused_app_pid() == t->pid ? "yes" : "NO");

  [panel orderOut:nil];
  if (press_target) {
    AXUIElementSetMessagingTimeout(press_target.get(), 0.5f);
    start = steady::now();
    const AXError item_press = AXUIElementPerformAction(press_target.get(), kAXPressAction);
    const double item_ms = ms_since(start);
    spin(0.4);
    const auto open_after = menu_windows(t->pid).size();
    out("  AXPress(item) err=%d %.1f ms -> open menu windows=%zu\n", item_press, item_ms, open_after);
    if (open_after > 0) {
      CGEventSourceRef source = make_source();
      for (int i = 0; i < 3; ++i) {
        for (bool down : {true, false}) {
          CGEventRef e = CGEventCreateKeyboardEvent(source, kVK_Escape, down);
          CGEventPost(kCGHIDEventTap, e);
          CFRelease(e);
        }
        spin(0.15);
      }
      CFRelease(source);
      out("  cleanup Escape x3 -> open menu windows=%zu\n", menu_windows(t->pid).size());
    }
  } else {
    start = steady::now();
    const AXError cancel = AXUIElementPerformAction(menus.front().get(), kAXCancelAction);
    spin(0.4);
    out("  AXCancel(menu) err=%d %.1f ms -> menu closed=%s\n", cancel, ms_since(start),
        menu_windows(t->pid).empty() ? "yes" : "NO");
    if (!menu_windows(t->pid).empty()) {
      CGEventSourceRef source = make_source();
      for (bool down : {true, false}) {
        CGEventRef e = CGEventCreateKeyboardEvent(source, kVK_Escape, down);
        CGEventPost(kCGHIDEventTap, e);
        CFRelease(e);
      }
      CFRelease(source);
      spin(0.4);
      out("  Escape key -> menu closed=%s\n", menu_windows(t->pid).empty() ? "yes" : "NO");
    }
  }
  CFRelease(observer);
  return 0;
}

// ---------------------------------------------------------------------------
// extras

auto cmd_extras(const args &) -> int {
  NSArray<NSRunningApplication *> *apps = NSWorkspace.sharedWorkspace.runningApplications;
  std::vector<pid_t> pids;
  for (NSRunningApplication *app in apps) {
    pids.push_back(app.processIdentifier);
  }
  out("== extras across %zu running apps\n", pids.size());

  auto probe = [](pid_t pid, std::size_t &items, double &ms) {
    auto app = app_element(pid);
    AXUIElementSetMessagingTimeout(app.get(), 0.25f);
    const auto start = steady::now();
    auto bar = copy_attr(app.get(), CFSTR("AXExtrasMenuBar"));
    if (bar && CFGetTypeID(bar.get()) == AXUIElementGetTypeID()) {
      auto children = children_of(copy_attr(static_cast<AXUIElementRef>(const_cast<void *>(bar.get())),
                                            kAXChildrenAttribute).get());
      for (auto &child : children) {
        if (fetch_node(child.get(), false, false).frame) {
          ++items;
        }
      }
    }
    ms = ms_since(start);
  };

  auto start = steady::now();
  std::size_t total = 0;
  std::size_t apps_with = 0;
  std::vector<std::pair<double, pid_t>> slow;
  for (pid_t pid : pids) {
    std::size_t items = 0;
    double ms = 0;
    probe(pid, items, ms);
    total += items;
    apps_with += items > 0 ? 1 : 0;
    slow.emplace_back(ms, pid);
  }
  out("  serial:   %.1f ms, %zu apps with extras, %zu items\n", ms_since(start), apps_with, total);
  std::sort(slow.rbegin(), slow.rend());
  for (std::size_t i = 0; i < 5 && i < slow.size(); ++i) {
    NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:slow[i].second];
    out("    slowest: %.1f ms %s\n", slow[i].first, app.bundleIdentifier.UTF8String ?: "?");
  }

  start = steady::now();
  std::atomic<std::size_t> parallel_total{0};
  auto *parallel_total_ptr = &parallel_total;
  dispatch_apply(pids.size(), dispatch_get_global_queue(QOS_CLASS_USER_INTERACTIVE, 0), ^(size_t i) {
    std::size_t items = 0;
    double ms = 0;
    probe(pids[i], items, ms);
    parallel_total_ptr->fetch_add(items);
  });
  out("  parallel: %.1f ms, %zu items\n", ms_since(start), parallel_total.load());

  // Only the owners found above, as a refresh of a cache would do.
  std::vector<pid_t> owners;
  for (auto &[ms, pid] : slow) {
    std::size_t items = 0;
    double unused = 0;
    probe(pid, items, unused);
    if (items > 0) {
      owners.push_back(pid);
    }
  }
  start = steady::now();
  std::size_t cached_total = 0;
  for (pid_t pid : owners) {
    std::size_t items = 0;
    double ms = 0;
    probe(pid, items, ms);
    cached_total += items;
  }
  out("  owners only (%zu apps, serial): %.1f ms, %zu items\n", owners.size(), ms_since(start),
      cached_total);

  start = steady::now();
  for (int i = 0; i < 20; ++i) {
    (void)menu_windows(0);
  }
  out("  CGWindowListCopyWindowInfo (open-menu check): %.2f ms each\n", ms_since(start) / 20);
  return 0;
}

// ---------------------------------------------------------------------------
// tap

constexpr int64_t mark_pass = 0x4B4E504153530001LL;
constexpr int64_t mark_swallow = 0x4B4E504153530002LL;
constexpr int64_t mark_axcheck = 0x4B4E504153530003LL;

struct tap_state final {
  std::mutex mutex;
  std::vector<double> latency_ms;
  std::vector<double> ax_ms;
  std::vector<double> hung_ms;
  std::set<std::string> characters;
  std::atomic<int> disabled_events{0};
  std::atomic<int> off_main{0};
  std::atomic<int> on_main{0};
  CFMachPortRef tap = nullptr;
  pid_t hung_pid = 0;
};

auto uptime_ns() -> uint64_t {
  return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

auto tap_callback(CGEventTapProxy, CGEventType type, CGEventRef event, void *context) -> CGEventRef {
  auto *state = static_cast<tap_state *>(context);
  if (type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput) {
    state->disabled_events.fetch_add(1);
    CGEventTapEnable(state->tap, true);
    return event;
  }
  const int64_t mark = CGEventGetIntegerValueField(event, kCGEventSourceUserData);
  if (mark != mark_pass && mark != mark_swallow && mark != mark_axcheck) {
    return event;  // real input: untouched
  }
  if (type == kCGEventKeyDown) {
    const double latency =
        static_cast<double>(uptime_ns() - CGEventGetTimestamp(event)) / 1'000'000.0;
    UniChar chars[4] = {};
    UniCharCount length = 0;
    CGEventKeyboardGetUnicodeString(event, 4, &length, chars);
    (pthread_main_np() != 0 ? state->on_main : state->off_main).fetch_add(1);
    std::lock_guard lock{state->mutex};
    state->latency_ms.push_back(latency);
    if (length > 0 && chars[0] < 128) {
      state->characters.insert(std::string(1, static_cast<char>(chars[0])));
    }
    if (mark == mark_axcheck) {
      auto start = steady::now();
      (void)classify(system_focused_element(0.025f).get());
      state->ax_ms.push_back(ms_since(start));
      if (state->hung_pid != 0) {
        auto hung = app_element(state->hung_pid);
        AXUIElementSetMessagingTimeout(hung.get(), 0.025f);
        start = steady::now();
        (void)copy_attr(hung.get(), kAXFocusedUIElementAttribute);
        state->hung_ms.push_back(ms_since(start));
      }
    }
  }
  return mark == mark_swallow ? nullptr : event;
}

auto create_tap(tap_state &state) -> CFMachPortRef {
  const CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp);
  state.tap = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, mask,
                               tap_callback, &state);
  return state.tap;
}

void post_keys(CGKeyCode key, int64_t mark, int count, double interval_ms) {
  CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
  CGEventSourceSetUserData(source, mark);
  for (int i = 0; i < count; ++i) {
    for (bool down : {true, false}) {
      CGEventRef e = CGEventCreateKeyboardEvent(source, key, down);
      CGEventSetFlags(e, 0);
      CGEventPost(kCGHIDEventTap, e);
      CFRelease(e);
    }
    sleep_ms(interval_ms);
  }
  CFRelease(source);
}

auto text_value(AXUIElementRef text) -> std::string {
  return string_attr(text, kAXValueAttribute);
}

auto count_char(const std::string &text, char c) -> long {
  return std::count(text.begin(), text.end(), c);
}

void report_latency(const char *name, tap_state &state) {
  stats s;
  {
    std::lock_guard lock{state.mutex};
    for (double v : state.latency_ms) {
      s.add(v);
    }
    state.latency_ms.clear();
  }
  out("  %-36s n=%zu p50=%.2f p95=%.2f max=%.2f ms  disabledByTimeout=%d main=%d bg=%d\n", name,
      s.samples.size(), s.pct(0.5), s.pct(0.95), s.max(), state.disabled_events.exchange(0),
      state.on_main.exchange(0), state.off_main.exchange(0));
}

auto cmd_tap(const args &a) -> int {
  auto t = resolve_target(a, true);
  if (!t) {
    return 1;
  }
  // The text area to type into.
  element text;
  std::vector<element> stack{t->window};
  while (!stack.empty() && !text) {
    auto el = stack.back();
    stack.pop_back();
    const node info = fetch_node(el.get(), true, false);
    if (info.role == "AXTextArea") {
      text = el;
    }
    for (auto &child : children_of(info.children.get())) {
      stack.push_back(child);
    }
  }
  if (!text) {
    out("no text area in the window\n");
    return 1;
  }
  AXUIElementSetAttributeValue(text.get(), kAXFocusedAttribute, kCFBooleanTrue);
  sleep_ms(200);
  const std::string original = text_value(text.get());
  auto require_focus = [&]() -> bool {
    if (focused_app_pid() != t->pid) {
      out("  ABORT: %s is no longer frontmost; not posting keys\n", a.positional[0].c_str());
      return false;
    }
    return true;
  };
  out("== tap %s (typing into a text area of the fixture window)\n", a.positional[0].c_str());

  tap_state state;
  state.hung_pid = a.flag("hung-pid") ? std::atoi(a.get("hung-pid").c_str()) : 0;

  // 1. Tap on a background thread.
  CFRunLoopRef background_loop = nullptr;
  std::atomic<bool> ready{false};
  std::thread background([&] {
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
    background_loop = CFRunLoopGetCurrent();
    CFMachPortRef tap = create_tap(state);
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
    CFRunLoopAddSource(background_loop, source, kCFRunLoopCommonModes);
    CGEventTapEnable(tap, true);
    ready = true;
    CFRunLoopRun();
    CGEventTapEnable(tap, false);
    CFRunLoopRemoveSource(background_loop, source, kCFRunLoopCommonModes);
    CFRelease(source);
    CFRelease(tap);
  });
  while (!ready) {
    sleep_ms(5);
  }

  if (!require_focus()) {
    CFRunLoopStop(background_loop);
    background.join();
    return 1;
  }
  post_keys(kVK_ANSI_Q, mark_swallow, 5, 30);
  post_keys(kVK_ANSI_W, mark_pass, 5, 30);
  sleep_ms(400);
  std::string now = text_value(text.get());
  out("  swallow test: q typed=%ld (expect 0), w typed=%ld (expect 5)\n",
      count_char(now, 'q') - count_char(original, 'q'), count_char(now, 'w') - count_char(original, 'w'));
  report_latency("bg tap, idle main thread", state);

  // 2. Main thread blocked while keys arrive; tap on the background thread.
  if (!require_focus()) {
    CFRunLoopStop(background_loop);
    background.join();
    return 1;
  }
  std::thread poster([] { post_keys(kVK_ANSI_E, mark_pass, 10, 50); });
  sleep_ms(1200);  // main thread busy
  poster.join();
  sleep_ms(300);
  report_latency("bg tap, main thread blocked 1.2s", state);

  // 4. Bounded AX work inside the callback.
  if (!require_focus()) {
    CFRunLoopStop(background_loop);
    background.join();
    return 1;
  }
  post_keys(kVK_ANSI_A, mark_axcheck, 10, 60);
  sleep_ms(300);
  report_latency("bg tap, AX check in callback", state);
  {
    stats ax;
    stats hung;
    std::lock_guard lock{state.mutex};
    for (double v : state.ax_ms) {
      ax.add(v);
    }
    for (double v : state.hung_ms) {
      hung.add(v);
    }
    out("      in-callback focus classify: p50=%.2f p95=%.2f max=%.2f ms\n", ax.pct(0.5), ax.pct(0.95),
        ax.max());
    if (!hung.samples.empty()) {
      out("      in-callback hung-app query (25ms timeout): p50=%.2f max=%.2f ms\n", hung.pct(0.5),
          hung.max());
    }
  }

  CFRunLoopStop(background_loop);
  background.join();

  // 3. Same as 2 with the tap on the main thread, as SpaceHound does today.
  CFMachPortRef main_tap = create_tap(state);
  CFRunLoopSourceRef main_source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, main_tap, 0);
  CFRunLoopAddSource(CFRunLoopGetMain(), main_source, kCFRunLoopCommonModes);
  CGEventTapEnable(main_tap, true);
  spin(0.1);
  if (require_focus()) {
    std::thread poster2([] { post_keys(kVK_ANSI_R, mark_pass, 10, 50); });
    sleep_ms(1200);  // main thread busy: the tap cannot run
    spin(1.0);
    poster2.join();
    spin(0.5);
    report_latency("main tap, main thread blocked 1.2s", state);
  }
  CGEventTapEnable(main_tap, false);
  CFRunLoopRemoveSource(CFRunLoopGetMain(), main_source, kCFRunLoopCommonModes);
  CFRelease(main_source);
  CFRelease(main_tap);

  now = text_value(text.get());
  out("  delivered: e=%ld/10 a=%ld/10 r=%ld/10\n", count_char(now, 'e') - count_char(original, 'e'),
      count_char(now, 'a') - count_char(original, 'a'), count_char(now, 'r') - count_char(original, 'r'));
  std::string chars;
  for (auto &c : state.characters) {
    chars += c;
  }
  TISInputSourceRef input = TISCopyCurrentKeyboardLayoutInputSource();
  NSString *layout = (__bridge NSString *)TISGetInputSourceProperty(input, kTISPropertyInputSourceID);
  out("  layout=%s characters seen by tap=\"%s\" (posted keycodes q w e a r)\n", layout.UTF8String,
      chars.c_str());
  CFRelease(input);

  AXUIElementSetAttributeValue(text.get(), kAXValueAttribute, (__bridge CFTypeRef) @(original.c_str()));
  return 0;
}

// ---------------------------------------------------------------------------
// windows: list an app's windows (fixture titles only)

auto cmd_windows(const args &a) -> int {
  if (a.positional.empty()) {
    return 1;
  }
  const pid_t pid = pid_for_bundle(a.positional[0]);
  auto app = app_element(pid);
  AXError error = kAXErrorSuccess;
  const auto start = steady::now();
  auto windows = children_of(copy_attr(app.get(), kAXWindowsAttribute, &error).get());
  out("== windows %s pid=%d count=%zu err=%d %.1fms role=%s\n", a.positional[0].c_str(), pid,
      windows.size(), error, ms_since(start), string_attr(app.get(), kAXRoleAttribute).c_str());
  for (auto &window : windows) {
    const auto title = string_attr(window.get(), kAXTitleAttribute);
    const auto frame = frame_of(window.get()).value_or(CGRectZero);
    out("  %.0fx%.0f %s\n", frame.size.width, frame.size.height,
        title.rfind("KN", 0) == 0 ? title.c_str() : "(other)");
  }
  return 0;
}

// ---------------------------------------------------------------------------
// close: close an app's windows whose title starts with PREFIX

auto cmd_close(const args &a) -> int {
  if (a.positional.size() < 2) {
    return 1;
  }
  const pid_t pid = pid_for_bundle(a.positional[0]);
  auto app = app_element(pid);
  for (auto &window : children_of(copy_attr(app.get(), kAXWindowsAttribute).get())) {
    if (!window_title_matches(window.get(), a.positional[1])) {
      continue;
    }
    auto button = copy_attr(window.get(), kAXCloseButtonAttribute);
    if (button && CFGetTypeID(button.get()) == AXUIElementGetTypeID()) {
      const AXError error = AXUIElementPerformAction(
          static_cast<AXUIElementRef>(const_cast<void *>(button.get())), kAXPressAction);
      out("closed a window of %s err=%d\n", a.positional[0].c_str(), error);
    }
  }
  return 0;
}

// ---------------------------------------------------------------------------
// hang

auto cmd_hang(const args &a) -> int {
  if (a.positional.size() < 2) {
    out("usage: hang SECONDS PIDFILE\n");
    return 1;
  }
  [NSApplication sharedApplication];
  [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
  [NSApp finishLaunching];
  spin(0.3);
  if (FILE *file = std::fopen(a.positional[1].c_str(), "w")) {
    std::fprintf(file, "%d\n", getpid());
    std::fclose(file);
  }
  if (a.flag("window")) {
    // Take keyboard focus with a text field, then hang the main thread, so
    // the system-wide focus read lands on a hung app.
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(200, 200, 320, 80)
                                                   styleMask:NSWindowStyleMaskTitled
                                                     backing:NSBackingStoreBuffered
                                                       defer:NO];
    window.title = @"KN hang";
    NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(10, 20, 300, 24)];
    [window.contentView addSubview:field];
    [window makeKeyAndOrderFront:nil];
    [window makeFirstResponder:field];
    [NSApp activateIgnoringOtherApps:YES];
    spin(0.5);
  }
  out("hanging pid=%d for %s s\n", getpid(), a.positional[0].c_str());
  sleep_ms(std::atof(a.positional[0].c_str()) * 1000);
  return 0;
}

// ---------------------------------------------------------------------------
// swhang: how the system-wide focus path behaves when the focused app hangs.
// Run `hang 20 PIDFILE --window` first.

auto cmd_swhang(const args &a) -> int {
  if (a.positional.empty()) {
    out("usage: swhang PIDFILE\n");
    return 1;
  }
  pid_t hung = 0;
  if (FILE *file = std::fopen(a.positional[0].c_str(), "r")) {
    std::fscanf(file, "%d", &hung);
    std::fclose(file);
  }
  out("hung pid=%d trusted=%d\n", hung, AXIsProcessTrusted() ? 1 : 0);
  if (a.flag("appkit")) {
    [NSApplication sharedApplication];
    [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
    [NSApp finishLaunching];
    spin(0.3);
  }
  auto sw = system_wide();  // a fresh element: no timeout set on it
  {
    AXUIElementRef at = nullptr;
    const AXError error = AXUIElementCopyElementAtPosition(sw.get(), 400, 400, &at);
    pid_t pid = 0;
    if (at != nullptr) {
      AXUIElementGetPid(at, &pid);
      CFRelease(at);
    }
    out("  system-wide element at (400,400): err=%d pid=%d\n", error, pid);
  }
  {
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    auto app = app_element(front.processIdentifier);
    AXError error = kAXErrorSuccess;
    auto focused = copy_attr(app.get(), kAXFocusedUIElementAttribute, &error);
    out("  frontmost app pid=%d AXFocusedUIElement: err=%d\n", front.processIdentifier, error);
  }
  {
    const auto start = steady::now();
    AXError error = kAXErrorSuccess;
    auto app = copy_attr(sw.get(), kAXFocusedApplicationAttribute, &error);
    pid_t pid = 0;
    if (app && CFGetTypeID(app.get()) == AXUIElementGetTypeID()) {
      AXUIElementGetPid(static_cast<AXUIElementRef>(const_cast<void *>(app.get())), &pid);
    }
    out("  system-wide AXFocusedApplication (default timeout): err=%d pid=%d after %.1f ms\n", error,
        pid, ms_since(start));
  }
  {
    auto app = app_element(hung);
    AXUIElementSetMessagingTimeout(app.get(), 0.025f);
    const auto start = steady::now();
    AXError error = kAXErrorSuccess;
    (void)copy_attr(app.get(), kAXFocusedUIElementAttribute, &error);
    out("  app AXFocusedUIElement (25 ms element timeout): err=%d after %.1f ms\n", error,
        ms_since(start));
  }
  if (a.flag("global")) {
    const auto start = steady::now();
    AXError error = kAXErrorSuccess;
    (void)copy_attr(sw.get(), kAXFocusedUIElementAttribute, &error);
    out("  system-wide AXFocusedUIElement (default timeout): err=%d after %.1f ms\n", error,
        ms_since(start));
  }
  return 0;
}

}  // namespace

auto keynav_runtime_check(const std::string &settings_path, pid_t fixture_pid, bool spotlight) -> int;
auto keynav_fixture_window(double seconds) -> int;
auto keynav_press(int key_code) -> int;
auto keynav_listen(double seconds) -> int;
auto keynav_menu_spike(const std::vector<std::string> &args) -> int;
auto keynav_post_test(const std::string &mode, pid_t pid, CGPoint at) -> int;
auto keynav_collect_check(const std::vector<std::string> &bundles, const std::string &url_suffix) -> int;
auto keynav_count_tabs(const std::string &bundle) -> int;
auto keynav_electron_check(const std::string &settings_path, const std::string &bundle) -> int;
auto keynav_jump_experiment(const std::vector<std::string> &bundles) -> int;
auto keynav_chrome_ax_check(pid_t pid, const std::string &how) -> int;
auto keynav_browser_check(const std::string &settings_path, const std::string &url,
                          const std::vector<std::string> &bundles) -> int;

extern "C" __attribute__((visibility("default"))) int keynav_probe_main(int argc, char **argv) {
  @autoreleasepool {
    std::setvbuf(stdout, nullptr, _IOLBF, 0);
    if (argc < 2) {
      out("usage: KeyNavProbe hints|audit|focus|scroll|menu|extras|tap|hang|swhang|fixture|runtime|browsers|jumps|collect|tabs ...\n");
      return 1;
    }
    const std::string command = argv[1];
    const args a = parse_args(argc, argv, 2);
    if (command == "check") {
      out("trusted=%d\n", AXIsProcessTrusted());
      return 0;
    }
    if (command == "hints") return cmd_hints(a);
    if (command == "audit") return cmd_audit(a);
    if (command == "focus") return cmd_focus(a);
    if (command == "scroll") return cmd_scroll(a);
    if (command == "menu") return cmd_menu(a);
    if (command == "extras") return cmd_extras(a);
    if (command == "tap") return cmd_tap(a);
    if (command == "hang") return cmd_hang(a);
    if (command == "swhang") return cmd_swhang(a);
    if (command == "fixture") {
      return keynav_fixture_window(a.positional.empty() ? 60.0 : std::atof(a.positional[0].c_str()));
    }
    if (command == "runtime") {
      if (a.positional.size() < 2) {
        out("usage: runtime SETTINGS_PATH FIXTURE_PID [--spotlight]\n");
        return 1;
      }
      return keynav_runtime_check(a.positional[0], std::atoi(a.positional[1].c_str()), a.flag("spotlight"));
    }
    if (command == "menus") {
      return keynav_menu_spike(a.positional);
    }
    if (command == "post-test" && a.positional.size() >= 3) {
      return keynav_post_test(a.positional[0], a.positional.size() > 3 ? std::atoi(a.positional[3].c_str()) : 0,
                              CGPointMake(std::atof(a.positional[1].c_str()), std::atof(a.positional[2].c_str())));
    }
    if (command == "listen") {
      return keynav_listen(a.positional.empty() ? 4.0 : std::atof(a.positional[0].c_str()));
    }
    if (command == "press" && !a.positional.empty()) {
      return keynav_press(std::atoi(a.positional[0].c_str()));
    }
    if (command == "collect") {
      return keynav_collect_check(a.positional, "");
    }
    if (command == "electron" && a.positional.size() >= 2) {
      return keynav_electron_check(a.positional[0], a.positional[1]);
    }
    if (command == "tabs" && !a.positional.empty()) {
      return keynav_count_tabs(a.positional[0]);
    }
    if (command == "chromeax" && a.positional.size() >= 2) {
      return keynav_chrome_ax_check(static_cast<pid_t>(std::stoi(a.positional[0])), a.positional[1]);
    }
    if (command == "jumps") {
      return keynav_jump_experiment(a.positional);
    }
    if (command == "browsers") {
      if (a.positional.size() < 3) {
        out("usage: browsers SETTINGS_PATH URL BUNDLE...\n");
        return 1;
      }
      return keynav_browser_check(a.positional[0], a.positional[1],
                                  {a.positional.begin() + 2, a.positional.end()});
    }
    if (command == "windows") return cmd_windows(a);
    if (command == "close") return cmd_close(a);
    out("unknown command %s\n", command.c_str());
    return 1;
  }
}
