// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#import <Cocoa/Cocoa.h>

@class SHCardView;
@class SHKeyNavSettings;

NS_ASSUME_NONNULL_BEGIN

// The settings window's building blocks, so every section looks the same.
@protocol SHSettingsRowFactory <NSObject>

- (NSSwitch *)makeSwitch;
- (NSView *)groupHeaderTitle:(NSString *)title subtitle:(nullable NSString *)subtitle;
- (NSView *)toggleRowForSwitch:(NSSwitch *)toggle title:(NSString *)title subtitle:(nullable NSString *)subtitle;
- (NSView *)separatorLine;
- (SHCardView *)cardWithRows:(NSArray<NSView *> *)rows;

@end

// The Keyboard Navigation part of the settings window: its own section
// (switches, hint characters, scroll step, keys, and app rules) plus two rows
// for the Advanced card.
@interface SHKeyNavSettingsSection : NSObject <NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate>

- (instancetype)initWithRowFactory:(id<SHSettingsRowFactory>)factory;
- (instancetype)init NS_UNAVAILABLE;

// Headers and cards, in order, for the window's main stack.
@property(nonatomic, copy, readonly) NSArray<NSView *> *sectionViews;
// The headers in sectionViews (the window tightens the spacing after them).
@property(nonatomic, copy, readonly) NSArray<NSView *> *headerViews;
// Rows for the Advanced card.
@property(nonatomic, copy, readonly) NSArray<NSView *> *advancedRows;

// Any edit, after the control has taken it.
@property(nonatomic, copy, nullable) void (^onChange)(void);
// For sheets (choosing an app).
@property(nonatomic, weak, nullable) NSWindow *window;

- (void)loadSettings:(SHKeyNavSettings *)settings;
- (SHKeyNavSettings *)currentSettings;
// An isEqual:-comparable picture of every control, for unsaved-changes tracking.
- (id)snapshot;
// Why the current values can't be saved, or nil.
- (nullable NSString *)validationError;
// The menu bar's toggle changed the setting while the window was open.
- (void)setEnabledFromOutside:(BOOL)enabled;

@end

NS_ASSUME_NONNULL_END
