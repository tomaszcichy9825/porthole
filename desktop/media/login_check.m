// Checks signing in, and signing in again when the session has expired, against
//     tools/mock_frigate.py --port 5056 --auth demo:porthole-test
// Build and run with `make logincheck`.
#include "media.m"

uint64_t blood_ui_post_event(uint64_t h, uint64_t k, uint64_t m, int64_t a, int64_t b) { return 0; }

static int64_t wait_http(uint64_t want) {
    for (int i = 0; i < 500; i++) {
        uint64_t id, len; int64_t status;
        while (pm_next(&id, &status, &len)) if (id == want) return status;
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
    }
    return -9;
}

static int try_login(NSString *user, NSString *pw) {
    __block int got = -9;
    login(user, pw, ^(int s) { got = s; });
    for (int i = 0; i < 500 && got == -9; i++) CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.01, false);
    return got;
}

static void forget_session(void) {
    NSHTTPCookieStorage *jar = NSHTTPCookieStorage.sharedHTTPCookieStorage;
    for (NSHTTPCookie *c in [jar cookiesForURL:url_for(@"/")]) [jar deleteCookie:c];
}

static int bad;
static void say(bool ok, const char *what) { printf("%s %s\n", ok ? "ok  " : "FAIL", what); bad += !ok; }

int main(void) {
    @autoreleasepool {
        const char *server = "http://localhost:5056", *path = "/api/config";
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        pm_start(0, (const uint8_t *)server, strlen(server));
        forget_session();
        pm_get(1, (const uint8_t *)path, strlen(path));
        say(wait_http(1) == 401, "without a login the server's refusal comes through");
        say(try_login(@"demo", @"wrong") == 401, "a wrong password is refused");
        say(try_login(@"demo", @"porthole-test") == 200, "the right one signs in");
        [d setObject:@"demo" forKey:@"user"];
        save_password(@"demo", @"porthole-test");
        forget_session();
        for (uint64_t i = 2; i < 6; i++) pm_get(i, (const uint8_t *)path, strlen(path));
        say(wait_http(5) == 200, "an expired session signs in again by itself");
        SecItemDelete((__bridge CFDictionaryRef)keychain_query(@"demo"));
        [d removeObjectForKey:@"user"];
        forget_session();
        g_base = @"http://localhost:1";
        say(try_login(@"demo", @"x") == 0, "a server that is not there is reported");
    }
    return bad != 0;
}
