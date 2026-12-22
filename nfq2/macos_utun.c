#ifdef __APPLE__

#include "macos_utun.h"

#include <errno.h>
#include <net/if_utun.h>
#include <stdlib.h>
#include <stdio.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/kern_control.h>
#include <sys/socket.h>
#include <sys/sys_domain.h>
#include <unistd.h>

int macos_utun_open(char *ifname, unsigned long ifname_size)
{
	const char *unit_text = getenv("ZAPRET_UTUN_UNIT");
	unsigned long unit = unit_text && *unit_text ? strtoul(unit_text, NULL, 10) : 51;
	if (unit < 1 || unit > 1024)
	{
		errno = EINVAL;
		return -1;
	}

	int fd = socket(PF_SYSTEM, SOCK_DGRAM, SYSPROTO_CONTROL);
	if (fd < 0) return -1;
	struct ctl_info info;
	memset(&info, 0, sizeof(info));
	strlcpy(info.ctl_name, UTUN_CONTROL_NAME, sizeof(info.ctl_name));
	if (ioctl(fd, CTLIOCGINFO, &info) < 0)
	{
		close(fd);
		return -1;
	}

	struct sockaddr_ctl addr;
	memset(&addr, 0, sizeof(addr));
	addr.sc_len = sizeof(addr);
	addr.sc_family = AF_SYSTEM;
	addr.ss_sysaddr = AF_SYS_CONTROL;
	addr.sc_id = info.ctl_id;
	addr.sc_unit = (uint32_t)unit;
	if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0)
	{
		close(fd);
		return -1;
	}

	// A kernel control socket starts with a 512 KiB receive buffer. At link
	// speed it fills before the engine is scheduled, the kernel then drops
	// packets and TCP reacts by collapsing its congestion window. 8 MiB is
	// the default kern.ipc.maxsockbuf ceiling: the kernel clamps larger
	// values, so ask for the maximum and read back what was granted.
	int receive_buffer = 8 * 1024 * 1024;
	if (setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receive_buffer, sizeof(receive_buffer)) < 0)
		perror("utun SO_RCVBUF");
	socklen_t receive_buffer_len = sizeof(receive_buffer);
	if (getsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receive_buffer, &receive_buffer_len) < 0)
		receive_buffer = 0;
	// XNU starts with a single pending packet and then stops the interface
	// output until the reader catches up. Let the queue hold roughly what
	// the receive buffer can store, leaving headroom for mbuf overhead and
	// assuming the usual 1500-byte MTU, but not more than the 2048-packet
	// drop limit of the default fq_codel interface queue. Older kernels may
	// reject the queue option; the default remains usable.
	uint32_t pending = 0;
#ifdef UTUN_OPT_MAX_PENDING_PACKETS
	if (receive_buffer > 0)
	{
		uint64_t produced = (uint64_t)receive_buffer * 7 / 8 / (1500 + 4);
		pending = produced > 2048 ? 2048 : (uint32_t)produced;
	}
	if (pending < 128) pending = 128;
	if (setsockopt(fd, SYSPROTO_CONTROL, UTUN_OPT_MAX_PENDING_PACKETS, &pending, sizeof(pending)) < 0)
		perror("utun UTUN_OPT_MAX_PENDING_PACKETS");
	socklen_t pending_len = sizeof(pending);
	if (getsockopt(fd, SYSPROTO_CONTROL, UTUN_OPT_MAX_PENDING_PACKETS, &pending, &pending_len) < 0)
		pending = 0;
#endif
	fprintf(stderr, "utun: receive buffer %d bytes, max pending packets %u\n", receive_buffer, (unsigned)pending);

	socklen_t len = (socklen_t)ifname_size;
	if (getsockopt(fd, SYSPROTO_CONTROL, UTUN_OPT_IFNAME, ifname, &len) < 0)
	{
		close(fd);
		return -1;
	}
	return fd;
}

#endif
