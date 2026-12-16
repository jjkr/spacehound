// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

// Small AX helpers shared by the keyboard-navigation runtime. All of them
// make blocking calls into other apps: use them only on the keyboard
// navigation queue, never on the input thread or the main thread.

#pragma once

#include <ApplicationServices/ApplicationServices.h>
#include <unistd.h>

#include <algorithm>
#include <cstdint>
#include <optional>
#include <string>
#include <type_traits>
#include <vector>

#include <spacehound/ax.hpp>
#include <spacehound/cf.hpp>
#include <spacehound/ns.hpp>

namespace spacehound::keynav::detail {

// Bounds how long one call waits on an app (the system-wide read itself
// cannot be bounded per element).
inline constexpr float element_timeout_seconds = 0.25F;

// Marks events SpaceHound posts (shared with the daemon).
inline constexpr std::int64_t synthetic_event_marker = 0x5348544150494E47LL;

// Whether this process is the active app. AX calls on our own elements run
// AppKit code on the calling thread (no IPC), which is unsafe off the main
// thread and has deadlocked a window's lock, so our own UI is never read.
inline auto own_process_active() -> bool {
  return ns::running_application::with_process_identifier(getpid()).is_active();
}

inline auto to_utf8(CFTypeRef value) -> std::string {
  if (value == nullptr || CFGetTypeID(value) != CFStringGetTypeID()) {
    return {};
  }
  return cf::string_view{static_cast<CFStringRef>(value)}.to_utf8().value_or(std::string{});
}

inline auto is_element(CFTypeRef value) -> bool {
  return value != nullptr && CFGetTypeID(value) == AXUIElementGetTypeID();
}

inline auto copy_element(ax::ui_element_view element, cf::string_view attribute) -> ax::ui_element {
  cf::type value;
  if (element.copy_attribute_value(attribute, value) != kAXErrorSuccess || !is_element(value.get())) {
    return {};
  }
  return ax::ui_element::retain(ax::ui_element_view{static_cast<AXUIElementRef>(value.get())});
}

inline auto copy_role(ax::ui_element_view element) -> std::string {
  cf::type value;
  if (element.copy_attribute_value(ax::role_attribute, value) != kAXErrorSuccess) {
    return {};
  }
  return to_utf8(value.get());
}

// A frame from AXPosition and AXSize values (screen coordinates, top-left origin).
inline auto frame_from(CFTypeRef position, CFTypeRef size) -> std::optional<CGRect> {
  CGPoint origin{};
  CGSize extent{};
  if (position == nullptr || size == nullptr || CFGetTypeID(position) != AXValueGetTypeID() ||
      CFGetTypeID(size) != AXValueGetTypeID() ||
      !AXValueGetValue(static_cast<AXValueRef>(position), kAXValueTypeCGPoint, &origin) ||
      !AXValueGetValue(static_cast<AXValueRef>(size), kAXValueTypeCGSize, &extent)) {
    return std::nullopt;
  }
  return CGRect{origin, extent};
}

inline auto copy_frame(ax::ui_element_view element) -> std::optional<CGRect> {
  cf::type position;
  cf::type size;
  if (element.copy_attribute_value(ax::position_attribute, position) != kAXErrorSuccess ||
      element.copy_attribute_value(ax::size_attribute, size) != kAXErrorSuccess) {
    return std::nullopt;
  }
  return frame_from(position.get(), size.get());
}

// An open menu: menus (the menu bar's, context menus, pop-up buttons',
// status items' of any process) are windows at the pop-up menu level. The
// window list needs no AX call, so this is safe on any thread.
struct menu_window final {
  CGWindowID number = 0;
  pid_t owner = 0;
  CGRect bounds{};
};

// Open menus, front to back (a submenu before its parent).
inline auto menu_windows() -> std::vector<menu_window> {
  std::vector<menu_window> result;
  const cf::retained<CFArrayRef> windows = cf::adopt(CGWindowListCopyWindowInfo(
      kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID));
  if (!windows) {
    return result;
  }
  const auto number_of = [](CFDictionaryRef info, CFStringRef key, auto &out) {
    const auto value = static_cast<CFNumberRef>(CFDictionaryGetValue(info, key));
    return value != nullptr &&
           CFNumberGetValue(value, std::is_floating_point_v<std::remove_reference_t<decltype(out)>> ? kCFNumberDoubleType
                                                                                                     : kCFNumberIntType,
                            &out);
  };
  for (CFIndex index = 0; index < CFArrayGetCount(windows.get()); ++index) {
    const auto info = static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(windows.get(), index));
    int layer = 0;
    double alpha = 1.0;
    if (!number_of(info, kCGWindowLayer, layer) || layer != kCGPopUpMenuWindowLevel) {
      continue;
    }
    (void)number_of(info, kCGWindowAlpha, alpha);
    if (alpha <= 0.0) {
      continue;
    }
    menu_window window;
    int number = 0;
    int owner = 0;
    (void)number_of(info, kCGWindowNumber, number);
    (void)number_of(info, kCGWindowOwnerPID, owner);
    window.number = static_cast<CGWindowID>(number);
    window.owner = static_cast<pid_t>(owner);
    const auto bounds = static_cast<CFDictionaryRef>(CFDictionaryGetValue(info, kCGWindowBounds));
    if (bounds == nullptr || !CGRectMakeWithDictionaryRepresentation(bounds, &window.bounds)) {
      continue;
    }
    result.push_back(window);
  }
  return result;
}

// The AXMenu shown in a menu window, or none (a window at the menu level that
// is no menu, or one of our own menus, which are never read through AX).
// What a point inside the window hits is a menu item (or the menu itself),
// whose parent is the menu. Asked of the system-wide element, as a menu's
// window can belong to a helper process (TextEdit's context menus do) while
// its elements belong to the app.
inline auto menu_in_window(ax::ui_element_view system_wide, const menu_window &window) -> ax::ui_element {
  constexpr int max_depth = 4;
  if (window.owner == getpid()) {
    return {};
  }
  const CGRect bounds = window.bounds;
  const double inset = std::min(10.0, bounds.size.height / 2.0);
  for (const double y : {bounds.origin.y + inset, CGRectGetMidY(bounds), CGRectGetMaxY(bounds) - inset}) {
    AXUIElementRef hit = nullptr;
    if (AXUIElementCopyElementAtPosition(system_wide.get(), static_cast<float>(CGRectGetMidX(bounds)),
                                         static_cast<float>(y), &hit) != kAXErrorSuccess ||
        hit == nullptr) {
      continue;
    }
    auto current = ax::ui_element::adopt(hit);
    for (int depth = 0; depth < max_depth && current; ++depth) {
      (void)current.view().set_messaging_timeout(element_timeout_seconds);
      pid_t pid = 0;
      if (current.view().get_pid(pid) != kAXErrorSuccess || pid == getpid()) {
        return {};
      }
      if (copy_role(current.view()) == "AXMenu") {
        return current;
      }
      current = copy_element(current.view(), ax::parent_attribute);
    }
  }
  return {};
}

// Whether a menu is open: a window at the menu level that holds a menu (ours
// count without asking).
inline auto menu_open(ax::ui_element_view system_wide) -> bool {
  const auto windows = menu_windows();
  if (windows.empty()) {
    return false;
  }
  if (std::ranges::any_of(windows, [](const auto &window) { return window.owner == getpid(); })) {
    return true;
  }
  // The system-wide timeout bounds the hit test (and is the default for
  // every element meanwhile); 0 restores the default.
  (void)system_wide.set_messaging_timeout(element_timeout_seconds);
  const bool open = std::ranges::any_of(
      windows, [&](const auto &window) { return static_cast<bool>(menu_in_window(system_wide, window)); });
  (void)system_wide.set_messaging_timeout(0.0F);
  return open;
}

// A CFArray of attribute names, for copy_multiple_attribute_values.
template <std::size_t N>
auto attribute_array(const CFStringRef (&names)[N]) -> cf::retained<CFArrayRef> {
  return cf::adopt(CFArrayCreate(kCFAllocatorDefault,
                                 reinterpret_cast<const void **>(const_cast<CFStringRef *>(names)),
                                 static_cast<CFIndex>(N),
                                 &kCFTypeArrayCallBacks));
}

}  // namespace spacehound::keynav::detail
