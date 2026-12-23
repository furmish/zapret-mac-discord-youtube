// Notify run.sh on a private pipe. Only the supervisor changes PF and routes.
#include <SystemConfiguration/SystemConfiguration.h>
#include <IOKit/IOMessage.h>
#include <IOKit/pwr_mgt/IOPMLib.h>
#include <dispatch/dispatch.h>
#include <signal.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include "voice-observer.h"

static io_connect_t power;
static dispatch_source_t networkTimer;

static void emit(const char *event)
{
    if (puts(event) < 0 || fflush(stdout)) _exit(1);
}

static void networkChanged(SCDynamicStoreRef store, CFArrayRef keys, void *context)
{
    (void)store; (void)keys; (void)context;
    // The global route and interface keys often change in a single burst.
    dispatch_source_set_timer(networkTimer, dispatch_time(DISPATCH_TIME_NOW, 100*NSEC_PER_MSEC),
                              DISPATCH_TIME_FOREVER, 20*NSEC_PER_MSEC);
}

static void powerChanged(void *context, io_service_t service, natural_t message, void *arg)
{
    (void)context; (void)service;
    switch (message) {
    case kIOMessageCanSystemSleep:
    case kIOMessageSystemWillSleep:
        IOAllowPowerChange(power, (long)arg);
        break;
    case kIOMessageSystemHasPoweredOn:
        emit("wake");
        break;
    }
}

static void watchExit(pid_t pid)
{
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, pid,
                                                     DISPATCH_PROC_EXIT, dispatch_get_main_queue());
    if (!source) _exit(1);
    dispatch_source_set_event_handler(source, ^{ _exit(0); });
    dispatch_resume(source);
    // Close the race if the process has already exited before registration.
    if (kill(pid, 0) < 0) _exit(1);
}

int main(int argc, char **argv)
{
    if (argc != 5 && argc != 7) return 2;
    pid_t parent = atoi(argv[1]), engine = atoi(argv[2]);
    const char *hints = argv[3], *voice = argv[4];
    if (parent <= 1 || getppid() != parent || engine < 0) return 2;
    watchExit(parent);
    if (engine) watchExit(engine);

    dispatch_queue_t queue = dispatch_get_main_queue();
    networkTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_event_handler(networkTimer, ^{ emit("network"); });
    dispatch_resume(networkTimer);
    const void *patterns[] = { CFSTR("^State:/Network/Global/IPv[46]$"),
        CFSTR("^State:/Network/Interface/[^/]+/(IPv4|IPv6|Link)$") };
    CFArrayRef keys = CFArrayCreate(NULL, patterns, 2, &kCFTypeArrayCallBacks);
    SCDynamicStoreRef store = SCDynamicStoreCreate(NULL, CFSTR("ZapretMac"), networkChanged, NULL);
    bool listening = store && SCDynamicStoreSetNotificationKeys(store, NULL, keys)
                           && SCDynamicStoreSetDispatchQueue(store, queue);
    CFRelease(keys);

    IONotificationPortRef notifications = NULL;
    io_object_t notifier;
    power = IORegisterForSystemPower(NULL, &notifications, powerChanged, &notifier);
    if (power) IONotificationPortSetDispatchQueue(notifications, queue);

    // Check PF and neighbour entries even if macOS misses a notification.
    // No netstat or shell subprocess is needed for an idle tunnel.
    unsigned interval = listening ? 12 : 2;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, queue);
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                              (engine ? 1 : interval)*NSEC_PER_SEC, 100*NSEC_PER_MSEC);
    dispatch_source_set_event_handler(timer, ^{
        static unsigned ticks;
        if (!engine || ++ticks >= interval) {
            ticks = 0;
            emit("check");
        }
        if (engine) {
            if (argc == 7) poll_voice(argv[5], argv[6]);
            struct stat st;
            bool present = false, fresh = false;
            if (stat(hints, &st) == 0 && st.st_size > 0) {
                present = true;
                if (difftime(time(NULL), st.st_mtime) <= 8) {
                    emit("uploads");
                    fresh = true;
                }
            }
            if (stat(voice, &st) == 0 && st.st_size > 0) {
                present = true;
                if (difftime(time(NULL), st.st_mtime) <= 8) {
                    emit("voice");
                    fresh = true;
                }
            }
            if (present && !fresh) emit("idle");
        }
    });
    dispatch_resume(timer);
    emit("check");
    dispatch_main();
}
