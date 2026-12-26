#ifndef PION_TLS_LISTENER_REG_H
#define PION_TLS_LISTENER_REG_H

/* The open listeners, by a number that is never used twice. A program holds only
 * the number, so its threads can share it: after a close it finds nothing, and a
 * thread still inside `pion_tls_accept` keeps the listener alive. */

#include <pthread.h>
#include <stdint.h>
#include <stddef.h>

/* The first member of a backend's listener. */
typedef struct PionTlsListenerRef {
  struct PionTlsListenerRef *next;
  int64_t id;
  int users; /* calls that use it, and 1 while it is open */
} PionTlsListenerRef;

static pthread_mutex_t g_pion_tls_listeners_mu = PTHREAD_MUTEX_INITIALIZER;
static PionTlsListenerRef *g_pion_tls_listeners = NULL;
static int64_t g_pion_tls_listener_last_id = 0;

static int64_t pion_tls_listener_add(PionTlsListenerRef *l) {
  pthread_mutex_lock(&g_pion_tls_listeners_mu);
  int64_t id = ++g_pion_tls_listener_last_id;
  l->id = id;
  l->users = 1;
  l->next = g_pion_tls_listeners;
  g_pion_tls_listeners = l;
  pthread_mutex_unlock(&g_pion_tls_listeners_mu);
  return id;
}

/* The open listener `id`, for the caller to give back with `_release`; NULL once
 * closed. With `closing` it is taken out, and only one caller gets it. */
static void *pion_tls_listener_acquire(int64_t id, int closing) {
  pthread_mutex_lock(&g_pion_tls_listeners_mu);
  PionTlsListenerRef **at = &g_pion_tls_listeners;
  while (*at && (*at)->id != id) {
    at = &(*at)->next;
  }
  PionTlsListenerRef *l = *at;
  if (l && closing) {
    *at = l->next;
  } else if (l) {
    l->users++;
  }
  pthread_mutex_unlock(&g_pion_tls_listeners_mu);
  return l;
}

/* 1 when the caller was the last one and has to free the listener. */
static int pion_tls_listener_release(PionTlsListenerRef *l) {
  pthread_mutex_lock(&g_pion_tls_listeners_mu);
  int last = --l->users == 0;
  pthread_mutex_unlock(&g_pion_tls_listeners_mu);
  return last;
}

#endif
