#ifndef _WIN32_WINNT
#define _WIN32_WINNT 0x0600
#endif
#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <winsock2.h>
#include <mswsock.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <iphlpapi.h>
#include <ipifcons.h>

#include "pion_ioerr.h"

typedef SOCKET udp_fd;
typedef int udp_socklen;
typedef DWORD udp_multicast_v4_value;

#define UDP_INTERRUPTED WSAEINTR

static int udp_last_error(void) {
    return WSAGetLastError();
}

static int32_t udp_error(char *err, const char *operation, uint32_t code) {
    char *text = pion_ioerr_tag(err, PION_IOERR_RECORD_CAP, pion_ioerr_kind_from_win32(code), code);
    if (text) {
        WCHAR wide[256];
        char message[PION_IOERR_MSG_CAP];
        DWORD n = FormatMessageW(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_IGNORE_INSERTS,
                                 NULL, code, 0, wide, (DWORD)(sizeof(wide) / sizeof(*wide)), NULL);
        while (n > 0 && (wide[n - 1] == L'\r' || wide[n - 1] == L'\n')) --n;
        wide[n] = L'\0';
        if (n && WideCharToMultiByte(CP_UTF8, 0, wide, -1, message, sizeof(message), NULL, NULL)) {
            snprintf(text, PION_IOERR_MSG_CAP, "%s: %s", operation, message);
        } else {
            snprintf(text, PION_IOERR_MSG_CAP, "%s: Windows error %lu", operation, (unsigned long)code);
        }
    }
    return -1;
}

static void udp_close_fd(udp_fd fd) {
    (void)closesocket(fd);
}

static int32_t udp_open(int family, char *err);
static int udp_init(char *err);

#include "udp_common.h"

static INIT_ONCE udp_wsa_once = INIT_ONCE_STATIC_INIT;
static int udp_wsa_result;

static BOOL CALLBACK udp_start_wsa(PINIT_ONCE once, PVOID param, PVOID *context) {
    (void)once;
    (void)param;
    (void)context;
    WSADATA data;
    udp_wsa_result = WSAStartup(MAKEWORD(2, 2), &data);
    return TRUE;
}

static int udp_init(char *err) {
    if (!InitOnceExecuteOnce(&udp_wsa_once, udp_start_wsa, NULL, NULL)) {
        return udp_error(err, "InitOnceExecuteOnce", GetLastError());
    }
    return udp_wsa_result ? udp_error(err, "WSAStartup", (uint32_t)udp_wsa_result) : 0;
}

#ifndef WSA_FLAG_NO_HANDLE_INHERIT
#define WSA_FLAG_NO_HANDLE_INHERIT 0x80
#endif

#ifndef SIO_UDP_CONNRESET
#define SIO_UDP_CONNRESET _WSAIOW(IOC_VENDOR, 12)
#endif
#ifndef SIO_UDP_NETRESET
#define SIO_UDP_NETRESET _WSAIOW(IOC_VENDOR, 15)
#endif

static int udp_disable_reset(SOCKET fd, DWORD request, const char *operation, char *err) {
    BOOL off = FALSE;
    DWORD returned = 0;
    int rc;
    UDP_RETRY(rc, WSAIoctl(fd, request, &off, sizeof(off), NULL, 0, &returned, NULL, NULL));
    return rc < 0 ? udp_error(err, operation, udp_last_error()) : 0;
}

static int32_t udp_open(int family, char *err) {
    SOCKET fd;
    do {
        fd = WSASocketW(family, SOCK_DGRAM, IPPROTO_UDP, NULL, 0,
                        WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
    } while (fd == INVALID_SOCKET && udp_last_error() == UDP_INTERRUPTED);
    if (fd == INVALID_SOCKET) return udp_error(err, "WSASocketW", udp_last_error());
    if ((uintptr_t)fd > INT32_MAX) {
        udp_close_fd(fd);
        return udp_unsupported(err, "socket handle does not fit the Poller descriptor ABI");
    }
    /* Match unconnected datagram semantics on POSIX. */
    if (udp_disable_reset(fd, SIO_UDP_CONNRESET, "WSAIoctl(SIO_UDP_CONNRESET)", err) < 0 ||
        udp_disable_reset(fd, SIO_UDP_NETRESET, "WSAIoctl(SIO_UDP_NETRESET)", err) < 0) {
        udp_close_fd(fd);
        return -1;
    }
    return (int32_t)fd;
}

int32_t pion_udp_nonblocking(int64_t handle, int32_t on, char *err) {
    u_long mode = on != 0;
    int rc;
    UDP_RETRY(rc, ioctlsocket(udp_socket_fd(handle), FIONBIO, &mode));
    return rc < 0 ? udp_error(err, "ioctlsocket(FIONBIO)", udp_last_error()) : 0;
}

int32_t pion_udp_interfaces(char **out, char *err) {
    if (udp_init(err) < 0) return -1;
    ULONG cap = 15000;
    ULONG code;
    IP_ADAPTER_ADDRESSES *adapters = NULL;
    for (;;) {
        IP_ADAPTER_ADDRESSES *grown = realloc(adapters, cap);
        if (!grown) {
            free(adapters);
            return udp_error(err, "allocating network adapters", ERROR_NOT_ENOUGH_MEMORY);
        }
        adapters = grown;
        code = GetAdaptersAddresses(AF_UNSPEC, GAA_FLAG_SKIP_ANYCAST | GAA_FLAG_SKIP_MULTICAST |
                                    GAA_FLAG_SKIP_DNS_SERVER, NULL, adapters, &cap);
        if (code != ERROR_BUFFER_OVERFLOW) break;
    }

    udp_if_list list = {0};
    int rc = 0;
    if (code == NO_ERROR) {
        for (const IP_ADAPTER_ADDRESSES *it = adapters; it; it = it->Next) {
            uint32_t flags = 0;
            if (it->IfType == IF_TYPE_SOFTWARE_LOOPBACK) flags |= UDP_IF_LOOPBACK;
            if (it->OperStatus == IfOperStatusUp) flags |= UDP_IF_UP;
            for (const IP_ADAPTER_UNICAST_ADDRESS *ua = it->FirstUnicastAddress; ua; ua = ua->Next) {
                const struct sockaddr *addr = ua->Address.lpSockaddr;
                if (!addr) continue;
                uint32_t index = addr->sa_family == AF_INET6 ? it->Ipv6IfIndex : it->IfIndex;
                rc = udp_append_interface(&list, it->AdapterName, addr, index, flags, err);
                if (rc < 0) break;
            }
            if (rc < 0) break;
        }
    } else if (code != ERROR_NO_DATA) {
        rc = udp_error(err, "GetAdaptersAddresses", code);
    }
    free(adapters);
    return udp_finish_interfaces(&list, out, rc);
}
