#import "TestBootstrap.h"
#import "Replace.h"
#import <AppKit/AppKit.h>

// The suite runs on a Mac someone is using. Tests exercise the real window
// controllers, so the windows are kept off screen here, below all of them,
// instead of in each controller: a window that is ordered in only remembers
// that it would be visible, and `isVisible` reports it.

static const char visibleKey = 0;

static void set_visible(NSWindow *window, BOOL visible) {
    objc_setAssociatedObject(window, &visibleKey, visible ? @YES : nil, OBJC_ASSOCIATION_RETAIN);
}

IMP replace(Class cls, SEL selector, id block) {
    Method method = class_getInstanceMethod(cls, selector);
    if (method == NULL) {
        fprintf(stderr, "Refusing to run tests: %s has no %s to intercept\n",
                class_getName(cls), sel_getName(selector));
        abort();
    }
    IMP original = method_getImplementation(method);
    class_replaceMethod(cls, selector, imp_implementationWithBlock(block), method_getTypeEncoding(method));
    return original;
}

static void keep_windows_off_screen(void) {
    Class window = NSWindow.class;

    for (NSString *name in @[@"orderFront:", @"orderBack:", @"makeKeyAndOrderFront:"]) {
        replace(window, NSSelectorFromString(name), ^(NSWindow *self, id sender) {
            set_visible(self, YES);
        });
    }
    replace(window, @selector(orderFrontRegardless), ^(NSWindow *self) {
        set_visible(self, YES);
    });

    SEL order = @selector(orderWindow:relativeTo:);
    __block void (*orderWindow)(id, SEL, NSWindowOrderingMode, NSInteger);
    orderWindow = (void *)replace(window, order, ^(NSWindow *self, NSWindowOrderingMode place, NSInteger other) {
        set_visible(self, place != NSWindowOut);
        if (place == NSWindowOut) orderWindow(self, order, place, other);
    });

    SEL out = @selector(orderOut:);
    __block void (*orderOut)(id, SEL, id);
    orderOut = (void *)replace(window, out, ^(NSWindow *self, id sender) {
        set_visible(self, NO);
        orderOut(self, out, sender);
    });

    SEL closeSelector = @selector(close);
    __block void (*closeWindow)(id, SEL);
    closeWindow = (void *)replace(window, closeSelector, ^(NSWindow *self) {
        set_visible(self, NO);
        closeWindow(self, closeSelector);
    });

    SEL visible = @selector(isVisible);
    __block BOOL (*isVisible)(id, SEL);
    isVisible = (void *)replace(window, visible, ^BOOL(NSWindow *self) {
        return objc_getAssociatedObject(self, &visibleKey) != nil || isVisible(self, visible);
    });

    // Nobody would see the alert, so the test would wait for an answer forever.
    replace(NSApplication.class, @selector(runModalForWindow:), ^NSModalResponse(NSApplication *self, NSWindow *modal) {
        [NSException raise:NSInternalInconsistencyException
                    format:@"A test opened a modal window (%@); inject the answer instead", modal];
        return NSModalResponseAbort;
    });
}

static void keep_silent(void) {
    // Reports success, so the caller does not go on to its fallback sound.
    Class player = NSClassFromString(@"AVAudioPlayer");
    if (player != Nil) {
        replace(player, NSSelectorFromString(@"play"), ^BOOL(id self) { return YES; });
        replace(player, NSSelectorFromString(@"playAtTime:"), ^BOOL(id self, NSTimeInterval time) { return YES; });
    }
}

/// Gives this process a clipboard of its own as `NSPasteboard.general`, so tests
/// neither replace nor read what the user copied.
static void keep_clipboard_private(void) {
    replace(object_getClass(NSPasteboard.class), @selector(generalPasteboard), ^NSPasteboard *(id self) {
        static NSPasteboard *pasteboard;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            // pasteboardWithUniqueName is a time stamp: processes started together can share it.
            pasteboard = [NSPasteboard pasteboardWithName:[@"Type4MeTests.general." stringByAppendingString:NSUUID.UUID.UUIDString]];
            atexit_b(^{ [pasteboard releaseGlobally]; });
        });
        return pasteboard;
    });
}

/// Runs when the test bundle is loaded, before any test.
__attribute__((constructor))
static void quiet_appkit(void) {
    @autoreleasepool {
        keep_windows_off_screen();
        keep_silent();
        keep_clipboard_private();
        // Lives in the test target because it needs XCTest.
        Class guard = NSClassFromString(@"Type4MeQuietSuiteGuard");
        SEL install = NSSelectorFromString(@"install");
        if ([guard respondsToSelector:install]) {
            ((void (*)(id, SEL))[guard methodForSelector:install])(guard, install);
        }
    }
}
