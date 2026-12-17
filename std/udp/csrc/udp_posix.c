#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#endif

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

#if !defined(__ANDROID__) || __ANDROID_API__ >= 24
#include <ifaddrs.h>
#endif

#include "pion_ioerr.h"

typedef int udp_fd;
typedef socklen_t udp_socklen;
typedef unsigned char udp_multicast_v4_value;

#define UDP_INTERRUPTED EINTR

static int udp_last_error(void) {
    return errno;
}

static int32_t udp_error(char *err, const char *operation, int code) {
    char *text = pion_ioerr_tag(err, PION_IOERR_RECORD_CAP, pion_ioerr_kind_from_errno(code), code);
    if (text) snprintf(text, PION_IOERR_MSG_CAP, "%s: %s", operation, strerror(code));
    return -1;
}

static void udp_close_fd(udp_fd fd) {
    /* Retrying close can close a descriptor already reused by another thread. */
    (void)close(fd);
}

static int32_t udp_open(int family, char *err);

#include "udp_common.h"

static int32_t udp_open(int family, char *err) {
    int fd;
#ifdef SOCK_CLOEXEC
    UDP_RETRY(fd, socket(family, SOCK_DGRAM | SOCK_CLOEXEC, IPPROTO_UDP));
    if (fd >= 0) return fd;
    if (errno != EINVAL) return udp_error(err, "socket", errno);
#endif
    UDP_RETRY(fd, socket(family, SOCK_DGRAM, IPPROTO_UDP));
    if (fd < 0) return udp_error(err, "socket", errno);
    int rc;
    UDP_RETRY(rc, fcntl(fd, F_SETFD, FD_CLOEXEC));
    if (rc < 0) {
        int code = errno;
        udp_close_fd(fd);
        return udp_error(err, "fcntl(FD_CLOEXEC)", code);
    }
    return fd;
}

int32_t pion_udp_nonblocking(int64_t handle, int32_t on, char *err) {
    udp_fd fd = udp_socket_fd(handle);
    int flags;
    UDP_RETRY(flags, fcntl(fd, F_GETFL));
    if (flags < 0) return udp_error(err, "fcntl(F_GETFL)", errno);
    if (on) flags |= O_NONBLOCK;
    else flags &= ~O_NONBLOCK;
    int rc;
    UDP_RETRY(rc, fcntl(fd, F_SETFL, flags));
    return rc < 0 ? udp_error(err, "fcntl(F_SETFL)", errno) : 0;
}

int32_t pion_udp_interfaces(char **out, char *err) {
#if defined(__ANDROID__) && __ANDROID_API__ < 24
    (void)out;
    return udp_unsupported(err, "network interface enumeration requires Android API 24");
#else
    struct ifaddrs *interfaces = NULL;
    int rc;
    UDP_RETRY(rc, getifaddrs(&interfaces));
    if (rc < 0) return udp_error(err, "getifaddrs", errno);
    udp_if_list list = {0};
    for (const struct ifaddrs *it = interfaces; it; it = it->ifa_next) {
        const struct sockaddr *addr = it->ifa_addr;
        if (!addr || (addr->sa_family != AF_INET && addr->sa_family != AF_INET6)) continue;
        uint32_t flags = 0;
        if (it->ifa_flags & IFF_UP) flags |= UDP_IF_UP;
        if (it->ifa_flags & IFF_LOOPBACK) flags |= UDP_IF_LOOPBACK;
        rc = udp_append_interface(&list, it->ifa_name, addr, if_nametoindex(it->ifa_name), flags, err);
        if (rc < 0) break;
    }
    freeifaddrs(interfaces);
    return udp_finish_interfaces(&list, out, rc);
#endif
}
