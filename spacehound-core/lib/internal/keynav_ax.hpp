// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

// Small AX helpers shared by the keyboard-navigation runtime. All of them
// make blocking calls into other apps: use them only on the keyboard
// navigation queue, never on the input thread or the main thread.

#pragma once

#include <ApplicationServices/ApplicationServices.h>
#include <unistd.h>

#include <cstdint>
#include <optional>
#include <string>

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

// A CFArray of attribute names, for copy_multiple_attribute_values.
template <std::size_t N>
auto attribute_array(const CFStringRef (&names)[N]) -> cf::retained<CFArrayRef> {
  return cf::adopt(CFArrayCreate(kCFAllocatorDefault,
                                 reinterpret_cast<const void **>(const_cast<CFStringRef *>(names)),
                                 static_cast<CFIndex>(N),
                                 &kCFTypeArrayCallBacks));
}

}  // namespace spacehound::keynav::detail
