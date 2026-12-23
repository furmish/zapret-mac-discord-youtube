// Passive, bounded UDP header observation for network-watch. The supervisor
// supplies only sockets already attributed to Discord. No packet data is
// written to the event pipe, and no capture is open without candidates.
#pragma once
#include <arpa/inet.h>
#include <pcap/pcap.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

enum { maxPeers = 64 };
struct endpoint {
    unsigned char address[16];
    int family;
    unsigned port;
};
struct voice_peer {
    struct endpoint local, remote;
    char key[160];
    bool rx, tx, handshake;
};
struct observer {
    struct voice_peer peers[maxPeers];
    unsigned count;
    pcap_t *capture;
    ino_t inode;
};

static bool parse_endpoint(char *s, struct endpoint *e)
{
    char *dot = strrchr(s, '.');
    if (!dot || !dot[1] || strspn(dot+1, "0123456789") != strlen(dot+1) || strlen(dot+1)>5) return false;
    *dot = 0;
    e->port = (unsigned)strtoul(dot+1, NULL, 10);
    e->family = strchr(s, ':') ? AF_INET6 : AF_INET;
    return e->port && e->port <= 65535 && inet_pton(e->family, s, e->address) == 1;
}

static bool load_peers(struct observer *o, FILE *file, char *filter, size_t size)
{
    char line[160], local[64], remote[64], owner[32], extra;
    size_t used = 0;
    while (fgets(line, sizeof(line), file)) {
        if (o->count == maxPeers || sscanf(line, "%63s %63s %31[0-9:a-fA-F] %c", local, remote, owner, &extra) != 3)
            return false;
        struct voice_peer *p = &o->peers[o->count];
        line[strcspn(line, "\n")] = 0;
        strlcpy(p->key, line, sizeof(p->key));
        if (!parse_endpoint(local, &p->local) || !parse_endpoint(remote, &p->remote) ||
            p->local.family != p->remote.family) return false;
        // Filter by numeric port first, then compare both addresses and ports.
        int n = snprintf(filter+used, size-used, "%sudp port %u", used ? " or " : "", p->local.port);
        if (n < 0 || (size_t)n >= size-used) return false;
        used += n;
        o->count++;
    }
    return !ferror(file) && o->count;
}

static unsigned word16(const unsigned char *b) { return b[0]*256u + b[1]; }

static void observe_udp(unsigned char *context, const struct pcap_pkthdr *h, const unsigned char *frame)
{
    struct observer *o = (struct observer *)context;
    if (h->caplen < 14+20+8) return;
    const unsigned char *ip = frame+14, *src, *dst;
    unsigned offset, width;
    if (word16(frame+12) == 0x0800 && ip[0] >> 4 == 4 && ip[9] == 17) {
        offset = (ip[0] & 15)*4;
        if (offset < 20 || (word16(ip+6) & 0x3fff) || word16(ip+2) < offset+8) return;
        src = ip+12; dst = ip+16; width = 4;
    } else if (word16(frame+12) == 0x86dd && h->caplen >= 14+40+8 &&
               ip[0] >> 4 == 6 && ip[6] == 17 && word16(ip+4) >= 8) {
        offset = 40; src = ip+8; dst = ip+24; width = 16;
    } else return;
    if (h->caplen < 14+offset+8 || word16(ip+offset+4) <= 8) return;
    unsigned sport = word16(ip+offset), dport = word16(ip+offset+2);
    for (unsigned i=0; i<o->count; i++) {
        struct voice_peer *p = &o->peers[i];
        if (p->local.family != (width == 4 ? AF_INET : AF_INET6)) continue;
        if (p->local.port == dport && p->remote.port == sport &&
            !memcmp(p->local.address, dst, width) && !memcmp(p->remote.address, src, width)) p->rx = true;
        if (p->local.port == sport && p->remote.port == dport &&
            !memcmp(p->local.address, src, width) && !memcmp(p->remote.address, dst, width)) {
            p->tx = true;
            // A new Discord Discovery or STUN binding request on the same
            // socket must return subsequent handshake attempts to the tunnel.
            unsigned len = word16(ip+offset+4) - 8;
            const unsigned char *data = ip+offset+8;
            if (h->caplen >= 14+offset+16 && word16(data) == 1 &&
                ((len == 74 && word16(data+2) == 70) ||
                 (len >= 20 && word16(data+2)+20 == len &&
                  !memcmp(data+4, "\x21\x12\xa4\x42", 4)))) p->handshake = true;
        }
    }
}

static void close_observer(struct observer *o)
{
    if (o->capture) pcap_close(o->capture);
    memset(o, 0, sizeof(*o));
}

static bool open_observer(struct observer *o, const char *path, const char *iface)
{
    char filter[2048], errbuf[PCAP_ERRBUF_SIZE];
    FILE *file = fopen(path, "r");
    if (!file) return false;
    bool ok = load_peers(o, file, filter, sizeof(filter));
    fclose(file);
    if (!ok) return false;
    pcap_t *c = o->capture = pcap_create(iface, errbuf);
    if (!c || pcap_set_snaplen(c, 70) || pcap_set_timeout(c, 200) ||
        pcap_activate(c) < 0 || pcap_datalink(c) != DLT_EN10MB ||
        pcap_setnonblock(c, 1, errbuf)) return false;
    struct bpf_program program;
    if (pcap_compile(c, &program, filter, 1, PCAP_NETMASK_UNKNOWN)) return false;
    int result = pcap_setfilter(c, &program);
    pcap_freecode(&program);
    return result == 0;
}

// Called once per tick, never once per packet. Failure disables direct mode
// without interrupting the tunnel or the HTTPS watcher.
static void poll_voice(const char *path, const char *iface)
{
    static struct observer o;
    struct stat st;
    if (stat(path, &st) || !st.st_size) {
        if (o.capture) close_observer(&o);
        return;
    }
    if (st.st_ino != o.inode) {
        close_observer(&o);
        if (!open_observer(&o, path, iface)) {
            close_observer(&o);
            puts("voice-unavailable");
            return;
        }
        o.inode = st.st_ino;
    }
    for (unsigned i=0; i<o.count; i++) o.peers[i].rx = o.peers[i].tx = o.peers[i].handshake = false;
    for (unsigned batch=0; batch<16; batch++) {
        int n = pcap_dispatch(o.capture, 256, observe_udp, (unsigned char *)&o);
        if (!n) break;
        if (n < 0 || batch == 15) {
            close_observer(&o);
            puts("voice-unavailable");
            return;
        }
    }
    for (unsigned i=0; i<o.count; i++) {
        struct voice_peer *p = &o.peers[i];
        if (p->rx || p->tx) printf("sample %s %d %d %d\n", p->key, p->rx, p->tx, p->handshake);
    }
}
