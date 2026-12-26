#import "TestBootstrap.h"
#import "Replace.h"
#include <crt_externs.h>
#include <errno.h>
#include <netinet/in.h>
#include <sandbox.h>
#include <signal.h>
#include <stdatomic.h>
#include <sys/socket.h>

// A test once took the credentials in its developer's shell and connected to
// the real speech service with them. Tests may talk to servers of their own on
// this Mac, and nothing else:
//
// 1. Variables that hold credentials are removed from the environment.
// 2. URLSession refuses every other host. It names the host, and it is the only
//    layer that notices a proxy on this Mac passing a request on.
// 3. A sandbox makes the kernel refuse every other address, whatever code asks,
//    including child processes.
//
// Each attempt is noted, and QuietSuiteGuard fails the test. A fake server must
// be reached at 127.0.0.1: looking up the name "localhost" can count as one.

/// The tests that opt in to the real Codex CLI, which needs the network.
static BOOL runs_live_codex(void) {
    const char *value = getenv("TYPE4ME_LIVE_CODEX_TEST");
    return value != NULL && strcmp(value, "1") == 0;
}

#pragma mark - Environment

bool type4me_is_private_variable(const char *name) {
    if (strncasecmp(name, "TYPE4ME_", 8) == 0) return false;
    if (strncasecmp(name, "VOLC_", 5) == 0) return true;
    for (const char **part = (const char *[]){"KEY", "TOKEN", "SECRET", "PASSWORD", "PASSWD", "CREDENTIAL", NULL}; *part; part++) {
        if (strcasestr(name, *part) != NULL) return true;
    }
    // A child process would reach the network through a proxy on this Mac.
    size_t length = strlen(name);
    return length >= 6 && strcasecmp(name + length - 6, "_PROXY") == 0 && !runs_live_codex();
}

static void forget_credentials(void) {
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (char **entry = *_NSGetEnviron(); *entry; entry++) {
        const char *end = strchr(*entry, '=');
        if (end == NULL) continue;
        NSString *name = [[NSString alloc] initWithBytes:*entry length:end - *entry encoding:NSUTF8StringEncoding];
        if (name != nil && type4me_is_private_variable(name.UTF8String)) [names addObject:name];
    }
    for (NSString *name in names) unsetenv(name.UTF8String);
}

#pragma mark - URLSession

static BOOL is_this_mac(NSURL *url) {
    NSString *host = [url.host stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"[]"]];
    return [@[@"localhost", @"127.0.0.1", @"::1"] containsObject:host.lowercaseString ?: @""];
}

/// Names only the host, because the rest of a URL can hold a key.
static void refuse(NSURL *url) {
    blocked([@"connect to " stringByAppendingString:url.host ?: @"a host without a name"]);
}

/// Asked after the protocols a test puts into its session to answer requests
/// itself, and before those of the system.
@interface Type4MeNoNetworkProtocol : NSURLProtocol
@end

@implementation Type4MeNoNetworkProtocol
+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    return [@[@"http", @"https"] containsObject:request.URL.scheme.lowercaseString ?: @""] && !is_this_mac(request.URL);
}
+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}
- (void)startLoading {
    refuse(self.request.URL);
    [self.client URLProtocol:self
            didFailWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNotConnectedToInternet
                                             userInfo:@{NSLocalizedDescriptionKey: @"Blocked by TestBootstrap"}]];
}
- (void)stopLoading {
}
@end

static NSURLSessionConfiguration *without_network(NSURLSessionConfiguration *configuration) {
    NSArray<Class> *system = NSURLSessionConfiguration.ephemeralSessionConfiguration.protocolClasses;
    NSMutableArray<Class> *protocols = [configuration.protocolClasses ?: @[] mutableCopy];
    NSUInteger place = [protocols indexOfObjectPassingTest:^BOOL(Class protocol, NSUInteger index, BOOL *stop) {
        return [system containsObject:protocol];
    }];
    [protocols insertObject:Type4MeNoNetworkProtocol.class atIndex:place == NSNotFound ? protocols.count : place];
    configuration = [configuration copy];
    configuration.protocolClasses = protocols;
    return configuration;
}

static void keep_url_sessions_on_this_mac(void) {
    [NSURLProtocol registerClass:Type4MeNoNetworkProtocol.class]; // For the shared session.

    Class session = object_getClass(NSURLSession.class);
    SEL plain = @selector(sessionWithConfiguration:);
    __block NSURLSession *(*makePlain)(id, SEL, NSURLSessionConfiguration *);
    makePlain = (void *)replace(session, plain, ^NSURLSession *(id self, NSURLSessionConfiguration *configuration) {
        return makePlain(self, plain, without_network(configuration));
    });
    SEL delegated = @selector(sessionWithConfiguration:delegate:delegateQueue:);
    __block NSURLSession *(*makeDelegated)(id, SEL, NSURLSessionConfiguration *, id, NSOperationQueue *);
    makeDelegated = (void *)replace(session, delegated, ^NSURLSession *(id self, NSURLSessionConfiguration *configuration, id delegate, NSOperationQueue *queue) {
        return makeDelegated(self, delegated, without_network(configuration), delegate, queue);
    });

    // A WebSocket asks no NSURLProtocol.
    SEL resume = @selector(resume);
    __block void (*resumeTask)(id, SEL);
    resumeTask = (void *)replace(NSURLSessionTask.class, resume, ^(NSURLSessionTask *self) {
        if ([self isKindOfClass:NSURLSessionWebSocketTask.class] && !is_this_mac(self.originalRequest.URL)) {
            refuse(self.originalRequest.URL);
            [self cancel];
        }
        resumeTask(self, resume);
    });
}

#pragma mark - Everything else

static atomic_int refusals;

static void note_refusal(int signal) {
    atomic_fetch_add(&refusals, 1);
}

NSString *refused_connections(void) {
    int count = atomic_exchange(&refusals, 0);
    return count == 0 ? nil : [NSString stringWithFormat:@"reach the network, refused by the sandbox (%d times)", count];
}

/// Connecting a UDP socket sends nothing, and this address belongs to nobody.
static BOOL can_reach_other_hosts(void) {
    struct sockaddr_in nobody = {.sin_len = sizeof nobody, .sin_family = AF_INET, .sin_port = htons(9)};
    nobody.sin_addr.s_addr = htonl(0xC0000201); // 192.0.2.1
    int probe = socket(AF_INET, SOCK_DGRAM, 0);
    int result = connect(probe, (struct sockaddr *)&nobody, sizeof nobody);
    BOOL refused = result != 0 && errno == EPERM;
    close(probe);
    return !refused;
}

/// The signal tells this process of a refusal, and ends a child process.
/// Looking up a name also leaves this Mac. Refusing the socket of mDNSResponder
/// stops `getaddrinfo` and the like. They still find "localhost", but asking for
/// it is noted too. NWConnection asks another system service, so its lookup is
/// neither refused nor noted, only the connection that follows; refusing that
/// service as well would keep URLSession and NWConnection from "localhost".
///
/// nsurlsessiond makes the connections of background sessions. `ps` is setuid,
/// which a sandboxed process may not run otherwise.
static const char *const profile =
    "(version 1)"
    "(allow default)"
    "(deny network-outbound (with send-signal SIGUSR2)"
    " (remote ip \"*:*\") (literal \"/private/var/run/mDNSResponder\"))"
    "(allow network-outbound (remote ip \"localhost:*\"))"
    "(deny mach-lookup (with send-signal SIGUSR2) (global-name \"com.apple.nsurlsessiond\"))"
    "(allow process-exec* (literal \"/bin/ps\") (with no-sandbox))";

static void enter_sandbox(void) {
    if (runs_live_codex()) return;
    signal(SIGUSR2, note_refusal);
    char *error = NULL;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    int result = sandbox_init(profile, 0, &error);
#pragma clang diagnostic pop
    // Fails inside another sandbox, which will do if it has no network either.
    if (can_reach_other_hosts()) {
        fprintf(stderr, "Refusing to run tests: the network could not be closed off (%s)\n",
                result == 0 ? "the sandbox has no effect" : error ?: "unknown error");
        abort();
    }
    atomic_store(&refusals, 0);
}

/// Runs when the test bundle is loaded, before any test.
__attribute__((constructor))
static void block_network(void) {
    @autoreleasepool {
        forget_credentials();
        keep_url_sessions_on_this_mac();
        enter_sandbox();
    }
}
