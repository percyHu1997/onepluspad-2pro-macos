// SPDX-License-Identifier: BSD-2-Clause-Patent
// The desktop's on-screen keyboard. The system runs it as an input method of the palette kind, which works beside the user's own
// input method and hears whenever the focus enters or leaves a client: it rises where text can go, and types as a HID keyboard.
// Whether there is a real keyboard, and the login window and lock screen, are erhai-osk's business.
#import <AppKit/AppKit.h>
#import <Carbon/Carbon.h>
#import <InputMethodKit/InputMethodKit.h>
#import <IOKit/hid/IOHIDKeys.h>
#import <IOKit/hidsystem/IOHIDUserDevice.h>
#import <QuartzCore/QuartzCore.h>
#include <mach/mach_time.h>
#include "TouchLayout.h"

// From one field to the next the focus leaves and enters, up to 0.26 s apart on this tablet: the keyboard waits that long to lower.
static const NSTimeInterval kNextField = 0.3;
// The system ignores a caps lock shorter than 75 ms (IOHIDFamily IOHIDKeyboardFilter.mm, kCapsLockDelayMS).
static const NSTimeInterval kCapsLockHold = 0.1;

@interface NSEvent (ErhaiTouchKeyboard)
// Tells when a finger comes down in another process.
+ (id)addBackgroundTouchMonitorWithHandler:(void (^)(void))handler;
@end

// What each key says on the current keyboard layout, with these modifiers of HIToolbox down.
static NSArray<NSString *> *legendsWith(UInt32 modifiers) {
    TISInputSourceRef source = TISCopyCurrentKeyboardLayoutInputSource();
    CFDataRef layout = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData);
    NSMutableArray *legends = [NSMutableArray new];
    for (unsigned key = 0; key < kTouchKeyCount; ++key) {
        UniChar text[4];
        UniCharCount length = 0;
        UInt32 dead = 0;
        if (layout && kTouchKeys[key].mac != kTouchNoCode)
            UCKeyTranslate((const UCKeyboardLayout *)CFDataGetBytePtr(layout), kTouchKeys[key].mac, kUCKeyActionDown, modifiers >> 8,
                           LMGetKbdType(), kUCKeyTranslateNoDeadKeysMask, &dead, 4, &length, text);
        [legends addObject:kTouchKeys[key].name ? @(kTouchKeys[key].name) : [NSString stringWithCharacters:text length:length]];
    }
    CFRelease(source);
    return legends;
}

static NSString *layoutLabel(TouchLayout layout, TouchPage page, unsigned code) {
    const BOOL zh = [NSBundle.mainBundle.preferredLocalizations.firstObject hasPrefix:@"zh"];
    switch (code) {
        case kSplit: return zh ? @"分体" : @"Split";
        case kFloat: return zh ? @"浮动" : @"Float";
        case kMerge: return layout == kFloating ? (zh ? @"全屏" : @"Full") : (zh ? @"合并" : @"Merge");
        case kPage: return page == kLetters ? @".?123" : @"ABC";
        case kMore: return page == kNumbers ? @"#+=" : @"123";
        case kSmaller: return @"−";
        case kLarger: return @"+";
        case kDrag: return @"drag";
    }
    return nil;
}

@interface KeyView : NSView
@property TouchLayout arrangement;
@property TouchPage page;
@property BOOL shifted;
- (void)touches:(NSEvent *)event;
- (void)forgetFingers;
- (TouchBoard)board;
@end

@interface KeyTouches : NSGestureRecognizer
@end

@interface Keyboard : NSObject <CAAnimationDelegate>
@property (weak) NSEvent *discarded;
@property (weak) NSEvent *currentTouch;
- (void)press:(unsigned)key at:(NSTimeInterval)time;
- (void)lift:(unsigned)key at:(NSTimeInterval)time cancelled:(BOOL)cancelled;
- (void)enter:(id)controller client:(id<IMKTextInput>)client;
- (void)leave:(id)controller;
- (BOOL)isOn:(unsigned)key;
- (NSString *)legend:(unsigned)key;
- (void)moveView:(KeyView *)view to:(NSPoint)origin;
- (void)scaleBy:(CGFloat)factor around:(NSPoint)point;
- (int)nextSplitStep:(unsigned)code;
- (void)letGo;
- (BOOL)acceptsInput;
@end

static Keyboard *keyboard;

@interface TouchKeyboardController : IMKInputController
@end

@implementation TouchKeyboardController
- (void)activateServer:(id)sender {
    [keyboard enter:self client:sender];
}

- (void)deactivateServer:(id)sender {
    (void)sender;
    [keyboard leave:self];
}
@end

// AppKit gives a finger to gesture recognizers only, and to a view without one the clicks it makes of it.
@implementation KeyTouches
- (void)touchesBeganWithEvent:(NSEvent *)event {
    [(KeyView *)self.view touches:event];
    if (self.state == NSGestureRecognizerStatePossible) self.state = NSGestureRecognizerStateBegan;
}

- (void)touchesMovedWithEvent:(NSEvent *)event {
    [(KeyView *)self.view touches:event];
}

- (void)touchesEndedWithEvent:(NSEvent *)event {
    [(KeyView *)self.view touches:event];
    if (![event touchesMatchingPhase:NSTouchPhaseTouching inView:self.view].count) self.state = NSGestureRecognizerStateEnded;
}

- (void)touchesCancelledWithEvent:(NSEvent *)event {
    [self touchesEndedWithEvent:event];
}
@end

@implementation KeyView {
    NSMutableDictionary<id<NSObject, NSCopying>, NSNumber *> *fingers;  // the key under each
    NSMutableArray *pending;  // floating touches in press order, until a tap rules out a pinch
    NSEvent *seen;
    id dragging, heldShift;
    NSPoint grab;
    BOOL pinching;
    CGFloat distance;
    NSTimeInterval shiftStart;
}

- (instancetype)initWithFrame:(NSRect)frame {
    self = [super initWithFrame:frame];
    fingers = [NSMutableDictionary new];
    pending = [NSMutableArray new];
    self.wantsLayer = YES;
    KeyTouches *touches = [[KeyTouches alloc] initWithTarget:nil action:nil];
    touches.allowedTouchTypes = NSTouchTypeMaskDirect;
    [self addGestureRecognizer:touches];
    self.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    return self;
}

- (BOOL)isFlipped {
    return YES;
}

- (TouchBoard)board {
    return touch_board(_arrangement, _page, _shifted, self.bounds.size.width, self.bounds.size.height);
}

- (void)forgetFingers {
    [fingers removeAllObjects];
    [pending removeAllObjects];
    dragging = heldShift = nil;
    pinching = NO;
    distance = 0;
    self.needsDisplay = YES;
}

- (unsigned)codeAt:(NSPoint)p {
    const TouchBoard b = self.board;
    return touch_pick(&b, p.x, p.y);
}

// A later tap can finish first. Send the earlier taps with it, including shifted
// punctuation. A held Shift spans the taps that began before its own lift.
- (void)typeThrough:(id)finger at:(NSTimeInterval)time {
    const unsigned shift = touch_index(0xe1);
    const BOOL liftingShift = fingers[finger].unsignedIntValue == shift;
    while (pending.count) {
        id next = pending.firstObject;
        [pending removeObjectAtIndex:0];
        const unsigned key = fingers[next].unsignedIntValue;
        if (key == shift) {
            heldShift = next;
            [keyboard press:key at:shiftStart];
        } else {
            fingers[next] = @(kNone);  // still down for a possible pinch, already typed
            [keyboard press:key at:time];
            [keyboard lift:key at:time cancelled:NO];
        }
        if (!liftingShift && [next isEqual:finger]) break;
    }
    if (liftingShift) {
        heldShift = nil;
        [keyboard lift:shift at:time cancelled:NO];
    }
    [fingers removeObjectForKey:finger];
}

- (void)lift:(id<NSObject, NSCopying>)finger point:(NSPoint)p at:(NSTimeInterval)time cancelled:(BOOL)cancelled {
    NSNumber *number = fingers[finger];
    if (!number) return;
    const unsigned code = number.unsignedIntValue;
    if (_arrangement == kFloating && ![finger isEqual:@"mouse"]) {
        self.needsDisplay = YES;
        if ([pending containsObject:finger] || [heldShift isEqual:finger]) {
            if (!cancelled) {
                [self typeThrough:finger at:time];
                return;
            }
            [pending removeObject:finger];
            if (![heldShift isEqual:finger]) {
                [fingers removeObjectForKey:finger];
                return;
            }
            heldShift = nil;
        }
    }
    [fingers removeObjectForKey:finger];
    if (code == kNone) return;
    // A slide off a control must not change modes or dismiss the keyboard.
    if ((code >= kNone || kTouchKeys[code].usage == kTouchHide) && code != [self codeAt:p]) cancelled = YES;
    if (code == kDrag) {
        if ([dragging isEqual:finger]) dragging = nil;
        return;
    }
    [keyboard lift:code at:time cancelled:cancelled];
}

- (void)press:(id<NSObject, NSCopying>)finger point:(NSPoint)p at:(NSTimeInterval)time {
    if (![keyboard acceptsInput]) return;
    [self lift:finger point:p at:time cancelled:YES];
    const unsigned code = [self codeAt:p];
    if (code == kNone || dragging || pinching) return;
    if (code == kDrag) {
        if (fingers.count) return;
        dragging = (id)finger;
        grab = [self convertPoint:p toView:nil];
    }
    const BOOL defer = _arrangement == kFloating && ![finger isEqual:@"mouse"];
    if (defer && code == touch_index(0xe1)) {
        if ([fingers.allValues containsObject:@(code)]) return;
        shiftStart = time;
    }
    fingers[finger] = @(code);
    if (!defer) [keyboard press:code at:time];
    else {
        if ((code < kNone && kTouchKeys[code].usage != kTouchHide) || (code & kShifted)) [pending addObject:finger];
        self.needsDisplay = YES;
    }
}

- (void)move:(id)finger point:(NSPoint)p {
    if (![dragging isEqual:finger]) return;
    NSPoint at = [self.window convertPointToScreen:[self convertPoint:p toView:nil]];
    [keyboard moveView:self to:NSMakePoint(at.x - grab.x, at.y - grab.y)];
}

// Defer floating taps until lift. Two typing fingers can overlap without becoming a pinch:
// the separation must change by at least the distance from a letter centre to its edge.
- (BOOL)pinch:(NSEvent *)event {
    NSArray<NSTouch *> *active = [event touchesMatchingPhase:NSTouchPhaseTouching inView:self].allObjects;
    if (active.count == 2 && !fingers[@"mouse"]) {
        for (NSTouch *touch in active)
            if (!pinching && touch.phase != NSTouchPhaseBegan && !fingers[touch.identity]) {
                distance = 0;
                return NO;
            }
        NSPoint a = [active[0] locationInView:self], b = [active[1] locationInView:self];
        CGFloat span = hypot(a.x - b.x, a.y - b.y);
        if (!distance || active[0].phase == NSTouchPhaseBegan || active[1].phase == NSTouchPhaseBegan)
            distance = span;
        if (distance && (pinching || fabs(span - distance) >= self.bounds.size.width / 20)) {
            if (heldShift) {
                [keyboard lift:touch_index(0xe1) at:event.timestamp cancelled:YES];
                heldShift = nil;
            }
            pinching = YES;
            dragging = nil;
            [fingers removeAllObjects];
            [pending removeAllObjects];
            self.needsDisplay = YES;
            [keyboard scaleBy:span / distance around:NSMakePoint((a.x + b.x)/2, (a.y + b.y)/2)];
            distance = span;
        }
    } else distance = 0;
    if (!pinching) return NO;
    if (!active.count) pinching = NO;
    return YES;
}

// AppKit may deliver the same event to both views, or call again for a different phase.
- (void)touches:(NSEvent *)event {
    if (event == seen || event == keyboard.discarded) return;
    seen = event;
    keyboard.currentTouch = event;
    if (_arrangement == kFloating && [self pinch:event]) return;
    for (NSTouch *t in [event touchesMatchingPhase:NSTouchPhaseCancelled inView:self])
        [self lift:t.identity point:[t locationInView:self] at:event.timestamp cancelled:YES];
    for (NSTouch *t in [event touchesMatchingPhase:NSTouchPhaseEnded inView:self]) {
        [self lift:t.identity point:[t locationInView:self] at:event.timestamp cancelled:NO];
        if (event == keyboard.discarded) return;
    }
    NSSet<NSTouch *> *began = [event touchesMatchingPhase:NSTouchPhaseBegan inView:self];
    // A single frame has no ordering. Apply its Shift before its letters.
    NSTouch *shift = nil;
    if (_arrangement == kFloating && began.count > 1) {
        for (NSTouch *t in began)
            if ([self codeAt:[t locationInView:self]] == touch_index(0xe1)) {
                shift = t;
                [self press:t.identity point:[t locationInView:self] at:event.timestamp];
                break;
            }
    }
    for (NSTouch *t in began)
        if (t != shift) [self press:t.identity point:[t locationInView:self] at:event.timestamp];
    for (NSTouch *t in [event touchesMatchingPhase:NSTouchPhaseMoved inView:self])
        [self move:t.identity point:[t locationInView:self]];
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    (void)event;
    return YES;
}

// A pen comes as a mouse, and a mouse may type as well.
- (void)mouseDown:(NSEvent *)event {
    [self press:@"mouse" point:[self convertPoint:event.locationInWindow fromView:nil] at:event.timestamp];
}

- (void)mouseUp:(NSEvent *)event {
    [self lift:@"mouse" point:[self convertPoint:event.locationInWindow fromView:nil] at:event.timestamp cancelled:NO];
}

- (void)mouseDragged:(NSEvent *)event {
    [self move:@"mouse" point:[self convertPoint:event.locationInWindow fromView:nil]];
}

static NSColor *rgb(unsigned value) {
    return [NSColor colorWithSRGBRed:(value >> 16)/255.0 green:((value >> 8) & 255)/255.0 blue:(value & 255)/255.0 alpha:1];
}

static void paintLabel(NSString *label, NSRect box, CGFloat size, NSColor *ink, BOOL symbol) {
    if (symbol) {
        NSImageSymbolConfiguration *look = [[NSImageSymbolConfiguration configurationWithPointSize:size weight:NSFontWeightRegular]
            configurationByApplyingConfiguration:[NSImageSymbolConfiguration configurationWithHierarchicalColor:ink]];
        NSImage *image = [[NSImage imageWithSystemSymbolName:label accessibilityDescription:nil] imageWithSymbolConfiguration:look];
        const NSSize extent = image.size;
        [image drawInRect:NSMakeRect(NSMidX(box) - extent.width/2, NSMidY(box) - extent.height/2, extent.width, extent.height)
                 fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
        return;
    }
    NSDictionary *look = @{NSFontAttributeName: [NSFont systemFontOfSize:size], NSForegroundColorAttributeName: ink};
    NSSize extent = [label sizeWithAttributes:look];
    if (extent.width > box.size.width * .92) {
        size *= box.size.width * .92 / extent.width;
        look = @{NSFontAttributeName: [NSFont systemFontOfSize:size], NSForegroundColorAttributeName: ink};
        extent = [label sizeWithAttributes:look];
    }
    [label drawAtPoint:NSMakePoint(NSMidX(box) - extent.width/2, NSMidY(box) - extent.height/2) withAttributes:look];
}

- (void)drawRect:(NSRect)dirty {
    const TouchBoard b = self.board;
    const BOOL full = _arrangement == kFull;
    const BOOL dark = [[self.effectiveAppearance bestMatchFromAppearancesWithNames:@[NSAppearanceNameAqua, NSAppearanceNameDarkAqua]]
                       isEqual:NSAppearanceNameDarkAqua];
    NSColor *base = full ? NSColor.unemphasizedSelectedContentBackgroundColor : rgb(dark ? 0x36373d : 0xe4e9f2);
    NSColor *mod = rgb(dark ? 0x464850 : 0xc7d3e4), *accent = rgb(dark ? 0xa6caff : 0x225d9c);
    NSColor *normal = full ? NSColor.controlColor : rgb(dark ? 0x62646b : 0xffffff);
    if (!full) {
        NSRectFillUsingOperation(dirty, NSCompositingOperationClear);
        CGFloat corner = self.bounds.size.height * (_arrangement == kFloating ? 29.0/353 : 22.0/394);
        [[NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:corner yRadius:corner] addClip];
    }
    [base setFill];
    NSRectFill(dirty);
    for (unsigned i = 0; i < b.count; ++i) {
        const TouchSlot slot = b.slots[i];
        const TouchRect r = slot.r;
        const unsigned code = slot.code, key = code & ~kShifted;
        NSRect box = NSMakeRect(r.x, r.y, r.w, r.h);
        if (!NSIntersectsRect(box, dirty)) continue;
        const BOOL control = key >= kNone, bar = !full && !r.y;
        const unsigned usage = control ? 0 : kTouchKeys[key].usage;
        const CGFloat u = r.h, gap = u * (full ? .05 : .075);
        NSRect cap = NSInsetRect(box, gap, gap);
        if (code == kDrag) {
            [NSColor.secondaryLabelColor setFill];
            [[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(box, (r.w - u*1.5)/2, u*.44) xRadius:u*.06 yRadius:u*.06] fill];
            continue;
        }
        const BOOL mode = full && control, special = control || kTouchKeys[key].name;
        const BOOL on = (!control && [keyboard isOn:key]) || (_arrangement == kFloating && [fingers.allValues containsObject:@(code)]);
        const BOOL blue = on || (!full && usage == 0x28);
        NSColor *fill = normal;
        if (!full && special && usage != kTouchSpace) fill = mod;
        if (mode || (full && usage >= kTouchRight && usage <= kTouchUp)) fill = rgb(dark ? 0x485a73 : 0xeaf2ff);
        if (blue) fill = rgb(0x1477ef);
        if (bar && !on) fill = code == kSmaller || code == kLarger ? normal : base;
        [fill setFill];
        CGFloat radius = u * (full ? .12 : .2);
        [[NSBezierPath bezierPathWithRoundedRect:cap xRadius:radius yRadius:radius] fill];
        if (usage == kTouchSpace && _arrangement != kFloating) continue;
        NSColor *ink = blue ? NSColor.whiteColor : (mode || (bar && control)) ? accent : NSColor.controlTextColor;
        if (_arrangement == kLeftHalf && (code == kSmaller || code == kLarger) && ![keyboard nextSplitStep:code])
            ink = NSColor.disabledControlTextColor;
        NSString *label = layoutLabel(_arrangement, _page, code) ?: [keyboard legend:code];
        BOOL symbol = !control && touch_is_symbol(key);
        if (!full) {
            if (usage == 0x28) label = @"return", symbol = YES;
            if (usage == 0x2a) label = @"delete.left", symbol = YES;
            if (usage == 0xe1 || usage == 0xe5) label = @"shift", symbol = YES;
            if (usage == kTouchSpace && [NSBundle.mainBundle.preferredLocalizations.firstObject hasPrefix:@"zh"]) label = @"空格";
        }
        if (mode) {
            NSRect icon = cap;
            icon.size.height *= .52;
            paintLabel(code == kSplit ? @"rectangle.split.2x1" : @"rectangle.inset.filled", icon, u*.26, ink, YES);
            cap.origin.y += icon.size.height;
            cap.size.height -= icon.size.height;
        }
        if (slot.hint) {
            NSRect hint = NSMakeRect(NSMaxX(cap)-r.w*.34, cap.origin.y, r.w*.32, u*.3);
            paintLabel([NSString stringWithFormat:@"%c",slot.hint], hint, u*.22, ink, NO);
            cap.origin.y += u*.08;
        }
        CGFloat size = full ? (special ? .25 : .4) : (special ? .37 : .56);
        paintLabel(label, cap, u*size, ink, symbol);
    }
}
@end

@implementation Keyboard {
    IMKServer *server;
    IOHIDUserDeviceRef device;
    id elsewhere;
    TouchState state;
    NSTimeInterval since[kTouchKeyCount];
    BOOL capsLock;
    unsigned releaseGeneration;
    NSArray<NSString *> *legends;

    NSStatusItem *item;
    NSPanel *panel, *second;
    KeyView *keys, *right;
    TouchLayout mode;
    TouchPage page;
    NSRect available;
    NSPoint floatingOrigin;
    CGFloat zoom, splitY;
    int splitTenths;
    BOOL placed, moved;
    NSArray<NSString *> *symbols;
    BOOL shown, atTop;

    __weak id focus;  // the controller of the client that has it
    BOOL takesText;   // that client does
    NSRect caret;     // where, empty when the client does not tell
    BOOL locked;
    enum { kNoChoice, kRaise, kLower } choice;  // the user's, until the focus changes
}

- (NSPanel *)panelWithKeys:(KeyView *)view {
    const NSWindowStyleMask style = NSWindowStyleMaskBorderless | NSWindowStyleMaskNonactivatingPanel;
    NSPanel *window = [[NSPanel alloc] initWithContentRect:NSZeroRect styleMask:style backing:NSBackingStoreBuffered defer:NO];
    window.level = kCGAssistiveTechHighWindowLevel;
    window.collectionBehavior = NSWindowCollectionBehaviorCanJoinAllSpaces | NSWindowCollectionBehaviorFullScreenAuxiliary |
                               NSWindowCollectionBehaviorStationary | NSWindowCollectionBehaviorIgnoresCycle;
    window.hidesOnDeactivate = NO;
    window.animationBehavior = NSWindowAnimationBehaviorNone;
    window.opaque = NO;
    window.backgroundColor = NSColor.clearColor;
    window.contentView.wantsLayer = YES;
    view.frame = window.contentView.bounds;
    [window.contentView addSubview:view];
    return window;
}

- (instancetype)init {
    self = [super init];
    zoom = 1;
    splitTenths = 10;
    [self publish];
    keys = [[KeyView alloc] initWithFrame:NSZeroRect];
    panel = [self panelWithKeys:keys];

    NSString *name = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleDisplayName"];
    item = [NSStatusBar.systemStatusBar statusItemWithLength:NSSquareStatusItemLength];
    item.button.image = [NSImage imageWithSystemSymbolName:@"keyboard" accessibilityDescription:name];
    item.button.toolTip = name;
    item.button.target = self;
    item.button.action = @selector(toggle);

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(screenChanged)
                                               name:NSApplicationDidChangeScreenParametersNotification object:nil];
    NSNotificationCenter *workspace = NSWorkspace.sharedWorkspace.notificationCenter;
    [workspace addObserver:self selector:@selector(letGo) name:NSWorkspaceWillSleepNotification object:nil];
    [workspace addObserver:self selector:@selector(letGo) name:NSWorkspaceSessionDidResignActiveNotification object:nil];
    [self listen:(__bridge NSString *)kTISNotifySelectedKeyboardInputSourceChanged with:@selector(relabel)];
    [self listen:@"com.apple.screenIsLocked" with:@selector(lock)];
    [self listen:@"com.apple.screenIsUnlocked" with:@selector(unlock)];
    [self relabel];
    elsewhere = [NSEvent addBackgroundTouchMonitorWithHandler:^{ [self touchedElsewhere]; }];
    server = [[IMKServer alloc] initWithName:@TOUCH_KEYBOARD_ID "_Connection" bundleIdentifier:@TOUCH_KEYBOARD_ID];
    return self;
}

// AppKit holds these back from an application that is not active, and this one never is.
- (void)listen:(NSString *)name with:(SEL)selector {
    [NSDistributedNotificationCenter.defaultCenter addObserver:self selector:selector name:name object:nil
                                            suspensionBehavior:NSNotificationSuspensionBehaviorDeliverImmediately];
}

#pragma mark Keys

- (void)publish {
    NSDictionary *properties = @{
        @kIOHIDReportDescriptorKey: [NSData dataWithBytes:kTouchDescriptor length:sizeof(kTouchDescriptor)],
        @kIOHIDProductKey: @TOUCH_KEYBOARD_PRODUCT,
        // Every login session has a keyboard, and all of them see each other's.
        @kIOHIDSerialNumberKey: @(getuid()).stringValue,
        @kIOHIDBuiltInKey: @YES,
        // IOHIDEventDriver::parseKeyboardElement takes the Globe key only from a keyboard with this property.
        @"AppleVendorSupported": @YES,
    };
    device = IOHIDUserDeviceCreateWithProperties(NULL, (__bridge CFDictionaryRef)properties, IOHIDUserDeviceOptionsCreateOnActivate);
    if (!device) {
        NSLog(@"the system refused the HID keyboard");
        exit(1);
    }
    IOHIDUserDeviceRegisterSetReportBlock(device, ^(IOHIDReportType type, uint32_t identifier, const uint8_t *report, CFIndex length) {
        (void)type, (void)identifier;
        const BOOL lit = length > 0 && report[0] & 1;
        dispatch_async(dispatch_get_main_queue(), ^{
            self->capsLock = lit;
            [self relabel];
        });
        return kIOReturnSuccess;
    });
    // Not the main queue: the system waits for the answer to a report, and the main thread may be waiting for an application.
    IOHIDUserDeviceSetDispatchQueue(device, dispatch_queue_create(TOUCH_KEYBOARD_ID, DISPATCH_QUEUE_SERIAL));
    IOHIDUserDeviceActivate(device);
}

- (void)send:(TouchReports)out {
    for (unsigned i = 0; i < out.count; ++i)
        IOHIDUserDeviceHandleReportWithTimeStamp(device, mach_absolute_time(), (const uint8_t *)&out.report[i], sizeof(TouchReport));
}

- (BOOL)acceptsInput {
    return shown && !locked;
}

- (void)press:(unsigned)key at:(NSTimeInterval)time {
    if (key & kShifted) {
        // Send shifted symbols at the same point as plain keys so a later digit cannot overtake them.
        const unsigned shift = touch_index(0xe1), plain = key & ~kShifted;
        [self send:touch_down(&state, shift)];
        [self send:touch_down(&state, plain)];
        [self send:touch_up(&state, plain, NO)];
        [self send:touch_up(&state, shift, NO)];
        return;
    }
    if (key >= kNone || kTouchKeys[key].usage == kTouchHide) return;
    since[key] = time;
    const uint8_t before = state.now.modifiers;
    [self send:touch_down(&state, key)];
    [self redraw:key from:before];
}

- (void)lift:(unsigned)key at:(NSTimeInterval)time cancelled:(BOOL)cancelled {
    if (key >= kNone || kTouchKeys[key].usage == kTouchHide) {
        if (cancelled || !shown || (key & kShifted)) return;
        if (key == kDrag || key == kNone) return;
        if (mode == kLeftHalf && (key == kSmaller || key == kLarger)) {
            const int step = [self nextSplitStep:key];
            if (!step) return;
            [self letGo];
            splitTenths = step;
            [self placeIn:available visible:available];
            return;
        }
        [self letGo];
        if (key == kPage || key == kMore) {
            page = key == kPage ? (page == kLetters ? kNumbers : kLetters) : (page == kNumbers ? kSymbols : kNumbers);
            keys.page = right.page = page;
            [self relabel];
            return;
        }
        if (key == kSmaller || key == kLarger) {
            [self scaleBy:(zoom + (key == kSmaller ? -.1 : .1))/zoom around:NSMakePoint(NSMidX(keys.bounds), NSMidY(keys.bounds))];
            return;
        }
        if (key == kMerge || key == kFloat || key == kSplit) {
            mode = key == kMerge ? kFull : key == kFloat ? kFloating : kLeftHalf;
            page = kLetters;
        } else choice = kLower;
        [self settleAfter:0];
        return;
    }
    const NSTimeInterval held = time - since[key];
    // The time after which AppKit's press gesture takes a press for more than a click.
    const BOOL tapped = !cancelled && held < NSEvent.doubleClickInterval;
    if (kTouchKeys[key].usage == kTouchCapsLock && held < kCapsLockHold) {
        // A pending lift belongs to the touches before a layout change.
        const unsigned generation = releaseGeneration;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((kCapsLockHold - held) * NSEC_PER_SEC)), dispatch_get_main_queue(),
                       ^{ if (self->releaseGeneration == generation) [self up:key tapped:tapped]; });
    } else
        [self up:key tapped:tapped];
}

- (void)up:(unsigned)key tapped:(BOOL)tapped {
    const uint8_t before = state.now.modifiers;
    [self send:touch_up(&state, key, tapped)];
    [self redraw:key from:before];
}

- (void)letGo {
    ++releaseGeneration;
    self.discarded = self.currentTouch;
    [keys forgetFingers];
    [right forgetFingers];
    [self send:touch_release(&state)];
    [self relabel];
}

- (void)redraw:(unsigned)key from:(uint8_t)modifiers {
    if (modifiers != state.now.modifiers) {
        [self relabel];
        return;
    }
    for (KeyView *view in right ? @[keys, right] : @[keys]) {
        const TouchBoard b = view.board;
        for (unsigned i = 0; i < b.count; ++i) {
            if (b.slots[i].code != key) continue;
            const TouchRect r = b.slots[i].r;
            [view setNeedsDisplayInRect:NSMakeRect(r.x, r.y, r.w, r.h)];
        }
    }
}

- (void)relabel {
    const uint8_t down = state.now.modifiers;
    // Bits 1 and 5, 2 and 6: the left and right shift and option.
    legends = legendsWith((down & 0x22 ? shiftKey : 0) | (down & 0x44 ? optionKey : 0) | (capsLock ? alphaLock : 0));
    keys.shifted = (down & 0x22) != 0;
    symbols = page == kLetters ? nil : legendsWith(shiftKey);
    keys.needsDisplay = right.needsDisplay = YES;
}

- (BOOL)isOn:(unsigned)key {
    return state.fingers[key] || state.now.modifiers & touch_modifier(key) || (capsLock && kTouchKeys[key].usage == kTouchCapsLock);
}

- (NSString *)legend:(unsigned)key {
    return key & kShifted ? symbols[key & ~kShifted] : legends[key];
}

#pragma mark Coming and going

// AppKit looks for a new text field after an event of the application's queue, and what a finger does never passes through that:
// a web page, one view with many fields, would keep the focus change to itself until the next key. An event without a meaning, the
// one a script launches a running application with, makes AppKit look. A tap ends before the press gesture takes it for more than
// a click, most of them long before that.
- (void)touchedElsewhere {
    for (NSNumber *after in @[@0.25, @(NSEvent.doubleClickInterval + 0.1)])
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(after.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            const pid_t front = NSWorkspace.sharedWorkspace.frontmostApplication.processIdentifier;
            NSAppleEventDescriptor *nothing = [NSAppleEventDescriptor
                appleEventWithEventClass:kASAppleScriptSuite eventID:kASLaunchEvent
                        targetDescriptor:[NSAppleEventDescriptor descriptorWithProcessIdentifier:front]
                                returnID:kAutoGenerateReturnID transactionID:kAnyTransactionID];
            [nothing sendEventWithOptions:NSAppleEventSendNoReply | NSAppleEventSendNeverInteract timeout:0 error:nil];
        });
}

- (void)enter:(id)controller client:(id<IMKTextInput>)client {
    // A deferred tap belongs to the field in which it began, even during a slide.
    if (mode != kFull && focus != controller) [self letGo];
    focus = controller;
    // The client is still busy with the focus change it reports.
    dispatch_async(dispatch_get_main_queue(), ^{
        if (self->focus != controller) return;
        // Without a field in the focus the length is INT_MAX. The Finder's icons take text too, to select a file by its name.
        self->takesText = client.length != INT_MAX &&
                          ![client.validAttributesForMarkedText containsObject:@"__NSUsesFloatingInputWindow"];
        self->caret = NSZeroRect;
        [client attributesForCharacterIndex:0 lineHeightRectangle:&self->caret];
        self->choice = kNoChoice;
        [self settleAfter:0];
    });
}

- (void)leave:(id)controller {
    // The next client may enter before this one leaves.
    if (focus != controller) return;
    if (mode != kFull) [self letGo];
    focus = nil;
    takesText = NO;
    caret = NSZeroRect;
    [self settleAfter:kNextField];
}

- (void)toggle {
    if (shown) [self letGo];
    choice = shown ? kLower : kRaise;
    [self settleAfter:0];
}

- (void)lock {
    locked = YES;
    [self letGo];
    [self settleAfter:0];
}

- (void)unlock {
    locked = NO;
    [self settleAfter:0];
}

- (void)screenChanged {
    [self letGo];
    [self settleAfter:0];
}

- (void)moveView:(KeyView *)view to:(NSPoint)origin {
    const NSRect frame = panel.frame;
    origin.y = MAX(NSMinY(available), MIN(origin.y, NSMaxY(available) - frame.size.height));
    if (view.arrangement == kFloating) {
        origin.x = MAX(NSMinX(available), MIN(origin.x, NSMaxX(available) - frame.size.width));
        floatingOrigin = origin;
        placed = YES;
    } else {
        origin.x = NSMinX(frame);
        splitY = origin.y;
        moved = YES;
        [second setFrameOrigin:NSMakePoint(NSMinX(second.frame), origin.y)];
    }
    [panel setFrameOrigin:origin];
}

// Step from the displayed size. Rotation alone must not overwrite a larger landscape preference.
- (int)nextSplitStep:(unsigned)code {
    const int limit = touch_split_limit(available.size.width, available.size.height);
    const int next = MIN(splitTenths, limit) + (code == kSmaller ? -1 : 1);
    return next < 8 || next > limit ? 0 : next;
}

- (void)scaleBy:(CGFloat)factor around:(NSPoint)point {
    const CGFloat next = MAX(.8, MIN(1.6, zoom * factor));
    if (next == zoom || mode != kFloating) return;
    zoom = next;
    const TouchRect r = touch_panel(mode, available.size.width, available.size.height, zoom);
    const NSRect old = panel.frame;
    const CGFloat x = NSMinX(old) + point.x * (1 - r.w / old.size.width);
    const CGFloat y = NSMaxY(old) - point.y * (1 - r.h / old.size.height) - r.h;
    floatingOrigin = NSMakePoint(MAX(NSMinX(available), MIN(x, NSMaxX(available)-r.w)),
                                 MAX(NSMinY(available), MIN(y, NSMaxY(available)-r.h)));
    placed = YES;
    [panel setFrame:NSMakeRect(floatingOrigin.x, floatingOrigin.y, r.w, r.h) display:YES];
    keys.needsDisplay = YES;
}

- (void)placeIn:(NSRect)frame visible:(NSRect)visible {
    available = visible;
    const BOOL halves = mode == kLeftHalf;
    if (keys.arrangement != mode) {
        [keys.layer removeAnimationForKey:@"slide"];
        keys.arrangement = mode;
        if (halves) {
            right = [[KeyView alloc] initWithFrame:NSZeroRect];
            right.arrangement = kRightHalf;
            second = [self panelWithKeys:right];
        } else {
            [second orderOut:nil];
            second = nil;
            right = nil;
        }
    }
    keys.page = right.page = page;
    keys.needsDisplay = right.needsDisplay = YES;
    const NSRect bounds = mode == kFull ? frame : visible;
    const float scale = halves ? splitTenths / 10.f : zoom;
    const TouchRect r = touch_panel(mode, bounds.size.width, bounds.size.height, scale);
    NSRect place = NSMakeRect(NSMinX(bounds), NSMinY(bounds), r.w, r.h);
    const NSRect cursor = NSInsetRect(caret, -1, -1);
    NSRect other = NSZeroRect;
    atTop = NO;
    if (mode == kFloating) {
        place.origin = placed ? floatingOrigin : NSMakePoint(NSMaxX(bounds)-r.w-bounds.size.width*.05,
                                                           NSMinY(bounds)+bounds.size.height*.09);
        if (!placed && !NSEqualRects(caret, NSZeroRect) && NSIntersectsRect(cursor, place))
            place.origin.y = NSMaxY(bounds) - r.h;
    } else {
        if (halves) {
            const TouchRect side = touch_panel(kRightHalf, bounds.size.width, bounds.size.height, scale);
            place.origin.y = moved ? splitY : NSMinY(bounds)+bounds.size.height*.0875;
            other = NSMakeRect(NSMinX(bounds)+side.x, NSMinY(place), side.w, side.h);
        }
        atTop = !(halves && moved) && !NSEqualRects(caret, NSZeroRect) &&
                (NSIntersectsRect(cursor, place) || (halves && NSIntersectsRect(cursor, other)));
        if (atTop) place.origin.y = other.origin.y = NSMaxY(visible)-r.h;
    }
    if (mode != kFull) {
        place.origin.x = MAX(NSMinX(bounds), MIN(NSMaxX(bounds)-r.w, NSMinX(place)));
        place.origin.y = MAX(NSMinY(bounds), MIN(NSMaxY(bounds)-r.h, NSMinY(place)));
        other.origin.y = place.origin.y;
    }
    [panel setFrame:place display:YES];
    [second setFrame:other display:YES];
    if (shown && second && !second.visible) [second orderFrontRegardless];
}

- (void)settleAfter:(NSTimeInterval)delay {
    NSScreen *screen = nil;
    for (NSScreen *s in NSScreen.screens)
        if (CGDisplayIsBuiltin([s.deviceDescription[@"NSScreenNumber"] unsignedIntValue])) screen = s;
    const BOOL raise = screen && !locked && (choice == kNoChoice ? takesText : choice == kRaise);
    if (raise) [self placeIn:screen.frame visible:screen.visibleFrame];
    if (raise == shown) return;
    shown = raise;

    CALayer *layer = keys.layer;
    const CGFloat below = layer.superlayer.contentsAreFlipped ? panel.frame.size.height : -panel.frame.size.height;
    const CGFloat away = atTop ? -below : below;
    CABasicAnimation *slide = [CABasicAnimation animationWithKeyPath:@"transform.translation.y"];
    slide.fromValue = [layer animationForKey:@"slide"] ? [layer.presentationLayer valueForKeyPath:slide.keyPath] : @(shown ? away : 0);
    slide.toValue = @(shown ? 0 : away);
    slide.duration = NSAnimationContext.currentContext.duration;
    slide.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    slide.beginTime = [layer convertTime:CACurrentMediaTime() fromLayer:nil] + delay;
    slide.fillMode = kCAFillModeBoth;
    slide.removedOnCompletion = shown;
    [right.layer addAnimation:slide forKey:@"slide"];
    slide.delegate = self;
    [layer addAnimation:slide forKey:@"slide"];
    // Before the slide is there, the window would show the keyboard already up.
    if (shown) {
        [panel orderFrontRegardless];
        [second orderFrontRegardless];
    }
}

- (void)animationDidStop:(CAAnimation *)slide finished:(BOOL)finished {
    // Only the slide down stays when it is over.
    if (!finished || slide.removedOnCompletion || shown) return;
    [panel orderOut:nil];
    [second orderOut:nil];
    [right.layer removeAnimationForKey:@"slide"];
    [keys.layer removeAnimationForKey:@"slide"];
    [self letGo];
}
@end

// Where the running keyboard has its keys, in points from the top left corner of the main display, for a test to touch them.
static int printLayout(void) {
    CGDirectDisplayID displays[8];
    uint32_t count = 0;
    CGSize builtIn = CGSizeZero;
    CGGetActiveDisplayList(8, displays, &count);
    for (uint32_t i = 0; i < count; ++i) {
        const CGRect r = CGDisplayBounds(displays[i]);
        if (!CGDisplayIsBuiltin(displays[i])) continue;
        builtIn = r.size;
        printf("display %g %g %g %g rotation %g\n", r.origin.x, r.origin.y, r.size.width, r.size.height,
               CGDisplayRotation(displays[i]));
    }
    CGRect frames[2];
    unsigned found = 0;
    pid_t process = 0;
    NSArray *plain = legendsWith(0), *shifted = legendsWith(shiftKey);
    for (NSDictionary *window in CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionOnScreenOnly, kCGNullWindowID))) {
        const pid_t owner = [window[(__bridge id)kCGWindowOwnerPID] intValue];
        if ([window[(__bridge id)kCGWindowLayer] intValue] != kCGAssistiveTechHighWindowLevel ||
            ![[NSRunningApplication runningApplicationWithProcessIdentifier:owner].bundleIdentifier isEqual:@TOUCH_KEYBOARD_ID])
            continue;
        if (process && process != owner) continue;
        if (!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)window[(__bridge id)kCGWindowBounds], &frames[found]))
            continue;
        process = owner;
        if (++found == 2) break;
    }
    if (found) {
        // A single split window can be visible briefly while its partner is ordered in or out.
        if (found == 1 && frames[0].size.height > frames[0].size.width * .75) return 1;
        const CGRect box = found == 2 ? CGRectUnion(frames[0], frames[1]) : frames[0];
        printf("keyboard %g %g %g %g\n", box.origin.x, box.origin.y, box.size.width, box.size.height);
        for (unsigned i = 0; i < found; ++i) {
            const CGRect at = frames[i];
            const TouchLayout layout = found == 2 ? (at.origin.x == box.origin.x ? kLeftHalf : kRightHalf) :
                                       (at.size.width == builtIn.width ? kFull : kFloating);
            if (found == 2) printf("panel %g %g %g %g\n", at.origin.x, at.origin.y, at.size.width, at.size.height);
            // Window bounds do not expose the active page. Report each possible map explicitly.
            for (unsigned p = 0; p <= (layout == kFull ? 0u : (unsigned)kSymbols); ++p) {
                if (layout != kFull) printf("possible-page %u\n", p);
                TouchBoard b = touch_board(layout, (TouchPage)p, false, at.size.width, at.size.height);
                for (unsigned j = 0; j < b.count; ++j) {
                    const TouchSlot slot = b.slots[j];
                    const unsigned key = slot.code & ~kShifted;
                    NSString *label = layoutLabel(layout, (TouchPage)p, slot.code);
                    const TouchRect r = slot.r;
                    printf("key %#x %.1f %.1f %s %s\n", key < kNone ? kTouchKeys[key].usage : key + 0x100,
                           at.origin.x + r.x + r.w / 2, at.origin.y + r.y + r.h / 2,
                           [(label ?: (slot.code & kShifted ? shifted : plain)[key]) UTF8String],
                           [(slot.code == kSplit && layout == kFull ? @"pg up" :
                             slot.code == kFloat && layout == kFull ? @"pg dn" : label ?: shifted[key]) UTF8String]);
                }
            }
        }
        return 0;
    }
    puts("keyboard hidden");
    return 1;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 2 && !strcmp(argv[1], "--layout")) return printLayout();
        [NSApplication sharedApplication];
        keyboard = [Keyboard new];
        [NSApp run];
    }
}
