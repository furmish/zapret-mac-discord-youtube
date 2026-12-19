#include <assert.h>
#include <arpa/inet.h>
#include "../nfq2/checksum.c"
int main(void)
{
    assert(from64to16(UINT64_C(0x00000001ffffffff)) == 1);
    struct in6_addr src6, dst6;
    assert(inet_pton(AF_INET6, "2001:db8::1", &src6) == 1);
    assert(inet_pton(AF_INET6, "2001:db8::2", &dst6) == 1);
    struct { struct udphdr header; uint8_t payload[2]; } packet = {0};
    packet.header.uh_sport = htons(50000);
    packet.header.uh_dport = htons(50001);
    packet.header.uh_ulen = htons(10);
    packet.payload[0] = 0x1d;
    packet.payload[1] = 0xc3;
    udp6_fix_checksum(&packet.header, 10, &src6, &dst6);
    assert(packet.header.uh_sum == 0xffff);
    return 0;
}
