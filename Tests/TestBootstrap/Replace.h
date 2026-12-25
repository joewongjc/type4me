#import <Foundation/Foundation.h>
#import <objc/runtime.h>

/// Replaces a method the class has or inherits and returns the original.
/// Refuses to run the tests if there is no such method.
IMP replace(Class cls, SEL selector, id block) __attribute__((visibility("hidden")));
