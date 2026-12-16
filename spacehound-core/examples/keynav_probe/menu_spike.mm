// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

// Phase 4 spike: how menus, menu bar items and status items behave through
// accessibility. Prints roles, counts, frames and timings, never titles of
// status items (they can show private state).
//
//   menus bar BUNDLE                 the app's menu bar items
//   menus open BUNDLE INDEX [MS]     press menu bar item INDEX (AX timeout MS),
//                                    then look for the open menu, open a
//                                    submenu, and close it all with Esc
//   menus extras                     every running app's AXExtrasMenuBar
//   menus status PID INDEX [MS]      press status item INDEX of PID
//   menus context BUNDLE             AXShowMenu on the focused element
//   menus url BUNDLE                 the focused element and page URL

#import <AppKit/AppKit.h>
#include <ApplicationServices/ApplicationServices.h>
#include <Carbon/Carbon.h>
#include <unistd.h>

#include <chrono>
#include <cstdio>
#include <string>
#include <vector>

namespace {

using steady = std::chrono::steady_clock;

auto ms_since(steady::time_point start) -> double {
  return std::chrono::duration<double, std::milli>(steady::now() - start).count();
}

auto str(CFTypeRef value) -> std::string {
  if (value == nullptr || CFGetTypeID(value) != CFStringGetTypeID()) {
    return "";
  }
  return [(__bridge NSString *)value UTF8String] ?: "";
}

auto attr(AXUIElementRef element, CFStringRef name, AXError *error = nullptr) -> CFTypeRef {
  CFTypeRef value = nullptr;
  const AXError result = AXUIElementCopyAttributeValue(element, name, &value);
  if (error != nullptr) {
    *error = result;
  }
  return result == kAXErrorSuccess ? value : nullptr;
}

auto attr_string(AXUIElementRef element, CFStringRef name) -> std::string {
  CFTypeRef value = attr(element, name);
  std::string result = str(value);
  if (value) CFRelease(value);
  return result;
}

auto role(AXUIElementRef element) -> std::string {
  return attr_string(element, kAXRoleAttribute);
}

auto frame(AXUIElementRef element) -> CGRect {
  CGPoint origin{};
  CGSize size{};
  CFTypeRef position = attr(element, kAXPositionAttribute);
  CFTypeRef extent = attr(element, kAXSizeAttribute);
  if (position) {
    AXValueGetValue(static_cast<AXValueRef>(position), kAXValueTypeCGPoint, &origin);
    CFRelease(position);
  }
  if (extent) {
    AXValueGetValue(static_cast<AXValueRef>(extent), kAXValueTypeCGSize, &size);
    CFRelease(extent);
  }
  return CGRect{origin, size};
}

auto children(AXUIElementRef element, CFStringRef name = kAXChildrenAttribute) -> std::vector<AXUIElementRef> {
  std::vector<AXUIElementRef> result;
  CFTypeRef value = attr(element, name);
  if (value != nullptr && CFGetTypeID(value) == CFArrayGetTypeID()) {
    for (CFIndex index = 0; index < CFArrayGetCount(static_cast<CFArrayRef>(value)); ++index) {
      result.push_back(static_cast<AXUIElementRef>(
          CFRetain(CFArrayGetValueAtIndex(static_cast<CFArrayRef>(value), index))));
    }
  }
  if (value) CFRelease(value);
  return result;
}

void release(std::vector<AXUIElementRef> &elements) {
  for (auto element : elements) {
    CFRelease(element);
  }
  elements.clear();
}

auto flag(AXUIElementRef element, CFStringRef name) -> int {
  CFTypeRef value = attr(element, name);
  int result = -1;
  if (value != nullptr && CFGetTypeID(value) == CFBooleanGetTypeID()) {
    result = CFBooleanGetValue(static_cast<CFBooleanRef>(value)) ? 1 : 0;
  }
  if (value) CFRelease(value);
  return result;
}

auto pid_for(const std::string &bundle) -> pid_t {
  NSArray<NSRunningApplication *> *apps =
      [NSRunningApplication runningApplicationsWithBundleIdentifier:@(bundle.c_str())];
  return apps.count > 0 ? apps.firstObject.processIdentifier : 0;
}

void pump(double seconds) {
  CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false);
}

// Windows at the pop-up menu level (and their owners).
void print_menu_windows(const char *when) {
  CFArrayRef windows = CGWindowListCopyWindowInfo(
      kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
  int count = 0;
  for (CFIndex index = 0; windows && index < CFArrayGetCount(windows); ++index) {
    auto info = static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(windows, index));
    int layer = 0;
    int owner = 0;
    CFNumberGetValue(static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowLayer)), kCFNumberIntType, &layer);
    CFNumberGetValue(static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowOwnerPID)), kCFNumberIntType,
                     &owner);
    if (layer == kCGPopUpMenuWindowLevel || layer == kCGStatusWindowLevel + 0 || layer == 25) {
      CGRect bounds{};
      CGRectMakeWithDictionaryRepresentation(
          static_cast<CFDictionaryRef>(CFDictionaryGetValue(info, kCGWindowBounds)), &bounds);
      if (layer == kCGPopUpMenuWindowLevel) {
        ++count;
        std::printf("    [%s] menu window owner=%d layer=%d %.0fx%.0f @%.0f,%.0f\n", when, owner, layer,
                    bounds.size.width, bounds.size.height, bounds.origin.x, bounds.origin.y);
      }
    }
  }
  if (count == 0) {
    std::printf("    [%s] no menu windows\n", when);
  }
  if (windows) CFRelease(windows);
}

void print_focus(const char *when) {
  AXUIElementRef system = AXUIElementCreateSystemWide();
  CFTypeRef focused = attr(system, kAXFocusedUIElementAttribute);
  if (focused) {
    pid_t pid = 0;
    AXUIElementGetPid(static_cast<AXUIElementRef>(focused), &pid);
    std::printf("    [%s] system focus role=%s subrole=%s pid=%d\n", when,
                role(static_cast<AXUIElementRef>(focused)).c_str(),
                attr_string(static_cast<AXUIElementRef>(focused), kAXSubroleAttribute).c_str(), pid);
    CFRelease(focused);
  } else {
    std::printf("    [%s] system focus none\n", when);
  }
  CFRelease(system);
}

// The app's top-level AXMenu children, and the menu bar's open menu.
void print_open_menus(pid_t pid, const char *when) {
  AXUIElementRef app = AXUIElementCreateApplication(pid);
  auto kids = children(app);
  int menus = 0;
  for (auto kid : kids) {
    if (role(kid) == "AXMenu") {
      ++menus;
      auto items = children(kid);
      const CGRect box = frame(kid);
      std::printf("    [%s] app child AXMenu items=%zu %.0fx%.0f @%.0f,%.0f\n", when, items.size(), box.size.width,
                  box.size.height, box.origin.x, box.origin.y);
      release(items);
    }
  }
  if (menus == 0) {
    std::printf("    [%s] app has no AXMenu children (%zu children)\n", when, kids.size());
  }
  release(kids);
  if (CFTypeRef bar = attr(app, kAXMenuBarAttribute)) {
    auto items = children(static_cast<AXUIElementRef>(bar));
    for (std::size_t index = 0; index < items.size(); ++index) {
      if (flag(items[index], kAXSelectedAttribute) == 1) {
        auto menu = children(items[index]);
        std::printf("    [%s] menu bar item %zu selected; children=%zu", when, index, menu.size());
        if (!menu.empty()) {
          auto entries = children(menu[0]);
          std::printf(" first=%s with %zu items", role(menu[0]).c_str(), entries.size());
          release(entries);
        }
        std::printf("\n");
        release(menu);
      }
    }
    release(items);
    CFRelease(bar);
  }
  CFRelease(app);
}

void print_menu_items(AXUIElementRef menu, int indent);

// Finds each open menu by hit-testing its window: the element there is a
// menu item (or the menu), whose ancestors lead to the AXMenu.
void hit_test_menus(const char *when) {
  CFArrayRef windows = CGWindowListCopyWindowInfo(
      kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID);
  for (CFIndex index = 0; windows && index < CFArrayGetCount(windows); ++index) {
    auto info = static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(windows, index));
    int layer = 0;
    int owner = 0;
    CFNumberGetValue(static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowLayer)), kCFNumberIntType, &layer);
    CFNumberGetValue(static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowOwnerPID)), kCFNumberIntType,
                     &owner);
    if (layer != kCGPopUpMenuWindowLevel) {
      continue;
    }
    CGRect bounds{};
    CGRectMakeWithDictionaryRepresentation(static_cast<CFDictionaryRef>(CFDictionaryGetValue(info, kCGWindowBounds)),
                                           &bounds);
    AXUIElementRef app = AXUIElementCreateApplication(owner);
    const auto start = steady::now();
    for (CGPoint at : {CGPointMake(CGRectGetMidX(bounds), bounds.origin.y + 12),
                       CGPointMake(CGRectGetMidX(bounds), CGRectGetMidY(bounds))}) {
      AXUIElementRef hit = nullptr;
      const AXError error = AXUIElementCopyElementAtPosition(app, static_cast<float>(at.x), static_cast<float>(at.y), &hit);
      std::string chain;
      AXUIElementRef current = hit;
      int depth = 0;
      AXUIElementRef menu = nullptr;
      while (current != nullptr && depth < 6) {
        const std::string current_role = role(current);
        chain += (depth ? " < " : "") + current_role;
        if (current_role == "AXMenu" && menu == nullptr) {
          menu = static_cast<AXUIElementRef>(CFRetain(current));
          break;
        }
        CFTypeRef parent = attr(current, kAXParentAttribute);
        if (depth > 0) CFRelease(current);
        current = static_cast<AXUIElementRef>(parent);
        ++depth;
      }
      std::printf("    [%s] hit owner=%d at %.0f,%.0f error=%d: %s (%.1f ms)\n", when, owner, at.x, at.y, error,
                  chain.c_str(), ms_since(start));
      if (menu != nullptr) {
        const CGRect box = frame(menu);
        std::printf("      menu %.0fx%.0f @%.0f,%.0f (window %.0fx%.0f @%.0f,%.0f)\n", box.size.width,
                    box.size.height, box.origin.x, box.origin.y, bounds.size.width, bounds.size.height,
                    bounds.origin.x, bounds.origin.y);
        print_menu_items(menu, 8);
        CFRelease(menu);
      }
      if (hit) CFRelease(hit);
    }
    CFRelease(app);
  }
  if (windows) CFRelease(windows);
}

void post_key(CGKeyCode code) {
  CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStatePrivate);
  for (bool down : {true, false}) {
    CGEventRef event = CGEventCreateKeyboardEvent(source, code, down);
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
  }
  CFRelease(source);
}

auto press(AXUIElementRef element, float timeout, double *ms) -> AXError {
  AXUIElementSetMessagingTimeout(element, timeout);
  const auto start = steady::now();
  const AXError error = AXUIElementPerformAction(element, kAXPressAction);
  *ms = ms_since(start);
  return error;
}

void print_menu_items(AXUIElementRef menu, int indent) {
  auto items = children(menu);
  int enabled = 0;
  int separators = 0;
  int submenus = 0;
  int offscreen = 0;
  const CGRect screen = CGDisplayBounds(CGMainDisplayID());
  for (auto item : items) {
    const int on = flag(item, kAXEnabledAttribute);
    enabled += on == 1 ? 1 : 0;
    const std::string title = attr_string(item, kAXTitleAttribute);
    separators += title.empty() && on != 1 ? 1 : 0;
    auto sub = children(item);
    submenus += sub.empty() ? 0 : 1;
    release(sub);
    const CGRect box = frame(item);
    offscreen += CGRectIntersectsRect(box, screen) ? 0 : 1;
  }
  std::printf("%*sitems=%zu enabled=%d separators~%d with-submenu=%d offscreen=%d\n", indent, "", items.size(),
              enabled, separators, submenus, offscreen);
  if (!items.empty()) {
    CFArrayRef names = nullptr;
    AXUIElementCopyActionNames(items[0], &names);
    std::printf("%*sfirst item actions:", indent, "");
    for (CFIndex index = 0; names && index < CFArrayGetCount(names); ++index) {
      std::printf(" %s", str(CFArrayGetValueAtIndex(names, index)).c_str());
    }
    std::printf("\n");
    if (names) CFRelease(names);
  }
  release(items);
}

auto cmd_bar(const std::string &bundle) -> int {
  const pid_t pid = pid_for(bundle);
  AXUIElementRef app = AXUIElementCreateApplication(pid);
  const auto start = steady::now();
  CFTypeRef bar = attr(app, kAXMenuBarAttribute);
  auto items = bar ? children(static_cast<AXUIElementRef>(bar)) : std::vector<AXUIElementRef>{};
  std::printf("== bar %s pid=%d items=%zu %.1fms\n", bundle.c_str(), pid, items.size(), ms_since(start));
  for (std::size_t index = 0; index < items.size(); ++index) {
    const CGRect box = frame(items[index]);
    std::printf("  %zu %-14s %s %.0fx%.0f @%.0f,%.0f enabled=%d\n", index, attr_string(items[index], kAXTitleAttribute).c_str(),
                role(items[index]).c_str(), box.size.width, box.size.height, box.origin.x, box.origin.y,
                flag(items[index], kAXEnabledAttribute));
  }
  release(items);
  if (bar) CFRelease(bar);
  CFRelease(app);
  return 0;
}

auto cmd_open(const std::string &bundle, int which, float timeout) -> int {
  const pid_t pid = pid_for(bundle);
  std::system(("/usr/bin/open -b " + bundle).c_str());
  pump(1.0);
  AXUIElementRef app = AXUIElementCreateApplication(pid);
  CFTypeRef bar = attr(app, kAXMenuBarAttribute);
  auto items = bar ? children(static_cast<AXUIElementRef>(bar)) : std::vector<AXUIElementRef>{};
  if (which < 0 || static_cast<std::size_t>(which) >= items.size()) {
    std::printf("no such item\n");
    return 1;
  }
  std::printf("== open %s item %d (%s) timeout=%.2fs\n", bundle.c_str(), which,
              attr_string(items[which], kAXTitleAttribute).c_str(), timeout);
  print_menu_windows("before");
  double ms = 0;
  const AXError error = press(items[which], timeout, &ms);
  std::printf("  AXPress: error=%d in %.1f ms\n", error, ms);
  pump(0.3);
  print_menu_windows("after");
  print_focus("after");
  print_open_menus(pid, "after");
  auto menu = children(items[which]);
  AXUIElementRef submenu_parent = nullptr;
  if (!menu.empty()) {
    const CGRect box = frame(menu[0]);
    std::printf("  menu: %s %.0fx%.0f @%.0f,%.0f\n", role(menu[0]).c_str(), box.size.width, box.size.height,
                box.origin.x, box.origin.y);
    print_menu_items(menu[0], 4);
    // Time a batched read of every item, as a collector would.
    const auto start = steady::now();
    auto entries = children(menu[0]);
    for (auto entry : entries) {
      (void)frame(entry);
      (void)flag(entry, kAXEnabledAttribute);
      auto sub = children(entry);
      if (!sub.empty() && submenu_parent == nullptr && flag(entry, kAXEnabledAttribute) == 1) {
        submenu_parent = static_cast<AXUIElementRef>(CFRetain(entry));
      }
      release(sub);
    }
    std::printf("  reading %zu items: %.1f ms\n", entries.size(), ms_since(start));
    release(entries);
  }
  if (submenu_parent != nullptr) {
    double sub_ms = 0;
    const AXError sub_error = press(submenu_parent, timeout, &sub_ms);
    std::printf("  AXPress on a submenu item (%s): error=%d in %.1f ms\n",
                attr_string(submenu_parent, kAXTitleAttribute).c_str(), sub_error, sub_ms);
    pump(0.3);
    print_menu_windows("submenu");
    auto sub = children(submenu_parent);
    if (!sub.empty()) {
      const CGRect box = frame(sub[0]);
      std::printf("  submenu: %s %.0fx%.0f @%.0f,%.0f\n", role(sub[0]).c_str(), box.size.width, box.size.height,
                  box.origin.x, box.origin.y);
      print_menu_items(sub[0], 4);
    }
    release(sub);
    print_focus("submenu");
    hit_test_menus("submenu");
    CFRelease(submenu_parent);
  }
  // Close: Esc until no menu windows are left (at most 3).
  for (int i = 0; i < 3; ++i) {
    post_key(kVK_Escape);
    pump(0.25);
  }
  print_menu_windows("closed");
  release(menu);
  release(items);
  if (bar) CFRelease(bar);
  CFRelease(app);
  return 0;
}

// Owners of on-screen windows at the status-item level (25).
auto cmd_layers() -> int {
  const auto start = steady::now();
  CFArrayRef windows = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
  const double ms = ms_since(start);
  std::printf("== layers: %ld windows in %.1f ms\n", windows ? CFArrayGetCount(windows) : 0L, ms);
  for (CFIndex index = 0; windows && index < CFArrayGetCount(windows); ++index) {
    auto info = static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(windows, index));
    int layer = 0;
    int owner = 0;
    CFNumberGetValue(static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowLayer)), kCFNumberIntType, &layer);
    CFNumberGetValue(static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowOwnerPID)), kCFNumberIntType,
                     &owner);
    if (layer == 25 || layer == kCGPopUpMenuWindowLevel || std::getenv("KN_ALL_LAYERS") != nullptr) {
      CGRect bounds{};
      CGRectMakeWithDictionaryRepresentation(
          static_cast<CFDictionaryRef>(CFDictionaryGetValue(info, kCGWindowBounds)), &bounds);
      std::printf("  layer=%-4d owner=%-6d %-30s %.0fx%.0f @%.0f,%.0f\n", layer, owner,
                  str(CFDictionaryGetValue(info, kCGWindowOwnerName)).c_str(), bounds.size.width, bounds.size.height,
                  bounds.origin.x, bounds.origin.y);
    }
  }
  if (windows) CFRelease(windows);
  return 0;
}

auto cmd_extras() -> int {
  const auto total = steady::now();
  int apps = 0;
  int with = 0;
  int items_total = 0;
  for (NSRunningApplication *running in NSWorkspace.sharedWorkspace.runningApplications) {
    const pid_t pid = running.processIdentifier;
    if (pid == getpid()) {
      continue;
    }
    ++apps;
    if (getenv("KN_SKIP_PROHIBITED") != nullptr && running.activationPolicy == NSApplicationActivationPolicyProhibited) {
      continue;
    }
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    AXUIElementSetMessagingTimeout(app, 0.1F);
    const auto start = steady::now();
    AXError error = kAXErrorSuccess;
    CFTypeRef extras = attr(app, CFSTR("AXExtrasMenuBar"), &error);
    const double ms = ms_since(start);
    if (extras != nullptr) {
      ++with;
      auto items = children(static_cast<AXUIElementRef>(extras));
      items_total += static_cast<int>(items.size());
      std::printf("  pid=%-6d %-40s policy=%ld items=%zu %.1fms", pid,
                  running.bundleIdentifier ? running.bundleIdentifier.UTF8String : "?",
                  static_cast<long>(running.activationPolicy), items.size(), ms);
      for (auto item : items) {
        const CGRect box = frame(item);
        CFArrayRef names = nullptr;
        AXUIElementCopyActionNames(item, &names);
        std::string actions;
        for (CFIndex index = 0; names && index < CFArrayGetCount(names); ++index) {
          actions += (index ? "," : "") + str(CFArrayGetValueAtIndex(names, index));
        }
        if (names) CFRelease(names);
        std::printf(" [%s %.0fx%.0f@%.0f,%.0f %s]", role(item).c_str(), box.size.width, box.size.height, box.origin.x,
                    box.origin.y, actions.c_str());
      }
      std::printf("\n");
      release(items);
      CFRelease(extras);
    } else if (ms > 20) {
      std::printf("  pid=%-6d %-40s slow: %.1fms error=%d\n", pid,
                  running.bundleIdentifier ? running.bundleIdentifier.UTF8String : "?", ms, error);
    }
    CFRelease(app);
  }
  std::printf("== extras: %d apps, %d with extras, %d items, %.1f ms\n", apps, with, items_total, ms_since(total));
  return 0;
}

auto cmd_status(pid_t pid, int which, float timeout) -> int {
  AXUIElementRef app = AXUIElementCreateApplication(pid);
  CFTypeRef extras = attr(app, CFSTR("AXExtrasMenuBar"));
  auto items = extras ? children(static_cast<AXUIElementRef>(extras)) : std::vector<AXUIElementRef>{};
  if (which < 0 || static_cast<std::size_t>(which) >= items.size()) {
    std::printf("no such status item\n");
    return 1;
  }
  std::printf("== status pid=%d item %d\n", pid, which);
  print_menu_windows("before");
  double ms = 0;
  const AXError error = press(items[which], timeout, &ms);
  std::printf("  AXPress: error=%d in %.1f ms\n", error, ms);
  pump(0.4);
  print_menu_windows("after");
  print_focus("after");
  print_open_menus(pid, "after");
  hit_test_menus("after");
  auto menu = children(items[which]);
  std::printf("  item children=%zu", menu.size());
  if (!menu.empty()) {
    std::printf(" first=%s\n", role(menu[0]).c_str());
    print_menu_items(menu[0], 4);
  } else {
    std::printf("\n");
  }
  release(menu);
  post_key(kVK_Escape);
  pump(0.3);
  print_menu_windows("closed");
  release(items);
  if (extras) CFRelease(extras);
  CFRelease(app);
  return 0;
}

auto cmd_context(const std::string &bundle) -> int {
  const pid_t pid = pid_for(bundle);
  std::system(("/usr/bin/open -b " + bundle).c_str());
  pump(1.0);
  AXUIElementRef system = AXUIElementCreateSystemWide();
  CFTypeRef focused = attr(system, kAXFocusedUIElementAttribute);
  CFRelease(system);
  if (focused == nullptr) {
    std::printf("no focus\n");
    return 1;
  }
  std::printf("== context %s focus=%s\n", bundle.c_str(), role(static_cast<AXUIElementRef>(focused)).c_str());
  AXUIElementSetMessagingTimeout(static_cast<AXUIElementRef>(focused), 0.25F);
  const auto start = steady::now();
  const AXError error = AXUIElementPerformAction(static_cast<AXUIElementRef>(focused), kAXShowMenuAction);
  std::printf("  AXShowMenu: error=%d in %.1f ms\n", error, ms_since(start));
  pump(0.4);
  print_menu_windows("after");
  print_focus("after");
  print_open_menus(pid, "after");
  hit_test_menus("after");
  for (int i = 0; i < 2; ++i) {
    post_key(kVK_Escape);
    pump(0.3);
  }
  print_menu_windows("closed");
  CFRelease(focused);
  return 0;
}

auto cmd_url(const std::string &bundle) -> int {
  const pid_t pid = pid_for(bundle);
  AXUIElementRef app = AXUIElementCreateApplication(pid);
  std::printf("== url %s\n", bundle.c_str());
  {
    AXError error = kAXErrorSuccess;
    CFTypeRef before = attr(app, kAXFocusedUIElementAttribute, &error);
    std::printf("  focus before: %s (error %d)\n", before ? role(static_cast<AXUIElementRef>(before)).c_str() : "none",
                error);
    if (before) CFRelease(before);
    CFTypeRef manual = attr(app, CFSTR("AXManualAccessibility"), &error);
    std::printf("  AXManualAccessibility: %s (error %d)\n",
                manual == nullptr ? "unset" : (CFEqual(manual, kCFBooleanTrue) ? "true" : "false"), error);
    if (manual) CFRelease(manual);
    if (std::getenv("KN_MANUAL") != nullptr) {
      const auto start = steady::now();
      const AXError set = AXUIElementSetAttributeValue(app, CFSTR("AXManualAccessibility"), kCFBooleanTrue);
      std::printf("  set AXManualAccessibility: error %d in %.1f ms\n", set, ms_since(start));
      for (int i = 0; i < 10; ++i) {
        pump(0.05);
        CFTypeRef after = attr(app, kAXFocusedUIElementAttribute, &error);
        if (after) {
          std::printf("  focus after %d ms: %s\n", (i + 1) * 50, role(static_cast<AXUIElementRef>(after)).c_str());
          CFRelease(after);
          break;
        }
      }
    }
  }
  CFTypeRef focused = attr(app, kAXFocusedUIElementAttribute);
  CFTypeRef window = attr(app, kAXFocusedWindowAttribute);
  if (window) {
    CFTypeRef document = attr(static_cast<AXUIElementRef>(window), kAXDocumentAttribute);
    std::printf("  window AXDocument: %s\n", document ? "set" : "none");
    if (document) CFRelease(document);
  }
  if (focused) {
    auto element = static_cast<AXUIElementRef>(CFRetain(focused));
    std::printf("  focus role=%s dom-class=%s\n", role(element).c_str(),
                attr(element, CFSTR("AXDOMClassList")) ? "set" : "none");
    const auto start = steady::now();
    int depth = 0;
    bool found = false;
    while (element != nullptr && depth < 40) {
      const std::string current = role(element);
      if (current == "AXWebArea") {
        CFTypeRef url = attr(element, kAXURLAttribute);
        std::printf("  web area at depth %d (%.1f ms), AXURL %s\n", depth, ms_since(start), url ? "set" : "none");
        if (url) CFRelease(url);
        found = true;
        break;
      }
      if (current == "AXWindow" || current == "AXApplication") {
        break;
      }
      CFTypeRef parent = attr(element, kAXParentAttribute);
      CFRelease(element);
      element = static_cast<AXUIElementRef>(parent);
      ++depth;
    }
    if (!found) {
      std::printf("  no web area above the focus (depth %d, %.1f ms)\n", depth, ms_since(start));
    }
    if (element) CFRelease(element);
    CFRelease(focused);
  }
  if (window) CFRelease(window);
  CFRelease(app);
  return 0;
}

}  // namespace

auto keynav_menu_spike(const std::vector<std::string> &args) -> int {
  [NSApplication sharedApplication];
  [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
  if (args.empty()) {
    return 1;
  }
  const auto &sub = args[0];
  const auto number = [&](std::size_t index, double fallback) {
    return args.size() > index ? std::atof(args[index].c_str()) : fallback;
  };
  if (sub == "bar" && args.size() > 1) {
    return cmd_bar(args[1]);
  }
  if (sub == "open" && args.size() > 2) {
    return cmd_open(args[1], std::atoi(args[2].c_str()), static_cast<float>(number(3, 250) / 1000.0));
  }
  if (sub == "layers") {
    return cmd_layers();
  }
  if (sub == "extras") {
    return cmd_extras();
  }
  if (sub == "status" && args.size() > 2) {
    return cmd_status(std::atoi(args[1].c_str()), std::atoi(args[2].c_str()),
                      static_cast<float>(number(3, 250) / 1000.0));
  }
  if (sub == "context" && args.size() > 1) {
    return cmd_context(args[1]);
  }
  if (sub == "url" && args.size() > 1) {
    return cmd_url(args[1]);
  }
  return 1;
}
