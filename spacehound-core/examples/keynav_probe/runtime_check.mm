// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0
//
// `runtime` subcommand: runs the real SpaceHound runtime with keyboard
// navigation enabled from a scratch settings file, posts synthetic keys at
// the HID level, and checks which ones reach the session (i.e. were not
// swallowed) with a listen-only session tap. A `fixture` probe process in
// front supplies a text field and a table to move focus between.
//
//   open -n KeyNavProbe.app --args fixture 60          # a window to type into, in front
//   examples/keynav_probe/run.sh runtime /path/to/scratch/settings.json FIXTURE_PID [--spotlight]
//
// Every other hotkey is disabled in the scratch file, so a SpaceHound that is
// already running does not see double actions.

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>

#include <atomic>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <fstream>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <unistd.h>

#include <spacehound/daemon.hpp>

#include <dlfcn.h>

#include "../../lib/internal/keynav_hinter.hpp"

// 200 rows, so the fixture's table can scroll.
@interface KNRows : NSObject <NSTableViewDataSource>
@end

@implementation KNRows
- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
  return 200;
}
- (id)tableView:(NSTableView *)tableView objectValueForTableColumn:(NSTableColumn *)column row:(NSInteger)row {
  return [NSString stringWithFormat:@"Row %ld", static_cast<long>(row)];
}
@end

// The fixture's button counts its presses in its title.
@interface KNCounter : NSObject
@property(nonatomic) int presses;
- (void)pressed:(NSButton *)sender;
@end

@implementation KNCounter
- (void)pressed:(NSButton *)sender {
  self.presses += 1;
  sender.title = [NSString stringWithFormat:@"Pressed %d", self.presses];
}
@end

// Menu items and the pop-up button report what was chosen in the window's
// title, which the checks read through AX.
@interface KNMenuTarget : NSObject
@property(nonatomic, weak) NSWindow *window;
- (void)chose:(id)sender;
@end

@implementation KNMenuTarget
- (void)chose:(id)sender {
  NSString *title = [sender isKindOfClass:[NSPopUpButton class]] ? [sender titleOfSelectedItem] : [sender title];
  self.window.title = [@"KN fixture: " stringByAppendingString:title];
}
@end

namespace {

constexpr int64_t probe_mark = 0x4B4E52554E54494DLL;  // "KNRUNTIM"

struct arrivals final {
  std::mutex mutex;
  std::vector<std::pair<CGKeyCode, bool>> events;  // (key code, down)
};

arrivals g_arrivals;

auto session_tap(CGEventTapProxy, CGEventType type, CGEventRef event, void *) -> CGEventRef {
  if ((type == kCGEventKeyDown || type == kCGEventKeyUp) &&
      CGEventGetIntegerValueField(event, kCGEventSourceUserData) == probe_mark) {
    const std::lock_guard lock{g_arrivals.mutex};
    g_arrivals.events.emplace_back(
        static_cast<CGKeyCode>(CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode)),
        type == kCGEventKeyDown);
  }
  return event;
}

void pump(double seconds) {
  const auto until = [NSDate dateWithTimeIntervalSinceNow:seconds];
  while ([until timeIntervalSinceNow] > 0) {
    @autoreleasepool {
      NSEvent *event = [NSApp nextEventMatchingMask:NSEventMaskAny
                                          untilDate:[NSDate dateWithTimeIntervalSinceNow:0.01]
                                             inMode:NSDefaultRunLoopMode
                                            dequeue:YES];
      if (event != nil) {
        [NSApp sendEvent:event];
      }
    }
  }
}

struct key_result final {
  bool down_arrived = false;
  bool up_arrived = false;
};

CGEventSourceRef g_source = nullptr;

void post(CGKeyCode code, bool down, CGEventFlags flags, char16_t typed, bool autorepeat = false) {
  CGEventRef event = CGEventCreateKeyboardEvent(g_source, code, down);
  CGEventSetFlags(event, flags);
  // A synthetic event's characters are fixed when it is created; say what
  // the key types with these modifiers, as a real keyboard event would.
  if (typed != 0) {
    const UniChar character = typed;
    CGEventKeyboardSetUnicodeString(event, 1, &character);
  }
  if (autorepeat) {
    CGEventSetIntegerValueField(event, kCGKeyboardEventAutorepeat, 1);
  }
  CGEventPost(kCGHIDEventTap, event);
  CFRelease(event);
}

// Modifier keys go down and up with flags-changed events, as on a real
// keyboard; without them the window server keeps the modifier set.
void post_modifiers(CGEventFlags flags, bool down) {
  struct modifier final {
    CGEventFlags flag;
    CGKeyCode code;
  };
  static constexpr modifier modifiers[] = {
      {kCGEventFlagMaskCommand, kVK_Command},
      {kCGEventFlagMaskControl, kVK_Control},
      {kCGEventFlagMaskAlternate, kVK_Option},
      {kCGEventFlagMaskShift, kVK_Shift},
  };
  for (const auto &item : modifiers) {
    if ((flags & item.flag) == 0) {
      continue;
    }
    CGEventRef event = CGEventCreateKeyboardEvent(g_source, item.code, down);
    CGEventSetType(event, kCGEventFlagsChanged);
    CGEventSetFlags(event, down ? flags : 0);
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
  }
}

auto press(CGKeyCode code, CGEventFlags flags = 0, char16_t typed = 0, int repeats = 0) -> key_result {
  {
    const std::lock_guard lock{g_arrivals.mutex};
    g_arrivals.events.clear();
  }
  post_modifiers(flags, true);
  post(code, true, flags, typed);
  for (int i = 0; i < repeats; ++i) {
    pump(0.03);
    post(code, true, flags, typed, true);
  }
  pump(0.05);
  post(code, false, flags, typed);
  post_modifiers(flags, false);
  pump(0.2);
  key_result result;
  const std::lock_guard lock{g_arrivals.mutex};
  for (const auto &[event_code, down] : g_arrivals.events) {
    if (event_code == code) {
      (down ? result.down_arrived : result.up_arrived) = true;
    }
  }
  return result;
}

int g_failures = 0;

// Hotkeys swallow their key-down only, as they always have.
void expect_hotkey(const char *name, key_result result) {
  const bool ok = !result.down_arrived;
  if (!ok) {
    ++g_failures;
  }
  std::printf("  %-4s %-58s down=%s\n", ok ? "ok" : "FAIL", name,
              result.down_arrived ? "passed" : "swallowed");
  std::fflush(stdout);
}

void expect(const char *name, key_result result, bool should_pass) {
  const bool passed = result.down_arrived && result.up_arrived;
  const bool swallowed = !result.down_arrived && !result.up_arrived;
  const bool ok = should_pass ? passed : swallowed;
  if (!ok) {
    ++g_failures;
  }
  std::printf("  %-4s %-58s down=%s up=%s\n", ok ? "ok" : "FAIL", name,
              result.down_arrived ? "passed" : "swallowed", result.up_arrived ? "passed" : "swallowed");
  std::fflush(stdout);
}

auto write_settings(const std::string &path, const std::string &app_rules) -> bool {
  static const char *const disabled[] = {
      "switch_space_left", "switch_space_right", "switch_space_1", "switch_space_2",
      "switch_space_3", "switch_space_4", "switch_space_5", "switch_space_6",
      "switch_space_7", "switch_space_8", "switch_space_9", "switch_space_10",
      "switch_display_left", "switch_display_right", "switch_display_1", "switch_display_2",
      "switch_display_3", "switch_display_4", "switch_display_5", "switch_display_6",
      "switch_display_7", "switch_display_8", "switch_display_9", "switch_display_10",
      "window_focus_next", "window_focus_prev", "mission_control_toggle", "expose_toggle",
  };
  std::ofstream file{path};
  file << "{\n  \"version\": \"1.0\",\n  \"workspaceWrap\": false,\n  \"displayWrap\": false,\n"
          "  \"trayScroll\": false,\n  \"trayScrollInverted\": false,\n  \"fastSwipe\": false,\n"
          "  \"hotkeys\": {\n";
  for (const char *id : disabled) {
    file << "    \"" << id << "\": null,\n";
  }
  file << "    \"keynav_leave_insert\": {\"key\": \"]\", \"modifiers\": [\"option\"], \"enabled\": true},\n"
          "    \"keynav_scroll_down\": {\"key\": \"j\", \"modifiers\": [\"option\"], \"enabled\": true},\n"
          "    \"keynav_scroll_up\": {\"key\": \"k\", \"modifiers\": [\"option\"], \"enabled\": true},\n"
          "    \"keynav_hints\": {\"key\": \"o\", \"modifiers\": [\"option\"], \"enabled\": true},\n"
          "    \"keynav_hints_new_tab\": {\"key\": \"o\", \"modifiers\": [\"option\", \"shift\"], \"enabled\": true}\n"
          "  },\n"
          "  \"keyboardNavigation\": {\"enabled\": true, \"appRules\": ["
       << app_rules << "]}\n}\n";
  return file.good();
}

void check(const char *name, bool ok, const std::string &detail) {
  if (!ok) {
    ++g_failures;
  }
  std::printf("  %-4s %-58s %s\n", ok ? "ok" : "FAIL", name, detail.c_str());
  std::fflush(stdout);
}

auto copy_frame(AXUIElementRef element) -> CGRect {
  CFTypeRef position = nullptr;
  CFTypeRef size = nullptr;
  CGRect frame = CGRectNull;
  if (AXUIElementCopyAttributeValue(element, kAXPositionAttribute, &position) == kAXErrorSuccess &&
      AXUIElementCopyAttributeValue(element, kAXSizeAttribute, &size) == kAXErrorSuccess) {
    frame = CGRectZero;
    AXValueGetValue(static_cast<AXValueRef>(position), kAXValueTypeCGPoint, &frame.origin);
    AXValueGetValue(static_cast<AXValueRef>(size), kAXValueTypeCGSize, &frame.size);
  }
  if (position) CFRelease(position);
  if (size) CFRelease(size);
  return frame;
}

// How far a table is scrolled, in pixels from the top, and how far it can go.
struct scroll_offset final {
  double offset = -1.0;
  double max = -1.0;
};

auto read_offset(AXUIElementRef table) -> scroll_offset {
  CFTypeRef parent = nullptr;
  if (AXUIElementCopyAttributeValue(table, kAXParentAttribute, &parent) != kAXErrorSuccess) {
    return {};
  }
  const CGRect area = copy_frame(static_cast<AXUIElementRef>(parent));
  CFRelease(parent);
  const CGRect content = copy_frame(table);
  if (CGRectIsNull(area) || CGRectIsNull(content)) {
    return {};
  }
  return {.offset = area.origin.y - content.origin.y, .max = content.size.height - area.size.height};
}

// The vertical scroll bar of the scroll area around a table, if any.
auto vertical_scroll_bar(AXUIElementRef table) -> AXUIElementRef {
  CFTypeRef parent = nullptr;
  if (AXUIElementCopyAttributeValue(table, kAXParentAttribute, &parent) != kAXErrorSuccess) {
    return nullptr;
  }
  CFTypeRef bar = nullptr;
  AXUIElementCopyAttributeValue(static_cast<AXUIElementRef>(parent), kAXVerticalScrollBarAttribute, &bar);
  CFRelease(parent);
  return static_cast<AXUIElementRef>(bar);
}

auto describe(double before, double after) -> std::string {
  char text[64];
  std::snprintf(text, sizeof text, "%.0f -> %.0f px", before, after);
  return text;
}

// --- link hints: a presenter that records what the runtime would draw -----

struct hint_record final {
  std::mutex mutex;
  std::vector<spacehound::daemon::hint_view> views;
  int shows = 0;
  int hides = 0;
  int messages = 0;
  std::string typed;
};

hint_record g_hints;

auto recording_presenter() -> spacehound::daemon::hint_presenter {
  spacehound::daemon::hint_presenter presenter;
  presenter.show_hints = [](const spacehound::daemon::hint_view *views, std::size_t count, void *) {
    const std::lock_guard lock{g_hints.mutex};
    g_hints.views.assign(views, views + count);
    ++g_hints.shows;
    g_hints.typed.clear();
  };
  presenter.filter_hints = [](const char *typed, void *) {
    const std::lock_guard lock{g_hints.mutex};
    g_hints.typed = typed;
  };
  presenter.hide_hints = [](void *) {
    const std::lock_guard lock{g_hints.mutex};
    ++g_hints.hides;
  };
  presenter.show_message = [](const char *, double, double, double, double, void *) {
    const std::lock_guard lock{g_hints.mutex};
    ++g_hints.messages;
  };
  return presenter;
}

struct hint_counts final {
  int shows = 0;
  int hides = 0;
  int messages = 0;
  std::size_t labels = 0;
};

auto hint_counts_now() -> hint_counts {
  const std::lock_guard lock{g_hints.mutex};
  return {g_hints.shows, g_hints.hides, g_hints.messages, g_hints.views.size()};
}

// The label drawn on the target whose frame contains `frame`'s centre (the
// smallest such target).
auto label_for(CGRect frame) -> std::string {
  const CGPoint center = CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame));
  const std::lock_guard lock{g_hints.mutex};
  std::string best;
  double best_area = 0;
  for (const auto &view : g_hints.views) {
    const CGRect rect = CGRectMake(view.x, view.y, view.width, view.height);
    if (CGRectContainsPoint(rect, center) && (best.empty() || view.width * view.height < best_area)) {
      best = view.label;
      best_area = view.width * view.height;
    }
  }
  return best;
}

auto key_code_for(char character) -> CGKeyCode {
  switch (character) {
    case 'a': return kVK_ANSI_A;
    case 's': return kVK_ANSI_S;
    case 'd': return kVK_ANSI_D;
    case 'f': return kVK_ANSI_F;
    case 'g': return kVK_ANSI_G;
    case 'h': return kVK_ANSI_H;
    case 'j': return kVK_ANSI_J;
    case 'k': return kVK_ANSI_K;
    case 'l': return kVK_ANSI_L;
    case 'e': return kVK_ANSI_E;
    case 'w': return kVK_ANSI_W;
    case 'c': return kVK_ANSI_C;
    case 'm': return kVK_ANSI_M;
    case 'p': return kVK_ANSI_P;
    case 'x': return kVK_ANSI_X;
    default: return kVK_ANSI_Q;
  }
}

// Presses `code` and waits for the hints to show; returns how long that took
// (ms), or -1 if nothing showed.
auto show_hints(CGKeyCode code = kVK_ANSI_O, CGEventFlags flags = 0, char16_t typed = 0) -> double {
  const int before = hint_counts_now().shows + hint_counts_now().messages;
  const auto start = std::chrono::steady_clock::now();
  post_modifiers(flags, true);
  post(code, true, flags, typed);
  post(code, false, flags, typed);
  post_modifiers(flags, false);
  for (int i = 0; i < 300; ++i) {
    pump(0.01);
    const auto now = hint_counts_now();
    if (now.shows + now.messages > before) {
      return std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start).count();
    }
  }
  return -1;
}

void type_label(const std::string &label) {
  for (const char character : label) {
    press(key_code_for(character));
  }
}

// Waits until the labels have been shown more than `before` times.
auto wait_for_shows(int before, double seconds) -> bool {
  for (int i = 0; i < static_cast<int>(seconds * 100); ++i) {
    if (hint_counts_now().shows > before) {
      return true;
    }
    pump(0.01);
  }
  return false;
}

// --- the fixture: a separate process, so focus reads cross processes as
// they do in real use (AX calls on our own elements would run in-process).

auto find_by_identifier(AXUIElementRef root, NSString *identifier, int depth = 0) -> AXUIElementRef {
  CFTypeRef value = nullptr;
  if (AXUIElementCopyAttributeValue(root, kAXIdentifierAttribute, &value) == kAXErrorSuccess) {
    const bool match = [(__bridge NSString *)value isEqualToString:identifier];
    CFRelease(value);
    if (match) {
      return static_cast<AXUIElementRef>(CFRetain(root));
    }
  }
  if (depth > 8) {
    return nullptr;
  }
  CFTypeRef children = nullptr;
  if (AXUIElementCopyAttributeValue(root, kAXChildrenAttribute, &children) != kAXErrorSuccess) {
    return nullptr;
  }
  AXUIElementRef found = nullptr;
  for (id child in (__bridge NSArray *)children) {
    found = find_by_identifier((__bridge AXUIElementRef)child, identifier, depth + 1);
    if (found != nullptr) {
      break;
    }
  }
  CFRelease(children);
  return found;
}

auto focused_identifier(AXUIElementRef app) -> std::string {
  CFTypeRef focused = nullptr;
  if (AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute, &focused) != kAXErrorSuccess) {
    return "?";
  }
  CFTypeRef value = nullptr;
  std::string result = "?";
  if (AXUIElementCopyAttributeValue(static_cast<AXUIElementRef>(focused), kAXIdentifierAttribute, &value) ==
      kAXErrorSuccess) {
    result = [(__bridge NSString *)value UTF8String] ?: "?";
    CFRelease(value);
  } else if (AXUIElementCopyAttributeValue(static_cast<AXUIElementRef>(focused), kAXRoleAttribute,
                                           &value) == kAXErrorSuccess) {
    result = [(__bridge NSString *)value UTF8String] ?: "?";
    CFRelease(value);
  }
  CFRelease(focused);
  return result;
}

// --- menus -----------------------------------------------------------------

auto string_attribute(AXUIElementRef element, CFStringRef name) -> std::string {
  CFTypeRef value = nullptr;
  std::string result;
  if (element != nullptr && AXUIElementCopyAttributeValue(element, name, &value) == kAXErrorSuccess) {
    if (CFGetTypeID(value) == CFStringGetTypeID()) {
      result = [(__bridge NSString *)value UTF8String] ?: "";
    }
    CFRelease(value);
  }
  return result;
}

auto window_title(AXUIElementRef app) -> std::string {
  CFTypeRef window = nullptr;
  if (AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &window) != kAXErrorSuccess) {
    return "";
  }
  auto result = string_attribute(static_cast<AXUIElementRef>(window), kAXTitleAttribute);
  CFRelease(window);
  return result;
}

// The child of `parent` (under `attribute`) titled `title`; retained.
auto child_titled(AXUIElementRef parent, CFStringRef attribute, NSString *title) -> AXUIElementRef {
  CFTypeRef children = nullptr;
  if (parent == nullptr || AXUIElementCopyAttributeValue(parent, attribute, &children) != kAXErrorSuccess) {
    return nullptr;
  }
  AXUIElementRef found = nullptr;
  for (id child in (__bridge NSArray *)children) {
    if (string_attribute((__bridge AXUIElementRef)child, kAXTitleAttribute) == title.UTF8String) {
      found = static_cast<AXUIElementRef>(CFRetain((__bridge CFTypeRef)child));
      break;
    }
  }
  CFRelease(children);
  return found;
}

auto menu_bar_item(AXUIElementRef app, NSString *title) -> AXUIElementRef {
  CFTypeRef bar = nullptr;
  if (AXUIElementCopyAttributeValue(app, kAXMenuBarAttribute, &bar) != kAXErrorSuccess) {
    return nullptr;
  }
  AXUIElementRef found = child_titled(static_cast<AXUIElementRef>(bar), kAXChildrenAttribute, title);
  CFRelease(bar);
  return found;
}

// An item of the menu that `owner` (a menu bar item, menu item with a
// submenu, pop-up button or status item) shows; retained.
auto menu_item(AXUIElementRef owner, NSString *title) -> AXUIElementRef {
  CFTypeRef children = nullptr;
  if (owner == nullptr || AXUIElementCopyAttributeValue(owner, kAXChildrenAttribute, &children) != kAXErrorSuccess) {
    return nullptr;
  }
  AXUIElementRef found = nullptr;
  for (id child in (__bridge NSArray *)children) {
    if (string_attribute((__bridge AXUIElementRef)child, kAXRoleAttribute) == "AXMenu") {
      found = child_titled((__bridge AXUIElementRef)child, kAXChildrenAttribute, title);
      break;
    }
  }
  CFRelease(children);
  return found;
}

auto status_item_of(AXUIElementRef app) -> AXUIElementRef {
  CFTypeRef extras = nullptr;
  if (AXUIElementCopyAttributeValue(app, CFSTR("AXExtrasMenuBar"), &extras) != kAXErrorSuccess) {
    return nullptr;
  }
  CFTypeRef children = nullptr;
  AXUIElementRef found = nullptr;
  if (AXUIElementCopyAttributeValue(static_cast<AXUIElementRef>(extras), kAXChildrenAttribute, &children) ==
          kAXErrorSuccess &&
      CFArrayGetCount(static_cast<CFArrayRef>(children)) > 0) {
    found = static_cast<AXUIElementRef>(CFRetain(CFArrayGetValueAtIndex(static_cast<CFArrayRef>(children), 0)));
  }
  if (children) CFRelease(children);
  CFRelease(extras);
  return found;
}

auto menu_open() -> bool {
  CFArrayRef windows = CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID);
  bool open = false;
  for (NSDictionary *info in (__bridge NSArray *)windows) {
    if ([info[(__bridge NSString *)kCGWindowLayer] intValue] == kCGPopUpMenuWindowLevel) {
      open = true;
    }
  }
  if (windows) CFRelease(windows);
  return open;
}

auto value_length(AXUIElementRef element) -> long {
  CFTypeRef value = nullptr;
  if (AXUIElementCopyAttributeValue(element, kAXValueAttribute, &value) != kAXErrorSuccess) {
    return -1;
  }
  const long length = CFGetTypeID(value) == CFStringGetTypeID() ? CFStringGetLength((CFStringRef)value) : -1;
  CFRelease(value);
  return length;
}

}  // namespace

auto pointer_now() -> CGPoint {
  CGEventRef event = CGEventCreate(nullptr);
  const CGPoint point = CGEventGetLocation(event);
  CFRelease(event);
  return point;
}

void move_pointer(CGPoint point) {
  CGWarpMouseCursorPosition(point);
  CGAssociateMouseAndMouseCursorPosition(true);
  pump(0.15);
}

auto pointer_at(CGPoint point) -> bool {
  const CGPoint now = pointer_now();
  return std::fabs(now.x - point.x) <= 1.5 && std::fabs(now.y - point.y) <= 1.5;
}

auto describe_point(CGPoint point) -> std::string {
  const CGPoint now = pointer_now();
  return "pointer " + std::to_string(static_cast<int>(now.x)) + "," + std::to_string(static_cast<int>(now.y)) +
         " (expected " + std::to_string(static_cast<int>(point.x)) + "," + std::to_string(static_cast<int>(point.y)) +
         ")";
}

// The frame of the app's focused window.
auto focused_window_frame(pid_t pid) -> CGRect {
  CGRect frame = CGRectNull;
  AXUIElementRef app = AXUIElementCreateApplication(pid);
  CFTypeRef window = nullptr;
  if (AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &window) == kAXErrorSuccess) {
    frame = copy_frame(static_cast<AXUIElementRef>(window));
    CFRelease(window);
  }
  CFRelease(app);
  return frame;
}

// A point on the main display outside `frame`, or null if there is no room.
auto point_outside(CGRect frame) -> CGPoint {
  const CGRect screen = CGDisplayBounds(CGMainDisplayID());
  if (CGRectGetMaxX(frame) + 80 < CGRectGetMaxX(screen)) {
    return CGPointMake(CGRectGetMaxX(frame) + 60, CGRectGetMidY(frame));
  }
  if (CGRectGetMinX(frame) - 80 > CGRectGetMinX(screen)) {
    return CGPointMake(CGRectGetMinX(frame) - 60, CGRectGetMidY(frame));
  }
  if (CGRectGetMaxY(frame) + 80 < CGRectGetMaxY(screen)) {
    return CGPointMake(CGRectGetMidX(frame), CGRectGetMaxY(frame) + 60);
  }
  if (CGRectGetMinY(frame) >= 20) {
    return CGPointMake(CGRectGetMidX(frame), 4);  // the menu bar, above a window that fills the screen
  }
  return CGPointMake(-1, -1);
}

auto keynav_fixture_window(double seconds) -> int {
  [NSApplication sharedApplication];
  [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
  [NSApp finishLaunching];
  NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(300, 300, 360, 300)
                                                 styleMask:NSWindowStyleMaskTitled
                                                   backing:NSBackingStoreBuffered
                                                     defer:NO];
  window.title = @"KN fixture";
  NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(10, 225, 340, 24)];
  field.identifier = @"kn-field";
  static KNCounter *counter = [[KNCounter alloc] init];
  NSButton *button = [NSButton buttonWithTitle:@"Press me" target:counter action:@selector(pressed:)];
  button.frame = NSMakeRect(10, 185, 150, 30);
  button.identifier = @"kn-button";
  button.toolTip = @"A tooltip (its window's level is checked against menus)";
  [window.contentView addSubview:button];
  NSButton *check = [NSButton checkboxWithTitle:@"Check" target:nil action:nil];
  check.frame = NSMakeRect(185, 190, 150, 20);
  check.identifier = @"kn-check";
  [window.contentView addSubview:check];
  [window.contentView addSubview:field];
  // Two tables: one without a scroller (gg/G must scroll by events) and one
  // with a scroller whose value can be set.
  static KNRows *rows = [[KNRows alloc] init];
  NSTableView *table = nil;
  for (int index = 0; index < 2; ++index) {
    NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(10 + index * 175, 10, 165, 160)];
    scroll.hasVerticalScroller = index == 1;
    NSTableView *view = [[NSTableView alloc] initWithFrame:scroll.bounds];
    view.identifier = index == 0 ? @"kn-table" : @"kn-table-bar";
    [view addTableColumn:[[NSTableColumn alloc] initWithIdentifier:@"c"]];
    view.dataSource = rows;
    scroll.documentView = view;
    [window.contentView addSubview:scroll];
    if (index == 0) {
      table = view;
    }
  }
  // Menus: an Actions menu (with a disabled item, a separator and a
  // submenu), a pop-up button, and a status item with a menu.
  static KNMenuTarget *chooser = [[KNMenuTarget alloc] init];
  chooser.window = window;
  auto item = [](NSString *title) {
    NSMenuItem *entry = [[NSMenuItem alloc] initWithTitle:title action:@selector(chose:) keyEquivalent:@""];
    entry.target = chooser;
    return entry;
  };
  NSMenu *main = [[NSMenu alloc] init];
  NSMenuItem *app_item = [[NSMenuItem alloc] init];
  app_item.submenu = [[NSMenu alloc] initWithTitle:@"KN"];
  [main addItem:app_item];
  NSMenuItem *actions_item = [[NSMenuItem alloc] initWithTitle:@"Actions" action:nil keyEquivalent:@""];
  NSMenu *actions = [[NSMenu alloc] initWithTitle:@"Actions"];
  actions.autoenablesItems = NO;
  [actions addItem:item(@"First")];
  [actions addItem:item(@"Second")];
  NSMenuItem *off = item(@"Off");
  off.enabled = NO;
  [actions addItem:off];
  [actions addItem:[NSMenuItem separatorItem]];
  NSMenuItem *more = [[NSMenuItem alloc] initWithTitle:@"More" action:nil keyEquivalent:@""];
  more.submenu = [[NSMenu alloc] initWithTitle:@"More"];
  [more.submenu addItem:item(@"Deep")];
  [more.submenu addItem:item(@"Deeper")];
  [actions addItem:more];
  actions_item.submenu = actions;
  [main addItem:actions_item];
  NSApp.mainMenu = main;

  NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(10, 262, 150, 26) pullsDown:NO];
  [popup addItemsWithTitles:@[ @"One", @"Two", @"Three" ]];
  popup.target = chooser;
  popup.action = @selector(chose:);
  popup.identifier = @"kn-popup";
  [window.contentView addSubview:popup];

  static NSStatusItem *status = [NSStatusBar.systemStatusBar statusItemWithLength:NSVariableStatusItemLength];
  status.button.title = @"KN";
  NSMenu *status_menu = [[NSMenu alloc] initWithTitle:@"Status"];
  [status_menu addItem:item(@"Status one")];
  [status_menu addItem:item(@"Status two")];
  status.menu = status_menu;

  [window makeKeyAndOrderFront:nil];
  [window makeFirstResponder:table];
  [NSApp activateIgnoringOtherApps:YES];
  std::printf("fixture pid=%d\n", getpid());
  if (getenv("KN_LOG_SCROLLS") != nullptr) {
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskScrollWheel
                                          handler:^NSEvent *(NSEvent *event) {
                                            const NSPoint at = event.locationInWindow;
                                            std::printf("scroll received: window=%ld at=%.0f,%.0f dy=%.1f phase=%lu\n",
                                                        static_cast<long>(event.windowNumber), at.x, at.y,
                                                        event.scrollingDeltaY, static_cast<unsigned long>(event.phase));
                                            if (event.windowNumber != 0 && getenv("KN_DUMP") != nullptr) {
                                              CGEventRef cg = event.CGEvent;
                                              const CGPoint where = CGEventGetLocation(cg);
                                              std::printf("  location %.1f,%.1f\n", where.x, where.y);
                                              for (int field = 0; field < 256; ++field) {
                                                const double value = CGEventGetDoubleValueField(
                                                    cg, static_cast<CGEventField>(field));
                                                const auto whole = CGEventGetIntegerValueField(
                                                    cg, static_cast<CGEventField>(field));
                                                if (value != 0.0 || whole != 0) {
                                                  std::printf("  f%d d=%.3f i=%lld\n", field, value,
                                                              static_cast<long long>(whole));
                                                }
                                              }
                                            }
                                            if (event.windowNumber != 0) {
                                              CGEventRef cg = event.CGEvent;
                                              for (int field = 0; field < 256; ++field) {
                                                const auto value = CGEventGetIntegerValueField(
                                                    cg, static_cast<CGEventField>(field));
                                                if (value == event.windowNumber) {
                                                  std::printf("  field %d = window\n", field);
                                                }
                                              }
                                            }
                                            std::fflush(stdout);
                                            return event;
                                          }];
  }
  std::fflush(stdout);
  pump(seconds);
  return 0;
}

// The app the runtime last reported in insert mode (0: none).
std::atomic<int> g_insert_pid{-1};

void record_insert(int pid, void *) {
  g_insert_pid.store(pid);
}

void expect_insert_report(const char *name, int pid) {
  const bool ok = g_insert_pid.load() == pid;
  if (!ok) {
    ++g_failures;
  }
  std::printf("  %-4s %-58s pid=%d\n", ok ? "ok" : "FAIL", name, g_insert_pid.load());
  std::fflush(stdout);
}

auto keynav_runtime_check(const std::string &settings_path, pid_t fixture_pid, bool spotlight) -> int {
  // Whatever happens, never leave a tap that swallows keys behind.
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 200 * NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{
    std::printf("watchdog: giving up\n");
    std::fflush(stdout);
    _exit(3);
  });

  [NSApplication sharedApplication];
  [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
  [NSApp finishLaunching];

  AXUIElementRef app = AXUIElementCreateApplication(fixture_pid);
  AXUIElementRef field = find_by_identifier(app, @"kn-field");
  AXUIElementRef table = find_by_identifier(app, @"kn-table");
  if (field == nullptr || table == nullptr) {
    std::printf("fixture elements not found (pid=%d)\n", fixture_pid);
    return 1;
  }

  if (!write_settings(settings_path, "")) {
    std::printf("cannot write %s\n", settings_path.c_str());
    return 1;
  }
  spacehound::daemon::runtime runtime;
  if (auto started = runtime.start({.settings_path_override = settings_path,
                                     .observer = {.keyboard_navigation_insert_changed = record_insert},
                                     .hint_presenter = recording_presenter()});
      !started) {
    std::printf("runtime start failed: %s\n", started.error().message.c_str());
    return 1;
  }

  g_source = CGEventSourceCreate(kCGEventSourceStatePrivate);
  CGEventSourceSetUserData(g_source, probe_mark);
  CFMachPortRef tap = CGEventTapCreate(kCGSessionEventTap, kCGTailAppendEventTap,
                                       kCGEventTapOptionListenOnly,
                                       CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp),
                                       session_tap, nullptr);
  if (tap == nullptr) {
    std::printf("session tap unavailable\n");
    return 1;
  }
  CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(nullptr, tap, 0);
  CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
  CGEventTapEnable(tap, true);
  pump(0.5);

  auto focus = [&](AXUIElementRef element) {
    AXUIElementSetAttributeValue(element, kAXFocusedAttribute, kCFBooleanTrue);
    pump(0.15);
  };

  std::printf("== runtime (front=%s)\n",
              NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier.UTF8String ?: "?");

  focus(table);
  expect("table: j scrolls (swallowed)", press(kVK_ANSI_J), false);
  expect("table: held j with autorepeat (all swallowed)", press(kVK_ANSI_J, 0, 0, 3), false);
  expect("table: x unbound (passes)", press(kVK_ANSI_X), true);
  expect("table: cmd-j (passes)", press(kVK_ANSI_J, kCGEventFlagMaskCommand), true);
  expect("table: ctrl-j (passes)", press(kVK_ANSI_J, kCGEventFlagMaskControl), true);
  expect("table: g (pending, swallowed)", press(kVK_ANSI_G), false);
  expect("table: g again = gg (swallowed)", press(kVK_ANSI_G), false);
  expect("table: g (pending)", press(kVK_ANSI_G), false);
  expect("table: then x breaks the prefix (passes)", press(kVK_ANSI_X), true);
  expect("table: shift-g = G (swallowed)", press(kVK_ANSI_G, kCGEventFlagMaskShift, u'G'), false);

  focus(field);
  AXUIElementSetAttributeValue(field, kAXValueAttribute, CFSTR(""));
  expect("field: j types (passes)", press(kVK_ANSI_J), true);
  expect("field: o types (passes)", press(kVK_ANSI_O), true);
  pump(0.1);
  std::printf("       field now holds %ld characters\n", value_length(field));

  focus(table);
  expect("table: i enters insert (swallowed)", press(kVK_ANSI_I), false);
  expect_insert_report("insert: reported for the fixture", fixture_pid);
  expect("insert: j passes", press(kVK_ANSI_J), true);
  expect("insert: esc passes", press(kVK_Escape), true);
  expect_insert_report("insert: esc keeps insert mode", fixture_pid);
  expect_hotkey("insert: option-] leaves insert (hotkey)", press(kVK_ANSI_RightBracket, kCGEventFlagMaskAlternate));
  expect_insert_report("insert: end reported", 0);
  expect("normal again: j (swallowed)", press(kVK_ANSI_J), false);
  expect("normal: esc (passes)", press(kVK_Escape), true);


  focus(field);
  expect_hotkey("field: option-] leaves the field (hotkey)", press(kVK_ANSI_RightBracket, kCGEventFlagMaskAlternate));
  pump(0.4);
  const auto now_focused = focused_identifier(app);
  const bool left = now_focused == "kn-table";
  if (!left) {
    ++g_failures;
  }
  std::printf("  %-4s %-58s focused=%s\n", left ? "ok" : "FAIL", "field: focus moved to the table",
              now_focused.c_str());
  expect("after leaving: j (swallowed)", press(kVK_ANSI_J), false);

  // Scrolling: measured by how far the table's content has moved.
  auto offset = [](AXUIElementRef target) { return read_offset(target).offset; };
  auto settle = [] { pump(0.4); };  // the ease-out takes ~100 ms
  auto to_top = [&](AXUIElementRef target) {
    focus(target);
    press(kVK_ANSI_G);
    press(kVK_ANSI_G);
    settle();
  };
  focus(table);
  const double max = read_offset(table).max;
  std::printf("       table scrolls %.0f px\n", max);
  to_top(table);
  const double top = offset(table);  // below the header, not 0
  // AppKit lands a phased gesture a few pixels past its total.
  constexpr double slack = 5;
  double before = offset(table);
  expect("scroll: j (swallowed)", press(kVK_ANSI_J), false);
  settle();
  const double after_j = offset(table);
  check("scroll: j moved down 60 px", std::abs(after_j - before - 60) <= slack, describe(before, after_j));
  expect("scroll: k (swallowed)", press(kVK_ANSI_K), false);
  settle();
  check("scroll: k moved back up", std::abs(offset(table) - before) <= slack, describe(after_j, offset(table)));
  before = offset(table);
  expect("scroll: held j, 10 autorepeats (swallowed)", press(kVK_ANSI_J, 0, 0, 10), false);
  settle();
  const double after_hold = offset(table);
  check("scroll: holding j scrolls continuously", after_hold - before > 150, describe(before, after_hold));
  expect("scroll: d (swallowed)", press(kVK_ANSI_D), false);
  settle();
  const double after_d = offset(table);
  check("scroll: d moved half the view (80 px)", std::abs(after_d - after_hold - 80) <= slack,
        describe(after_hold, after_d));
  expect("scroll: u (swallowed)", press(kVK_ANSI_U), false);
  settle();
  check("scroll: u moved back", std::abs(offset(table) - after_hold) <= slack, describe(after_d, offset(table)));
  expect("scroll: G (swallowed)", press(kVK_ANSI_G, kCGEventFlagMaskShift, u'G'), false);
  settle();
  check("scroll: G (no scroller) reached the bottom", std::abs(offset(table) - max) <= 2,
        describe(after_hold, offset(table)));
  press(kVK_ANSI_G);
  press(kVK_ANSI_G);
  settle();
  check("scroll: gg (no scroller) reached the top", std::abs(offset(table) - top) <= 1, describe(max, offset(table)));

  AXUIElementRef table_bar = find_by_identifier(app, @"kn-table-bar");
  AXUIElementRef bar = table_bar ? vertical_scroll_bar(table_bar) : nullptr;
  bool bar_settable = false;
  if (bar != nullptr) {
    Boolean settable = false;
    AXUIElementIsAttributeSettable(bar, kAXValueAttribute, &settable);
    bar_settable = settable;
  }
  check("scroller table: has a settable scroll bar", bar_settable, "");
  if (table_bar != nullptr) {
    focus(table_bar);
    const double bar_top = offset(table_bar);
    expect("scroller table: G (swallowed)", press(kVK_ANSI_G, kCGEventFlagMaskShift, u'G'), false);
    settle();
    const double bar_max = read_offset(table_bar).max;
    check("scroller table: G reached the bottom", std::abs(offset(table_bar) - bar_max) <= 2,
          describe(bar_top, offset(table_bar)));
    press(kVK_ANSI_G);
    press(kVK_ANSI_G);
    settle();
    check("scroller table: gg reached the top", std::abs(offset(table_bar) - bar_top) <= 1,
          describe(bar_max, offset(table_bar)));
  }

  focus(field);
  before = offset(table);
  expect_hotkey("field: option-j scrolls (hotkey)", press(kVK_ANSI_J, kCGEventFlagMaskAlternate));
  settle();
  const double after_option_j = offset(table) + (table_bar ? offset(table_bar) : 0);
  check("field: option-j scrolled a table in the window", after_option_j > before,
        describe(before, after_option_j));
  expect_hotkey("field: option-k scrolls (hotkey)", press(kVK_ANSI_K, kCGEventFlagMaskAlternate));
  settle();
  const double after_option_k = offset(table) + (table_bar ? offset(table_bar) : 0);
  check("field: option-k scrolled back", after_option_k < after_option_j, describe(after_option_j, after_option_k));

  // The pointer: scroll events go where they are located and carry the
  // pointer along, so a scroll aims at the pointer when it is over the
  // target, and otherwise puts the pointer back after.
  {
    const CGPoint saved = pointer_now();
    CFTypeRef area = nullptr;
    AXUIElementCopyAttributeValue(table, kAXParentAttribute, &area);
    const CGRect area_frame = area ? copy_frame(static_cast<AXUIElementRef>(area)) : CGRectNull;
    if (area) CFRelease(area);
    focus(table);
    to_top(table);
    const CGPoint inside = CGPointMake(CGRectGetMinX(area_frame) + 25, CGRectGetMinY(area_frame) + 40);
    move_pointer(inside);
    before = offset(table);
    press(kVK_ANSI_J);
    settle();
    check("pointer: over the table, j scrolls it", offset(table) - before > 30, describe(before, offset(table)));
    check("pointer: and the pointer stays put", pointer_at(inside), describe_point(inside));

    const CGPoint outside = point_outside(focused_window_frame(fixture_pid));
    if (outside.x < 0) {
      std::printf("  skip pointer: no room beside the fixture window\n");
    } else {
      move_pointer(outside);
      before = offset(table);
      press(kVK_ANSI_J);
      pump(0.04);
      check("pointer: elsewhere, mid-scroll the pointer has not moved", pointer_at(outside),
            describe_point(outside));
      settle();
      check("pointer: elsewhere, j still scrolls the table", offset(table) - before > 30,
            describe(before, offset(table)));
      check("pointer: and the pointer is where it was", pointer_at(outside), describe_point(outside));
      before = offset(table);
      press(kVK_ANSI_J, 0, 0, 10);
      settle();
      check("pointer: held j scrolls", offset(table) - before > 150, describe(before, offset(table)));
      check("pointer: and the pointer comes back after", pointer_at(outside), describe_point(outside));
      press(kVK_ANSI_G, kCGEventFlagMaskShift, u'G');
      settle();
      check("pointer: G (burst) leaves it where it was too", pointer_at(outside), describe_point(outside));
      to_top(table);
    }
    move_pointer(saved);
  }

  // Link hints: the recorded labels tell us which to type.
  {
    auto title_of = [](AXUIElementRef element) {
      CFTypeRef value = nullptr;
      std::string title;
      if (AXUIElementCopyAttributeValue(element, kAXTitleAttribute, &value) == kAXErrorSuccess) {
        title = [(__bridge NSString *)value UTF8String] ?: "";
        CFRelease(value);
      }
      return title;
    };
    auto is_selected = [](AXUIElementRef element) {
      CFTypeRef value = nullptr;
      bool selected = false;
      if (AXUIElementCopyAttributeValue(element, kAXSelectedAttribute, &value) == kAXErrorSuccess) {
        selected = value == kCFBooleanTrue;
        CFRelease(value);
      }
      return selected;
    };
    AXUIElementRef button = find_by_identifier(app, @"kn-button");
    AXUIElementRef checkbox = find_by_identifier(app, @"kn-check");
    focus(table);
    const double shown_ms = show_hints();
    const auto counts = hint_counts_now();
    check("hints: f shows labels", shown_ms >= 0 && counts.labels >= 5,
          std::to_string(counts.labels) + " labels in " + std::to_string(static_cast<int>(shown_ms)) + " ms");
    const std::string button_label = button ? label_for(copy_frame(button)) : "";
    check("hints: the button has a label", !button_label.empty(), "");
    type_label(button_label);
    pump(0.4);
    check("hints: typing its label pressed the button", button && title_of(button) == "Pressed 1",
          button ? title_of(button) : "no button");
    check("hints: hint mode ended", hint_counts_now().hides > counts.hides, "");
    expect("hints: then j scrolls again (swallowed)", press(kVK_ANSI_J), false);

    show_hints();
    type_label(label_for(copy_frame(field)));
    pump(0.4);
    check("hints: a text field's label focuses it", focused_identifier(app) == "kn-field", focused_identifier(app));
    expect("hints: then j types (passes)", press(kVK_ANSI_J), true);

    focus(table);
    CFTypeRef rows_value = nullptr;
    AXUIElementCopyAttributeValue(table, kAXVisibleRowsAttribute, &rows_value);
    AXUIElementRef row = nullptr;
    if (rows_value != nullptr && CFArrayGetCount(static_cast<CFArrayRef>(rows_value)) > 2) {
      row = static_cast<AXUIElementRef>(CFRetain(CFArrayGetValueAtIndex(static_cast<CFArrayRef>(rows_value), 2)));
    }
    if (rows_value) CFRelease(rows_value);
    show_hints();
    const std::string row_label = row ? label_for(copy_frame(row)) : "";
    type_label(row_label);
    pump(0.4);
    check("hints: a row's label selects the row", row && is_selected(row), row_label.empty() ? "no label" : "");

    focus(table);
    show_hints();
    type_label(label_for(copy_frame(checkbox)));
    pump(0.4);
    CFTypeRef check_value = nullptr;
    long checked = -1;
    if (checkbox && AXUIElementCopyAttributeValue(checkbox, kAXValueAttribute, &check_value) == kAXErrorSuccess) {
      CFNumberGetValue(static_cast<CFNumberRef>(check_value), kCFNumberLongType, &checked);
      CFRelease(check_value);
    }
    check("hints: a checkbox's label toggles it", checked == 1, "value=" + std::to_string(checked));

    focus(table);
    const int hides_before = hint_counts_now().hides;
    show_hints();
    expect("hints: x (not a label) is swallowed", press(kVK_ANSI_X), false);
    check("hints: and hint mode stays", hint_counts_now().hides == hides_before, "");
    expect("hints: esc cancels (swallowed)", press(kVK_Escape), false);
    check("hints: esc hid the labels", hint_counts_now().hides == hides_before + 1, "");
    expect("hints: then j scrolls (swallowed)", press(kVK_ANSI_J), false);

    // Typed before the labels appear: buffered, then applied. Labels can
    // change between sessions (status items come and go), so the label is
    // taken from a session just before.
    focus(table);
    {
      show_hints();
      const std::string fresh_label = button ? label_for(copy_frame(button)) : "";
      press(kVK_Escape);
      const auto before = hint_counts_now();
      post(kVK_ANSI_O, true, 0, 0);
      post(kVK_ANSI_O, false, 0, 0);
      for (const char character : fresh_label) {
        post(key_code_for(character), true, 0, 0);
        post(key_code_for(character), false, 0, 0);
      }
      pump(1.0);
      check("hints: a label typed during collection is applied", button && title_of(button) == "Pressed 2",
            button ? title_of(button) : "");
      check("hints: (labels were shown once)", hint_counts_now().shows == before.shows + 1, "");
    }

    // A chord ends hint mode and passes.
    focus(table);
    show_hints();
    const int hides_chord = hint_counts_now().hides;
    expect("hints: cmd-j ends hint mode and passes", press(kVK_ANSI_J, kCGEventFlagMaskCommand), true);
    check("hints: cmd-j hid the labels", hint_counts_now().hides == hides_chord + 1, "");

    // A click ends hint mode.
    show_hints();
    const int hides_click = hint_counts_now().hides;
    {
      CGRect window_frame = CGRectNull;
      CFTypeRef window = nullptr;
      if (AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &window) == kAXErrorSuccess) {
        window_frame = copy_frame(static_cast<AXUIElementRef>(window));
        CFRelease(window);
      }
      // The window's empty strip between the button and the tables.
      const CGPoint spot = CGPointMake(CGRectGetMaxX(window_frame) - 20, CGRectGetMaxY(window_frame) - 176);
      for (CGEventType type : {kCGEventLeftMouseDown, kCGEventLeftMouseUp}) {
        CGEventRef click = CGEventCreateMouseEvent(g_source, type, spot, kCGMouseButtonLeft);
        CGEventPost(kCGHIDEventTap, click);
        CFRelease(click);
      }
      pump(0.3);
    }
    check("hints: a click hid the labels", hint_counts_now().hides == hides_click + 1, "");

    // From a text field (insert mode), the hotkey.
    focus(field);
    const double hotkey_ms = show_hints(kVK_ANSI_O, kCGEventFlagMaskAlternate);
    check("hints: option-o shows labels from a text field", hotkey_ms >= 0, "");
    expect("hints: esc cancels", press(kVK_Escape), false);

    if (row) CFRelease(row);
    if (button) CFRelease(button);
    if (checkbox) CFRelease(checkbox);
  }

  // Menus: the menu bar, chained hints, menu mode, a pop-up button and a
  // status item.
  {
    std::printf("== menus\n");
    AXUIElementRef actions = menu_bar_item(app, @"Actions");
    AXUIElementRef popup = find_by_identifier(app, @"kn-popup");
    auto title = [&] { return window_title(app); };
    auto labels = [] { return std::to_string(hint_counts_now().labels) + " labels"; };
    auto close_menus = [] {
      for (int i = 0; i < 3 && menu_open(); ++i) {
        press(kVK_Escape);
      }
    };
    auto open_actions = [&] {
      AXUIElementPerformAction(actions, kAXPressAction);
      pump(0.3);
    };

    focus(table);
    const double shown_ms = show_hints();
    const std::string actions_label = actions ? label_for(copy_frame(actions)) : "";
    check("menus: f labels the menu bar's Actions menu", !actions_label.empty(),
          labels() + " in " + std::to_string(static_cast<int>(shown_ms)) + " ms");
    int shows = hint_counts_now().shows;
    const auto opened_at = std::chrono::steady_clock::now();
    type_label(actions_label);
    bool chained = wait_for_shows(shows, 1.5);
    const double chain_ms =
        std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - opened_at).count();
    check("menus: its label opens the menu and hints it", chained && menu_open(),
          std::to_string(static_cast<int>(chain_ms)) + " ms after the label");
    check("menus: only the open menu's enabled items", hint_counts_now().labels == 3, labels());

    AXUIElementRef more = menu_item(actions, @"More");
    shows = hint_counts_now().shows;
    type_label(more ? label_for(copy_frame(more)) : "");
    chained = wait_for_shows(shows, 1.5);
    check("menus: a submenu's label opens it and hints both", chained && hint_counts_now().labels == 5, labels());
    AXUIElementRef deep = menu_item(more, @"Deep");
    type_label(deep ? label_for(copy_frame(deep)) : "");
    pump(0.5);
    check("menus: a menu item's label chooses it", title() == "KN fixture: Deep" && !menu_open(), title());
    if (deep) CFRelease(deep);
    if (more) CFRelease(more);
    close_menus();

    open_actions();
    check("menu mode: the menu is open", menu_open(), "");
    expect("menu mode: j (swallowed: down)", press(kVK_ANSI_J), false);
    expect("menu mode: j again", press(kVK_ANSI_J), false);
    expect("menu mode: return passes", press(kVK_Return), true);
    pump(0.3);
    check("menu mode: j j return chose Second", title() == "KN fixture: Second", title());
    close_menus();

    open_actions();
    press(kVK_ANSI_J);
    press(kVK_ANSI_J);
    expect("menu mode: k (swallowed: up)", press(kVK_ANSI_K), false);
    press(kVK_Return);
    pump(0.3);
    check("menu mode: j j k return chose First", title() == "KN fixture: First", title());
    close_menus();

    open_actions();
    press(kVK_ANSI_J);
    press(kVK_ANSI_J);
    press(kVK_ANSI_J);  // past Off and the separator: More
    expect("menu mode: l (swallowed: right)", press(kVK_ANSI_L), false);
    press(kVK_ANSI_J);
    press(kVK_Return);
    pump(0.3);
    check("menu mode: j j j l j return chose Deeper", title() == "KN fixture: Deeper", title());
    close_menus();

    open_actions();
    expect("menu mode: held j (all swallowed)", press(kVK_ANSI_J, 0, 0, 1), false);
    press(kVK_Return);
    pump(0.3);
    check("menu mode: held j moved twice (its autorepeat too)", title() == "KN fixture: Second", title());
    close_menus();

    open_actions();
    expect("menu mode: d passes (type-select)", press(kVK_ANSI_D), true);
    expect("menu mode: esc passes", press(kVK_Escape), true);
    pump(0.2);
    check("menu mode: esc closed the menu", !menu_open(), "");
    close_menus();

    open_actions();
    shows = hint_counts_now().shows;
    expect("menu mode: o (swallowed)", press(kVK_ANSI_O), false);
    check("menu mode: o hints the menu", wait_for_shows(shows, 1.0) && hint_counts_now().labels == 3, labels());
    {
      const std::lock_guard lock{g_hints.mutex};
      bool clean = true;
      for (const auto &view : g_hints.views) {
        clean = clean && view.label.find_first_of("hjkl") == std::string::npos;
      }
      check("menu hints: no label uses h/j/k/l", clean, "");
    }
    int hides = hint_counts_now().hides;
    expect("menu hints: j moves (swallowed)", press(kVK_ANSI_J), false);
    expect("menu hints: j again", press(kVK_ANSI_J), false);
    check("menu hints: and the labels stay", hint_counts_now().hides == hides, "");
    expect("menu hints: return passes", press(kVK_Return), true);
    pump(0.3);
    check("menu hints: return chose the highlighted Second", title() == "KN fixture: Second" && !menu_open(),
          title());
    check("menu hints: and ended hint mode", hint_counts_now().hides > hides, "");
    close_menus();

    open_actions();
    shows = hint_counts_now().shows;
    press(kVK_ANSI_O);
    wait_for_shows(shows, 1.0);
    hides = hint_counts_now().hides;
    expect("menu hints: esc passes", press(kVK_Escape), true);
    pump(0.2);
    check("menu hints: esc ended hints and closed the menu", hint_counts_now().hides > hides && !menu_open(), "");
    close_menus();

    // Through a label, then directions into a submenu: the menus are
    // hinted anew.
    focus(table);
    show_hints();
    shows = hint_counts_now().shows;
    type_label(actions ? label_for(copy_frame(actions)) : "");
    wait_for_shows(shows, 1.5);
    press(kVK_ANSI_J);
    press(kVK_ANSI_J);
    press(kVK_ANSI_J);  // More
    shows = hint_counts_now().shows;
    expect("menu hints: l opens the submenu (swallowed)", press(kVK_ANSI_L), false);
    check("menu hints: the submenu is hinted too", wait_for_shows(shows, 1.0) && hint_counts_now().labels == 5,
          labels());
    AXUIElementRef more_now = menu_item(actions, @"More");
    AXUIElementRef deeper = menu_item(more_now, @"Deeper");
    type_label(deeper ? label_for(copy_frame(deeper)) : "");
    pump(0.5);
    check("menu hints: then a label still chooses", title() == "KN fixture: Deeper" && !menu_open(), title());
    if (deeper) CFRelease(deeper);
    if (more_now) CFRelease(more_now);
    close_menus();

    focus(table);
    show_hints();
    shows = hint_counts_now().shows;
    type_label(popup ? label_for(copy_frame(popup)) : "");
    chained = wait_for_shows(shows, 1.5);
    check("menus: a pop-up button's label opens and hints its menu", chained && hint_counts_now().labels == 3,
          labels());
    AXUIElementRef three = menu_item(popup, @"Three");
    type_label(three ? label_for(copy_frame(three)) : "");
    pump(0.5);
    check("menus: its item's label chooses it", title() == "KN fixture: Three", title());
    if (three) CFRelease(three);
    close_menus();

    // A context menu (the text field's).
    focus(field);
    AXUIElementPerformAction(field, kAXShowMenuAction);
    pump(0.4);
    check("context menu: open", menu_open(), "");
    expect("context menu: j (swallowed: down)", press(kVK_ANSI_J), false);
    shows = hint_counts_now().shows;
    press(kVK_ANSI_O);
    check("context menu: o hints its items", wait_for_shows(shows, 1.0) && hint_counts_now().labels >= 3, labels());
    press(kVK_Escape);
    close_menus();
    pump(0.2);
    check("context menu: closed", !menu_open(), "");

    AXUIElementRef status = status_item_of(app);
    const CGRect status_frame = status ? copy_frame(status) : CGRectNull;
    if (status == nullptr || CGRectIsNull(status_frame) ||
        !CGRectContainsRect(CGDisplayBounds(CGMainDisplayID()), status_frame)) {
      std::printf("  skip status item: not on screen (the menu bar is full)\n");
    } else {
      focus(table);
      show_hints();
      const std::string status_label = label_for(status_frame);
      check("menus: the status item has a label", !status_label.empty(), labels());
      shows = hint_counts_now().shows;
      const auto pressed_at = std::chrono::steady_clock::now();
      type_label(status_label);
      chained = wait_for_shows(shows, 1.5);
      check("menus: its label opens its menu and hints it", chained && hint_counts_now().labels == 2,
            labels() + ", " +
                std::to_string(static_cast<int>(std::chrono::duration<double, std::milli>(
                                                    std::chrono::steady_clock::now() - pressed_at)
                                                    .count())) +
                " ms");
      AXUIElementRef one = menu_item(status, @"Status one");
      type_label(one ? label_for(copy_frame(one)) : "");
      pump(0.5);
      check("menus: its item's label chooses it", title() == "KN fixture: Status one", title());
      if (one) CFRelease(one);
      close_menus();
    }
    if (status) CFRelease(status);
    if (popup) CFRelease(popup);
    if (actions) CFRelease(actions);
  }

  // App rules.
  write_settings(settings_path,
                 "{\"match\": \"com.jjkr.spacehound.keynav-probe\", \"mode\": \"passthrough\"}");
  if (auto reloaded = runtime.reload_settings(); !reloaded) {
    std::printf("reload failed: %s\n", reloaded.error().message.c_str());
  }
  focus(table);
  before = offset(table);
  expect("passthrough rule: j passes", press(kVK_ANSI_J), true);
  settle();
  check("passthrough rule: j did not scroll", std::abs(offset(table) - before) < 1, describe(before, offset(table)));
  expect_hotkey("passthrough rule: held option-j (hotkey)", press(kVK_ANSI_J, kCGEventFlagMaskAlternate, 0, 10));
  settle();
  check("passthrough rule: held option-j scrolled", offset(table) - before > 150, describe(before, offset(table)));
  write_settings(settings_path,
                 "{\"match\": \"com.jjkr.spacehound.*\", \"mode\": \"enabled\", \"passKeys\": \"k\"}");
  (void)runtime.reload_settings();
  expect("passKeys rule: k passes", press(kVK_ANSI_K), true);
  expect("passKeys rule: j (swallowed)", press(kVK_ANSI_J), false);

  if (spotlight) {
    write_settings(settings_path, "");
    (void)runtime.reload_settings();
    press(kVK_Space, kCGEventFlagMaskCommand);
    pump(1.0);
    expect("spotlight field: j passes", press(kVK_ANSI_J), true);
    press(kVK_Escape);
    pump(0.2);
    press(kVK_Escape);
    pump(0.3);
  }

  CGEventTapEnable(tap, false);
  CFRunLoopRemoveSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
  CFRelease(source);
  CFRelease(tap);
  runtime.stop();
  if (bar != nullptr) {
    CFRelease(bar);
  }
  if (table_bar != nullptr) {
    CFRelease(table_bar);
  }
  CFRelease(field);
  CFRelease(table);
  CFRelease(app);
  std::printf("== %d failure(s)\n", g_failures);
  return g_failures == 0 ? 0 : 2;
}

// --- browsers: the fixture page (fixtures/page.html, served locally) ---------

namespace {

struct page_state final {
  bool ok = false;
  long y = 0;
  long inner = 0;
};

// Parses the fixture page's title ("KN Y=… I=… F=…") from the app's focused window.
auto read_page(pid_t pid) -> page_state {
  page_state state;
  AXUIElementRef app = AXUIElementCreateApplication(pid);
  CFTypeRef window = nullptr;
  if (AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &window) == kAXErrorSuccess) {
    CFTypeRef title = nullptr;
    if (AXUIElementCopyAttributeValue(static_cast<AXUIElementRef>(window), kAXTitleAttribute, &title) ==
            kAXErrorSuccess &&
        CFGetTypeID(title) == CFStringGetTypeID()) {
      const char *text = [(__bridge NSString *)title UTF8String];
      state.ok = text != nullptr && std::sscanf(text, "KN Y=%ld I=%ld", &state.y, &state.inner) == 2;
    }
    if (title) CFRelease(title);
    CFRelease(window);
  }
  CFRelease(app);
  return state;
}

// The fixture page element with this DOM id, in the app's focused window.
auto find_dom(pid_t pid, NSString *dom_id) -> AXUIElementRef {
  AXUIElementRef app = AXUIElementCreateApplication(pid);
  CFTypeRef window = nullptr;
  AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &window);
  CFRelease(app);
  if (window == nullptr) {
    return nullptr;
  }
  std::vector<AXUIElementRef> queue{static_cast<AXUIElementRef>(window)};
  AXUIElementRef found = nullptr;
  for (std::size_t index = 0; index < queue.size() && index < 4000 && found == nullptr; ++index) {
    CFTypeRef value = nullptr;
    if (AXUIElementCopyAttributeValue(queue[index], CFSTR("AXDOMIdentifier"), &value) == kAXErrorSuccess) {
      if (CFGetTypeID(value) == CFStringGetTypeID() && [(__bridge NSString *)value isEqualToString:dom_id]) {
        found = static_cast<AXUIElementRef>(CFRetain(queue[index]));
      }
      CFRelease(value);
    }
    CFTypeRef children = nullptr;
    if (AXUIElementCopyAttributeValue(queue[index], kAXChildrenAttribute, &children) == kAXErrorSuccess) {
      for (CFIndex child = 0; child < CFArrayGetCount(static_cast<CFArrayRef>(children)); ++child) {
        queue.push_back(static_cast<AXUIElementRef>(CFRetain(CFArrayGetValueAtIndex(static_cast<CFArrayRef>(children), child))));
      }
      CFRelease(children);
    }
  }
  for (auto element : queue) {
    CFRelease(element);
  }
  return found;
}

bool g_tab_debug = false;

// Tabs in the app's focused window: the children of its first tab group
// (outside web content). -1 without one.
auto count_tabs(pid_t pid) -> long {
  AXUIElementRef app = AXUIElementCreateApplication(pid);
  CFTypeRef window = nullptr;
  AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &window);
  CFRelease(app);
  if (window == nullptr) {
    return -1;
  }
  std::vector<std::pair<AXUIElementRef, int>> queue{{static_cast<AXUIElementRef>(window), 0}};
  long tabs = -1;
  for (std::size_t index = 0; index < queue.size() && index < 3000 && tabs < 0; ++index) {
    auto [element, depth] = queue[index];
    CFTypeRef role = nullptr;
    AXUIElementCopyAttributeValue(element, kAXRoleAttribute, &role);
    const std::string role_name = role ? [(__bridge NSString *)role UTF8String] : "";
    if (role) CFRelease(role);
    if (role_name == "AXWebArea") {
      continue;
    }
    CFTypeRef children = nullptr;
    if (AXUIElementCopyAttributeValue(element, kAXChildrenAttribute, &children) != kAXErrorSuccess) {
      continue;
    }
    const auto list = static_cast<CFArrayRef>(children);
    if (role_name == "AXTabGroup") {
      // Tabs are radio buttons (or tab buttons), possibly inside a group.
      tabs = 0;
      std::vector<std::pair<AXUIElementRef, int>> inner;
      for (CFIndex child = 0; child < CFArrayGetCount(list); ++child) {
        inner.emplace_back(static_cast<AXUIElementRef>(CFRetain(CFArrayGetValueAtIndex(list, child))), 0);
      }
      for (std::size_t at = 0; at < inner.size(); ++at) {
        auto [item, level] = inner[at];
        CFTypeRef child_role = nullptr;
        CFTypeRef child_subrole = nullptr;
        AXUIElementCopyAttributeValue(item, kAXRoleAttribute, &child_role);
        AXUIElementCopyAttributeValue(item, kAXSubroleAttribute, &child_subrole);
        const bool tab = (child_role && [(__bridge NSString *)child_role isEqualToString:@"AXRadioButton"]) ||
                         (child_subrole && [(__bridge NSString *)child_subrole isEqualToString:@"AXTabButton"]);
        if (g_tab_debug) {
          std::printf("       tab-group item level=%d role=%s subrole=%s\n", level,
                      child_role ? [(__bridge NSString *)child_role UTF8String] : "-",
                      child_subrole ? [(__bridge NSString *)child_subrole UTF8String] : "-");
        }
        tabs += tab ? 1 : 0;
        const bool group = child_role && ([(__bridge NSString *)child_role isEqualToString:@"AXGroup"] ||
                                          [(__bridge NSString *)child_role isEqualToString:@"AXScrollArea"]);
        if (child_role) CFRelease(child_role);
        if (child_subrole) CFRelease(child_subrole);
        CFTypeRef grandchildren = nullptr;
        if (!tab && group && level < 5 &&
            AXUIElementCopyAttributeValue(item, kAXChildrenAttribute, &grandchildren) == kAXErrorSuccess) {
          for (CFIndex child = 0; child < CFArrayGetCount(static_cast<CFArrayRef>(grandchildren)); ++child) {
            inner.emplace_back(static_cast<AXUIElementRef>(CFRetain(CFArrayGetValueAtIndex(
                                   static_cast<CFArrayRef>(grandchildren), child))),
                               level + 1);
          }
          CFRelease(grandchildren);
        }
      }
      for (auto &[item, level] : inner) {
        CFRelease(item);
      }
    } else if (depth < 10) {
      for (CFIndex child = 0; child < CFArrayGetCount(list); ++child) {
        queue.emplace_back(static_cast<AXUIElementRef>(CFRetain(CFArrayGetValueAtIndex(list, child))), depth + 1);
      }
    }
    CFRelease(children);
  }
  for (auto &[element, depth] : queue) {
    CFRelease(element);
  }
  return tabs;
}

auto page_focus(pid_t pid) -> std::string {
  AXUIElementRef app = AXUIElementCreateApplication(pid);
  CFTypeRef window = nullptr;
  std::string focus;
  if (AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &window) == kAXErrorSuccess) {
    CFTypeRef title = nullptr;
    if (AXUIElementCopyAttributeValue(static_cast<AXUIElementRef>(window), kAXTitleAttribute, &title) == kAXErrorSuccess) {
      NSString *text = (__bridge NSString *)title;
      const NSRange at = [text rangeOfString:@" F="];
      if (at.location != NSNotFound) {
        focus = [[text substringFromIndex:at.location + 3] UTF8String] ?: "";
        const auto end = focus.find_first_of(" \u2014");
        focus = focus.substr(0, focus.find(' '));
      }
      CFRelease(title);
    }
    CFRelease(window);
  }
  CFRelease(app);
  return focus;
}

}  // namespace

auto keynav_browser_check(const std::string &settings_path, const std::string &url,
                          const std::vector<std::string> &bundles) -> int {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 180 * NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{
    std::printf("watchdog: giving up\n");
    std::fflush(stdout);
    _exit(3);
  });
  [NSApplication sharedApplication];
  [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
  [NSApp finishLaunching];
  if (!write_settings(settings_path, "")) {
    return 1;
  }
  spacehound::daemon::runtime runtime;
  if (auto started = runtime.start({.settings_path_override = settings_path, .hint_presenter = recording_presenter()});
      !started) {
    std::printf("runtime start failed: %s\n", started.error().message.c_str());
    return 1;
  }
  g_source = CGEventSourceCreate(kCGEventSourceStatePrivate);
  CGEventSourceSetUserData(g_source, probe_mark);
  CFMachPortRef tap = CGEventTapCreate(kCGSessionEventTap, kCGTailAppendEventTap, kCGEventTapOptionListenOnly,
                                       CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp),
                                       session_tap, nullptr);
  CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(nullptr, tap, 0);
  CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
  CGEventTapEnable(tap, true);

  auto settle = [] { pump(0.9); };  // browsers animate their own scrolls too
  for (const auto &bundle : bundles) {
    std::printf("== %s\n", bundle.c_str());
    const std::string command = "/usr/bin/open -b " + bundle + " '" + url + "'";
    std::system(command.c_str());
    pump(2.5);
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    const pid_t pid = front.processIdentifier;
    if (![front.bundleIdentifier isEqualToString:@(bundle.c_str())] || !read_page(pid).ok) {
      std::printf("  skip: the fixture page is not in front\n");
      ++g_failures;
      continue;
    }
    // Out of the address bar, if the page did not take focus.
    press(kVK_ANSI_RightBracket, kCGEventFlagMaskAlternate);
    pump(0.5);
    auto at = [&] { return read_page(pid); };
    auto state = at();
    if (!state.ok) {
      std::printf("  skip: lost the fixture page\n");
      ++g_failures;
      continue;
    }
    if (state.y != 0) {
      press(kVK_ANSI_G);
      press(kVK_ANSI_G);
      settle();
    }
    const auto start = at();
    expect("j (swallowed)", press(kVK_ANSI_J), false);
    settle();
    const auto after_j = at();
    check("j scrolled the page", after_j.y > start.y, describe(start.y, after_j.y));
    press(kVK_ANSI_K);
    settle();
    check("k scrolled back", at().y < after_j.y, describe(after_j.y, at().y));
    const auto before_d = at();
    press(kVK_ANSI_D);
    settle();
    const auto after_d = at();
    check("d scrolled half a page (> 200 px)", after_d.y - before_d.y > 200, describe(before_d.y, after_d.y));
    press(kVK_ANSI_J, 0, 0, 10);
    settle();
    const auto after_hold = at();
    check("held j scrolled continuously", after_hold.y - after_d.y > 150, describe(after_d.y, after_hold.y));
    expect("G (swallowed)", press(kVK_ANSI_G, kCGEventFlagMaskShift, u'G'), false);
    settle();
    const auto bottom = at();
    check("G reached the bottom", bottom.y > 19000, describe(after_hold.y, bottom.y));
    press(kVK_ANSI_G);
    press(kVK_ANSI_G);
    settle();
    check("gg reached the top", at().y == 0, describe(bottom.y, at().y));
    expect_hotkey("option-j (hotkey)", press(kVK_ANSI_J, kCGEventFlagMaskAlternate));
    settle();
    check("option-j scrolled the page", at().y > 0, describe(0, at().y));
    press(kVK_ANSI_G);
    press(kVK_ANSI_G);
    settle();
    check("the inner scroll box never moved", at().inner == 0, "I=" + std::to_string(at().inner));

    // The pointer: over the page it is where the scroll goes, and stays put;
    // elsewhere it comes back after.
    {
      const CGPoint saved = pointer_now();
      const CGRect window = focused_window_frame(pid);
      const CGPoint inside = CGPointMake(CGRectGetMaxX(window) - 120, CGRectGetMaxY(window) - 120);
      move_pointer(inside);
      press(kVK_ANSI_J);
      settle();
      check("pointer: over the page, j scrolls it", at().y > 0, describe(0, at().y));
      check("pointer: and the pointer stays put", pointer_at(inside), describe_point(inside));
      const CGPoint outside = point_outside(window);
      if (outside.x >= 0) {
        move_pointer(outside);
        const int from = at().y;
        press(kVK_ANSI_J);
        pump(0.04);
        check("pointer: elsewhere, mid-scroll the pointer has not moved", pointer_at(outside),
              describe_point(outside));
        settle();
        check("pointer: elsewhere, j still scrolls the page", at().y > from, describe(from, at().y));
        check("pointer: and the pointer comes back", pointer_at(outside), describe_point(outside));
      } else {
        std::printf("  skip pointer: no room beside the window\n");
      }
      press(kVK_ANSI_G);
      press(kVK_ANSI_G);
      settle();
      move_pointer(saved);
    }

    // Link hints.
    const double shown_ms = show_hints();
    const auto counts = hint_counts_now();
    check("hints: f shows labels", shown_ms >= 0 && counts.labels >= 10,
          std::to_string(counts.labels) + " labels in " + std::to_string(static_cast<int>(shown_ms)) + " ms");
    press(kVK_Escape);
    pump(0.2);
    for (NSString *dom_id : @[ @"kn-checkbox", @"kn-tabindex", @"kn-role-button", @"kn-iframe-link", @"kn-ce",
                               @"kn-inner-link" ]) {
      AXUIElementRef element = find_dom(pid, dom_id);
      std::string label;
      if (element != nullptr) {
        // Only the labels from the last showing are recorded; reshow to look.
        label = label_for(copy_frame(element));
        CFRelease(element);
      }
      check((std::string{"hints: "} + dom_id.UTF8String + " has a label").c_str(), !label.empty(), "");
    }
    for (NSString *dom_id : @[ @"kn-inner-hidden-link", @"kn-offscreen-link" ]) {
      AXUIElementRef element = find_dom(pid, dom_id);
      std::string label;
      if (element != nullptr) {
        label = label_for(copy_frame(element));
        CFRelease(element);
      }
      check((std::string{"hints: "} + dom_id.UTF8String + " (hidden) has none").c_str(), label.empty(), "");
    }

    AXUIElementRef input = find_dom(pid, @"kn-input");
    show_hints();
    type_label(input ? label_for(copy_frame(input)) : "");
    pump(0.5);
    check("hints: an input's label focuses it", page_focus(pid) == "kn-input", "F=" + page_focus(pid));
    if (input) CFRelease(input);
    press(kVK_ANSI_RightBracket, kCGEventFlagMaskAlternate);  // leave the field
    pump(0.4);

    AXUIElementRef link = find_dom(pid, @"kn-link");
    const CGRect link_frame = link ? copy_frame(link) : CGRectNull;
    if (link) CFRelease(link);
    show_hints();
    type_label(label_for(link_frame));
    settle();
    check("hints: a link's label follows it (to the anchor)", at().y > 300, "Y=" + std::to_string(at().y));
    press(kVK_ANSI_G);
    press(kVK_ANSI_G);
    settle();

    const long tabs_before = count_tabs(pid);
    show_hints(kVK_ANSI_O, kCGEventFlagMaskShift, u'O');
    type_label(label_for(link_frame));
    pump(1.5);
    const long tabs_after = count_tabs(pid);
    if (tabs_before <= 0) {
      std::printf("  skip hints: F opens the link in a new tab (tabs not countable here)\n");
    } else {
      check("hints: F opens the link in a new tab", tabs_after == tabs_before + 1,
            "tabs " + std::to_string(tabs_before) + " -> " + std::to_string(tabs_after));
    }
    check("hints: F left this page where it was", read_page(pid).ok && at().y == 0, "Y=" + std::to_string(at().y));

    // A URL rule for this page, then one for another page. (Another
    // SpaceHound running behind this probe's tap takes keys this one passes:
    // the focus-read log shows what this one decided.)
    const std::string page_rule = "{\"match\": \"" + bundle +
                                  "\", \"urlPattern\": \"http://127.0.0.1:8765/*\", \"mode\": \"passthrough\"}";
    write_settings(settings_path, page_rule);
    (void)runtime.reload_settings();
    pump(0.3);
    expect("url rule: j passes on the matching page", press(kVK_ANSI_J), true);
    write_settings(settings_path, "{\"match\": \"" + bundle +
                                      "\", \"urlPattern\": \"https://example.com/*\", \"mode\": \"passthrough\"}");
    (void)runtime.reload_settings();
    pump(0.3);
    expect("url rule: another page's rule leaves j bound", press(kVK_ANSI_J), false);
    write_settings(settings_path, "");
    (void)runtime.reload_settings();
    press(kVK_ANSI_G);
    press(kVK_ANSI_G);
    settle();
  }

  CGEventTapEnable(tap, false);
  CFRunLoopRemoveSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
  CFRelease(source);
  CFRelease(tap);
  runtime.stop();
  std::printf("== %d failure(s)\n", g_failures);
  return g_failures == 0 ? 0 : 2;
}

// Tries encodings of a gg/G jump in the front browser's fixture page.
auto keynav_jump_experiment(const std::vector<std::string> &bundles) -> int {
  [NSApplication sharedApplication];
  [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
  [NSApp finishLaunching];
  CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
  struct variant final {
    const char *name;
    CGScrollEventUnit unit;
    int events;
    int amount;
    bool phased;
    int spacing_ms = 0;  // between events
    bool keys = false;   // End / Home instead of scroll events
  };
  const variant variants[] = {
      {"line 40x100", kCGScrollEventUnitLine, 40, 100, false},
      {"pixel 20x5000", kCGScrollEventUnitPixel, 20, 5000, false},
      {"pixel 40x1000", kCGScrollEventUnitPixel, 40, 1000, false},
      {"pixel 40x1000/8ms", kCGScrollEventUnitPixel, 40, 1000, false, 8},
      {"pixel 20x5000/16ms", kCGScrollEventUnitPixel, 20, 5000, false, 16},
      {"pixel 10x5000/50ms", kCGScrollEventUnitPixel, 10, 5000, false, 50},
      {"phased 20x5000", kCGScrollEventUnitPixel, 20, 5000, true},
      {"keys End/Home", kCGScrollEventUnitPixel, 0, 0, false, 0, true},
  };
  auto key = [&](CGKeyCode code) {
    for (const bool down : {true, false}) {
      CGEventRef event = CGEventCreateKeyboardEvent(source, code, down);
      CGEventSetFlags(event, 0);
      CGEventPost(kCGHIDEventTap, event);
      CFRelease(event);
    }
  };
  auto post = [&](CGPoint at, CGScrollEventUnit unit, int amount, int phase) {
    CGEventRef event = CGEventCreateScrollWheelEvent2(source, unit, 1, amount, 0, 0);
    CGEventSetLocation(event, at);
    if (phase != 0) {
      CGEventSetIntegerValueField(event, kCGScrollWheelEventIsContinuous, 1);
      CGEventSetIntegerValueField(event, kCGScrollWheelEventScrollPhase, phase);
    }
    CGEventPost(kCGHIDEventTap, event);
    CFRelease(event);
  };
  for (const auto &bundle : bundles) {
    std::printf("== %s\n", bundle.c_str());
    std::system(("/usr/bin/open -b " + bundle + " 'http://127.0.0.1:8765/page.html'").c_str());
    pump(2.5);
    NSRunningApplication *front = NSWorkspace.sharedWorkspace.frontmostApplication;
    const pid_t pid = front.processIdentifier;
    if (![front.bundleIdentifier isEqualToString:@(bundle.c_str())] || !read_page(pid).ok) {
      std::printf("  skip: the fixture page is not in front\n");
      continue;
    }
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    CFTypeRef window = nullptr;
    AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &window);
    const CGRect frame = copy_frame(static_cast<AXUIElementRef>(window));
    CFRelease(window);
    CFRelease(app);
    const CGPoint at = CGPointMake(CGRectGetMidX(frame) + 150, CGRectGetMidY(frame) + 100);
    for (const auto &v : variants) {
      long y[3] = {};
      // The furthest the page reported past where it settled, each way
      // (Safari reports its rubber band in scrollY; Chrome does not).
      long past[2] = {};
      y[0] = read_page(pid).y;
      for (int direction = 0; direction < 2; ++direction) {
        const int amount = direction == 0 ? -v.amount : v.amount;
        if (v.keys) key(direction == 0 ? kVK_End : kVK_Home);
        if (v.phased) post(at, v.unit, 0, kCGScrollPhaseBegan);
        for (int i = 0; i < v.events; ++i) {
          post(at, v.unit, amount, v.phased ? kCGScrollPhaseChanged : 0);
          if (v.spacing_ms > 0) usleep(static_cast<useconds_t>(v.spacing_ms) * 1000);
        }
        if (v.phased) post(at, v.unit, 0, kCGScrollPhaseEnded);
        long low = LONG_MAX;
        long high = LONG_MIN;
        for (int sample = 0; sample < 50; ++sample) {
          pump(0.03);
          const long now = read_page(pid).y;
          low = std::min(low, now);
          high = std::max(high, now);
        }
        y[direction + 1] = read_page(pid).y;
        past[direction] = direction == 0 ? high - y[1] : y[2] - low;
      }
      std::printf("  %-20s start=%ld down=%ld (past %ld) up=%ld (past %ld)\n", v.name, y[0], y[1], past[0], y[2],
                  past[1]);
      std::fflush(stdout);
    }
  }
  return 0;
}

auto keynav_count_tabs(const std::string &bundle) -> int {
  NSArray<NSRunningApplication *> *apps =
      [NSRunningApplication runningApplicationsWithBundleIdentifier:@(bundle.c_str())];
  if (apps.count == 0) {
    return 1;
  }
  g_tab_debug = true;
  std::printf("tabs=%ld\n", count_tabs(apps.firstObject.processIdentifier));
  return 0;
}

// Runs the real hint collector on each app's focused window (brought forward
// with AXFrontmost) and reports counts and timings. Never activates anything.
auto keynav_collect_check(const std::vector<std::string> &bundles, const std::string &url_suffix) -> int {
  [NSApplication sharedApplication];
  [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
  [NSApp finishLaunching];
  spacehound::keynav::collector_state state;
  // Menu bar extras, as the runtime keeps them.
  spacehound::keynav::status_items extras;
  extras.start();
  pump(2.0);
  std::printf("status items: %zu\n", extras.snapshot()->size());
  for (const auto &bundle : bundles) {
    NSArray<NSRunningApplication *> *apps =
        [NSRunningApplication runningApplicationsWithBundleIdentifier:@(bundle.c_str())];
    if (apps.count == 0) {
      std::printf("== %s: not running\n", bundle.c_str());
      continue;
    }
    const pid_t pid = apps.firstObject.processIdentifier;
    std::system(("/usr/bin/open -b " + bundle).c_str());  // LaunchServices activation
    pump(1.0);
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    // Raise its first window that is not the desktop, make it main, then
    // bring the app forward.
    CFTypeRef windows = nullptr;
    if (AXUIElementCopyAttributeValue(app, kAXWindowsAttribute, &windows) == kAXErrorSuccess) {
      for (CFIndex index = 0; index < CFArrayGetCount(static_cast<CFArrayRef>(windows)); ++index) {
        auto window = static_cast<AXUIElementRef>(CFArrayGetValueAtIndex(static_cast<CFArrayRef>(windows), index));
        CFTypeRef subrole = nullptr;
        AXUIElementCopyAttributeValue(window, kAXSubroleAttribute, &subrole);
        const bool standard = subrole && [(__bridge NSString *)subrole isEqualToString:@"AXStandardWindow"];
        if (subrole) CFRelease(subrole);
        if (standard) {
          AXUIElementPerformAction(window, kAXRaiseAction);
          AXUIElementSetAttributeValue(window, kAXMainAttribute, kCFBooleanTrue);
          break;
        }
      }
      CFRelease(windows);
    }
    AXUIElementSetAttributeValue(app, kAXFrontmostAttribute, kCFBooleanTrue);
    CFRelease(app);
    pump(1.5);
    std::printf("== %s\n", bundle.c_str());
    // KN_OPEN_MENU=N: open the app's Nth menu bar menu first (only menus
    // are hinted then).
    AXUIElementRef open_item = nullptr;
    if (const char *which = getenv("KN_OPEN_MENU")) {
      AXUIElementRef target_app = AXUIElementCreateApplication(pid);
      CFTypeRef bar = nullptr;
      CFTypeRef items = nullptr;
      if (AXUIElementCopyAttributeValue(target_app, kAXMenuBarAttribute, &bar) == kAXErrorSuccess &&
          AXUIElementCopyAttributeValue(static_cast<AXUIElementRef>(bar), kAXChildrenAttribute, &items) ==
              kAXErrorSuccess &&
          CFArrayGetCount(static_cast<CFArrayRef>(items)) > std::atoi(which)) {
        open_item = static_cast<AXUIElementRef>(
            CFRetain(CFArrayGetValueAtIndex(static_cast<CFArrayRef>(items), std::atoi(which))));
        AXUIElementSetMessagingTimeout(open_item, 0.1F);
        AXUIElementPerformAction(open_item, kAXPressAction);
        pump(0.4);
      }
      if (items) CFRelease(items);
      if (bar) CFRelease(bar);
      CFRelease(target_app);
    }
    for (int run = 0; run < 3; ++run) {
      const auto start = std::chrono::steady_clock::now();
      const auto result = spacehound::keynav::collect_hints(
          state, {.chromium_accessibility = true, .status_items = extras.snapshot()});
      const double ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start).count();
      int kinds[4] = {};
      for (const auto &target : result.targets) {
        ++kinds[static_cast<int>(target.kind)];
      }
      std::printf("  run %d: targets=%zu (press=%d link=%d text=%d select=%d) nodes=%zu web=%zu predicate=%d "
                  "capped=%d menus=%d menu-bar=%zu status=%zu ms=%.1f%s\n",
                  run, result.targets.size(), kinds[0], kinds[1], kinds[2], kinds[3], result.nodes,
                  result.web_results, result.used_search_predicate ? 1 : 0, result.capped ? 1 : 0,
                  result.menus ? 1 : 0, result.menu_bar_items, result.status_items, ms,
                  result.pid == pid ? "" : " (another app was focused)");
      std::fflush(stdout);
      if (run == 0) {
        // Targets whose top-left corners nearly coincide.
        auto role_of = [](const spacehound::keynav::hint_target &target) {
          CFTypeRef role = nullptr;
          AXUIElementCopyAttributeValue(target.element.get(), kAXRoleAttribute, &role);
          std::string name = role ? [(__bridge NSString *)role UTF8String] : "?";
          if (role) CFRelease(role);
          return name;
        };
        for (std::size_t a = 0; a < result.targets.size(); ++a) {
          for (std::size_t b = a + 1; b < result.targets.size(); ++b) {
            const auto &one = result.targets[a].frame;
            const auto &two = result.targets[b].frame;
            if (std::abs(one.origin.x - two.origin.x) < 14 && std::abs(one.origin.y - two.origin.y) < 14) {
              std::printf("    near: %s %.0fx%.0f @%.0f,%.0f  ~  %s %.0fx%.0f @%.0f,%.0f\n", role_of(result.targets[a]).c_str(),
                          one.size.width, one.size.height, one.origin.x, one.origin.y,
                          role_of(result.targets[b]).c_str(), two.size.width, two.size.height, two.origin.x,
                          two.origin.y);
            }
          }
        }
      }
    }
    if (open_item != nullptr) {
      g_source = CGEventSourceCreate(kCGEventSourceStatePrivate);
      for (int i = 0; i < 2; ++i) {
        post(kVK_Escape, true, 0, 0);
        post(kVK_Escape, false, 0, 0);
        pump(0.2);
      }
      CFRelease(open_item);
    }
  }
  (void)url_suffix;
  return 0;
}

// Whether the runtime switches on an Electron app's accessibility tree when
// the app comes forward, before any key: brings `bundle` forward with the
// runtime running and reports whether its focused element can be read. Run
// it on an app freshly launched, so its tree is not on yet. Presses no keys.
auto keynav_electron_check(const std::string &settings_path, const std::string &bundle) -> int {
  [NSApplication sharedApplication];
  [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
  [NSApp finishLaunching];
  // A process id instead of a bundle id picks one of several instances
  // (a Chrome on a throwaway profile beside the everyday one).
  const bool by_pid = !bundle.empty() && bundle.find_first_not_of("0123456789") == std::string::npos;
  NSRunningApplication *target =
      by_pid ? [NSRunningApplication runningApplicationWithProcessIdentifier:std::stoi(bundle)]
             : [NSRunningApplication runningApplicationsWithBundleIdentifier:@(bundle.c_str())].firstObject;
  if (target == nil) {
    std::printf("%s is not running\n", bundle.c_str());
    return 1;
  }
  const pid_t pid = target.processIdentifier;
  AXUIElementRef app = AXUIElementCreateApplication(pid);
  auto focus_role = [&]() -> std::string {
    CFTypeRef focused = nullptr;
    const AXError error = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute, &focused);
    if (error != kAXErrorSuccess || focused == nullptr) {
      return "none (error " + std::to_string(error) + ")";
    }
    auto role = string_attribute(static_cast<AXUIElementRef>(focused), kAXRoleAttribute);
    CFRelease(focused);
    return role;
  };
  if (!write_settings(settings_path, "")) {
    return 1;
  }
  spacehound::daemon::runtime runtime;
  if (auto started = runtime.start({.settings_path_override = settings_path, .hint_presenter = recording_presenter()});
      !started) {
    std::printf("runtime start failed: %s\n", started.error().message.c_str());
    return 1;
  }
  pump(0.5);
  std::printf("== %s\n", bundle.c_str());
  std::system("/usr/bin/open -b com.apple.TextEdit");
  pump(1.0);
  std::printf("  in the background: focus %s\n", focus_role().c_str());
  if (by_pid) {
    [target activateWithOptions:NSApplicationActivateAllWindows];
  } else {
    std::system(("/usr/bin/open -b " + bundle).c_str());
  }
  std::string role;
  int waited = 0;
  // Chrome builds its tree ~2-3 s after AXEnhancedUserInterface.
  for (; waited < 5000; waited += 50) {
    pump(0.05);
    role = focus_role();
    if (role.rfind("none", 0) != 0) {
      break;
    }
  }
  check("brought forward: its focus can be read", role.rfind("none", 0) != 0,
        role + " after " + std::to_string(waited) + " ms");
  runtime.stop();
  CFRelease(app);
  std::printf("== %d failure(s)\n", g_failures);
  return g_failures == 0 ? 0 : 2;
}

// Posts one key press at the HID level, as a keyboard would (unmarked, so
// SpaceHound treats it as real).
auto keynav_press(int key_code) -> int {
  g_source = CGEventSourceCreate(kCGEventSourceStatePrivate);
  post(static_cast<CGKeyCode>(key_code), true, 0, 0);
  post(static_cast<CGKeyCode>(key_code), false, 0, 0);
  usleep(50000);
  return 0;
}

// Prints the scroll-wheel and mouse-moved events seen at the HID level for
// `seconds` (listen-only; nothing is changed).
constexpr std::int64_t detail_marker = 0x5348544150494E47LL;

auto keynav_listen(double seconds) -> int {
  static int printed = 0;
  const CGEventMask mask = CGEventMaskBit(kCGEventScrollWheel) | CGEventMaskBit(kCGEventMouseMoved);
  CFMachPortRef tap = CGEventTapCreate(
      kCGHIDEventTap, kCGHeadInsertEventTap, kCGEventTapOptionListenOnly, mask,
      [](CGEventTapProxy, CGEventType type, CGEventRef event, void *) -> CGEventRef {
        if (++printed > 60) {
          return event;
        }
        const CGPoint at = CGEventGetLocation(event);
        const bool marked = CGEventGetIntegerValueField(event, kCGEventSourceUserData) == detail_marker;
        const long pid = static_cast<long>(CGEventGetIntegerValueField(event, kCGEventSourceUnixProcessID));
        if (type == kCGEventScrollWheel) {
          std::printf("%8.3f scroll at %.0f,%.0f dy=%lld phase=%lld momentum=%lld cont=%lld marked=%d pid=%ld\n",
                      CFAbsoluteTimeGetCurrent() - floor(CFAbsoluteTimeGetCurrent() / 100) * 100, at.x, at.y,
                      CGEventGetIntegerValueField(event, kCGScrollWheelEventPointDeltaAxis1),
                      CGEventGetIntegerValueField(event, kCGScrollWheelEventScrollPhase),
                      CGEventGetIntegerValueField(event, kCGScrollWheelEventMomentumPhase),
                      CGEventGetIntegerValueField(event, kCGScrollWheelEventIsContinuous), marked ? 1 : 0, pid);
        } else {
          std::printf("%8.3f MOVED at %.0f,%.0f marked=%d pid=%ld\n",
                      CFAbsoluteTimeGetCurrent() - floor(CFAbsoluteTimeGetCurrent() / 100) * 100, at.x, at.y,
                      marked ? 1 : 0, pid);
        }
        std::fflush(stdout);
        return event;
      },
      nullptr);
  if (tap == nullptr) {
    std::printf("no tap\n");
    return 1;
  }
  CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(nullptr, tap, 0);
  CFRunLoopAddSource(CFRunLoopGetCurrent(), source, kCFRunLoopCommonModes);
  CGEventTapEnable(tap, true);
  CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false);
  std::printf("events=%d\n", printed);
  CFRelease(source);
  CFRelease(tap);
  return 0;
}

// Posts a short phased scroll stream at `at` by `mode` (hid, session, or pid
// PID) and reports whether the pointer moved.
auto keynav_post_test(const std::string &mode, pid_t pid, CGPoint at) -> int {
  CGEventSourceRef source = CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
  CGEventSourceSetUserData(source, detail_marker);
  const auto where = [] {
    CGEventRef now = CGEventCreate(nullptr);
    const CGPoint point = CGEventGetLocation(now);
    CFRelease(now);
    return point;
  };
  const auto title = [pid] {
    std::string text;
    if (pid <= 0) {
      return text;
    }
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    CFTypeRef window = nullptr;
    if (AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &window) == kAXErrorSuccess) {
      CFTypeRef value = nullptr;
      if (AXUIElementCopyAttributeValue(static_cast<AXUIElementRef>(window), kAXTitleAttribute, &value) ==
          kAXErrorSuccess) {
        text = [(__bridge NSString *)value UTF8String] ?: "";
        CFRelease(value);
      }
      CFRelease(window);
    }
    CFRelease(app);
    return text;
  };
  const std::string title_before = title();
  const CGPoint before = where();
  // The app's frontmost window under `at`.
  std::int64_t window_id = 0;
  CGRect window_bounds = CGRectNull;
  if (CFArrayRef windows = CGWindowListCopyWindowInfo(
          kCGWindowListOptionOnScreenOnly | kCGWindowListExcludeDesktopElements, kCGNullWindowID)) {
    for (CFIndex index = 0; index < CFArrayGetCount(windows) && window_id == 0; ++index) {
      auto info = static_cast<CFDictionaryRef>(CFArrayGetValueAtIndex(windows, index));
      std::int64_t owner = 0;
      std::int64_t layer = -1;
      CGRect bounds{};
      CFNumberGetValue(static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowOwnerPID)), kCFNumberSInt64Type,
                       &owner);
      CFNumberGetValue(static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowLayer)), kCFNumberSInt64Type,
                       &layer);
      CGRectMakeWithDictionaryRepresentation(static_cast<CFDictionaryRef>(CFDictionaryGetValue(info, kCGWindowBounds)),
                                             &bounds);
      if (owner == pid && layer == 0 && CGRectContainsPoint(bounds, at)) {
        CFNumberGetValue(static_cast<CFNumberRef>(CFDictionaryGetValue(info, kCGWindowNumber)), kCFNumberSInt64Type,
                         &window_id);
        window_bounds = bounds;
      }
    }
    CFRelease(windows);
  }
  const auto send = [&](int dy, int phase) {
    CGEventRef event = CGEventCreateScrollWheelEvent2(source, kCGScrollEventUnitPixel, 2, dy, 0, 0);
    CGEventSetLocation(event, at);
    CGEventSetFlags(event, 0);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventIsContinuous, 1);
    CGEventSetIntegerValueField(event, kCGScrollWheelEventScrollPhase, phase);
    if (mode.find("51") != std::string::npos) {
      CGEventSetIntegerValueField(event, static_cast<CGEventField>(51), window_id);
    }
    if (mode.find("loc") != std::string::npos) {
      using set_window_location_fn = void (*)(CGEventRef, CGPoint);
      static auto set_window_location =
          reinterpret_cast<set_window_location_fn>(dlsym(RTLD_DEFAULT, "CGEventSetWindowLocation"));
      if (set_window_location != nullptr && !CGRectIsNull(window_bounds)) {
        set_window_location(event, CGPointMake(at.x - window_bounds.origin.x, at.y - window_bounds.origin.y));
      }
    }
    if (mode.find("win") != std::string::npos) {
      CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointer, window_id);
      CGEventSetIntegerValueField(event, kCGMouseEventWindowUnderMousePointerThatCanHandleThisEvent, window_id);
    }
    if (mode == "hid" || mode == "hidwin" || mode == "disassoc") {
      CGEventPost(kCGHIDEventTap, event);
    } else if (mode == "session" || mode == "sessionwin") {
      CGEventPost(kCGSessionEventTap, event);
    } else {
      CGEventPostToPid(pid, event);
    }
    CFRelease(event);
  };
  if (mode == "disassoc") {
    CGAssociateMouseAndMouseCursorPosition(false);
  }
  send(0, 1);
  for (int i = 0; i < 10; ++i) {
    send(-8, 2);
    usleep(8000);
  }
  send(0, 4);
  usleep(300000);
  if (mode == "disassoc") {
    CGAssociateMouseAndMouseCursorPosition(true);
  }
  std::printf("  window=%lld\n", static_cast<long long>(window_id));
  if (title_before == "KN fixture") {
    AXUIElementRef app = AXUIElementCreateApplication(pid);
    if (AXUIElementRef table = find_by_identifier(app, @"kn-table")) {
      std::printf("  table offset now %.0f\n", read_offset(table).offset);
      CFRelease(table);
    }
    CFRelease(app);
  }
  const CGPoint after = where();
  std::printf("%s: pointer %.0f,%.0f -> %.0f,%.0f moved=%d  page [%s] -> [%s]\n", mode.c_str(), before.x, before.y,
              after.x, after.y, (std::fabs(after.x - before.x) > 2 || std::fabs(after.y - before.y) > 2) ? 1 : 0,
              title_before.substr(0, 20).c_str(), title().substr(0, 20).c_str());
  CFRelease(source);
  return 0;
}


// How a Chromium browser's accessibility tree gets switched on: the focus
// read SpaceHound does on every key, before and after `how` (walk: the hint
// collector's kind of tree walk; enhanced: AXEnhancedUserInterface; manual:
// AXManualAccessibility).
auto keynav_chrome_ax_check(pid_t pid, const std::string &how) -> int {
  [NSApplication sharedApplication];
  [NSApp setActivationPolicy:NSApplicationActivationPolicyAccessory];
  [NSApp finishLaunching];
  AXUIElementRef app = AXUIElementCreateApplication(pid);
  AXUIElementSetAttributeValue(app, kAXFrontmostAttribute, kCFBooleanTrue);
  pump(1.0);
  AXUIElementRef system = AXUIElementCreateSystemWide();
  auto report = [&](const char *when) {
    CFTypeRef focused = nullptr;
    const AXError error = AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute, &focused);
    std::string role = "-";
    if (focused != nullptr) {
      CFTypeRef value = nullptr;
      if (AXUIElementCopyAttributeValue(static_cast<AXUIElementRef>(focused), kAXRoleAttribute, &value) ==
              kAXErrorSuccess &&
          value != nullptr) {
        role = [(__bridge NSString *)value UTF8String];
        CFRelease(value);
      }
      CFRelease(focused);
    }
    CFTypeRef focused_app = nullptr;
    const AXError app_error = AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute, &focused_app);
    pid_t app_pid = 0;
    if (focused_app != nullptr) {
      AXUIElementGetPid(static_cast<AXUIElementRef>(focused_app), &app_pid);
      CFRelease(focused_app);
    }
    std::printf("  %-18s system-wide focus error=%d role=%s  focused app error=%d pid=%d  frontmost pid=%d\n", when,
                static_cast<int>(error), role.c_str(), static_cast<int>(app_error), app_pid,
                NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier);
    std::fflush(stdout);
  };
  report("before");
  if (how == "walk") {
    CFTypeRef window = nullptr;
    AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute, &window);
    std::vector<AXUIElementRef> queue;
    if (window != nullptr) queue.push_back(static_cast<AXUIElementRef>(window));
    std::size_t visited = 0;
    for (std::size_t index = 0; index < queue.size() && index < 600; ++index, ++visited) {
      CFTypeRef children = nullptr;
      if (AXUIElementCopyAttributeValue(queue[index], kAXChildrenAttribute, &children) == kAXErrorSuccess &&
          children != nullptr) {
        for (CFIndex child = 0; child < CFArrayGetCount(static_cast<CFArrayRef>(children)); ++child) {
          queue.push_back(static_cast<AXUIElementRef>(
              CFRetain(CFArrayGetValueAtIndex(static_cast<CFArrayRef>(children), child))));
        }
        CFRelease(children);
      }
    }
    for (auto element : queue) CFRelease(element);
    std::printf("  walked %zu nodes\n", visited);
  } else if (how == "collect") {
    spacehound::keynav::collector_state state;
    for (int run = 0; run < 2; ++run) {
      const auto result = spacehound::keynav::collect_hints(state, {});
      std::printf("  collect: targets=%zu web=%zu predicate=%d\n", result.targets.size(), result.web_results,
                  result.used_search_predicate ? 1 : 0);
    }
  } else if (how == "spacehound") {
    // SpaceHound's own switch, then its release.
    const auto accepted = spacehound::keynav::enable_manual_accessibility(pid);
    std::printf("  enable: manual accepted=%d\n", accepted ? 1 : 0);
    for (const double wait : {1.0, 2.0, 3.0}) {
      pump(wait);
      char label[32];
      std::snprintf(label, sizeof label, "enabled +%.0fs", wait);
      report(label);
    }
    spacehound::keynav::release_enhanced_accessibility();
    std::printf("  released\n");
  } else if (how == "pulse") {
    // On until the focus read works, then off again: does the tree stay?
    AXError error = AXUIElementSetAttributeValue(app, CFSTR("AXEnhancedUserInterface"), kCFBooleanTrue);
    std::printf("  set enhanced error=%d\n", static_cast<int>(error));
    const auto start = std::chrono::steady_clock::now();
    for (int poll = 0; poll < 100; ++poll) {
      pump(0.05);
      CFTypeRef focused = nullptr;
      if (AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute, &focused) == kAXErrorSuccess) {
        CFRelease(focused);
        break;
      }
    }
    std::printf("  focus readable after %.0f ms\n",
                std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start).count());
    error = AXUIElementSetAttributeValue(app, CFSTR("AXEnhancedUserInterface"), kCFBooleanFalse);
    std::printf("  unset enhanced error=%d\n", static_cast<int>(error));
  } else {
    const CFStringRef attribute =
        how == "enhanced" ? CFSTR("AXEnhancedUserInterface") : CFSTR("AXManualAccessibility");
    const AXError error = AXUIElementSetAttributeValue(app, attribute, kCFBooleanTrue);
    std::printf("  set %s error=%d\n", how.c_str(), static_cast<int>(error));
  }
  for (const double wait : {0.2, 1.0, 3.0, 10.0}) {
    pump(wait);
    char label[32];
    std::snprintf(label, sizeof label, "after +%.1fs", wait);
    report(label);
  }
  CFRelease(system);
  CFRelease(app);
  return 0;
}
