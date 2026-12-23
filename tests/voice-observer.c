#include <assert.h>
#include "../macos/voice-observer.h"

static void packet(struct observer *o, unsigned index, struct bpf_program *program)
{
    struct voice_peer *p = &o->peers[index];
    bool v6 = p->local.family == AF_INET6;
    unsigned char frame[128] = {0}, *ip = frame+14, *udp = ip+(v6 ? 40 : 20);
    unsigned char *src = ip+(v6 ? 8 : 12), *dst = ip+(v6 ? 24 : 16);
    unsigned width = v6 ? 16 : 4;
    frame[12] = v6 ? 0x86 : 8;
    frame[13] = v6 ? 0xdd : 0;
    ip[0] = v6 ? 0x60 : 0x45;
    ip[v6 ? 6 : 9] = 17;
    ip[v6 ? 5 : 3] = v6 ? 16 : 36;
    udp[5] = 16;
    struct pcap_pkthdr h = { .len = v6 ? 70 : 50, .caplen = v6 ? 62 : 50 };
    for (unsigned reverse=0; reverse<2; reverse++) {
        struct endpoint from = reverse ? p->local : p->remote, to = reverse ? p->remote : p->local;
        memcpy(src, from.address, width);
        memcpy(dst, to.address, width);
        udp[0] = from.port >> 8; udp[1] = from.port;
        udp[2] = to.port >> 8; udp[3] = to.port;
        assert(pcap_offline_filter(program, &h, frame));
        p->rx = p->tx = false;
        unsigned full = h.caplen;
        for (h.caplen = 0; h.caplen < 14+(v6 ? 40 : 20)+8; h.caplen++)
            observe_udp((unsigned char *)o, &h, frame);
        h.caplen = full;
        src[0] ^= 1;
        observe_udp((unsigned char *)o, &h, frame);
        src[0] ^= 1;
        udp[3] ^= 1;
        observe_udp((unsigned char *)o, &h, frame);
        udp[3] ^= 1;
        assert(!p->rx && !p->tx);
        observe_udp((unsigned char *)o, &h, frame);
        assert(p->rx == !reverse && p->tx == reverse && !p->handshake);
        if (reverse) {
            h.caplen = 70;
            udp[5] = 82;
            udp[9] = 1; udp[11] = 70;
            observe_udp((unsigned char *)o, &h, frame);
            assert(p->handshake);
            p->handshake = false;
            udp[5] = 28; udp[11] = 0;
            memcpy(udp+12, "\x21\x12\xa4\x42", 4);
            observe_udp((unsigned char *)o, &h, frame);
            assert(!p->handshake);  // STUN binding requests are also keepalives.
        }
    }
}

int main(void)
{
    struct observer o = {0};
    FILE *f = tmpfile();
    assert(f);
    fputs("192.0.2.1.60993 104.29.136.196.19311 23:0000000000000001\n"
          "2001:db8::1.55555 2001:db8::2.50000 23:0000000000000002\n", f);
    rewind(f);
    char filter[2048];
    assert(load_peers(&o, f, filter, sizeof(filter)) && o.count == 2);
    fclose(f);
    pcap_t *c = pcap_open_dead(DLT_EN10MB, 62);
    struct bpf_program program;
    assert(c && !pcap_compile(c, &program, filter, 1, PCAP_NETMASK_UNKNOWN));
    packet(&o, 0, &program);
    packet(&o, 1, &program);
    pcap_freecode(&program);
    pcap_close(c);
    poll_voice("/dev/null", "");
    puts("Voice observer: BPF, IPv4/IPv6 directions, short headers and wrong peers OK.");
}
