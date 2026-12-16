// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

// Draws Keyboard Navigation's link hints: one transparent, click-through,
// non-activating panel per screen above everything (menus included), with a
// layer per label. Showing hints never activates SpaceHound, so the target
// app keeps its focus and any open menu. Main thread only.
@interface SHHintOverlayController : NSObject

// Frames are in global top-left-origin coordinates (accessibility's); a
// label sits at its frame's top-left corner. Labels are lowercase.
- (void)showHintsWithFrames:(const CGRect *)frames labels:(NSArray<NSString *> *)labels;
// Dims the typed prefix and hides labels that no longer start with it.
- (void)filterWithTyped:(NSString *)typed;
- (void)hideHints;
// A brief message near the bottom of `frame` (top-left-origin coordinates).
- (void)showMessage:(NSString *)message nearFrame:(CGRect)frame;

@end

NS_ASSUME_NONNULL_END
