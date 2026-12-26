/* Shared by the two system resolvers, after the platform socket headers. */
#ifndef PION_DIAL_NUMERIC_H
#define PION_DIAL_NUMERIC_H

#ifdef _WIN32
typedef ADDRINFOW DialAddrInfo;
#else
typedef struct addrinfo DialAddrInfo;
#endif

/* Pack NUL-separated numeric addresses in resolver order. The caller owns
 * the result. Return a resolver error code on failure, preserving errno for
 * EAI_SYSTEM. NI_NUMERICHOST keeps IPv6 scope IDs without a reverse lookup. */
static int dial_numeric_hosts(const DialAddrInfo *res, char **out, int32_t *len_out) {
    size_t count = 0;
    for (const DialAddrInfo *ai = res; ai; ai = ai->ai_next) {
        if (ai->ai_family == AF_INET || ai->ai_family == AF_INET6) count++;
    }
    if (!count) return EAI_NONAME;
    if (count > (size_t)INT32_MAX / NI_MAXHOST) return EAI_MEMORY;
    char *buf = (char *)malloc(count * NI_MAXHOST);
    if (!buf) return EAI_MEMORY;
    size_t used = 0;
    for (const DialAddrInfo *ai = res; ai; ai = ai->ai_next) {
        if (ai->ai_family != AF_INET && ai->ai_family != AF_INET6) continue;
        int rc = getnameinfo((const struct sockaddr *)ai->ai_addr, (socklen_t)ai->ai_addrlen,
                             buf + used, NI_MAXHOST, NULL, 0, NI_NUMERICHOST);
        if (rc != 0) {
#ifndef _WIN32
            int sys = errno;
            free(buf);
            errno = sys;
#else
            free(buf);
#endif
            return rc;
        }
        used += strlen(buf + used) + 1;
    }
    *out = buf;
    *len_out = (int32_t)(used - 1);
    return 0;
}

#endif
