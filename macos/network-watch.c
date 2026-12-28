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

#include <arpa/inet.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <net/if_types.h>
#include <string.h>
#include <sys/ioctl.h>

// Read the interface addresses together. Never fall back to another interface.
static int link_snapshot(const char *name)
{
    struct ifreq req = {0};
    if (strncmp(name, "en", 2) || !name[2] || name[2 + strspn(name+2, "0123456789")] ||
        strlcpy(req.ifr_name, name, sizeof(req.ifr_name)) >= sizeof(req.ifr_name)) return 1;
    struct ifaddrs *list;
    if (getifaddrs(&list)) return 1;
    char ip[INET_ADDRSTRLEN] = {0};
    unsigned char mac[6] = {0};
    bool found = false;
    for (struct ifaddrs *it = list; it; it = it->ifa_next) {
        if (!it->ifa_addr || strcmp(name, it->ifa_name) ||
            (it->ifa_flags & (IFF_UP | IFF_RUNNING)) != (IFF_UP | IFF_RUNNING)) continue;
        if (it->ifa_addr->sa_family == AF_INET && !ip[0])
            inet_ntop(AF_INET, &((struct sockaddr_in *)it->ifa_addr)->sin_addr, ip, sizeof(ip));
        if (it->ifa_addr->sa_family == AF_LINK) {
            struct sockaddr_dl *dl = (struct sockaddr_dl *)it->ifa_addr;
            if (dl->sdl_type == IFT_ETHER && dl->sdl_alen == sizeof(mac)) {
                memcpy(mac, LLADDR(dl), sizeof(mac));
                found = true;
            }
        }
    }
    freeifaddrs(list);
    if (!found || !ip[0]) return 1;
    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) return 1;
    int result = ioctl(fd, SIOCGIFMTU, &req);
    close(fd);
    if (result || req.ifr_mtu < 68) return 1;
    printf("%02x:%02x:%02x:%02x:%02x:%02x %d %s\n",
           mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], req.ifr_mtu, ip);
    return 0;
}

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
    if (argc == 3 && !strcmp(argv[1], "--link")) return link_snapshot(argv[2]);
    if (argc != 4 && argc != 6) return 2;
    pid_t parent = atoi(argv[1]), engine = atoi(argv[2]);
    const char *voice = argv[3];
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
            if (argc == 6) poll_voice(argv[4], argv[5]);
            struct stat st;
            time_t now = time(NULL);
            bool calls = stat(voice, &st) == 0 && st.st_size > 0;
            bool udp = calls && difftime(now, st.st_mtime) <= 8;
            if (calls) {
                char event[64];
                snprintf(event, sizeof(event), "tick %lld %d", (long long)now, udp);
                emit(event);
            }
        }
    });
    dispatch_resume(timer);
    emit("check");
    dispatch_main();
}
