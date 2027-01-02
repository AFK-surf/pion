#ifndef PION_TLS_CANCEL_H
#define PION_TLS_CANCEL_H

#include <stdint.h>
#include <stdlib.h>

#ifdef _WIN32
static SRWLOCK tls_cancel_mu = SRWLOCK_INIT;
#define CANCEL_LOCK() AcquireSRWLockExclusive(&tls_cancel_mu)
#define CANCEL_UNLOCK() ReleaseSRWLockExclusive(&tls_cancel_mu)
#else
#include <pthread.h>
static pthread_mutex_t tls_cancel_mu = PTHREAD_MUTEX_INITIALIZER;
#define CANCEL_LOCK() pthread_mutex_lock(&tls_cancel_mu)
#define CANCEL_UNLOCK() pthread_mutex_unlock(&tls_cancel_mu)
#endif

typedef struct {
  int cancelled;
  void (*wake)(void *);
  void *target;
#ifdef _WIN32
  void (*detach)(void *);
#endif
} TlsCancel;

int64_t pion_tls_cancel_open(void) {
  return (int64_t)(intptr_t)calloc(1, sizeof(TlsCancel));
}

void pion_tls_cancel_close(int64_t token) {
  free((void *)(intptr_t)token);
}

void pion_tls_cancel_signal(int64_t token) {
  TlsCancel *c = (void *)(intptr_t)token;
  if (!c) return;
  CANCEL_LOCK();
  c->cancelled = 1;
  if (c->wake) c->wake(c->target);
  CANCEL_UNLOCK();
}

#ifdef __APPLE__
static inline int tls_cancel_pending(TlsCancel *c) {
  if (!c) return 1;
  CANCEL_LOCK();
  int cancelled = c->cancelled;
  CANCEL_UNLOCK();
  return cancelled;
}
#endif

/* One operation per token. The owner detaches before destroying its target.
 * If cancel won before attach, the owner can skip the operation entirely. */
static int tls_cancel_attach(TlsCancel *c, void (*wake)(void *), void *target) {
  if (!c || !target) return 0;
  CANCEL_LOCK();
  int ok = !c->cancelled && !c->wake;
  if (ok) {
    c->wake = wake;
    c->target = target;
  }
  CANCEL_UNLOCK();
  return ok;
}

int32_t pion_tls_cancel_finish(int64_t token) {
  TlsCancel *c = (void *)(intptr_t)token;
  if (!c) return 0;
  CANCEL_LOCK();
#ifdef _WIN32
  if (c->detach) c->detach(c->target);
  c->detach = NULL;
#endif
  c->wake = NULL;
  c->target = NULL;
  int cancelled = c->cancelled;
  CANCEL_UNLOCK();
  return cancelled;
}

#endif
