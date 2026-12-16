// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#include "internal/keynav_hinter.hpp"

#include <libproc.h>
#include <unistd.h>

#include <algorithm>
#include <array>
#include <chrono>
#include <deque>
#include <filesystem>
#include <mutex>
#include <string>
#include <string_view>
#include <thread>
#include <unordered_map>
#include <utility>

#include <spacehound/cf.hpp>
#include <spacehound/keynav_hints.hpp>
#include <spacehound/ns.hpp>

#include "internal/control_internal.hpp"
#include "internal/keynav_ax.hpp"
#include "internal/logging.hpp"

namespace spacehound::keynav {
namespace {

namespace diagnostics = spacehound::diagnostics;
using clock = std::chrono::steady_clock;
using detail::copy_element;
using detail::element_timeout_seconds;
using detail::frame_from;
using detail::is_element;
using detail::to_utf8;

constexpr auto collect_deadline = std::chrono::milliseconds{600};
constexpr std::size_t max_nodes = 6000;
constexpr std::size_t max_targets = 1500;
constexpr int max_depth = 60;
constexpr int search_results_limit = 3000;
// A Chromium or Electron app builds its tree after AXManualAccessibility is
// switched on; the first collection waits this long for it.
constexpr auto manual_accessibility_settle = std::chrono::milliseconds{300};

const auto focused_application_attribute = cf::string_view{kAXFocusedApplicationAttribute};
const auto visible_rows_attribute = cf::string_view{kAXVisibleRowsAttribute};
const auto visible_children_attribute = cf::string_view{kAXVisibleChildrenAttribute};
const auto press_action = cf::string_view{kAXPressAction};
const auto header_attribute = cf::string_view{kAXHeaderAttribute};
const auto menu_bar_attribute = cf::string_view{kAXMenuBarAttribute};
// Long enough for an app that answers at once (a menu bar item opens its
// menu and replies), short enough that one which runs its menu before
// replying (status items) shows it without a wait worth noticing.
constexpr float menu_press_timeout_seconds = 0.06F;


auto has_area(CGRect rect) -> bool {
  return !CGRectIsNull(rect) && rect.size.width > 0.0 && rect.size.height > 0.0;
}

auto role_is(std::string_view role, std::initializer_list<std::string_view> roles) -> bool {
  return std::find(roles.begin(), roles.end(), role) != roles.end();
}

auto is_text_input(std::string_view role, std::string_view subrole) -> bool {
  return role_is(role, {"AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"}) ||
         role_is(subrole, {"AXSearchField", "AXSecureTextField"});
}

// Window chrome that a stray hint must never hit.
auto is_window_control(std::string_view subrole) -> bool {
  return role_is(subrole, {"AXCloseButton", "AXMinimizeButton", "AXZoomButton", "AXFullScreenButton"});
}

auto is_actionable(std::string_view role, std::string_view subrole) -> bool {
  if (is_window_control(subrole)) {
    return false;
  }
  return is_text_input(role, subrole) ||
         role_is(role, {"AXButton", "AXLink", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton",
                        "AXDisclosureTriangle", "AXSlider", "AXIncrementor", "AXColorWell"});
}

// Inside a hinted row or list item, only these get their own hints.
auto is_actionable_in_row(std::string_view role) -> bool {
  return role_is(role, {"AXButton", "AXCheckBox", "AXDisclosureTriangle", "AXPopUpButton", "AXMenuButton", "AXLink"});
}

auto kind_for(std::string_view role, std::string_view subrole) -> target_kind {
  if (is_text_input(role, subrole)) {
    return target_kind::text_input;
  }
  if (role == "AXLink") {
    return target_kind::link;
  }
  if (role_is(role, {"AXRow", "AXCell"})) {
    return target_kind::select;
  }
  return target_kind::press;
}

struct node final {
  bool ok = false;
  std::string role;
  std::string subrole;
  CGRect frame = CGRectNull;
  bool enabled = true;
  cf::type children;
};

auto fetch_node(ax::ui_element_view element, bool with_children) -> node {
  static const CFStringRef with[] = {kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute,
                                     kAXSizeAttribute, kAXEnabledAttribute, kAXChildrenAttribute};
  static const CFStringRef without[] = {kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute,
                                        kAXSizeAttribute, kAXEnabledAttribute};
  static const auto with_names = detail::attribute_array(with);
  static const auto without_names = detail::attribute_array(without);
  node result;
  cf::type values;
  const auto &names = with_children ? with_names : without_names;
  if (element.copy_multiple_attribute_values(cf::view<CFArrayRef>{names.get()}, false, values) != kAXErrorSuccess ||
      !values.is<CFArrayRef>()) {
    return result;
  }
  const auto array = values.cast<CFArrayRef>().get();
  auto at = [&](CFIndex index) -> CFTypeRef {
    if (index >= CFArrayGetCount(array)) {
      return nullptr;
    }
    const CFTypeRef value = CFArrayGetValueAtIndex(array, index);
    if (value != nullptr && CFGetTypeID(value) == AXValueGetTypeID() &&
        AXValueGetType(static_cast<AXValueRef>(value)) == kAXValueTypeAXError) {
      return nullptr;
    }
    return value;
  };
  result.ok = true;
  result.role = to_utf8(at(0));
  result.subrole = to_utf8(at(1));
  result.frame = frame_from(at(2), at(3)).value_or(CGRectNull);
  if (const CFTypeRef enabled = at(4); enabled != nullptr && CFGetTypeID(enabled) == CFBooleanGetTypeID()) {
    result.enabled = CFBooleanGetValue(static_cast<CFBooleanRef>(enabled));
  }
  if (with_children) {
    if (const CFTypeRef children = at(5)) {
      result.children = cf::type::retain(cf::type_view{children});
    }
  }
  return result;
}

auto elements_of(CFTypeRef value) -> std::vector<ax::ui_element> {
  std::vector<ax::ui_element> result;
  if (value == nullptr || CFGetTypeID(value) != CFArrayGetTypeID()) {
    return result;
  }
  const auto array = static_cast<CFArrayRef>(value);
  result.reserve(static_cast<std::size_t>(CFArrayGetCount(array)));
  for (CFIndex index = 0; index < CFArrayGetCount(array); ++index) {
    const CFTypeRef item = CFArrayGetValueAtIndex(array, index);
    if (is_element(item)) {
      result.push_back(ax::ui_element::retain(ax::ui_element_view{static_cast<AXUIElementRef>(item)}));
    }
  }
  return result;
}

auto copy_elements(ax::ui_element_view element, cf::string_view attribute) -> std::optional<std::vector<ax::ui_element>> {
  cf::type value;
  if (element.copy_attribute_value(attribute, value) != kAXErrorSuccess) {
    return std::nullopt;
  }
  return elements_of(value.get());
}

auto screens_union() -> CGRect {
  std::array<CGDirectDisplayID, 16> displays{};
  std::uint32_t count = 0;
  if (CGGetActiveDisplayList(static_cast<std::uint32_t>(displays.size()), displays.data(), &count) != kCGErrorSuccess) {
    return CGRectInfinite;
  }
  CGRect bounds = CGRectNull;
  for (std::uint32_t index = 0; index < count; ++index) {
    bounds = CGRectUnion(bounds, CGDisplayBounds(displays[index]));
  }
  return CGRectIsNull(bounds) ? CGRectInfinite : bounds;
}

struct raw_target final {
  ax::ui_element element;
  CGRect frame{};
  target_kind kind = target_kind::press;
  bool web = false;
  bool encloses = false;  // a text input or pop-up button: its parts get no hints
  bool opens_menu = false;
  bool in_menu = false;
};

class walker final {
 public:
  explicit walker(clock::time_point deadline) : deadline_(deadline) {}

  void run(ax::ui_element_view window, CGRect clip) {
    struct pending final {
      ax::ui_element element;
      CGRect clip{};
      int depth = 0;
      bool in_row = false;
    };
    std::deque<pending> queue;
    queue.push_back({ax::ui_element::retain(window), clip, 0, false});
    while (!queue.empty()) {
      if (over_budget()) {
        return;
      }
      auto item = std::move(queue.front());
      queue.pop_front();
      ++nodes_;
      const auto element = item.element.view();
      (void)element.set_messaging_timeout(element_timeout_seconds);
      const node info = fetch_node(element, true);
      if (!info.ok) {
        continue;
      }
      if (has_area(info.frame) && !CGRectIntersectsRect(info.frame, item.clip)) {
        continue;  // off screen or scrolled out of view
      }
      CGRect child_clip = item.clip;
      if (info.role == "AXScrollArea" && has_area(info.frame)) {
        child_clip = CGRectIntersection(child_clip, info.frame);
      }

      const bool actionable =
          info.enabled && (item.in_row ? is_actionable_in_row(info.role) : is_actionable(info.role, info.subrole));
      if (actionable) {
        add(item.element, info, item.clip);
        if (info.role == "AXLink" || is_text_input(info.role, info.subrole)) {
          continue;  // their children are text and images
        }
      }
      if (info.role == "AXWebArea" && collect_web(element, child_clip)) {
        continue;
      }

      bool rows = false;
      std::optional<std::vector<ax::ui_element>> children;
      if (!item.in_row && role_is(info.role, {"AXTable", "AXOutline"})) {
        children = copy_elements(element, visible_rows_attribute);
        rows = children.has_value();
        if (rows) {
          // Never AXChildren here: it lists every row. The header (sortable
          // column buttons) is walked as usual.
          if (auto header = copy_element(element, header_attribute)) {
            queue.push_back({std::move(header), item.clip, item.depth + 1, false});
          }
        }
      } else if (!item.in_row && info.role == "AXList") {
        children = copy_elements(element, visible_children_attribute);
        rows = children.has_value();
      }
      if (rows) {
        for (auto &row : *children) {
          const node row_info = fetch_node(row.view(), false);
          if (!row_info.ok || (has_area(row_info.frame) && !CGRectIntersectsRect(row_info.frame, child_clip))) {
            continue;
          }
          if (is_actionable(row_info.role, row_info.subrole)) {
            add(row, row_info, child_clip);
            continue;
          }
          raw_target target{.element = ax::ui_element::retain(row.view()), .frame = row_info.frame, .kind = target_kind::select};
          add_raw(std::move(target), child_clip);
          queue.push_back({std::move(row), child_clip, item.depth + 1, true});
        }
        continue;
      }
      if (item.depth >= max_depth) {
        continue;
      }
      for (auto &child : elements_of(info.children.get())) {
        queue.push_back({std::move(child), child_clip, item.depth + 1, item.in_row});
      }
    }
  }

  [[nodiscard]] auto take_targets() -> std::vector<raw_target> { return std::move(targets_); }
  [[nodiscard]] auto nodes() const -> std::size_t { return nodes_; }
  [[nodiscard]] auto web_results() const -> std::size_t { return web_results_; }
  [[nodiscard]] auto used_search_predicate() const -> bool { return used_search_predicate_; }
  [[nodiscard]] auto capped() const -> bool { return capped_; }

 private:
  auto over_budget() -> bool {
    if (nodes_ >= max_nodes || targets_.size() >= max_targets || clock::now() > deadline_) {
      capped_ = true;
      return true;
    }
    return false;
  }

  void add(const ax::ui_element &element, const node &info, CGRect clip, bool web = false) {
    add_raw({.element = ax::ui_element::retain(element.view()),
             .frame = info.frame,
             .kind = kind_for(info.role, info.subrole),
             .web = web,
             .encloses = is_text_input(info.role, info.subrole) ||
                         role_is(info.role, {"AXPopUpButton", "AXComboBox"}),
             .opens_menu = role_is(info.role, {"AXPopUpButton", "AXMenuButton"})},
            clip);
  }

  void add_raw(raw_target target, CGRect clip) {
    if (!has_area(target.frame)) {
      return;
    }
    const CGRect visible = CGRectIntersection(target.frame, clip);
    if (!has_area(visible)) {
      return;
    }
    target.frame = visible;
    targets_.push_back(std::move(target));
  }

  // The web content of a page in one call: the parameterized attribute
  // VoiceOver uses. Returns false when the app does not support it.
  auto collect_web(ax::ui_element_view web_area, CGRect clip) -> bool {
    static const CFStringRef keys[] = {CFSTR("AXLinkSearchKey"),     CFSTR("AXButtonSearchKey"),
                                       CFSTR("AXControlSearchKey"),  CFSTR("AXTextFieldSearchKey"),
                                       CFSTR("AXCheckBoxSearchKey"), CFSTR("AXRadioGroupSearchKey"),
                                       CFSTR("AXKeyboardFocusableSearchKey")};
    static const auto key_array = detail::attribute_array(keys);
    const int limit = search_results_limit;
    const cf::retained<CFNumberRef> limit_number =
        cf::adopt(CFNumberCreate(kCFAllocatorDefault, kCFNumberIntType, &limit));
    const void *names[] = {CFSTR("AXSearchKey"), CFSTR("AXResultsLimit"), CFSTR("AXDirection"),
                           CFSTR("AXVisibleOnly"), CFSTR("AXImmediateDescendantsOnly")};
    const void *values[] = {key_array.get(), limit_number.get(), CFSTR("AXDirectionNext"), kCFBooleanTrue,
                            kCFBooleanFalse};
    const cf::retained<CFDictionaryRef> predicate = cf::adopt(CFDictionaryCreate(
        kCFAllocatorDefault, names, values, 5, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks));
    CFTypeRef found = nullptr;
    const AXError error = AXUIElementCopyParameterizedAttributeValue(
        web_area.get(), CFSTR("AXUIElementsForSearchPredicate"), predicate.get(), &found);
    const auto owned = cf::type::adopt(found);
    if (error != kAXErrorSuccess || found == nullptr || CFGetTypeID(found) != CFArrayGetTypeID()) {
      return false;
    }
    used_search_predicate_ = true;
    // Firefox ignores AXVisibleOnly and returns duplicates: filter by frame
    // and dedupe with a set.
    const cf::retained<CFMutableSetRef> seen =
        cf::adopt(CFSetCreateMutable(kCFAllocatorDefault, 0, &kCFTypeSetCallBacks));
    for (auto &element : elements_of(found)) {
      if (over_budget()) {
        break;
      }
      if (CFSetContainsValue(seen.get(), element.get())) {
        continue;
      }
      CFSetAddValue(seen.get(), element.get());
      ++web_results_;
      ++nodes_;
      const node info = fetch_node(element.view(), false);
      if (!info.ok || !info.enabled || role_is(info.role, {"AXWebArea", "AXScrollArea"})) {
        continue;
      }
      add(element, info, clip, true);
    }
    return true;
  }

  clock::time_point deadline_;
  std::vector<raw_target> targets_;
  std::size_t nodes_ = 0;
  std::size_t web_results_ = 0;
  bool used_search_predicate_ = false;
  bool capped_ = false;
};

auto to_hint_rect(CGRect rect) -> hint_rect {
  return {.x = rect.origin.x, .y = rect.origin.y, .width = rect.size.width, .height = rect.size.height};
}

auto center(CGRect rect) -> CGPoint {
  return CGPointMake(CGRectGetMidX(rect), CGRectGetMidY(rect));
}

auto click(CGPoint point, CGEventFlags flags, bool restore_cursor, cg::event_source_view source) -> bool {
  auto down = cg::event::create_mouse(source, kCGEventLeftMouseDown, point, kCGMouseButtonLeft);
  auto up = cg::event::create_mouse(source, kCGEventLeftMouseUp, point, kCGMouseButtonLeft);
  if (!down || !up) {
    return false;
  }
  down.set_flags(flags);
  up.set_flags(flags);
  down.set_integer_field(kCGMouseEventClickState, 1);
  up.set_integer_field(kCGMouseEventClickState, 1);
  if (!restore_cursor) {
    down.post(kCGHIDEventTap);
    up.post(kCGHIDEventTap);
    return true;
  }
  return control::detail::cursor_hop(source, point, kCGEventLeftMouseUp, false, [&] {
    down.post(kCGHIDEventTap);
    up.post(kCGHIDEventTap);
  });
}

// Whether the element lists AXPress among its actions.
auto advertises_press(ax::ui_element_view element) -> bool {
  CFArrayRef names = nullptr;
  if (AXUIElementCopyActionNames(element.get(), &names) != kAXErrorSuccess || names == nullptr) {
    return false;
  }
  const bool found = CFArrayContainsValue(names, CFRangeMake(0, CFArrayGetCount(names)), kAXPressAction);
  CFRelease(names);
  return found;
}

// AXPress, where it means something. In web content Chrome advertises no
// actions and its AXPress reports success without following a link, while
// Safari and Firefox advertise AXPress and honour it: so web content is
// pressed only when it says it can be. Native elements are pressed anyway.
auto press(const hint_target &target) -> bool {
  const auto element = target.element.view();
  if (target.web && !advertises_press(element)) {
    return false;
  }
  return element.perform_action(press_action) == kAXErrorSuccess;
}

// The enabled items of every open menu, front menu first (a submenu before
// its parent). Separators are disabled items, so they drop out.
void collect_menus(collector_state &state, const std::vector<detail::menu_window> &windows, collect_result &result) {
  const CGRect screens = screens_union();
  result.menus = true;
  for (const auto &window : windows) {
    if (window.owner == getpid()) {
      continue;
    }
    (void)state.system_wide.view().set_messaging_timeout(element_timeout_seconds);
    const auto menu = detail::menu_in_window(state.system_wide.view(), window);
    if (!menu) {
      continue;
    }
    const CGRect clip = CGRectIntersection(window.bounds, screens);
    if (!has_area(clip)) {
      continue;
    }
    if (result.pid == 0) {
      (void)menu.view().get_pid(result.pid);
    }
    result.window = CGRectIsNull(result.window) ? clip : CGRectUnion(result.window, clip);
    auto items = copy_elements(menu.view(), ax::children_attribute);
    if (!items) {
      continue;
    }
    for (auto &item : *items) {
      ++result.nodes;
      (void)item.view().set_messaging_timeout(element_timeout_seconds);
      const node info = fetch_node(item.view(), true);
      if (!info.ok || !info.enabled || info.role != "AXMenuItem" || !has_area(info.frame)) {
        continue;
      }
      const CGRect visible = CGRectIntersection(info.frame, clip);
      if (!has_area(visible) || visible.size.height < info.frame.size.height / 2.0) {
        continue;  // scrolled out of a long menu, or under its scroll arrow
      }
      const bool submenu = info.children.get() != nullptr && CFGetTypeID(info.children.get()) == CFArrayGetTypeID() &&
                           CFArrayGetCount(static_cast<CFArrayRef>(info.children.get())) > 0;
      result.targets.push_back({.element = std::move(item),
                                .frame = visible,
                                .kind = target_kind::press,
                                .opens_menu = submenu,
                                .in_menu = true});
    }
  }
}

// The focused app's menu bar items: each opens its menu.
void add_menu_bar(ax::ui_element_view app, CGRect screens, std::vector<raw_target> &targets, collect_result &result) {
  auto bar = copy_element(app, menu_bar_attribute);
  if (!bar) {
    return;
  }
  (void)bar.view().set_messaging_timeout(element_timeout_seconds);
  auto items = copy_elements(bar.view(), ax::children_attribute);
  if (!items) {
    return;
  }
  for (auto &item : *items) {
    ++result.nodes;
    const node info = fetch_node(item.view(), false);
    if (!info.ok || !info.enabled || info.role != "AXMenuBarItem") {
      continue;
    }
    const CGRect visible = CGRectIntersection(info.frame, screens);
    if (!has_area(visible)) {
      continue;
    }
    ++result.menu_bar_items;
    targets.push_back({.element = std::move(item), .frame = visible, .opens_menu = true, .in_menu = true});
  }
}

// Menu bar extras. Items hidden by the notch or a menu bar manager are off
// screen (or zero-sized) and drop out.
void add_status_items(const status_item_list &items, CGRect screens, std::vector<raw_target> &targets,
                      collect_result &result) {
  for (const auto &item : items) {
    ++result.nodes;
    (void)item.view().set_messaging_timeout(element_timeout_seconds);
    const node info = fetch_node(item.view(), false);
    if (!info.ok || !info.enabled || !has_area(info.frame)) {
      continue;
    }
    const CGRect visible = CGRectIntersection(info.frame, screens);
    if (!has_area(visible) || visible.size.width < info.frame.size.width / 2.0) {
      continue;
    }
    ++result.status_items;
    targets.push_back({.element = ax::ui_element::retain(item.view()),
                       .frame = visible,
                       .opens_menu = true,
                       .in_menu = true});
  }
}

auto focused_element(collector_state &state) -> ax::ui_element {
  (void)state.system_wide.view().set_messaging_timeout(0.0F);
  return copy_element(state.system_wide.view(), ax::focused_ui_element_attribute);
}

}  // namespace

auto collect_hints(collector_state &state, const collect_options &options) -> collect_result {
  collect_result result;
  if (detail::own_process_active()) {
    return result;
  }
  const auto start = clock::now();
  (void)state.system_wide.view().set_messaging_timeout(element_timeout_seconds);
  if (const auto menus = detail::menu_windows(); !menus.empty()) {
    collect_menus(state, menus, result);
    const bool own_menu = std::ranges::any_of(menus, [](const auto &window) { return window.owner == getpid(); });
    if (!result.targets.empty() || own_menu) {
      return result;
    }
    result = collect_result{};  // a window at the menu level that is no menu
  }
  (void)state.system_wide.view().set_messaging_timeout(0.0F);
  auto app = copy_element(state.system_wide.view(), focused_application_attribute);
  pid_t pid = 0;
  if (!app || app.view().get_pid(pid) != kAXErrorSuccess) {
    // A Chromium browser without its tree yet isn't AX's focused
    // application either; the workspace still knows what is in front.
    const auto front = ns::workspace::shared().frontmost_application_pid();
    app = front ? ax::ui_element::create_application(*front) : ax::ui_element{};
    pid = front.value_or(0);
  }
  if (!app || pid == 0 || pid == getpid()) {
    return result;
  }
  result.pid = pid;
  (void)app.view().set_messaging_timeout(element_timeout_seconds);

  if (options.chromium_accessibility) {
    // Usually switched on already, when the app came forward: then only what
    // is left of the settle time is waited.
    if (const auto since = enable_manual_accessibility(pid)) {
      const auto ready = *since + manual_accessibility_settle;
      if (clock::now() < ready) {
        std::this_thread::sleep_until(ready);
      }
    }
  }

  const CGRect screens = screens_union();
  std::vector<raw_target> raw;
  if (auto window = copy_element(app.view(), ax::focused_window_attribute)) {
    (void)window.view().set_messaging_timeout(element_timeout_seconds);
    const CGRect window_frame = detail::copy_frame(window.view()).value_or(CGRectNull);
    if (has_area(window_frame)) {
      const CGRect clip = CGRectIntersection(window_frame, screens);
      result.window = clip;
      walker walk{start + collect_deadline};
      walk.run(window.view(), clip);
      raw = walk.take_targets();
      result.nodes = walk.nodes();
      result.web_results = walk.web_results();
      result.used_search_predicate = walk.used_search_predicate();
      result.capped = walk.capped();
    }
  }

  std::vector<hint_rect> frames;
  std::vector<bool> encloses;
  frames.reserve(raw.size());
  encloses.reserve(raw.size());
  for (const auto &target : raw) {
    frames.push_back(to_hint_rect(target.frame));
    encloses.push_back(target.encloses);
  }
  std::vector<raw_target> kept_targets;
  for (const std::size_t index : dedupe_frames(frames, 2.0, encloses)) {
    kept_targets.push_back(std::move(raw[index]));
  }
  // The menu bar and its extras never overlap a window's targets.
  add_menu_bar(app.view(), screens, kept_targets, result);
  if (options.status_items) {
    add_status_items(*options.status_items, screens, kept_targets, result);
  }

  std::vector<hint_rect> kept_frames;
  kept_frames.reserve(kept_targets.size());
  for (const auto &target : kept_targets) {
    kept_frames.push_back(to_hint_rect(target.frame));
  }
  for (const std::size_t index : reading_order(kept_frames)) {
    auto &target = kept_targets[index];
    result.targets.push_back({.element = std::move(target.element),
                              .frame = target.frame,
                              .kind = target.kind,
                              .web = target.web,
                              .opens_menu = target.opens_menu,
                              .in_menu = target.in_menu});
  }
  return result;
}

namespace {

struct accessibility_requests final {
  std::mutex mutex;
  // Apps asked, and when AXManualAccessibility was accepted (pid reuse is
  // rare and harmless).
  std::unordered_map<pid_t, std::optional<clock::time_point>> asked;
  // Chromium browsers given AXEnhancedUserInterface instead.
  std::vector<pid_t> enhanced;
};

auto requests() -> accessibility_requests & {
  static auto *value = new accessibility_requests;  // never destroyed: used at exit
  return *value;
}

// The .app around a process's executable, or empty.
auto bundle_path(pid_t pid) -> std::filesystem::path {
  std::array<char, PROC_PIDPATHINFO_MAXSIZE> buffer{};
  const int length = proc_pidpath(pid, buffer.data(), static_cast<std::uint32_t>(buffer.size()));
  if (length <= 0) {
    return {};
  }
  const std::string_view path{buffer.data(), static_cast<std::size_t>(length)};
  const auto at = path.rfind(".app/Contents/MacOS/");
  return at == std::string_view::npos ? std::filesystem::path{} : std::filesystem::path{path.substr(0, at + 4)};
}

// Chromium ships "<Name> Helper (Renderer).app": inside its framework's
// Helpers (Chrome, Edge, Brave, ...) or beside it (Electron).
auto is_chromium(pid_t pid) -> bool {
  const auto bundle = bundle_path(pid);
  if (bundle.empty()) {
    return false;
  }
  auto has_renderer = [](const std::filesystem::path &folder) {
    std::error_code error;
    for (std::filesystem::directory_iterator it{folder, error}, end; !error && it != end; it.increment(error)) {
      if (it->path().filename().string().ends_with(" Helper (Renderer).app")) {
        return true;
      }
    }
    return false;
  };
  const auto frameworks = bundle / "Contents" / "Frameworks";
  if (has_renderer(frameworks)) {
    return true;
  }
  std::error_code error;
  for (std::filesystem::directory_iterator it{frameworks, error}, end; !error && it != end; it.increment(error)) {
    if (it->path().extension() == ".framework" && has_renderer(it->path() / "Versions" / "Current" / "Helpers")) {
      return true;
    }
  }
  return false;
}

}  // namespace

auto enable_manual_accessibility(pid_t pid) -> std::optional<clock::time_point> {
  auto &shared = requests();
  {
    const std::lock_guard lock{shared.mutex};
    if (const auto found = shared.asked.find(pid); found != shared.asked.end()) {
      return found->second;
    }
  }
  auto app = ax::ui_element::create_application(pid);
  std::optional<clock::time_point> accepted;
  bool enhanced = false;
  if (app) {
    (void)app.view().set_messaging_timeout(element_timeout_seconds);
    const AXError error =
        app.view().set_attribute_value(ax::manual_accessibility_attribute, cf::type_view{kCFBooleanTrue});
    if (error == kAXErrorSuccess) {
      accepted = clock::now();
    }
    os_log_debug(diagnostics::keyboard_navigation_log(),
                 "AXManualAccessibility (pid=%{public}d error=%{public}d)", pid, static_cast<int>(error));
    if (error != kAXErrorSuccess && is_chromium(pid)) {
      // Chrome refuses the Electron switch. It answers this one with an
      // error too (kAXErrorNotImplemented) but builds its tree anyway, in
      // ~2 s: too long for a collection to wait, so nothing is returned.
      const AXError result =
          app.view().set_attribute_value(ax::enhanced_user_interface_attribute, cf::type_view{kCFBooleanTrue});
      enhanced = true;
      os_log_info(diagnostics::keyboard_navigation_log(),
                  "AXEnhancedUserInterface on for a Chromium browser (pid=%{public}d error=%{public}d)", pid,
                  static_cast<int>(result));
    }
  }
  const std::lock_guard lock{shared.mutex};
  if (enhanced) {
    shared.enhanced.push_back(pid);
  }
  return shared.asked.try_emplace(pid, accepted).first->second;
}

void release_enhanced_accessibility() {
  auto &shared = requests();
  std::vector<pid_t> pids;
  {
    const std::lock_guard lock{shared.mutex};
    pids.swap(shared.enhanced);
    for (const pid_t pid : pids) {
      shared.asked.erase(pid);  // asked again if it comes back
    }
  }
  for (const pid_t pid : pids) {
    auto app = ax::ui_element::create_application(pid);
    if (!app) {
      continue;
    }
    (void)app.view().set_messaging_timeout(element_timeout_seconds);
    const AXError result =
        app.view().set_attribute_value(ax::enhanced_user_interface_attribute, cf::type_view{kCFBooleanFalse});
    os_log_info(diagnostics::keyboard_navigation_log(),
                "AXEnhancedUserInterface off (pid=%{public}d error=%{public}d)", pid, static_cast<int>(result));
  }
}

auto activation_name(activation value) -> const char * {
  switch (value) {
    case activation::pressed:
      return "pressed";
    case activation::focused:
      return "focused";
    case activation::selected:
      return "selected";
    case activation::clicked:
      return "clicked";
    case activation::failed:
      return "failed";
  }
  return "failed";
}

auto activate_hint(collector_state &state,
                   const hint_target &target,
                   const activate_options &options,
                   cg::event_source_view source) -> activation {
  const auto element = target.element.view();
  (void)element.set_messaging_timeout(element_timeout_seconds);
  const CGPoint point = center(target.frame);
  auto click_or_fail = [&](CGEventFlags flags) {
    return click(point, flags, options.restore_cursor, source) ? activation::clicked : activation::failed;
  };

  if (target.opens_menu && !(target.web && !advertises_press(element))) {
    // A short timeout: some apps reply only once their menu closes, and the
    // hints that follow must not wait for that.
    (void)element.set_messaging_timeout(menu_press_timeout_seconds);
    const AXError error = element.perform_action(press_action);
    if (error == kAXErrorSuccess ||
        (error == kAXErrorCannotComplete && (target.in_menu || !detail::menu_windows().empty()))) {
      return activation::pressed;
    }
    return click_or_fail(0);
  }
  if (target.in_menu) {
    // A menu item: its action can run before the reply (an Open... panel),
    // and a click after a timeout would land on whatever the menu covered.
    const AXError error = element.perform_action(press_action);
    if (error == kAXErrorSuccess || error == kAXErrorCannotComplete) {
      return activation::pressed;
    }
    return click_or_fail(0);
  }

  switch (target.kind) {
    case target_kind::link:
      if (options.new_tab) {
        // AXPress cannot carry modifiers; ⌘-click opens a background tab in
        // every major browser, ⌘⇧-click a foreground one.
        const CGEventFlags flags =
            options.new_tab_in_background ? kCGEventFlagMaskCommand : (kCGEventFlagMaskCommand | kCGEventFlagMaskShift);
        return click_or_fail(flags);
      }
      if (press(target)) {
        return activation::pressed;
      }
      return click_or_fail(0);
    case target_kind::text_input: {
      if (element.set_attribute_value(ax::focused_attribute, cf::type_view{kCFBooleanTrue}) == kAXErrorSuccess) {
        const auto now_focused = focused_element(state);
        if (now_focused && CFEqual(now_focused.get(), element.get())) {
          return activation::focused;
        }
      }
      return click_or_fail(0);
    }
    case target_kind::select:
      if (element.set_attribute_value(ax::selected_attribute, cf::type_view{kCFBooleanTrue}) == kAXErrorSuccess) {
        return activation::selected;
      }
      return click_or_fail(0);
    case target_kind::press:
      if (press(target)) {
        return activation::pressed;
      }
      return click_or_fail(0);
  }
  return activation::failed;
}

}  // namespace spacehound::keynav
