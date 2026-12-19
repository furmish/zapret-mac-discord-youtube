#define main voice_audit_main
#include "../macos/voice-audit.c"
#undef main
#include <assert.h>

static void frame(phase_result_t *result, uint16_t source, const uint8_t *payload,
    size_t length, const uint8_t *original, size_t original_length)
{
    uint8_t packet[256] = {0};
    struct sockaddr_in dst = {.sin_family = AF_INET, .sin_port = htons(50000)};
    assert(inet_pton(AF_INET, "192.0.2.2", &dst.sin_addr) == 1);
    packet[12] = 8;
    uint8_t *ip = packet + 14;
    ip[0] = 0x45;
    ip[3] = 20 + 8 + length;
    ip[9] = 17;
    memcpy(ip + 16, &dst.sin_addr, 4);
    uint8_t *udp = ip + 20;
    udp[0] = source >> 8;
    udp[1] = source;
    udp[2] = 50000 >> 8;
    udp[3] = 50000 & 255;
    udp[5] = 8 + length;
    memcpy(udp + 8, payload, length);
    parse_frame(packet, 14 + 20 + 8 + length, &dst, 50000, 55555,
        original, original_length, result);
}

int main(void)
{
    uint8_t discord[] = {1, 2, 3}, additional[] = {4, 5, 6}, original[] = {7, 8, 9};
    g_blob = discord;
    g_blob_len = sizeof(discord);
    g_extra[0].data = additional;
    g_extra[0].len = sizeof(additional);
    phase_result_t result = {0};
    frame(&result, 55554, original, sizeof(original), original, sizeof(original));
    assert(result.total == 0);
    frame(&result, 55555, discord, sizeof(discord), original, sizeof(original));
    frame(&result, 55555, additional, sizeof(additional), original, sizeof(original));
    frame(&result, 55555, original, sizeof(original), original, sizeof(original));
    assert(check_phase("discovery", &result, "BS"));
    assert(!check_phase("wrong-order", &result, "SB"));
    assert(!check_phase("unexpected-fake", &result, "B"));
    assert(validate_expected("BSQR"));
    assert(!validate_expected("BX"));
    memset(&result, 0, sizeof(result));
    frame(&result, 55555, original, sizeof(original), original, sizeof(original));
    assert(check_phase("media", &result, ""));
    puts("Voice audit: unrelated flow ignored, exact multiple fake types/order and original checked");
    return 0;
}
