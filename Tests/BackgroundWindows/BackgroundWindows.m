// SPDX-License-Identifier: GPL-3.0-or-later
//
// Keeps the windows that tests open behind the desktop picture, so a run does not cover the
// screen of whoever is working on the Mac. The window server still composites them there, at the
// same place and size, so captures of them (WindowSnapshots.image) do not change.
//
// It runs when the test bundle loads and covers every window of the process, also those the app's
// own controllers open. ESCLOP_SHOW_TEST_WINDOWS=1 leaves the windows in front, to watch a test.

@import AppKit;
@import ObjectiveC;

static void sendBehindDesktop(NSWindow *window) {
    window.level = CGWindowLevelForKey(kCGDesktopWindowLevelKey) - 1;
}

/// Runs `sendBehindDesktop` before NSWindow's own `selector`, which takes the sender.
static void wrapAction(SEL selector) {
    Method method = class_getInstanceMethod(NSWindow.class, selector);
    void (*original)(id, SEL, id) = (void (*)(id, SEL, id))method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^(NSWindow *window, id sender) {
        sendBehindDesktop(window);
        original(window, selector, sender);
    }));
}

/// The same for a `selector` without arguments.
static void wrapPlain(SEL selector) {
    Method method = class_getInstanceMethod(NSWindow.class, selector);
    void (*original)(id, SEL) = (void (*)(id, SEL))method_getImplementation(method);
    method_setImplementation(method, imp_implementationWithBlock(^(NSWindow *window) {
        sendBehindDesktop(window);
        original(window, selector);
    }));
}

__attribute__((constructor)) static void keepTestWindowsBehindDesktop(void) {
    if ([NSProcessInfo.processInfo.environment[@"ESCLOP_SHOW_TEST_WINDOWS"] isEqualToString:@"1"]) return;
    wrapAction(@selector(orderFront:));
    wrapPlain(@selector(orderFrontRegardless));
    wrapAction(@selector(makeKeyAndOrderFront:));
}
