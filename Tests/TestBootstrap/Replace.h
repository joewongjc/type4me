#import <Foundation/Foundation.h>
#import <objc/runtime.h>

/// Replaces a method the class has or inherits and returns the original.
/// Refuses to run the tests if there is no such method.
IMP replace(Class cls, SEL selector, id block) __attribute__((visibility("hidden")));

/// Notes something a test tried to do and must not. QuietSuiteGuard fails it.
void blocked(NSString *what) __attribute__((visibility("hidden")));

/// What the sandbox has refused since the last call, if anything.
NSString *refused_connections(void) __attribute__((visibility("hidden")));
