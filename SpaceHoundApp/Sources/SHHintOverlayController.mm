// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

#import "SHHintOverlayController.h"

#import <QuartzCore/QuartzCore.h>

#import "SHLogging.h"

namespace {

constexpr CGFloat label_font_size = 11.0;
constexpr CGFloat label_padding_x = 3.0;
constexpr CGFloat label_padding_y = 1.0;
constexpr NSTimeInterval message_duration = 1.2;

// Vimium's palette: a yellow gradient, a darker border, typed characters dimmed.
auto label_top_color() -> CGColorRef {
  static CGColorRef color = CGColorCreateSRGB(1.0, 0.969, 0.522, 1.0);
  return color;
}
auto label_bottom_color() -> CGColorRef {
  static CGColorRef color = CGColorCreateSRGB(1.0, 0.773, 0.259, 1.0);
  return color;
}
auto label_border_color() -> CGColorRef {
  static CGColorRef color = CGColorCreateSRGB(0.776, 0.608, 0.0, 1.0);
  return color;
}

auto primary_screen_height() -> CGFloat {
  NSScreen *primary = NSScreen.screens.firstObject;
  return primary != nil ? NSMaxY(primary.frame) : 0.0;
}

// A screen's frame in top-left-origin coordinates.
auto top_left_frame(NSScreen *screen) -> CGRect {
  const NSRect frame = screen.frame;
  return CGRectMake(frame.origin.x, primary_screen_height() - NSMaxY(frame), frame.size.width, frame.size.height);
}

auto screen_number(NSScreen *screen) -> NSNumber * {
  return screen.deviceDescription[@"NSScreenNumber"] ?: @0;
}

}  // namespace

@interface SHHintLabel : NSObject
@property(nonatomic, copy) NSString *label;
@property(nonatomic, strong) CAGradientLayer *layer;
@property(nonatomic, strong) CATextLayer *text;
@end

@implementation SHHintLabel
@end

@implementation SHHintOverlayController {
  NSMutableDictionary<NSNumber *, NSPanel *> *_panels;  // by screen number
  NSMutableArray<SHHintLabel *> *_labels;
  NSPanel *_messagePanel;
  NSUInteger _messageGeneration;
  NSFont *_font;
}

- (instancetype)init {
  self = [super init];
  if (self == nil) {
    return nil;
  }
  _panels = [NSMutableDictionary dictionary];
  _labels = [NSMutableArray array];
  _font = [NSFont monospacedSystemFontOfSize:label_font_size weight:NSFontWeightBold];
  return self;
}

- (NSPanel *)makePanel {
  NSPanel *panel = [[NSPanel alloc] initWithContentRect:NSZeroRect
                                              styleMask:NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel
                                                backing:NSBackingStoreBuffered
                                                  defer:NO];
  panel.level = CGWindowLevelForKey(kCGAssistiveTechHighWindowLevelKey);
  panel.opaque = NO;
  panel.backgroundColor = NSColor.clearColor;
  panel.hasShadow = NO;
  panel.ignoresMouseEvents = YES;
  panel.hidesOnDeactivate = NO;
  panel.releasedWhenClosed = NO;
  panel.animationBehavior = NSWindowAnimationBehaviorNone;
  panel.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces |
                             NSWindowCollectionBehaviorFullScreenAuxiliary | NSWindowCollectionBehaviorStationary |
                             NSWindowCollectionBehaviorIgnoresCycle;
  panel.accessibilityElement = NO;
  NSView *content = panel.contentView;
  content.wantsLayer = YES;
  // AppKit owns the view's own layer (and resets its geometryFlipped), so the
  // labels go in a flipped container of ours: top-left-origin coordinates.
  CALayer *container = [CALayer layer];
  container.geometryFlipped = YES;
  container.frame = content.bounds;
  container.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
  [content.layer addSublayer:container];
  return panel;
}

// The flipped container that holds a panel's labels.
- (CALayer *)labelLayerOfPanel:(NSPanel *)panel {
  return panel.contentView.layer.sublayers.firstObject;
}

- (NSPanel *)panelForScreen:(NSScreen *)screen {
  NSNumber *key = screen_number(screen);
  NSPanel *panel = _panels[key];
  if (panel == nil) {
    panel = [self makePanel];
    _panels[key] = panel;
  }
  if (!NSEqualRects(panel.frame, screen.frame)) {
    [panel setFrame:screen.frame display:NO];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    [self labelLayerOfPanel:panel].frame = panel.contentView.bounds;
    [CATransaction commit];
  }
  return panel;
}

- (nullable NSScreen *)screenContainingTopLeftPoint:(CGPoint)point {
  for (NSScreen *screen in NSScreen.screens) {
    if (CGRectContainsPoint(top_left_frame(screen), point)) {
      return screen;
    }
  }
  return nil;
}

- (NSAttributedString *)textForLabel:(NSString *)label typed:(NSUInteger)typed {
  NSString *upper = label.uppercaseString;
  NSMutableAttributedString *text = [[NSMutableAttributedString alloc]
      initWithString:upper
          attributes:@{NSFontAttributeName : _font, NSForegroundColorAttributeName : NSColor.blackColor}];
  if (typed > 0) {
    [text addAttribute:NSForegroundColorAttributeName
                 value:[NSColor colorWithSRGBRed:0.83 green:0.67 blue:0.23 alpha:1.0]
                 range:NSMakeRange(0, MIN(typed, upper.length))];
  }
  return text;
}

- (void)showHintsWithFrames:(const CGRect *)frames labels:(NSArray<NSString *> *)labels {
  [self hideHints];
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  NSMutableSet<NSPanel *> *used = [NSMutableSet set];
  for (NSUInteger index = 0; index < labels.count; ++index) {
    const CGRect frame = frames[index];
    NSScreen *screen = [self screenContainingTopLeftPoint:CGPointMake(frame.origin.x + 1, frame.origin.y + 1)];
    if (screen == nil) {
      continue;
    }
    NSPanel *panel = [self panelForScreen:screen];
    [used addObject:panel];
    const CGRect screen_frame = top_left_frame(screen);
    const CGFloat scale = screen.backingScaleFactor;

    NSAttributedString *text = [self textForLabel:labels[index] typed:0];
    const NSSize text_size = text.size;
    const CGFloat width = ceil(text_size.width) + label_padding_x * 2;
    const CGFloat height = ceil(text_size.height) + label_padding_y * 2;
    // Top-left of the target, kept on its screen.
    CGFloat x = frame.origin.x - screen_frame.origin.x;
    CGFloat y = frame.origin.y - screen_frame.origin.y;
    x = MAX(0, MIN(x, screen_frame.size.width - width));
    y = MAX(0, MIN(y, screen_frame.size.height - height));

    CAGradientLayer *layer = [CAGradientLayer layer];
    layer.frame = CGRectMake(x, y, width, height);
    layer.colors = @[ (__bridge id)label_top_color(), (__bridge id)label_bottom_color() ];
    layer.borderColor = label_border_color();
    layer.borderWidth = 1.0;
    layer.cornerRadius = 3.0;
    layer.shadowOpacity = 0.3;
    layer.shadowRadius = 1.5;
    layer.shadowOffset = CGSizeMake(0, 1);
    layer.contentsScale = scale;

    CATextLayer *text_layer = [CATextLayer layer];
    text_layer.frame = CGRectMake(label_padding_x, label_padding_y, ceil(text_size.width), ceil(text_size.height));
    text_layer.string = text;
    text_layer.contentsScale = scale;
    text_layer.alignmentMode = kCAAlignmentCenter;
    [layer addSublayer:text_layer];
    [[self labelLayerOfPanel:panel] addSublayer:layer];

    SHHintLabel *hint = [[SHHintLabel alloc] init];
    hint.label = labels[index];
    hint.layer = layer;
    hint.text = text_layer;
    [_labels addObject:hint];
  }
  [CATransaction commit];
  for (NSPanel *panel in used) {
    [panel orderFrontRegardless];
  }
  os_log_debug(SHLogKeyboardNavigation(), "Hint overlay shown (labels=%{public}lu screens=%{public}lu)",
               (unsigned long)_labels.count, (unsigned long)used.count);
}

- (void)filterWithTyped:(NSString *)typed {
  NSString *lower = typed.lowercaseString;
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  for (SHHintLabel *hint in _labels) {
    const BOOL matches = [hint.label hasPrefix:lower];
    hint.layer.hidden = !matches;
    if (matches) {
      hint.text.string = [self textForLabel:hint.label typed:lower.length];
    }
  }
  [CATransaction commit];
}

- (void)hideHints {
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  for (SHHintLabel *hint in _labels) {
    [hint.layer removeFromSuperlayer];
  }
  [CATransaction commit];
  [_labels removeAllObjects];
  for (NSPanel *panel in _panels.allValues) {
    [panel orderOut:nil];
  }
}

- (void)showMessage:(NSString *)message nearFrame:(CGRect)frame {
  if (_messagePanel == nil) {
    _messagePanel = [self makePanel];
  }
  NSDictionary *attributes = @{
    NSFontAttributeName : [NSFont systemFontOfSize:13 weight:NSFontWeightMedium],
    NSForegroundColorAttributeName : NSColor.whiteColor,
  };
  NSAttributedString *text = [[NSAttributedString alloc] initWithString:message attributes:attributes];
  const NSSize text_size = text.size;
  const CGFloat width = ceil(text_size.width) + 24;
  const CGFloat height = ceil(text_size.height) + 12;

  // Bottom centre of the frame, or of the main screen without one.
  CGRect anchor = frame;
  if (CGRectIsEmpty(anchor)) {
    anchor = top_left_frame(NSScreen.mainScreen ?: NSScreen.screens.firstObject);
  }
  const CGFloat top_left_x = CGRectGetMidX(anchor) - width / 2;
  const CGFloat top_left_y = CGRectGetMaxY(anchor) - height - 40;
  const NSRect cocoa = NSMakeRect(top_left_x, primary_screen_height() - top_left_y - height, width, height);
  [_messagePanel setFrame:cocoa display:NO];

  CALayer *root = _messagePanel.contentView.layer;
  [CATransaction begin];
  [CATransaction setDisableActions:YES];
  root.sublayers = nil;
  CALayer *background = [CALayer layer];
  background.frame = CGRectMake(0, 0, width, height);
  background.backgroundColor = [NSColor colorWithWhite:0.1 alpha:0.85].CGColor;
  background.cornerRadius = height / 2;
  CATextLayer *text_layer = [CATextLayer layer];
  text_layer.frame = CGRectMake(12, 6, ceil(text_size.width), ceil(text_size.height));
  text_layer.string = text;
  text_layer.contentsScale = (NSScreen.mainScreen ?: NSScreen.screens.firstObject).backingScaleFactor;
  [background addSublayer:text_layer];
  [root addSublayer:background];
  [CATransaction commit];
  [_messagePanel orderFrontRegardless];

  const NSUInteger generation = ++_messageGeneration;
  __weak SHHintOverlayController *weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(message_duration * NSEC_PER_SEC)),
                 dispatch_get_main_queue(), ^{
                   SHHintOverlayController *strongSelf = weakSelf;
                   if (strongSelf != nil && strongSelf->_messageGeneration == generation) {
                     [strongSelf->_messagePanel orderOut:nil];
                   }
                 });
}

@end
