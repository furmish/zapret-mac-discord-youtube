#ifdef __APPLE__

#include "macsend.h"
#include "checksum.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <ifaddrs.h>
#include <net/bpf.h>
#include <net/ethernet.h>
#include <net/if.h>
#include <net/if_dl.h>
#include <netinet/ip.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/uio.h>
#include <unistd.h>

static int tunnel_fd = -1;
static char tunnel_name[64];
void macsend_set_tunnel(int fd, const char *name)
{
    tunnel_fd = fd;
    strlcpy(tunnel_name, name, sizeof(tunnel_name));
}
bool macsend_to_tunnel(const char *ifout)
{
    return ifout && *ifout && !strcmp(tunnel_name, ifout);
}
bool macsend_local(sa_family_t family, const void *packet, size_t length)
{
    if (tunnel_fd < 0 || !packet || !length)
    {
        errno = EINVAL;
        return false;
    }
    uint32_t prefix = htonl(family);
    struct iovec vec[] = {{&prefix, sizeof(prefix)}, {(void *)packet, length}};
    return writev(tunnel_fd, vec, 2) == (ssize_t)(length + sizeof(prefix));
}

static int bpf_fd = -1;
static uint8_t source_mac[ETHER_ADDR_LEN];
static uint8_t gateway4_mac[ETHER_ADDR_LEN];
static uint8_t gateway6_mac[ETHER_ADDR_LEN];

static bool parse_mac(const char *text, uint8_t mac[ETHER_ADDR_LEN])
{
	unsigned int value[ETHER_ADDR_LEN];
	char tail;
	// %n reports where the address ended so a trailing garbage check is
	// possible; %c then has to find end of string.
	int consumed = 0;
	if (!text || sscanf(text, "%x:%x:%x:%x:%x:%x%n", &value[0], &value[1], &value[2],
		&value[3], &value[4], &value[5], &consumed) != ETHER_ADDR_LEN)
		return false;
	if (sscanf(text + consumed, "%c", &tail) == 1) return false;
	uint8_t all_zero = 0;
	for (size_t i = 0; i < ETHER_ADDR_LEN; i++)
	{
		if (value[i] > 255) return false;
		mac[i] = (uint8_t)value[i];
		all_zero |= mac[i];
	}
	// A zero destination is never a usable next hop and would point at a
	// silently discarded frame rather than the gateway.
	return all_zero != 0;
}

static bool get_interface_mac(const char *ifname, uint8_t mac[ETHER_ADDR_LEN])
{
	struct ifaddrs *all = NULL;
	bool found = false;
	if (getifaddrs(&all) < 0) return false;
	for (struct ifaddrs *item = all; item; item = item->ifa_next)
	{
		if (!item->ifa_addr || item->ifa_addr->sa_family != AF_LINK || strcmp(item->ifa_name, ifname))
			continue;
		struct sockaddr_dl *link = (struct sockaddr_dl *)item->ifa_addr;
		if (link->sdl_alen != ETHER_ADDR_LEN) continue;
		memcpy(mac, LLADDR(link), ETHER_ADDR_LEN);
		found = true;
		break;
	}
	freeifaddrs(all);
	return found;
}

bool macsend_preinit(void)
{
	const char *ifname = getenv("ZAPRET_IFACE");
	const char *gateway = getenv("ZAPRET_GATEWAY_MAC");
	const char *gateway6 = getenv("ZAPRET_GATEWAY6_MAC");
	char path[32];
	struct ifreq request;
	int datalink = 0;
	unsigned int complete_header = 1;

	if (!ifname || !*ifname)
	{
		errno = EINVAL;
		return false;
	}
	if (!parse_mac(gateway, gateway4_mac))
	{
		errno = EINVAL;
		return false;
	}
	if (!parse_mac(gateway6, gateway6_mac))
		memcpy(gateway6_mac, gateway4_mac, ETHER_ADDR_LEN);
	if (!get_interface_mac(ifname, source_mac))
	{
		errno = ENODEV;
		return false;
	}

	for (unsigned int i = 0; i < 256; i++)
	{
		snprintf(path, sizeof(path), "/dev/bpf%u", i);
		bpf_fd = open(path, O_RDWR);
		if (bpf_fd >= 0) break;
		if (errno != EBUSY) return false;
	}
	if (bpf_fd < 0) return false;

	memset(&request, 0, sizeof(request));
	strlcpy(request.ifr_name, ifname, sizeof(request.ifr_name));
	if (ioctl(bpf_fd, BIOCSETIF, &request) < 0 ||
		ioctl(bpf_fd, BIOCGDLT, &datalink) < 0 || datalink != DLT_EN10MB ||
		ioctl(bpf_fd, BIOCSHDRCMPLT, &complete_header) < 0)
	{
		macsend_cleanup();
		if (datalink != 0 && datalink != DLT_EN10MB) errno = EPROTONOSUPPORT;
		return false;
	}
	return true;
}

void macsend_cleanup(void)
{
	if (bpf_fd >= 0) close(bpf_fd);
	bpf_fd = -1;
}

static bool send_frame(sa_family_t family, const void *packet, size_t length, uint8_t *frame)
{
	if (bpf_fd < 0 || !packet || !length)
	{
		errno = EINVAL;
		return false;
	}
	if (family != AF_INET && family != AF_INET6)
	{
		errno = EAFNOSUPPORT;
		return false;
	}
	// An IPv6 packet can be 40 bytes longer than an IPv4 one.
	if (length > (family == AF_INET6 ? 65575 : 65535))
	{
		errno = EINVAL;
		return false;
	}
	// Static rather than automatic: a 64K frame would be most of the 512K
	// stack of a non-main thread. Every caller runs on the single packet
	// processing path, so one shared buffer is enough.
	static uint32_t storage[(16 + 65575 + 3) / 4];
	if (!frame) {
		frame = (uint8_t *)storage + 16 - ETHER_HDR_LEN;
		memcpy(frame + ETHER_HDR_LEN, packet, length);
	}
	struct ether_header *ethernet = (struct ether_header *)frame;
	memcpy(ethernet->ether_dhost, family == AF_INET6 ? gateway6_mac : gateway4_mac, ETHER_ADDR_LEN);
	memcpy(ethernet->ether_shost, source_mac, ETHER_ADDR_LEN);
	ethernet->ether_type = htons(family == AF_INET6 ? ETHERTYPE_IPV6 : ETHERTYPE_IP);
	if (family == AF_INET)
	{
		struct ip *ip = (struct ip *)(frame + ETHER_HDR_LEN);
		ip4_fix_checksum(ip);
	}
	size_t frame_length = ETHER_HDR_LEN + length;
	ssize_t written;
	do {
		written = write(bpf_fd, frame, frame_length);
	} while (written < 0 && errno == EINTR);
	if (written == (ssize_t)frame_length) return true;
	if (written >= 0) errno = EIO;
	return false;
}

bool macsend_packet(sa_family_t family, const void *packet, size_t length)
{
	return send_frame(family, packet, length, NULL);
}

bool macsend_reserved(sa_family_t family, void *packet, size_t length)
{
	return send_frame(family, packet, length, packet ? (uint8_t *)packet - ETHER_HDR_LEN : NULL);
}

#endif
