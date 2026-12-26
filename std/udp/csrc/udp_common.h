#ifndef PION_UDP_COMMON_H
#define PION_UDP_COMMON_H

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "pion_ioerr.h"

/* Platform files supply udp_fd, udp_socklen, udp_last_error, udp_error,
 * udp_close_fd, and the option value type for IPv4 multicast. */
#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

#define UDP_RETRY(result, expr) do { \
    (result) = (expr); \
} while ((result) < 0 && udp_last_error() == UDP_INTERRUPTED)

/* INET6_ADDRSTRLEN (46) plus "%4294967295". */
#define UDP_ADDR_CAP 57
#define UDP_V6_HANDLE (INT64_C(1) << 32)

typedef union {
    struct sockaddr sa;
    struct sockaddr_in v4;
    struct sockaddr_in6 v6;
    struct sockaddr_storage storage;
} udp_addr;

static int32_t udp_invalid(char *err, const char *message) {
    pion_ioerr_set(err, PION_IOERR_RECORD_CAP, PION_IOERR_INVALID_INPUT, 0, message);
    return -1;
}

static inline int32_t udp_unsupported(char *err, const char *message) {
    pion_ioerr_set(err, PION_IOERR_RECORD_CAP, PION_IOERR_UNSUPPORTED, 0, message);
    return -1;
}

static int udp_parse_address(const char *ip, int32_t port, udp_addr *out) {
    memset(out, 0, sizeof(*out));
    if (port < 0 || port > UINT16_MAX) return 0;
    if (inet_pton(AF_INET, ip, &out->v4.sin_addr) == 1) {
        out->v4.sin_family = AF_INET;
        out->v4.sin_port = htons((uint16_t)port);
#ifdef __APPLE__
        out->v4.sin_len = sizeof(out->v4);
#endif
        return (int)sizeof(out->v4);
    }

    const char *zone = strchr(ip, '%');
    char literal[INET6_ADDRSTRLEN];
    uint32_t scope = 0;
    if (zone) {
        size_t len = (size_t)(zone - ip);
        if (len >= sizeof(literal) || zone[1] == '\0') return 0;
        memcpy(literal, ip, len);
        literal[len] = '\0';
        ip = literal;
        for (const char *digit = zone + 1; *digit; ++digit) {
            uint32_t value = (uint32_t)(*digit - '0');
            if (value > 9 || scope > (UINT32_MAX - value) / 10) return 0;
            scope = scope * 10 + value;
        }
    }
    if (inet_pton(AF_INET6, ip, &out->v6.sin6_addr) != 1) return 0;
    out->v6.sin6_family = AF_INET6;
    out->v6.sin6_port = htons((uint16_t)port);
    out->v6.sin6_scope_id = scope;
#ifdef __APPLE__
    out->v6.sin6_len = sizeof(out->v6);
#endif
    return (int)sizeof(out->v6);
}

static void udp_map_v4(udp_addr *addr) {
    struct sockaddr_in v4 = addr->v4;
    memset(addr, 0, sizeof(*addr));
    addr->v6.sin6_family = AF_INET6;
    addr->v6.sin6_port = v4.sin_port;
    addr->v6.sin6_addr.s6_addr[10] = 0xff;
    addr->v6.sin6_addr.s6_addr[11] = 0xff;
    memcpy(addr->v6.sin6_addr.s6_addr + 12, &v4.sin_addr, sizeof(v4.sin_addr));
#ifdef __APPLE__
    addr->v6.sin6_len = sizeof(addr->v6);
#endif
}

static int udp_format_peer(const udp_addr *addr, char *peer) {
    char *ip = peer + sizeof(int32_t);
    int32_t port;
    if (addr->sa.sa_family == AF_INET) {
        if (!inet_ntop(AF_INET, &addr->v4.sin_addr, ip, UDP_ADDR_CAP)) return -1;
        port = ntohs(addr->v4.sin_port);
    } else if (addr->sa.sa_family == AF_INET6) {
        const struct sockaddr_in6 *v6 = &addr->v6;
        if (IN6_IS_ADDR_V4MAPPED(&v6->sin6_addr)) {
            struct in_addr v4;
            memcpy(&v4, v6->sin6_addr.s6_addr + 12, sizeof(v4));
            if (!inet_ntop(AF_INET, &v4, ip, UDP_ADDR_CAP)) return -1;
        } else {
            if (!inet_ntop(AF_INET6, &v6->sin6_addr, ip, UDP_ADDR_CAP)) return -1;
            if (v6->sin6_scope_id != 0) {
                size_t len = strlen(ip);
                snprintf(ip + len, UDP_ADDR_CAP - len, "%%%lu", (unsigned long)v6->sin6_scope_id);
            }
        }
        port = ntohs(v6->sin6_port);
    } else {
        return -1;
    }
    memcpy(peer, &port, sizeof(port));
    return 0;
}

static udp_fd udp_socket_fd(int64_t handle) {
    return (udp_fd)(uint32_t)handle;
}

void pion_udp_close(int64_t handle) {
    udp_close_fd(udp_socket_fd(handle));
}

static int32_t udp_setsockopt(udp_fd fd, int level, int opt, const void *value,
                              udp_socklen len, char *err, const char *operation) {
    int rc;
    UDP_RETRY(rc, setsockopt(fd, level, opt, (const char *)value, len));
    return rc < 0 ? udp_error(err, operation, udp_last_error()) : 0;
}

enum udp_option {
    UDP_REUSE_ADDR = 1, UDP_REUSE_PORT, UDP_BROADCAST, UDP_LOOP_V4, UDP_TTL_V4
};

int32_t pion_udp_option(int64_t handle, int32_t option, int32_t value, char *err) {
    udp_fd fd = udp_socket_fd(handle);
    switch (option) {
        case UDP_REUSE_ADDR:
            return udp_setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &value,
                                  sizeof(value), err, "SO_REUSEADDR");
        case UDP_REUSE_PORT:
#if defined(SO_REUSEPORT) && !defined(_WIN32)
            return udp_setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &value,
                                  sizeof(value), err, "SO_REUSEPORT");
#else
            return udp_unsupported(err, "SO_REUSEPORT is unavailable");
#endif
        case UDP_BROADCAST:
            return udp_setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &value,
                                  sizeof(value), err, "SO_BROADCAST");
        case UDP_LOOP_V4:
        case UDP_TTL_V4: {
            if (value < 0 || value > 255) return udp_invalid(err, "multicast TTL outside 0..255");
            udp_multicast_v4_value v = (udp_multicast_v4_value)value;
            int opt = option == UDP_LOOP_V4 ? IP_MULTICAST_LOOP : IP_MULTICAST_TTL;
            return udp_setsockopt(fd, IPPROTO_IP, opt, &v, sizeof(v), err,
                                  option == UDP_LOOP_V4 ? "IP_MULTICAST_LOOP" : "IP_MULTICAST_TTL");
        }
        default:
            return udp_invalid(err, "unknown UDP socket option");
    }
}

int64_t pion_udp_bind(const char *ip, int32_t port, int32_t reuse_addr,
                      int32_t reuse_port, char *err) {
#ifdef _WIN32
    if (udp_init(err) < 0) return -1;
#endif
    udp_addr addr;
    int len = udp_parse_address(ip, port, &addr);
    if (!len) return udp_invalid(err, "bind: invalid IP address or port");
    int family = addr.sa.sa_family;
    int32_t raw = udp_open(family, err);
    if (raw < 0) return -1;
    udp_fd fd = (udp_fd)(uint32_t)raw;
    int rc = 0;
    if (family == AF_INET6) {
        int32_t v6_only = 0;
        rc = udp_setsockopt(fd, IPPROTO_IPV6, IPV6_V6ONLY, &v6_only,
                            sizeof(v6_only), err, "IPV6_V6ONLY");
    }
    if (rc == 0 && reuse_addr) rc = pion_udp_option(raw, UDP_REUSE_ADDR, 1, err);
    if (rc == 0 && reuse_port) rc = pion_udp_option(raw, UDP_REUSE_PORT, 1, err);
    if (rc == 0) {
        UDP_RETRY(rc, bind(fd, &addr.sa, (udp_socklen)len));
#ifdef _WIN32
        /* Windows can spuriously return WSAENOBUFS once when an ephemeral port
         * wraps past an occupied port (e.g. 65534); retry once with no wait. */
        if (rc < 0 && port == 0 && udp_last_error() == WSAENOBUFS) {
            UDP_RETRY(rc, bind(fd, &addr.sa, (udp_socklen)len));
        }
#endif
        if (rc < 0) udp_error(err, "bind", udp_last_error());
    }
    if (rc < 0) {
        udp_close_fd(fd);
        return -1;
    }
    return family == AF_INET6 ? UDP_V6_HANDLE | raw : raw;
}

int32_t pion_udp_local_addr(int64_t handle, char *peer, char *err) {
    udp_addr addr = {0};
    udp_socklen len = sizeof(addr);
    int rc;
    UDP_RETRY(rc, getsockname(udp_socket_fd(handle), &addr.sa, &len));
    if (rc < 0) return udp_error(err, "getsockname", udp_last_error());
    if (udp_format_peer(&addr, peer) < 0) return udp_invalid(err, "getsockname: invalid socket address");
    return 0;
}

int32_t pion_udp_send(int64_t handle, const char *data, int32_t len, const char *ip,
                      int32_t port, char *err) {
    udp_addr addr;
    int addr_len = udp_parse_address(ip, port, &addr);
    if (!addr_len || port == 0) return udp_invalid(err, "send_to: invalid IP address or port");
    if ((handle & UDP_V6_HANDLE) && addr.sa.sa_family == AF_INET) {
        udp_map_v4(&addr);
        addr_len = sizeof(addr.v6);
    }
    int rc;
    UDP_RETRY(rc, (int)sendto(udp_socket_fd(handle), len ? data : "", len,
                             MSG_NOSIGNAL, &addr.sa, (udp_socklen)addr_len));
    return rc < 0 ? udp_error(err, "sendto", udp_last_error()) : rc;
}

int32_t pion_udp_recv(int64_t handle, char *data, int32_t cap, char *peer, char *err) {
    udp_addr addr = {0};
    udp_socklen len;
    /* Darwin needs a nonzero receive length to report EAGAIN on an empty queue. */
    char discard;
    int rc;
    do {
        len = sizeof(addr);
        rc = (int)recvfrom(udp_socket_fd(handle), cap ? data : &discard, cap ? cap : 1, 0, &addr.sa, &len);
    } while (rc < 0 && udp_last_error() == UDP_INTERRUPTED);
#ifdef _WIN32
    /* Like POSIX, return the number of bytes copied and discard the suffix. */
    if (rc < 0 && udp_last_error() == WSAEMSGSIZE) rc = cap;
#endif
    if (rc < 0) return udp_error(err, "recvfrom", udp_last_error());
    if (udp_format_peer(&addr, peer) < 0) return udp_invalid(err, "recvfrom: invalid peer address");
    return cap == 0 ? 0 : rc;
}

int32_t pion_udp_multicast_v4(int64_t handle, const char *group, const char *iface,
                              int32_t join, char *err) {
    struct ip_mreq req = {0};
    if (inet_pton(AF_INET, group, &req.imr_multiaddr) != 1 ||
        (ntohl(req.imr_multiaddr.s_addr) >> 28) != 14 ||
        inet_pton(AF_INET, iface, &req.imr_interface) != 1) {
        return udp_invalid(err, "IPv4 multicast: invalid group or interface address");
    }
    return udp_setsockopt(udp_socket_fd(handle), IPPROTO_IP,
                          join ? IP_ADD_MEMBERSHIP : IP_DROP_MEMBERSHIP, &req,
                          sizeof(req), err, join ? "IP_ADD_MEMBERSHIP" : "IP_DROP_MEMBERSHIP");
}

int32_t pion_udp_multicast_v6(int64_t handle, const char *group, uint32_t iface,
                              int32_t join, char *err) {
    struct ipv6_mreq req = {0};
    if (inet_pton(AF_INET6, group, &req.ipv6mr_multiaddr) != 1 ||
        !IN6_IS_ADDR_MULTICAST(&req.ipv6mr_multiaddr)) {
        return udp_invalid(err, "IPv6 multicast: invalid group address");
    }
    req.ipv6mr_interface = iface;
    return udp_setsockopt(udp_socket_fd(handle), IPPROTO_IPV6,
                          join ? IPV6_JOIN_GROUP : IPV6_LEAVE_GROUP, &req,
                          sizeof(req), err, join ? "IPV6_JOIN_GROUP" : "IPV6_LEAVE_GROUP");
}

/* Enumeration records have a 16-byte header (stride, flags, interface
 * index, and offset to the IP), then NUL-terminated name and address. */
enum udp_if_flags { UDP_IF_V6 = 1, UDP_IF_LOOPBACK = 2, UDP_IF_UP = 4 };

typedef struct {
    char *data;
    size_t len;
    size_t cap;
} udp_if_list;

static inline int udp_append_interface(udp_if_list *list, const char *name, const struct sockaddr *addr,
                                 uint32_t index, uint32_t flags, char *err) {
    int family = addr->sa_family;
    if (family != AF_INET && family != AF_INET6) return 0;
    const void *address = family == AF_INET6 ? (const void *)&((const struct sockaddr_in6 *)addr)->sin6_addr
                                            : (const void *)&((const struct sockaddr_in *)addr)->sin_addr;
    char ip[INET6_ADDRSTRLEN];
    if (!inet_ntop(family, address, ip, sizeof(ip))) return udp_error(err, "inet_ntop", udp_last_error());
    size_t name_len = strlen(name) + 1;
    size_t ip_len = strlen(ip) + 1;
    size_t stride = 16 + name_len + ip_len;
    if (stride > INT32_MAX || list->len > INT32_MAX - stride) {
        pion_ioerr_set(err, PION_IOERR_RECORD_CAP, PION_IOERR_OUT_OF_MEMORY, 0, "network interface list is too large");
        return -1;
    }
    size_t needed = list->len + stride;
    if (needed > list->cap) {
        size_t cap = list->cap ? list->cap * 2 : 512;
        if (cap < needed || cap > INT32_MAX) cap = needed;
        char *grown = realloc(list->data, cap);
        if (!grown) {
            pion_ioerr_set(err, PION_IOERR_RECORD_CAP, PION_IOERR_OUT_OF_MEMORY, 0, "allocating network interface list");
            return -1;
        }
        list->data = grown;
        list->cap = cap;
    }
    if (family == AF_INET6) flags |= UDP_IF_V6;
    uint32_t header[] = {(uint32_t)stride, flags, index, (uint32_t)(16 + name_len)};
    char *entry = list->data + list->len;
    memcpy(entry, header, sizeof(header));
    memcpy(entry + sizeof(header), name, name_len);
    memcpy(entry + sizeof(header) + name_len, ip, ip_len);
    list->len = needed;
    return 0;
}

static inline int32_t udp_finish_interfaces(udp_if_list *list, char **out, int rc) {
    if (rc < 0) {
        free(list->data);
        return -1;
    }
    *out = list->data;
    return (int32_t)list->len;
}

#endif
