// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#import <Cocoa/Cocoa.h>

NS_ASSUME_NONNULL_BEGIN

@interface SHHotkeyItem : NSObject

@property(nonatomic, copy) NSString *actionID;
@property(nonatomic, copy) NSString *sectionTitle;
@property(nonatomic, copy) NSString *displayName;
@property(nonatomic, copy) NSString *key;
@property(nonatomic, copy) NSString *modifiersText;
@property(nonatomic, assign) BOOL enabled;

@end

typedef NS_ENUM(NSInteger, SHKeyNavRuleMode) {
  SHKeyNavRuleModeEnabled = 0,
  SHKeyNavRuleModePassthrough = 1,
};

// One `keyboardNavigation.appRules` entry, or a built-in rule (read-only).
@interface SHKeyNavAppRule : NSObject <NSCopying>

// Bundle id, or a prefix ending in `*`.
@property(nonatomic, copy) NSString *match;
@property(nonatomic, copy) NSString *urlPattern;
@property(nonatomic, assign) SHKeyNavRuleMode mode;
@property(nonatomic, copy) NSString *passKeys;
@property(nonatomic, assign) BOOL builtin;
// Built-in rules for every web browser are shown as one row.
@property(nonatomic, assign) BOOL allBrowsers;

@end

// One key binding action and its key sequences.
@interface SHKeyNavBinding : NSObject <NSCopying>

@property(nonatomic, copy) NSString *actionID;
@property(nonatomic, copy) NSString *displayName;
@property(nonatomic, copy) NSArray<NSString *> *sequences;

@end

@interface SHKeyNavSettings : NSObject

@property(nonatomic, assign) BOOL enabled;
@property(nonatomic, copy) NSString *hintCharacters;
@property(nonatomic, assign) NSInteger scrollStep;
@property(nonatomic, assign) BOOL smoothScroll;
@property(nonatomic, assign) BOOL newTabInBackground;
@property(nonatomic, assign) BOOL restoreCursorAfterClick;
// NO: keys pass through when the focus can't be read (the default).
@property(nonatomic, assign) BOOL uncertainFocusNormal;
@property(nonatomic, assign) BOOL enableChromiumAccessibility;
// Every known action, in the order the runtime resolves conflicts.
@property(nonatomic, copy) NSArray<SHKeyNavBinding *> *bindings;
@property(nonatomic, copy) NSArray<SHKeyNavAppRule *> *appRules;

@end

@interface SHSettingsDocument : NSObject

@property(nonatomic, copy) NSString *version;
@property(nonatomic, assign) BOOL workspaceWrap;
@property(nonatomic, assign) BOOL displayWrap;
@property(nonatomic, assign) BOOL trayScroll;
@property(nonatomic, assign) BOOL trayScrollInverted;
@property(nonatomic, assign) BOOL fastSwipe;
@property(nonatomic, assign) BOOL workspaceTargetsFocusedDisplay;
@property(nonatomic, assign) BOOL moveCursorToTargetDisplay;
@property(nonatomic, copy) NSArray<SHHotkeyItem *> *hotkeys;
@property(nonatomic, strong) SHKeyNavSettings *keyboardNavigation;

@end

@interface SHSettingsStore : NSObject

+ (nullable NSURL *)settingsFileURL:(NSError **)error;
+ (nullable SHSettingsDocument *)loadDocument:(NSError **)error;
+ (BOOL)saveDocument:(SHSettingsDocument *)document error:(NSError **)error;

// Writes only `keyboardNavigation.enabled`, leaving the rest of the file alone
// (the menu bar's Keyboard Navigation item).
+ (BOOL)setKeyboardNavigationEnabled:(BOOL)enabled error:(NSError **)error;

// How a hotkey is shown in menus (⌥]); nil when it's off or unset.
+ (nullable NSString *)displayStringForHotkey:(nullable SHHotkeyItem *)item;

// The built-in app rules, browser URL rules folded into one row each.
+ (NSArray<SHKeyNavAppRule *> *)builtinKeyNavRules;
+ (NSInteger)minimumScrollStep;
+ (NSInteger)maximumScrollStep;
+ (BOOL)isValidHintCharacters:(NSString *)text;
// Why each action's sequences would be ignored, keyed by action id; only
// actions with a problem appear. Uses the runtime's own rules: a sequence is
// 1-2 printable characters, and none may repeat or be a prefix of another.
+ (NSDictionary<NSString *, NSString *> *)keyNavBindingProblems:(NSArray<SHKeyNavBinding *> *)bindings;

@end

NS_ASSUME_NONNULL_END
