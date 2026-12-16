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
  file << "    \"keynav_toggle\": {\"key\": \"v\", \"modifiers\": [\"option\"], \"enabled\": true},\n"
          "    \"keynav_exit_text_field\": {\"key\": \"escape\", \"modifiers\": [\"option\"], \"enabled\": true},\n"
          "    \"keynav_scroll_down\": {\"key\": \"j\", \"modifiers\": [\"option\"], \"enabled\": true},\n"
          "    \"keynav_scroll_up\": {\"key\": \"k\", \"modifiers\": [\"option\"], \"enabled\": true}\n"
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

auto keynav_fixture_window(double seconds) -> int {
  [NSApplication sharedApplication];
  [NSApp setActivationPolicy:NSApplicationActivationPolicyRegular];
  [NSApp finishLaunching];
  NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(300, 300, 360, 220)
                                                 styleMask:NSWindowStyleMaskTitled
                                                   backing:NSBackingStoreBuffered
                                                     defer:NO];
  window.title = @"KN fixture";
  NSTextField *field = [[NSTextField alloc] initWithFrame:NSMakeRect(10, 180, 340, 24)];
  field.identifier = @"kn-field";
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
  [window makeKeyAndOrderFront:nil];
  [window makeFirstResponder:table];
  [NSApp activateIgnoringOtherApps:YES];
  std::printf("fixture pid=%d\n", getpid());
  std::fflush(stdout);
  pump(seconds);
  return 0;
}

auto keynav_runtime_check(const std::string &settings_path, pid_t fixture_pid, bool spotlight) -> int {
  // Whatever happens, never leave a tap that swallows keys behind.
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_SEC), dispatch_get_global_queue(0, 0), ^{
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
  if (auto started = runtime.start({.settings_path_override = settings_path}); !started) {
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
  expect("field: f types (passes)", press(kVK_ANSI_F), true);
  pump(0.1);
  std::printf("       field now holds %ld characters\n", value_length(field));

  focus(table);
  expect("table: i enters insert (swallowed)", press(kVK_ANSI_I), false);
  expect("insert: j passes", press(kVK_ANSI_J), true);
  expect("insert: esc leaves insert (swallowed)", press(kVK_Escape), false);
  expect("normal again: j (swallowed)", press(kVK_ANSI_J), false);
  expect("normal: esc (passes)", press(kVK_Escape), true);

  expect_hotkey("option-v pauses (hotkey)", press(kVK_ANSI_V, kCGEventFlagMaskAlternate));
  expect("paused: j passes", press(kVK_ANSI_J), true);
  expect_hotkey("option-v resumes (hotkey)", press(kVK_ANSI_V, kCGEventFlagMaskAlternate));
  expect("resumed: j (swallowed)", press(kVK_ANSI_J), false);

  focus(field);
  expect_hotkey("field: option-esc leaves the field (hotkey)", press(kVK_Escape, kCGEventFlagMaskAlternate));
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
  if (auto started = runtime.start({.settings_path_override = settings_path}); !started) {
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
    press(kVK_Escape, kCGEventFlagMaskAlternate);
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
  };
  const variant variants[] = {
      {"line 20x2000", kCGScrollEventUnitLine, 20, 2000, false},
      {"line 40x100", kCGScrollEventUnitLine, 40, 100, false},
      {"line 60x30", kCGScrollEventUnitLine, 60, 30, false},
      {"pixel 20x5000", kCGScrollEventUnitPixel, 20, 5000, false},
      {"pixel 40x1000", kCGScrollEventUnitPixel, 40, 1000, false},
      {"phased 20x5000", kCGScrollEventUnitPixel, 20, 5000, true},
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
      y[0] = read_page(pid).y;
      for (int direction = 0; direction < 2; ++direction) {
        const int amount = direction == 0 ? -v.amount : v.amount;
        if (v.phased) post(at, v.unit, 0, kCGScrollPhaseBegan);
        for (int i = 0; i < v.events; ++i) post(at, v.unit, amount, v.phased ? kCGScrollPhaseChanged : 0);
        if (v.phased) post(at, v.unit, 0, kCGScrollPhaseEnded);
        pump(1.5);
        y[direction + 1] = read_page(pid).y;
      }
      std::printf("  %-16s start=%ld down=%ld up=%ld\n", v.name, y[0], y[1], y[2]);
      std::fflush(stdout);
    }
  }
  return 0;
}

