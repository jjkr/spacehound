// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#import "SHSettingsStore.h"

#import "SHLogging.h"

#include <spacehound/keynav.hpp>
#include <spacehound/settings.hpp>

#include <algorithm>
#include <set>
#include <vector>

namespace {

NSString *const SHSettingsStoreErrorDomain = @"com.jjkr.spacehound.Settings";

enum settings_store_error_code : NSInteger {
  settings_store_error_invalid_root = 1,
  settings_store_error_invalid_hotkeys = 2,
  settings_store_error_invalid_modifier = 3,
  settings_store_error_invalid_hotkey = 4,
};

struct known_hotkey_metadata final {
  const char *action_id;
  const char *section_title;
  const char *display_name;
};

constexpr known_hotkey_metadata known_hotkeys[] = {
    {"switch_space_left", "Workspace", "Switch Space Left"},
    {"switch_space_right", "Workspace", "Switch Space Right"},
    {"switch_space_1", "Workspace", "Switch To Space 1"},
    {"switch_space_2", "Workspace", "Switch To Space 2"},
    {"switch_space_3", "Workspace", "Switch To Space 3"},
    {"switch_space_4", "Workspace", "Switch To Space 4"},
    {"switch_space_5", "Workspace", "Switch To Space 5"},
    {"switch_space_6", "Workspace", "Switch To Space 6"},
    {"switch_space_7", "Workspace", "Switch To Space 7"},
    {"switch_space_8", "Workspace", "Switch To Space 8"},
    {"switch_space_9", "Workspace", "Switch To Space 9"},
    {"switch_space_10", "Workspace", "Switch To Space 10"},
    {"switch_display_left", "Display", "Switch Display Left"},
    {"switch_display_right", "Display", "Switch Display Right"},
    {"switch_display_1", "Display", "Switch To Display 1"},
    {"switch_display_2", "Display", "Switch To Display 2"},
    {"switch_display_3", "Display", "Switch To Display 3"},
    {"switch_display_4", "Display", "Switch To Display 4"},
    {"switch_display_5", "Display", "Switch To Display 5"},
    {"switch_display_6", "Display", "Switch To Display 6"},
    {"switch_display_7", "Display", "Switch To Display 7"},
    {"switch_display_8", "Display", "Switch To Display 8"},
    {"switch_display_9", "Display", "Switch To Display 9"},
    {"switch_display_10", "Display", "Switch To Display 10"},
    {"window_focus_next", "Window Focus", "Focus Next Window"},
    {"window_focus_prev", "Window Focus", "Focus Previous Window"},
    {"mission_control_toggle", "System", "Toggle Mission Control"},
    {"expose_toggle", "System", "Toggle App Expose"},
    {"keynav_leave_insert", "Keyboard Navigation", "Leave Insert Mode or Text Field"},
    {"keynav_scroll_down", "Keyboard Navigation", "Scroll Down (Any App)"},
    {"keynav_scroll_up", "Keyboard Navigation", "Scroll Up (Any App)"},
    {"keynav_hints", "Keyboard Navigation", "Show Link Hints"},
    {"keynav_hints_new_tab", "Keyboard Navigation", "Show Link Hints (New Tab)"},
};

auto make_error(NSInteger code, NSString *description) -> NSError * {
  return [NSError errorWithDomain:SHSettingsStoreErrorDomain
                             code:code
                         userInfo:@{NSLocalizedDescriptionKey : description}];
}

auto trim_string(NSString *value) -> NSString * {
  return [value stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

auto string_from_std(const std::string &value) -> NSString * {
  return [NSString stringWithUTF8String:value.c_str()];
}

auto make_default_settings_dictionary() -> NSDictionary<NSString *, id> * {
  return @{
    @"version" : @"1.0",
    @"workspaceWrap" : @NO,
    @"displayWrap" : @NO,
    @"trayScroll" : @YES,
    @"trayScrollInverted" : @NO,
    @"hotkeys" : @{},
    @"fastSwipe" : @YES,
    @"workspaceTargetsFocusedDisplay" : @YES,
    @"moveCursorToTargetDisplay" : @YES,
    // On for new installs. An existing file without this object keeps the
    // feature off (the core's default), so an update never turns it on.
    @"keyboardNavigation" : @{@"enabled" : @YES},
  };
}

auto settings_file_path(NSURL *url) -> std::filesystem::path {
  return std::filesystem::path([url fileSystemRepresentation]);
}

auto mutable_root_dictionary(NSURL *settingsURL, NSError **error)
    -> NSMutableDictionary<NSString *, id> * {
  NSData *settingsData = [NSData dataWithContentsOfURL:settingsURL options:0 error:error];
  if (settingsData == nil) {
    return nil;
  }

  id rawSettings = [NSJSONSerialization JSONObjectWithData:settingsData
                                                   options:NSJSONReadingMutableContainers
                                                     error:error];
  if (rawSettings == nil) {
    return nil;
  }

  if (![rawSettings isKindOfClass:[NSDictionary class]]) {
    if (error != NULL) {
      *error = make_error(settings_store_error_invalid_root,
                          @"Settings file must contain a top-level JSON object.");
    }
    return nil;
  }

  return [(NSDictionary *)rawSettings mutableCopy];
}

auto normalized_modifiers(NSString *value, NSError **error) -> NSArray<NSString *> * {
  NSString *trimmed = trim_string(value);
  if (trimmed.length == 0) {
    return @[];
  }

  NSArray<NSString *> *parts =
      [trimmed componentsSeparatedByCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@",+"]];
  NSMutableArray<NSString *> *modifiers = [NSMutableArray array];
  NSMutableSet<NSString *> *seen = [NSMutableSet set];

  for (NSString *part in parts) {
    NSString *candidate = [trim_string(part) lowercaseString];
    if (candidate.length == 0) {
      continue;
    }

    NSString *normalized = nil;
    if ([candidate isEqualToString:@"ctrl"] || [candidate isEqualToString:@"control"]) {
      normalized = @"ctrl";
    } else if ([candidate isEqualToString:@"option"] || [candidate isEqualToString:@"alt"]) {
      normalized = @"option";
    } else if ([candidate isEqualToString:@"cmd"] || [candidate isEqualToString:@"command"] ||
               [candidate isEqualToString:@"meta"]) {
      normalized = @"cmd";
    } else if ([candidate isEqualToString:@"shift"]) {
      normalized = @"shift";
    }

    if (normalized == nil) {
      if (error != NULL) {
        *error = make_error(
            settings_store_error_invalid_modifier,
            [NSString stringWithFormat:
                          @"Unsupported modifier \"%@\". Use ctrl, option, cmd, or shift.",
                          part]);
      }
      return nil;
    }

    if (![seen containsObject:normalized]) {
      [seen addObject:normalized];
      [modifiers addObject:normalized];
    }
  }

  return modifiers;
}

// --- Keyboard Navigation ----------------------------------------------------

struct keynav_action_metadata final {
  const char *action_id;
  const char *display_name;
};

// In the runtime's action order (keynav::action), which is also the order
// conflicts resolve in.
constexpr keynav_action_metadata keynav_actions[] = {
    {"scroll_down", "Scroll down"},
    {"scroll_up", "Scroll up"},
    {"scroll_left", "Scroll left"},
    {"scroll_right", "Scroll right"},
    {"scroll_half_page_down", "Scroll down half a page"},
    {"scroll_half_page_up", "Scroll up half a page"},
    {"scroll_to_top", "Scroll to the top"},
    {"scroll_to_bottom", "Scroll to the bottom"},
    {"link_hints", "Show link hints"},
    {"link_hints_new_tab", "Show link hints (open in new tab)"},
    {"enter_insert_mode", "Insert mode: send keys to the app"},
};
static_assert(std::size(keynav_actions) == spacehound::keynav::action_count);

auto keynav_settings_from_core(const spacehound::settings::keynav_settings &source) -> SHKeyNavSettings * {
  SHKeyNavSettings *result = [[SHKeyNavSettings alloc] init];
  result.enabled = source.enabled;
  result.hintCharacters = string_from_std(source.hint_characters);
  result.scrollStep = source.scroll_step;
  result.smoothScroll = source.smooth_scroll;
  result.newTabInBackground = source.new_tab_in_background;
  result.restoreCursorAfterClick = source.restore_cursor_after_click;
  result.uncertainFocusNormal = source.uncertain_focus == spacehound::settings::keynav_uncertain_focus::normal;
  result.enableChromiumAccessibility = source.enable_chromium_accessibility;

  NSMutableArray<SHKeyNavBinding *> *bindings = [NSMutableArray array];
  for (const auto &metadata : keynav_actions) {
    SHKeyNavBinding *binding = [[SHKeyNavBinding alloc] init];
    binding.actionID = @(metadata.action_id);
    binding.displayName = @(metadata.display_name);
    NSMutableArray<NSString *> *sequences = [NSMutableArray array];
    if (const auto found = source.bindings.find(metadata.action_id); found != source.bindings.end()) {
      for (const auto &text : found->second) {
        [sequences addObject:string_from_std(text) ?: @""];
      }
    }
    binding.sequences = sequences;
    [bindings addObject:binding];
  }
  result.bindings = bindings;

  NSMutableArray<SHKeyNavAppRule *> *rules = [NSMutableArray array];
  for (const auto &rule : source.app_rules) {
    SHKeyNavAppRule *item = [[SHKeyNavAppRule alloc] init];
    item.match = string_from_std(rule.match) ?: @"";
    item.urlPattern = string_from_std(rule.url_pattern) ?: @"";
    item.mode = rule.mode == spacehound::settings::keynav_rule_mode::passthrough ? SHKeyNavRuleModePassthrough
                                                                                  : SHKeyNavRuleModeEnabled;
    item.passKeys = string_from_std(rule.pass_keys) ?: @"";
    [rules addObject:item];
  }
  result.appRules = rules;
  return result;
}

// The `keyboardNavigation` object to write: the fields the window edits laid
// over whatever the file had, so unknown fields (and bindings for actions a
// newer version knows) survive a save.
auto keynav_json(SHKeyNavSettings *settings, id existing) -> NSDictionary<NSString *, id> * {
  NSMutableDictionary<NSString *, id> *object =
      [existing isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)existing mutableCopy]
                                                     : [NSMutableDictionary dictionary];
  object[@"enabled"] = @(settings.enabled);
  object[@"hintCharacters"] = settings.hintCharacters ?: @"";
  object[@"scrollStep"] = @(settings.scrollStep);
  object[@"smoothScroll"] = @(settings.smoothScroll);
  object[@"newTabInBackground"] = @(settings.newTabInBackground);
  object[@"restoreCursorAfterClick"] = @(settings.restoreCursorAfterClick);
  object[@"uncertainFocus"] = settings.uncertainFocusNormal ? @"normal" : @"passthrough";
  object[@"enableChromiumAccessibility"] = @(settings.enableChromiumAccessibility);
  [object removeObjectForKey:@"showModeIndicator"];

  id existingBindings = object[@"bindings"];
  NSMutableDictionary<NSString *, id> *bindings =
      [existingBindings isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)existingBindings mutableCopy]
                                                             : [NSMutableDictionary dictionary];
  for (SHKeyNavBinding *binding in settings.bindings) {
    bindings[binding.actionID] = binding.sequences ?: @[];
  }
  object[@"bindings"] = bindings;

  NSMutableArray<NSDictionary<NSString *, id> *> *rules = [NSMutableArray array];
  for (SHKeyNavAppRule *rule in settings.appRules) {
    NSMutableDictionary<NSString *, id> *entry = [NSMutableDictionary dictionary];
    entry[@"match"] = trim_string(rule.match ?: @"");
    entry[@"mode"] = rule.mode == SHKeyNavRuleModePassthrough ? @"passthrough" : @"enabled";
    NSString *url = trim_string(rule.urlPattern ?: @"");
    if (url.length > 0) {
      entry[@"urlPattern"] = url;
    }
    if (rule.passKeys.length > 0) {
      entry[@"passKeys"] = rule.passKeys;
    }
    [rules addObject:entry];
  }
  object[@"appRules"] = rules;
  return object;
}

auto write_root(NSDictionary<NSString *, id> *root, NSURL *settingsURL, NSError **error) -> BOOL {
  NSData *settingsData = [NSJSONSerialization dataWithJSONObject:root
                                                         options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                           error:error];
  if (settingsData == nil) {
    return NO;
  }

  NSMutableData *mutableData = [settingsData mutableCopy];
  [mutableData appendData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]];
  return [mutableData writeToURL:settingsURL options:NSDataWritingAtomic error:error];
}

}  // namespace

@implementation SHHotkeyItem
@end

@implementation SHKeyNavAppRule

- (instancetype)init {
  self = [super init];
  if (self != nil) {
    _match = @"";
    _urlPattern = @"";
    _passKeys = @"";
  }
  return self;
}

- (id)copyWithZone:(NSZone *)zone {
  SHKeyNavAppRule *copy = [[SHKeyNavAppRule allocWithZone:zone] init];
  copy.match = self.match;
  copy.urlPattern = self.urlPattern;
  copy.mode = self.mode;
  copy.passKeys = self.passKeys;
  copy.builtin = self.builtin;
  copy.allBrowsers = self.allBrowsers;
  return copy;
}

@end

@implementation SHKeyNavBinding

- (id)copyWithZone:(NSZone *)zone {
  SHKeyNavBinding *copy = [[SHKeyNavBinding allocWithZone:zone] init];
  copy.actionID = self.actionID;
  copy.displayName = self.displayName;
  copy.sequences = self.sequences;
  return copy;
}

@end

@implementation SHKeyNavSettings
@end

@implementation SHSettingsDocument
@end

@implementation SHSettingsStore

+ (NSURL *)settingsFileURL:(NSError **)error {
  NSFileManager *fileManager = [NSFileManager defaultManager];
  NSURL *applicationSupportDirectory =
      [[fileManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask] firstObject];
  if (applicationSupportDirectory == nil) {
    if (error != NULL) {
      *error = [NSError errorWithDomain:NSCocoaErrorDomain
                                   code:NSFileNoSuchFileError
                               userInfo:@{NSLocalizedDescriptionKey : @"Application Support directory not found."}];
    }
    return nil;
  }

  NSURL *spaceHoundDirectory = [applicationSupportDirectory URLByAppendingPathComponent:@"SpaceHound"
                                                                              isDirectory:YES];
  if (![fileManager createDirectoryAtURL:spaceHoundDirectory
             withIntermediateDirectories:YES
                              attributes:nil
                                   error:error]) {
    return nil;
  }

  NSURL *settingsURL = [spaceHoundDirectory URLByAppendingPathComponent:@"settings.json"];
  if (![fileManager fileExistsAtPath:settingsURL.path]) {
    NSData *settingsData = [NSJSONSerialization dataWithJSONObject:make_default_settings_dictionary()
                                                           options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys
                                                             error:error];
    if (settingsData == nil) {
      return nil;
    }

    NSMutableData *mutableData = [settingsData mutableCopy];
    [mutableData appendData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]];
    if (![mutableData writeToURL:settingsURL options:NSDataWritingAtomic error:error]) {
      return nil;
    }
    os_log_info(SHLogSettings(), "Created default settings file");
  }

  return settingsURL;
}

+ (SHSettingsDocument *)loadDocument:(NSError **)error {
  NSURL *settingsURL = [self settingsFileURL:error];
  if (settingsURL == nil) {
    return nil;
  }

  const auto loaded = spacehound::settings::load(settings_file_path(settingsURL));
  if (!loaded.has_value()) {
    if (error != NULL) {
      NSString *message = loaded.error().message.empty()
                              ? @"Failed to load settings."
                              : string_from_std(loaded.error().message);
      *error = make_error(NSFileReadUnknownError, message);
    }
    return nil;
  }

  const spacehound::settings::document &parsed = *loaded;
  SHSettingsDocument *document = [[SHSettingsDocument alloc] init];
  document.version = string_from_std(parsed.version);
  document.workspaceWrap = parsed.workspace_wrap;
  document.displayWrap = parsed.display_wrap;
  document.trayScroll = parsed.tray_scroll;
  document.trayScrollInverted = parsed.tray_scroll_inverted;
  document.fastSwipe = parsed.fast_swipe;
  document.workspaceTargetsFocusedDisplay = parsed.workspace_targets_focused_display;
  document.moveCursorToTargetDisplay = parsed.move_cursor_to_target_display;

  NSMutableArray<SHHotkeyItem *> *hotkeys = [NSMutableArray arrayWithCapacity:std::size(known_hotkeys)];
  for (const auto &metadata : known_hotkeys) {
    SHHotkeyItem *item = [[SHHotkeyItem alloc] init];
    item.actionID = @(metadata.action_id);
    item.sectionTitle = @(metadata.section_title);
    item.displayName = @(metadata.display_name);
    item.key = @"";
    item.modifiersText = @"";
    item.enabled = NO;

    const auto hotkeyIt = parsed.hotkeys.find(metadata.action_id);
    if (hotkeyIt != parsed.hotkeys.end() && hotkeyIt->second.has_value()) {
      item.key = string_from_std(hotkeyIt->second->key);

      NSMutableArray<NSString *> *modifiers = [NSMutableArray arrayWithCapacity:hotkeyIt->second->modifiers.size()];
      for (const std::string &modifier : hotkeyIt->second->modifiers) {
        [modifiers addObject:string_from_std(modifier)];
      }
      item.modifiersText = [modifiers componentsJoinedByString:@", "];
      item.enabled = hotkeyIt->second->enabled;
    }

    [hotkeys addObject:item];
  }

  document.hotkeys = [hotkeys copy];
  document.keyboardNavigation = keynav_settings_from_core(parsed.keyboard_navigation);
  return document;
}

+ (BOOL)saveDocument:(SHSettingsDocument *)document error:(NSError **)error {
  NSURL *settingsURL = [self settingsFileURL:error];
  if (settingsURL == nil) {
    return NO;
  }

  NSMutableDictionary<NSString *, id> *root = mutable_root_dictionary(settingsURL, error);
  if (root == nil) {
    return NO;
  }

  NSMutableDictionary<NSString *, id> *hotkeys = nil;
  id hotkeysValue = root[@"hotkeys"];
  if (hotkeysValue == nil || [hotkeysValue isKindOfClass:[NSDictionary class]]) {
    hotkeys = hotkeysValue != nil ? [(NSDictionary *)hotkeysValue mutableCopy] : [NSMutableDictionary dictionary];
  } else {
    if (error != NULL) {
      *error = make_error(settings_store_error_invalid_hotkeys,
                          @"The hotkeys field must be a JSON object.");
    }
    return NO;
  }

  for (SHHotkeyItem *item in document.hotkeys) {
    NSString *key = trim_string(item.key ?: @"");
    NSArray<NSString *> *modifiers = normalized_modifiers(item.modifiersText ?: @"", error);
    if (modifiers == nil) {
      return NO;
    }

    if (item.enabled && key.length == 0) {
      if (error != NULL) {
        *error = make_error(
            settings_store_error_invalid_hotkey,
            [NSString stringWithFormat:@"Hotkey \"%@\" must have a key when enabled.",
                                       item.displayName]);
      }
      return NO;
    }

    if (key.length == 0 && modifiers.count > 0) {
      if (error != NULL) {
        *error = make_error(
            settings_store_error_invalid_hotkey,
            [NSString stringWithFormat:@"Hotkey \"%@\" cannot have modifiers without a key.",
                                       item.displayName]);
      }
      return NO;
    }

    if (key.length == 0) {
      hotkeys[item.actionID] = NSNull.null;
      continue;
    }

    hotkeys[item.actionID] = @{
      @"key" : key,
      @"modifiers" : modifiers,
      @"enabled" : @(item.enabled),
    };
  }

  root[@"version"] = document.version.length > 0 ? document.version : @"1.0";
  root[@"workspaceWrap"] = @(document.workspaceWrap);
  root[@"displayWrap"] = @(document.displayWrap);
  root[@"trayScroll"] = @(document.trayScroll);
  root[@"trayScrollInverted"] = @(document.trayScrollInverted);
  root[@"fastSwipe"] = @(document.fastSwipe);
  root[@"workspaceTargetsFocusedDisplay"] = @(document.workspaceTargetsFocusedDisplay);
  root[@"moveCursorToTargetDisplay"] = @(document.moveCursorToTargetDisplay);
  [root removeObjectForKey:@"telemetryEnabled"];
  // Retired before release.
  [hotkeys removeObjectForKey:@"keynav_toggle"];
  [hotkeys removeObjectForKey:@"keynav_exit_text_field"];
  root[@"hotkeys"] = hotkeys;
  if (document.keyboardNavigation != nil) {
    root[@"keyboardNavigation"] = keynav_json(document.keyboardNavigation, root[@"keyboardNavigation"]);
  }

  return write_root(root, settingsURL, error);
}

+ (BOOL)setKeyboardNavigationEnabled:(BOOL)enabled error:(NSError **)error {
  NSURL *settingsURL = [self settingsFileURL:error];
  if (settingsURL == nil) {
    return NO;
  }
  NSMutableDictionary<NSString *, id> *root = mutable_root_dictionary(settingsURL, error);
  if (root == nil) {
    return NO;
  }
  id existing = root[@"keyboardNavigation"];
  NSMutableDictionary<NSString *, id> *object =
      [existing isKindOfClass:[NSDictionary class]] ? [(NSDictionary *)existing mutableCopy]
                                                     : [NSMutableDictionary dictionary];
  object[@"enabled"] = @(enabled);
  root[@"keyboardNavigation"] = object;
  return write_root(root, settingsURL, error);
}

+ (nullable NSString *)displayStringForHotkey:(SHHotkeyItem *)item {
  if (item == nil || !item.enabled || item.key.length == 0) {
    return nil;
  }
  NSMutableString *result = [NSMutableString string];
  NSArray<NSString *> *modifiers = normalized_modifiers(item.modifiersText ?: @"", NULL) ?: @[];
  // The usual macOS order: Control, Option, Shift, Command.
  for (NSString *name in @[ @"ctrl", @"option", @"shift", @"cmd" ]) {
    if ([modifiers containsObject:name]) {
      [result appendString:@{@"ctrl" : @"⌃", @"option" : @"⌥", @"shift" : @"⇧", @"cmd" : @"⌘"}[name]];
    }
  }
  NSDictionary<NSString *, NSString *> *glyphs = @{
    @"tab" : @"⇥", @"space" : @"Space", @"return" : @"↩", @"enter" : @"↩", @"escape" : @"⎋", @"esc" : @"⎋",
    @"delete" : @"⌫", @"backspace" : @"⌫", @"left" : @"←", @"right" : @"→", @"up" : @"↑", @"down" : @"↓",
  };
  [result appendString:glyphs[item.key.lowercaseString] ?: item.key.uppercaseString];
  return result;
}

+ (NSArray<SHKeyNavAppRule *> *)builtinKeyNavRules {
  namespace keynav = spacehound::keynav;
  const auto browsers = keynav::browser_bundle_ids();
  auto is_browser = [&](const std::string &match) {
    for (const auto id : browsers) {
      if (id == match) {
        return true;
      }
    }
    return false;
  };

  NSMutableArray<SHKeyNavAppRule *> *rules = [NSMutableArray array];
  std::set<std::string> folded_patterns;
  for (const auto &rule : keynav::builtin_rules()) {
    const bool browser_url_rule = !rule.url_pattern.empty() && is_browser(rule.match);
    if (browser_url_rule && !folded_patterns.insert(rule.url_pattern).second) {
      continue;
    }
    SHKeyNavAppRule *item = [[SHKeyNavAppRule alloc] init];
    item.match = browser_url_rule ? @"" : (string_from_std(rule.match) ?: @"");
    item.urlPattern = string_from_std(rule.url_pattern) ?: @"";
    item.mode = rule.mode == keynav::app_mode::passthrough ? SHKeyNavRuleModePassthrough : SHKeyNavRuleModeEnabled;
    item.passKeys = string_from_std(keynav::encode_utf8(rule.pass_keys)) ?: @"";
    item.builtin = YES;
    item.allBrowsers = browser_url_rule;
    [rules addObject:item];
  }
  return rules;
}

+ (NSInteger)minimumScrollStep {
  return spacehound::settings::min_scroll_step;
}

+ (NSInteger)maximumScrollStep {
  return spacehound::settings::max_scroll_step;
}

+ (BOOL)isValidHintCharacters:(NSString *)text {
  return spacehound::settings::is_valid_hint_characters(text.UTF8String ?: "");
}

+ (NSDictionary<NSString *, NSString *> *)keyNavBindingProblems:(NSArray<SHKeyNavBinding *> *)bindings {
  namespace keynav = spacehound::keynav;
  NSMutableDictionary<NSString *, NSString *> *problems = [NSMutableDictionary dictionary];
  NSMutableDictionary<NSString *, NSString *> *names = [NSMutableDictionary dictionary];
  std::vector<keynav::binding> candidates;
  for (SHKeyNavBinding *binding in bindings) {
    names[binding.actionID] = binding.displayName;
    const auto act = keynav::parse_action_id(binding.actionID.UTF8String ?: "");
    if (!act) {
      continue;
    }
    for (NSString *text in binding.sequences) {
      auto keys = keynav::decode_utf8(text.UTF8String ?: "");
      if (!keys) {
        problems[binding.actionID] = @"Not valid text.";
        continue;
      }
      candidates.push_back(keynav::binding{.act = *act, .keys = std::move(*keys)});
    }
  }
  // The runtime builds its keymap in action order; so does this.
  std::stable_sort(candidates.begin(), candidates.end(), [](const keynav::binding &left, const keynav::binding &right) {
    return static_cast<int>(left.act) < static_cast<int>(right.act);
  });

  std::vector<keynav::rejected_binding> rejected;
  (void)keynav::keymap::build(candidates, &rejected);
  for (const auto &entry : rejected) {
    NSString *actionID = string_from_std(entry.action_id);
    NSString *keys = string_from_std(entry.keys) ?: @"";
    NSString *message = nil;
    if (entry.reason == "too long") {
      message = [NSString stringWithFormat:@"“%@” is too long: use one or two keys.", keys];
    } else if (entry.reason == "not printable") {
      message = [NSString stringWithFormat:@"“%@” has a key that can't be typed.", keys];
    } else if (entry.reason.starts_with("duplicate of ")) {
      NSString *other = names[string_from_std(entry.reason.substr(13))] ?: @"another action";
      message = [NSString stringWithFormat:@"“%@” is already used by “%@”.", keys, other];
    } else if (entry.reason.starts_with("prefix conflict with ")) {
      NSString *other = names[string_from_std(entry.reason.substr(21))] ?: @"another action";
      message = [NSString stringWithFormat:@"“%@” clashes with a key of “%@”: one can't start the other.",
                                           keys, other];
    } else {
      message = [NSString stringWithFormat:@"“%@” can't be used.", keys];
    }
    if (problems[actionID] == nil) {
      problems[actionID] = message;
    }
  }
  return problems;
}

@end
