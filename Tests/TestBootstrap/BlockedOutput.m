#import "TestBootstrap.h"
#import "Replace.h"
#import <AppKit/AppKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreAudio/CoreAudio.h>
#import <Speech/Speech.h>
#import <dlfcn.h>

// Tests share the Mac with its user, and the test process has the Accessibility
// permission of whatever started it. A key press simulated by a test would
// therefore reach the app the user is working in, and a test could read what
// the user has selected there. Nothing below reaches the system; each attempt
// is noted, and QuietSuiteGuard fails the test.

static NSMutableArray<NSString *> *attempts;

void blocked(NSString *what) {
    @synchronized (NSWorkspace.class) {
        if (attempts == nil) attempts = [NSMutableArray new];
        [attempts addObject:what];
    }
}

NSArray<NSString *> *type4me_take_blocked_output(void) {
    @synchronized (NSWorkspace.class) {
        NSString *refused = refused_connections();
        NSArray *taken = [attempts ?: @[] arrayByAddingObjectsFromArray:refused ? @[refused] : @[]];
        attempts = nil;
        return taken;
    }
}

#pragma mark - C functions

// The app's code is linked into the test bundle together with this file, so its
// calls go to these definitions instead of those in the system frameworks.

/// The function of the system that a definition below stands in for.
static void *in_system(const char *framework, const char *function) {
    void *image = dlopen(framework, RTLD_LAZY);
    void *address = image ? dlsym(image, function) : NULL;
    if (address == NULL) {
        fprintf(stderr, "Refusing to run tests: %s has no %s\n", framework, function);
        abort();
    }
    return address;
}

static NSString *describe(CGEventRef event) {
    CGEventType type = event ? CGEventGetType(event) : kCGEventNull;
    if (type != kCGEventKeyDown && type != kCGEventKeyUp && type != kCGEventFlagsChanged) {
        return [NSString stringWithFormat:@"an input event of type %u", type];
    }
    return [NSString stringWithFormat:@"a keyboard event (type %u, key code %lld, flags 0x%llx)", type,
            CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode), CGEventGetFlags(event)];
}

void CGEventPost(CGEventTapLocation tap, CGEventRef event) {
    blocked([@"post " stringByAppendingString:describe(event)]);
}

void CGEventPostToPid(pid_t pid, CGEventRef event) {
    blocked([@"post to a process " stringByAppendingString:describe(event)]);
}

/// An active tap would sit between the user's keyboard and every app.
CFMachPortRef CGEventTapCreate(CGEventTapLocation tap, CGEventTapPlacement place, CGEventTapOptions options,
                               CGEventMask events, CGEventTapCallBack callback, void *info) {
    blocked(@"listen to the keyboard with an event tap");
    return NULL;
}

AXError AXUIElementSetAttributeValue(AXUIElementRef element, CFStringRef attribute, CFTypeRef value) {
    blocked([NSString stringWithFormat:@"set %@ in an app through Accessibility", attribute]);
    return kAXErrorCannotComplete;
}

AXError AXUIElementPerformAction(AXUIElementRef element, CFStringRef action) {
    blocked([NSString stringWithFormat:@"perform %@ in an app through Accessibility", action]);
    return kAXErrorCannotComplete;
}

// Reading is blocked as well. It would hand the user's own text to a test, and
// make the result depend on the app in front: Type4Me presses Command-C only if
// it cannot read the selected text.

static AXError blocked_read(CFStringRef attribute) {
    blocked([NSString stringWithFormat:@"read %@ of an app through Accessibility", attribute]);
    return kAXErrorCannotComplete;
}

AXError AXUIElementCopyAttributeValue(AXUIElementRef element, CFStringRef attribute, CFTypeRef *value) {
    *value = NULL;
    return blocked_read(attribute);
}

AXError AXUIElementCopyParameterizedAttributeValue(AXUIElementRef element, CFStringRef attribute,
                                                   CFTypeRef parameter, CFTypeRef *value) {
    *value = NULL;
    return blocked_read(attribute);
}

AXError AXUIElementIsAttributeSettable(AXUIElementRef element, CFStringRef attribute, Boolean *settable) {
    *settable = false;
    return blocked_read(attribute);
}

AXError AXObserverCreate(pid_t application, AXObserverCallback callback, AXObserverRef *observer) {
    *observer = NULL;
    blocked(@"observe an app through Accessibility");
    return kAXErrorCannotComplete;
}

/// Only asking whether the permission is there shows no window.
Boolean AXIsProcessTrustedWithOptions(CFDictionaryRef options) {
    if ([((__bridge NSDictionary *)options)[(__bridge id)kAXTrustedCheckOptionPrompt] boolValue]) {
        blocked(@"ask the user for the Accessibility permission");
        return false;
    }
    static Boolean (*isTrusted)(CFDictionaryRef);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        isTrusted = in_system("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices",
                              "AXIsProcessTrustedWithOptions");
    });
    return isTrusted(options);
}

OSStatus AudioObjectSetPropertyData(AudioObjectID object, const AudioObjectPropertyAddress *address,
                                    UInt32 qualifierSize, const void *qualifier, UInt32 size, const void *data) {
    if (object == kAudioObjectSystemObject && address->mSelector == kAudioHardwarePropertyProcessInputMute) {
        // Mutes only the input of this process, so a test may use it.
        static OSStatus (*set)(AudioObjectID, const AudioObjectPropertyAddress *, UInt32, const void *, UInt32, const void *);
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            set = in_system("/System/Library/Frameworks/CoreAudio.framework/CoreAudio", "AudioObjectSetPropertyData");
        });
        return set(object, address, qualifierSize, qualifier, size, data);
    }
    blocked(@"change a setting of an audio device, such as its volume");
    return kAudioHardwareIllegalOperationError;
}

/// Without this, a build that links the app as a library of its own would send
/// real input again and no test would notice.
static void require_app_in_this_image(void) {
    Class app = NSClassFromString(@"Type4Me.HotkeyManager");
    Dl_info own;
    if (app == Nil) return; // A test target without the app.
    if (dladdr(&attempts, &own) == 0 || strcmp(own.dli_fname, class_getImageName(app)) != 0) {
        fputs("Refusing to run tests: simulated input cannot be blocked, the app is linked separately\n", stderr);
        abort();
    }
}

#pragma mark - Other programs

static NSError *refusal(void) {
    return [NSError errorWithDomain:NSCocoaErrorDomain code:NSUserCancelledError
                           userInfo:@{NSLocalizedDescriptionKey: @"Blocked by TestBootstrap"}];
}

/// Commands that press keys, open something or change this Mac. Everything else
/// runs, because tests use scripts and disk images of their own.
static NSString *command_that_disturbs(NSTask *task) {
    NSString *command = task.executableURL.path;
    NSArray<NSString *> *arguments = task.arguments;
    if ([command isEqualToString:@"/bin/sh"] && arguments.count > 1 && [arguments[0] isEqualToString:@"-c"]) {
        command = [arguments[1] componentsSeparatedByString:@" "].firstObject;
    }
    NSArray *disturbing = @[@"osascript", @"open", @"brightness", @"pmset", @"screencapture", @"tccutil"];
    return [disturbing containsObject:command.lastPathComponent] ? command : nil;
}

static void keep_other_programs_alone(void) {
    Class workspace = NSWorkspace.class;
    replace(workspace, @selector(openURL:), ^BOOL(id self, NSURL *url) {
        blocked([@"open a URL with scheme " stringByAppendingString:url.scheme ?: @"none"]);
        return NO;
    });
    for (NSString *name in @[@"openURL:configuration:completionHandler:",
                             @"openApplicationAtURL:configuration:completionHandler:"]) {
        replace(workspace, NSSelectorFromString(name),
                ^(id self, NSURL *url, id configuration, void (^completion)(NSRunningApplication *, NSError *)) {
            blocked(@"open an app or a URL");
            if (completion) completion(nil, refusal());
        });
    }
    replace(workspace, @selector(activateFileViewerSelectingURLs:), ^(id self, NSArray *urls) {
        blocked(@"show files in Finder");
    });
    replace(NSRunningApplication.class, @selector(activateWithOptions:), ^BOOL(id self, NSUInteger options) {
        blocked(@"bring another app to the front");
        return NO;
    });

    SEL launch = @selector(launchAndReturnError:);
    __block BOOL (*launchTask)(id, SEL, NSError **);
    launchTask = (void *)replace(object_getClass([NSTask new]), launch, ^BOOL(NSTask *self, NSError **error) {
        NSString *command = command_that_disturbs(self);
        if (command == nil) return launchTask(self, launch, error);
        blocked([@"run " stringByAppendingString:command]);
        if (error) *error = refusal();
        return NO;
    });
}

#pragma mark - The user's attention

static void ask_for_no_permission(void) {
    replace(object_getClass(AVCaptureDevice.class), @selector(requestAccessForMediaType:completionHandler:),
            ^(id self, AVMediaType type, void (^completion)(BOOL)) {
        blocked(@"ask the user for access to the microphone or camera");
        completion(NO);
    });
    replace(object_getClass(SFSpeechRecognizer.class), @selector(requestAuthorization:),
            ^(id self, void (^completion)(SFSpeechRecognizerAuthorizationStatus)) {
        blocked(@"ask the user for the Speech Recognition permission");
        completion(SFSpeechRecognizerAuthorizationStatusDenied);
    });
}

/// The user may be typing in another app.
static void stay_in_the_background(void) {
    replace(NSApplication.class, @selector(activateIgnoringOtherApps:), ^(id self, BOOL ignoringOtherApps) {
        blocked(@"come to the front");
    });
    replace(NSApplication.class, @selector(activate), ^(id self) {
        blocked(@"come to the front");
    });
}

/// Attempts QuietSuiteGuard did not see: those of a `@Test` function, and those
/// made after the last test was checked.
static void fail_for_late_attempts(void) {
    @autoreleasepool {
        NSArray<NSString *> *late = type4me_take_blocked_output();
        if (late.count == 0) return;
        fprintf(stderr, "error: Tests tried to %s. Inject a stand-in instead\n",
                [late componentsJoinedByString:@", "].UTF8String);
        fflush(NULL);
        _exit(1);
    }
}

/// Runs when the test bundle is loaded, before any test.
__attribute__((constructor))
static void block_output(void) {
    atexit(fail_for_late_attempts);
    @autoreleasepool {
        require_app_in_this_image();
        keep_other_programs_alone();
        ask_for_no_permission();
        stay_in_the_background();
    }
}
