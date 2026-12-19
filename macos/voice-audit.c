// Synthetic Discord Voice audit through the installed engine.
//
// Captures what really leaves the physical interface, sends IP Discovery,
// STUN and encrypted-media-like UDP datagrams as the logged-in user and
// verifies the exact set of packets the strategy produces. The capture is
// opened as root, then the process drops to the user so the PF rule for
// login users routes the synthetic packets through utun50.

#include <arpa/inet.h>
#include <errno.h>
#include <grp.h>
#include <net/ethernet.h>
#include <netinet/in.h>
#include <pcap/pcap.h>
#include <poll.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define IDLE_MS 400
#define MAX_WAIT_MS 2500
#define MAX_PACKETS 256
#define MEDIA_LEN 160
#define MAX_BLOB 65535

typedef struct {
    int total;
    int blob;
    int game;
    int orig;
    int other;
    int wrong_port;
    int other_len;
    char order[MAX_PACKETS + 2];
} phase_result_t;

static uint8_t *g_blob;
static size_t g_blob_len;
static uint8_t *g_game;
static size_t g_game_len;
static char g_failure[4096];

static uint64_t now_ms(void)
{
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000 + (uint64_t)ts.tv_nsec / 1000000;
}

static void add_failure(const char *fmt, ...)
{
    size_t used = strlen(g_failure);
    if (used >= sizeof(g_failure) - 2) return;
    if (used) {
        g_failure[used++] = ';';
        g_failure[used++] = ' ';
        g_failure[used] = '\0';
    }
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(g_failure + used, sizeof(g_failure) - used, fmt, ap);
    va_end(ap);
}

static int load_file(const char *path, uint8_t **data, size_t *len)
{
    FILE *f = fopen(path, "rb");
    if (!f) return -1;
    uint8_t *buf = malloc(MAX_BLOB + 1);
    if (!buf) {
        fclose(f);
        return -1;
    }
    size_t n = fread(buf, 1, MAX_BLOB + 1, f);
    int failed = ferror(f) || n == 0 || n > MAX_BLOB;
    fclose(f);
    if (failed) {
        free(buf);
        return -1;
    }
    *data = buf;
    *len = n;
    return 0;
}

static const char *base_name(const char *path)
{
    const char *slash = strrchr(path, '/');
    return slash ? slash + 1 : path;
}

static void load_game_blob(const char *blob_path)
{
    const char *name = base_name(blob_path);
    size_t dir_len = (size_t)(name - blob_path);
    const char *game_name = "ACTIVE_GAME_UDP.bin";
    char *path = malloc(dir_len + strlen(game_name) + 2);
    if (!path) return;
    if (dir_len) {
        memcpy(path, blob_path, dir_len);
        path[dir_len] = '\0';
        strcat(path, game_name);
    } else {
        strcpy(path, game_name);
    }
    load_file(path, &g_game, &g_game_len);
    free(path);
}

static void build_media(uint8_t *buf, size_t len, uint32_t salt)
{
    // Looks like an encrypted Discord RTP packet: version 2, payload type
    // 120 (Opus), sequence/timestamp/SSRC and opaque payload. The engine
    // classifies it as an unknown L7 payload, same as real voice media.
    buf[0] = 0x80;
    buf[1] = 0x78;
    buf[2] = (uint8_t)(salt >> 24);
    buf[3] = (uint8_t)(salt >> 16);
    buf[4] = (uint8_t)(salt >> 8);
    buf[5] = (uint8_t)salt;
    buf[6] = 0x5a;
    buf[7] = 0xa5;
    buf[8] = 0x12;
    buf[9] = 0x34;
    buf[10] = 0x56;
    buf[11] = 0x78;
    uint32_t x = salt ? salt : 0x9e3779b9u;
    for (size_t i = 12; i < len; i++) {
        x ^= x << 13;
        x ^= x >> 17;
        x ^= x << 5;
        buf[i] = (uint8_t)x;
    }
}

static void build_stun(uint8_t *buf, size_t len, uint32_t salt)
{
    memset(buf, 0, len);
    buf[0] = 0x00;
    buf[1] = 0x01; // Binding request
    buf[2] = 0x00;
    buf[3] = 0x00; // No attributes
    buf[4] = 0x21;
    buf[5] = 0x12;
    buf[6] = 0xa4;
    buf[7] = 0x42; // Magic cookie
    for (size_t i = 8; i < len; i++) {
        salt = salt * 1664525u + 1013904223u;
        buf[i] = (uint8_t)(salt >> 24);
    }
}

static void build_ip_discovery(uint8_t *buf, size_t len)
{
    // Discord IP Discovery request: Binding request with zero cookie and
    // 66 zero bytes, exactly 74 bytes long.
    memset(buf, 0, len);
    buf[1] = 0x01;
    buf[3] = (uint8_t)(len - 4);
}

static void parse_frame(const uint8_t *frame, size_t caplen,
    struct sockaddr_in *dst, uint16_t dst_port, uint16_t expected_sport,
    const uint8_t *payload, size_t payload_len, phase_result_t *res)
{
    size_t off = 12;
    if (caplen < 14) return;
    uint16_t ethertype = (uint16_t)((frame[off] << 8) | frame[off + 1]);
    off += 2;
    for (int tags = 0; tags < 2 && (ethertype == 0x8100 || ethertype == 0x88a8); tags++) {
        if (caplen < off + 4) return;
        ethertype = (uint16_t)((frame[off + 2] << 8) | frame[off + 3]);
        off += 4;
    }
    if (ethertype != 0x0800) return;
    if (caplen < off + 20) return;
    const uint8_t *ip = frame + off;
    size_t ihl = (size_t)(ip[0] & 0x0f) * 4;
    if ((ip[0] >> 4) != 4 || ihl < 20 || caplen < off + ihl + 8) return;
    uint16_t total = (uint16_t)((ip[2] << 8) | ip[3]);
    if (total < ihl + 8 || off + total > caplen) return;
    if (ip[9] != 17) return; // UDP
    if (memcmp(ip + 16, &dst->sin_addr.s_addr, 4) != 0) return;
    const uint8_t *udp = ip + ihl;
    uint16_t sport = (uint16_t)((udp[0] << 8) | udp[1]);
    uint16_t dport = (uint16_t)((udp[2] << 8) | udp[3]);
    uint16_t ulen = (uint16_t)((udp[4] << 8) | udp[5]);
    if (dport != dst_port || dport != ntohs(dst->sin_port)) return;
    if (ulen < 8 || ulen > total - ihl) return;
    size_t len = (size_t)ulen - 8;
    const uint8_t *data = udp + 8;

    res->total++;
    if (sport != expected_sport) res->wrong_port++;
    if (res->total <= MAX_PACKETS) {
        if (g_blob && len == g_blob_len && memcmp(data, g_blob, len) == 0) {
            res->blob++;
            res->order[res->total - 1] = 'B';
        } else if (g_game && len == g_game_len && memcmp(data, g_game, len) == 0) {
            res->game++;
            res->order[res->total - 1] = 'G';
        } else if (len == payload_len && memcmp(data, payload, len) == 0) {
            res->orig++;
            res->order[res->total - 1] = 'O';
        } else {
            res->other++;
            if (!res->other_len) res->other_len = (int)len;
            res->order[res->total - 1] = '?';
        }
    }
}

static int send_and_capture(pcap_t *capture, int capture_fd, int sock,
    struct sockaddr_in *dst, uint16_t sport,
    const uint8_t *payload, size_t payload_len, phase_result_t *res)
{
    memset(res, 0, sizeof(*res));
    struct pcap_pkthdr *header;
    const u_char *frame;
    while (pcap_next_ex(capture, &header, &frame) == 1) {}

    ssize_t sent = sendto(sock, payload, payload_len, 0,
        (const struct sockaddr *)dst, sizeof(*dst));
    if (sent != (ssize_t)payload_len) {
        add_failure("send(%zu): %s", payload_len, strerror(errno));
        return -1;
    }

    uint64_t start = now_ms(), last = start;
    for (;;) {
        int got = 0;
        int status;
        while ((status = pcap_next_ex(capture, &header, &frame)) == 1) {
            got = 1;
            last = now_ms();
            parse_frame(frame, header->caplen, dst, ntohs(dst->sin_port),
                sport, payload, payload_len, res);
        }
        if (status == -1) {
            add_failure("capture: %s", pcap_geterr(capture));
            return -1;
        }
        (void)got;
        uint64_t now = now_ms();
        if (res->total > 0 && now - last >= IDLE_MS) break;
        if (now - start >= MAX_WAIT_MS) break;
        struct pollfd pfd;
        pfd.fd = capture_fd;
        pfd.events = POLLIN;
        pfd.revents = 0;
        poll(&pfd, 1, 50);
    }
    return 0;
}

static void format_phase(char *buf, size_t size, const char *label,
    const phase_result_t *res)
{
    int used = snprintf(buf, size, "%s: %d (", label, res->total);
    int first = 1;
    if (res->blob) {
        used += snprintf(buf + used, size > (size_t)used ? size - used : 0,
            "%s%d ACTIVE_DISCORD", first ? "" : ", ", res->blob);
        first = 0;
    }
    if (res->game) {
        used += snprintf(buf + used, size > (size_t)used ? size - used : 0,
            "%s%d ACTIVE_GAME", first ? "" : ", ", res->game);
        first = 0;
    }
    if (res->orig) {
        used += snprintf(buf + used, size > (size_t)used ? size - used : 0,
            "%s%d original", first ? "" : ", ", res->orig);
        first = 0;
    }
    if (res->other) {
        used += snprintf(buf + used, size > (size_t)used ? size - used : 0,
            "%s%d extra", first ? "" : ", ", res->other);
        first = 0;
    }
    if (first)
        used += snprintf(buf + used, size > (size_t)used ? size - used : 0, "empty");
    if (res->wrong_port)
        used += snprintf(buf + used, size > (size_t)used ? size - used : 0,
            ", source port changed");
    used += snprintf(buf + used, size > (size_t)used ? size - used : 0, ")");
    if (res->other_len)
        used += snprintf(buf + used, size > (size_t)used ? size - used : 0,
            ", extra first length %d", res->other_len);
    (void)used;
}

static int check_phase(const char *label, const phase_result_t *res,
    int expected_fakes, int media)
{
    int ok;
    if (media) {
        ok = res->total == 1 && res->orig == 1 && res->blob == 0 &&
            res->game == 0 && res->other == 0 && res->wrong_port == 0 &&
            res->order[0] == 'O';
    } else {
        ok = res->orig == 1 && res->blob == expected_fakes &&
            res->game == 0 && res->other == 0 && res->wrong_port == 0 &&
            res->total == expected_fakes + 1;
        if (ok) {
            for (int i = 0; i < expected_fakes; i++)
                if (res->order[i] != 'B') ok = 0;
            if (res->order[expected_fakes] != 'O') ok = 0;
        }
    }
    if (!ok) {
        char text[512];
        format_phase(text, sizeof(text), label, res);
        if (media)
            add_failure("%s, expected exactly 1 unchanged packet", text);
        else
            add_failure("%s, expected %d ACTIVE_DISCORD and 1 original", text,
                expected_fakes);
        return 0;
    }
    return 1;
}

static int make_socket(uint16_t *sport)
{
    int s = socket(AF_INET, SOCK_DGRAM, 0);
    if (s < 0) return -1;
    struct sockaddr_in local;
    memset(&local, 0, sizeof(local));
    local.sin_family = AF_INET;
    local.sin_addr.s_addr = htonl(INADDR_ANY);
    local.sin_port = 0;
    if (bind(s, (const struct sockaddr *)&local, sizeof(local)) < 0) {
        close(s);
        return -1;
    }
    socklen_t len = sizeof(local);
    if (getsockname(s, (struct sockaddr *)&local, &len) < 0) {
        close(s);
        return -1;
    }
    *sport = ntohs(local.sin_port);
    return s;
}

static int parse_u32(const char *text, unsigned long max, unsigned long *out)
{
    if (!text || !*text) return -1;
    char *end = NULL;
    errno = 0;
    unsigned long value = strtoul(text, &end, 10);
    if (errno || !end || *end || value > max) return -1;
    *out = value;
    return 0;
}

int main(int argc, char **argv)
{
    if (argc != 9) {
        fprintf(stderr,
            "usage: voice-audit <iface> <dst-ip> <dst-port> <uid> <gid> "
            "<blob> <ipdisc-fakes> <stun-fakes>\n");
        return 2;
    }
    const char *iface = argv[1];
    const char *ip_text = argv[2];
    unsigned long port, uid, gid, ipdisc_fakes, stun_fakes;
    if (parse_u32(argv[3], 65535, &port) || port == 0 ||
        parse_u32(argv[4], 0x7fffffffUL, &uid) || uid == 0 ||
        parse_u32(argv[5], 0x7fffffffUL, &gid) ||
        parse_u32(argv[7], 200, &ipdisc_fakes) ||
        parse_u32(argv[8], 200, &stun_fakes)) {
        printf("ERROR\tinvalid arguments\n");
        return 2;
    }
    struct sockaddr_in dst;
    memset(&dst, 0, sizeof(dst));
    dst.sin_family = AF_INET;
    dst.sin_port = htons((uint16_t)port);
    if (inet_pton(AF_INET, ip_text, &dst.sin_addr) != 1) {
        printf("ERROR\tinvalid destination address\n");
        return 2;
    }
    if (load_file(argv[6], &g_blob, &g_blob_len) < 0) {
        printf("ERROR\tcannot read ACTIVE_DISCORD blob\n");
        return 2;
    }
    load_game_blob(argv[6]);

    char errbuf[PCAP_ERRBUF_SIZE];
    pcap_t *capture = pcap_create(iface, errbuf);
    if (!capture) {
        printf("ERROR\tpcap_create: %s\n", errbuf);
        free(g_blob);
        free(g_game);
        return 2;
    }
    pcap_set_snaplen(capture, 65535);
    pcap_set_promisc(capture, 0);
    pcap_set_immediate_mode(capture, 1);
    pcap_set_buffer_size(capture, 1 << 20);
    if (pcap_activate(capture) < 0) {
        printf("ERROR\tpcap_activate %s: %s\n", iface, pcap_geterr(capture));
        pcap_close(capture);
        free(g_blob);
        free(g_game);
        return 2;
    }
    if (pcap_datalink(capture) != DLT_EN10MB) {
        printf("ERROR\t%s is not an Ethernet interface\n", iface);
        pcap_close(capture);
        free(g_blob);
        free(g_game);
        return 2;
    }
    char filter[256];
    snprintf(filter, sizeof(filter), "udp and dst host %s and dst port %lu",
        ip_text, port);
    struct bpf_program program;
    if (pcap_compile(capture, &program, filter, 1, PCAP_NETMASK_UNKNOWN) < 0) {
        printf("ERROR\tcapture filter: %s\n", pcap_geterr(capture));
        pcap_close(capture);
        free(g_blob);
        free(g_game);
        return 2;
    }
    int filter_status = pcap_setfilter(capture, &program);
    pcap_freecode(&program);
    if (filter_status < 0) {
        printf("ERROR\tcapture filter: %s\n", pcap_geterr(capture));
        pcap_close(capture);
        free(g_blob);
        free(g_game);
        return 2;
    }
    if (pcap_setnonblock(capture, 1, errbuf) < 0) {
        printf("ERROR\tpcap nonblock: %s\n", errbuf);
        pcap_close(capture);
        free(g_blob);
        free(g_game);
        return 2;
    }
    int capture_fd = pcap_get_selectable_fd(capture);
    if (capture_fd < 0) {
        printf("ERROR\tcapture descriptor is not selectable\n");
        pcap_close(capture);
        free(g_blob);
        free(g_game);
        return 2;
    }

    // All capture setup is done as root. From here on the synthetic UDP
    // packets must belong to the login user so PF routes them to utun50.
    if (setgroups(0, NULL) != 0 || setgid((gid_t)gid) != 0 ||
        setuid((uid_t)uid) != 0) {
        printf("ERROR\tdrop privileges: %s\n", strerror(errno));
        pcap_close(capture);
        free(g_blob);
        free(g_game);
        return 2;
    }

    uint8_t ipdisc[74];
    uint8_t stun[20];
    uint8_t media1[MEDIA_LEN];
    uint8_t media2[MEDIA_LEN];
    build_ip_discovery(ipdisc, sizeof(ipdisc));
    build_stun(stun, sizeof(stun), (uint32_t)time(NULL) ^ (uint32_t)getpid());
    build_media(media1, sizeof(media1), 0x10203040u);
    build_media(media2, sizeof(media2), 0x50607080u);

    phase_result_t res_media1, res_ipdisc, res_stun, res_media2;
    int failed = 0;
    uint16_t media_sport = 0, ipdisc_sport = 0, stun_sport = 0;

    // Open all fresh-flow sockets before sending anything. Holding them at
    // the same time guarantees distinct source ports, so the IP Discovery
    // and STUN phases cannot accidentally reuse the media flow's 5-tuple.
    int media_sock = make_socket(&media_sport);
    int ipdisc_sock = make_socket(&ipdisc_sport);
    int stun_sock = make_socket(&stun_sport);
    if (media_sock < 0 || ipdisc_sock < 0 || stun_sock < 0 ||
        media_sport == ipdisc_sport || media_sport == stun_sport ||
        ipdisc_sport == stun_sport) {
        printf("ERROR\tsocket: %s\n", strerror(errno));
        if (media_sock >= 0) close(media_sock);
        if (ipdisc_sock >= 0) close(ipdisc_sock);
        if (stun_sock >= 0) close(stun_sock);
        pcap_close(capture);
        free(g_blob);
        free(g_game);
        return 2;
    }

    if (send_and_capture(capture, capture_fd, media_sock, &dst, media_sport,
            media1, sizeof(media1), &res_media1) < 0) {
        printf("ERROR\t%s\n", g_failure);
        failed = 2;
    } else if (!check_phase("media-fresh", &res_media1, 0, 1)) {
        failed = 1;
    }
    close(media_sock);

    if (failed != 2) {
        if (send_and_capture(capture, capture_fd, ipdisc_sock, &dst, ipdisc_sport,
                ipdisc, sizeof(ipdisc), &res_ipdisc) < 0) {
            printf("ERROR\t%s\n", g_failure);
            failed = 2;
        } else if (!check_phase("ipdisc", &res_ipdisc, (int)ipdisc_fakes, 0)) {
            failed = 1;
        }
    }
    close(ipdisc_sock);

    if (failed != 2) {
        if (send_and_capture(capture, capture_fd, stun_sock, &dst, stun_sport,
                stun, sizeof(stun), &res_stun) < 0) {
            printf("ERROR\t%s\n", g_failure);
            failed = 2;
        } else if (!check_phase("stun", &res_stun, (int)stun_fakes, 0)) {
            failed = 1;
        }
    }

    // Same flow as STUN: media must pass unchanged once the flow is known.
    if (failed != 2) {
        if (send_and_capture(capture, capture_fd, stun_sock, &dst, stun_sport,
                media2, sizeof(media2), &res_media2) < 0) {
            printf("ERROR\t%s\n", g_failure);
            failed = 2;
        } else if (!check_phase("media-flow", &res_media2, 0, 1)) {
            failed = 1;
        }
    }
    close(stun_sock);

    pcap_close(capture);
    free(g_blob);
    free(g_game);

    if (failed == 2) return 2;
    if (failed == 1) {
        printf("FAIL\t%s\n", g_failure);
        return 1;
    }
    printf("OK\tipdisc %d+1, stun %d+1, media 1+1\n",
        (int)ipdisc_fakes, (int)stun_fakes);
    return 0;
}
