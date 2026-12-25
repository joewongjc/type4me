#import "TestBootstrap.h"
#import "Replace.h"

// `UserDefaults.standard` of a test process belongs to `xctest`, so every
// checkout tested on this Mac shares it, and named suites can be those of an
// installed app. Each test process gets settings and an Application Support
// folder of its own instead, in a temporary directory removed when it exits.

static NSURL *root;
static NSMutableSet<NSString *> *usedDomains;

/// A domain named by a path is stored in that file.
static NSString *private_domain(NSString *name) {
    if (name == nil || [name hasPrefix:@"/"] || [name isEqualToString:NSGlobalDomain]) return name;
    NSString *path = [root URLByAppendingPathComponent:[@"Preferences/" stringByAppendingString:name]].path;
    @synchronized (usedDomains) { [usedDomains addObject:path]; }
    return path;
}

static id (*original_init)(__attribute__((ns_consumed)) id, SEL, NSString *) __attribute__((ns_returns_retained));
static id init_with_suite_name(__attribute__((ns_consumed)) id self, SEL selector, NSString *name)
    __attribute__((ns_returns_retained));
static id init_with_suite_name(__attribute__((ns_consumed)) id self, SEL selector, NSString *name) {
    return original_init(self, selector, private_domain(name));
}

static void isolate_defaults(void) {
    Class defaults = NSUserDefaults.class;

    SEL init = @selector(initWithSuiteName:);
    Method initMethod = class_getInstanceMethod(defaults, init);
    original_init = (void *)method_getImplementation(initMethod);
    class_replaceMethod(defaults, init, (IMP)init_with_suite_name, method_getTypeEncoding(initMethod));

    replace(object_getClass(defaults), @selector(standardUserDefaults), ^NSUserDefaults *(id self) {
        static NSUserDefaults *standard;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ standard = [[NSUserDefaults alloc] initWithSuiteName:@"standard"]; });
        return standard;
    });

    SEL read = @selector(persistentDomainForName:);
    __block NSDictionary *(*readDomain)(id, SEL, NSString *);
    readDomain = (void *)replace(defaults, read, ^NSDictionary *(NSUserDefaults *self, NSString *name) {
        return readDomain(self, read, private_domain(name));
    });
    SEL write = @selector(setPersistentDomain:forName:);
    __block void (*writeDomain)(id, SEL, NSDictionary *, NSString *);
    writeDomain = (void *)replace(defaults, write, ^(NSUserDefaults *self, NSDictionary *domain, NSString *name) {
        writeDomain(self, write, domain, private_domain(name));
    });
    SEL removal = @selector(removePersistentDomainForName:);
    __block void (*removeDomain)(id, SEL, NSString *);
    removeDomain = (void *)replace(defaults, removal, ^(NSUserDefaults *self, NSString *name) {
        removeDomain(self, removal, private_domain(name));
    });
}

static void isolate_application_support(void) {
    NSURL *support = [root URLByAppendingPathComponent:@"Application Support" isDirectory:YES];

    SEL list = @selector(URLsForDirectory:inDomains:);
    __block NSArray *(*urls)(id, SEL, NSSearchPathDirectory, NSSearchPathDomainMask);
    urls = (void *)replace(NSFileManager.class, list, ^NSArray *(NSFileManager *self, NSSearchPathDirectory directory, NSSearchPathDomainMask domains) {
        if (directory == NSApplicationSupportDirectory && domains == NSUserDomainMask) return @[support];
        return urls(self, list, directory, domains);
    });
    SEL single = @selector(URLForDirectory:inDomain:appropriateForURL:create:error:);
    __block NSURL *(*url)(id, SEL, NSSearchPathDirectory, NSSearchPathDomainMask, NSURL *, BOOL, NSError **);
    url = (void *)replace(NSFileManager.class, single, ^NSURL *(NSFileManager *self, NSSearchPathDirectory directory, NSSearchPathDomainMask domain, NSURL *near, BOOL create, NSError **error) {
        if (directory == NSApplicationSupportDirectory && domain == NSUserDomainMask) return support;
        return url(self, single, directory, domain, near, create, error);
    });
}

/// Runs when the test bundle is loaded, before any test.
__attribute__((constructor))
static void private_storage(void) {
    @autoreleasepool {
        usedDomains = [NSMutableSet set];
        NSString *name = [NSString stringWithFormat:@"Type4MeTests-%d-%@", getpid(), NSUUID.UUID.UUIDString];
        root = [[NSURL fileURLWithPath:NSTemporaryDirectory() isDirectory:YES] URLByAppendingPathComponent:name isDirectory:YES];
        for (NSString *folder in @[@"Preferences", @"Application Support"]) {
            NSError *error;
            if (![NSFileManager.defaultManager createDirectoryAtURL:[root URLByAppendingPathComponent:folder]
                                        withIntermediateDirectories:YES attributes:nil error:&error]) {
                fprintf(stderr, "Refusing to run tests: no private storage (%s)\n", error.localizedDescription.UTF8String);
                abort();
            }
        }
        isolate_defaults();
        isolate_application_support();
        atexit_b(^{
            @autoreleasepool {
                // The preferences daemon would write the files again later.
                NSArray *domains;
                @synchronized (usedDomains) { domains = usedDomains.allObjects; }
                for (NSString *domain in domains) {
                    [NSUserDefaults.standardUserDefaults removePersistentDomainForName:domain];
                    CFPreferencesAppSynchronize((__bridge CFStringRef)domain);
                }
                [NSFileManager.defaultManager removeItemAtURL:root error:NULL];
            }
        });
    }
}
