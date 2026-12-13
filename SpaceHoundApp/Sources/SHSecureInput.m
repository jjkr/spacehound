// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#import "SHSecureInput.h"

#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <CoreGraphics/CoreGraphics.h>
#include <libproc.h>

// The session dictionary key WindowServer sets while a process holds Secure
// Event Input. It is not declared in any public header.
static NSString *const SHSecureInputPIDKey = @"kCGSSessionSecureInputPID";

@implementation SHSecureInput

+ (BOOL)isEnabled {
  // Despite living in Carbon, this reports the system-wide state, not just
  // whether this process enabled it.
  return IsSecureEventInputEnabled() != NO;
}

+ (pid_t)holderProcessIdentifier {
  NSDictionary *session = CFBridgingRelease(CGSessionCopyCurrentDictionary());
  id value = session[SHSecureInputPIDKey];
  if (![value isKindOfClass:[NSNumber class]]) {
    return 0;
  }
  return (pid_t)[value intValue];
}

+ (nullable NSString *)holderName {
  const pid_t pid = [self holderProcessIdentifier];
  if (pid <= 0) {
    return nil;
  }

  NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
  if (app.localizedName.length > 0) {
    return app.localizedName;
  }

  char name[2 * MAXCOMLEN + 1] = {0};
  if (proc_name(pid, name, sizeof(name)) > 0) {
    return [NSString stringWithUTF8String:name];
  }
  return nil;
}

+ (BOOL)holderIsLoginWindow {
  const pid_t pid = [self holderProcessIdentifier];
  if (pid <= 0) {
    return NO;
  }
  NSRunningApplication *app = [NSRunningApplication runningApplicationWithProcessIdentifier:pid];
  return [app.bundleIdentifier isEqualToString:@"com.apple.loginwindow"];
}

@end
