#include <stdbool.h>

/// Whether the system may show keychain windows for this process.
bool type4me_keychain_prompts_allowed(void);

/// Whether `TestBootstrap` removes this environment variable, because it holds
/// a credential or names a proxy.
bool type4me_is_private_variable(const char *_Nonnull name);

#ifdef __OBJC__
#import <Foundation/Foundation.h>

/// What the process has tried to send to the system or to other apps since the
/// last call, such as a simulated key press, or to a host other than this Mac.
/// None of it was sent.
NSArray<NSString *> *_Nonnull type4me_take_blocked_output(void);
#endif
