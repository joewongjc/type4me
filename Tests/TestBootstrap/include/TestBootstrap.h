#include <stdbool.h>

/// Whether the system may show keychain windows for this process.
bool type4me_keychain_prompts_allowed(void);

#ifdef __OBJC__
#import <Foundation/Foundation.h>

/// What the process has tried to send to the system or to other apps since the
/// last call, such as a simulated key press. None of it was sent.
NSArray<NSString *> *_Nonnull type4me_take_blocked_output(void);
#endif
