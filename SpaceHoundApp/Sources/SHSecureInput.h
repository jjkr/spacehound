// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

// Secure Event Input is a system-wide mode, normally turned on while a password
// field has focus, in which macOS withholds keyboard events from every event
// tap. Gesture events still arrive, so while it is on SpaceHound's swipes keep
// working but none of its hotkeys fire. A process occasionally leaves it on
// (loginwindow after a lock screen is the classic case), which silently breaks
// hotkeys until that process lets go.
@interface SHSecureInput : NSObject

// Whether any process currently has Secure Event Input turned on.
+ (BOOL)isEnabled;

// The process holding Secure Event Input, or 0 when it is off or the holder
// cannot be determined. macOS reports the responsible app, so a helper or a
// shell inside a terminal is attributed to the app that launched it.
+ (pid_t)holderProcessIdentifier;

// A display name for the holder: its localized app name, else its process
// name. Nil when Secure Event Input is off or the holder is unknown.
+ (nullable NSString *)holderName;

// Whether the holder is loginwindow, which is known to keep Secure Event Input
// on after the lock screen or a password prompt. Locking and unlocking the Mac
// makes it let go.
+ (BOOL)holderIsLoginWindow;

@end

NS_ASSUME_NONNULL_END
