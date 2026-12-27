#include <TargetConditionals.h>
#include "tls_abi.h"
#include "tls_wake_reg.h"
#include "tls_listener_reg.h"
#include "pion_ioerr.h"

#include <CoreFoundation/CoreFoundation.h>
#include <Network/Network.h>
#include <Security/Security.h>
#include <arpa/inet.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <time.h>
#include <unistd.h>

#ifdef PION_TLS_TEST
/* Opt-in per-process diagnostics for `duplex` failures; inactive unless
 * `pion_tls_test_diag_enable()` is called (zero output on passing runs). */
typedef struct { int64_t ts_us; uint8_t type; uint32_t len; uint64_t at_byte; } DiagRec;
typedef struct { int64_t ts_us; int ok; size_t got; int ic_seen, delivered; uint64_t total_before; } DiagFrEv;
typedef struct { int64_t ts_us; uint64_t at_byte; size_t len; int is_complete, has_content, err_domain, err_code, in_err, in_alert; size_t rx_len, rx_off; int closing; } DiagRxEv;
typedef struct { int64_t ts_us; int state, domain, code, hs_done, rx_err, cancelled; uint64_t rx_total; } DiagStEv;

static int g_diag_on, g_diag_shut_pending, g_diag_shut_done, g_diag_entered_hs_grace, g_diag_hs_grace_shut, g_diag_hs_ready_seen, g_diag_ready_checked, g_diag_ready_eof_ok, g_diag_hold_before_est;
static int g_diag_in_err, g_diag_out_err, g_diag_cut, g_diag_ended, g_diag_send_local_err, g_diag_send_user_err;
static pthread_mutex_t g_diag_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_diag_cv = PTHREAD_COND_INITIALIZER;
static int64_t g_diag_t0, g_diag_in_end_ts, g_diag_local_end_ts, g_diag_first_rx_ts = -1, g_diag_shut_ts = -1;
static uint64_t g_diag_in_bytes, g_diag_sent_local, g_diag_out_bytes, g_diag_in_end_at, g_diag_in_end_sent_local;
static uint64_t g_diag_local_end_in, g_diag_local_end_sent_local, g_diag_local_end_out, g_diag_send_local_err_in, g_diag_send_local_err_sent, g_diag_send_user_err_out;
static int g_diag_in_alert = -1, g_diag_in_end_n = -999, g_diag_in_end_err, g_diag_in_end_alert = -1, g_diag_in_end_hdr_len;
static int g_diag_in_end_out_open = -1, g_diag_in_end_in_held = -1, g_diag_in_end_out_held = -1, g_diag_local_end_n = -999, g_diag_local_end_err, g_diag_local_end_in_err;
static int g_diag_local_end_in_open = -1, g_diag_local_end_out_open = -1, g_diag_local_end_in_held = -1, g_diag_local_end_in_alert = -1, g_diag_local_end_est = -1, g_diag_local_end_cut = -1;
static uint8_t g_diag_in_end_hdr[5];
static uint32_t g_diag_in_end_left;
static size_t g_diag_send_local_err_off, g_diag_send_local_err_len;
static DiagRec g_diag_recs[16], g_diag_special_recs[16];
static int g_diag_rec_idx, g_diag_special_count, g_diag_fr_ev_cnt, g_diag_fr_tail_idx, g_diag_rx_ev_cnt, g_diag_rx_tail_idx, g_diag_st_ev_cnt;
static uint64_t g_diag_rec_total, g_diag_fr_calls, g_diag_fr_chunks, g_diag_fr_eagain, g_diag_fr_bytes, g_diag_fr_ic_cnt, g_diag_fr_pass;
static DiagFrEv g_diag_fr_ev[16], g_diag_fr_tail[8];
static uint64_t g_diag_rx_cb_cnt, g_diag_rx_bytes, g_diag_rx_ic_cnt;
static DiagRxEv g_diag_rx_ev[16], g_diag_rx_tail[16];
static char g_diag_proto[32], g_diag_cipher[64];
static DiagStEv g_diag_st_ev[16];

static int64_t diag_now_us(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  int64_t t = (int64_t)ts.tv_sec * 1000000LL + (int64_t)(ts.tv_nsec / 1000L);
  return t - g_diag_t0;
}

void pion_tls_test_diag_enable(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  pthread_mutex_lock(&g_diag_mu);
  g_diag_t0 = (int64_t)ts.tv_sec * 1000000LL + (int64_t)(ts.tv_nsec / 1000L);
  g_diag_in_bytes = g_diag_sent_local = g_diag_out_bytes = 0;
  g_diag_in_err = g_diag_out_err = g_diag_cut = g_diag_ended = g_diag_shut_pending = g_diag_shut_done = 0;
  g_diag_entered_hs_grace = g_diag_hs_grace_shut = g_diag_hs_ready_seen = g_diag_ready_checked = g_diag_ready_eof_ok = g_diag_hold_before_est = 0;
  g_diag_first_rx_ts = g_diag_shut_ts = -1;
  g_diag_in_alert = g_diag_in_end_alert = g_diag_in_end_out_open = g_diag_in_end_in_held = g_diag_in_end_out_held = -1;
  g_diag_in_end_n = g_diag_local_end_n = -999;
  g_diag_in_end_err = g_diag_in_end_hdr_len = g_diag_in_end_left = 0;
  g_diag_in_end_at = g_diag_in_end_sent_local = g_diag_in_end_ts = g_diag_local_end_ts = 0;
  g_diag_local_end_err = g_diag_local_end_in_err = g_diag_local_end_in = g_diag_local_end_sent_local = g_diag_local_end_out = 0;
  g_diag_local_end_in_open = g_diag_local_end_out_open = g_diag_local_end_in_held = -1;
  g_diag_local_end_in_alert = g_diag_local_end_est = g_diag_local_end_cut = -1;
  g_diag_send_local_err = g_diag_send_user_err = g_diag_send_local_err_in = g_diag_send_local_err_sent = g_diag_send_user_err_out = 0;
  g_diag_send_local_err_off = g_diag_send_local_err_len = 0;
  g_diag_rec_idx = g_diag_special_count = g_diag_fr_ev_cnt = g_diag_fr_tail_idx = g_diag_rx_ev_cnt = g_diag_rx_tail_idx = g_diag_st_ev_cnt = 0;
  g_diag_rec_total = g_diag_fr_calls = g_diag_fr_chunks = g_diag_fr_eagain = g_diag_fr_bytes = g_diag_fr_ic_cnt = g_diag_fr_pass = 0;
  g_diag_rx_cb_cnt = g_diag_rx_bytes = g_diag_rx_ic_cnt = 0;
  g_diag_proto[0] = g_diag_cipher[0] = '\0';
  memset(g_diag_in_end_hdr, 0, sizeof(g_diag_in_end_hdr));
  memset(g_diag_recs, 0, sizeof(g_diag_recs)); memset(g_diag_special_recs, 0, sizeof(g_diag_special_recs));
  memset(g_diag_fr_ev, 0, sizeof(g_diag_fr_ev)); memset(g_diag_fr_tail, 0, sizeof(g_diag_fr_tail));
  memset(g_diag_rx_ev, 0, sizeof(g_diag_rx_ev)); memset(g_diag_rx_tail, 0, sizeof(g_diag_rx_tail));
  memset(g_diag_st_ev, 0, sizeof(g_diag_st_ev));
  pthread_mutex_unlock(&g_diag_mu);
  __atomic_store_n(&g_diag_on, 1, __ATOMIC_RELEASE);
}

void pion_tls_test_diag_dump(int32_t code) {
  if (!__atomic_load_n(&g_diag_on, __ATOMIC_ACQUIRE)) return;
  pthread_mutex_lock(&g_diag_mu);
  fprintf(stderr, "=== TLS MACOS DIAG [code=%d] proto=%s cipher=%s ===\n", (int)code, g_diag_proto, g_diag_cipher);
  fprintf(stderr, "RELAY: in=%llu sent_local=%llu out=%llu in_err=%d in_alert=%d out_err=%d cut=%d ended=%d\n",
      (unsigned long long)g_diag_in_bytes, (unsigned long long)g_diag_sent_local, (unsigned long long)g_diag_out_bytes,
      g_diag_in_err, g_diag_in_alert, g_diag_out_err, g_diag_cut, g_diag_ended);
  fprintf(stderr, "RELAY user_fd_end: ts=%lld n=%d err=%d alert=%d hdr_len=%d hdr=%02x%02x%02x%02x%02x left=%u at=%llu sent_local=%llu out_open=%d in_held=%d out_held=%d\n",
      (long long)g_diag_in_end_ts, g_diag_in_end_n, g_diag_in_end_err, g_diag_in_end_alert, g_diag_in_end_hdr_len,
      g_diag_in_end_hdr[0], g_diag_in_end_hdr[1], g_diag_in_end_hdr[2], g_diag_in_end_hdr[3], g_diag_in_end_hdr[4],
      g_diag_in_end_left, (unsigned long long)g_diag_in_end_at, (unsigned long long)g_diag_in_end_sent_local,
      g_diag_in_end_out_open, g_diag_in_end_in_held, g_diag_in_end_out_held);
  fprintf(stderr, "RELAY local_fd_end: ts=%lld n=%d err=%d in=%llu sent_local=%llu out=%llu in_open=%d out_open=%d in_held=%d in_err=%d in_alert=%d est=%d cut=%d\n",
      (long long)g_diag_local_end_ts, g_diag_local_end_n, g_diag_local_end_err,
      (unsigned long long)g_diag_local_end_in, (unsigned long long)g_diag_local_end_sent_local,
      (unsigned long long)g_diag_local_end_out, g_diag_local_end_in_open, g_diag_local_end_out_open,
      g_diag_local_end_in_held, g_diag_local_end_in_err, g_diag_local_end_in_alert, g_diag_local_end_est, g_diag_local_end_cut);
  fprintf(stderr, "RELAY send_errs: local=%d(in=%llu,sent=%llu,off=%zu,len=%zu) user=%d(out=%llu)\n",
      g_diag_send_local_err, (unsigned long long)g_diag_send_local_err_in, (unsigned long long)g_diag_send_local_err_sent,
      g_diag_send_local_err_off, g_diag_send_local_err_len, g_diag_send_user_err, (unsigned long long)g_diag_send_user_err_out);
  fprintf(stderr, "RELAY total_recs=%llu special_recs=%d:\n", (unsigned long long)g_diag_rec_total, g_diag_special_count);
  for (int i = 0; i < g_diag_special_count; i++) {
    DiagRec *rc = &g_diag_special_recs[i];
    fprintf(stderr, "  special[%d]: ts=%lld type=%u len=%u at=%llu\n", i, (long long)rc->ts_us, rc->type, rc->len, (unsigned long long)rc->at_byte);
  }
  fprintf(stderr, "RELAY last_recs:\n");
  for (int i = 0; i < 16; i++) {
    DiagRec *rc = &g_diag_recs[(g_diag_rec_idx + i) % 16];
    if (rc->len || rc->type) fprintf(stderr, "  rec[%d]: ts=%lld type=%u len=%u at=%llu\n", i, (long long)rc->ts_us, rc->type, rc->len, (unsigned long long)rc->at_byte);
  }
  fprintf(stderr, "FRAMER: calls=%llu chunks=%llu eagain=%llu bytes=%llu ic_cnt=%llu pass=%llu special_ev=%d:\n",
      (unsigned long long)g_diag_fr_calls, (unsigned long long)g_diag_fr_chunks, (unsigned long long)g_diag_fr_eagain,
      (unsigned long long)g_diag_fr_bytes, (unsigned long long)g_diag_fr_ic_cnt, (unsigned long long)g_diag_fr_pass, g_diag_fr_ev_cnt);
  for (int i = 0; i < g_diag_fr_ev_cnt; i++) {
    DiagFrEv *e = &g_diag_fr_ev[i];
    fprintf(stderr, "  fr_ev[%d]: ts=%lld ok=%d got=%zu ic=%d deliv=%d before=%llu\n", i, (long long)e->ts_us, e->ok, e->got, e->ic_seen, e->delivered, (unsigned long long)e->total_before);
  }
  fprintf(stderr, "FRAMER tail:\n");
  for (int i = 0; i < 8; i++) {
    DiagFrEv *e = &g_diag_fr_tail[(g_diag_fr_tail_idx + i) % 8];
    if (e->got || e->ic_seen || e->ts_us) fprintf(stderr, "  fr_tail[%d]: ts=%lld ok=%d got=%zu ic=%d deliv=%d before=%llu\n", i, (long long)e->ts_us, e->ok, e->got, e->ic_seen, e->delivered, (unsigned long long)e->total_before);
  }
  fprintf(stderr, "RX: cb_cnt=%llu bytes=%llu ic_cnt=%llu special_ev=%d:\n",
      (unsigned long long)g_diag_rx_cb_cnt, (unsigned long long)g_diag_rx_bytes, (unsigned long long)g_diag_rx_ic_cnt, g_diag_rx_ev_cnt);
  for (int i = 0; i < g_diag_rx_ev_cnt; i++) {
    DiagRxEv *e = &g_diag_rx_ev[i];
    fprintf(stderr, "  rx_ev[%d]: ts=%lld at=%llu len=%zu ic=%d has=%d dom=%d code=%d in_err=%d in_alert=%d rx_len=%zu rx_off=%zu closing=%d\n",
        i, (long long)e->ts_us, (unsigned long long)e->at_byte, e->len, e->is_complete, e->has_content, e->err_domain, e->err_code, e->in_err, e->in_alert, e->rx_len, e->rx_off, e->closing);
  }
  fprintf(stderr, "RX tail:\n");
  for (int i = 0; i < 16; i++) {
    DiagRxEv *e = &g_diag_rx_tail[(g_diag_rx_tail_idx + i) % 16];
    if (e->len || e->is_complete || e->err_domain || e->ts_us) fprintf(stderr, "  rx_tail[%d]: ts=%lld at=%llu len=%zu ic=%d has=%d dom=%d code=%d in_err=%d in_alert=%d\n",
        i, (long long)e->ts_us, (unsigned long long)e->at_byte, e->len, e->is_complete, e->has_content, e->err_domain, e->err_code, e->in_err, e->in_alert);
  }
  fprintf(stderr, "STATE events (%d):\n", g_diag_st_ev_cnt);
  for (int i = 0; i < g_diag_st_ev_cnt; i++) {
    DiagStEv *e = &g_diag_st_ev[i];
    fprintf(stderr, "  st[%d]: ts=%lld state=%d dom=%d code=%d hs_done=%d rx_err=%d cancelled=%d rx_total=%llu\n",
        i, (long long)e->ts_us, e->state, e->domain, e->code, e->hs_done, e->rx_err, e->cancelled, (unsigned long long)e->rx_total);
  }
  fprintf(stderr, "DEFER: first_rx=%lld shut=%lld shut_pending=%d shut_done=%d hs_grace=%d grace_shut=%d ready_seen=%d ready_chk=%d ready_eof_ok=%d\n",
      (long long)g_diag_first_rx_ts, (long long)g_diag_shut_ts, g_diag_shut_pending, g_diag_shut_done, g_diag_entered_hs_grace, g_diag_hs_grace_shut, g_diag_hs_ready_seen, g_diag_ready_checked, g_diag_ready_eof_ok);
  fprintf(stderr, "=== END TLS MACOS DIAG ===\n");
  pthread_mutex_unlock(&g_diag_mu);
}

static int32_t diag_wait_relay_eof(int32_t timeout_ms, int need_ready_chk) {
  struct timeval tv; gettimeofday(&tv, NULL);
  int64_t end_us = (int64_t)tv.tv_sec * 1000000LL + tv.tv_usec + (int64_t)timeout_ms * 1000LL;
  struct timespec ts = {(time_t)(end_us / 1000000LL), (long)((end_us % 1000000LL) * 1000L)};
  int rc = 0;
  pthread_mutex_lock(&g_diag_mu);
  while (!g_diag_ended && !g_diag_shut_done && !(need_ready_chk && (g_diag_entered_hs_grace || g_diag_hs_grace_shut)) &&
         !(g_diag_in_end_n == 0 && g_diag_shut_pending && (!need_ready_chk || g_diag_ready_checked)) &&
         (g_diag_in_end_n == -999 || g_diag_in_end_n == 0)) {
    if (pthread_cond_timedwait(&g_diag_cv, &g_diag_mu, &ts) == ETIMEDOUT) { rc = -2; break; }
  }
  if (rc == 0 && !(g_diag_in_end_n == 0 && !g_diag_ended && g_diag_shut_pending && !g_diag_shut_done && (!need_ready_chk || g_diag_ready_checked))) rc = -1;
  pthread_mutex_unlock(&g_diag_mu);
  return rc;
}

int32_t pion_tls_test_wait_relay_eof(int32_t timeout_ms) { return diag_wait_relay_eof(timeout_ms, 0); }

void pion_tls_test_arm_ready_hold(void) { pthread_mutex_lock(&g_diag_mu); g_diag_hold_before_est = 1; pthread_mutex_unlock(&g_diag_mu); }

int32_t pion_tls_test_check_defer_order(int32_t need_ready) {
  pthread_mutex_lock(&g_diag_mu);
  int rc = g_diag_first_rx_ts < 0 ? 1 : (g_diag_shut_ts >= 0 && g_diag_shut_ts < g_diag_first_rx_ts) ? 2 :
      (need_ready && g_diag_ready_eof_ok != 1) ? 3 : (need_ready && (g_diag_entered_hs_grace || g_diag_hs_grace_shut)) ? 4 : 0;
  pthread_mutex_unlock(&g_diag_mu);
  return rc;
}
#endif

#if !TARGET_OS_IPHONE
/* The one symbol whose type does not come from a public SDK header: the macOS
 * SDK exports SecIdentityCreate (Security.framework's .tbd lists it) but no
 * public header declares it. The signature is the one in Apple's open-source
 * Security project (SecIdentityPriv.h), unchanged since macOS 10.x; the
 * runtime table below takes its type from this declaration. */
extern SecIdentityRef SecIdentityCreate(
    CFAllocatorRef allocator,
    SecCertificateRef certificate,
    SecKeyRef privateKey);
#endif

/* ------------------------------------------------------------------------- */
/* macOS: Network / Security / CoreFoundation loaded on first use            */
/* ------------------------------------------------------------------------- */
/*
 * Linking the three frameworks makes dyld map them (and what they pull in)
 * before `main` of every program that imports std/tls: about 1.3-2 ms and
 * 4 MiB per start, also for `--version`. They are opened instead the first
 * time a TLS entry point runs (`fw_ready`), with dlopen by absolute path and
 * dlsym for every symbol this file uses.
 *
 * - No prototype is written by hand: each pointer is declared with
 *   `__typeof__(&symbol)` from the SDK headers included above, and the
 *   `#define symbol (*p_symbol)` renames come after every SDK header, so the
 *   rest of the file calls through pointers of exactly the SDK's types.
 *   `[link.macos]` no longer lists the frameworks: a direct reference left
 *   anywhere in this file would be an undefined symbol at link time.
 * - The paths are the absolute paths dyld uses for the linked frameworks
 *   (`/System/Library/Frameworks/<X>.framework/<X>`, served from the dyld
 *   shared cache); no bare name, no search path, so the set of code that can
 *   end up in the process is the same as with link-time loading
 *   (DYLD_* variables apply to both alike, and are ignored for hardened
 *   binaries either way).
 * - All or nothing: one `pthread_once`; if any dlopen or dlsym fails, the
 *   backend stays unusable and every entry point returns the same error
 *   naming the missing piece. No entry point uses a half-filled table.
 * - `pion_tls_test_fail_load(symbol)` (test hook, called by the e2e program
 *   before any TLS use; nothing reads the environment) makes the load of that
 *   symbol fail, to exercise the failure path.
 * iOS links the frameworks as before (`TARGET_OS_OSX` below).
 */
#if TARGET_OS_OSX
#include <dlfcn.h>

#define PION_MAC_FW_SYMS(X) \
  X(NW, _nw_content_context_default_message) \
  X(NW, _nw_content_context_final_send) \
  X(NW, _nw_data_transfer_report_all_paths) \
  X(NW, _nw_parameters_configure_protocol_disable) \
  X(NW, nw_connection_cancel) \
  X(NW, nw_connection_copy_current_path) \
  X(NW, nw_connection_copy_endpoint) \
  X(NW, nw_connection_copy_protocol_metadata) \
  X(NW, nw_connection_create) \
  X(NW, nw_connection_create_new_data_transfer_report) \
  X(NW, nw_connection_force_cancel) \
  X(NW, nw_connection_receive) \
  X(NW, nw_connection_send) \
  X(NW, nw_connection_set_queue) \
  X(NW, nw_connection_set_state_changed_handler) \
  X(NW, nw_connection_start) \
  X(NW, nw_data_transfer_report_collect) \
  X(NW, nw_data_transfer_report_get_sent_transport_byte_count) \
  X(NW, nw_data_transfer_report_get_sent_transport_retransmitted_byte_count) \
  X(NW, nw_endpoint_create_host) \
  X(NW, nw_endpoint_get_address) \
  X(NW, nw_endpoint_get_type) \
  X(NW, nw_error_get_error_code) \
  X(NW, nw_error_get_error_domain) \
  X(NW, nw_framer_async) \
  X(NW, nw_framer_copy_local_endpoint) \
  X(NW, nw_framer_copy_remote_endpoint) \
  X(NW, nw_framer_create_definition) \
  X(NW, nw_framer_create_options) \
  X(NW, nw_framer_deliver_input_no_copy) \
  X(NW, nw_framer_message_create) \
  X(NW, nw_framer_parse_input) \
  X(NW, nw_framer_parse_output) \
  X(NW, nw_framer_pass_through_input) \
  X(NW, nw_framer_set_cleanup_handler) \
  X(NW, nw_framer_set_input_handler) \
  X(NW, nw_framer_set_output_handler) \
  X(NW, nw_framer_write_output_no_copy) \
  X(NW, nw_listener_cancel) \
  X(NW, nw_listener_create) \
  X(NW, nw_listener_get_port) \
  X(NW, nw_listener_set_new_connection_handler) \
  X(NW, nw_listener_set_new_connection_limit) \
  X(NW, nw_listener_set_queue) \
  X(NW, nw_listener_set_state_changed_handler) \
  X(NW, nw_listener_start) \
  X(NW, nw_parameters_copy_default_protocol_stack) \
  X(NW, nw_parameters_create_secure_tcp) \
  X(NW, nw_parameters_set_local_endpoint) \
  X(NW, nw_parameters_set_reuse_local_address) \
  X(NW, nw_path_copy_effective_local_endpoint) \
  X(NW, nw_protocol_copy_tcp_definition) \
  X(NW, nw_protocol_copy_tls_definition) \
  X(NW, nw_protocol_stack_prepend_application_protocol) \
  X(NW, nw_release) \
  X(NW, nw_retain) \
  X(NW, nw_tcp_get_available_send_buffer) \
  X(NW, nw_tcp_options_set_no_delay) \
  X(NW, nw_tls_copy_sec_protocol_metadata) \
  X(NW, nw_tls_copy_sec_protocol_options) \
  X(NW, nw_tls_create_options) \
  X(SEC, SecCertificateCopyKey) \
  X(SEC, SecCertificateCreateWithData) \
  X(SEC, SecIdentityCreate) \
  X(SEC, SecKeyCopyExternalRepresentation) \
  X(SEC, SecKeyCopyPublicKey) \
  X(SEC, SecKeyCreateWithData) \
  X(SEC, SecPolicyCreateSSL) \
  X(SEC, SecTrustEvaluateWithError) \
  X(SEC, SecTrustSetAnchorCertificates) \
  X(SEC, SecTrustSetAnchorCertificatesOnly) \
  X(SEC, SecTrustSetPolicies) \
  X(SEC, kSecAttrKeyClass) \
  X(SEC, kSecAttrKeyClassPrivate) \
  X(SEC, kSecAttrKeyType) \
  X(SEC, kSecAttrKeyTypeECSECPrimeRandom) \
  X(SEC, kSecAttrKeyTypeRSA) \
  X(SEC, sec_identity_create) \
  X(SEC, sec_identity_create_with_certificates) \
  X(SEC, sec_protocol_metadata_get_negotiated_protocol) \
  X(SEC, sec_protocol_metadata_get_negotiated_tls_ciphersuite) \
  X(SEC, sec_protocol_metadata_get_negotiated_tls_protocol_version) \
  X(SEC, sec_protocol_metadata_get_server_name) \
  X(SEC, sec_protocol_options_add_tls_application_protocol) \
  X(SEC, sec_protocol_options_set_local_identity) \
  X(SEC, sec_protocol_options_set_max_tls_protocol_version) \
  X(SEC, sec_protocol_options_set_min_tls_protocol_version) \
  X(SEC, sec_protocol_options_set_tls_server_name) \
  X(SEC, sec_protocol_options_set_verify_block) \
  X(SEC, sec_release) \
  X(SEC, sec_trust_copy_ref) \
  X(CF, CFArrayAppendValue) \
  X(CF, CFArrayCreateMutable) \
  X(CF, CFArrayGetCount) \
  X(CF, CFArrayGetValueAtIndex) \
  X(CF, CFDataCreate) \
  X(CF, CFDictionaryCreate) \
  X(CF, CFEqual) \
  X(CF, CFErrorCopyDescription) \
  X(CF, CFErrorGetCode) \
  X(CF, CFRelease) \
  X(CF, CFStringCreateWithCString) \
  X(CF, CFStringGetCString) \
  X(CF, kCFTypeArrayCallBacks) \
  X(CF, kCFTypeDictionaryKeyCallBacks) \
  X(CF, kCFTypeDictionaryValueCallBacks)

enum { FW_NW, FW_SEC, FW_CF, FW_COUNT };

/* Deprecated declarations are still the SDK's types; the calls below keep
 * using them as before. */
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
#define PION_MAC_DECL(fw, sym) static __typeof__(&sym) p_##sym;
PION_MAC_FW_SYMS(PION_MAC_DECL)
#undef PION_MAC_DECL
#pragma clang diagnostic pop

/* The load list: one row per symbol, filled in a loop (a row is smaller than
 * an unrolled dlsym call). Each slot is the typed pointer above, written
 * through `void *` as dlsym returns it (POSIX requires function and data
 * pointers to share a representation for dlsym). */
static const struct {
  unsigned char fw;
  const char *name;
  void **slot;
} fw_syms[] = {
#define PION_MAC_ROW(fw, sym) {FW_##fw, #sym, (void **)&p_##sym},
    PION_MAC_FW_SYMS(PION_MAC_ROW)
#undef PION_MAC_ROW
};

static pthread_once_t g_fw_once = PTHREAD_ONCE_INIT;
static int g_fw_ok = 0;
static char g_fw_err[320];
static char g_fw_test_fail[128];

static void fw_load(void) {
  static const char *const paths[FW_COUNT] = {
      "/System/Library/Frameworks/Network.framework/Network",
      "/System/Library/Frameworks/Security.framework/Security",
      "/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation",
  };
  void *h[FW_COUNT];
  const char *fail = g_fw_test_fail[0] ? g_fw_test_fail : NULL;
  for (int i = 0; i < FW_COUNT; i++) {
    h[i] = dlopen(paths[i], RTLD_NOW | RTLD_LOCAL);
    if (!h[i]) {
      const char *why = dlerror();
      snprintf(g_fw_err, sizeof(g_fw_err), "TLS unavailable: cannot load %s: %s", paths[i], why ? why : "dlopen failed");
      return;
    }
  }
  for (size_t i = 0; i < sizeof(fw_syms) / sizeof(fw_syms[0]); i++) {
    void *p = dlsym(h[fw_syms[i].fw], fw_syms[i].name);
    if (!p || (fail && strcmp(fail, fw_syms[i].name) == 0)) {
      snprintf(g_fw_err, sizeof(g_fw_err), "TLS unavailable: symbol %s not found in %s", fw_syms[i].name,
               paths[fw_syms[i].fw]);
      return;
    }
    *fw_syms[i].slot = p;
  }
  g_fw_ok = 1;
}

/* Test hook: the symbol whose load is to fail. Effective only before the
 * first TLS use (the table loads once); 0 when set, -1 when too late. */
int32_t pion_tls_test_fail_load(const char *sym) {
  if (g_fw_ok || g_fw_err[0] || !sym) {
    return -1;
  }
  snprintf(g_fw_test_fail, sizeof(g_fw_test_fail), "%s", sym);
  return 0;
}

/* The gate at the top of every entry point that uses the frameworks: 1 when the table is complete,
 * else 0 with the load error in `err_buf`. */
static int fw_ready(char *err_buf, int32_t err_cap) {
  pthread_once(&g_fw_once, fw_load);
  if (g_fw_ok) {
    return 1;
  }
  if (err_buf && err_cap > 0) {
    snprintf(err_buf, (size_t)err_cap, "%s", g_fw_err);
  }
  return 0;
}

/* From here on, every use of a framework symbol goes through the table. */
#define _nw_content_context_default_message (*p__nw_content_context_default_message)
#define _nw_content_context_final_send (*p__nw_content_context_final_send)
#define _nw_data_transfer_report_all_paths (*p__nw_data_transfer_report_all_paths)
#define _nw_parameters_configure_protocol_disable (*p__nw_parameters_configure_protocol_disable)
#define nw_connection_cancel (*p_nw_connection_cancel)
#define nw_connection_copy_current_path (*p_nw_connection_copy_current_path)
#define nw_connection_copy_endpoint (*p_nw_connection_copy_endpoint)
#define nw_connection_copy_protocol_metadata (*p_nw_connection_copy_protocol_metadata)
#define nw_connection_create (*p_nw_connection_create)
#define nw_connection_create_new_data_transfer_report (*p_nw_connection_create_new_data_transfer_report)
#define nw_connection_force_cancel (*p_nw_connection_force_cancel)
#define nw_connection_receive (*p_nw_connection_receive)
#define nw_connection_send (*p_nw_connection_send)
#define nw_connection_set_queue (*p_nw_connection_set_queue)
#define nw_connection_set_state_changed_handler (*p_nw_connection_set_state_changed_handler)
#define nw_connection_start (*p_nw_connection_start)
#define nw_data_transfer_report_collect (*p_nw_data_transfer_report_collect)
#define nw_data_transfer_report_get_sent_transport_byte_count (*p_nw_data_transfer_report_get_sent_transport_byte_count)
#define nw_data_transfer_report_get_sent_transport_retransmitted_byte_count (*p_nw_data_transfer_report_get_sent_transport_retransmitted_byte_count)
#define nw_endpoint_create_host (*p_nw_endpoint_create_host)
#define nw_endpoint_get_address (*p_nw_endpoint_get_address)
#define nw_endpoint_get_type (*p_nw_endpoint_get_type)
#define nw_error_get_error_code (*p_nw_error_get_error_code)
#define nw_error_get_error_domain (*p_nw_error_get_error_domain)
#define nw_framer_async (*p_nw_framer_async)
#define nw_framer_copy_local_endpoint (*p_nw_framer_copy_local_endpoint)
#define nw_framer_copy_remote_endpoint (*p_nw_framer_copy_remote_endpoint)
#define nw_framer_create_definition (*p_nw_framer_create_definition)
#define nw_framer_create_options (*p_nw_framer_create_options)
#define nw_framer_deliver_input_no_copy (*p_nw_framer_deliver_input_no_copy)
#define nw_framer_message_create (*p_nw_framer_message_create)
#define nw_framer_parse_input (*p_nw_framer_parse_input)
#define nw_framer_parse_output (*p_nw_framer_parse_output)
#define nw_framer_pass_through_input (*p_nw_framer_pass_through_input)
#define nw_framer_set_cleanup_handler (*p_nw_framer_set_cleanup_handler)
#define nw_framer_set_input_handler (*p_nw_framer_set_input_handler)
#define nw_framer_set_output_handler (*p_nw_framer_set_output_handler)
#define nw_framer_write_output_no_copy (*p_nw_framer_write_output_no_copy)
#define nw_listener_cancel (*p_nw_listener_cancel)
#define nw_listener_create (*p_nw_listener_create)
#define nw_listener_get_port (*p_nw_listener_get_port)
#define nw_listener_set_new_connection_handler (*p_nw_listener_set_new_connection_handler)
#define nw_listener_set_new_connection_limit (*p_nw_listener_set_new_connection_limit)
#define nw_listener_set_queue (*p_nw_listener_set_queue)
#define nw_listener_set_state_changed_handler (*p_nw_listener_set_state_changed_handler)
#define nw_listener_start (*p_nw_listener_start)
#define nw_parameters_copy_default_protocol_stack (*p_nw_parameters_copy_default_protocol_stack)
#define nw_parameters_create_secure_tcp (*p_nw_parameters_create_secure_tcp)
#define nw_parameters_set_local_endpoint (*p_nw_parameters_set_local_endpoint)
#define nw_parameters_set_reuse_local_address (*p_nw_parameters_set_reuse_local_address)
#define nw_path_copy_effective_local_endpoint (*p_nw_path_copy_effective_local_endpoint)
#define nw_protocol_copy_tcp_definition (*p_nw_protocol_copy_tcp_definition)
#define nw_protocol_copy_tls_definition (*p_nw_protocol_copy_tls_definition)
#define nw_protocol_stack_prepend_application_protocol (*p_nw_protocol_stack_prepend_application_protocol)
#define nw_release (*p_nw_release)
#define nw_retain (*p_nw_retain)
#define nw_tcp_get_available_send_buffer (*p_nw_tcp_get_available_send_buffer)
#define nw_tcp_options_set_no_delay (*p_nw_tcp_options_set_no_delay)
#define nw_tls_copy_sec_protocol_metadata (*p_nw_tls_copy_sec_protocol_metadata)
#define nw_tls_copy_sec_protocol_options (*p_nw_tls_copy_sec_protocol_options)
#define nw_tls_create_options (*p_nw_tls_create_options)
#define SecCertificateCopyKey (*p_SecCertificateCopyKey)
#define SecCertificateCreateWithData (*p_SecCertificateCreateWithData)
#define SecIdentityCreate (*p_SecIdentityCreate)
#define SecKeyCopyExternalRepresentation (*p_SecKeyCopyExternalRepresentation)
#define SecKeyCopyPublicKey (*p_SecKeyCopyPublicKey)
#define SecKeyCreateWithData (*p_SecKeyCreateWithData)
#define SecPolicyCreateSSL (*p_SecPolicyCreateSSL)
#define SecTrustEvaluateWithError (*p_SecTrustEvaluateWithError)
#define SecTrustSetAnchorCertificates (*p_SecTrustSetAnchorCertificates)
#define SecTrustSetAnchorCertificatesOnly (*p_SecTrustSetAnchorCertificatesOnly)
#define SecTrustSetPolicies (*p_SecTrustSetPolicies)
#define kSecAttrKeyClass (*p_kSecAttrKeyClass)
#define kSecAttrKeyClassPrivate (*p_kSecAttrKeyClassPrivate)
#define kSecAttrKeyType (*p_kSecAttrKeyType)
#define kSecAttrKeyTypeECSECPrimeRandom (*p_kSecAttrKeyTypeECSECPrimeRandom)
#define kSecAttrKeyTypeRSA (*p_kSecAttrKeyTypeRSA)
#define sec_identity_create (*p_sec_identity_create)
#define sec_identity_create_with_certificates (*p_sec_identity_create_with_certificates)
#define sec_protocol_metadata_get_negotiated_protocol (*p_sec_protocol_metadata_get_negotiated_protocol)
#define sec_protocol_metadata_get_negotiated_tls_ciphersuite (*p_sec_protocol_metadata_get_negotiated_tls_ciphersuite)
#define sec_protocol_metadata_get_negotiated_tls_protocol_version (*p_sec_protocol_metadata_get_negotiated_tls_protocol_version)
#define sec_protocol_metadata_get_server_name (*p_sec_protocol_metadata_get_server_name)
#define sec_protocol_options_add_tls_application_protocol (*p_sec_protocol_options_add_tls_application_protocol)
#define sec_protocol_options_set_local_identity (*p_sec_protocol_options_set_local_identity)
#define sec_protocol_options_set_max_tls_protocol_version (*p_sec_protocol_options_set_max_tls_protocol_version)
#define sec_protocol_options_set_min_tls_protocol_version (*p_sec_protocol_options_set_min_tls_protocol_version)
#define sec_protocol_options_set_tls_server_name (*p_sec_protocol_options_set_tls_server_name)
#define sec_protocol_options_set_verify_block (*p_sec_protocol_options_set_verify_block)
#define sec_release (*p_sec_release)
#define sec_trust_copy_ref (*p_sec_trust_copy_ref)
#define CFArrayAppendValue (*p_CFArrayAppendValue)
#define CFArrayCreateMutable (*p_CFArrayCreateMutable)
#define CFArrayGetCount (*p_CFArrayGetCount)
#define CFArrayGetValueAtIndex (*p_CFArrayGetValueAtIndex)
#define CFDataCreate (*p_CFDataCreate)
#define CFDictionaryCreate (*p_CFDictionaryCreate)
#define CFEqual (*p_CFEqual)
#define CFErrorCopyDescription (*p_CFErrorCopyDescription)
#define CFErrorGetCode (*p_CFErrorGetCode)
#define CFRelease (*p_CFRelease)
#define CFStringCreateWithCString (*p_CFStringCreateWithCString)
#define CFStringGetCString (*p_CFStringGetCString)
#define kCFTypeArrayCallBacks (*p_kCFTypeArrayCallBacks)
#define kCFTypeDictionaryKeyCallBacks (*p_kCFTypeDictionaryKeyCallBacks)
#define kCFTypeDictionaryValueCallBacks (*p_kCFTypeDictionaryValueCallBacks)
#else
int32_t pion_tls_test_fail_load(const char *sym) {
  (void)sym;
  return -1;
}

static int fw_ready(char *err_buf, int32_t err_cap) {
  (void)err_buf;
  (void)err_cap;
  return 1;
}
#endif

static pthread_once_t g_sigpipe_once = PTHREAD_ONCE_INIT;

static void ignore_sigpipe(void) {
  signal(SIGPIPE, SIG_IGN);
}

static void set_err(char *buf, int32_t cap, const char *fmt, ...) {
  if (!buf || cap <= 0) {
    return;
  }
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(buf, (size_t)cap, fmt, ap);
  va_end(ap);
  buf[cap - 1] = '\0';
}

static int32_t copy_cstr(const char *src, char *buf, int32_t cap) {
  if (!buf || cap <= 0) {
    return 0;
  }
  if (!src) {
    buf[0] = '\0';
    return 0;
  }
  size_t len = strlen(src);
  if (len >= (size_t)cap) {
    len = (size_t)cap - 1;
  }
  memcpy(buf, src, len);
  buf[len] = '\0';
  return (int32_t)len;
}

static void cf_error_to_cstr(CFErrorRef err, char *buf, size_t cap) {
  if (!buf || cap == 0) {
    return;
  }
  buf[0] = '\0';
  if (!err) {
    return;
  }
  CFStringRef desc = CFErrorCopyDescription(err);
  if (desc) {
    if (!CFStringGetCString(desc, buf, (CFIndex)cap, kCFStringEncodingUTF8)) {
      snprintf(buf, cap, "OSStatus %ld", (long)CFErrorGetCode(err));
    }
    CFRelease(desc);
  } else {
    snprintf(buf, cap, "OSStatus %ld", (long)CFErrorGetCode(err));
  }
}

static int is_ip_literal(const char *host) {
  if (!host || !host[0]) {
    return 0;
  }
  struct in_addr a4;
  if (inet_pton(AF_INET, host, &a4) == 1) {
    return 1;
  }
  struct in6_addr a6;
  if (inet_pton(AF_INET6, host, &a6) == 1) {
    return 1;
  }
  return 0;
}

const char *pion_tls_version(void) {
  return "Apple Network.framework (TLS 1.2/1.3)";
}

/* ------------------------------------------------------------------------- */
/* Minimal PEM + Base64 + ASN.1 DER helpers (zero external deps, pure RAM)   */
/* ------------------------------------------------------------------------- */

static uint8_t *read_entire_file(const char *path, size_t *out_len, char *err_buf, size_t err_cap) {
  FILE *f = fopen(path, "rb");
  if (!f) {
    snprintf(err_buf, err_cap, "%s", strerror(errno));
    return NULL;
  }
  if (fseek(f, 0, SEEK_END) != 0) {
    snprintf(err_buf, err_cap, "%s", strerror(errno));
    fclose(f);
    return NULL;
  }
  long sz = ftell(f);
  if (sz < 0) {
    snprintf(err_buf, err_cap, "%s", strerror(errno));
    fclose(f);
    return NULL;
  }
  if (fseek(f, 0, SEEK_SET) != 0) {
    snprintf(err_buf, err_cap, "%s", strerror(errno));
    fclose(f);
    return NULL;
  }
  uint8_t *buf = (uint8_t *)malloc((size_t)sz + 1);
  if (!buf) {
    snprintf(err_buf, err_cap, "out of memory");
    fclose(f);
    return NULL;
  }
  size_t rd = (sz > 0) ? fread(buf, 1, (size_t)sz, f) : 0;
  fclose(f);
  buf[rd] = '\0';
  if (out_len) {
    *out_len = rd;
  }
  return buf;
}

static int b64_val(int c) {
  if (c >= 'A' && c <= 'Z') return c - 'A';
  if (c >= 'a' && c <= 'z') return c - 'a' + 26;
  if (c >= '0' && c <= '9') return c - '0' + 52;
  if (c == '+') return 62;
  if (c == '/') return 63;
  return -1;
}

static uint8_t *b64_decode(const char *src, size_t src_len, size_t *out_len) {
  uint8_t *out = (uint8_t *)malloc((src_len * 3) / 4 + 4);
  if (!out) {
    return NULL;
  }
  size_t n = 0;
  uint32_t acc = 0;
  int bits = 0;
  for (size_t i = 0; i < src_len; i++) {
    unsigned char ch = (unsigned char)src[i];
    if (ch == ' ' || ch == '\t' || ch == '\r' || ch == '\n') {
      continue;
    }
    if (ch == '=') {
      break;
    }
    int v = b64_val((int)ch);
    if (v < 0) {
      free(out);
      return NULL;
    }
    acc = (acc << 6) | (uint32_t)v;
    bits += 6;
    if (bits >= 8) {
      bits -= 8;
      out[n++] = (uint8_t)((acc >> bits) & 0xFF);
    }
  }
  *out_len = n;
  return out;
}

static int pem_find_next(
    const char *text,
    size_t text_len,
    size_t *cursor,
    char *label_out,
    size_t label_cap,
    uint8_t **der_out,
    size_t *der_len_out) {
  const char *p = text + *cursor;
  const char *end = text + text_len;
  const char *hdr_prefix = "-----BEGIN ";
  size_t hdr_prefix_len = strlen(hdr_prefix);

  while (p < end) {
    const char *b = strstr(p, hdr_prefix);
    if (!b || b >= end) {
      return 0;
    }
    const char *label_start = b + hdr_prefix_len;
    const char *hdr_end = strstr(label_start, "-----");
    if (!hdr_end || hdr_end >= end) {
      return 0;
    }
    size_t label_len = (size_t)(hdr_end - label_start);
    if (label_len == 0 || label_len >= label_cap) {
      p = hdr_end + 5;
      continue;
    }
    memcpy(label_out, label_start, label_len);
    label_out[label_len] = '\0';

    char footer[128];
    snprintf(footer, sizeof(footer), "-----END %s-----", label_out);
    const char *body_start = hdr_end + 5;
    const char *ftr = strstr(body_start, footer);
    if (!ftr || ftr >= end) {
      return 0;
    }
    size_t der_len = 0;
    uint8_t *der = b64_decode(body_start, (size_t)(ftr - body_start), &der_len);
    *cursor = (size_t)((ftr + strlen(footer)) - text);
    if (!der || der_len == 0) {
      free(der);
      return -1;
    }
    *der_out = der;
    *der_len_out = der_len;
    return 1;
  }
  return 0;
}

static CFMutableArrayRef load_pem_certificates(
    const char *path,
    char *err_buf,
    size_t err_cap) {
  size_t file_len = 0;
  char f_err[256] = {0};
  uint8_t *raw = read_entire_file(path, &file_len, f_err, sizeof(f_err));
  if (!raw) {
    snprintf(err_buf, err_cap, "%s", f_err);
    return NULL;
  }
  CFMutableArrayRef arr = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
  size_t cursor = 0;
  char label[64];
  uint8_t *der = NULL;
  size_t der_len = 0;
  while (1) {
    int r = pem_find_next((const char *)raw, file_len, &cursor, label, sizeof(label), &der, &der_len);
    if (r == 0) {
      break;
    }
    if (r < 0) {
      free(raw);
      CFRelease(arr);
      snprintf(err_buf, err_cap, "invalid base64 in PEM certificate");
      return NULL;
    }
    if (strcmp(label, "CERTIFICATE") == 0 || strcmp(label, "X509 CERTIFICATE") == 0) {
      CFDataRef data = CFDataCreate(NULL, der, (CFIndex)der_len);
      SecCertificateRef cert = data ? SecCertificateCreateWithData(NULL, data) : NULL;
      if (data) {
        CFRelease(data);
      }
      if (!cert) {
        free(der);
        free(raw);
        CFRelease(arr);
        snprintf(err_buf, err_cap, "SecCertificateCreateWithData rejected DER certificate");
        return NULL;
      }
      CFArrayAppendValue(arr, cert);
      CFRelease(cert);
    }
    free(der);
  }
  free(raw);
  if (CFArrayGetCount(arr) == 0) {
    CFRelease(arr);
    snprintf(err_buf, err_cap, "no PEM CERTIFICATE block found");
    return NULL;
  }
  return arr;
}

#if !TARGET_OS_IPHONE
static int der_read_tlv(
    const uint8_t *buf,
    size_t len,
    size_t *off,
    uint8_t *tag_out,
    const uint8_t **val_out,
    size_t *val_len_out) {
  if (*off >= len) {
    return 0;
  }
  uint8_t tag = buf[(*off)++];
  if (*off >= len) {
    return 0;
  }
  uint8_t l0 = buf[(*off)++];
  size_t vlen = 0;
  if ((l0 & 0x80) == 0) {
    vlen = l0;
  } else {
    int nbytes = l0 & 0x7F;
    if (nbytes == 0 || nbytes > 4 || *off + (size_t)nbytes > len) {
      return 0;
    }
    for (int i = 0; i < nbytes; i++) {
      vlen = (vlen << 8) | buf[(*off)++];
    }
  }
  if (*off + vlen > len) {
    return 0;
  }
  *tag_out = tag;
  *val_out = buf + *off;
  *val_len_out = vlen;
  *off += vlen;
  return 1;
}

/* Convert SEC1 ECPrivateKey DER to Apple SecKeyCreateWithData X9.63 (04||X||Y||d). */
static uint8_t *sec1_ec_to_x963(const uint8_t *der, size_t der_len, size_t *out_len) {
  size_t off = 0;
  uint8_t tag = 0;
  const uint8_t *seq = NULL;
  size_t seq_len = 0;
  if (!der_read_tlv(der, der_len, &off, &tag, &seq, &seq_len) || tag != 0x30) {
    return NULL;
  }
  size_t soff = 0;
  const uint8_t *v = NULL;
  size_t vlen = 0;
  /* version INTEGER */
  if (!der_read_tlv(seq, seq_len, &soff, &tag, &v, &vlen) || tag != 0x02) {
    return NULL;
  }
  /* privateKey OCTET STRING */
  const uint8_t *priv = NULL;
  size_t priv_len = 0;
  if (!der_read_tlv(seq, seq_len, &soff, &tag, &priv, &priv_len) || tag != 0x04) {
    return NULL;
  }
  /* Look for [1] EXPLICIT BIT STRING publicKey */
  const uint8_t *pub = NULL;
  size_t pub_len = 0;
  while (soff < seq_len) {
    if (!der_read_tlv(seq, seq_len, &soff, &tag, &v, &vlen)) {
      break;
    }
    if (tag == 0xA1) {
      size_t boff = 0;
      uint8_t btag = 0;
      const uint8_t *bval = NULL;
      size_t blen = 0;
      if (der_read_tlv(v, vlen, &boff, &btag, &bval, &blen) && btag == 0x03 && blen > 2 && bval[0] == 0x00) {
        pub = bval + 1;
        pub_len = blen - 1;
      }
    }
  }
  if (!pub || pub_len < 3 || pub[0] != 0x04 || ((pub_len - 1) % 2) != 0) {
    return NULL;
  }
  size_t coord_len = (pub_len - 1) / 2;
  /* Strip optional leading zero on d if longer than coord_len */
  while (priv_len > coord_len && priv[0] == 0x00) {
    priv++;
    priv_len--;
  }
  if (priv_len > coord_len) {
    return NULL;
  }
  uint8_t *x963 = (uint8_t *)calloc(1, pub_len + coord_len);
  if (!x963) {
    return NULL;
  }
  memcpy(x963, pub, pub_len);
  memcpy(x963 + pub_len + (coord_len - priv_len), priv, priv_len);
  *out_len = pub_len + coord_len;
  return x963;
}

static SecKeyRef create_seckey_from_bytes(
    const uint8_t *bytes,
    size_t len,
    CFStringRef key_type,
    char *err_buf,
    size_t err_cap) {
  CFDataRef data = CFDataCreate(NULL, bytes, (CFIndex)len);
  if (!data) {
    snprintf(err_buf, err_cap, "out of memory");
    return NULL;
  }
  const void *keys[2] = { kSecAttrKeyType, kSecAttrKeyClass };
  const void *vals[2] = { key_type, kSecAttrKeyClassPrivate };
  CFDictionaryRef attrs = CFDictionaryCreate(
      NULL, keys, vals, 2, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
  CFErrorRef cf_err = NULL;
  SecKeyRef key = SecKeyCreateWithData(data, attrs, &cf_err);
  CFRelease(attrs);
  CFRelease(data);
  if (!key) {
    cf_error_to_cstr(cf_err, err_buf, err_cap);
    if (cf_err) {
      CFRelease(cf_err);
    }
  }
  return key;
}

static SecKeyRef load_pem_private_key(const char *path, char *err_buf, size_t err_cap) {
  size_t file_len = 0;
  char f_err[256] = {0};
  uint8_t *raw = read_entire_file(path, &file_len, f_err, sizeof(f_err));
  if (!raw) {
    snprintf(err_buf, err_cap, "%s", f_err);
    return NULL;
  }
  size_t cursor = 0;
  char label[64];
  uint8_t *der = NULL;
  size_t der_len = 0;
  SecKeyRef key = NULL;
  int found_key_block = 0;

  while (1) {
    int r = pem_find_next((const char *)raw, file_len, &cursor, label, sizeof(label), &der, &der_len);
    if (r == 0) {
      break;
    }
    if (r < 0) {
      free(raw);
      snprintf(err_buf, err_cap, "invalid base64 in PEM private key");
      return NULL;
    }
    if (strcmp(label, "RSA PRIVATE KEY") == 0) {
      found_key_block = 1;
      key = create_seckey_from_bytes(der, der_len, kSecAttrKeyTypeRSA, err_buf, err_cap);
      free(der);
      break;
    }
    if (strcmp(label, "EC PRIVATE KEY") == 0) {
      found_key_block = 1;
      size_t xlen = 0;
      uint8_t *x963 = sec1_ec_to_x963(der, der_len, &xlen);
      free(der);
      if (!x963) {
        snprintf(err_buf, err_cap, "failed to decode SEC1 EC private key");
        break;
      }
      key = create_seckey_from_bytes(x963, xlen, kSecAttrKeyTypeECSECPrimeRandom, err_buf, err_cap);
      free(x963);
      break;
    }
    if (strcmp(label, "PRIVATE KEY") == 0) {
      found_key_block = 1;
      /* PKCS#8 PrivateKeyInfo ::= SEQUENCE { version INTEGER, alg SEQUENCE { OID, ... }, key OCTET STRING } */
      size_t off = 0;
      uint8_t tag = 0;
      const uint8_t *seq = NULL, *v = NULL, *alg = NULL, *inner = NULL;
      size_t seq_len = 0, vlen = 0, alg_len = 0, inner_len = 0;
      if (der_read_tlv(der, der_len, &off, &tag, &seq, &seq_len) && tag == 0x30) {
        size_t soff = 0;
        if (der_read_tlv(seq, seq_len, &soff, &tag, &v, &vlen) && tag == 0x02 &&
            der_read_tlv(seq, seq_len, &soff, &tag, &alg, &alg_len) && tag == 0x30 &&
            der_read_tlv(seq, seq_len, &soff, &tag, &inner, &inner_len) && tag == 0x04) {
          size_t aoff = 0;
          uint8_t otag = 0;
          const uint8_t *oid = NULL;
          size_t oid_len = 0;
          /* OID 1.2.840.113549.1.1.1 (rsaEncryption) */
          static const uint8_t kPionOidRsa[9] = { 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01 };
          /* OID 1.2.840.10045.2.1 (id-ecPublicKey) */
          static const uint8_t kPionOidEc[7] = { 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01 };
          if (der_read_tlv(alg, alg_len, &aoff, &otag, &oid, &oid_len) && otag == 0x06) {
            if (oid_len == sizeof(kPionOidRsa) && memcmp(oid, kPionOidRsa, sizeof(kPionOidRsa)) == 0) {
              key = create_seckey_from_bytes(inner, inner_len, kSecAttrKeyTypeRSA, err_buf, err_cap);
            } else if (oid_len == sizeof(kPionOidEc) && memcmp(oid, kPionOidEc, sizeof(kPionOidEc)) == 0) {
              size_t xlen = 0;
              uint8_t *x963 = sec1_ec_to_x963(inner, inner_len, &xlen);
              if (x963) {
                key = create_seckey_from_bytes(x963, xlen, kSecAttrKeyTypeECSECPrimeRandom, err_buf, err_cap);
                free(x963);
              } else {
                snprintf(err_buf, err_cap, "failed to decode PKCS#8 EC private key");
              }
            } else {
              snprintf(err_buf, err_cap, "unsupported PKCS#8 key algorithm");
            }
          } else {
            snprintf(err_buf, err_cap, "invalid PKCS#8 AlgorithmIdentifier");
          }
        } else {
          snprintf(err_buf, err_cap, "invalid PKCS#8 PrivateKeyInfo structure");
        }
      } else {
        snprintf(err_buf, err_cap, "invalid PKCS#8 DER");
      }
      free(der);
      break;
    }
    free(der);
  }
  free(raw);
  if (!found_key_block) {
    snprintf(err_buf, err_cap, "no PEM PRIVATE KEY block found");
  }
  return key;
}

static int cert_matches_private_key(SecCertificateRef cert, SecKeyRef priv_key) {
  SecKeyRef cert_pub = SecCertificateCopyKey(cert);
  SecKeyRef priv_pub = SecKeyCopyPublicKey(priv_key);
  if (!cert_pub || !priv_pub) {
    if (cert_pub) CFRelease(cert_pub);
    if (priv_pub) CFRelease(priv_pub);
    return 0;
  }
  CFDataRef d1 = SecKeyCopyExternalRepresentation(cert_pub, NULL);
  CFDataRef d2 = SecKeyCopyExternalRepresentation(priv_pub, NULL);
  int same = (d1 && d2 && CFEqual(d1, d2)) ? 1 : 0;
  if (d1) CFRelease(d1);
  if (d2) CFRelease(d2);
  CFRelease(cert_pub);
  CFRelease(priv_pub);
  return same;
}
#endif

/* ------------------------------------------------------------------------- */
/* Cipher suite & protocol metadata helpers                                  */
/* ------------------------------------------------------------------------- */

static const char *ciphersuite_name(tls_ciphersuite_t cs, char *fallback, size_t cap) {
  switch ((uint16_t)cs) {
    case 0x1301: return "TLS_AES_128_GCM_SHA256";
    case 0x1302: return "TLS_AES_256_GCM_SHA384";
    case 0x1303: return "TLS_CHACHA20_POLY1305_SHA256";
    case 0xC02F: return "ECDHE-RSA-AES128-GCM-SHA256";
    case 0xC030: return "ECDHE-RSA-AES256-GCM-SHA384";
    case 0xC02B: return "ECDHE-ECDSA-AES128-GCM-SHA256";
    case 0xC02C: return "ECDHE-ECDSA-AES256-GCM-SHA384";
    case 0xCCA8: return "ECDHE-RSA-CHACHA20-POLY1305";
    case 0xCCA9: return "ECDHE-ECDSA-CHACHA20-POLY1305";
    case 0x009C: return "AES128-GCM-SHA256";
    case 0x009D: return "AES256-GCM-SHA384";
    default:
      snprintf(fallback, cap, "TLS_CIPHER_0x%04x", (unsigned int)(uint16_t)cs);
      return fallback;
  }
}

/* ------------------------------------------------------------------------- */
/* Connection & local TCP relay (for pion_tls_wrap_fd)                       */
/* ------------------------------------------------------------------------- */

typedef struct {
  int listen_fd;
  int user_fd;
  int wake_r;
  int wake_w;
  /* Atomic (__atomic_*), set by the owner: 0 while the connection is open, then
   * when the relay must have ended (monotonic us). Until then it sends on what
   * Network.framework had written. */
  int64_t stop_at;
  /* Atomic: the thread ended; on a sound close the peer has everything. */
  int ended;
  /* Atomic: the stream is cut short, so the peer must see a reset, not an end. */
  int cut;
  /* Set (release) once the handshake succeeded and the caller's socket
   * belongs to the TLS connection. Before that the relay never shuts the
   * caller's socket down: a failed handshake hands it back untouched. */
  int established;
  /* Atomic: bytes the caller's socket has taken from the relay. */
  uint64_t sent;
  /* Atomic, set by the relay: errno of a failed send to the peer, and of a
   * failed receive from it. What was received before is still delivered. */
  int out_err;
  int in_err;
  /* Set before in_err: whether an alert ended what was received (RelayRecs). */
  int in_alert;
  /* Leaf lock (lock order: c->mu -> r->shut_mu -> g_diag_mu) serializing
   * receive state and deferred SHUT_WR; relay_thread_main never takes c->mu. */
  pthread_mutex_t shut_mu;
  uint64_t rx_bytes, rx_seq;
  int rx_waiting, rx_done, hs_ready, shut_pending;
  /* The caller's file status flags, restored when the handshake fails: the
   * relay runs both sockets with O_NONBLOCK (send(2) with MSG_DONTWAIT can
   * still block on Darwin; see relay_send_some). */
  int user_fl;
  pthread_t thread;
  int started;
} FdRelay;

static void relay_wake(FdRelay *r) {
  if (r->wake_w < 0) return;
  uint8_t b = 1;
  while (write(r->wake_w, &b, 1) < 0) {
    if (errno == EINTR) continue;
    break; /* EAGAIN: wakeup byte already queued */
  }
}

/* Reports in a row that must say that an idle TCP sent nothing (mac_tcp_idle). */
#define PION_MAC_IDLE_REPORTS 3
/* Plain text in one record, at most. */
#define PION_TLS_RECORD_MAX 16384
/* TLS 1.2 CBC: the least a record adds (3DES-SHA: IV 8, MAC 20, padding 1). */
#define PION_TLS_CBC_MIN_OVERHEAD 29

typedef struct PionMacAsk {
  int refs; /* atomic: the connection and the report's callback */
  dispatch_semaphore_t done;
  uint64_t sent;
} PionMacAsk;

typedef struct PionMacConn {
  nw_connection_t conn;
  dispatch_queue_t queue;
  pthread_mutex_t mu;
  pthread_cond_t cv;
  int hs_done;
  int hs_stop;                 /* its listener was closed during the handshake */
  struct PionMacConn *hs_next; /* in the listener's list of handshakes */
  int hs_ok;
  int cancelled;
  int eof;
  int verify_failed;
  char verify_err[256];
  char hs_err[256];
  char protocol[32];
  char cipher[64];
  char peer_sni[256];
  char alpn[256];
  int32_t last_io_kind;
  int32_t last_io_code;
  int32_t read_timeout_ms;
  int32_t write_timeout_ms;
  uint8_t *rx_buf;
  size_t rx_off;
  size_t rx_len;
  size_t rx_cap;
  int rx_pending;
  int rx_err;
  int32_t rx_io_kind;
  int32_t rx_io_code;
  int wake_pending;
  int64_t wake_token;
  char rx_err_msg[256];
  int tx_inflight;
  int tx_wrote;
  int tx_failed;
  int closing;
  int tx_rec_overhead;
  uint64_t tx_plain_bytes;
  uint64_t tx_recs; /* records TLS makes of what was written */
  uint64_t tx_base_recs;
  uint64_t tx_base_cipher;
  uint64_t tx_base_done;
  uint64_t tx_base_room;
  /* Without a relay (mac_tcp_idle): the report not answered yet, how many in a
   * row said that nothing was sent, and what TLS had passed on by then. */
  struct PionMacAsk *tcp_ask;
  int tcp_idle;
  uint64_t tcp_idle_at;
  struct PionMacFrState *fr;
  int has_relay;
  int owns_user_fd;
  FdRelay *relay;
  char *host_copy;
  char *ca_copy;
  char *alpn_csv_copy;
  struct {
    int phase; /* MAC_CLOSE_* */
    int sound; /* what was written may still arrive */
    int fin;   /* the end of the stream is written, too */
    int cut;   /* given up: the peer gets a reset */
    int over;  /* no room for it: to be given up */
    uint64_t mark;   /* what had gone out ... */
    int64_t mark_at; /* ... and since when (monotonic us) */
    struct PionMacFlow *flow; /* without a relay: what TCP sends meanwhile */
    uint64_t flow_mark;
    int64_t flow_at;
#ifdef PION_TLS_TEST
    int64_t busy_at;
#endif
    struct PionMacConn *next;
  } close;
} PionMacConn;

static void mac_set_io_error(nw_error_t error, int32_t *out_kind, int32_t *out_code) {
  nw_error_domain_t domain = nw_error_get_error_domain(error);
  int32_t code = nw_error_get_error_code(error);
  int32_t kind = 0;
  if (domain == nw_error_domain_posix) {
    kind = pion_ioerr_kind_from_errno(code);
  } else if (domain == nw_error_domain_tls) {
    if (code == errSSLClosedNoNotify) {
      kind = PION_IOERR_UNEXPECTED_EOF;
      code = 0;
    } else if (code == errSSLClosedAbort) {
      kind = PION_IOERR_CONNECTION_RESET;
    }
  }
  *out_kind = kind;
  *out_code = kind > 0 ? code : 0;
}

static int64_t mac_now_us(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000000LL + (int64_t)(ts.tv_nsec / 1000L);
}

static int64_t mac_now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

static int mac_cond_wait_us(pthread_cond_t *cv, pthread_mutex_t *mu, int64_t rem_us) {
  if (rem_us <= 0) {
    return ETIMEDOUT;
  }
  struct timespec rel;
  rel.tv_sec = (time_t)(rem_us / 1000000LL);
  rel.tv_nsec = (long)((rem_us % 1000000LL) * 1000LL);
  return pthread_cond_timedwait_relative_np(cv, mu, &rel);
}

static int mac_cond_wait_ms(pthread_cond_t *cv, pthread_mutex_t *mu, int64_t rem_ms) {
  if (rem_ms <= 0) {
    return ETIMEDOUT;
  }
  struct timespec rel;
  rel.tv_sec = (time_t)(rem_ms / 1000LL);
  rel.tv_nsec = (long)((rem_ms % 1000LL) * 1000000LL);
  return pthread_cond_timedwait_relative_np(cv, mu, &rel);
}

static int validate_alpn_csv(const char *csv, char *err_buf, int32_t err_cap) {
  if (!csv || !csv[0]) {
    return 0;
  }
  size_t total = 0;
  const char *p = csv;
  while (*p) {
    const char *comma = strchr(p, ',');
    size_t len = comma ? (size_t)(comma - p) : strlen(p);
    if (len == 0 || len > 255) {
      set_err(err_buf, err_cap, "invalid ALPN protocol entry (must be 1..255 bytes)");
      return -1;
    }
    for (size_t i = 0; i < len; i++) {
      if ((unsigned char)p[i] > 0x7f) {
        set_err(err_buf, err_cap, "invalid ALPN protocol entry (must be ASCII)");
        return -1;
      }
    }
    total += 1 + len;
    if (total > 65535) {
      set_err(err_buf, err_cap, "invalid ALPN protocol list (total wire length exceeds 65535 bytes)");
      return -1;
    }
    if (!comma) {
      break;
    }
    p = comma + 1;
    if (!*p) {
      set_err(err_buf, err_cap, "invalid ALPN protocol list: trailing comma");
      return -1;
    }
  }
  return 0;
}

static void add_alpn_csv(sec_protocol_options_t sec_opts, const char *csv) {
  if (!csv || !csv[0]) {
    return;
  }
  const char *p = csv;
  while (*p) {
    const char *comma = strchr(p, ',');
    size_t len = comma ? (size_t)(comma - p) : strlen(p);
    if (len > 0 && len <= 255) {
      char tok[256];
      memcpy(tok, p, len);
      tok[len] = '\0';
      sec_protocol_options_add_tls_application_protocol(sec_opts, tok);
    }
    if (!comma) {
      break;
    }
    p = comma + 1;
  }
}

static int mac_rx_append_locked(PionMacConn *c, const uint8_t *data, size_t len) {
  if (len == 0) {
    return 1;
  }
  size_t unread = c->rx_len - c->rx_off;
  if (c->rx_off > 0) {
    if (unread > 0) {
      memmove(c->rx_buf, c->rx_buf + c->rx_off, unread);
    }
    c->rx_off = 0;
    c->rx_len = unread;
  }
  if (c->rx_len + len > c->rx_cap) {
    size_t ncap = c->rx_cap ? c->rx_cap * 2 : 32768;
    while (ncap < c->rx_len + len) {
      ncap *= 2;
    }
    uint8_t *p = (uint8_t *)realloc(c->rx_buf, ncap);
    if (!p) {
      return 0;
    }
    c->rx_buf = p;
    c->rx_cap = ncap;
  }
  memcpy(c->rx_buf + c->rx_len, data, len);
  c->rx_len += len;
  return 1;
}

/* How long the relay may still wait, for poll: -1 without a limit, 0 not at all. */
static int relay_wait_ms(FdRelay *r) {
  int64_t at = __atomic_load_n(&r->stop_at, __ATOMIC_ACQUIRE);
  if (at == 0) {
    return -1;
  }
  int64_t rem = at - mac_now_us();
  return rem <= 0 ? 0 : rem < 1000000000LL ? (int)((rem + 999) / 1000) : 1000000;
}

/* Sends what `to` takes now of buf[*off..len]; the relay's poll waits to send
 * the rest, together with the other direction and the wake pipe. So a peer that
 * stops reading holds neither the other direction nor the wrap that waits for
 * the relay beyond the handshake deadline. 0 going on, -1 the socket failed.
 *
 * Why O_NONBLOCK and not send(..., MSG_DONTWAIT): on macOS 27.0.1 (Darwin
 * 27.0.0, ARM64) a minimal C probe -- a blocking loopback TCP socket whose
 * peer never reads, sent to in a loop with MSG_DONTWAIT and a poll for
 * POLLOUT on EAGAIN -- blocked inside sendto once the send buffer was nearly
 * full (killed after 20 s), while the same loop on an O_NONBLOCK socket got
 * EAGAIN at once. Here that showed as a wrap past its deadline (5.1 s for a
 * 500 ms handshake, or hung for over a minute). Do not go back to MSG_DONTWAIT. */
static int relay_send_some(int to, const uint8_t *buf, size_t *off, size_t len) {
  while (*off < len) {
    ssize_t w = send(to, buf + *off, len - *off, 0);
    if (w > 0) {
      *off += (size_t)w;
    } else if (w == 0 || errno != EINTR) {
      return w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) ? 0 : -1;
    }
  }
  return 0;
}

/* Bytes sent on `fd` that the peer has not acknowledged, -1 when the connection
 * is gone. */
static int fd_unacked_bytes(int fd) {
  /* After a reset SO_NWRITE keeps its last value, though nothing will be
   * acknowledged any more. */
  struct tcp_connection_info ti;
  socklen_t tl = sizeof(ti);
  if (getsockopt(fd, IPPROTO_TCP, TCP_CONNECTION_INFO, &ti, &tl) == 0 && ti.tcpi_state == 0) {
    return -1;
  }
  int left = 0;
  socklen_t len = sizeof(left);
  return getsockopt(fd, SOL_SOCKET, SO_NWRITE, &left, &len) == 0 ? left : 0;
}

/* How long a close waits at most. On a machine whose processors are all busy the
 * system's answers can take that long though everything has arrived. The e2e
 * program, built with PION_TLS_TEST, can raise it, to tell that from a wait
 * without end. */
#define MAC_CLOSE_LIMIT_DEFAULT_US 500000LL
#ifdef PION_TLS_TEST
static int64_t g_close_limit_us = MAC_CLOSE_LIMIT_DEFAULT_US;
void pion_tls_test_close_limit(int32_t ms) {
  __atomic_store_n(&g_close_limit_us, (int64_t)ms * 1000LL, __ATOMIC_RELAXED);
}
#define MAC_CLOSE_LIMIT_US __atomic_load_n(&g_close_limit_us, __ATOMIC_RELAXED)
#else
#define MAC_CLOSE_LIMIT_US MAC_CLOSE_LIMIT_DEFAULT_US
#endif

/* Ends the sending direction of the caller's socket, then discards what still
 * arrives until the peer has acknowledged everything, or until the relay must
 * have ended: how long a slow peer may take is up to `mac_close_going`.
 * Closing with data unread, or getting some afterwards, resets the connection,
 * and what was not acknowledged is lost. */
static void relay_end_sending(FdRelay *r, uint8_t *sink, size_t cap) {
  struct pollfd p = {r->user_fd, POLLIN, 0};
  int step_ms = 1;
  shutdown(r->user_fd, SHUT_WR);
  while (fd_unacked_bytes(r->user_fd) > 0 && relay_wait_ms(r) != 0) {
    /* Nothing tells of an acknowledgement: look again soon. */
    if (poll(&p, 1, step_ms) > 0) {
      ssize_t n = recv(p.fd, sink, cap, 0);
      if (n == 0 || (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
        p.fd = -1;
      }
    } else if (step_ms < 16) {
      step_ms *= 2;
    }
  }
}

/* The peer's TLS records as the relay passes them on, in pieces of any size.
 * `alert` tells what the last byte so far ends: 1 an alert, 2 a record that in
 * TLS 1.3 has the size of one (2 bytes, a type and a tag), 0 anything else. A
 * reset after the peer's close_notify is no error: everything had arrived. */
typedef struct {
  uint8_t hdr[5];
  int hdr_len;
  uint32_t left;
  int alert;
} RelayRecs;

static void relay_follow_records(RelayRecs *s, const uint8_t *p, size_t n) {
  while (n > 0) {
    s->alert = 0;
    if (s->hdr_len < 5) {
      s->hdr[s->hdr_len++] = *p++;
      n--;
      if (s->hdr_len < 5) {
        continue;
      }
      s->left = (uint32_t)s->hdr[3] << 8 | s->hdr[4];
    } else {
      size_t k = n < s->left ? n : s->left;
      s->left -= (uint32_t)k;
      p += k;
      n -= k;
    }
    if (s->left == 0) {
#ifdef PION_TLS_TEST
      if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED)) {
        uint8_t rtype = s->hdr[0];
        uint32_t rlen = (uint32_t)s->hdr[3] << 8 | s->hdr[4];
        pthread_mutex_lock(&g_diag_mu);
        DiagRec rc = {diag_now_us(), rtype, rlen, g_diag_in_bytes};
        g_diag_recs[g_diag_rec_idx] = rc;
        g_diag_rec_idx = (g_diag_rec_idx + 1) % 16;
        g_diag_rec_total++;
        if ((rtype != 23 || (rlen != 16401 && rlen != 16386)) && g_diag_special_count < 16) {
          g_diag_special_recs[g_diag_special_count++] = rc;
        }
        pthread_mutex_unlock(&g_diag_mu);
      }
#endif
      s->alert = s->hdr[0] == 21 ? 1 : s->hdr[0] == 23 && s->hdr[3] == 0 && s->hdr[4] == 19 ? 2 : 0;
      s->hdr_len = 0;
    }
  }
}

static void relay_shut_now_locked(FdRelay *r, int local_fd, int *shut_pending) {
  shutdown(local_fd, SHUT_WR);
  *shut_pending = 0;
  r->shut_pending = 0;
#ifdef PION_TLS_TEST
  if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED)) {
    pthread_mutex_lock(&g_diag_mu);
    g_diag_shut_pending = 0; g_diag_shut_done = 1; g_diag_shut_ts = diag_now_us();
    pthread_cond_broadcast(&g_diag_cv);
    pthread_mutex_unlock(&g_diag_mu);
  }
#endif
}

static void *relay_thread_main(void *arg) {
  FdRelay *r = (FdRelay *)arg;
  struct pollfd lpfd[2];
  lpfd[0].fd = r->listen_fd;
  lpfd[0].events = POLLIN;
  lpfd[1].fd = r->wake_r;
  lpfd[1].events = POLLIN;

  int local_fd = -1;
  while (relay_wait_ms(r) && local_fd < 0) {
    int pr = poll(lpfd, 2, -1);
    if (pr < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (lpfd[1].revents & POLLIN) {
      break;
    }
    if (lpfd[0].revents & POLLIN) {
      local_fd = accept(r->listen_fd, NULL, NULL);
      break;
    }
  }
  close(r->listen_fd);
  r->listen_fd = -1;
  if (local_fd < 0) {
    __atomic_store_n(&r->ended, 1, __ATOMIC_RELEASE);
    return NULL;
  }
  int lfl = fcntl(local_fd, F_GETFL);
  if (lfl < 0 || fcntl(local_fd, F_SETFL, lfl | O_NONBLOCK) != 0) {
    close(local_fd);
    __atomic_store_n(&r->ended, 1, __ATOMIC_RELEASE);
    return NULL;
  }

  /* Each direction holds what it read until the other socket has taken it, and
   * only that direction stops reading meanwhile: a caller that writes without
   * reading fills `in`, and its own data must still reach the peer. */
  uint8_t out[16384], in[16384];
  size_t out_off = 0, out_len = 0, in_off = 0, in_len = 0;
  int in_open = 1, out_open = 1, shut_pending = 0, shut_had_alert = 0;
  uint64_t shut_wait_seq = 0, shut_last_rx = 0;
  int64_t shut_idle_since = 0;
  RelayRecs recs = {{0}, 0, 0, 0};
  struct pollfd pfds[3];
  int wait_ms;
  while ((wait_ms = relay_wait_ms(r)) != 0) {
    int out_held = out_off < out_len;
    int in_held = in_off < in_len;
    if (shut_pending) {
      int unacked = in_held ? 1 : fd_unacked_bytes(local_fd);
      pthread_mutex_lock(&r->shut_mu);
      if (r->rx_done || wait_ms != -1) {
        relay_shut_now_locked(r, local_fd, &shut_pending);
      } else if (!r->hs_ready) {
#ifdef PION_TLS_TEST
        if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED)) { pthread_mutex_lock(&g_diag_mu); if (g_diag_hs_ready_seen) g_diag_entered_hs_grace = 1; pthread_mutex_unlock(&g_diag_mu); }
#endif
        if (in_held || unacked > 0) {
          shut_idle_since = 0;
          if (!in_held && (wait_ms < 0 || wait_ms > 5)) wait_ms = 5;
        } else {
          int64_t now = mac_now_us();
          if (shut_idle_since == 0) shut_idle_since = now;
          int64_t elapsed = now - shut_idle_since;
          if (elapsed >= 20000LL) {
#ifdef PION_TLS_TEST
            if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED)) { pthread_mutex_lock(&g_diag_mu); g_diag_hs_grace_shut = 1; pthread_mutex_unlock(&g_diag_mu); }
#endif
            relay_shut_now_locked(r, local_fd, &shut_pending);
          } else {
            int rem_ms = (int)((20000LL - elapsed + 999) / 1000);
            if (rem_ms > 5) rem_ms = 5;
            if (wait_ms < 0 || rem_ms < wait_ms) wait_ms = rem_ms;
          }
        }
      } else {
#ifdef PION_TLS_TEST
        if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED)) { pthread_mutex_lock(&g_diag_mu); if (!g_diag_ready_checked) { g_diag_ready_checked = 1; pthread_cond_broadcast(&g_diag_cv); } pthread_mutex_unlock(&g_diag_mu); }
#endif
        if (!in_held && r->rx_waiting && unacked <= 0) {
          uint64_t cur_seq = r->rx_seq, cur_rx = r->rx_bytes;
          int64_t now = mac_now_us();
          if (cur_seq != shut_wait_seq || cur_rx != shut_last_rx || shut_idle_since == 0) {
            shut_wait_seq = cur_seq; shut_last_rx = cur_rx; shut_idle_since = now;
          }
          int64_t limit_us = shut_had_alert ? 200000LL : 30000LL, elapsed = now - shut_idle_since;
          if (elapsed >= limit_us) relay_shut_now_locked(r, local_fd, &shut_pending);
          else {
            int rem_ms = (int)((limit_us - elapsed + 999) / 1000);
            if (rem_ms > 5) rem_ms = 5;
            if (wait_ms < 0 || rem_ms < wait_ms) wait_ms = rem_ms;
          }
        } else {
          shut_wait_seq = r->rx_seq; shut_last_rx = r->rx_bytes; shut_idle_since = 0;
          if (!in_held && r->rx_waiting && (wait_ms < 0 || wait_ms > 5)) wait_ms = 5;
        }
      }
      pthread_mutex_unlock(&r->shut_mu);
    }
    pfds[0].events = (short)((out_held ? 0 : POLLIN) | (in_held ? POLLOUT : 0));
    pfds[1].events = (short)((in_open && !in_held ? POLLIN : 0) | (out_held ? POLLOUT : 0));
    /* Not polled with nothing to wait for: a hang-up is reported regardless. */
    pfds[0].fd = pfds[0].events ? local_fd : -1;
    pfds[1].fd = pfds[1].events ? r->user_fd : -1;
    pfds[2].fd = r->wake_r;
    pfds[2].events = POLLIN;
    pfds[0].revents = pfds[1].revents = pfds[2].revents = 0;

    if (poll(pfds, 3, wait_ms) < 0) {
      if (errno == EINTR) continue;
      break;
    }
    if (pfds[2].revents & POLLIN) {
      uint8_t b[64]; /* `stop_at`, `hs_ready`, `rx_waiting` or `rx_done` has changed */
      for (;;) {
        ssize_t wn = read(r->wake_r, b, sizeof(b));
        if (wn > 0 || (wn < 0 && errno == EINTR)) continue;
        break;
      }
    }
    if (!out_held && pfds[0].revents) {
      ssize_t n = recv(local_fd, out, sizeof(out), 0);
      if (n > 0) {
        out_off = 0;
        out_len = (size_t)n;
      } else if (n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
#ifdef PION_TLS_TEST
        if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED)) {
          pthread_mutex_lock(&g_diag_mu);
          g_diag_local_end_ts = diag_now_us();
          g_diag_local_end_n = (int)n;
          g_diag_local_end_err = n < 0 ? errno : 0;
          g_diag_local_end_in = g_diag_in_bytes;
          g_diag_local_end_sent_local = g_diag_sent_local;
          g_diag_local_end_out = g_diag_out_bytes;
          g_diag_local_end_in_open = in_open;
          g_diag_local_end_out_open = out_open;
          g_diag_local_end_in_held = in_held;
          g_diag_local_end_in_err = __atomic_load_n(&r->in_err, __ATOMIC_ACQUIRE);
          g_diag_local_end_in_alert = r->in_alert;
          g_diag_local_end_est = __atomic_load_n(&r->established, __ATOMIC_ACQUIRE);
          g_diag_local_end_cut = __atomic_load_n(&r->cut, __ATOMIC_ACQUIRE);
          pthread_mutex_unlock(&g_diag_mu);
        }
#endif
        /* Network.framework closed its side. After a failed handshake (it
         * cancels the connection before wrap returns) the socket is still the
         * caller's: leave it as it is. */
        if (out_open && __atomic_load_n(&r->established, __ATOMIC_ACQUIRE) && !__atomic_load_n(&r->cut, __ATOMIC_ACQUIRE)) {
          relay_end_sending(r, in, sizeof(in));
        }
        break;
      }
    }
    if (in_open && !in_held && pfds[1].revents) {
      ssize_t n = recv(r->user_fd, in, sizeof(in), 0);
      if (n > 0) {
#ifdef PION_TLS_TEST
        if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED)) {
          pthread_mutex_lock(&g_diag_mu);
          g_diag_in_bytes += (uint64_t)n;
          pthread_mutex_unlock(&g_diag_mu);
        }
#endif
        relay_follow_records(&recs, in, (size_t)n);
        in_off = 0;
        in_len = (size_t)n;
      } else if (n == 0 || (errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR)) {
#ifdef PION_TLS_TEST
        if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED)) {
          pthread_mutex_lock(&g_diag_mu);
          g_diag_in_end_ts = diag_now_us();
          g_diag_in_end_n = (int)n;
          g_diag_in_end_err = n < 0 ? errno : 0;
          g_diag_in_end_alert = recs.alert;
          g_diag_in_end_hdr_len = recs.hdr_len;
          memcpy(g_diag_in_end_hdr, recs.hdr, 5);
          g_diag_in_end_left = recs.left;
          g_diag_in_end_at = g_diag_in_bytes;
          g_diag_in_end_sent_local = g_diag_sent_local;
          g_diag_in_end_out_open = out_open;
          g_diag_in_end_in_held = in_held;
          g_diag_in_end_out_held = out_held;
          if (n < 0) {
            g_diag_in_alert = recs.alert;
            g_diag_in_err = errno;
          }
          pthread_mutex_unlock(&g_diag_mu);
        }
#endif
        /* The peer sends no more; what the caller writes still goes out.
         * Closing local_fd here would reset it under a pending write, and
         * Network.framework would drop what it has not read yet. It takes the
         * end of local_fd for a clean one, so a reset is told apart first. */
        if (n < 0) {
          r->in_alert = recs.alert;
          __atomic_store_n(&r->in_err, errno, __ATOMIC_RELEASE);
        }
        in_open = 0;
        shut_pending = 1;
        shut_had_alert = (n == 0 && recs.alert != 0);
        shut_idle_since = 0;
        pthread_mutex_lock(&r->shut_mu);
        shut_wait_seq = r->rx_seq; shut_last_rx = r->rx_bytes; r->shut_pending = 1;
        pthread_mutex_unlock(&r->shut_mu);
#ifdef PION_TLS_TEST
        if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED)) {
          pthread_mutex_lock(&g_diag_mu);
          g_diag_shut_pending = 1; g_diag_shut_done = 0;
          pthread_cond_broadcast(&g_diag_cv);
          pthread_mutex_unlock(&g_diag_mu);
        }
#endif
      }
    }
    size_t out_was = out_off;
    int out_bad = out_open && relay_send_some(r->user_fd, out, &out_off, out_len) != 0;
    __atomic_fetch_add(&r->sent, out_off - out_was, __ATOMIC_RELEASE);
#ifdef PION_TLS_TEST
    if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED) && (out_off > out_was || out_bad)) {
      pthread_mutex_lock(&g_diag_mu);
      g_diag_out_bytes += (uint64_t)(out_off - out_was);
      if (out_bad) {
        g_diag_send_user_err = errno;
        g_diag_send_user_err_out = g_diag_out_bytes;
        g_diag_out_err = errno;
      }
      pthread_mutex_unlock(&g_diag_mu);
    }
#endif
    if (out_bad) {
      if (!__atomic_load_n(&r->established, __ATOMIC_ACQUIRE)) {
        break;
      }
      /* The peer takes no more. What it sent before (an early response) is
       * still delivered, so local_fd stays open and the rest is dropped:
       * closing it would make Network.framework drop what it has not read. */
      __atomic_store_n(&r->out_err, errno, __ATOMIC_RELEASE);
      out_open = 0;
    }
    if (!out_open) {
      out_off = out_len;
    }
#ifdef PION_TLS_TEST
    size_t in_was = in_off;
    int in_bad = relay_send_some(local_fd, in, &in_off, in_len) != 0;
    if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED) && (in_off > in_was || in_bad)) {
      pthread_mutex_lock(&g_diag_mu);
      g_diag_sent_local += (uint64_t)(in_off - in_was);
      if (in_bad) {
        g_diag_send_local_err = errno;
        g_diag_send_local_err_in = g_diag_in_bytes;
        g_diag_send_local_err_sent = g_diag_sent_local;
        g_diag_send_local_err_off = in_off;
        g_diag_send_local_err_len = in_len;
      }
      pthread_mutex_unlock(&g_diag_mu);
    }
    if (in_bad) {
#else
    if (relay_send_some(local_fd, in, &in_off, in_len) != 0) {
#endif
      /* Network.framework reads no more; what it wrote before still goes out. */
      in_open = 0;
      in_off = in_len;
    }
  }
  close(local_fd);
#ifdef PION_TLS_TEST
  if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED)) {
    pthread_mutex_lock(&g_diag_mu);
    g_diag_ended = 1;
    g_diag_cut = __atomic_load_n(&r->cut, __ATOMIC_ACQUIRE);
    pthread_cond_broadcast(&g_diag_cv);
    pthread_mutex_unlock(&g_diag_mu);
  }
#endif
  __atomic_store_n(&r->ended, 1, __ATOMIC_RELEASE);
  return NULL;
}

/* Tells the relay when it must have ended (monotonic us; 1: at once). */
static void relay_stop_at(FdRelay *r, int64_t at) {
  __atomic_store_n(&r->stop_at, at, __ATOMIC_RELEASE);
  relay_wake(r);
}

/* Ends the relay at once and closes the caller's socket. */
static void stop_relay(PionMacConn *c) {
  if (!c->has_relay || !c->relay) {
    return;
  }
  FdRelay *r = c->relay;
  relay_stop_at(r, 1);
  if (r->started) {
    pthread_join(r->thread, NULL);
    r->started = 0;
  }
  if (r->listen_fd >= 0) {
    close(r->listen_fd);
    r->listen_fd = -1;
  }
  if (r->wake_r >= 0) {
    close(r->wake_r);
    r->wake_r = -1;
  }
  if (r->wake_w >= 0) {
    close(r->wake_w);
    r->wake_w = -1;
  }
  if (c->owns_user_fd && r->user_fd >= 0) {
    if (__atomic_load_n(&r->cut, __ATOMIC_ACQUIRE)) {
      struct linger lg = {1, 0};
      setsockopt(r->user_fd, SOL_SOCKET, SO_LINGER, &lg, sizeof(lg));
    }
    close(r->user_fd);
    r->user_fd = -1;
  }
  pthread_mutex_destroy(&r->shut_mu);
  free(r);
  c->relay = NULL;
  c->has_relay = 0;
}

typedef struct {
  int ok, tx_rec_overhead;
  char protocol[32], cipher[64], peer_sni[256], alpn[256];
} PionTlsMeta;

static void read_tls_metadata(nw_connection_t conn, PionTlsMeta *m) {
  m->ok = 0; m->tx_rec_overhead = -1;
  nw_protocol_definition_t tls_def = nw_protocol_copy_tls_definition();
  if (!tls_def) return;
  nw_protocol_metadata_t meta = nw_connection_copy_protocol_metadata(conn, tls_def);
  nw_release(tls_def);
  if (!meta) return;
  sec_protocol_metadata_t sec_meta = nw_tls_copy_sec_protocol_metadata(meta);
  nw_release(meta);
  if (!sec_meta) return;
  tls_protocol_version_t ver = sec_protocol_metadata_get_negotiated_tls_protocol_version(sec_meta);
  if (ver == tls_protocol_version_TLSv13) { copy_cstr("TLSv1.3", m->protocol, (int32_t)sizeof(m->protocol)); m->tx_rec_overhead = 17; }
  else if (ver == tls_protocol_version_TLSv12) copy_cstr("TLSv1.2", m->protocol, (int32_t)sizeof(m->protocol));
  else snprintf(m->protocol, sizeof(m->protocol), "TLS(0x%04x)", (unsigned int)ver);
  tls_ciphersuite_t cs = sec_protocol_metadata_get_negotiated_tls_ciphersuite(sec_meta);
  if (ver == tls_protocol_version_TLSv12) {
    uint16_t id = (uint16_t)cs;
    /* 1.3: 1B inner type + 16B tag (no record padding); 1.2 ChaCha20: 16B tag; AES-GCM: 8B explicit nonce + 16B tag. */
    m->tx_rec_overhead = (id == 0xCCA8 || id == 0xCCA9) ? 16 :
        (id == 0xC02F || id == 0xC030 || id == 0xC02B || id == 0xC02C || id == 0x009C || id == 0x009D) ? 24 : -1;
  }
  char fb[64];
  copy_cstr(ciphersuite_name(cs, fb, sizeof(fb)), m->cipher, (int32_t)sizeof(m->cipher));
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
  const char *sni = sec_protocol_metadata_get_server_name(sec_meta);
  const char *alpn = sec_protocol_metadata_get_negotiated_protocol(sec_meta);
#pragma clang diagnostic pop
  copy_cstr(sni ? sni : "", m->peer_sni, (int32_t)sizeof(m->peer_sni));
  copy_cstr(alpn ? alpn : "", m->alpn, (int32_t)sizeof(m->alpn));
  m->ok = 1;
  sec_release(sec_meta);
}

static void mac_start_receive_locked(PionMacConn *c);
static void mac_snapshot_tx_base_locked(PionMacConn *c);
static int64_t mac_undelivered_bytes(PionMacConn *c);
static void mac_ask_release(PionMacAsk *a);
static void mac_detach_framer(PionMacConn *c);
static nw_framer_t mac_fr_take_pass(struct PionMacFrState *fs);
static void mac_fr_pass_input_async(struct PionMacFrState *fs, nw_framer_t fr);
static uint64_t fr_next_lid(void);
struct PionMacTuple;
static struct PionMacFrState *fr_map_add(uint64_t lid, const struct PionMacTuple *t);
static nw_parameters_t mac_tls_params(uint64_t lid, nw_protocol_options_t tls_opts);

/* Frees what is left once the connection and its relay have ended. */
static void free_conn(PionMacConn *c) {
  mac_detach_framer(c);
  if (c->queue) {
    dispatch_release(c->queue);
    c->queue = NULL;
  }
  stop_relay(c);
  free(c->rx_buf);
  free(c->host_copy);
  free(c->ca_copy);
  free(c->alpn_csv_copy);
  pthread_cond_destroy(&c->cv);
  pthread_mutex_destroy(&c->mu);
  free(c);
}

/* ------------------------------------------------------------------------- */
/* Close without losing what was written (clients and servers)               */
/* ------------------------------------------------------------------------- */

/* `tls_close` keeps its caller 500 ms at most. What a slower peer has not taken by
 * then goes out behind the caller's back, from one thread for all such
 * connections; `exit` waits for that thread. A peer that stops taking it is given
 * up and gets a reset, so that a stream cut short never looks complete:
 *
 * - below 16 KB in 60 s;
 * - below 16 KB in 5 s once the process exits.
 *
 * Do not shorten these. They count what the peer's system takes, and that comes in
 * steps: it may hold hundreds of KB that the peer has yet to read, and takes no
 * more until then. A macOS peer that read 16 KB/s all the time took nothing for
 * 24 s, one that read 7.5 KB/s was given up.
 *
 * At most 256 connections wait, each with its unsent data in memory. One more
 * makes the thread give up the one whose peer has taken nothing for longest: the
 * caller never waits for that, or peers that do not read could stop a server. */
enum { MAC_CLOSE_SENDING, MAC_CLOSE_ENDING, MAC_CLOSE_RELAY };
#define MAC_CLOSE_MIN_BYTES 16384ULL
#define MAC_CLOSE_EXIT_US 5000000LL
#ifdef PION_TLS_TEST
static int64_t g_close_stall_us = 60000000LL;
static int g_close_max = 256;
static int g_close_answer_us; /* how late the connection's queue answers */
/* Before any close: how long a peer may take too little before it is given up,
 * how many connections may wait, and how late the system says what TCP sent. */
void pion_tls_test_close_limits(int32_t stall_ms, int32_t max_waiting, int32_t answer_ms) {
  g_close_stall_us = (int64_t)stall_ms * 1000LL;
  g_close_max = max_waiting;
  g_close_answer_us = answer_ms * 1000;
}
#define MAC_CLOSE_STALL_US g_close_stall_us
#define MAC_CLOSE_MAX g_close_max
#else
#define MAC_CLOSE_STALL_US 60000000LL
#define MAC_CLOSE_MAX 256
#endif

static pthread_mutex_t g_close_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_close_cv = PTHREAD_COND_INITIALIZER;
static PionMacConn *g_close_head; /* the thread alone takes entries out */
static int g_close_count;
static int g_close_running;
static pid_t g_close_pid; /* a forked child has the list, not the thread */
static int64_t g_close_exit_at; /* atomic: when `exit` was called, or 0 */

/* What TCP has sent since the first look, for connections without a relay. What
 * is left does not show it: while the send buffer is refilled from above, that
 * number can stand still for 10 s with 260 KB sent. */
typedef struct PionMacFlow {
  int refs;
  uint64_t sent;
  nw_data_transfer_report_t rep;
} PionMacFlow;

static void mac_flow_release(PionMacFlow *f) {
  if (f && __atomic_sub_fetch(&f->refs, 1, __ATOMIC_ACQ_REL) == 0) {
    free(f);
  }
}

static void mac_flow_drop(PionMacConn *c) {
  PionMacFlow *f = c->close.flow;
  c->close.flow = NULL;
  if (f && f->rep) {
    nw_release(f->rep);
    f->rep = NULL;
  }
  mac_flow_release(f);
}

static uint64_t mac_flow_sent(PionMacConn *c, int64_t now) {
  PionMacFlow *f = c->close.flow;
  if (!c->has_relay && c->conn && now - c->close.flow_at >= 1000000LL) {
    c->close.flow_at = now;
    if (!f) {
      f = (PionMacFlow *)calloc(1, sizeof(*f));
      if (!f) {
        return 0;
      }
      f->refs = 1;
      c->close.flow = f;
    }
    /* The next one first, so that nothing falls between the two. */
    nw_data_transfer_report_t last = f->rep;
    f->rep = nw_connection_create_new_data_transfer_report(c->conn);
    if (last) {
      __atomic_add_fetch(&f->refs, 1, __ATOMIC_RELAXED);
      nw_data_transfer_report_collect(last, c->queue, ^(nw_data_transfer_report_t r) {
        uint64_t all = nw_data_transfer_report_get_sent_transport_byte_count(r, NW_ALL_PATHS);
        uint64_t again = nw_data_transfer_report_get_sent_transport_retransmitted_byte_count(r, NW_ALL_PATHS);
        if (all > again) {
          __atomic_add_fetch(&f->sent, all - again, __ATOMIC_RELAXED);
        }
        mac_flow_release(f);
      });
      nw_release(last);
    }
  }
  return f ? __atomic_load_n(&f->sent, __ATOMIC_RELAXED) : 0;
}

/* Whether the peer still takes what was written, fast enough: less is left, or
 * TCP could send more. */
static int mac_close_going(PionMacConn *c, uint64_t left, int64_t now) {
  if (c->close.over) {
    return 0;
  }
  uint64_t gone = UINT64_MAX - left;
  uint64_t flow = mac_flow_sent(c, now);
  if (gone < c->close.mark) {
    /* `left` was too low before, or bytes count twice now: from here on. */
    c->close.mark = gone;
  }
  if (gone - c->close.mark >= MAC_CLOSE_MIN_BYTES || flow - c->close.flow_mark >= MAC_CLOSE_MIN_BYTES) {
    c->close.mark = gone;
    c->close.flow_mark = flow;
    c->close.mark_at = now;
  }
  int64_t exit_at = __atomic_load_n(&g_close_exit_at, __ATOMIC_ACQUIRE);
  if (exit_at != 0 && now - (exit_at > c->close.mark_at ? exit_at : c->close.mark_at) >= MAC_CLOSE_EXIT_US) {
    return 0;
  }
  return now - c->close.mark_at < MAC_CLOSE_STALL_US;
}

/* The end of the stream as a message of its own: a cancel alone drops the
 * `close_notify` when TCP cannot take it at once. */
static void mac_send_end(PionMacConn *c) {
  c->close.fin = 1;
  pthread_mutex_lock(&c->mu);
  c->tx_inflight++;
  pthread_mutex_unlock(&c->mu);
  nw_connection_send(c->conn, NULL, NW_CONNECTION_FINAL_MESSAGE_CONTEXT, true, ^(nw_error_t error) {
    (void)error; /* the peer went first */
    pthread_mutex_lock(&c->mu);
    c->tx_inflight--;
    pthread_cond_broadcast(&c->cv);
    pthread_mutex_unlock(&c->mu);
  });
}

/* Takes a closing connection as far as it goes without waiting; 1 when it has
 * ended and `c` is gone. */
static int mac_close_step(PionMacConn *c, int64_t now) {
  if (c->close.phase == MAC_CLOSE_SENDING) {
    if (c->close.sound) {
      pthread_mutex_lock(&c->mu);
      int up = !c->cancelled && !c->rx_err;
      if (up && !c->rx_pending && !c->eof) {
        mac_start_receive_locked(c);
      }
      int busy = c->tx_inflight != 0;
      pthread_mutex_unlock(&c->mu);
#ifdef PION_TLS_TEST
      int busy_us = g_close_answer_us;
      if (busy_us > 0 && now - c->close.busy_at >= 2LL * busy_us) {
        /* As on a busy machine: the connection's queue answers late. */
        c->close.busy_at = now;
        dispatch_async(c->queue, ^{ usleep((useconds_t)busy_us); });
      }
#endif
      uint64_t left = up ? (uint64_t)mac_undelivered_bytes(c) : 0;
      if (up && left == 0 && !c->close.fin) {
        /* The end has the whole time to itself, however slow the last bytes were. */
        c->close.mark_at = now;
        mac_send_end(c);
        busy = 1;
      }
      left += up && busy;
      if (left != 0 && mac_close_going(c, left, now)) {
        return 0;
      }
      c->close.cut = left != 0;
    }
    if (c->close.cut && c->relay) {
      __atomic_store_n(&c->relay->cut, 1, __ATOMIC_RELEASE);
    }
    if (c->conn) {
      if (c->close.cut) {
        nw_connection_force_cancel(c->conn);
      } else {
        nw_connection_cancel(c->conn);
      }
    }
    c->close.phase = MAC_CLOSE_ENDING;
  }
  if (c->close.phase == MAC_CLOSE_ENDING) {
    if (c->conn) {
      pthread_mutex_lock(&c->mu);
      int ended = c->cancelled && !c->rx_pending && c->tx_inflight == 0;
      pthread_mutex_unlock(&c->mu);
      if (!ended) {
        return 0;
      }
      mac_ask_release(c->tcp_ask);
      c->tcp_ask = NULL;
      mac_flow_drop(c);
      nw_release(c->conn);
      c->conn = NULL;
    }
    if (c->relay) {
      relay_stop_at(c->relay, c->close.sound && !c->close.cut ? INT64_MAX : 1);
    }
    c->close.phase = MAC_CLOSE_RELAY;
  }
  if (c->relay && !__atomic_load_n(&c->relay->ended, __ATOMIC_ACQUIRE)) {
    if (c->close.sound && !c->close.cut && !mac_close_going(c, (uint64_t)mac_undelivered_bytes(c), now)) {
      c->close.cut = 1;
      __atomic_store_n(&c->relay->cut, 1, __ATOMIC_RELEASE);
      relay_stop_at(c->relay, 1);
    }
    return 0;
  }
  free_conn(c);
  return 1;
}

/* Picks the connections to give up while more than MAC_CLOSE_MAX wait. Those from
 * `first` on belong to the thread alone. */
static void mac_close_make_room(PionMacConn *first) {
  int n = 0;
  for (PionMacConn *c = first; c; c = c->close.next) {
    n += !c->close.over && !c->close.cut;
  }
  for (; n > MAC_CLOSE_MAX; n--) {
    PionMacConn *worst = NULL;
    for (PionMacConn *c = first; c; c = c->close.next) {
      if (!c->close.over && !c->close.cut && (!worst || c->close.mark_at < worst->close.mark_at)) {
        worst = c;
      }
    }
    worst->close.over = 1;
  }
}

static void *mac_close_main(void *arg) {
  (void)arg;
  pthread_mutex_lock(&g_close_mu);
  while (g_close_head) {
    PionMacConn *first = g_close_head;
    pthread_mutex_unlock(&g_close_mu);
    mac_close_make_room(first);
    PionMacConn *prev = NULL;
    for (PionMacConn *c = first; c;) {
      PionMacConn *next = c->close.next;
      if (!mac_close_step(c, mac_now_us())) {
        prev = c;
      } else {
        pthread_mutex_lock(&g_close_mu);
        if (!prev && g_close_head != c) {
          /* Others came in front of it meanwhile. */
          for (prev = g_close_head; prev->close.next != c;) {
            prev = prev->close.next;
          }
        }
        if (prev) {
          prev->close.next = next;
        } else {
          g_close_head = next;
        }
        g_close_count--;
        pthread_mutex_unlock(&g_close_mu);
      }
      c = next;
    }
    pthread_mutex_lock(&g_close_mu);
    if (g_close_head) {
      /* A look at one connection takes some 60 us. */
      mac_cond_wait_us(&g_close_cv, &g_close_mu, __atomic_load_n(&g_close_exit_at, __ATOMIC_ACQUIRE) ? 10000LL : 100000LL);
    }
  }
  g_close_running = 0;
  pthread_cond_broadcast(&g_close_cv);
  pthread_mutex_unlock(&g_close_mu);
  return NULL;
}

static void mac_close_at_exit(void) {
  if (g_close_pid != getpid()) {
    return;
  }
  __atomic_store_n(&g_close_exit_at, mac_now_us(), __ATOMIC_RELEASE);
  pthread_mutex_lock(&g_close_mu);
  pthread_cond_broadcast(&g_close_cv);
  while (g_close_running) {
    pthread_cond_wait(&g_close_cv, &g_close_mu);
  }
  pthread_mutex_unlock(&g_close_mu);
}

/* Gives a closing connection to the thread; 0 when there can be none. */
static int mac_close_hand_over(PionMacConn *c) {
  static int registered;
  pthread_t t;
  pthread_mutex_lock(&g_close_mu);
  if (g_close_pid != getpid()) {
    g_close_pid = getpid();
    g_close_head = NULL;
    g_close_count = 0;
    g_close_running = 0;
  }
  if (!registered) {
    registered = atexit(mac_close_at_exit) == 0;
  }
  int ok = registered;
  if (ok && !g_close_running) {
    ok = pthread_create(&t, NULL, mac_close_main, NULL) == 0;
    if (ok) {
      pthread_detach(t);
      g_close_running = 1;
    }
  }
  if (ok) {
    c->close.next = g_close_head;
    g_close_head = c;
    if (++g_close_count > MAC_CLOSE_MAX) {
      pthread_cond_signal(&g_close_cv); /* it makes room at once */
    }
  }
  pthread_mutex_unlock(&g_close_mu);
  return ok;
}

static void destroy_conn(PionMacConn *c) {
  if (!c) {
    return;
  }
  if (c->wake_token != 0) {
    pion_tls_wake_reg_remove(c->wake_token);
    c->wake_token = 0;
  }
  int64_t now = mac_now_us();
  int64_t until = now + MAC_CLOSE_LIMIT_US;
  pthread_mutex_lock(&c->mu);
  c->closing = 1;
  c->close.sound = c->conn && c->hs_ok && c->tx_wrote && !c->tx_failed && !c->cancelled && !c->rx_err &&
                   c->tx_inflight == 0;
  FdRelay *dr = (c->has_relay && c->relay) ? c->relay : NULL;
  int dwake = 0;
  if (dr) {
    pthread_mutex_lock(&dr->shut_mu); dr->rx_done = 1; dwake = dr->shut_pending; pthread_mutex_unlock(&dr->shut_mu);
  }
  pthread_mutex_unlock(&c->mu);
  if (dwake) relay_wake(dr);
  c->close.mark_at = now;
  c->close.flow_at = now;
  int64_t step_us = 200LL;
  int phase = c->close.phase;
  while (!mac_close_step(c, now)) {
    if (now >= until) {
      if (mac_close_hand_over(c)) {
        return;
      }
      c->close.over = 1;
    }
    if (phase != c->close.phase) {
      phase = c->close.phase;
      step_us = 200LL;
    }
    pthread_mutex_lock(&c->mu);
    mac_cond_wait_us(&c->cv, &c->mu, step_us);
    pthread_mutex_unlock(&c->mu);
    step_us = step_us < 1000LL ? step_us * 2LL : 2000LL;
    now = mac_now_us();
  }
}

static void attach_state_handler(PionMacConn *c) {
  nw_connection_set_queue(c->conn, c->queue);
  nw_connection_set_state_changed_handler(c->conn, ^(nw_connection_state_t state, nw_error_t error) {
    nw_framer_t pass_fr = NULL;
    struct PionMacFrState *pass_fs = NULL;
    PionTlsMeta md = {0};
    md.tx_rec_overhead = -1;
    if (state == nw_connection_state_ready) {
      pthread_mutex_lock(&c->mu);
      if (c->relay) {
        pthread_mutex_lock(&c->relay->shut_mu);
        c->relay->hs_ready = 1;
#ifdef PION_TLS_TEST
        if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED)) { pthread_mutex_lock(&g_diag_mu); g_diag_hs_ready_seen = 1; pthread_mutex_unlock(&g_diag_mu); }
#endif
        int wake = c->relay->shut_pending;
        pthread_mutex_unlock(&c->relay->shut_mu);
        if (wake) relay_wake(c->relay);
      }
      int need_md = !c->hs_done && !c->closing;
      pthread_mutex_unlock(&c->mu);
      /* Read on c->queue without c->mu held (avoid lock-order inversion). */
      if (need_md) read_tls_metadata(c->conn, &md);
    }
    pthread_mutex_lock(&c->mu);
#ifdef PION_TLS_TEST
    if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED)) {
      pthread_mutex_lock(&g_diag_mu);
      if (g_diag_st_ev_cnt < 16) {
        DiagStEv *se = &g_diag_st_ev[g_diag_st_ev_cnt++];
        se->ts_us = diag_now_us();
        se->state = (int)state;
        se->domain = error ? (int)nw_error_get_error_domain(error) : 0;
        se->code = error ? (int)nw_error_get_error_code(error) : 0;
        se->hs_done = c->hs_done;
        se->rx_err = c->rx_err;
        se->cancelled = c->cancelled;
        se->rx_total = g_diag_rx_bytes;
      }
      pthread_mutex_unlock(&g_diag_mu);
    }
#endif
    if (state == nw_connection_state_ready) {
      if (c->fr && (pass_fr = mac_fr_take_pass(c->fr))) {
        pass_fs = c->fr;
      }
      if (!c->hs_done) {
        if (md.ok) {
          memcpy(c->protocol, md.protocol, sizeof(c->protocol));
          memcpy(c->cipher, md.cipher, sizeof(c->cipher));
          memcpy(c->peer_sni, md.peer_sni, sizeof(c->peer_sni));
          memcpy(c->alpn, md.alpn, sizeof(c->alpn));
          c->tx_rec_overhead = md.tx_rec_overhead;
        }
        c->hs_done = 1; c->hs_ok = 1;
        pthread_cond_broadcast(&c->cv);
      }
    } else if (state == nw_connection_state_waiting) {
      if (!c->hs_done) {
        c->hs_done = 1;
        c->hs_ok = 0;
        if (error) {
          snprintf(
              c->hs_err,
              sizeof(c->hs_err),
              "domain=%d code=%d",
              (int)nw_error_get_error_domain(error),
              (int)nw_error_get_error_code(error));
        } else {
          copy_cstr("connection waiting/refused", c->hs_err, (int32_t)sizeof(c->hs_err));
        }
      } else if (!c->rx_err) {
        c->rx_err = 1;
        if (error) {
          mac_set_io_error(error, &c->rx_io_kind, &c->rx_io_code);
          snprintf(
              c->rx_err_msg,
              sizeof(c->rx_err_msg),
              "nw_connection waiting (domain=%d, code=%d)",
              (int)nw_error_get_error_domain(error),
              (int)nw_error_get_error_code(error));
        } else {
          copy_cstr("nw_connection waiting", c->rx_err_msg, (int32_t)sizeof(c->rx_err_msg));
        }
      }
      pthread_cond_broadcast(&c->cv);
      nw_connection_cancel(c->conn);
    } else if (state == nw_connection_state_failed) {
      if (!c->hs_done) {
        c->hs_done = 1;
        c->hs_ok = 0;
        if (error) {
          snprintf(
              c->hs_err,
              sizeof(c->hs_err),
              "domain=%d code=%d",
              (int)nw_error_get_error_domain(error),
              (int)nw_error_get_error_code(error));
        } else {
          copy_cstr("connection failed", c->hs_err, (int32_t)sizeof(c->hs_err));
        }
      } else if (!c->rx_err) {
        c->rx_err = 1;
        if (error) {
          mac_set_io_error(error, &c->rx_io_kind, &c->rx_io_code);
          snprintf(
              c->rx_err_msg,
              sizeof(c->rx_err_msg),
              "nw_connection failed (domain=%d, code=%d)",
              (int)nw_error_get_error_domain(error),
              (int)nw_error_get_error_code(error));
        } else {
          copy_cstr("nw_connection failed", c->rx_err_msg, (int32_t)sizeof(c->rx_err_msg));
        }
      }
      pthread_cond_broadcast(&c->cv);
      nw_connection_cancel(c->conn);
    } else if (state == nw_connection_state_cancelled) {
      if (!c->hs_done) {
        c->hs_done = 1;
        c->hs_ok = 0;
        if (!c->hs_err[0]) {
          copy_cstr("connection cancelled", c->hs_err, (int32_t)sizeof(c->hs_err));
        }
      }
      c->cancelled = 1;
      pthread_cond_broadcast(&c->cv);
    }
    pthread_mutex_unlock(&c->mu);
    if (pass_fr) {
      mac_fr_pass_input_async(pass_fs, pass_fr);
    }
  });
}

static PionMacConn *macos_client_connect_endpoint(
    const char *dial_host,
    int32_t dial_port,
    const char *tls_host,
    int32_t display_port,
    int32_t verify_cert,
    int32_t connect_timeout_ms,
    const char *alpn_csv,
    FdRelay *hs_relay,
    char *err_buf,
    int32_t err_cap) {
  /* Fail closed: verification needs the name to verify the peer against;
   * without one the trust evaluation would have no host to match. (Pion
   * checks first; this holds whoever the caller.) */
  if (verify_cert && !(tls_host && tls_host[0])) {
    set_err(err_buf, err_cap, "empty host name: verifying the peer needs the name it should have");
    return NULL;
  }
  pthread_once(&g_sigpipe_once, ignore_sigpipe);
  if (validate_alpn_csv(alpn_csv, err_buf, err_cap) != 0) {
    return NULL;
  }
  PionMacConn *c = (PionMacConn *)calloc(1, sizeof(PionMacConn));
  if (!c) {
    set_err(err_buf, err_cap, "out of memory");
    return NULL;
  }
  pthread_mutex_init(&c->mu, NULL);
  pthread_cond_init(&c->cv, NULL);
  c->tx_rec_overhead = -1;
  c->queue = dispatch_queue_create("pion.tls.client", DISPATCH_QUEUE_SERIAL);

  c->host_copy = strdup(tls_host ? tls_host : "");
  int is_ip = is_ip_literal(c->host_copy);
  const char *ca_env = getenv("SSL_CERT_FILE");
  c->ca_copy = (ca_env && ca_env[0]) ? strdup(ca_env) : NULL;
  c->alpn_csv_copy = (alpn_csv && alpn_csv[0]) ? strdup(alpn_csv) : NULL;

  nw_protocol_options_t tls_options = nw_tls_create_options();
  {
    sec_protocol_options_t sec_opts = nw_tls_copy_sec_protocol_options(tls_options);
    sec_protocol_options_set_min_tls_protocol_version(sec_opts, tls_protocol_version_TLSv12);
    sec_protocol_options_set_max_tls_protocol_version(sec_opts, tls_protocol_version_TLSv13);
    if (!is_ip && c->host_copy && c->host_copy[0]) {
      sec_protocol_options_set_tls_server_name(sec_opts, c->host_copy);
    }
    if (c->alpn_csv_copy) {
      add_alpn_csv(sec_opts, c->alpn_csv_copy);
    }
    sec_protocol_options_set_verify_block(
        sec_opts,
        ^(sec_protocol_metadata_t metadata, sec_trust_t sec_trust, sec_protocol_verify_complete_t complete) {
          (void)metadata;
          if (!verify_cert) {
            complete(true);
            return;
          }
          SecTrustRef trust = sec_trust_copy_ref(sec_trust);
          if (!trust) {
            pthread_mutex_lock(&c->mu);
            c->verify_failed = 1;
            copy_cstr("missing SecTrust", c->verify_err, (int32_t)sizeof(c->verify_err));
            pthread_mutex_unlock(&c->mu);
            complete(false);
            return;
          }
          CFStringRef host_cf = CFStringCreateWithCString(NULL, c->host_copy ? c->host_copy : "", kCFStringEncodingUTF8);
          SecPolicyRef policy = SecPolicyCreateSSL(true, host_cf);
          if (policy) {
            SecTrustSetPolicies(trust, policy);
          }
          bool anchors_ok = true;
          if (c->ca_copy) {
            char ca_err[256] = {0};
            CFMutableArrayRef anchors = load_pem_certificates(c->ca_copy, ca_err, sizeof(ca_err));
            if (!anchors) {
              anchors_ok = false;
              pthread_mutex_lock(&c->mu);
              c->verify_failed = 1;
              snprintf(c->verify_err, sizeof(c->verify_err), "SSL_CERT_FILE load failed: %s", ca_err);
              pthread_mutex_unlock(&c->mu);
            } else {
              SecTrustSetAnchorCertificates(trust, anchors);
              SecTrustSetAnchorCertificatesOnly(trust, true);
              CFRelease(anchors);
            }
          }
          bool ok = false;
          if (anchors_ok) {
            CFErrorRef cf_err = NULL;
            ok = SecTrustEvaluateWithError(trust, &cf_err);
            if (!ok) {
              pthread_mutex_lock(&c->mu);
              c->verify_failed = 1;
              cf_error_to_cstr(cf_err, c->verify_err, sizeof(c->verify_err));
              if (!c->verify_err[0]) {
                copy_cstr("trust evaluation failed", c->verify_err, (int32_t)sizeof(c->verify_err));
              }
              pthread_mutex_unlock(&c->mu);
            }
            if (cf_err) {
              CFRelease(cf_err);
            }
          }
          if (policy) CFRelease(policy);
          if (host_cf) CFRelease(host_cf);
          CFRelease(trust);
          complete(ok);
        },
        c->queue);
    sec_release(sec_opts);
  }

  uint64_t lid = fr_next_lid();
  c->fr = fr_map_add(lid, NULL);
  nw_parameters_t params = mac_tls_params(lid, tls_options);
  nw_release(tls_options);

  char port_str[16];
  snprintf(port_str, sizeof(port_str), "%d", (int)dial_port);
  nw_endpoint_t ep = nw_endpoint_create_host(dial_host, port_str);
  c->conn = nw_connection_create(ep, params);
  nw_release(ep);
  nw_release(params);

  pthread_mutex_lock(&c->mu);
  c->relay = hs_relay; /* has_relay stays 0 until macos_wrap_fd takes ownership */
  pthread_mutex_unlock(&c->mu);
  attach_state_handler(c);
  nw_connection_start(c->conn);

  int timed_out = 0;
  int64_t deadline = connect_timeout_ms > 0 ? mac_now_ms() + connect_timeout_ms : 0;
  pthread_mutex_lock(&c->mu);
  while (!c->hs_done) {
    if (connect_timeout_ms > 0) {
      int64_t rem = deadline - mac_now_ms();
      if (rem <= 0 || mac_cond_wait_ms(&c->cv, &c->mu, rem) == ETIMEDOUT) {
        if (!c->hs_done) {
          timed_out = 1;
          break;
        }
      }
    } else {
      pthread_cond_wait(&c->cv, &c->mu);
    }
  }
  int ok = !timed_out && c->hs_ok;
  int vfail = c->verify_failed;
  char verr[256];
  char herr[256];
  copy_cstr(c->verify_err, verr, (int32_t)sizeof(verr));
  copy_cstr(c->hs_err, herr, (int32_t)sizeof(herr));
  pthread_mutex_unlock(&c->mu);

  if (!ok) {
    if (timed_out) {
      if (display_port >= 0) {
        set_err(err_buf, err_cap, "TLS handshake with %s:%d timed out", tls_host ? tls_host : "", (int)display_port);
      } else {
        set_err(err_buf, err_cap, "TLS handshake with %s timed out", tls_host ? tls_host : "");
      }
    } else if (display_port >= 0) {
      if (vfail) {
        set_err(
            err_buf,
            err_cap,
            "TLS handshake with %s:%d failed (certificate verify error: %s)",
            tls_host ? tls_host : "",
            (int)display_port,
            verr);
      } else {
        set_err(
            err_buf,
            err_cap,
            "TLS handshake with %s:%d failed: %s",
            tls_host ? tls_host : "",
            (int)display_port,
            herr[0] ? herr : "handshake error");
      }
    } else {
      if (vfail) {
        set_err(
            err_buf,
            err_cap,
            "TLS handshake with %s failed (certificate verify error: %s)",
            tls_host ? tls_host : "",
            verr);
      } else {
        set_err(
            err_buf,
            err_cap,
            "TLS handshake with %s failed: %s",
            tls_host ? tls_host : "",
            herr[0] ? herr : "handshake error");
      }
    }
    pthread_mutex_lock(&c->mu); c->relay = NULL; pthread_mutex_unlock(&c->mu);
    destroy_conn(c);
    return NULL;
  }

  c->wake_token = pion_tls_wake_reg_add(c);
  if (c->wake_token == 0) {
    set_err(err_buf, err_cap, "out of memory");
    pthread_mutex_lock(&c->mu); c->relay = NULL; pthread_mutex_unlock(&c->mu);
    destroy_conn(c);
    return NULL;
  }
  return c;
}

void *pion_tls_connect_ex(
    const char *host,
    int32_t port,
    int32_t verify_cert,
    int32_t connect_timeout_ms,
    const char *alpn_csv,
    int32_t *out_fd,
    char *err_buf,
    int32_t err_cap) {
  if (!fw_ready(err_buf, err_cap)) {
    if (out_fd) {
      *out_fd = -1;
    }
    return NULL;
  }
  if (out_fd) {
    *out_fd = -1;
  }
  if (!host || !host[0] || port < 1 || port > 65535) {
    set_err(err_buf, err_cap, "connect to %s:%d failed: invalid host or port", host ? host : "", (int)port);
    return NULL;
  }
  return macos_client_connect_endpoint(
      host, port, host, port, verify_cert, connect_timeout_ms, alpn_csv, NULL, err_buf, err_cap);
}

void *pion_tls_connect(
    const char *host,
    int32_t port,
    int32_t verify_cert,
    int32_t *out_fd,
    char *err_buf,
    int32_t err_cap) {
  if (!fw_ready(err_buf, err_cap)) {
    if (out_fd) {
      *out_fd = -1;
    }
    return NULL;
  }
  return pion_tls_connect_ex(host, port, verify_cert, 0, NULL, out_fd, err_buf, err_cap);
}

/* pion_tls_wrap_fd[_ex]: Network.framework cannot take a socket, so a
 * relay thread pumps bytes between `fd` and a one-shot loopback listener the
 * nw_connection connects to. `timeout_ms` bounds the relay accept plus the
 * handshake. */
static void *macos_wrap_fd(
    int32_t fd,
    const char *host,
    int32_t display_port,
    int32_t verify_cert,
    int32_t timeout_ms,
    const char *alpn_csv,
    char *err_buf,
    int32_t err_cap) {
  /* Fail closed: verification needs the name to verify the peer against;
   * without one the trust evaluation would have no host to match. (Pion
   * checks first; this holds whoever the caller.) */
  if (verify_cert && !(host && host[0])) {
    set_err(err_buf, err_cap, "empty host name: verifying the peer needs the name it should have");
    return NULL;
  }
  pthread_once(&g_sigpipe_once, ignore_sigpipe);
  if (fd < 0) {
    set_err(err_buf, err_cap, "TLS handshake with %s failed: invalid fd %d", host ? host : "", (int)fd);
    return NULL;
  }
  int lfd = socket(AF_INET, SOCK_STREAM, 0);
  if (lfd < 0) {
    set_err(err_buf, err_cap, "TLS handshake with %s failed: socket: %s", host ? host : "", strerror(errno));
    return NULL;
  }
  struct sockaddr_in addr;
  memset(&addr, 0, sizeof(addr));
  addr.sin_family = AF_INET;
  addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  addr.sin_port = 0;
  if (bind(lfd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(lfd, 1) != 0) {
    int e = errno;
    close(lfd);
    set_err(err_buf, err_cap, "TLS handshake with %s failed: local relay bind: %s", host ? host : "", strerror(e));
    return NULL;
  }
  socklen_t alen = sizeof(addr);
  if (getsockname(lfd, (struct sockaddr *)&addr, &alen) != 0) {
    int e = errno;
    close(lfd);
    set_err(err_buf, err_cap, "TLS handshake with %s failed: getsockname: %s", host ? host : "", strerror(e));
    return NULL;
  }
  int32_t local_port = (int32_t)ntohs(addr.sin_port);

  int wpipe[2];
  if (pipe(wpipe) != 0) {
    int e = errno;
    close(lfd);
    set_err(err_buf, err_cap, "TLS handshake with %s failed: pipe: %s", host ? host : "", strerror(e));
    return NULL;
  }

  FdRelay *relay = (FdRelay *)calloc(1, sizeof(FdRelay));
  if (!relay) {
    close(lfd);
    close(wpipe[0]);
    close(wpipe[1]);
    set_err(err_buf, err_cap, "out of memory");
    return NULL;
  }
  int me = pthread_mutex_init(&relay->shut_mu, NULL);
  if (me != 0) {
    close(lfd); close(wpipe[0]); close(wpipe[1]); free(relay);
    set_err(err_buf, err_cap, "TLS handshake with %s failed: mutex: %s", host ? host : "", strerror(me));
    return NULL;
  }
  relay->listen_fd = lfd;
  relay->user_fd = (int)fd;
  relay->wake_r = wpipe[0];
  relay->wake_w = wpipe[1];
  int wfl0 = fcntl(wpipe[0], F_GETFL), wfl1 = fcntl(wpipe[1], F_GETFL);
  if (wfl0 < 0 || fcntl(wpipe[0], F_SETFL, wfl0 | O_NONBLOCK) != 0 ||
      wfl1 < 0 || fcntl(wpipe[1], F_SETFL, wfl1 | O_NONBLOCK) != 0) {
    int e = errno;
    pthread_mutex_destroy(&relay->shut_mu);
    close(lfd); close(wpipe[0]); close(wpipe[1]); free(relay);
    set_err(err_buf, err_cap, "TLS handshake with %s failed: fcntl: %s", host ? host : "", strerror(e));
    return NULL;
  }
  __atomic_store_n(&relay->stop_at, 0, __ATOMIC_RELEASE);
  relay->user_fl = fcntl((int)fd, F_GETFL);
  if (relay->user_fl < 0 || fcntl((int)fd, F_SETFL, relay->user_fl | O_NONBLOCK) != 0) {
    int e = errno;
    pthread_mutex_destroy(&relay->shut_mu);
    close(lfd); close(wpipe[0]); close(wpipe[1]); free(relay);
    set_err(err_buf, err_cap, "TLS handshake with %s failed: fcntl: %s", host ? host : "", strerror(e));
    return NULL;
  }

  if (pthread_create(&relay->thread, NULL, relay_thread_main, relay) != 0) {
    int e = errno;
    fcntl((int)fd, F_SETFL, relay->user_fl);
    pthread_mutex_destroy(&relay->shut_mu);
    close(lfd); close(wpipe[0]); close(wpipe[1]); free(relay);
    set_err(err_buf, err_cap, "TLS handshake with %s failed: pthread_create: %s", host ? host : "", strerror(e));
    return NULL;
  }
  relay->started = 1;

  PionMacConn *c = macos_client_connect_endpoint(
      "127.0.0.1", local_port, host ? host : "", display_port, verify_cert, timeout_ms, alpn_csv, relay, err_buf, err_cap);
  if (!c) {
    /* Handshake failed: tear down local relay, do NOT close user_fd! */
    relay_stop_at(relay, 1);
    pthread_join(relay->thread, NULL);
    /* The socket goes back as it came: blocking mode included. */
    fcntl((int)fd, F_SETFL, relay->user_fl);
    if (relay->listen_fd >= 0) close(relay->listen_fd);
    close(relay->wake_r); close(relay->wake_w); pthread_mutex_destroy(&relay->shut_mu); free(relay);
    return NULL;
  }

#ifdef PION_TLS_TEST
  pthread_mutex_lock(&g_diag_mu);
  int hold = g_diag_hold_before_est;
  g_diag_hold_before_est = 0;
  pthread_mutex_unlock(&g_diag_mu);
  if (hold) {
    int32_t wr = diag_wait_relay_eof(10000, 1);
    pthread_mutex_lock(&relay->shut_mu); int hr = relay->hs_ready; pthread_mutex_unlock(&relay->shut_mu);
    int est = __atomic_load_n(&relay->established, __ATOMIC_ACQUIRE);
    pthread_mutex_lock(&g_diag_mu);
    g_diag_ready_eof_ok = (wr == 0 && hr == 1 && est == 0 && g_diag_shut_pending == 1 && g_diag_shut_done == 0 && g_diag_ready_checked == 1);
    pthread_mutex_unlock(&g_diag_mu);
  }
#endif
  pthread_mutex_lock(&c->mu);
  c->has_relay = 1;
  c->owns_user_fd = 1;
  c->relay = relay;
  pthread_mutex_unlock(&c->mu);
  __atomic_store_n(&relay->established, 1, __ATOMIC_RELEASE);
  return c;
}

void *pion_tls_wrap_fd(
    int32_t fd,
    const char *host,
    int32_t verify_cert,
    char *err_buf,
    int32_t err_cap) {
  if (!fw_ready(err_buf, err_cap)) {
    return NULL;
  }
  return macos_wrap_fd(fd, host, -1, verify_cert, 0, NULL, err_buf, err_cap);
}

void *pion_tls_wrap_fd_ex(
    int32_t fd,
    const char *host,
    int32_t port,
    int32_t verify_cert,
    int32_t timeout_ms,
    const char *alpn_csv,
    char *err_buf,
    int32_t err_cap) {
  if (!fw_ready(err_buf, err_cap)) {
    return NULL;
  }
  return macos_wrap_fd(fd, host, port > 0 ? port : -1, verify_cert, timeout_ms, alpn_csv, err_buf, err_cap);
}

int32_t pion_tls_client_ready(int32_t verify_cert, char *err_buf, int32_t err_cap) {
  (void)verify_cert;
  return fw_ready(err_buf, err_cap) ? 0 : -1;
}

int32_t pion_tls_native_connect(void) {
  return 1;
}

int32_t pion_tls_protocol(void *h, char *buf, int32_t cap) {
  if (!fw_ready(NULL, 0)) {
    return -1;
  }
  if (!h) {
    return copy_cstr("", buf, cap);
  }
  PionMacConn *c = (PionMacConn *)h;
  return copy_cstr(c->protocol, buf, cap);
}

int32_t pion_tls_cipher(void *h, char *buf, int32_t cap) {
  if (!fw_ready(NULL, 0)) {
    return -1;
  }
  if (!h) {
    return copy_cstr("", buf, cap);
  }
  PionMacConn *c = (PionMacConn *)h;
  return copy_cstr(c->cipher, buf, cap);
}

int32_t pion_tls_peer_sni(void *h, char *buf, int32_t cap) {
  if (!fw_ready(NULL, 0)) {
    return -1;
  }
  if (!h) {
    return copy_cstr("", buf, cap);
  }
  PionMacConn *c = (PionMacConn *)h;
  return copy_cstr(c->peer_sni, buf, cap);
}

int32_t pion_tls_alpn(void *h, char *buf, int32_t cap) {
  if (!fw_ready(NULL, 0)) {
    return -1;
  }
  if (!h) {
    return copy_cstr("", buf, cap);
  }
  PionMacConn *c = (PionMacConn *)h;
  return copy_cstr(c->alpn, buf, cap);
}

int32_t pion_tls_set_timeout(void *h, int32_t read_timeout_ms, int32_t write_timeout_ms) {
  if (!fw_ready(NULL, 0)) {
    return -1;
  }
  if (!h) {
    return -1;
  }
  PionMacConn *c = (PionMacConn *)h;
  pthread_mutex_lock(&c->mu);
  c->read_timeout_ms = read_timeout_ms > 0 ? read_timeout_ms : 0;
  c->write_timeout_ms = write_timeout_ms > 0 ? write_timeout_ms : 0;
  pthread_mutex_unlock(&c->mu);
  return 0;
}

typedef struct {
  int done;
  int ok;
  int owner_gone;
  int32_t io_kind;
  int32_t io_code;
  char err[256];
} SendState;

int32_t pion_tls_last_io_error(void *h, int32_t *out_code) {
  PionMacConn *c = (PionMacConn *)h;
  if (out_code) *out_code = c ? c->last_io_code : 0;
  return c ? c->last_io_kind : 0;
}

int32_t pion_tls_write_ex(
    void *h,
    const uint8_t *data,
    int32_t len,
    int32_t timeout_ms,
    char *err_buf,
    int32_t err_cap) {
  PionMacConn *c = (PionMacConn *)h;
  if (c) {
    c->last_io_kind = 0;
    c->last_io_code = 0;
  }
  if (!fw_ready(err_buf, err_cap)) {
    return -1;
  }
  if (!h) {
    set_err(err_buf, err_cap, "TLS write on closed connection");
    return -1;
  }
  if (len <= 0) {
    return 0;
  }
  int gone = c->has_relay ? __atomic_load_n(&c->relay->out_err, __ATOMIC_ACQUIRE) : 0;
  if (gone) {
    c->last_io_kind = pion_ioerr_kind_from_errno(gone);
    c->last_io_code = gone;
    set_err(err_buf, err_cap, "TLS write failed: %s", strerror(gone));
    return -1;
  }
  SendState *st = (SendState *)calloc(1, sizeof(SendState));
  if (!st) {
    set_err(err_buf, err_cap, "out of memory");
    return -1;
  }
  dispatch_data_t ddata = dispatch_data_create(data, (size_t)len, c->queue, DISPATCH_DATA_DESTRUCTOR_DEFAULT);

  pthread_mutex_lock(&c->mu);
  int32_t wtimeout = (timeout_ms > 0) ? timeout_ms : ((timeout_ms == 0) ? c->write_timeout_ms : 0);
  if (!c->tx_wrote) {
    /* Snapshot TLS app-data counters before the first write so handshake
     * flights (e.g. TLS 1.3 encrypted extensions / Finished) are excluded from
     * the outbound drain target. */
    mac_snapshot_tx_base_locked(c);
  }
  c->tx_wrote = 1;
  c->tx_plain_bytes += (uint64_t)len;
  c->tx_recs += ((uint64_t)len + PION_TLS_RECORD_MAX - 1) / PION_TLS_RECORD_MAX;
  c->tx_inflight++;
  pthread_mutex_unlock(&c->mu);

  nw_connection_send(
      c->conn,
      ddata,
      NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT,
      true,
      ^(nw_error_t error) {
        pthread_mutex_lock(&c->mu);
        if (error) {
          st->ok = 0;
          mac_set_io_error(error, &st->io_kind, &st->io_code);
          snprintf(
              st->err,
              sizeof(st->err),
              "nw_connection_send failed (domain=%d, code=%d)",
              (int)nw_error_get_error_domain(error),
              (int)nw_error_get_error_code(error));
        } else {
          st->ok = 1;
        }
        st->done = 1;
        c->tx_inflight--;
        int free_now = st->owner_gone;
        pthread_cond_broadcast(&c->cv);
        pthread_mutex_unlock(&c->mu);
        if (free_now) {
          free(st);
        }
      });

  int timed_out = 0;
  int64_t deadline = wtimeout > 0 ? mac_now_ms() + wtimeout : 0;
  pthread_mutex_lock(&c->mu);
  while (!st->done) {
    if (wtimeout > 0) {
      int64_t rem = deadline - mac_now_ms();
      if (rem <= 0 || mac_cond_wait_ms(&c->cv, &c->mu, rem) == ETIMEDOUT) {
        if (!st->done) {
          timed_out = 1;
          st->owner_gone = 1;
          break;
        }
      }
    } else {
      pthread_cond_wait(&c->cv, &c->mu);
    }
  }
  int ok = !timed_out && st->ok;
  char err_copy[256];
  err_copy[0] = '\0';
  if (!timed_out) {
    // The state callback can report the socket failure before cancellation
    // completes this send with an unmapped error such as ECANCELED.
    if (!st->ok && st->io_kind == 0 && c->rx_err && c->rx_io_kind > 0) {
      c->last_io_kind = c->rx_io_kind;
      c->last_io_code = c->rx_io_code;
      copy_cstr(c->rx_err_msg, err_copy, (int32_t)sizeof(err_copy));
    } else {
      c->last_io_kind = st->io_kind;
      c->last_io_code = st->io_code;
      copy_cstr(st->err, err_copy, (int32_t)sizeof(err_copy));
    }
  }
  pthread_mutex_unlock(&c->mu);
  dispatch_release(ddata);

  if (timed_out) {
    pthread_mutex_lock(&c->mu);
    c->tx_failed = 1;
    pthread_mutex_unlock(&c->mu);
    /* Part of the stream is lost: a reset, not an end. */
    if (c->relay) {
      __atomic_store_n(&c->relay->cut, 1, __ATOMIC_RELEASE);
    }
    nw_connection_force_cancel(c->conn);
    set_err(err_buf, err_cap, "TLS write timed out");
    return -1;
  }
  free(st);
  if (!ok) {
    pthread_mutex_lock(&c->mu);
    c->tx_failed = 1;
    pthread_mutex_unlock(&c->mu);
    set_err(err_buf, err_cap, "%s", err_copy[0] ? err_copy : "TLS write failed");
    return -1;
  }
  return len;
}

int32_t pion_tls_write(
    void *h,
    const uint8_t *data,
    int32_t len,
    char *err_buf,
    int32_t err_cap) {
  if (!fw_ready(err_buf, err_cap)) {
    return -1;
  }
  return pion_tls_write_ex(h, data, len, 0, err_buf, err_cap);
}

static void mac_start_receive_locked(PionMacConn *c) {
  if (c->rx_pending || c->eof || c->rx_err || c->cancelled || !c->conn) {
    return;
  }
  c->rx_pending = 1;
  FdRelay *relay = (c->has_relay && c->relay) ? c->relay : NULL;
  nw_connection_receive(
      c->conn,
      1,
      65536,
      ^(dispatch_data_t content, nw_content_context_t context, bool is_complete, nw_error_t error) {
        (void)context;
        pthread_mutex_lock(&c->mu);
        FdRelay *cr = (c->has_relay && c->relay) ? c->relay : NULL;
        if (cr) {
          /* Clear rx_waiting before copying so relay cannot SHUT_WR mid-callback. */
          pthread_mutex_lock(&cr->shut_mu);
          cr->rx_waiting = 0; cr->rx_seq++;
          pthread_mutex_unlock(&cr->shut_mu);
        }
        __block size_t cb_bytes = 0;
        if (content && !c->closing) {
          dispatch_data_apply(content, ^bool(dispatch_data_t region, size_t offset, const void *buffer, size_t size) {
            (void)region;
            (void)offset;
            cb_bytes += size;
            if (!mac_rx_append_locked(c, (const uint8_t *)buffer, size)) {
              if (!c->rx_err) {
                c->rx_err = 1;
                copy_cstr("out of memory", c->rx_err_msg, (int32_t)sizeof(c->rx_err_msg));
              }
              return false;
            }
            return true;
          });
        }
#ifdef PION_TLS_TEST
        if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED)) {
          int ie = c->has_relay && c->relay ? __atomic_load_n(&c->relay->in_err, __ATOMIC_ACQUIRE) : 0;
          int ia = ie != 0 ? c->relay->in_alert : -1;
          pthread_mutex_lock(&g_diag_mu);
          if (!g_diag_proto[0] && c->protocol[0]) {
            copy_cstr(c->protocol, g_diag_proto, (int32_t)sizeof(g_diag_proto));
          }
          if (!g_diag_cipher[0] && c->cipher[0]) {
            copy_cstr(c->cipher, g_diag_cipher, (int32_t)sizeof(g_diag_cipher));
          }
          DiagRxEv re = {diag_now_us(), g_diag_rx_bytes, cb_bytes, is_complete ? 1 : 0, content ? 1 : 0,
              error ? (int)nw_error_get_error_domain(error) : 0, error ? (int)nw_error_get_error_code(error) : 0,
              ie, ia, c->rx_len, c->rx_off, c->closing};
          g_diag_rx_bytes += cb_bytes;
          g_diag_rx_cb_cnt++;
          if (is_complete) g_diag_rx_ic_cnt++;
          g_diag_rx_tail[g_diag_rx_tail_idx] = re;
          g_diag_rx_tail_idx = (g_diag_rx_tail_idx + 1) % 16;
          if ((is_complete || error != NULL || !content || cb_bytes == 0) && g_diag_rx_ev_cnt < 16)
            g_diag_rx_ev[g_diag_rx_ev_cnt++] = re;
          pthread_mutex_unlock(&g_diag_mu);
        }
#endif
        int reset = is_complete && c->has_relay ? __atomic_load_n(&c->relay->in_err, __ATOMIC_ACQUIRE) : 0;
        if (reset && (c->relay->in_alert == 1 || (c->relay->in_alert == 2 && strcmp(c->protocol, "TLSv1.3") == 0))) {
          reset = 0; /* the peer had ended the stream before */
        }
        if (reset && !c->rx_err) {
          c->rx_err = 1;
          c->rx_io_kind = pion_ioerr_kind_from_errno(reset);
          c->rx_io_code = reset;
          snprintf(c->rx_err_msg, sizeof(c->rx_err_msg), "TLS read failed: %s", strerror(reset));
        } else if (is_complete) {
          c->eof = 1;
        }
        // A failed state cancels pending receives. Keep the original cause.
        if (error && !c->rx_err) {
          c->rx_err = 1;
          mac_set_io_error(error, &c->rx_io_kind, &c->rx_io_code);
          snprintf(
              c->rx_err_msg,
              sizeof(c->rx_err_msg),
              "nw_connection_receive failed (domain=%d, code=%d)",
              (int)nw_error_get_error_domain(error),
              (int)nw_error_get_error_code(error));
        }
        if (cr) {
          int wake = 0;
          pthread_mutex_lock(&cr->shut_mu);
          cr->rx_bytes += cb_bytes;
          if (is_complete || error || c->rx_err || c->closing) { cr->rx_done = 1; wake = cr->shut_pending; }
          pthread_mutex_unlock(&cr->shut_mu);
          if (wake) relay_wake(cr);
        }
        c->rx_pending = 0;
        pthread_cond_broadcast(&c->cv);
        pthread_mutex_unlock(&c->mu);
      });
  if (relay) {
    /* Callback takes c->mu first, so publishing rx_waiting after submitting
     * guarantees the receive is registered before the relay can time it. */
#ifdef PION_TLS_TEST
    if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED)) {
      pthread_mutex_lock(&g_diag_mu);
      if (g_diag_first_rx_ts < 0) g_diag_first_rx_ts = diag_now_us();
      pthread_mutex_unlock(&g_diag_mu);
    }
#endif
    pthread_mutex_lock(&relay->shut_mu);
    relay->rx_waiting = 1; relay->rx_seq++;
    int wake = relay->shut_pending;
    pthread_mutex_unlock(&relay->shut_mu);
    if (wake) relay_wake(relay);
  }
}

int32_t pion_tls_read_ex(
    void *h,
    uint8_t *buf,
    int32_t max_bytes,
    int32_t timeout_ms,
    char *err_buf,
    int32_t err_cap) {
  PionMacConn *c = (PionMacConn *)h;
  if (c) {
    c->last_io_kind = 0;
    c->last_io_code = 0;
  }
  if (!fw_ready(err_buf, err_cap)) {
    return -1;
  }
  if (err_buf && err_cap > 0) {
    err_buf[0] = '\0';
  }
  if (!h) {
    set_err(err_buf, err_cap, "TLS read on closed connection");
    return -1;
  }
  if (!buf || max_bytes <= 0) {
    return 0;
  }
  pthread_mutex_lock(&c->mu);
  int32_t eff = (timeout_ms > 0) ? timeout_ms : ((timeout_ms == 0) ? c->read_timeout_ms : 0);
  int64_t deadline = eff > 0 ? mac_now_ms() + eff : 0;

  for (;;) {
    size_t avail = c->rx_len - c->rx_off;
    if (avail == 0 && c->rx_err) {
      c->last_io_kind = c->rx_io_kind;
      c->last_io_code = c->rx_io_code;
      set_err(err_buf, err_cap, "%s", c->rx_err_msg[0] ? c->rx_err_msg : "TLS read failed");
      pthread_mutex_unlock(&c->mu);
      return -1;
    }
    if (avail == 0 && (c->eof || c->cancelled)) {
      pthread_mutex_unlock(&c->mu);
      return 0;
    }
    if (c->wake_pending) {
      c->wake_pending = 0;
      pthread_mutex_unlock(&c->mu);
      return -3;
    }
    if (avail > 0) {
      size_t take = (avail < (size_t)max_bytes) ? avail : (size_t)max_bytes;
      memcpy(buf, c->rx_buf + c->rx_off, take);
      c->rx_off += take;
      if (c->rx_off == c->rx_len) {
        c->rx_off = c->rx_len = 0;
      }
      pthread_mutex_unlock(&c->mu);
      return (int32_t)take;
    }
    mac_start_receive_locked(c);
    if (eff > 0) {
      int64_t rem = deadline - mac_now_ms();
      if (rem <= 0 || mac_cond_wait_ms(&c->cv, &c->mu, rem) == ETIMEDOUT) {
        if (c->rx_len == c->rx_off && !c->rx_err && !c->eof && !c->cancelled) {
          if (c->wake_pending) {
            c->wake_pending = 0;
            pthread_mutex_unlock(&c->mu);
            return -3;
          }
          pthread_mutex_unlock(&c->mu);
          return -2;
        }
      }
    } else {
      pthread_cond_wait(&c->cv, &c->mu);
    }
  }
}

int32_t pion_tls_read(void *h, uint8_t *buf, int32_t max_bytes) {
  if (!fw_ready(NULL, 0)) {
    return -1;
  }
  int32_t n = pion_tls_read_ex(h, buf, max_bytes, 0, NULL, 0);
  return (n == -2 || n == -3) ? -1 : n;
}

int32_t pion_tls_wake(void *h) {
  if (!fw_ready(NULL, 0)) {
    return -1;
  }
  if (!h) {
    return -1;
  }
  PionMacConn *c = (PionMacConn *)h;
  pthread_mutex_lock(&c->mu);
  c->wake_pending = 1;
  pthread_cond_broadcast(&c->cv);
  pthread_mutex_unlock(&c->mu);
  return 0;
}

int64_t pion_tls_wake_token_of(void *h) {
  if (!fw_ready(NULL, 0)) {
    return 0;
  }
  return h ? ((PionMacConn *)h)->wake_token : 0;
}

int32_t pion_tls_wake_token(int64_t token) {
  if (!fw_ready(NULL, 0)) {
    return -1;
  }
  return pion_tls_wake_reg_signal(token);
}

void pion_tls_close(void *h) {
  if (!fw_ready(NULL, 0)) {
    return;
  }
  destroy_conn((PionMacConn *)h);
}

/* ------------------------------------------------------------------------- */
/* How much of what was written is still on its way                          */
/* ------------------------------------------------------------------------- */

/* A nw_connection_send completion only says that TLS has the plaintext, not that
 * TLS sent it on or that the peer's TCP acknowledged it, and nw_connection_cancel
 * drops what is still queued. The completion of a final message says no more:
 * in 4 of some 20000 closes after 1 MB it had come, and TCP had nothing
 * unacknowledged, with the last records still above TCP. So a pass-through
 * nw_framer directly below TLS (`mac_tls_params`) counts what TLS sent on,
 * `mac_undelivered_bytes` adds what the socket below has not taken or got
 * acknowledged, and nw_connection_cancel runs once nothing is left. */

typedef struct PionMacTuple {
  uint8_t local_addr[16];
  uint8_t remote_addr[16];
  uint16_t local_port;
  uint16_t remote_port;
  uint8_t local_fam;
  uint8_t remote_fam;
} PionMacTuple;

typedef struct PionMacFrState {
  pthread_mutex_t mu;
  int refs;
  int attached;
  int rx_pass;
  nw_framer_t framer; /* switch to pass-through once ready */
  uint64_t app_recs;
  uint64_t app_cipher_bytes;
  /* Application-data records sent on whole, and the most plain text they can
   * hold (PION_TLS_CBC_MIN_OVERHEAD). */
  uint64_t done_recs;
  uint64_t done_room;
  uint64_t bytes; /* of all records, through the framer that sent last */
} PionMacFrState;

typedef struct {
  uint8_t hdr[5];
  int hdr_pos;
  uint32_t rec_rem;
  uint8_t rec_type;
  uint32_t rec_len;
  uint64_t bytes;
} PionMacFrParse;

typedef struct PionMacFrNode {
  uint64_t lid;
  int any; /* a client's: every framer under `lid` is this connection's */
  PionMacTuple tuple;
  PionMacFrState *fs;
  struct PionMacFrNode *next;
} PionMacFrNode;

static pthread_mutex_t g_fr_mu = PTHREAD_MUTEX_INITIALIZER;
static uint64_t g_fr_next_id = 1;
static PionMacFrNode *g_fr_head = NULL;

static PionMacFrState *fr_state_new(void) {
  PionMacFrState *fs = (PionMacFrState *)calloc(1, sizeof(PionMacFrState));
  if (!fs) {
    return NULL;
  }
  pthread_mutex_init(&fs->mu, NULL);
  /* One ref for PendingConnNode/PionMacConn, one for the registry (an accepted
   * connection's framer takes it over when it starts). */
  fs->refs = 2;
  return fs;
}

static void fr_state_release(PionMacFrState *fs) {
  if (!fs) {
    return;
  }
  pthread_mutex_lock(&fs->mu);
  int rem = --fs->refs;
  pthread_mutex_unlock(&fs->mu);
  if (rem == 0) {
    pthread_mutex_destroy(&fs->mu);
    free(fs);
  }
}

static nw_framer_t mac_fr_take_pass(PionMacFrState *fs) {
  pthread_mutex_lock(&fs->mu);
  nw_framer_t fr = (fs->framer && !fs->rx_pass) ? fs->framer : NULL;
  if (fr) {
    fs->rx_pass = 1;
    fs->refs++;
    nw_retain(fr);
  }
  pthread_mutex_unlock(&fs->mu);
  return fr;
}

static void mac_fr_pass_input_async(PionMacFrState *fs, nw_framer_t fr) {
  nw_framer_async(fr, ^{
    pthread_mutex_lock(&fs->mu);
    int live = fs->framer == fr;
    pthread_mutex_unlock(&fs->mu);
    if (live) {
      nw_framer_pass_through_input(fr);
#ifdef PION_TLS_TEST
      if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED)) {
        pthread_mutex_lock(&g_diag_mu);
        g_diag_fr_pass++;
        pthread_mutex_unlock(&g_diag_mu);
      }
#endif
    }
    fr_state_release(fs);
    nw_release(fr);
  });
}

static void fr_feed_bytes(PionMacFrState *fs, PionMacFrParse *ps, const uint8_t *p, size_t n) {
  size_t i = 0;
  ps->bytes += n;
  fs->bytes = ps->bytes;
  while (i < n) {
    if (ps->rec_rem > 0) {
      size_t skip = n - i;
      if (skip > ps->rec_rem) {
        skip = ps->rec_rem;
      }
      if (ps->rec_type == 23) {
        fs->app_cipher_bytes += (uint64_t)skip;
      }
      ps->rec_rem -= (uint32_t)skip;
      i += skip;
      if (ps->rec_rem == 0 && ps->rec_type == 23) {
        uint32_t room = ps->rec_len > PION_TLS_CBC_MIN_OVERHEAD ? ps->rec_len - PION_TLS_CBC_MIN_OVERHEAD : 0;
        fs->done_recs++;
        fs->done_room += room < PION_TLS_RECORD_MAX ? room : PION_TLS_RECORD_MAX;
      }
    } else {
      ps->hdr[ps->hdr_pos++] = p[i++];
      if (ps->hdr_pos == 5) {
        ps->hdr_pos = 0;
        ps->rec_type = ps->hdr[0];
        ps->rec_rem = ((uint32_t)ps->hdr[3] << 8) | (uint32_t)ps->hdr[4];
        ps->rec_len = ps->rec_rem;
        if (ps->rec_type == 23) {
          fs->app_recs++;
        }
      }
    }
  }
}

static int mac_ep_half(nw_endpoint_t ep, uint8_t addr[16], uint16_t *port, uint8_t *fam) {
  memset(addr, 0, 16);
  *port = 0;
  *fam = 0;
  if (!ep || nw_endpoint_get_type(ep) != nw_endpoint_type_address) {
    return 0;
  }
  const struct sockaddr *sa = nw_endpoint_get_address(ep);
  if (!sa) {
    return 0;
  }
  if (sa->sa_family == AF_INET) {
    const struct sockaddr_in *in = (const struct sockaddr_in *)sa;
    memcpy(addr, &in->sin_addr, 4);
    *port = ntohs(in->sin_port);
    *fam = AF_INET;
    return 1;
  }
  if (sa->sa_family == AF_INET6) {
    const struct sockaddr_in6 *in6 = (const struct sockaddr_in6 *)sa;
    if (IN6_IS_ADDR_V4MAPPED(&in6->sin6_addr)) {
      memcpy(addr, ((const uint8_t *)&in6->sin6_addr) + 12, 4);
      *fam = AF_INET;
    } else {
      memcpy(addr, &in6->sin6_addr, 16);
      *fam = AF_INET6;
    }
    *port = ntohs(in6->sin6_port);
    return 1;
  }
  return 0;
}

static int mac_tuple_from_framer(nw_framer_t fr, PionMacTuple *out) {
  memset(out, 0, sizeof(*out));
  nw_endpoint_t le = nw_framer_copy_local_endpoint(fr);
  nw_endpoint_t re = nw_framer_copy_remote_endpoint(fr);
  int ok = mac_ep_half(le, out->local_addr, &out->local_port, &out->local_fam) &&
           mac_ep_half(re, out->remote_addr, &out->remote_port, &out->remote_fam);
  if (le) nw_release(le);
  if (re) nw_release(re);
  return ok;
}

static uint64_t fr_next_lid(void) {
  pthread_mutex_lock(&g_fr_mu);
  uint64_t lid = g_fr_next_id++;
  pthread_mutex_unlock(&g_fr_mu);
  return lid;
}

/* A new state registered under `lid`: for the connection `t`, or with NULL for
 * every framer of a client. NULL when out of memory: nothing is tracked then. */
static PionMacFrState *fr_map_add(uint64_t lid, const PionMacTuple *t) {
  PionMacFrState *fs = fr_state_new();
  PionMacFrNode *fnode = fs ? (PionMacFrNode *)calloc(1, sizeof(PionMacFrNode)) : NULL;
  if (!fnode) {
    /* Drop both initial refs since neither node nor map owns it. */
    fr_state_release(fs);
    fr_state_release(fs);
    return NULL;
  }
  fnode->lid = lid;
  fnode->fs = fs;
  if (t) {
    fnode->tuple = *t;
  } else {
    fnode->any = 1;
  }
  pthread_mutex_lock(&g_fr_mu);
  fnode->next = g_fr_head;
  g_fr_head = fnode;
  pthread_mutex_unlock(&g_fr_mu);
  return fs;
}

static void fr_map_remove_ptr(PionMacFrState *fs) {
  pthread_mutex_lock(&g_fr_mu);
  PionMacFrNode **pp = &g_fr_head;
  while (*pp) {
    if ((*pp)->fs == fs) {
      PionMacFrNode *doomed = *pp;
      *pp = doomed->next;
      pthread_mutex_unlock(&g_fr_mu);
      free(doomed);
      fr_state_release(fs);
      return;
    }
    pp = &(*pp)->next;
  }
  pthread_mutex_unlock(&g_fr_mu);
}

/* The state for a starting framer, with a reference of its own: the entry's for
 * an accepted connection, one more for a client. `t` is NULL when unknown. */
static PionMacFrState *fr_map_claim(uint64_t lid, const PionMacTuple *t) {
  pthread_mutex_lock(&g_fr_mu);
  PionMacFrNode **pp = &g_fr_head;
  while (*pp) {
    if ((*pp)->lid == lid && (*pp)->any) {
      PionMacFrState *fs = (*pp)->fs;
      pthread_mutex_lock(&fs->mu);
      fs->refs++;
      pthread_mutex_unlock(&fs->mu);
      pthread_mutex_unlock(&g_fr_mu);
      return fs;
    }
    if ((*pp)->lid == lid && t && memcmp(&(*pp)->tuple, t, sizeof(*t)) == 0) {
      PionMacFrNode *hit = *pp;
      PionMacFrState *fs = hit->fs;
      *pp = hit->next;
      pthread_mutex_unlock(&g_fr_mu);
      free(hit);
      return fs;
    }
    pp = &(*pp)->next;
  }
  pthread_mutex_unlock(&g_fr_mu);
  return NULL;
}

static void mac_snapshot_tx_base_locked(PionMacConn *c) {
  if (!c->fr) {
    return;
  }
  pthread_mutex_lock(&c->fr->mu);
  c->tx_base_recs = c->fr->app_recs;
  c->tx_base_cipher = c->fr->app_cipher_bytes;
  c->tx_base_done = c->fr->done_recs;
  c->tx_base_room = c->fr->done_room;
  pthread_mutex_unlock(&c->fr->mu);
}

static uint32_t mac_tcp_unacked_bytes(nw_connection_t conn) {
  nw_protocol_definition_t tcp_def = nw_protocol_copy_tcp_definition();
  if (!tcp_def) {
    return UINT32_MAX;
  }
  nw_protocol_metadata_t meta = nw_connection_copy_protocol_metadata(conn, tcp_def);
  nw_release(tcp_def);
  if (!meta) {
    return UINT32_MAX;
  }
  uint32_t unacked = nw_tcp_get_available_send_buffer(meta);
  nw_release(meta);
  return unacked;
}

static void mac_ask_release(PionMacAsk *a) {
  if (a && __atomic_sub_fetch(&a->refs, 1, __ATOMIC_ACQ_REL) == 0) {
    dispatch_release(a->done);
    free(a);
  }
}

/* Whether TCP has everything that the framer passed on, `passed` bytes so far.
 * What it has not taken shows nowhere: its send buffer can be empty for a moment
 * with the next bytes still above it. Those follow as soon as the connection's
 * own queue gets to run. A data transfer report is collected on that queue, too,
 * so with nothing left above TCP one that starts while TCP is empty says that
 * nothing was sent. It has to do so a few times in a row.
 *
 * The totals in the reports cannot tell. A probe of the peer's closed window is
 * missing among the bytes sent, but its byte can count as sent again, so after a
 * slow peer the total stays a few bytes short for ever.
 *
 * Waits 5 ms at most: a later answer counts in the next call. */
static int mac_tcp_idle(PionMacConn *c, uint64_t passed) {
  if (c->tcp_idle_at != passed) {
    c->tcp_idle_at = passed;
    c->tcp_idle = 0;
  }
  dispatch_time_t until = dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_MSEC);
  while (c->tcp_idle < PION_MAC_IDLE_REPORTS) {
    PionMacAsk *a = c->tcp_ask;
    if (!a) {
      uint32_t unacked = mac_tcp_unacked_bytes(c->conn);
      if (unacked == UINT32_MAX) {
        return 1; /* no TCP to ask */
      }
      a = unacked == 0 ? (PionMacAsk *)calloc(1, sizeof(PionMacAsk)) : NULL;
      if (!a) {
        c->tcp_idle = 0;
        return 0;
      }
      /* Documented for a connection up to the ready state only. */
      nw_data_transfer_report_t rep = nw_connection_create_new_data_transfer_report(c->conn);
      if (!rep) {
        free(a);
        return 1; /* no TCP to ask */
      }
      a->refs = 2;
      a->done = dispatch_semaphore_create(0);
      c->tcp_ask = a;
      nw_data_transfer_report_collect(rep, c->queue, ^(nw_data_transfer_report_t r) {
        a->sent = nw_data_transfer_report_get_sent_transport_byte_count(r, NW_ALL_PATHS);
        dispatch_semaphore_signal(a->done);
        mac_ask_release(a);
      });
      nw_release(rep);
    }
    if (dispatch_semaphore_wait(a->done, until) != 0) {
      return 0;
    }
    c->tcp_idle = a->sent == 0 ? c->tcp_idle + 1 : 0;
    c->tcp_ask = NULL;
    mac_ask_release(a);
  }
  return 1;
}

/* How much of what was written the peer's system does not have yet: 0 when it
 * acknowledged everything, or when nothing can be told. Above 0 it is an
 * estimate that goes down as the peer takes data: bytes in TCP's send buffer
 * that were not sent yet count twice, and without a relay the system brings
 * its numbers up to date only every few milliseconds.
 *
 * The sum, from top to bottom: what TLS has not sent on, what the socket below
 * has not taken, and what is not acknowledged there. That socket is the TCP of
 * Network.framework, or the caller's own one behind the relay.
 *
 * For the thread that closes, after the last write; `c->mu` is not held. */
static int64_t mac_undelivered_bytes(PionMacConn *c) {
  PionMacFrState *fs = c->fr;
  uint64_t in_tls = 0, passed = 0;
  if (fs) {
    pthread_mutex_lock(&fs->mu);
    if (fs->attached) {
      passed = fs->bytes;
      if (c->tx_rec_overhead >= 0) {
        uint64_t recs = fs->app_recs - c->tx_base_recs;
        uint64_t plain = fs->app_cipher_bytes - c->tx_base_cipher - recs * (uint64_t)c->tx_rec_overhead;
        in_tls = plain < c->tx_plain_bytes ? c->tx_plain_bytes - plain : 0;
      } else {
        /* The padding hides how much a CBC record holds. TLS makes records of
         * 16 KB from each write, so their number tells, with the most they can
         * hold against records that are smaller than that after all. */
        uint64_t recs = fs->done_recs - c->tx_base_done;
        uint64_t room = fs->done_room - c->tx_base_room;
        in_tls = room < c->tx_plain_bytes ? c->tx_plain_bytes - room : recs < c->tx_recs;
      }
    }
    pthread_mutex_unlock(&fs->mu);
  }
  if (c->has_relay) {
    if (__atomic_load_n(&c->relay->out_err, __ATOMIC_ACQUIRE)) {
      return 0; /* the peer takes no more */
    }
    uint64_t sent = __atomic_load_n(&c->relay->sent, __ATOMIC_ACQUIRE);
    int unacked = fd_unacked_bytes(c->relay->user_fd);
    /* With the connection gone the relay may stop with bytes in hand, and
     * `sent` then never reaches `passed`. */
    return unacked < 0 ? 0 : (int64_t)(in_tls + (passed > sent ? passed - sent : 0)) + unacked;
  }
  uint64_t missing = in_tls == 0 && passed > 0 && !mac_tcp_idle(c, passed);
  uint32_t unacked = mac_tcp_unacked_bytes(c->conn);
  return (int64_t)(in_tls + missing) + (unacked == UINT32_MAX ? 0 : unacked);
}

static void mac_detach_framer(PionMacConn *c) {
  if (c->fr) {
    fr_map_remove_ptr(c->fr);
    fr_state_release(c->fr);
    c->fr = NULL;
  }
}

/* Forward inbound bytes explicitly during the handshake: under concurrent load
 * on macOS Network.framework (15.8.3 and 27.3), pass_through_input can stall
 * handshakes; mac_fr_pass_input_async switches to pass-through once ready. */
static void mac_framer_forward_input(nw_framer_t fr) {
  nw_framer_set_input_handler(fr, ^size_t(nw_framer_t f) {
    for (;;) {
      __block size_t got = 0;
      __block bool ic_seen = false;
      bool ok = nw_framer_parse_input(
          f, 1, 65536, NULL, ^size_t(uint8_t *buf, size_t blen, bool is_complete) {
            (void)buf;
            got = blen;
            ic_seen = is_complete;
            return 0;
          });
      if (!ok || (got == 0 && !ic_seen)) {
#ifdef PION_TLS_TEST
        if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED)) {
          pthread_mutex_lock(&g_diag_mu);
          g_diag_fr_calls++;
          if (!ok && !ic_seen) {
            g_diag_fr_eagain++;
          } else if (g_diag_fr_ev_cnt < 16) {
            DiagFrEv fe = {diag_now_us(), ok ? 1 : 0, got, ic_seen ? 1 : 0, -1, g_diag_fr_bytes};
            g_diag_fr_ev[g_diag_fr_ev_cnt++] = fe;
          }
          pthread_mutex_unlock(&g_diag_mu);
        }
#endif
        return 1;
      }
      nw_framer_message_t msg = nw_framer_message_create(f);
      bool delivered = nw_framer_deliver_input_no_copy(f, got, msg, ic_seen);
      nw_release(msg);
#ifdef PION_TLS_TEST
      if (__atomic_load_n(&g_diag_on, __ATOMIC_RELAXED)) {
        pthread_mutex_lock(&g_diag_mu);
        g_diag_fr_calls++;
        g_diag_fr_chunks++;
        if (ic_seen) {
          g_diag_fr_ic_cnt++;
        }
        DiagFrEv fe = {diag_now_us(), ok ? 1 : 0, got, ic_seen ? 1 : 0, delivered ? 1 : 0, g_diag_fr_bytes};
        g_diag_fr_tail[g_diag_fr_tail_idx] = fe;
        g_diag_fr_tail_idx = (g_diag_fr_tail_idx + 1) % 8;
        if ((ic_seen || !delivered || got == 0) && g_diag_fr_ev_cnt < 16) {
          g_diag_fr_ev[g_diag_fr_ev_cnt++] = fe;
        }
        g_diag_fr_bytes += got;
        pthread_mutex_unlock(&g_diag_mu);
      }
#endif
      if (!delivered) {
        return 1;
      }
      if (ic_seen) {
        return 0;
      }
    }
  });
}

/* TLS over the tracking framer over TCP. Forward inbound bytes explicitly
 * during the handshake (avoids Network.framework's handshake stall), then
 * switch to pass-through on ready so bulk reads never queue framer msgs. */
static nw_parameters_t mac_tls_params(uint64_t lid, nw_protocol_options_t tls_opts) {
  nw_protocol_definition_t fr_def = nw_framer_create_definition(
      "pion.tls.drain",
      NW_FRAMER_CREATE_FLAGS_DEFAULT,
      ^nw_framer_start_result_t(nw_framer_t fr) {
        mac_framer_forward_input(fr);
        PionMacTuple tuple;
        int has_tuple = mac_tuple_from_framer(fr, &tuple);
        PionMacFrState *fs = fr_map_claim(lid, has_tuple ? &tuple : NULL);
        if (!fs) {
          /* Fail open: pass outbound bytes straight through without tracking. */
          nw_framer_set_output_handler(
              fr, ^(nw_framer_t f, nw_framer_message_t msg, size_t len, bool ic) {
                (void)msg;
                (void)ic;
                nw_framer_write_output_no_copy(f, len);
              });
          return nw_framer_start_result_ready;
        }
        pthread_mutex_lock(&fs->mu);
        fs->attached = 1;
        nw_framer_t prev = NULL;
        if (!fs->rx_pass) {
          prev = fs->framer;
          nw_retain(fr);
          fs->framer = fr;
        }
        pthread_mutex_unlock(&fs->mu);
        if (prev) nw_release(prev);
        /* Of this framer alone: a client may race several addresses. */
        __block PionMacFrParse ps = {{0}, 0, 0, 0, 0, 0};
        nw_framer_set_output_handler(
            fr, ^(nw_framer_t f, nw_framer_message_t msg, size_t len, bool is_complete) {
              (void)msg;
              (void)is_complete;
              size_t rem = len;
              while (rem > 0) {
                __block size_t chunk = 0;
                bool ok = nw_framer_parse_output(
                    f, 1, rem, NULL, ^size_t(uint8_t *buf, size_t blen, bool ic) {
                      (void)ic;
                      if (blen > 0) {
                        size_t take = blen > rem ? rem : blen;
                        pthread_mutex_lock(&fs->mu);
                        fr_feed_bytes(fs, &ps, buf, take);
                        pthread_mutex_unlock(&fs->mu);
                        chunk = take;
                      }
                      return 0;
                    });
                if (!ok || chunk == 0) {
                  nw_framer_write_output_no_copy(f, rem);
                  break;
                }
                nw_framer_write_output_no_copy(f, chunk);
                rem -= chunk;
              }
            });
        nw_framer_set_cleanup_handler(fr, ^(nw_framer_t f) {
          pthread_mutex_lock(&fs->mu);
          nw_framer_t old = fs->framer == f ? fs->framer : NULL;
          if (old) fs->framer = NULL;
          pthread_mutex_unlock(&fs->mu);
          if (old) nw_release(old);
          fr_state_release(fs);
        });
        return nw_framer_start_result_ready;
      });

  nw_parameters_configure_protocol_block_t configure_tcp = ^(nw_protocol_options_t tcp_options) {
    nw_tcp_options_set_no_delay(tcp_options, true);
  };
  nw_parameters_t params = nw_parameters_create_secure_tcp(
      NW_PARAMETERS_DISABLE_PROTOCOL, configure_tcp);
  nw_protocol_stack_t stack = nw_parameters_copy_default_protocol_stack(params);
  if (fr_def) {
    nw_protocol_options_t fr_opts = nw_framer_create_options(fr_def);
    nw_protocol_stack_prepend_application_protocol(stack, fr_opts);
    nw_release(fr_opts);
    nw_release(fr_def);
  }
  nw_protocol_stack_prepend_application_protocol(stack, tls_opts);
  nw_release(stack);
  return params;
}

#if TARGET_OS_IPHONE
/* Server side: not on iOS (SecIdentityCreate is macOS-only); clients only.   */

int64_t pion_tls_listen_ex(const char *host, int32_t port, const char *cert_pem, const char *key_pem,
                         const char *alpn_csv, int32_t *out_fd, int32_t *out_port, char *err_buf, int32_t err_cap) {
  if (!fw_ready(err_buf, err_cap)) {
    if (out_fd) {
      *out_fd = -1;
    }
    return 0;
  }
  (void)host; (void)port; (void)cert_pem; (void)key_pem; (void)alpn_csv;
  if (out_fd) *out_fd = -1;
  if (out_port) *out_port = 0;
  set_err(err_buf, err_cap, "unsupported: no TLS server on iOS");
  return 0;
}

int64_t pion_tls_listen(const char *host, int32_t port, const char *cert_pem, const char *key_pem, int32_t *out_fd,
                      int32_t *out_port, char *err_buf, int32_t err_cap) {
  if (!fw_ready(err_buf, err_cap)) {
    if (out_fd) {
      *out_fd = -1;
    }
    return 0;
  }
  return pion_tls_listen_ex(host, port, cert_pem, key_pem, NULL, out_fd, out_port, err_buf, err_cap);
}

void *pion_tls_accept(int64_t id, int32_t *out_fd, char *sni_buf, int32_t sni_cap, char *err_buf, int32_t err_cap) {
  if (!fw_ready(err_buf, err_cap)) {
    if (out_fd) {
      *out_fd = -1;
    }
    return NULL;
  }
  (void)id; (void)sni_buf; (void)sni_cap;
  if (out_fd) *out_fd = -1;
  set_err(err_buf, err_cap, "unsupported: no TLS server on iOS");
  return NULL;
}

void pion_tls_listener_close(int64_t id) { (void)id; }
#else
/* ------------------------------------------------------------------------- */
/* Server side: nw_listener + in-memory SecIdentityCreate                    */
/* ------------------------------------------------------------------------- */

typedef struct PendingConnNode {
  nw_connection_t conn;
  PionMacFrState *fr;
  struct PendingConnNode *next;
} PendingConnNode;

/* How many connections may wait for `pion_tls_accept`, as in the `listen` of the
 * other backends. The system takes every connection for the program otherwise.
 * It holds 128 more itself, and resets what comes after those. */
#define MAC_LISTEN_BACKLOG 128
/* Headroom above MAC_LISTEN_BACKLOG for connections Network.framework already
 * dispatched before a queued limit update runs, so normal bursts are not reset
 * while the worst case (4 active + 160 queued + 128 kernel) stays under 300. */
#define MAC_LISTEN_HARD_CAP (MAC_LISTEN_BACKLOG + 32)

typedef struct {
  PionTlsListenerRef ref; /* first: see tls_listener_reg.h */
  nw_listener_t listener;
  dispatch_queue_t queue;
  pthread_mutex_t mu;
  pthread_cond_t cv;
  uint64_t fr_lid;
  int ready;
  int failed;
  int cancelled;
  int closed;
  char err[256];
  PendingConnNode *head;
  PendingConnNode *tail;
  int queued;
  PionMacConn *handshakes;
} PionMacListener;

static void close_listener(PionMacListener *l);

static int mac_tuple_from_conn(nw_connection_t conn, PionMacTuple *out) {
  memset(out, 0, sizeof(*out));
  nw_endpoint_t re = nw_connection_copy_endpoint(conn);
  nw_path_t path = nw_connection_copy_current_path(conn);
  nw_endpoint_t le = path ? nw_path_copy_effective_local_endpoint(path) : NULL;
  int ok = mac_ep_half(le, out->local_addr, &out->local_port, &out->local_fam) &&
           mac_ep_half(re, out->remote_addr, &out->remote_port, &out->remote_fam);
  if (le) nw_release(le);
  if (path) nw_release(path);
  if (re) nw_release(re);
  return ok;
}

int64_t pion_tls_listen_ex(
    const char *host,
    int32_t port,
    const char *cert_pem,
    const char *key_pem,
    const char *alpn_csv,
    int32_t *out_fd,
    int32_t *out_port,
    char *err_buf,
    int32_t err_cap) {
  if (!fw_ready(err_buf, err_cap)) {
    if (out_fd) {
      *out_fd = -1;
    }
    return 0;
  }
  pthread_once(&g_sigpipe_once, ignore_sigpipe);
  if (out_fd) {
    *out_fd = -1;
  }
  if (out_port) {
    *out_port = 0;
  }
  if (validate_alpn_csv(alpn_csv, err_buf, err_cap) != 0) {
    return 0;
  }

  char detail[256] = {0};
  CFMutableArrayRef certs = load_pem_certificates(cert_pem, detail, sizeof(detail));
  if (!certs) {
    set_err(err_buf, err_cap, "loading certificate chain `%s` failed: %s", cert_pem, detail);
    return 0;
  }

  detail[0] = '\0';
  SecKeyRef priv_key = load_pem_private_key(key_pem, detail, sizeof(detail));
  if (!priv_key) {
    CFRelease(certs);
    set_err(err_buf, err_cap, "loading private key `%s` failed: %s", key_pem, detail);
    return 0;
  }

  SecCertificateRef leaf = (SecCertificateRef)CFArrayGetValueAtIndex(certs, 0);
  if (!cert_matches_private_key(leaf, priv_key)) {
    CFRelease(priv_key);
    CFRelease(certs);
    set_err(err_buf, err_cap, "private key `%s` does not match certificate `%s`", key_pem, cert_pem);
    return 0;
  }

  SecIdentityRef identity = SecIdentityCreate(NULL, leaf, priv_key);
  CFRelease(priv_key);
  if (!identity) {
    CFRelease(certs);
    set_err(err_buf, err_cap, "private key `%s` does not match certificate `%s`", key_pem, cert_pem);
    return 0;
  }

  sec_identity_t sec_id = NULL;
  CFIndex ncerts = CFArrayGetCount(certs);
  if (ncerts > 1) {
    CFMutableArrayRef extras = CFArrayCreateMutable(NULL, ncerts - 1, &kCFTypeArrayCallBacks);
    for (CFIndex i = 1; i < ncerts; i++) {
      CFArrayAppendValue(extras, CFArrayGetValueAtIndex(certs, i));
    }
    sec_id = sec_identity_create_with_certificates(identity, extras);
    CFRelease(extras);
  } else {
    sec_id = sec_identity_create(identity);
  }
  CFRelease(identity);
  CFRelease(certs);
  if (!sec_id) {
    set_err(err_buf, err_cap, "sec_identity_create failed");
    return 0;
  }

  char *alpn_copy = (alpn_csv && alpn_csv[0]) ? strdup(alpn_csv) : NULL;
  PionMacListener *l = (PionMacListener *)calloc(1, sizeof(PionMacListener));
  if (!l) {
    free(alpn_copy);
    sec_release(sec_id);
    set_err(err_buf, err_cap, "out of memory");
    return 0;
  }
  pthread_mutex_init(&l->mu, NULL);
  pthread_cond_init(&l->cv, NULL);
  uint64_t lid = fr_next_lid();
  l->fr_lid = lid;
  l->queue = dispatch_queue_create("pion.tls.listener", DISPATCH_QUEUE_SERIAL);

  nw_protocol_options_t tls_opts = nw_tls_create_options();
  sec_protocol_options_t sec_opts = nw_tls_copy_sec_protocol_options(tls_opts);
  sec_protocol_options_set_local_identity(sec_opts, sec_id);
  sec_protocol_options_set_min_tls_protocol_version(sec_opts, tls_protocol_version_TLSv12);
  sec_protocol_options_set_max_tls_protocol_version(sec_opts, tls_protocol_version_TLSv13);
  if (alpn_copy) {
    add_alpn_csv(sec_opts, alpn_copy);
  }
  sec_release(sec_opts);
  nw_parameters_t params = mac_tls_params(lid, tls_opts);
  nw_release(tls_opts);
  free(alpn_copy);
  sec_release(sec_id);

  nw_parameters_set_reuse_local_address(params, true);
  char port_str[16];
  snprintf(port_str, sizeof(port_str), "%d", (int)port);
  const char *bind_host = (host && host[0]) ? host : "0.0.0.0";
  nw_endpoint_t ep = nw_endpoint_create_host(bind_host, port_str);
  nw_parameters_set_local_endpoint(params, ep);
  nw_release(ep);

  nw_listener_t listener = nw_listener_create(params);
  nw_release(params);
  if (!listener) {
    if (l->queue) {
      dispatch_release(l->queue);
    }
    pthread_cond_destroy(&l->cv);
    pthread_mutex_destroy(&l->mu);
    free(l);
    set_err(err_buf, err_cap, "listen on %s:%d failed: nw_listener_create failed", bind_host, (int)port);
    return 0;
  }
  l->listener = listener;

  nw_listener_set_queue(l->listener, l->queue);
  nw_listener_set_state_changed_handler(l->listener, ^(nw_listener_state_t state, nw_error_t error) {
    pthread_mutex_lock(&l->mu);
    if (state == nw_listener_state_ready) {
      l->ready = 1;
      pthread_cond_broadcast(&l->cv);
    } else if (state == nw_listener_state_failed) {
      l->failed = 1;
      if (error) {
        snprintf(
            l->err,
            sizeof(l->err),
            "domain=%d code=%d",
            (int)nw_error_get_error_domain(error),
            (int)nw_error_get_error_code(error));
      } else {
        copy_cstr("listener failed", l->err, (int32_t)sizeof(l->err));
      }
      pthread_cond_broadcast(&l->cv);
      nw_listener_cancel(l->listener);
    } else if (state == nw_listener_state_cancelled) {
      l->cancelled = 1;
      pthread_cond_broadcast(&l->cv);
    }
    pthread_mutex_unlock(&l->mu);
  });

  nw_listener_set_new_connection_handler(l->listener, ^(nw_connection_t new_conn) {
    pthread_mutex_lock(&l->mu);
    if (l->closed || l->cancelled || l->failed || l->queued >= MAC_LISTEN_HARD_CAP) {
      pthread_mutex_unlock(&l->mu);
      nw_connection_cancel(new_conn);
      return;
    }
    PendingConnNode *node = (PendingConnNode *)calloc(1, sizeof(PendingConnNode));
    if (!node) {
      pthread_mutex_unlock(&l->mu);
      nw_connection_cancel(new_conn);
      return;
    }
    PionMacTuple tuple;
    PionMacFrState *fs = mac_tuple_from_conn(new_conn, &tuple) ? fr_map_add(l->fr_lid, &tuple) : NULL;
    nw_retain(new_conn);
    node->conn = new_conn;
    node->fr = fs;
    l->queued++;
    if (l->tail) {
      l->tail->next = node;
      l->tail = node;
    } else {
      l->head = l->tail = node;
    }
    pthread_cond_signal(&l->cv);
    pthread_mutex_unlock(&l->mu);
  });

  nw_listener_set_new_connection_limit(l->listener, MAC_LISTEN_BACKLOG);
  nw_listener_start(l->listener);

  pthread_mutex_lock(&l->mu);
  while (!l->ready && !l->failed && !l->cancelled) {
    pthread_cond_wait(&l->cv, &l->mu);
  }
  int ok = l->ready && !l->failed && !l->cancelled;
  char lerr[256];
  copy_cstr(l->err, lerr, (int32_t)sizeof(lerr));
  pthread_mutex_unlock(&l->mu);

  if (!ok) {
    set_err(err_buf, err_cap, "listen on %s:%d failed: %s", bind_host, (int)port, lerr[0] ? lerr : "listener error");
    l->ref.users = 1;
    close_listener(l);
    return 0;
  }

  uint16_t bound = nw_listener_get_port(l->listener);
  if (out_port) {
    *out_port = (int32_t)bound;
  }
  return pion_tls_listener_add(&l->ref);
}

int64_t pion_tls_listen(
    const char *host,
    int32_t port,
    const char *cert_pem,
    const char *key_pem,
    int32_t *out_fd,
    int32_t *out_port,
    char *err_buf,
    int32_t err_cap) {
  if (!fw_ready(err_buf, err_cap)) {
    if (out_fd) {
      *out_fd = -1;
    }
    return 0;
  }
  return pion_tls_listen_ex(host, port, cert_pem, key_pem, NULL, out_fd, out_port, err_buf, err_cap);
}

static void retain_listener(PionMacListener *l) {
  pthread_mutex_lock(&g_pion_tls_listeners_mu);
  l->ref.users++;
  pthread_mutex_unlock(&g_pion_tls_listeners_mu);
}

static void free_listener(PionMacListener *l) {
  if (l->listener) {
    nw_release(l->listener);
  }
  if (l->queue) {
    dispatch_release(l->queue);
    l->queue = NULL;
  }
  pthread_cond_destroy(&l->cv);
  pthread_mutex_destroy(&l->mu);
  free(l);
}

static void *accept_on(PionMacListener *l, char *sni_buf, int32_t sni_cap, char *err_buf, int32_t err_cap) {
  pthread_mutex_lock(&l->mu);
  while (!l->head && !l->closed && !l->failed && !l->cancelled) {
    pthread_cond_wait(&l->cv, &l->mu);
  }
  if (!l->head || l->closed) {
    int closed = l->closed;
    pthread_mutex_unlock(&l->mu);
    set_err(err_buf, err_cap, closed ? "accept on closed listener" : "accept on listener failed: the system stopped it");
    return NULL;
  }
  PendingConnNode *node = l->head;
  l->head = node->next;
  if (!l->head) {
    l->tail = NULL;
  }
  l->queued--;
  pthread_mutex_unlock(&l->mu);

  /* Serialize limit updates onto l->queue so pending new_connection_handler
   * invocations run first and the update reads the latest l->queued instead of
   * missing in-flight connections already delivered to l->queue. Retain `ref`
   * outside l->mu because g_pion_tls_listeners_mu is a leaf lock. */
  if (l->queue) {
    retain_listener(l);
    dispatch_async(l->queue, ^{
      pthread_mutex_lock(&l->mu);
      if (!l->closed && !l->cancelled && !l->failed && l->listener) {
        nw_listener_set_new_connection_limit(
            l->listener, (uint32_t)(l->queued < MAC_LISTEN_BACKLOG ? MAC_LISTEN_BACKLOG - l->queued : 0));
      }
      pthread_mutex_unlock(&l->mu);
      if (pion_tls_listener_release(&l->ref)) {
        free_listener(l);
      }
    });
  }

  nw_connection_t raw_conn = node->conn;
  PionMacFrState *fr = node->fr;
  free(node);

  pthread_mutex_lock(&l->mu);
  int stopped = l->closed;
  pthread_mutex_unlock(&l->mu);
  if (stopped) {
    if (fr) {
      fr_map_remove_ptr(fr);
      fr_state_release(fr);
    }
    nw_connection_cancel(raw_conn);
    nw_release(raw_conn);
    set_err(err_buf, err_cap, "accept on closed listener");
    return NULL;
  }

  PionMacConn *c = (PionMacConn *)calloc(1, sizeof(PionMacConn));
  if (!c) {
    if (fr) {
      fr_map_remove_ptr(fr);
      fr_state_release(fr);
    }
    nw_connection_cancel(raw_conn);
    nw_release(raw_conn);
    set_err(err_buf, err_cap, "out of memory");
    return NULL;
  }
  pthread_mutex_init(&c->mu, NULL);
  pthread_cond_init(&c->cv, NULL);
  c->conn = raw_conn;
  c->tx_rec_overhead = -1;
  c->fr = fr;
  c->queue = dispatch_queue_create("pion.tls.server_conn", DISPATCH_QUEUE_SERIAL);

  pthread_mutex_lock(&l->mu);
  c->hs_stop = l->closed;
  c->hs_next = l->handshakes;
  l->handshakes = c;
  pthread_mutex_unlock(&l->mu);

  attach_state_handler(c);
  nw_connection_start(c->conn);

  int64_t deadline = mac_now_ms() + PION_TLS_ACCEPT_HANDSHAKE_MS;
  int64_t left = PION_TLS_ACCEPT_HANDSHAKE_MS;
  pthread_mutex_lock(&c->mu);
  while (!c->hs_done && !c->hs_stop && left > 0) {
    mac_cond_wait_ms(&c->cv, &c->mu, left);
    left = deadline - mac_now_ms();
  }
  int ok = c->hs_ok;
  if (!c->hs_done) {
    copy_cstr(c->hs_stop ? "failed: listener closed" : "timed out", c->hs_err, (int32_t)sizeof(c->hs_err));
  }
  int unfinished = !c->hs_done;
  char herr[256];
  copy_cstr(c->hs_err, herr, (int32_t)sizeof(herr));
  pthread_mutex_unlock(&c->mu);

  pthread_mutex_lock(&l->mu);
  PionMacConn **at = &l->handshakes;
  while (*at != c) {
    at = &(*at)->hs_next;
  }
  *at = c->hs_next;
  pthread_mutex_unlock(&l->mu);

  if (!ok) {
    set_err(err_buf, err_cap, "TLS server handshake %s%s", unfinished ? "" : "failed: ", herr[0] ? herr : "peer closed");
    destroy_conn(c);
    return NULL;
  }

  c->wake_token = pion_tls_wake_reg_add(c);
  if (c->wake_token == 0) {
    set_err(err_buf, err_cap, "out of memory");
    destroy_conn(c);
    return NULL;
  }
  copy_cstr(c->peer_sni, sni_buf, sni_cap);
  return c;
}

void *pion_tls_accept(
    int64_t id,
    int32_t *out_fd,
    char *sni_buf,
    int32_t sni_cap,
    char *err_buf,
    int32_t err_cap) {
  if (out_fd) {
    *out_fd = -1;
  }
  if (sni_buf && sni_cap > 0) {
    sni_buf[0] = '\0';
  }
  PionMacListener *l = (PionMacListener *)pion_tls_listener_acquire(id, 0);
  if (!l) {
    set_err(err_buf, err_cap, "accept on closed listener");
    return NULL;
  }
  void *c = accept_on(l, sni_buf, sni_cap, err_buf, err_cap);
  if (pion_tls_listener_release(&l->ref)) {
    free_listener(l);
  }
  return c;
}

/* Wakes the threads in `pion_tls_accept` without waiting for them: the last one to
 * leave frees the listener. */
static void close_listener(PionMacListener *l) {
  pthread_mutex_lock(&l->mu);
  l->closed = 1;
  pthread_cond_broadcast(&l->cv);
  for (PionMacConn *c = l->handshakes; c; c = c->hs_next) {
    pthread_mutex_lock(&c->mu);
    c->hs_stop = 1;
    pthread_cond_broadcast(&c->cv);
    pthread_mutex_unlock(&c->mu);
  }
  pthread_mutex_unlock(&l->mu);

  if (l->listener) {
    nw_listener_cancel(l->listener);
    pthread_mutex_lock(&l->mu);
    while (!l->cancelled) {
      pthread_cond_wait(&l->cv, &l->mu);
    }
    pthread_mutex_unlock(&l->mu);
  }
  pthread_mutex_lock(&l->mu);
  while (l->head) {
    PendingConnNode *n = l->head;
    l->head = n->next;
    if (n->fr) {
      fr_map_remove_ptr(n->fr);
      fr_state_release(n->fr);
    }
    nw_connection_cancel(n->conn);
    nw_release(n->conn);
    free(n);
  }
  l->tail = NULL;
  pthread_mutex_unlock(&l->mu);
  if (pion_tls_listener_release(&l->ref)) {
    free_listener(l);
  }
}

void pion_tls_listener_close(int64_t id) {
  PionMacListener *l = (PionMacListener *)pion_tls_listener_acquire(id, 1);
  if (l) {
    close_listener(l);
  }
}

#endif

void pion_tls_android_set_vm(void *vm) {
  (void)vm;
}
