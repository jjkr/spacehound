// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#import "SHKeyNavSettingsSection.h"

#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

#import "SHLogging.h"
#import "SHSettingsStore.h"

namespace {

constexpr CGFloat kRowInsetX = 14.0;
constexpr CGFloat kRowInsetY = 9.0;
constexpr CGFloat kRulesTableHeight = 230.0;

NSString *const kColumnApp = @"app";
NSString *const kColumnWebsite = @"website";
NSString *const kColumnMode = @"mode";
NSString *const kColumnPassKeys = @"passKeys";

auto split_sequences(NSString *text) -> NSArray<NSString *> * {
  NSMutableArray<NSString *> *result = [NSMutableArray array];
  for (NSString *part in [text componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet]) {
    if (part.length > 0) {
      [result addObject:part];
    }
  }
  return result;
}

auto small_label(NSString *text) -> NSTextField * {
  NSTextField *label = [NSTextField labelWithString:text];
  label.translatesAutoresizingMaskIntoConstraints = NO;
  label.font = [NSFont systemFontOfSize:11.0];
  label.textColor = NSColor.secondaryLabelColor;
  label.lineBreakMode = NSLineBreakByWordWrapping;
  label.maximumNumberOfLines = 0;
  [label setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                  forOrientation:NSLayoutConstraintOrientationHorizontal];
  return label;
}

}  // namespace

// What one row of the rules table shows and edits.
@interface SHKeyNavRuleRow : NSObject
@property(nonatomic, strong) SHKeyNavAppRule *rule;
@property(nonatomic, assign) BOOL overridden;
@end

@implementation SHKeyNavRuleRow
@end

@interface SHKeyNavSettingsSection ()

@property(nonatomic, weak) id<SHSettingsRowFactory> factory;
@property(nonatomic, copy, readwrite) NSArray<NSView *> *sectionViews;
@property(nonatomic, copy, readwrite) NSArray<NSView *> *headerViews;
@property(nonatomic, copy, readwrite) NSArray<NSView *> *advancedRows;

@property(nonatomic, strong) NSSwitch *enabledSwitch;
@property(nonatomic, strong) NSTextField *hintCharactersField;
@property(nonatomic, strong) NSTextField *hintCharactersNote;
@property(nonatomic, strong) NSSlider *scrollStepSlider;
@property(nonatomic, strong) NSTextField *scrollStepValue;
@property(nonatomic, strong) NSSwitch *smoothScrollSwitch;
@property(nonatomic, strong) NSSwitch *backgroundTabsSwitch;
@property(nonatomic, strong) NSSwitch *restoreCursorSwitch;
@property(nonatomic, strong) NSSwitch *uncertainFocusNormalSwitch;
@property(nonatomic, strong) NSSwitch *chromiumAccessibilitySwitch;

// Holds the keys card, rebuilt on each load (the actions are fixed, but a
// binding with a space can't be edited here).
@property(nonatomic, strong) NSView *keysContainer;
@property(nonatomic, copy) NSArray<SHKeyNavBinding *> *bindings;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSTextField *> *bindingFields;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSTextField *> *bindingNotes;

@property(nonatomic, strong) NSMutableArray<SHKeyNavAppRule *> *userRules;
@property(nonatomic, copy) NSArray<SHKeyNavAppRule *> *builtinRules;
@property(nonatomic, copy) NSArray<SHKeyNavRuleRow *> *ruleRows;
@property(nonatomic, strong) NSTableView *rulesTable;
@property(nonatomic, strong) NSSegmentedControl *rulesButtons;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSArray *> *appInfoCache;

@end

@implementation SHKeyNavSettingsSection

- (instancetype)initWithRowFactory:(id<SHSettingsRowFactory>)factory {
  self = [super init];
  if (self == nil) {
    return nil;
  }
  _factory = factory;
  _bindings = @[];
  _bindingFields = [NSMutableDictionary dictionary];
  _bindingNotes = [NSMutableDictionary dictionary];
  _userRules = [NSMutableArray array];
  _builtinRules = [SHSettingsStore builtinKeyNavRules];
  _ruleRows = @[];
  _appInfoCache = [NSMutableDictionary dictionary];
  [self buildViews];
  return self;
}

#pragma mark - Building

- (void)buildViews {
  id<SHSettingsRowFactory> factory = self.factory;

  self.enabledSwitch = [self makeSwitch];
  self.smoothScrollSwitch = [self makeSwitch];
  self.backgroundTabsSwitch = [self makeSwitch];
  self.restoreCursorSwitch = [self makeSwitch];
  self.uncertainFocusNormalSwitch = [self makeSwitch];
  self.chromiumAccessibilitySwitch = [self makeSwitch];

  self.hintCharactersField = [NSTextField textFieldWithString:@""];
  self.hintCharactersField.translatesAutoresizingMaskIntoConstraints = NO;
  self.hintCharactersField.font = [NSFont monospacedSystemFontOfSize:12.0 weight:NSFontWeightRegular];
  self.hintCharactersField.delegate = self;
  [self.hintCharactersField.widthAnchor constraintEqualToConstant:170.0].active = YES;
  self.hintCharactersNote = small_label(@"");

  self.scrollStepSlider = [NSSlider sliderWithValue:60.0
                                           minValue:(double)[SHSettingsStore minimumScrollStep]
                                           maxValue:(double)[SHSettingsStore maximumScrollStep]
                                             target:self
                                             action:@selector(scrollStepChanged:)];
  self.scrollStepSlider.translatesAutoresizingMaskIntoConstraints = NO;
  self.scrollStepSlider.continuous = YES;
  [self.scrollStepSlider.widthAnchor constraintEqualToConstant:170.0].active = YES;
  self.scrollStepValue = [NSTextField labelWithString:@""];
  self.scrollStepValue.translatesAutoresizingMaskIntoConstraints = NO;
  self.scrollStepValue.font = [NSFont monospacedDigitSystemFontOfSize:11.0 weight:NSFontWeightRegular];
  self.scrollStepValue.textColor = NSColor.secondaryLabelColor;
  self.scrollStepValue.alignment = NSTextAlignmentRight;
  [self.scrollStepValue.widthAnchor constraintEqualToConstant:44.0].active = YES;
  NSStackView *scrollControl = [NSStackView stackViewWithViews:@[ self.scrollStepValue, self.scrollStepSlider ]];
  scrollControl.translatesAutoresizingMaskIntoConstraints = NO;
  scrollControl.spacing = 8.0;

  NSArray<NSView *> *mainRows = @[
    [factory toggleRowForSwitch:self.enabledSwitch
                          title:@"Enable Keyboard Navigation"
                       subtitle:@"Scroll with j and k, and press o to click with link hints, in any app. "
                                @"Keys go to the app as usual while you type in a text field."],
    [self rowWithTitle:@"Hint characters"
              subtitle:nil
                  note:self.hintCharactersNote
               control:self.hintCharactersField],
    [self rowWithTitle:@"Scroll distance"
              subtitle:@"How far j and k move, in points."
                  note:nil
               control:scrollControl],
    [factory toggleRowForSwitch:self.smoothScrollSwitch
                          title:@"Smooth scrolling"
                       subtitle:@"Animate each step instead of jumping."],
    [factory toggleRowForSwitch:self.backgroundTabsSwitch
                          title:@"Open new tabs in the background"
                       subtitle:@"With F, stay on the current page while the link opens in a new tab."],
    [factory toggleRowForSwitch:self.restoreCursorSwitch
                          title:@"Put the pointer back after a click"
                       subtitle:@"Link hints move the pointer to click; return it to where it was."],
  ];
  SHCardView *mainCard = [factory cardWithRows:mainRows];

  // Keys: one row per action, in the runtime's order.
  NSView *keysCardPlaceholder = [[NSView alloc] initWithFrame:NSZeroRect];
  keysCardPlaceholder.translatesAutoresizingMaskIntoConstraints = NO;
  self.keysContainer = keysCardPlaceholder;

  SHCardView *rulesCard = [factory cardWithRows:@[ [self rulesTableRow] ]];

  NSView *mainHeader =
      [factory groupHeaderTitle:@"Keyboard Navigation"
                       subtitle:@"Vim-style keys for every app. Hotkeys that show link hints, scroll, or "
                                @"leave insert mode or a text field are under Hotkeys."];
  NSView *keysHeader =
      [factory groupHeaderTitle:@"Keyboard Navigation Keys"
                       subtitle:@"Typed with no modifier keys. A key can be one or two characters, such as gg; "
                                @"separate alternatives with spaces. Leave a field empty to turn that action off."];
  NSView *rulesHeader =
      [factory groupHeaderTitle:@"Keyboard Navigation App Rules"
                       subtitle:@"Turn Keyboard Navigation off in an app or on a website, or let some keys "
                                @"through to it. Your rules come first. Built-in rules turn it off in "
                                @"terminals, code editors, remote desktops, Google Docs, and Figma."];

  self.sectionViews = @[ mainHeader, mainCard, keysHeader, keysCardPlaceholder, rulesHeader, rulesCard ];
  self.headerViews = @[ mainHeader, keysHeader, rulesHeader ];

  self.advancedRows = @[
    [factory toggleRowForSwitch:self.uncertainFocusNormalSwitch
                          title:@"Use navigation keys when focus is unknown"
                       subtitle:@"When an app doesn't report what has focus, Keyboard Navigation normally "
                                @"lets keys through in case you're typing. Turn this on to use j, k, and o "
                                @"there anyway."],
    [factory toggleRowForSwitch:self.chromiumAccessibilitySwitch
                          title:@"Turn on accessibility in Chrome and Electron apps"
                       subtitle:@"Lets Keyboard Navigation find links and text fields in apps such as "
                                @"Chrome, Slack, and Obsidian. Those apps use a little more memory, and "
                                @"window managers may move Chrome's windows more slowly."],
  ];
}

- (NSSwitch *)makeSwitch {
  NSSwitch *toggle = [self.factory makeSwitch];
  toggle.target = self;
  toggle.action = @selector(controlChanged:);
  return toggle;
}

// Title (and an optional subtitle and note) on the left, a control on the right.
- (NSView *)rowWithTitle:(NSString *)title
                subtitle:(nullable NSString *)subtitle
                    note:(nullable NSTextField *)note
                 control:(NSView *)control {
  NSView *row = [[NSView alloc] initWithFrame:NSZeroRect];
  row.translatesAutoresizingMaskIntoConstraints = NO;

  NSStackView *text = [[NSStackView alloc] initWithFrame:NSZeroRect];
  text.translatesAutoresizingMaskIntoConstraints = NO;
  text.orientation = NSUserInterfaceLayoutOrientationVertical;
  text.alignment = NSLayoutAttributeLeading;
  text.spacing = 2.0;
  NSTextField *titleLabel = [NSTextField labelWithString:title];
  titleLabel.font = [NSFont systemFontOfSize:13.0];
  [text addArrangedSubview:titleLabel];
  if (subtitle.length > 0) {
    [text addArrangedSubview:small_label(subtitle)];
  }
  if (note != nil) {
    [text addArrangedSubview:note];
  }
  [text setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                 forOrientation:NSLayoutConstraintOrientationHorizontal];

  control.translatesAutoresizingMaskIntoConstraints = NO;
  [row addSubview:text];
  [row addSubview:control];
  [NSLayoutConstraint activateConstraints:@[
    [text.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:kRowInsetX],
    [text.topAnchor constraintEqualToAnchor:row.topAnchor constant:kRowInsetY],
    [text.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-kRowInsetY],
    [control.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-kRowInsetX],
    [control.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
    [control.leadingAnchor constraintGreaterThanOrEqualToAnchor:text.trailingAnchor constant:12.0],
    [control.topAnchor constraintGreaterThanOrEqualToAnchor:row.topAnchor constant:kRowInsetY],
  ]];
  return row;
}

- (void)rebuildKeysCard {
  NSView *container = self.keysContainer;
  for (NSView *view in [container.subviews copy]) {
    [view removeFromSuperview];
  }
  [self.bindingFields removeAllObjects];
  [self.bindingNotes removeAllObjects];

  NSMutableArray<NSView *> *rows = [NSMutableArray array];
  for (SHKeyNavBinding *binding in self.bindings) {
    NSTextField *field = [NSTextField textFieldWithString:[binding.sequences componentsJoinedByString:@" "]];
    field.font = [NSFont monospacedSystemFontOfSize:12.0 weight:NSFontWeightRegular];
    field.placeholderString = @"Off";
    field.delegate = self;
    [field.widthAnchor constraintEqualToConstant:120.0].active = YES;
    // A sequence with a space in it can't be written as space-separated
    // text, so leave such an action to settings.json.
    BOOL hasSpace = NO;
    for (NSString *sequence in binding.sequences) {
      hasSpace = hasSpace || [sequence rangeOfCharacterFromSet:NSCharacterSet.whitespaceCharacterSet].location != NSNotFound;
    }
    if (hasSpace) {
      field.editable = NO;
      field.enabled = NO;
      field.toolTip = @"Uses the space bar; change it in settings.json.";
    }

    NSTextField *note = small_label(@"");
    note.textColor = NSColor.systemRedColor;
    note.hidden = YES;
    self.bindingFields[binding.actionID] = field;
    self.bindingNotes[binding.actionID] = note;
    [rows addObject:[self rowWithTitle:binding.displayName subtitle:nil note:note control:field]];
  }

  NSView *card = (NSView *)[self.factory cardWithRows:rows];
  card.translatesAutoresizingMaskIntoConstraints = NO;
  [container addSubview:card];
  [NSLayoutConstraint activateConstraints:@[
    [card.leadingAnchor constraintEqualToAnchor:container.leadingAnchor],
    [card.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
    [card.topAnchor constraintEqualToAnchor:container.topAnchor],
    [card.bottomAnchor constraintEqualToAnchor:container.bottomAnchor],
  ]];
}

- (NSView *)rulesTableRow {
  NSTableView *table = [[NSTableView alloc] initWithFrame:NSZeroRect];
  table.style = NSTableViewStylePlain;
  table.allowsMultipleSelection = YES;
  table.usesAlternatingRowBackgroundColors = YES;
  table.rowHeight = 24.0;
  table.intercellSpacing = NSMakeSize(8.0, 2.0);
  table.columnAutoresizingStyle = NSTableViewFirstColumnOnlyAutoresizingStyle;
  table.dataSource = self;
  table.delegate = self;

  struct column_spec {
    NSString *identifier;
    NSString *title;
    CGFloat width;
  };
  const column_spec columns[] = {
      {kColumnApp, @"App", 180.0},
      {kColumnWebsite, @"Website", 140.0},
      {kColumnMode, @"Navigation", 80.0},
      {kColumnPassKeys, @"Keys Let Through", 110.0},
  };
  for (const auto &spec : columns) {
    NSTableColumn *column = [[NSTableColumn alloc] initWithIdentifier:spec.identifier];
    column.title = spec.title;
    column.width = spec.width;
    column.minWidth = 60.0;
    [table addTableColumn:column];
  }
  self.rulesTable = table;

  NSScrollView *scroll = [[NSScrollView alloc] initWithFrame:NSZeroRect];
  scroll.translatesAutoresizingMaskIntoConstraints = NO;
  scroll.hasVerticalScroller = YES;
  scroll.autohidesScrollers = YES;
  scroll.borderType = NSNoBorder;
  scroll.documentView = table;

  self.rulesButtons = [NSSegmentedControl segmentedControlWithImages:@[
    [NSImage imageWithSystemSymbolName:@"plus" accessibilityDescription:@"Add a rule"],
    [NSImage imageWithSystemSymbolName:@"minus" accessibilityDescription:@"Remove the selected rules"],
  ]
                                                         trackingMode:NSSegmentSwitchTrackingMomentary
                                                               target:self
                                                               action:@selector(rulesButtonClicked:)];
  self.rulesButtons.translatesAutoresizingMaskIntoConstraints = NO;
  self.rulesButtons.segmentStyle = NSSegmentStyleSmallSquare;

  NSTextField *hint = small_label(@"Built-in rules can't be removed. To change one, select it and "
                                  @"choose Override from the + menu.");

  NSView *row = [[NSView alloc] initWithFrame:NSZeroRect];
  row.translatesAutoresizingMaskIntoConstraints = NO;
  [row addSubview:scroll];
  [row addSubview:self.rulesButtons];
  [row addSubview:hint];
  [NSLayoutConstraint activateConstraints:@[
    [scroll.topAnchor constraintEqualToAnchor:row.topAnchor constant:1.0],
    [scroll.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:1.0],
    [scroll.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-1.0],
    [scroll.heightAnchor constraintEqualToConstant:kRulesTableHeight],
    [self.rulesButtons.topAnchor constraintEqualToAnchor:scroll.bottomAnchor constant:8.0],
    [self.rulesButtons.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:kRowInsetX],
    [self.rulesButtons.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-8.0],
    [hint.leadingAnchor constraintEqualToAnchor:self.rulesButtons.trailingAnchor constant:12.0],
    [hint.centerYAnchor constraintEqualToAnchor:self.rulesButtons.centerYAnchor],
    [hint.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor constant:-kRowInsetX],
  ]];
  return row;
}

#pragma mark - Loading and saving

- (void)loadSettings:(SHKeyNavSettings *)settings {
  self.enabledSwitch.state = settings.enabled ? NSControlStateValueOn : NSControlStateValueOff;
  self.hintCharactersField.stringValue = settings.hintCharacters ?: @"";
  self.scrollStepSlider.integerValue = settings.scrollStep;
  self.smoothScrollSwitch.state = settings.smoothScroll ? NSControlStateValueOn : NSControlStateValueOff;
  self.backgroundTabsSwitch.state =
      settings.newTabInBackground ? NSControlStateValueOn : NSControlStateValueOff;
  self.restoreCursorSwitch.state = settings.restoreCursorAfterClick ? NSControlStateValueOn : NSControlStateValueOff;
  self.uncertainFocusNormalSwitch.state =
      settings.uncertainFocusNormal ? NSControlStateValueOn : NSControlStateValueOff;
  self.chromiumAccessibilitySwitch.state =
      settings.enableChromiumAccessibility ? NSControlStateValueOn : NSControlStateValueOff;

  NSMutableArray<SHKeyNavBinding *> *bindings = [NSMutableArray array];
  for (SHKeyNavBinding *binding in settings.bindings) {
    [bindings addObject:[binding copy]];
  }
  self.bindings = bindings;
  [self rebuildKeysCard];

  [self.userRules removeAllObjects];
  for (SHKeyNavAppRule *rule in settings.appRules) {
    [self.userRules addObject:[rule copy]];
  }
  [self reloadRules];
  [self refreshDerivedState];
}

- (SHKeyNavSettings *)currentSettings {
  SHKeyNavSettings *settings = [[SHKeyNavSettings alloc] init];
  settings.enabled = self.enabledSwitch.state == NSControlStateValueOn;
  settings.hintCharacters = self.hintCharactersField.stringValue;
  settings.scrollStep = self.scrollStepSlider.integerValue;
  settings.smoothScroll = self.smoothScrollSwitch.state == NSControlStateValueOn;
  settings.newTabInBackground = self.backgroundTabsSwitch.state == NSControlStateValueOn;
  settings.restoreCursorAfterClick = self.restoreCursorSwitch.state == NSControlStateValueOn;
  settings.uncertainFocusNormal = self.uncertainFocusNormalSwitch.state == NSControlStateValueOn;
  settings.enableChromiumAccessibility = self.chromiumAccessibilitySwitch.state == NSControlStateValueOn;
  settings.bindings = [self currentBindings];
  settings.appRules = [[NSArray alloc] initWithArray:self.userRules copyItems:YES];
  return settings;
}

// The bindings as the fields show them now.
- (NSArray<SHKeyNavBinding *> *)currentBindings {
  NSMutableArray<SHKeyNavBinding *> *result = [NSMutableArray array];
  for (SHKeyNavBinding *binding in self.bindings) {
    SHKeyNavBinding *copy = [binding copy];
    NSTextField *field = self.bindingFields[binding.actionID];
    if (field != nil && field.isEditable) {
      copy.sequences = split_sequences(field.stringValue);
    }
    [result addObject:copy];
  }
  return result;
}

- (id)snapshot {
  NSMutableArray *bindings = [NSMutableArray array];
  for (SHKeyNavBinding *binding in [self currentBindings]) {
    [bindings addObject:@[ binding.actionID, binding.sequences ]];
  }
  NSMutableArray *rules = [NSMutableArray array];
  for (SHKeyNavAppRule *rule in self.userRules) {
    [rules addObject:@[ rule.match, rule.urlPattern, @(rule.mode), rule.passKeys ]];
  }
  return @[
    @(self.enabledSwitch.state == NSControlStateValueOn),
    self.hintCharactersField.stringValue,
    @(self.scrollStepSlider.integerValue),
    @(self.smoothScrollSwitch.state == NSControlStateValueOn),
    @(self.backgroundTabsSwitch.state == NSControlStateValueOn),
    @(self.restoreCursorSwitch.state == NSControlStateValueOn),
    @(self.uncertainFocusNormalSwitch.state == NSControlStateValueOn),
    @(self.chromiumAccessibilitySwitch.state == NSControlStateValueOn),
    bindings,
    rules,
  ];
}

- (nullable NSString *)validationError {
  if (![SHSettingsStore isValidHintCharacters:self.hintCharactersField.stringValue]) {
    return @"Keyboard Navigation's hint characters need at least two different keys, with no capital "
           @"letters or spaces.";
  }
  if ([SHSettingsStore keyNavBindingProblems:[self currentBindings]].count > 0) {
    return @"Some Keyboard Navigation keys clash or can't be used. Fix the ones marked in red.";
  }
  return nil;
}

- (void)setEnabledFromOutside:(BOOL)enabled {
  self.enabledSwitch.state = enabled ? NSControlStateValueOn : NSControlStateValueOff;
}

#pragma mark - Editing

- (void)controlChanged:(id)sender {
  (void)sender;
  [self refreshDerivedState];
  if (self.onChange != nil) {
    self.onChange();
  }
}

- (void)scrollStepChanged:(id)sender {
  // Whole steps of 5 points read better than 61, 62, …
  const NSInteger step = (NSInteger)(round(self.scrollStepSlider.doubleValue / 5.0) * 5.0);
  self.scrollStepSlider.integerValue = step;
  [self controlChanged:sender];
}

- (void)controlTextDidChange:(NSNotification *)notification {
  NSTextField *field = notification.object;
  if (field.superview != nil && [self.rulesTable rowForView:field] >= 0) {
    [self ruleFieldChanged:field];
    return;
  }
  [self controlChanged:field];
}

// The scroll value label and the red notes under invalid fields.
- (void)refreshDerivedState {
  self.scrollStepValue.stringValue = [NSString stringWithFormat:@"%ld pt", (long)self.scrollStepSlider.integerValue];

  const BOOL hintsValid = [SHSettingsStore isValidHintCharacters:self.hintCharactersField.stringValue];
  self.hintCharactersNote.stringValue =
      hintsValid ? @"Labels use these keys, easiest to reach first."
                 : @"Use at least two different keys, with no capital letters or spaces.";
  self.hintCharactersNote.textColor = hintsValid ? NSColor.secondaryLabelColor : NSColor.systemRedColor;

  NSDictionary<NSString *, NSString *> *problems = [SHSettingsStore keyNavBindingProblems:[self currentBindings]];
  for (NSString *actionID in self.bindingNotes) {
    NSTextField *note = self.bindingNotes[actionID];
    NSString *problem = problems[actionID];
    note.stringValue = problem ?: @"";
    note.hidden = problem == nil;
  }
}

#pragma mark - App rules

- (void)reloadRules {
  NSMutableSet<NSString *> *userKeys = [NSMutableSet set];
  for (SHKeyNavAppRule *rule in self.userRules) {
    [userKeys addObject:[NSString stringWithFormat:@"%@\n%@", rule.match.lowercaseString,
                                                   rule.urlPattern.lowercaseString]];
  }
  NSMutableArray<SHKeyNavRuleRow *> *rows = [NSMutableArray array];
  for (SHKeyNavAppRule *rule in self.userRules) {
    SHKeyNavRuleRow *row = [[SHKeyNavRuleRow alloc] init];
    row.rule = rule;
    [rows addObject:row];
  }
  for (SHKeyNavAppRule *rule in self.builtinRules) {
    SHKeyNavRuleRow *row = [[SHKeyNavRuleRow alloc] init];
    row.rule = rule;
    row.overridden = !rule.allBrowsers &&
                     [userKeys containsObject:[NSString stringWithFormat:@"%@\n%@", rule.match.lowercaseString,
                                                                         rule.urlPattern.lowercaseString]];
    [rows addObject:row];
  }
  self.ruleRows = rows;
  [self.rulesTable reloadData];
  [self refreshRuleButtons];
}

- (void)refreshRuleButtons {
  BOOL removable = NO;
  for (NSUInteger index = self.rulesTable.selectedRowIndexes.firstIndex; index != NSNotFound;
       index = [self.rulesTable.selectedRowIndexes indexGreaterThanIndex:index]) {
    removable = removable || (index < self.ruleRows.count && !self.ruleRows[index].rule.builtin);
  }
  [self.rulesButtons setEnabled:removable forSegment:1];
}

- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
  (void)tableView;
  return (NSInteger)self.ruleRows.count;
}

- (void)tableViewSelectionDidChange:(NSNotification *)notification {
  (void)notification;
  [self refreshRuleButtons];
}

// Name and icon for a bundle id: {name, icon}.
- (NSArray *)appInfoForMatch:(SHKeyNavAppRule *)rule {
  if (rule.allBrowsers) {
    NSImage *globe = [NSImage imageWithSystemSymbolName:@"globe" accessibilityDescription:nil];
    return @[ @"Web browsers", globe ];
  }
  NSArray *cached = self.appInfoCache[rule.match];
  if (cached != nil) {
    return cached;
  }
  NSString *name = rule.match;
  NSImage *icon = [NSWorkspace.sharedWorkspace iconForContentType:UTTypeApplicationBundle];
  if (![rule.match hasSuffix:@"*"]) {
    NSURL *url = [NSWorkspace.sharedWorkspace URLForApplicationWithBundleIdentifier:rule.match];
    if (url != nil) {
      name = [[NSFileManager.defaultManager displayNameAtPath:url.path] stringByDeletingPathExtension];
      icon = [NSWorkspace.sharedWorkspace iconForFile:url.path];
    }
  }
  NSArray *info = @[ name ?: rule.match, icon ];
  self.appInfoCache[rule.match] = info;
  return info;
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)rowIndex {
  (void)tableView;
  if (rowIndex < 0 || rowIndex >= (NSInteger)self.ruleRows.count) {
    return nil;
  }
  SHKeyNavRuleRow *row = self.ruleRows[(NSUInteger)rowIndex];
  SHKeyNavAppRule *rule = row.rule;
  NSColor *textColor = rule.builtin ? NSColor.secondaryLabelColor : NSColor.labelColor;
  NSString *identifier = tableColumn.identifier;

  if ([identifier isEqualToString:kColumnApp]) {
    NSArray *info = [self appInfoForMatch:rule];
    NSTableCellView *cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
    NSImageView *image = [NSImageView imageViewWithImage:info[1]];
    image.translatesAutoresizingMaskIntoConstraints = NO;
    image.imageScaling = NSImageScaleProportionallyUpOrDown;
    NSString *title = info[0];
    if (rule.builtin) {
      title = [NSString stringWithFormat:@"%@ · %@", title, row.overridden ? @"Overridden" : @"Built-in"];
    }
    NSTextField *label = [NSTextField labelWithString:title];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.textColor = textColor;
    label.lineBreakMode = NSLineBreakByTruncatingTail;
    label.toolTip = rule.allBrowsers ? @"Safari, Chrome, Firefox, Edge, Arc, and other browsers" : rule.match;
    [label setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                    forOrientation:NSLayoutConstraintOrientationHorizontal];
    [cell addSubview:image];
    [cell addSubview:label];
    cell.imageView = image;
    cell.textField = label;
    [NSLayoutConstraint activateConstraints:@[
      [image.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor constant:2.0],
      [image.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
      [image.widthAnchor constraintEqualToConstant:16.0],
      [image.heightAnchor constraintEqualToConstant:16.0],
      [label.leadingAnchor constraintEqualToAnchor:image.trailingAnchor constant:6.0],
      [label.trailingAnchor constraintLessThanOrEqualToAnchor:cell.trailingAnchor],
      [label.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
    ]];
    return cell;
  }

  if ([identifier isEqualToString:kColumnMode]) {
    NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    popup.controlSize = NSControlSizeSmall;
    popup.font = [NSFont systemFontOfSize:NSFont.smallSystemFontSize];
    popup.bordered = NO;
    [popup addItemsWithTitles:@[ @"On", @"Off" ]];
    [popup selectItemAtIndex:rule.mode == SHKeyNavRuleModePassthrough ? 1 : 0];
    popup.enabled = !rule.builtin;
    popup.target = self;
    popup.action = @selector(ruleModeChanged:);
    return popup;
  }

  const BOOL website = [identifier isEqualToString:kColumnWebsite];
  NSTextField *field = [NSTextField textFieldWithString:website ? rule.urlPattern : rule.passKeys];
  field.bordered = NO;
  field.drawsBackground = NO;
  field.font = website ? [NSFont systemFontOfSize:12.0]
                       : [NSFont monospacedSystemFontOfSize:12.0 weight:NSFontWeightRegular];
  field.textColor = textColor;
  field.lineBreakMode = NSLineBreakByTruncatingTail;
  field.placeholderString = website ? @"All pages" : (rule.mode == SHKeyNavRuleModePassthrough ? @"" : @"None");
  field.identifier = identifier;
  field.toolTip = website ? @"A URL pattern such as https://mail.google.com/*, for web browsers."
                          : @"Keys that go to the app even when Keyboard Navigation is on, such as jk.";
  const BOOL editable = !rule.builtin && (website || rule.mode != SHKeyNavRuleModePassthrough);
  field.editable = editable;
  field.selectable = editable;
  field.delegate = self;
  field.translatesAutoresizingMaskIntoConstraints = NO;
  // In a cell view, so the text sits in the middle of the row.
  NSTableCellView *cell = [[NSTableCellView alloc] initWithFrame:NSZeroRect];
  [cell addSubview:field];
  cell.textField = field;
  [NSLayoutConstraint activateConstraints:@[
    [field.leadingAnchor constraintEqualToAnchor:cell.leadingAnchor],
    [field.trailingAnchor constraintEqualToAnchor:cell.trailingAnchor],
    [field.centerYAnchor constraintEqualToAnchor:cell.centerYAnchor],
  ]];
  return cell;
}

- (void)ruleModeChanged:(NSPopUpButton *)sender {
  const NSInteger rowIndex = [self.rulesTable rowForView:sender];
  if (rowIndex < 0 || rowIndex >= (NSInteger)self.ruleRows.count) {
    return;
  }
  SHKeyNavAppRule *rule = self.ruleRows[(NSUInteger)rowIndex].rule;
  if (rule.builtin) {
    return;
  }
  rule.mode = sender.indexOfSelectedItem == 1 ? SHKeyNavRuleModePassthrough : SHKeyNavRuleModeEnabled;
  [self.rulesTable reloadDataForRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)rowIndex]
                             columnIndexes:[NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, 4)]];
  [self controlChanged:sender];
}

- (void)ruleFieldChanged:(NSTextField *)field {
  const NSInteger rowIndex = [self.rulesTable rowForView:field];
  if (rowIndex < 0 || rowIndex >= (NSInteger)self.ruleRows.count) {
    return;
  }
  SHKeyNavAppRule *rule = self.ruleRows[(NSUInteger)rowIndex].rule;
  if (rule.builtin) {
    return;
  }
  if ([field.identifier isEqualToString:kColumnWebsite]) {
    rule.urlPattern = field.stringValue;
  } else {
    rule.passKeys = field.stringValue;
  }
  [self controlChanged:field];
}

- (void)rulesButtonClicked:(NSSegmentedControl *)sender {
  if (sender.selectedSegment == 1) {
    [self removeSelectedRules];
    return;
  }
  NSMenu *menu = [self addRuleMenu];
  [menu popUpMenuPositioningItem:nil atLocation:NSMakePoint(0.0, NSMaxY(sender.bounds) + 4.0) inView:sender];
}

- (NSMenu *)addRuleMenu {
  NSMenu *menu = [[NSMenu alloc] initWithTitle:@"Add Rule"];

  const NSInteger selected = self.rulesTable.selectedRow;
  if (selected >= 0 && selected < (NSInteger)self.ruleRows.count) {
    SHKeyNavAppRule *rule = self.ruleRows[(NSUInteger)selected].rule;
    if (rule.builtin && !rule.allBrowsers) {
      NSString *name = [self appInfoForMatch:rule][0];
      NSMenuItem *item = [menu addItemWithTitle:[NSString stringWithFormat:@"Override the %@ Rule", name]
                                         action:@selector(overrideSelectedRule:)
                                  keyEquivalent:@""];
      item.target = self;
      [menu addItem:[NSMenuItem separatorItem]];
    }
  }

  NSMenuItem *header = [menu addItemWithTitle:@"Running Apps" action:nil keyEquivalent:@""];
  header.enabled = NO;
  NSMutableArray<NSRunningApplication *> *apps = [NSMutableArray array];
  NSString *ownID = NSBundle.mainBundle.bundleIdentifier;
  NSMutableSet<NSString *> *seen = [NSMutableSet set];
  for (NSRunningApplication *app in NSWorkspace.sharedWorkspace.runningApplications) {
    if (app.activationPolicy == NSApplicationActivationPolicyRegular && app.bundleIdentifier.length > 0 &&
        ![app.bundleIdentifier isEqualToString:ownID] && ![seen containsObject:app.bundleIdentifier]) {
      [seen addObject:app.bundleIdentifier];
      [apps addObject:app];
    }
  }
  [apps sortUsingComparator:^NSComparisonResult(NSRunningApplication *left, NSRunningApplication *right) {
    return [left.localizedName ?: @"" localizedCaseInsensitiveCompare:right.localizedName ?: @""];
  }];
  for (NSRunningApplication *app in apps) {
    NSMenuItem *item = [menu addItemWithTitle:app.localizedName ?: app.bundleIdentifier
                                       action:@selector(addRunningApp:)
                                keyEquivalent:@""];
    item.target = self;
    item.representedObject = app.bundleIdentifier;
    NSImage *icon = [app.icon copy];
    icon.size = NSMakeSize(16.0, 16.0);
    item.image = icon;
    item.indentationLevel = 1;
  }

  [menu addItem:[NSMenuItem separatorItem]];
  NSMenuItem *choose = [menu addItemWithTitle:@"Choose an App…" action:@selector(chooseApp:) keyEquivalent:@""];
  choose.target = self;
  NSMenuItem *enter = [menu addItemWithTitle:@"Enter a Bundle ID…" action:@selector(enterBundleID:) keyEquivalent:@""];
  enter.target = self;
  return menu;
}

- (void)addRuleForMatch:(NSString *)match {
  NSString *trimmed = [match stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
  if (trimmed.length == 0) {
    return;
  }
  SHKeyNavAppRule *rule = [[SHKeyNavAppRule alloc] init];
  rule.match = trimmed;
  // Most rules are made to turn Keyboard Navigation off in an app.
  rule.mode = SHKeyNavRuleModePassthrough;
  [self insertUserRule:rule];
}

- (void)insertUserRule:(SHKeyNavAppRule *)rule {
  [self.userRules addObject:rule];
  [self reloadRules];
  const NSUInteger index = self.userRules.count - 1;
  [self.rulesTable selectRowIndexes:[NSIndexSet indexSetWithIndex:index] byExtendingSelection:NO];
  [self.rulesTable scrollRowToVisible:(NSInteger)index];
  [self refreshRuleButtons];
  os_log_info(SHLogSettings(), "Keyboard Navigation app rule added");
  [self controlChanged:nil];
}

- (void)addRunningApp:(NSMenuItem *)sender {
  [self addRuleForMatch:sender.representedObject];
}

- (void)overrideSelectedRule:(id)sender {
  (void)sender;
  const NSInteger selected = self.rulesTable.selectedRow;
  if (selected < 0 || selected >= (NSInteger)self.ruleRows.count) {
    return;
  }
  SHKeyNavAppRule *copy = [self.ruleRows[(NSUInteger)selected].rule copy];
  copy.builtin = NO;
  copy.allBrowsers = NO;
  [self insertUserRule:copy];
}

- (void)chooseApp:(id)sender {
  (void)sender;
  NSOpenPanel *panel = [NSOpenPanel openPanel];
  panel.allowedContentTypes = @[ UTTypeApplicationBundle ];
  panel.directoryURL = [NSURL fileURLWithPath:@"/Applications" isDirectory:YES];
  panel.prompt = @"Add Rule";
  __weak SHKeyNavSettingsSection *weakSelf = self;
  void (^completion)(NSModalResponse) = ^(NSModalResponse response) {
    if (response != NSModalResponseOK || panel.URL == nil) {
      return;
    }
    NSString *bundleID = [NSBundle bundleWithURL:panel.URL].bundleIdentifier;
    if (bundleID.length == 0) {
      NSBeep();
      return;
    }
    [weakSelf addRuleForMatch:bundleID];
  };
  if (self.window != nil) {
    [panel beginSheetModalForWindow:self.window completionHandler:completion];
  } else {
    completion([panel runModal]);
  }
}

- (void)enterBundleID:(id)sender {
  (void)sender;
  NSAlert *alert = [[NSAlert alloc] init];
  alert.messageText = @"Add an App Rule";
  alert.informativeText = @"Enter an app's bundle ID, such as com.apple.mail. End it with * to match every "
                          @"app whose ID starts that way, such as com.jetbrains.*.";
  NSTextField *field = [NSTextField textFieldWithString:@""];
  field.frame = NSMakeRect(0.0, 0.0, 280.0, 24.0);
  field.placeholderString = @"com.example.App";
  alert.accessoryView = field;
  [alert addButtonWithTitle:@"Add"];
  [alert addButtonWithTitle:@"Cancel"];
  alert.window.initialFirstResponder = field;
  __weak SHKeyNavSettingsSection *weakSelf = self;
  void (^completion)(NSModalResponse) = ^(NSModalResponse response) {
    if (response == NSAlertFirstButtonReturn) {
      [weakSelf addRuleForMatch:field.stringValue];
    }
  };
  if (self.window != nil) {
    [alert beginSheetModalForWindow:self.window completionHandler:completion];
  } else {
    completion([alert runModal]);
  }
}

- (void)removeSelectedRules {
  NSMutableIndexSet *remove = [NSMutableIndexSet indexSet];
  for (NSUInteger index = self.rulesTable.selectedRowIndexes.firstIndex; index != NSNotFound;
       index = [self.rulesTable.selectedRowIndexes indexGreaterThanIndex:index]) {
    if (index < self.userRules.count) {
      [remove addIndex:index];
    }
  }
  if (remove.count == 0) {
    NSBeep();
    return;
  }
  [self.userRules removeObjectsAtIndexes:remove];
  [self.rulesTable deselectAll:nil];
  [self reloadRules];
  os_log_info(SHLogSettings(), "Keyboard Navigation app rules removed (count=%{public}lu)",
              (unsigned long)remove.count);
  [self controlChanged:nil];
}

@end
