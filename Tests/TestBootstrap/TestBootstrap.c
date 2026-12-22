#include "TestBootstrap.h"
#include <Security/Security.h>
#include <stdio.h>
#include <stdlib.h>

// The only process-wide switch for the login keychain is deprecated, and
// kSecUseAuthenticationUI would have to be passed by every single query.
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

bool type4me_keychain_prompts_allowed(void) {
    Boolean allowed = true;
    return SecKeychainGetUserInteractionAllowed(&allowed) != errSecSuccess || allowed;
}

/// Runs when the test bundle is loaded, before any test. A keychain access that
/// would open a window then fails instead, so the suite can run unattended.
__attribute__((constructor))
static void disable_keychain_prompts(void) {
    SecKeychainSetUserInteractionAllowed(false);
    if (type4me_keychain_prompts_allowed()) {
        fputs("Refusing to run tests: keychain windows could not be disabled\n", stderr);
        abort();
    }
}
