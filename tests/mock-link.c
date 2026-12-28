#include <stdbool.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>
int macos_utun_open(char *name, unsigned long len) { strlcpy(name,"utun50",len); return atoi(getenv("TEST_TUN")); }
void macsend_set_tunnel(int fd, const char *name) {}
bool macsend_preinit(void) { return true; }
bool macsend_to_tunnel(const char *ifout) { return false; }
bool macsend_local(sa_family_t f,const void *p,size_t l) { return false; }
void macsend_cleanup(void) {}
bool macsend_packet(sa_family_t f, const void *p, size_t l)
{
    static bool first = true;
    if (first)
    {
        first = false;
        const char *rejection = getenv("TEST_REJECT_FIRST");
        if (rejection)
        {
            errno = atoi(rejection);
            return false;
        }
    }
    return write(atoi(getenv("TEST_LINK")), p, l) == (ssize_t)l;
}

bool macsend_reserved(sa_family_t f, void *p, size_t l)
{
    return macsend_packet(f, p, l);
}
