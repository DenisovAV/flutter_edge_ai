//go:build android || anymdns

package main

/*
#include <errno.h>
#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <string.h>
#include <sys/socket.h>

typedef struct {
	char name[IF_NAMESIZE];
	unsigned int index;
	int up, multicast, loopback, pointtopoint, has_v4;
	unsigned char v4[4];
	unsigned char mask[4];
} any_if_row;

// any_if_rows fills up to max rows from getifaddrs and returns how many
// entries there were (more than max: call again with a larger buffer), or
// -1 with *err set. Bionic's getifaddrs asks the kernel with RTM_GETADDR
// only, which an app may do; it lists interfaces that have an address.
static int any_if_rows(any_if_row *out, int max, int *err) {
	struct ifaddrs *list = NULL, *p;
	if (getifaddrs(&list) != 0) {
		*err = errno;
		return -1;
	}
	int n = 0;
	for (p = list; p; p = p->ifa_next, n++) {
		if (n >= max || !p->ifa_name) continue;
		any_if_row *r = &out[n];
		memset(r, 0, sizeof(*r));
		strncpy(r->name, p->ifa_name, IF_NAMESIZE - 1);
		r->index = if_nametoindex(p->ifa_name);
		r->up = (p->ifa_flags & IFF_UP) != 0;
		r->multicast = (p->ifa_flags & IFF_MULTICAST) != 0;
		r->loopback = (p->ifa_flags & IFF_LOOPBACK) != 0;
		r->pointtopoint = (p->ifa_flags & IFF_POINTOPOINT) != 0;
		if (p->ifa_addr && p->ifa_addr->sa_family == AF_INET) {
			r->has_v4 = 1;
			memcpy(r->v4, &((struct sockaddr_in *)p->ifa_addr)->sin_addr, 4);
			if (p->ifa_netmask) // macOS may leave sa_family 0 on an IPv4 mask
				memcpy(r->mask, &((struct sockaddr_in *)p->ifa_netmask)->sin_addr, 4);
			else
				memset(r->mask, 0xff, 4);
		}
	}
	freeifaddrs(list);
	return n;
}
*/
import "C"

import (
	"fmt"
	"net"
	"syscall"

	"anyshim/mdns"
)

// readIfTable is the interface table of this device from getifaddrs and
// if_nametoindex, merged by name. It never touches netlink routing
// sockets, which an Android app may not bind (Android 11+): Go's
// net.Interfaces and (*net.Interface).Addrs fail there.
func readIfTable() ([]mdns.Iface, error) {
	size := 64
	for {
		rows := make([]C.any_if_row, size)
		var errno C.int
		n := int(C.any_if_rows(&rows[0], C.int(size), &errno))
		if n < 0 {
			return nil, fmt.Errorf("getifaddrs: %w", syscall.Errno(errno))
		}
		if n > size {
			size = n
			continue
		}
		out := make([]mdns.Row, 0, n)
		for _, r := range rows[:n] {
			row := mdns.Row{
				Name:         C.GoString(&r.name[0]),
				Index:        int(r.index),
				Up:           r.up != 0,
				Multicast:    r.multicast != 0,
				Loopback:     r.loopback != 0,
				PointToPoint: r.pointtopoint != 0,
			}
			if r.has_v4 != 0 {
				row.IPv4 = net.IPv4(byte(r.v4[0]), byte(r.v4[1]), byte(r.v4[2]), byte(r.v4[3])).To4()
				row.Mask = net.IPv4Mask(byte(r.mask[0]), byte(r.mask[1]), byte(r.mask[2]), byte(r.mask[3]))
			}
			out = append(out, row)
		}
		return mdns.MergeTable(out), nil
	}
}
