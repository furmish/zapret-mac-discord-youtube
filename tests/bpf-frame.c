#include <assert.h>
#include <unistd.h>
#include "../nfq2/checksum.c"
static ssize_t capture(int fd, const void *data, size_t len);
#define write capture
#include "../nfq2/macsend.c"
#undef write

static uint8_t expected[65575 + ETHER_HDR_LEN];
static size_t size;
static ssize_t capture(int fd, const void *data, size_t len)
{
    assert(fd == 77 && len <= sizeof(expected));
    if (!size) {
        size = len;
        memcpy(expected, data, len);
    } else {
        assert(size == len && !memcmp(expected, data, len));
    }
    return len;
}
static void check(sa_family_t family, size_t len)
{
    static uint32_t storage[16400];
    uint8_t *packet = (uint8_t *)storage + 16;
    memset(storage, 0xaa, sizeof(storage));
    packet[0] = family == AF_INET ? 0x45 : 0x60;
    size = 0;
    assert(macsend_packet(family, packet, len));
    assert(size == len + ETHER_HDR_LEN);
    assert(macsend_reserved(family, packet, len));
    assert(packet[-15] == 0xaa && packet[len] == 0xaa);
}
int main(void)
{
    bpf_fd = 77;
    memset(source_mac, 1, 6);
    memset(gateway4_mac, 2, 6);
    memset(gateway6_mac, 3, 6);
    check(AF_INET, 20);
    check(AF_INET, 1500);
    check(AF_INET, 65535);
    check(AF_INET6, 40);
    check(AF_INET6, 65575);
    puts("BPF frames identical for IPv4 and IPv6.");
}
