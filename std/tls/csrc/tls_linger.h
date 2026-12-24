#ifndef PION_TLS_LINGER_H
#define PION_TLS_LINGER_H

/* Linux and Android. close() on a socket that holds unread data, or that
 * receives some later, resets the connection, and the kernel drops what it had
 * not sent yet: a TLS 1.3 client that writes and closes before it read the
 * server's session tickets loses the end of what it wrote. */

#include <errno.h>
#include <poll.h>
#include <stdint.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define PION_TLS_LINGER_MS 500

static int64_t pion_linger_now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000 + ts.tv_nsec / 1000000;
}

/* Call before close_notify is sent: 0 when a plain close() loses nothing,
 * which is the case after a client has read the response to all it sent.
 * A server is only held up by a client whose data it left unread: one that sends
 * more after the close can still lose the end of the response (see tls_close). */
static int pion_linger_needed(int fd, int client) {
  int unacked = 0;
  int unread = 0;
  if (ioctl(fd, FIONREAD, &unread) == 0 && unread > 0) {
    return 1;
  }
  return client && ioctl(fd, TIOCOUTQ, &unacked) == 0 && unacked > 0;
}

/* Ends the sending direction, then discards what arrives until the peer's
 * system has everything (the FIN counts as unacked), the peer closes, or the
 * deadline passes. The caller closes fd. */
static void pion_linger(int fd, int64_t deadline) {
  char sink[16384];
  struct pollfd p = {.fd = fd, .events = POLLIN};
  int step = 0;
  if (shutdown(fd, SHUT_WR) != 0) {
    return;
  }
  for (;;) {
    int64_t left = deadline - pion_linger_now_ms();
    if (left <= 0) {
      return;
    }
    int ready = poll(&p, 1, left < step ? (int)left : step);
    if (ready > 0) {
      if (recv(fd, sink, sizeof sink, 0) <= 0) {
        return;
      }
      continue;
    }
    int unacked = 0;
    if ((ready < 0 && errno != EINTR) || ioctl(fd, TIOCOUTQ, &unacked) != 0 || unacked == 0) {
      return;
    }
    /* No event tells that the peer acknowledged: look again after a short wait. */
    step = step == 0 ? 1 : step < 8 ? step * 2 : step;
  }
}

#endif
