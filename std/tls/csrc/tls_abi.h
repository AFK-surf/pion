#ifndef PION_TLS_ABI_H
#define PION_TLS_ABI_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

const char *pion_tls_version(void);

void *pion_tls_connect(
    const char *host,
    int32_t port,
    int32_t verify_cert,
    int32_t *out_fd,
    char *err_buf,
    int32_t err_cap);

void *pion_tls_connect_ex(
    const char *host,
    int32_t port,
    int32_t verify_cert,
    int32_t connect_timeout_ms,
    const char *alpn_csv,
    int32_t *out_fd,
    char *err_buf,
    int32_t err_cap);

void *pion_tls_wrap_fd(
    int32_t fd,
    const char *host,
    int32_t verify_cert,
    char *err_buf,
    int32_t err_cap);

/* pion_tls_wrap_fd with a handshake deadline (`timeout_ms` > 0), ALPN and the
 * peer's port (session cache key, error messages). Same fd ownership as
 * pion_tls_wrap_fd: owned by the connection on success, left to the caller
 * on failure in the state it came in (file status flags restored; Schannel
 * hands it back blocking once it has switched it). Verification with an
 * empty host fails at once. */
void *pion_tls_wrap_fd_ex(
    int32_t fd,
    const char *host,
    int32_t port,
    int32_t verify_cert,
    int32_t timeout_ms,
    const char *alpn_csv,
    char *err_buf,
    int32_t err_cap);

/* A one-operation cancellation token. Finish detaches the operation and
 * reports whether the token has been signalled. The owner releases it after
 * the operation finishes and once no thread can signal it. */
int64_t pion_tls_cancel_open(void);
void pion_tls_cancel_close(int64_t token);
void pion_tls_cancel_signal(int64_t token);
int32_t pion_tls_cancel_finish(int64_t token);
int32_t pion_tls_cancel_write_start(int64_t token, void *h);
void *pion_tls_native_connect_cancel(
    const char *host, int32_t port, int32_t verify_cert, int32_t timeout_ms,
    const char *alpn_csv, int32_t *out_fd, char *err_buf, int32_t err_cap, int64_t token);
void *pion_tls_wrap_fd_cancel(
    int32_t fd, const char *host, int32_t port, int32_t verify_cert, int32_t timeout_ms,
    const char *alpn_csv, char *err_buf, int32_t err_cap, int64_t token);

/* 1 when the backend's own connect (pion_tls_connect_ex) uses the platform's
 * connection establishment and pion_tls_wrap_fd relays through a loopback
 * thread (Apple Network.framework); 0 when both run over a plain socket. */
int32_t pion_tls_native_connect(void);

/* 0 when the backend can make a client connection with `verify_cert` now
 * (its library loaded, the platform ready, the mode supported), else -1 with
 * the reason in err_buf. Called before any DNS, socket or fd operation. */
int32_t pion_tls_client_ready(int32_t verify_cert, char *err_buf, int32_t err_cap);

/* Test hook (macOS): make the load of `sym` fail; -1 elsewhere or too late. */
int32_t pion_tls_test_fail_load(const char *sym);

int32_t pion_tls_protocol(void *h, char *buf, int32_t cap);
int32_t pion_tls_cipher(void *h, char *buf, int32_t cap);
int32_t pion_tls_peer_sni(void *h, char *buf, int32_t cap);
int32_t pion_tls_alpn(void *h, char *buf, int32_t cap);
int32_t pion_tls_set_timeout(void *h, int32_t read_timeout_ms, int32_t write_timeout_ms);

int32_t pion_tls_write(
    void *h,
    const uint8_t *data,
    int32_t len,
    char *err_buf,
    int32_t err_cap);

/* timeout_ms: > 0 per-call ms, 0 use connection write_timeout_ms, < 0 wait forever. */
int32_t pion_tls_write_ex(
    void *h,
    const uint8_t *data,
    int32_t len,
    int32_t timeout_ms,
    char *err_buf,
    int32_t err_cap);

int32_t pion_tls_read(void *h, uint8_t *buf, int32_t max_bytes);

/* Return values: > 0 bytes read, 0 clean EOF, -2 timeout, -3 woken by
 * pion_tls_wake, -1 error (err_buf).
 * timeout_ms: > 0 per-call ms, 0 use connection read_timeout_ms, < 0 wait forever. */
int32_t pion_tls_read_ex(
    void *h,
    uint8_t *buf,
    int32_t max_bytes,
    int32_t timeout_ms,
    char *err_buf,
    int32_t err_cap);

/* The last read or write's transport error. Returns the std/ioerr kind
 * (0 when absent); out_code receives the native code, or 0 for truncation. */
int32_t pion_tls_last_io_error(void *h, int32_t *out_code);

/* Interrupts a blocked (or upcoming) pion_tls_read_ex with -3 (Woken) without
 * closing or corrupting the TLS connection or losing buffered data. Checked at
 * pion_tls_read_ex entry (before draining buffered/socket data) and during
 * blocking waits so a continuous inbound stream cannot starve wakeups. Safe to
 * call from another thread while pion_tls_read_ex runs (caller must synchronize
 * with pion_tls_close, or use pion_tls_wake_token). Does not interrupt
 * pion_tls_write_ex. Returns 0 on success, -1 on error. */
int32_t pion_tls_wake(void *h);

/* Generation-tagged wake token for UAF-free cross-thread wakeups without
 * holding a raw pointer. `pion_tls_wake_token_of(h)` returns a positive token
 * for an open connection (0 on NULL); `pion_tls_wake_token(token)` signals the
 * connection if it is still open and returns 0, or -1 once closed. */
int64_t pion_tls_wake_token_of(void *h);
int32_t pion_tls_wake_token(int64_t token);

void pion_tls_close(void *h);

/* The number of the listener, 0 on failure. Any thread may use it. Programs that
 * call these functions from C hold it as the `void *` it was before. */
int64_t pion_tls_listen(
    const char *host,
    int32_t port,
    const char *cert_pem,
    const char *key_pem,
    int32_t *out_fd,
    int32_t *out_port,
    char *err_buf,
    int32_t err_cap);

int64_t pion_tls_listen_ex(
    const char *host,
    int32_t port,
    const char *cert_pem,
    const char *key_pem,
    const char *alpn_csv,
    int32_t *out_fd,
    int32_t *out_port,
    char *err_buf,
    int32_t err_cap);

/* What a client has for the whole handshake, however many pieces it arrives in. */
#define PION_TLS_ACCEPT_HANDSHAKE_MS 10000

/* Several threads may wait on one listener. An error that starts with `accept` is
 * about the listener; any other one is about one connection, and the listener
 * stays usable. */
void *pion_tls_accept(
    int64_t id,
    int32_t *out_fd,
    char *sni_buf,
    int32_t sni_cap,
    char *err_buf,
    int32_t err_cap);

/* Wakes every thread in `pion_tls_accept`, and does not wait for them. */
void pion_tls_listener_close(int64_t id);

void pion_tls_android_set_vm(void *vm);

#ifdef __cplusplus
}
#endif

#endif
