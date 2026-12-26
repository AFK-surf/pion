#ifndef PION_TLS_WAKE_REG_H
#define PION_TLS_WAKE_REG_H

#include "tls_abi.h"

#include <stdint.h>
#include <stdlib.h>

#ifdef _WIN32
#include <windows.h>
static SRWLOCK g_pion_tls_wake_mu = SRWLOCK_INIT;
#define PION_WAKE_LOCK() AcquireSRWLockExclusive(&g_pion_tls_wake_mu)
#define PION_WAKE_UNLOCK() ReleaseSRWLockExclusive(&g_pion_tls_wake_mu)
#else
#include <pthread.h>
static pthread_mutex_t g_pion_tls_wake_mu = PTHREAD_MUTEX_INITIALIZER;
#define PION_WAKE_LOCK() pthread_mutex_lock(&g_pion_tls_wake_mu)
#define PION_WAKE_UNLOCK() pthread_mutex_unlock(&g_pion_tls_wake_mu)
#endif

typedef struct {
  void *conn;
  uint64_t token;
  int32_t next_free;
} PionTlsWakeSlot;

static PionTlsWakeSlot *g_pion_tls_wake_slots = NULL;
static uint32_t g_pion_tls_wake_cap = 0;
static int32_t g_pion_tls_wake_free = -1;
static uint64_t g_pion_tls_wake_gen = 0;

static int64_t pion_tls_wake_reg_add(void *conn) {
  if (!conn) {
    return 0;
  }
  PION_WAKE_LOCK();
  if (g_pion_tls_wake_free < 0) {
    uint32_t old_cap = g_pion_tls_wake_cap;
    if (old_cap >= 0xFFFFFFU) {
      PION_WAKE_UNLOCK();
      return 0;
    }
    uint32_t new_cap = old_cap ? (old_cap * 2U) : 64U;
    if (new_cap > 0xFFFFFFU) {
      new_cap = 0xFFFFFFU;
    }
    PionTlsWakeSlot *ns =
        (PionTlsWakeSlot *)realloc(g_pion_tls_wake_slots, (size_t)new_cap * sizeof(PionTlsWakeSlot));
    if (!ns) {
      PION_WAKE_UNLOCK();
      return 0;
    }
    g_pion_tls_wake_slots = ns;
    for (uint32_t i = old_cap; i < new_cap; i++) {
      ns[i].conn = NULL;
      ns[i].token = 0;
      ns[i].next_free = (i + 1U < new_cap) ? (int32_t)(i + 1U) : -1;
    }
    g_pion_tls_wake_free = (int32_t)old_cap;
    g_pion_tls_wake_cap = new_cap;
  }
  uint32_t idx = (uint32_t)g_pion_tls_wake_free;
  g_pion_tls_wake_free = g_pion_tls_wake_slots[idx].next_free;
  g_pion_tls_wake_gen = (g_pion_tls_wake_gen + 1ULL) & 0x7FFFFFFFFFULL;
  if (g_pion_tls_wake_gen == 0ULL) {
    g_pion_tls_wake_gen = 1ULL;
  }
  uint64_t tok = (g_pion_tls_wake_gen << 24) | (uint64_t)(idx + 1U);
  g_pion_tls_wake_slots[idx].conn = conn;
  g_pion_tls_wake_slots[idx].token = tok;
  g_pion_tls_wake_slots[idx].next_free = -1;
  PION_WAKE_UNLOCK();
  return (int64_t)tok;
}

static void pion_tls_wake_reg_remove(int64_t token) {
  if (token <= 0) {
    return;
  }
  uint64_t utok = (uint64_t)token;
  uint32_t slot1 = (uint32_t)(utok & 0xFFFFFFULL);
  if (slot1 == 0U) {
    return;
  }
  uint32_t idx = slot1 - 1U;
  PION_WAKE_LOCK();
  if (idx < g_pion_tls_wake_cap && g_pion_tls_wake_slots[idx].token == utok) {
    g_pion_tls_wake_slots[idx].conn = NULL;
    g_pion_tls_wake_slots[idx].token = 0;
    g_pion_tls_wake_slots[idx].next_free = g_pion_tls_wake_free;
    g_pion_tls_wake_free = (int32_t)idx;
  }
  PION_WAKE_UNLOCK();
}

static int32_t pion_tls_wake_reg_signal(int64_t token) {
  if (token <= 0) {
    return -1;
  }
  uint64_t utok = (uint64_t)token;
  uint32_t slot1 = (uint32_t)(utok & 0xFFFFFFULL);
  if (slot1 == 0U) {
    return -1;
  }
  uint32_t idx = slot1 - 1U;
  PION_WAKE_LOCK();
  int32_t rc = -1;
  if (idx < g_pion_tls_wake_cap &&
      g_pion_tls_wake_slots[idx].token == utok &&
      g_pion_tls_wake_slots[idx].conn != NULL) {
    rc = pion_tls_wake(g_pion_tls_wake_slots[idx].conn);
  }
  PION_WAKE_UNLOCK();
  return rc;
}

#undef PION_WAKE_LOCK
#undef PION_WAKE_UNLOCK

#endif
