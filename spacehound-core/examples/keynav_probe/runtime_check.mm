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
#include <cstdio>
#include <fstream>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <unistd.h>

#include <spacehound/daemon.hpp>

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
          "    \"keynav_exit_text_field\": {\"key\": \"escape\", \"modifiers\": [\"option\"], \"enabled\": true}\n"
          "  },\n"
          "  \"keyboardNavigation\": {\"enabled\": true, \"appRules\": ["
       << app_rules << "]}\n}\n";
  return file.good();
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
  NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSMakeRect(10, 10, 340, 160)];
  NSTableView *table = [[NSTableView alloc] initWithFrame:scroll.bounds];
  table.identifier = @"kn-table";
  [table addTableColumn:[[NSTableColumn alloc] initWithIdentifier:@"c"]];
  scroll.documentView = table;
  [window.contentView addSubview:field];
  [window.contentView addSubview:scroll];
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

  // App rules.
  write_settings(settings_path,
                 "{\"match\": \"com.jjkr.spacehound.keynav-probe\", \"mode\": \"passthrough\"}");
  if (auto reloaded = runtime.reload_settings(); !reloaded) {
    std::printf("reload failed: %s\n", reloaded.error().message.c_str());
  }
  focus(table);
  expect("passthrough rule: j passes", press(kVK_ANSI_J), true);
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
  CFRelease(field);
  CFRelease(table);
  CFRelease(app);
  std::printf("== %d failure(s)\n", g_failures);
  return g_failures == 0 ? 0 : 2;
}
