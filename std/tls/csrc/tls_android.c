/*
 * TLS on Android: system-native TLS 1.2/1.3 via javax.net.ssl.SSLEngine
 * (Conscrypt on Android) over POSIX sockets through JNI, matching tls_abi.h.
 *
 * The Android NDK ships no TLS library, so this shim drives Java's sans-IO
 * SSLEngine directly over the raw socket descriptor:
 *   - Uses Android's system trust store (and any app Network Security Config),
 *     or an exclusive in-memory KeyStore when `SSL_CERT_FILE` is set.
 *   - Enforces TLS 1.2 minimum, SNI (for DNS hostnames), and HTTPS endpoint
 *     identification (plus Android's default HostnameVerifier on device).
 *   - Performs socket I/O directly in C so `shutdown(2)` on the descriptor
 *     immediately unblocks a pending `pion_tls_read`.
 *   - Client only: `pion_tls_listen` / `pion_tls_accept` return an explicit
 *     unsupported error.
 *
 * JavaVM resolution order:
 *   1. Explicit pointer registered via `pion_tls_android_set_vm(vm)`.
 *   2. Weak fallback symbol `invar_android_vm()` when linked into an Invar
 *      Android host.
 */
#define _POSIX_C_SOURCE 200809L

#include "tls_abi.h"
#include "tls_linger.h"
#include "tls_wake_reg.h"
#include "pion_ioerr.h"

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <jni.h>
#include <netdb.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/time.h>
#ifdef __linux__
#include <sys/eventfd.h>
#endif
#include <time.h>
#include <unistd.h>

/* Android NDK AttachCurrentThread takes JNIEnv**; standard JDK takes void**. */
#ifdef __ANDROID__
#define PION_JNI_ENV_OUT(p) (p)
#else
#define PION_JNI_ENV_OUT(p) ((void **)(p))
#endif

#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#define PION_NEED_SIGPIPE_IGNORE 1
#endif

#if defined(__APPLE__)
/* Host-JDK tests on macOS do not link Invar; resolve only via set_vm(). */
#elif defined(__GNUC__) || defined(__clang__)
__attribute__((weak)) extern JavaVM *invar_android_vm(void);
#endif

static JavaVM *g_pion_tls_vm = NULL;

void pion_tls_android_set_vm(void *vm) {
  __atomic_store_n(&g_pion_tls_vm, (JavaVM *)vm, __ATOMIC_RELEASE);
}

static JavaVM *resolve_vm(void) {
  JavaVM *vm = __atomic_load_n(&g_pion_tls_vm, __ATOMIC_ACQUIRE);
  if (vm) return vm;
#if !defined(__APPLE__) && (defined(__GNUC__) || defined(__clang__))
  if (invar_android_vm) return invar_android_vm();
#endif
  return NULL;
}

#ifdef PION_NEED_SIGPIPE_IGNORE
static pthread_once_t g_sigpipe_once = PTHREAD_ONCE_INIT;

static void ignore_sigpipe(void) {
  signal(SIGPIPE, SIG_IGN);
}
#endif

static void set_err(char *buf, int32_t cap, const char *fmt, ...) {
  if (!buf || cap <= 0) return;
  va_list ap;
  va_start(ap, fmt);
  vsnprintf(buf, (size_t)cap, fmt, ap);
  va_end(ap);
  buf[cap - 1] = '\0';
}

static int32_t copy_cstr(const char *src, char *buf, int32_t cap) {
  if (!buf || cap <= 0) return 0;
  if (!src) {
    buf[0] = '\0';
    return 0;
  }
  size_t len = strlen(src);
  if (len >= (size_t)cap) len = (size_t)cap - 1;
  memcpy(buf, src, len);
  buf[len] = '\0';
  return (int32_t)len;
}

/* ------------------------------------------------------------------------- */
/* JNI thread attachment and one-time class/method cache                     */
/* ------------------------------------------------------------------------- */

static pthread_key_t g_detach_key;
static pthread_once_t g_key_once = PTHREAD_ONCE_INIT;

static void detach_thread(void *p) {
  JavaVM *vm = (JavaVM *)p;
  if (vm) (*vm)->DetachCurrentThread(vm);
}

static void make_key(void) {
  pthread_key_create(&g_detach_key, detach_thread);
}

static JNIEnv *jenv(void) {
  JavaVM *vm = resolve_vm();
  if (!vm) return NULL;
  JNIEnv *env = NULL;
  jint rc = (*vm)->GetEnv(vm, (void **)&env, JNI_VERSION_1_6);
  if (rc == JNI_OK) return env;
  if (rc != JNI_EDETACHED) return NULL;
  JavaVMAttachArgs args = {JNI_VERSION_1_6, "pion tls", NULL};
  if ((*vm)->AttachCurrentThreadAsDaemon(vm, PION_JNI_ENV_OUT(&env), &args) != JNI_OK) {
    return NULL;
  }
  pthread_once(&g_key_once, make_key);
  pthread_setspecific(g_detach_key, vm);
  return env;
}

static struct {
  int ok;
  int failed;
  char err[160];
  jclass object, string, throwable, ctx, engine, params, result, session, buffer,
      runnable, list_cls, sni, hv_cls, android_build;
  jclass fis_cls, cf_cls, ks_cls, tmf_cls;
  jmethodID to_string;
  jmethodID ctx_default, ctx_get_inst, ctx_init, ctx_create_engine, ctx_provider;
  jmethodID eng_client_mode, eng_get_params, eng_set_params, eng_supported_protos,
      eng_set_enabled_protos, eng_begin, eng_hs, eng_wrap, eng_unwrap, eng_task,
      eng_session, eng_close_out, eng_get_alpn;
  jmethodID params_ident, params_server_names, params_set_alpn;
  jmethodID res_status, res_hs, res_consumed, res_produced;
  jmethodID enum_ordinal;
  jmethodID sess_protocol, sess_cipher, sess_packet, sess_app;
  jmethodID buf_set_position, buf_set_limit, buf_clear;
  jmethodID task_run;
  jmethodID list_singleton, sni_new;
  jmethodID hv_default, hv_verify;
  jmethodID fis_new, fis_close;
  jmethodID cf_get_inst, cf_gen_certs;
  jmethodID coll_iter, iter_has_next, iter_next;
  jmethodID ks_default_type, ks_get_inst, ks_load, ks_set_cert;
  jmethodID tmf_default_alg, tmf_get_inst, tmf_init, tmf_get_tms;
  char version[96];
} J;

static pthread_mutex_t g_jni_mu = PTHREAD_MUTEX_INITIALIZER;

static jclass global_class(JNIEnv *env, const char *name) {
  jclass c = (*env)->FindClass(env, name);
  if (!c) {
    (*env)->ExceptionClear(env);
    return NULL;
  }
  jclass g = (jclass)(*env)->NewGlobalRef(env, c);
  (*env)->DeleteLocalRef(env, c);
  return g;
}

static int exception_is(JNIEnv *env, jthrowable t, const char *name) {
  jclass cls = (*env)->FindClass(env, name);
  if (!cls) {
    (*env)->ExceptionClear(env);
    return 0;
  }
  int matches = (*env)->IsInstanceOf(env, t, cls);
  (*env)->DeleteLocalRef(env, cls);
  return matches;
}

static int describe_exception_kind(
    JNIEnv *env, char *buf, int32_t cap, const char *what, int32_t *io_kind) {
  if (!(*env)->ExceptionCheck(env)) return 0;
  jthrowable t = (*env)->ExceptionOccurred(env);
  (*env)->ExceptionClear(env);
  const char *msg = NULL;
  jstring s = t && J.to_string
                  ? (jstring)(*env)->CallObjectMethod(env, t, J.to_string)
                  : NULL;
  if ((*env)->ExceptionCheck(env)) {
    (*env)->ExceptionClear(env);
    s = NULL;
  }
  if (s) msg = (*env)->GetStringUTFChars(env, s, NULL);
  if (io_kind && t) {
    if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
    if (exception_is(env, t, "java/io/EOFException")) {
      *io_kind = PION_IOERR_UNEXPECTED_EOF;
    } else if (msg && exception_is(env, t, "java/net/SocketException")) {
      if (strstr(msg, "ECONNRESET") || strstr(msg, "Connection reset")) {
        *io_kind = PION_IOERR_CONNECTION_RESET;
      } else if (strstr(msg, "EPIPE") || strstr(msg, "Broken pipe")) {
        *io_kind = PION_IOERR_BROKEN_PIPE;
      } else if (strstr(msg, "ECONNABORTED") || strstr(msg, "Connection aborted")) {
        *io_kind = PION_IOERR_CONNECTION_ABORTED;
      }
    }
  }
  set_err(buf, cap, "%s: %s", what, msg ? msg : "java exception");
  if (msg) (*env)->ReleaseStringUTFChars(env, s, msg);
  if (s) (*env)->DeleteLocalRef(env, s);
  if (t) (*env)->DeleteLocalRef(env, t);
  return 1;
}

static int describe_exception(JNIEnv *env, char *buf, int32_t cap, const char *what) {
  return describe_exception_kind(env, buf, cap, what, NULL);
}

static int ensure_jni_init(char *err_buf, int32_t err_cap) {
  if (__atomic_load_n(&J.ok, __ATOMIC_ACQUIRE)) {
    return 1;
  }
  pthread_mutex_lock(&g_jni_mu);
  if (__atomic_load_n(&J.ok, __ATOMIC_RELAXED)) {
    pthread_mutex_unlock(&g_jni_mu);
    return 1;
  }
  if (J.failed) {
    set_err(err_buf, err_cap, "%s", J.err[0] ? J.err : "unsupported: no Java TLS");
    pthread_mutex_unlock(&g_jni_mu);
    return 0;
  }
  JNIEnv *env = jenv();
  if (!env) {
    /* Do not latch permanent failure: the host may call pion_tls_android_set_vm() later. */
    set_err(err_buf, err_cap, "unsupported: no Java VM in this process");
    pthread_mutex_unlock(&g_jni_mu);
    return 0;
  }
  if ((*env)->PushLocalFrame(env, 32) != 0) {
    (*env)->ExceptionClear(env);
    snprintf(J.err, sizeof J.err, "JNI out of memory");
    J.failed = 1;
    set_err(err_buf, err_cap, "%s", J.err);
    pthread_mutex_unlock(&g_jni_mu);
    return 0;
  }

#define CLS(f, n)                                                              \
  if (!(J.f = global_class(env, n))) {                                         \
    snprintf(J.err, sizeof J.err, "unsupported: Java class %s missing", n);    \
    goto fail;                                                                 \
  }
#define MID(f, c, n, s)                                                        \
  if (!(J.f = (*env)->GetMethodID(env, J.c, n, s))) {                          \
    (*env)->ExceptionClear(env);                                               \
    snprintf(J.err, sizeof J.err, "unsupported: Java method %s missing", n);   \
    goto fail;                                                                 \
  }
#define SMID(f, c, n, s)                                                       \
  if (!(J.f = (*env)->GetStaticMethodID(env, J.c, n, s))) {                    \
    (*env)->ExceptionClear(env);                                               \
    snprintf(J.err, sizeof J.err, "unsupported: Java method %s missing", n);   \
    goto fail;                                                                 \
  }

  CLS(object, "java/lang/Object");
  CLS(string, "java/lang/String");
  MID(to_string, object, "toString", "()Ljava/lang/String;");
  CLS(throwable, "java/lang/Throwable");
  CLS(ctx, "javax/net/ssl/SSLContext");
  CLS(engine, "javax/net/ssl/SSLEngine");
  CLS(params, "javax/net/ssl/SSLParameters");
  CLS(result, "javax/net/ssl/SSLEngineResult");
  CLS(session, "javax/net/ssl/SSLSession");
  CLS(buffer, "java/nio/Buffer");
  CLS(runnable, "java/lang/Runnable");
  CLS(list_cls, "java/util/Collections");
  CLS(sni, "javax/net/ssl/SNIHostName");
  CLS(hv_cls, "javax/net/ssl/HttpsURLConnection");
  CLS(fis_cls, "java/io/FileInputStream");
  CLS(cf_cls, "java/security/cert/CertificateFactory");
  CLS(ks_cls, "java/security/KeyStore");
  CLS(tmf_cls, "javax/net/ssl/TrustManagerFactory");

  SMID(ctx_default, ctx, "getDefault", "()Ljavax/net/ssl/SSLContext;");
  SMID(ctx_get_inst, ctx, "getInstance", "(Ljava/lang/String;)Ljavax/net/ssl/SSLContext;");
  MID(ctx_init, ctx, "init",
      "([Ljavax/net/ssl/KeyManager;[Ljavax/net/ssl/TrustManager;Ljava/security/SecureRandom;)V");
  MID(ctx_create_engine, ctx, "createSSLEngine", "(Ljava/lang/String;I)Ljavax/net/ssl/SSLEngine;");
  MID(ctx_provider, ctx, "getProvider", "()Ljava/security/Provider;");

  MID(eng_client_mode, engine, "setUseClientMode", "(Z)V");
  MID(eng_get_params, engine, "getSSLParameters", "()Ljavax/net/ssl/SSLParameters;");
  MID(eng_set_params, engine, "setSSLParameters", "(Ljavax/net/ssl/SSLParameters;)V");
  MID(eng_supported_protos, engine, "getSupportedProtocols", "()[Ljava/lang/String;");
  MID(eng_set_enabled_protos, engine, "setEnabledProtocols", "([Ljava/lang/String;)V");
  MID(eng_begin, engine, "beginHandshake", "()V");
  MID(eng_hs, engine, "getHandshakeStatus", "()Ljavax/net/ssl/SSLEngineResult$HandshakeStatus;");
  MID(eng_wrap, engine, "wrap", "(Ljava/nio/ByteBuffer;Ljava/nio/ByteBuffer;)Ljavax/net/ssl/SSLEngineResult;");
  MID(eng_unwrap, engine, "unwrap", "(Ljava/nio/ByteBuffer;Ljava/nio/ByteBuffer;)Ljavax/net/ssl/SSLEngineResult;");
  MID(eng_task, engine, "getDelegatedTask", "()Ljava/lang/Runnable;");
  MID(eng_session, engine, "getSession", "()Ljavax/net/ssl/SSLSession;");
  MID(eng_close_out, engine, "closeOutbound", "()V");

  MID(params_ident, params, "setEndpointIdentificationAlgorithm", "(Ljava/lang/String;)V");
  MID(params_server_names, params, "setServerNames", "(Ljava/util/List;)V");

  MID(res_status, result, "getStatus", "()Ljavax/net/ssl/SSLEngineResult$Status;");
  MID(res_hs, result, "getHandshakeStatus", "()Ljavax/net/ssl/SSLEngineResult$HandshakeStatus;");
  MID(res_consumed, result, "bytesConsumed", "()I");
  MID(res_produced, result, "bytesProduced", "()I");

  {
    jclass e = (*env)->FindClass(env, "java/lang/Enum");
    if (!e || !(J.enum_ordinal = (*env)->GetMethodID(env, e, "ordinal", "()I"))) {
      (*env)->ExceptionClear(env);
      snprintf(J.err, sizeof J.err, "unsupported: Enum.ordinal missing");
      goto fail;
    }
  }

  MID(sess_protocol, session, "getProtocol", "()Ljava/lang/String;");
  MID(sess_cipher, session, "getCipherSuite", "()Ljava/lang/String;");
  MID(sess_packet, session, "getPacketBufferSize", "()I");
  MID(sess_app, session, "getApplicationBufferSize", "()I");

  MID(buf_set_position, buffer, "position", "(I)Ljava/nio/Buffer;");
  MID(buf_set_limit, buffer, "limit", "(I)Ljava/nio/Buffer;");
  MID(buf_clear, buffer, "clear", "()Ljava/nio/Buffer;");

  MID(task_run, runnable, "run", "()V");
  SMID(list_singleton, list_cls, "singletonList", "(Ljava/lang/Object;)Ljava/util/List;");
  MID(sni_new, sni, "<init>", "(Ljava/lang/String;)V");
  SMID(hv_default, hv_cls, "getDefaultHostnameVerifier", "()Ljavax/net/ssl/HostnameVerifier;");
  {
    jclass v = (*env)->FindClass(env, "javax/net/ssl/HostnameVerifier");
    if (!v || !(J.hv_verify = (*env)->GetMethodID(
                    env, v, "verify", "(Ljava/lang/String;Ljavax/net/ssl/SSLSession;)Z"))) {
      (*env)->ExceptionClear(env);
      snprintf(J.err, sizeof J.err, "unsupported: HostnameVerifier.verify missing");
      goto fail;
    }
  }

  MID(fis_new, fis_cls, "<init>", "(Ljava/lang/String;)V");
  MID(fis_close, fis_cls, "close", "()V");
  SMID(cf_get_inst, cf_cls, "getInstance", "(Ljava/lang/String;)Ljava/security/cert/CertificateFactory;");
  MID(cf_gen_certs, cf_cls, "generateCertificates", "(Ljava/io/InputStream;)Ljava/util/Collection;");
  {
    jclass coll = (*env)->FindClass(env, "java/util/Collection");
    jclass iter = (*env)->FindClass(env, "java/util/Iterator");
    if (!coll || !iter ||
        !(J.coll_iter = (*env)->GetMethodID(env, coll, "iterator", "()Ljava/util/Iterator;")) ||
        !(J.iter_has_next = (*env)->GetMethodID(env, iter, "hasNext", "()Z")) ||
        !(J.iter_next = (*env)->GetMethodID(env, iter, "next", "()Ljava/lang/Object;"))) {
      (*env)->ExceptionClear(env);
      snprintf(J.err, sizeof J.err, "unsupported: Collection/Iterator missing");
      goto fail;
    }
  }
  SMID(ks_default_type, ks_cls, "getDefaultType", "()Ljava/lang/String;");
  SMID(ks_get_inst, ks_cls, "getInstance", "(Ljava/lang/String;)Ljava/security/KeyStore;");
  MID(ks_load, ks_cls, "load", "(Ljava/io/InputStream;[C)V");
  MID(ks_set_cert, ks_cls, "setCertificateEntry", "(Ljava/lang/String;Ljava/security/cert/Certificate;)V");
  SMID(tmf_default_alg, tmf_cls, "getDefaultAlgorithm", "()Ljava/lang/String;");
  SMID(tmf_get_inst, tmf_cls, "getInstance", "(Ljava/lang/String;)Ljavax/net/ssl/TrustManagerFactory;");
  MID(tmf_init, tmf_cls, "init", "(Ljava/security/KeyStore;)V");
  MID(tmf_get_tms, tmf_cls, "getTrustManagers", "()[Ljavax/net/ssl/TrustManager;");

  /* Optional Java 9+ / Android API 29+ ALPN methods (non-fatal if absent). */
  J.params_set_alpn = (*env)->GetMethodID(env, J.params, "setApplicationProtocols", "([Ljava/lang/String;)V");
  if ((*env)->ExceptionCheck(env)) {
    (*env)->ExceptionClear(env);
    J.params_set_alpn = NULL;
  }
  J.eng_get_alpn = (*env)->GetMethodID(env, J.engine, "getApplicationProtocol", "()Ljava/lang/String;");
  if ((*env)->ExceptionCheck(env)) {
    (*env)->ExceptionClear(env);
    J.eng_get_alpn = NULL;
  }

  /* On Android, also verify via the platform default HostnameVerifier (OkHostnameVerifier). */
  J.android_build = global_class(env, "android/os/Build");

  {
    jobject ctx = (*env)->CallStaticObjectMethod(env, J.ctx, J.ctx_default);
    if (describe_exception(env, J.err, (int32_t)sizeof J.err, "SSLContext.getDefault") || !ctx) {
      goto fail;
    }
    jobject prov = (*env)->CallObjectMethod(env, ctx, J.ctx_provider);
    jstring name = NULL;
    if ((*env)->ExceptionCheck(env)) {
      (*env)->ExceptionClear(env);
    } else if (prov) {
      name = (jstring)(*env)->CallObjectMethod(env, prov, J.to_string);
      if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
        name = NULL;
      }
    }
    const char *n = name ? (*env)->GetStringUTFChars(env, name, NULL) : NULL;
    snprintf(J.version, sizeof J.version, "Android SSLEngine (%s)", n ? n : "system");
    if (n) (*env)->ReleaseStringUTFChars(env, name, n);
  }

  __atomic_store_n(&J.ok, 1, __ATOMIC_RELEASE);
  (*env)->PopLocalFrame(env, NULL);
  pthread_mutex_unlock(&g_jni_mu);
  return 1;

fail:
  J.failed = 1;
  (*env)->ExceptionClear(env);
  (*env)->PopLocalFrame(env, NULL);
  set_err(err_buf, err_cap, "%s", J.err[0] ? J.err : "unsupported: Java TLS init failed");
  pthread_mutex_unlock(&g_jni_mu);
  return 0;

#undef CLS
#undef MID
#undef SMID
}

static JNIEnv *ready(char *err_buf, int32_t err_cap) {
  if (!ensure_jni_init(err_buf, err_cap)) return NULL;
  JNIEnv *env = jenv();
  if (!env) set_err(err_buf, err_cap, "unsupported: cannot attach this thread to the Java VM");
  return env;
}

const char *pion_tls_version(void) {
  if (!ensure_jni_init(NULL, 0)) return "none (Android: no Java VM)";
  return J.version;
}

/* ------------------------------------------------------------------------- */
/* Connection state and direct ByteBuffers backed by C allocations           */
/* ------------------------------------------------------------------------- */

typedef struct {
  uint8_t *mem;
  int32_t cap;
  int32_t len;
  int32_t off;
  jobject buf;
} JBuf;

typedef struct {
  int fd;
  int wake_r;
  int wake_w;
  int wake_pending;
  int64_t wake_token;
  int eof;
  int io_err;
  int32_t last_io_kind;
  int32_t last_io_code;
  int32_t read_timeout_ms;
  int32_t write_timeout_ms;
  jobject engine;
  JBuf net_in, net_out, app_in;
  pthread_mutex_t rd, wr;
  char host[256];
  char protocol[32];
  char cipher[96];
  char alpn[256];
} AConn;

static void android_io_errno(AConn *c, int code) {
  int32_t kind = pion_ioerr_kind_from_errno(code);
  if (kind > 0) {
    c->last_io_kind = kind;
    c->last_io_code = code;
  }
}

static int64_t android_now_ms(void) {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return (int64_t)ts.tv_sec * 1000LL + (int64_t)(ts.tv_nsec / 1000000L);
}

static int android_set_nonblocking(int fd, int on, int *saved_flags) {
  int fl = fcntl(fd, F_GETFL, 0);
  if (fl < 0) return -1;
  if (saved_flags) *saved_flags = fl;
  int next = on ? (fl | O_NONBLOCK) : (fl & ~O_NONBLOCK);
  if (next != fl && fcntl(fd, F_SETFL, next) < 0) return -1;
  return 0;
}

static int android_init_wake_fds(int *out_r, int *out_w) {
  *out_r = -1;
  *out_w = -1;
#ifdef __linux__
  int efd = eventfd(0, EFD_NONBLOCK | EFD_CLOEXEC);
  if (efd < 0) return -1;
  *out_r = efd;
  *out_w = efd;
  return 0;
#else
  int wp[2];
  if (pipe(wp) != 0) return -1;
  for (int i = 0; i < 2; i++) {
    (void)fcntl(wp[i], F_SETFD, FD_CLOEXEC);
    int fl = fcntl(wp[i], F_GETFL, 0);
    if (fl < 0 || fcntl(wp[i], F_SETFL, fl | O_NONBLOCK) < 0) {
      close(wp[0]);
      close(wp[1]);
      return -1;
    }
  }
  *out_r = wp[0];
  *out_w = wp[1];
  return 0;
#endif
}

static void android_close_wake_fds(int r, int w) {
  if (r >= 0) close(r);
  if (w >= 0 && w != r) close(w);
}

static int android_signal_wake(int w) {
  if (w < 0) return -1;
#ifdef __linux__
  uint64_t one = 1;
  for (;;) {
    ssize_t n = write(w, &one, sizeof(one));
    if (n == (ssize_t)sizeof(one)) return 0;
    if (n < 0 && errno == EINTR) continue;
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return 0;
    return -1;
  }
#else
  uint8_t b = 1;
  for (;;) {
    ssize_t n = write(w, &b, 1);
    if (n == 1) return 0;
    if (n < 0 && errno == EINTR) continue;
    if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) return 0;
    return -1;
  }
#endif
}

static void android_drain_wake(int wake_r) {
  if (wake_r < 0) return;
#ifdef __linux__
  uint64_t val = 0;
  while (read(wake_r, &val, sizeof(val)) < 0 && errno == EINTR) {
  }
#else
  uint8_t buf[64];
  for (;;) {
    ssize_t n = read(wake_r, buf, sizeof(buf));
    if (n > 0) continue;
    if (n < 0 && errno == EINTR) continue;
    break;
  }
#endif
}

/* Returns > 0 if fd ready, 0 on timeout, -3 if wake_r signaled and wake_pending consumed, -1 on error. */
static int android_wait_fd_wake(
    int fd, short events, int wake_r, int *wake_pending, int64_t deadline_ms) {
  for (;;) {
    int rem = -1;
    if (deadline_ms > 0) {
      int64_t diff = deadline_ms - android_now_ms();
      if (diff <= 0) {
        if (wake_r >= 0 && wake_pending &&
            __atomic_exchange_n(wake_pending, 0, __ATOMIC_SEQ_CST)) {
          android_drain_wake(wake_r);
          return -3;
        }
        return 0;
      }
      rem = (diff > 2147483647LL) ? 2147483647 : (int)diff;
    }
    struct pollfd pfds[2];
    pfds[0].fd = fd;
    pfds[0].events = events;
    pfds[0].revents = 0;
    nfds_t nfds = 1;
    if (wake_r >= 0) {
      pfds[1].fd = wake_r;
      pfds[1].events = POLLIN;
      pfds[1].revents = 0;
      nfds = 2;
    }
    int pr = poll(pfds, nfds, rem);
    if (pr < 0) {
      if (errno == EINTR) continue;
      return -1;
    }
    if (pr > 0 && wake_r >= 0 && (pfds[1].revents & (POLLIN | POLLERR | POLLHUP))) {
      android_drain_wake(wake_r);
      if (!wake_pending || __atomic_exchange_n(wake_pending, 0, __ATOMIC_SEQ_CST)) {
        return -3;
      }
      if (pfds[0].revents != 0) return 1;
      continue;
    }
    return pr;
  }
}

static int android_wait_fd(int fd, short events, int64_t deadline_ms) {
  return android_wait_fd_wake(fd, events, -1, NULL, deadline_ms);
}

static int android_validate_alpn_csv(const char *csv, char *err_buf, int32_t err_cap) {
  if (!csv || !csv[0]) return 0;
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
    if (!comma) break;
    p = comma + 1;
    if (!*p) {
      set_err(err_buf, err_cap, "invalid ALPN protocol list: trailing comma");
      return -1;
    }
  }
  return 0;
}

enum { HS_NOT = 0, HS_FINISHED = 1, HS_TASK = 2, HS_WRAP = 3, HS_UNWRAP = 4, HS_UNWRAP_AGAIN = 5 };
enum { ST_UNDERFLOW = 0, ST_OVERFLOW = 1, ST_OK = 2, ST_CLOSED = 3 };

static int jbuf_init(JNIEnv *env, JBuf *b, int32_t cap) {
  uint8_t *m = (uint8_t *)malloc((size_t)cap);
  if (!m) return -1;
  jobject local = (*env)->NewDirectByteBuffer(env, m, cap);
  if (!local) {
    (*env)->ExceptionClear(env);
    free(m);
    return -1;
  }
  jobject g = (*env)->NewGlobalRef(env, local);
  (*env)->DeleteLocalRef(env, local);
  if (!g) {
    (*env)->ExceptionClear(env);
    free(m);
    return -1;
  }
  int32_t held = (b->mem && b->len > b->off) ? (b->len - b->off) : 0;
  if (held > cap) held = cap;
  if (held > 0) memcpy(m, b->mem + b->off, (size_t)held);
  if (b->buf) (*env)->DeleteGlobalRef(env, b->buf);
  free(b->mem);
  b->mem = m;
  b->cap = cap;
  b->len = held;
  b->off = 0;
  b->buf = g;
  return 0;
}

static void jbuf_free(JNIEnv *env, JBuf *b) {
  if (b->buf && env) (*env)->DeleteGlobalRef(env, b->buf);
  free(b->mem);
  memset(b, 0, sizeof *b);
}

static int jbuf_window(JNIEnv *env, jobject buf, int32_t pos, int32_t lim) {
  jobject r1 = (*env)->CallObjectMethod(env, buf, J.buf_clear);
  if (r1) (*env)->DeleteLocalRef(env, r1);
  if ((*env)->ExceptionCheck(env)) return -1;
  jobject r2 = (*env)->CallObjectMethod(env, buf, J.buf_set_limit, lim);
  if (r2) (*env)->DeleteLocalRef(env, r2);
  if ((*env)->ExceptionCheck(env)) return -1;
  jobject r3 = (*env)->CallObjectMethod(env, buf, J.buf_set_position, pos);
  if (r3) (*env)->DeleteLocalRef(env, r3);
  return (*env)->ExceptionCheck(env) ? -1 : 0;
}

static int ordinal(JNIEnv *env, jobject e) {
  if (!e) return -1;
  if ((*env)->ExceptionCheck(env)) {
    (*env)->DeleteLocalRef(env, e);
    return -1;
  }
  int o = (*env)->CallIntMethod(env, e, J.enum_ordinal);
  (*env)->DeleteLocalRef(env, e);
  if ((*env)->ExceptionCheck(env)) return -1;
  return o;
}

static int engine_hs(JNIEnv *env, AConn *c) {
  jobject hs = (*env)->CallObjectMethod(env, c->engine, J.eng_hs);
  if ((*env)->ExceptionCheck(env)) {
    if (hs) (*env)->DeleteLocalRef(env, hs);
    return -1;
  }
  return ordinal(env, hs);
}

static void run_tasks(JNIEnv *env, AConn *c) {
  for (;;) {
    jobject t = (*env)->CallObjectMethod(env, c->engine, J.eng_task);
    if (!t || (*env)->ExceptionCheck(env)) break;
    (*env)->CallVoidMethod(env, t, J.task_run);
    (*env)->DeleteLocalRef(env, t);
    if ((*env)->ExceptionCheck(env)) break;
  }
}

/* Flushes c->net_out[off..len] with monotonic deadline.
 * Returns 0 when flushed, -2 on timeout / -3 on wake (preserving net_out[off..len]), -1 on error (errno set). */
static int flush_net_out_timed(AConn *c, int64_t deadline_ms, int wake_r) {
  while (c->net_out.off < c->net_out.len) {
    ssize_t w = send(
        c->fd,
        c->net_out.mem + c->net_out.off,
        (size_t)(c->net_out.len - c->net_out.off),
        MSG_NOSIGNAL);
    if (w < 0 && errno == EINTR) continue;
    if (w < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
      int pr = android_wait_fd_wake(
          c->fd, POLLOUT, wake_r, wake_r >= 0 ? &c->wake_pending : NULL, deadline_ms);
      if (pr == -3) return -3;
      if (pr == 0) return -2;
      if (pr < 0) return -1;
      continue;
    }
    if (w == 0) {
      errno = EPIPE;
      return -1;
    }
    if (w < 0) return -1;
    c->net_out.off += (int32_t)w;
  }
  c->net_out.off = 0;
  c->net_out.len = 0;
  return 0;
}

/* Returns > 0 if bytes read, 0 on EOF, -2 on timeout, -3 on wake, -1 on error (errno set). */
static int recv_more_timed(JNIEnv *env, AConn *c, int64_t deadline_ms, int wake_r) {
  JBuf *b = &c->net_in;
  if (b->len == b->cap && jbuf_init(env, b, b->cap * 2) != 0) {
    errno = ENOMEM;
    return -1;
  }
  for (;;) {
    ssize_t r = recv(c->fd, b->mem + b->len, (size_t)(b->cap - b->len), 0);
    if (r < 0 && errno == EINTR) continue;
    if (r < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
      int pr = android_wait_fd_wake(
          c->fd, POLLIN, wake_r, wake_r >= 0 ? &c->wake_pending : NULL, deadline_ms);
      if (pr == -3) return -3;
      if (pr == 0) return -2;
      if (pr < 0) return -1;
      continue;
    }
    if (r < 0) return -1;
    if (r == 0) return 0;
    b->len += (int32_t)r;
    return 1;
  }
}

typedef struct {
  int status, hs, consumed, produced;
} Res;

static int read_result(JNIEnv *env, jobject r, Res *out) {
  if (!r) return -1;
  jobject st_obj = (*env)->CallObjectMethod(env, r, J.res_status);
  if ((*env)->ExceptionCheck(env)) goto fail;
  out->status = ordinal(env, st_obj);
  if (out->status < 0) goto fail;
  jobject hs_obj = (*env)->CallObjectMethod(env, r, J.res_hs);
  if ((*env)->ExceptionCheck(env)) goto fail;
  out->hs = ordinal(env, hs_obj);
  if (out->hs < 0) goto fail;
  out->consumed = (*env)->CallIntMethod(env, r, J.res_consumed);
  if ((*env)->ExceptionCheck(env)) goto fail;
  out->produced = (*env)->CallIntMethod(env, r, J.res_produced);
  if ((*env)->ExceptionCheck(env)) goto fail;
  (*env)->DeleteLocalRef(env, r);
  return 0;
fail:
  (*env)->DeleteLocalRef(env, r);
  return -1;
}

/* Returns >= 0 bytes consumed from src, -2 on timeout / -3 on wake (pending net_out preserved), -1 on error. */
static int32_t wrap_send(
    JNIEnv *env,
    AConn *c,
    const uint8_t *src,
    int32_t len,
    int64_t deadline_ms,
    int wake_r,
    Res *res,
    char *err,
    int32_t cap) {
  if (c->net_out.len > c->net_out.off) {
    int fr = flush_net_out_timed(c, deadline_ms, wake_r);
    if (fr == -2 || fr == -3) return fr;
    if (fr != 0) {
      int code = errno;
      android_io_errno(c, code);
      set_err(err, cap, "TLS write: connection broken (%s)", strerror(code));
      return -1;
    }
  }
  static uint8_t empty_mem[1];
  jobject in = (*env)->NewDirectByteBuffer(
      env, src && len > 0 ? (void *)src : (void *)empty_mem, src && len > 0 ? len : 0);
  if (!in) {
    describe_exception(env, err, cap, "wrap");
    return -1;
  }
  for (;;) {
    if (jbuf_window(env, c->net_out.buf, 0, c->net_out.cap) != 0) {
      describe_exception(env, err, cap, "wrap");
      (*env)->DeleteLocalRef(env, in);
      return -1;
    }
    jobject r = (*env)->CallObjectMethod(env, c->engine, J.eng_wrap, in, c->net_out.buf);
    if (describe_exception_kind(env, err, cap, "TLS", &c->last_io_kind) || read_result(env, r, res) != 0) {
      (*env)->DeleteLocalRef(env, in);
      if (err && cap > 0 && !err[0]) set_err(err, cap, "TLS write failed");
      return -1;
    }
    if (res->status == ST_OVERFLOW) {
      jobject s = (*env)->CallObjectMethod(env, c->engine, J.eng_session);
      int32_t want = 0;
      if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
      } else if (s) {
        want = (*env)->CallIntMethod(env, s, J.sess_packet);
        if ((*env)->ExceptionCheck(env)) {
          (*env)->ExceptionClear(env);
          want = 0;
        }
      }
      if (s) (*env)->DeleteLocalRef(env, s);
      if (want <= c->net_out.cap) want = c->net_out.cap * 2;
      if (jbuf_init(env, &c->net_out, want) != 0) {
        (*env)->DeleteLocalRef(env, in);
        set_err(err, cap, "out of memory");
        return -1;
      }
      continue;
    }
    break;
  }
  (*env)->DeleteLocalRef(env, in);
  if (res->produced > 0) {
    c->net_out.off = 0;
    c->net_out.len = res->produced;
    int sr = flush_net_out_timed(c, deadline_ms, wake_r);
    if (sr == -2 || sr == -3) {
      return sr;
    }
    if (sr != 0) {
      int code = errno;
      android_io_errno(c, code);
      set_err(err, cap, "TLS write: connection broken (%s)", strerror(code));
      return -1;
    }
  }
  if (res->status == ST_CLOSED && res->produced == 0 && len > 0) {
    set_err(err, cap, "TLS write: connection closed");
    return -1;
  }
  return res->consumed;
}

static int unwrap_once(JNIEnv *env, AConn *c, Res *res, char *err, int32_t cap) {
  for (;;) {
    if (jbuf_window(env, c->net_in.buf, 0, c->net_in.len) != 0 ||
        jbuf_window(env, c->app_in.buf, 0, c->app_in.cap) != 0) {
      describe_exception(env, err, cap, "unwrap");
      return -1;
    }
    jobject r = (*env)->CallObjectMethod(env, c->engine, J.eng_unwrap, c->net_in.buf, c->app_in.buf);
    if (describe_exception_kind(env, err, cap, "TLS", &c->last_io_kind) || read_result(env, r, res) != 0) {
      if (err && cap > 0 && !err[0]) set_err(err, cap, "TLS read failed");
      return -1;
    }
    if (res->status == ST_OVERFLOW) {
      jobject s = (*env)->CallObjectMethod(env, c->engine, J.eng_session);
      int32_t want = 0;
      if ((*env)->ExceptionCheck(env)) {
        (*env)->ExceptionClear(env);
      } else if (s) {
        want = (*env)->CallIntMethod(env, s, J.sess_app);
        if ((*env)->ExceptionCheck(env)) {
          (*env)->ExceptionClear(env);
          want = 0;
        }
      }
      if (s) (*env)->DeleteLocalRef(env, s);
      if (want <= c->app_in.cap) want = c->app_in.cap * 2;
      c->app_in.len = c->app_in.off = 0;
      if (jbuf_init(env, &c->app_in, want) != 0) {
        set_err(err, cap, "out of memory");
        return -1;
      }
      continue;
    }
    break;
  }
  if (res->consumed > 0) {
    memmove(c->net_in.mem, c->net_in.mem + res->consumed, (size_t)(c->net_in.len - res->consumed));
    c->net_in.len -= res->consumed;
  }
  c->app_in.off = 0;
  c->app_in.len = res->produced;
  return 0;
}

static void conn_free(JNIEnv *env, AConn *c) {
  if (!c) return;
  if (c->wake_token != 0) {
    pion_tls_wake_reg_remove(c->wake_token);
    c->wake_token = 0;
  }
  if (env) {
    jbuf_free(env, &c->net_in);
    jbuf_free(env, &c->net_out);
    jbuf_free(env, &c->app_in);
    if (c->engine) (*env)->DeleteGlobalRef(env, c->engine);
  }
  android_close_wake_fds(c->wake_r, c->wake_w);
  c->wake_r = -1;
  c->wake_w = -1;
  pthread_mutex_destroy(&c->rd);
  pthread_mutex_destroy(&c->wr);
  free(c);
}

static int is_ip_literal(const char *host) {
  if (!host || !host[0]) return 0;
  struct in_addr a4;
  if (inet_pton(AF_INET, host, &a4) == 1) return 1;
  struct in6_addr a6;
  if (inet_pton(AF_INET6, host, &a6) == 1) return 1;
  return 0;
}

static jobject create_ssl_context(JNIEnv *env, const char *ca_file, char *err_buf, int32_t err_cap) {
  if (!ca_file || !ca_file[0]) {
    jobject ctx = (*env)->CallStaticObjectMethod(env, J.ctx, J.ctx_default);
    if (describe_exception(env, err_buf, err_cap, "SSLContext.getDefault") || !ctx) return NULL;
    return ctx;
  }

  jstring jpath = (*env)->NewStringUTF(env, ca_file);
  if (describe_exception(env, err_buf, err_cap, "SSL_CERT_FILE") || !jpath) return NULL;
  jobject fis = (*env)->NewObject(env, J.fis_cls, J.fis_new, jpath);
  if (describe_exception(env, err_buf, err_cap, "SSL_CERT_FILE") || !fis) return NULL;

  jstring jx509 = (*env)->NewStringUTF(env, "X.509");
  jobject cf = jx509 ? (*env)->CallStaticObjectMethod(env, J.cf_cls, J.cf_get_inst, jx509) : NULL;
  int cf_failed = describe_exception(env, err_buf, err_cap, "SSL_CERT_FILE") || !cf;
  jobject certs = !cf_failed ? (*env)->CallObjectMethod(env, cf, J.cf_gen_certs, fis) : NULL;
  int failed = cf_failed || describe_exception(env, err_buf, err_cap, "SSL_CERT_FILE") || !certs;
  (*env)->CallVoidMethod(env, fis, J.fis_close);
  if ((*env)->ExceptionCheck(env)) (*env)->ExceptionClear(env);
  if (failed) return NULL;

  jstring ks_type = (jstring)(*env)->CallStaticObjectMethod(env, J.ks_cls, J.ks_default_type);
  if (describe_exception(env, err_buf, err_cap, "KeyStore") || !ks_type) return NULL;
  jobject ks = (*env)->CallStaticObjectMethod(env, J.ks_cls, J.ks_get_inst, ks_type);
  if (describe_exception(env, err_buf, err_cap, "KeyStore") || !ks) return NULL;
  (*env)->CallVoidMethod(env, ks, J.ks_load, NULL, NULL);
  if (describe_exception(env, err_buf, err_cap, "KeyStore.load")) return NULL;

  jobject it = (*env)->CallObjectMethod(env, certs, J.coll_iter);
  if (describe_exception(env, err_buf, err_cap, "SSL_CERT_FILE") || !it) return NULL;
  int count = 0;
  for (;;) {
    jboolean more = (*env)->CallBooleanMethod(env, it, J.iter_has_next);
    if (describe_exception(env, err_buf, err_cap, "SSL_CERT_FILE")) return NULL;
    if (!more) break;
    jobject cert = (*env)->CallObjectMethod(env, it, J.iter_next);
    if (describe_exception(env, err_buf, err_cap, "SSL_CERT_FILE")) return NULL;
    char alias[32];
    snprintf(alias, sizeof alias, "ca-%d", count++);
    jstring jalias = (*env)->NewStringUTF(env, alias);
    if (describe_exception(env, err_buf, err_cap, "KeyStore.setCertificateEntry") || !jalias) {
      (*env)->DeleteLocalRef(env, cert);
      return NULL;
    }
    (*env)->CallVoidMethod(env, ks, J.ks_set_cert, jalias, cert);
    (*env)->DeleteLocalRef(env, jalias);
    (*env)->DeleteLocalRef(env, cert);
    if (describe_exception(env, err_buf, err_cap, "KeyStore.setCertificateEntry")) return NULL;
  }
  if (count == 0) {
    set_err(err_buf, err_cap, "SSL_CERT_FILE contains no certificates: %s", ca_file);
    return NULL;
  }

  jstring alg = (jstring)(*env)->CallStaticObjectMethod(env, J.tmf_cls, J.tmf_default_alg);
  if (describe_exception(env, err_buf, err_cap, "TrustManagerFactory") || !alg) return NULL;
  jobject tmf = (*env)->CallStaticObjectMethod(env, J.tmf_cls, J.tmf_get_inst, alg);
  if (describe_exception(env, err_buf, err_cap, "TrustManagerFactory") || !tmf) return NULL;
  (*env)->CallVoidMethod(env, tmf, J.tmf_init, ks);
  if (describe_exception(env, err_buf, err_cap, "TrustManagerFactory.init")) return NULL;
  jobject tms = (*env)->CallObjectMethod(env, tmf, J.tmf_get_tms);
  if (describe_exception(env, err_buf, err_cap, "TrustManagerFactory") || !tms) return NULL;

  jstring jtls = (*env)->NewStringUTF(env, "TLS");
  if (describe_exception(env, err_buf, err_cap, "SSLContext.getInstance") || !jtls) return NULL;
  jobject ctx = (*env)->CallStaticObjectMethod(env, J.ctx, J.ctx_get_inst, jtls);
  if (describe_exception(env, err_buf, err_cap, "SSLContext.getInstance") || !ctx) return NULL;
  (*env)->CallVoidMethod(env, ctx, J.ctx_init, NULL, tms, NULL);
  if (describe_exception(env, err_buf, err_cap, "SSLContext.init")) return NULL;
  return ctx;
}

static int enforce_tls12_min(JNIEnv *env, jobject eng, char *err_buf, int32_t err_cap) {
  jobjectArray supported =
      (jobjectArray)(*env)->CallObjectMethod(env, eng, J.eng_supported_protos);
  if (describe_exception(env, err_buf, err_cap, "getSupportedProtocols") || !supported) return -1;
  jsize n = (*env)->GetArrayLength(env, supported);
  int has_13 = 0, has_12 = 0;
  for (jsize i = 0; i < n; i++) {
    jstring ps = (jstring)(*env)->GetObjectArrayElement(env, supported, i);
    if (!ps) continue;
    const char *s = (*env)->GetStringUTFChars(env, ps, NULL);
    if (s) {
      if (strcmp(s, "TLSv1.3") == 0) has_13 = 1;
      else if (strcmp(s, "TLSv1.2") == 0) has_12 = 1;
      (*env)->ReleaseStringUTFChars(env, ps, s);
    }
    (*env)->DeleteLocalRef(env, ps);
  }
  int cnt = has_13 + has_12;
  if (cnt == 0) {
    set_err(err_buf, err_cap, "TLS 1.2/1.3 not supported by Java SSL provider");
    return -1;
  }
  jobjectArray enabled = (*env)->NewObjectArray(env, cnt, J.string, NULL);
  if (!enabled) {
    describe_exception(env, err_buf, err_cap, "setEnabledProtocols");
    return -1;
  }
  jsize idx = 0;
  if (has_13) (*env)->SetObjectArrayElement(env, enabled, idx++, (*env)->NewStringUTF(env, "TLSv1.3"));
  if (has_12) (*env)->SetObjectArrayElement(env, enabled, idx++, (*env)->NewStringUTF(env, "TLSv1.2"));
  (*env)->CallVoidMethod(env, eng, J.eng_set_enabled_protos, enabled);
  if (describe_exception(env, err_buf, err_cap, "setEnabledProtocols")) return -1;
  return 0;
}

static void session_strings(JNIEnv *env, AConn *c) {
  jobject s = (*env)->CallObjectMethod(env, c->engine, J.eng_session);
  if ((*env)->ExceptionCheck(env)) {
    (*env)->ExceptionClear(env);
    return;
  }
  if (!s) return;
  jstring p = (jstring)(*env)->CallObjectMethod(env, s, J.sess_protocol);
  if ((*env)->ExceptionCheck(env)) {
    (*env)->ExceptionClear(env);
    return;
  }
  jstring k = (jstring)(*env)->CallObjectMethod(env, s, J.sess_cipher);
  if ((*env)->ExceptionCheck(env)) {
    (*env)->ExceptionClear(env);
    return;
  }
  const char *ps = p ? (*env)->GetStringUTFChars(env, p, NULL) : NULL;
  const char *ks = k ? (*env)->GetStringUTFChars(env, k, NULL) : NULL;
  snprintf(c->protocol, sizeof c->protocol, "%s", ps ? ps : "");
  snprintf(c->cipher, sizeof c->cipher, "%s", ks ? ks : "");
  if (ps) (*env)->ReleaseStringUTFChars(env, p, ps);
  if (ks) (*env)->ReleaseStringUTFChars(env, k, ks);
  if (J.eng_get_alpn) {
    jstring ap = (jstring)(*env)->CallObjectMethod(env, c->engine, J.eng_get_alpn);
    if ((*env)->ExceptionCheck(env)) {
      (*env)->ExceptionClear(env);
    } else if (ap) {
      const char *as = (*env)->GetStringUTFChars(env, ap, NULL);
      if (as) {
        snprintf(c->alpn, sizeof c->alpn, "%s", as);
        (*env)->ReleaseStringUTFChars(env, ap, as);
      }
    }
  }
}

static int handshake(JNIEnv *env, AConn *c, int64_t deadline_ms, char *err, int32_t cap) {
  (*env)->CallVoidMethod(env, c->engine, J.eng_begin);
  if (describe_exception(env, err, cap, "TLS handshake")) return -1;
  for (int guard = 0; guard < 100000; guard++) {
    int hs = engine_hs(env, c);
    if (describe_exception(env, err, cap, "TLS handshake")) return -1;
    Res res;
    switch (hs) {
      case HS_NOT:
      case HS_FINISHED:
        return 0;
      case HS_TASK:
        run_tasks(env, c);
        if (describe_exception(env, err, cap, "TLS handshake")) return -1;
        break;
      case HS_WRAP: {
        int32_t wr = wrap_send(env, c, NULL, 0, deadline_ms, -1, &res, err, cap);
        if (wr == -2) {
          set_err(err, cap, "TLS handshake: timed out");
          return -1;
        }
        if (wr < 0) return -1;
        if (res.status == ST_CLOSED) {
          set_err(err, cap, "TLS handshake: engine closed");
          return -1;
        }
        break;
      }
      case HS_UNWRAP:
      case HS_UNWRAP_AGAIN: {
        if (c->net_in.len == 0 && hs == HS_UNWRAP) {
          int r = recv_more_timed(env, c, deadline_ms, -1);
          if (r == -2) {
            set_err(err, cap, "TLS handshake: timed out");
            return -1;
          }
          if (r <= 0) {
            set_err(err, cap, "TLS handshake: server closed the connection");
            return -1;
          }
        }
        if (c->app_in.len > c->app_in.off) {
          /* Early application data received; do not overwrite app_in. */
          return 0;
        }
        if (unwrap_once(env, c, &res, err, cap) != 0) return -1;
        if (res.status == ST_UNDERFLOW) {
          int r = recv_more_timed(env, c, deadline_ms, -1);
          if (r == -2) {
            set_err(err, cap, "TLS handshake: timed out");
            return -1;
          }
          if (r <= 0) {
            set_err(err, cap, "TLS handshake: server closed the connection");
            return -1;
          }
        } else if (res.status == ST_CLOSED) {
          set_err(err, cap, "TLS handshake: server closed the session");
          return -1;
        }
        break;
      }
      default:
        set_err(err, cap, "TLS handshake: unknown engine state %d", hs);
        return -1;
    }
  }
  set_err(err, cap, "TLS handshake did not finish");
  return -1;
}

static void *android_wrap_fd_port(
    int32_t fd,
    const char *host,
    int32_t port,
    int32_t verify_cert,
    int64_t deadline_ms,
    const char *alpn_csv,
    char *err_buf,
    int32_t err_cap) {
#ifdef PION_NEED_SIGPIPE_IGNORE
  pthread_once(&g_sigpipe_once, ignore_sigpipe);
#endif
  if (err_buf && err_cap > 0) err_buf[0] = '\0';
  if (fd < 0) {
    set_err(err_buf, err_cap, "invalid socket descriptor");
    return NULL;
  }
  if (!verify_cert) {
    set_err(err_buf, err_cap, "unsupported: Android TLS always verifies the server");
    return NULL;
  }
  /* Fail closed: endpoint identification needs the name to verify the peer
   * against. (Pion checks first; this holds whoever the caller.) */
  if (!host || !host[0]) {
    set_err(err_buf, err_cap, "empty host name: verifying the peer needs the name it should have");
    return NULL;
  }
  if (android_validate_alpn_csv(alpn_csv, err_buf, err_cap) != 0) {
    return NULL;
  }
  JNIEnv *env = ready(err_buf, err_cap);
  if (!env) return NULL;
  if ((*env)->PushLocalFrame(env, 64) != 0) {
    (*env)->ExceptionClear(env);
    set_err(err_buf, err_cap, "JNI out of memory");
    return NULL;
  }
  AConn *c = (AConn *)calloc(1, sizeof(AConn));
  if (!c) {
    (*env)->PopLocalFrame(env, NULL);
    set_err(err_buf, err_cap, "out of memory");
    return NULL;
  }
  c->fd = fd;
  c->wake_r = -1;
  c->wake_w = -1;
  int saved_fl = -1;
  pthread_mutex_init(&c->rd, NULL);
  pthread_mutex_init(&c->wr, NULL);
  snprintf(c->host, sizeof c->host, "%s", host ? host : "");
  if (android_init_wake_fds(&c->wake_r, &c->wake_w) != 0) {
    set_err(err_buf, err_cap, "TLS wake setup failed: %s", strerror(errno));
    goto fail;
  }

  jobject ctx = create_ssl_context(env, getenv("SSL_CERT_FILE"), err_buf, err_cap);
  if (!ctx) goto fail;
  jstring jhost = (*env)->NewStringUTF(env, c->host);
  jobject eng = (*env)->CallObjectMethod(
      env, ctx, J.ctx_create_engine, jhost, (jint)(port > 0 ? port : 443));
  if (describe_exception(env, err_buf, err_cap, "SSLEngine") || !eng) goto fail;
  c->engine = (*env)->NewGlobalRef(env, eng);
  if (!c->engine) {
    set_err(err_buf, err_cap, "JNI out of memory");
    goto fail;
  }
  (*env)->CallVoidMethod(env, eng, J.eng_client_mode, JNI_TRUE);
  if (describe_exception(env, err_buf, err_cap, "SSLEngine")) goto fail;
  if (enforce_tls12_min(env, eng, err_buf, err_cap) != 0) goto fail;

  jobject params = (*env)->CallObjectMethod(env, eng, J.eng_get_params);
  if (describe_exception(env, err_buf, err_cap, "SSLParameters") || !params) goto fail;
  (*env)->CallVoidMethod(env, params, J.params_ident, (*env)->NewStringUTF(env, "HTTPS"));
  if (describe_exception(env, err_buf, err_cap, "SSLParameters")) goto fail;
  if (c->host[0] && !is_ip_literal(c->host)) {
    /* RFC 6066 §3: DNS hostnames in SNI omit a trailing root dot (e.g. "localhost."). */
    char sni_host[256];
    size_t hlen = strlen(c->host);
    if (hlen >= sizeof sni_host) hlen = sizeof sni_host - 1;
    memcpy(sni_host, c->host, hlen);
    sni_host[hlen] = '\0';
    if (hlen > 1 && sni_host[hlen - 1] == '.') {
      sni_host[hlen - 1] = '\0';
    }
    jstring jsni = (*env)->NewStringUTF(env, sni_host);
    if (describe_exception(env, err_buf, err_cap, "SNI") || !jsni) goto fail;
    jobject name = (*env)->NewObject(env, J.sni, J.sni_new, jsni);
    if (describe_exception(env, err_buf, err_cap, "SNI") || !name) goto fail;
    jobject list = (*env)->CallStaticObjectMethod(env, J.list_cls, J.list_singleton, name);
    if (describe_exception(env, err_buf, err_cap, "SNI") || !list) goto fail;
    (*env)->CallVoidMethod(env, params, J.params_server_names, list);
    if (describe_exception(env, err_buf, err_cap, "SNI")) goto fail;
  }
  if (alpn_csv && alpn_csv[0] && J.params_set_alpn) {
    jsize count = 1;
    for (const char *p = alpn_csv; *p; p++) {
      if (*p == ',') count++;
    }
    jobjectArray arr = (*env)->NewObjectArray(env, count, J.string, NULL);
    if (describe_exception(env, err_buf, err_cap, "ALPN") || !arr) goto fail;
    jsize idx = 0;
    const char *p = alpn_csv;
    while (*p && idx < count) {
      const char *comma = strchr(p, ',');
      size_t len = comma ? (size_t)(comma - p) : strlen(p);
      char tok[256];
      memcpy(tok, p, len);
      tok[len] = '\0';
      jstring jtok = (*env)->NewStringUTF(env, tok);
      if (describe_exception(env, err_buf, err_cap, "ALPN") || !jtok) goto fail;
      (*env)->SetObjectArrayElement(env, arr, idx++, jtok);
      (*env)->DeleteLocalRef(env, jtok);
      if (!comma) break;
      p = comma + 1;
    }
    (*env)->CallVoidMethod(env, params, J.params_set_alpn, arr);
    if (describe_exception(env, err_buf, err_cap, "ALPN")) goto fail;
  }
  (*env)->CallVoidMethod(env, eng, J.eng_set_params, params);
  if (describe_exception(env, err_buf, err_cap, "SSLParameters")) goto fail;

  jobject sess = (*env)->CallObjectMethod(env, eng, J.eng_session);
  if (describe_exception(env, err_buf, err_cap, "SSLSession")) goto fail;
  int32_t packet = sess ? (*env)->CallIntMethod(env, sess, J.sess_packet) : 0;
  if (describe_exception(env, err_buf, err_cap, "SSLSession")) goto fail;
  int32_t app = sess ? (*env)->CallIntMethod(env, sess, J.sess_app) : 0;
  if (describe_exception(env, err_buf, err_cap, "SSLSession")) goto fail;
  if (packet < 18 * 1024) packet = 18 * 1024;
  if (app < 17 * 1024) app = 17 * 1024;
  if (jbuf_init(env, &c->net_in, packet * 2) != 0 || jbuf_init(env, &c->net_out, packet) != 0 ||
      jbuf_init(env, &c->app_in, app) != 0) {
    set_err(err_buf, err_cap, "out of memory");
    goto fail;
  }

  if (android_set_nonblocking(fd, 1, &saved_fl) != 0) {
    set_err(err_buf, err_cap, "TLS socket setup failed: %s", strerror(errno));
    goto fail;
  }
  if (deadline_ms > 0 && android_now_ms() >= deadline_ms) {
    set_err(err_buf, err_cap, "TLS handshake: timed out");
    goto fail;
  }
  if (handshake(env, c, deadline_ms, err_buf, err_cap) != 0) goto fail;
  if (deadline_ms > 0 && android_now_ms() >= deadline_ms) {
    set_err(err_buf, err_cap, "TLS handshake: timed out");
    goto fail;
  }

  if (J.android_build) {
    jobject hv = (*env)->CallStaticObjectMethod(env, J.hv_cls, J.hv_default);
    if (describe_exception(env, err_buf, err_cap, "hostname check")) goto fail;
    jobject s2 = (*env)->CallObjectMethod(env, eng, J.eng_session);
    if (describe_exception(env, err_buf, err_cap, "hostname check")) goto fail;
    jboolean ok = hv && s2 ? (*env)->CallBooleanMethod(env, hv, J.hv_verify, jhost, s2) : JNI_FALSE;
    if (describe_exception(env, err_buf, err_cap, "hostname check")) goto fail;
    if (!ok) {
      set_err(err_buf, err_cap, "TLS: server certificate does not match %s", c->host);
      goto fail;
    }
  }

  session_strings(env, c);
  if (deadline_ms > 0 && android_now_ms() >= deadline_ms) {
    set_err(err_buf, err_cap, "TLS handshake: timed out");
    goto fail;
  }
  c->wake_token = pion_tls_wake_reg_add(c);
  if (c->wake_token == 0) {
    set_err(err_buf, err_cap, "out of memory");
    goto fail;
  }
  (*env)->PopLocalFrame(env, NULL);
  return c;

fail:
  if (saved_fl >= 0) (void)fcntl(fd, F_SETFL, saved_fl);
  if (err_buf && err_cap > 0 && !err_buf[0]) set_err(err_buf, err_cap, "TLS handshake failed");
  (*env)->ExceptionClear(env);
  (*env)->PopLocalFrame(env, NULL);
  conn_free(env, c);
  return NULL;
}

void *pion_tls_wrap_fd(
    int32_t fd, const char *host, int32_t verify_cert, char *err_buf, int32_t err_cap) {
  return android_wrap_fd_port(fd, host, 443, verify_cert, 0, NULL, err_buf, err_cap);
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
  int64_t deadline = timeout_ms > 0 ? android_now_ms() + timeout_ms : 0;
  return android_wrap_fd_port(fd, host, port > 0 ? port : 443, verify_cert, deadline, alpn_csv, err_buf, err_cap);
}

#include "tls_cancel.h"

static void tls_cancel_socket(void *target) {
  int fd = *(int *)target;
  (void)shutdown(fd, SHUT_RDWR);
}

int32_t pion_tls_cancel_write_start(int64_t token, void *h) {
  return h && tls_cancel_attach((void *)(intptr_t)token, tls_cancel_socket, &((AConn *)h)->fd);
}

void *pion_tls_wrap_fd_cancel(
    int32_t fd, const char *host, int32_t port, int32_t verify_cert, int32_t timeout_ms,
    const char *alpn_csv, char *err_buf, int32_t err_cap, int64_t token) {
  if (err_buf && err_cap > 0) err_buf[0] = '\0';
  if (fd < 0) {
    set_err(err_buf, err_cap, "invalid socket descriptor");
    return NULL;
  }
  int target = (int)fd;
  if (!tls_cancel_attach((void *)(intptr_t)token, tls_cancel_socket, &target)) {
    set_err(err_buf, err_cap, "TLS handshake cancelled");
    return NULL;
  }
  void *h = pion_tls_wrap_fd_ex(fd, host, port, verify_cert, timeout_ms, alpn_csv, err_buf, err_cap);
  /* The caller owns fd on failure and h on success. Unbind before either
   * can be closed. The owner makes the final cancellation check. */
  pion_tls_cancel_finish(token);
  return h;
}

void *pion_tls_native_connect_cancel(
    const char *host, int32_t port, int32_t verify_cert, int32_t timeout_ms,
    const char *alpn_csv, int32_t *out_fd, char *err_buf, int32_t err_cap, int64_t token) {
  (void)host; (void)port; (void)verify_cert; (void)timeout_ms;
  (void)alpn_csv; (void)token;
  if (out_fd) *out_fd = -1;
  set_err(err_buf, err_cap, "native TLS connect unsupported");
  return NULL;
}

int32_t pion_tls_client_ready(int32_t verify_cert, char *err_buf, int32_t err_cap) {
  if (!verify_cert) {
    set_err(err_buf, err_cap, "unsupported: Android TLS always verifies the server");
    return -1;
  }
  return ensure_jni_init(err_buf, err_cap) ? 0 : -1;
}

/* Test hook of the macOS framework loader; nothing to make fail here. */
int32_t pion_tls_test_fail_load(const char *sym) {
  (void)sym;
  return -1;
}

int32_t pion_tls_native_connect(void) {
  return 0;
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
#ifdef PION_NEED_SIGPIPE_IGNORE
  pthread_once(&g_sigpipe_once, ignore_sigpipe);
#endif
  if (out_fd) *out_fd = -1;
  if (err_buf && err_cap > 0) err_buf[0] = '\0';
  if (!host || !host[0]) {
    set_err(err_buf, err_cap, "empty host");
    return NULL;
  }
  if (port <= 0 || port > 65535) {
    set_err(err_buf, err_cap, "invalid port %d", (int)port);
    return NULL;
  }
  if (!verify_cert) {
    set_err(err_buf, err_cap, "unsupported: Android TLS always verifies the server");
    return NULL;
  }
  if (android_validate_alpn_csv(alpn_csv, err_buf, err_cap) != 0) {
    return NULL;
  }
  if (!ensure_jni_init(err_buf, err_cap)) {
    return NULL;
  }
  char ps[16];
  snprintf(ps, sizeof ps, "%d", (int)port);
  struct addrinfo hints, *res = NULL;
  memset(&hints, 0, sizeof hints);
  hints.ai_family = AF_UNSPEC;
  hints.ai_socktype = SOCK_STREAM;
  if (getaddrinfo(host, ps, &hints, &res) != 0 || !res) {
    set_err(err_buf, err_cap, "cannot resolve %s", host);
    return NULL;
  }
  int64_t deadline_ms = connect_timeout_ms > 0 ? android_now_ms() + connect_timeout_ms : 0;
  int fd = -1;
  int timed_out = 0;
  for (struct addrinfo *a = res; a; a = a->ai_next) {
#ifdef SOCK_CLOEXEC
    fd = socket(a->ai_family, a->ai_socktype | SOCK_CLOEXEC, a->ai_protocol);
#else
    fd = socket(a->ai_family, a->ai_socktype, a->ai_protocol);
    if (fd >= 0) (void)fcntl(fd, F_SETFD, FD_CLOEXEC);
#endif
    if (fd < 0) continue;
    if (connect_timeout_ms <= 0) {
      if (connect(fd, a->ai_addr, a->ai_addrlen) == 0) break;
      close(fd);
      fd = -1;
    } else {
      if (android_now_ms() >= deadline_ms) {
        close(fd);
        fd = -1;
        timed_out = 1;
        break;
      }
      int fl = fcntl(fd, F_GETFL, 0);
      if (fl < 0 || fcntl(fd, F_SETFL, fl | O_NONBLOCK) < 0) {
        close(fd);
        fd = -1;
        continue;
      }
      int cr = connect(fd, a->ai_addr, a->ai_addrlen);
      if (cr == 0) {
        (void)fcntl(fd, F_SETFL, fl);
        break;
      }
      if (errno != EINPROGRESS) {
        close(fd);
        fd = -1;
        continue;
      }
      int pr = android_wait_fd(fd, POLLOUT, deadline_ms);
      if (pr == 0) {
        close(fd);
        fd = -1;
        timed_out = 1;
        break;
      }
      if (pr < 0) {
        close(fd);
        fd = -1;
        continue;
      }
      int so_err = 0;
      socklen_t slen = sizeof so_err;
      if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &so_err, &slen) != 0 || so_err != 0) {
        close(fd);
        fd = -1;
        continue;
      }
      (void)fcntl(fd, F_SETFL, fl);
      break;
    }
  }
  freeaddrinfo(res);
  if (fd < 0) {
    if (timed_out) {
      set_err(err_buf, err_cap, "connect to %s:%d timed out", host, (int)port);
    } else {
      set_err(err_buf, err_cap, "cannot connect to %s:%d", host, (int)port);
    }
    return NULL;
  }
  void *h = android_wrap_fd_port(fd, host, port, verify_cert, deadline_ms, alpn_csv, err_buf, err_cap);
  if (!h) {
    close(fd);
    return NULL;
  }
  if (out_fd) *out_fd = fd;
  return h;
}

void *pion_tls_connect(
    const char *host,
    int32_t port,
    int32_t verify_cert,
    int32_t *out_fd,
    char *err_buf,
    int32_t err_cap) {
  return pion_tls_connect_ex(host, port, verify_cert, 0, NULL, out_fd, err_buf, err_cap);
}

int32_t pion_tls_protocol(void *h, char *buf, int32_t cap) {
  return copy_cstr(h ? ((AConn *)h)->protocol : "", buf, cap);
}

int32_t pion_tls_cipher(void *h, char *buf, int32_t cap) {
  return copy_cstr(h ? ((AConn *)h)->cipher : "", buf, cap);
}

int32_t pion_tls_peer_sni(void *h, char *buf, int32_t cap) {
  return copy_cstr(h ? ((AConn *)h)->host : "", buf, cap);
}

int32_t pion_tls_alpn(void *h, char *buf, int32_t cap) {
  return copy_cstr(h ? ((AConn *)h)->alpn : "", buf, cap);
}

int32_t pion_tls_set_timeout(void *h, int32_t read_timeout_ms, int32_t write_timeout_ms) {
  AConn *c = (AConn *)h;
  if (!c) return -1;
  c->read_timeout_ms = read_timeout_ms > 0 ? read_timeout_ms : 0;
  c->write_timeout_ms = write_timeout_ms > 0 ? write_timeout_ms : 0;
  return 0;
}

int32_t pion_tls_last_io_error(void *h, int32_t *out_code) {
  AConn *c = (AConn *)h;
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
  AConn *c = (AConn *)h;
  if (c) {
    c->last_io_kind = 0;
    c->last_io_code = 0;
  }
  if (err_buf && err_cap > 0) err_buf[0] = '\0';
  if (!c) {
    set_err(err_buf, err_cap, "TLS write: no connection");
    return -1;
  }
  if (len == 0) return 0;
  if (len < 0 || !data) {
    set_err(err_buf, err_cap, "TLS write: invalid buffer");
    return -1;
  }
  JNIEnv *env = ready(err_buf, err_cap);
  if (!env) return -1;
  if ((*env)->PushLocalFrame(env, 32) != 0) {
    (*env)->ExceptionClear(env);
    set_err(err_buf, err_cap, "JNI out of memory");
    return -1;
  }
  pthread_mutex_lock(&c->wr);
  int32_t eff = (timeout_ms > 0) ? timeout_ms : ((timeout_ms == 0) ? c->write_timeout_ms : 0);
  int64_t deadline_ms = eff > 0 ? android_now_ms() + eff : 0;
  int32_t done = 0;
  int zero_spins = 0;
  while (done < len) {
    Res res;
    int32_t n = wrap_send(env, c, data + done, len - done, deadline_ms, -1, &res, err_buf, err_cap);
    if (n == -2) {
      set_err(err_buf, err_cap, "TLS write timed out");
      done = -1;
      break;
    }
    if (n < 0) {
      done = -1;
      break;
    }
    if (n == 0) {
      if (res.status != ST_OK) {
        set_err(err_buf, err_cap, "TLS write: connection closed");
        done = -1;
        break;
      }
      if (res.produced == 0 || ++zero_spins > 64) {
        set_err(err_buf, err_cap, "TLS write: no progress (unexpected handshake state)");
        done = -1;
        break;
      }
      continue;
    }
    zero_spins = 0;
    done += n;
  }
  pthread_mutex_unlock(&c->wr);
  (*env)->ExceptionClear(env);
  (*env)->PopLocalFrame(env, NULL);
  return done;
}

int32_t pion_tls_write(
    void *h, const uint8_t *data, int32_t len, char *err_buf, int32_t err_cap) {
  return pion_tls_write_ex(h, data, len, 0, err_buf, err_cap);
}

static void android_read_transport_failed(AConn *c, int rc, char *err, int32_t cap) {
  int code = errno;
  c->io_err = 1;
  if (rc == 0) {
    c->last_io_kind = PION_IOERR_UNEXPECTED_EOF;
    set_err(err, cap, "TLS read: unexpected EOF (connection closed without close_notify)");
  } else {
    android_io_errno(c, code);
    set_err(err, cap, "TLS read: %s", strerror(code));
  }
}

int32_t pion_tls_read_ex(
    void *h,
    uint8_t *buf,
    int32_t max_bytes,
    int32_t timeout_ms,
    char *err_buf,
    int32_t err_cap) {
  AConn *c = (AConn *)h;
  if (c) {
    c->last_io_kind = 0;
    c->last_io_code = 0;
  }
  if (err_buf && err_cap > 0) err_buf[0] = '\0';
  if (!c) {
    set_err(err_buf, err_cap, "TLS read on closed connection");
    return -1;
  }
  if (!buf || max_bytes <= 0) return 0;
  JNIEnv *env = ready(err_buf, err_cap);
  if (!env) return -1;
  if ((*env)->PushLocalFrame(env, 32) != 0) {
    (*env)->ExceptionClear(env);
    set_err(err_buf, err_cap, "JNI out of memory");
    return -1;
  }
  pthread_mutex_lock(&c->rd);
  int32_t eff = (timeout_ms > 0) ? timeout_ms : ((timeout_ms == 0) ? c->read_timeout_ms : 0);
  int64_t deadline_ms = eff > 0 ? android_now_ms() + eff : 0;
  int32_t out = -1;
  if (c->app_in.len == c->app_in.off) {
    if (c->io_err) {
      set_err(err_buf, err_cap, "TLS read: previous transport error");
      pthread_mutex_unlock(&c->rd);
      (*env)->ExceptionClear(env);
      (*env)->PopLocalFrame(env, NULL);
      return -1;
    }
    if (c->eof) {
      pthread_mutex_unlock(&c->rd);
      (*env)->ExceptionClear(env);
      (*env)->PopLocalFrame(env, NULL);
      return 0;
    }
  }
  if (__atomic_exchange_n(&c->wake_pending, 0, __ATOMIC_SEQ_CST)) {
    android_drain_wake(c->wake_r);
    pthread_mutex_unlock(&c->rd);
    (*env)->ExceptionClear(env);
    (*env)->PopLocalFrame(env, NULL);
    return -3;
  }
  for (int guard = 0; guard < 1000000; guard++) {
    int32_t held = c->app_in.len - c->app_in.off;
    if (held > 0) {
      int32_t n = held < max_bytes ? held : max_bytes;
      memcpy(buf, c->app_in.mem + c->app_in.off, (size_t)n);
      c->app_in.off += n;
      out = n;
      break;
    }
    if (c->io_err) {
      set_err(err_buf, err_cap, "TLS read: previous transport error");
      out = -1;
      break;
    }
    if (c->eof) {
      out = 0;
      break;
    }
    /* Resume any pending post-handshake HS_WRAP bytes left over from a previous Timeout or Wake. */
    pthread_mutex_lock(&c->wr);
    int pending_out = (c->net_out.len > c->net_out.off);
    int flush_r = pending_out ? flush_net_out_timed(c, deadline_ms, c->wake_r) : 0;
    int flush_errno = errno;
    pthread_mutex_unlock(&c->wr);
    if (flush_r == -2 || flush_r == -3) {
      out = flush_r;
      break;
    }
    if (flush_r < 0) {
      c->io_err = 1;
      android_io_errno(c, flush_errno);
      set_err(err_buf, err_cap, "TLS read post-handshake flush: %s", strerror(flush_errno));
      out = -1;
      break;
    }
    int hs_pre = engine_hs(env, c);
    if (hs_pre < 0) {
      set_err(err_buf, err_cap, "TLS read: engine handshake error");
      c->io_err = 1;
      break;
    }
    if (hs_pre == HS_TASK) {
      run_tasks(env, c);
      if (describe_exception_kind(env, err_buf, err_cap, "TLS read task", &c->last_io_kind)) {
        c->io_err = 1;
        break;
      }
      continue;
    }
    if (hs_pre == HS_WRAP) {
      Res wr;
      pthread_mutex_lock(&c->wr);
      int32_t w = wrap_send(env, c, NULL, 0, deadline_ms, c->wake_r, &wr, err_buf, err_cap);
      pthread_mutex_unlock(&c->wr);
      if (w == -2 || w == -3) {
        out = w;
        break;
      }
      if (w < 0) {
        c->io_err = 1;
        break;
      }
      continue;
    }
    if (c->net_in.len == 0) {
      int r = recv_more_timed(env, c, deadline_ms, c->wake_r);
      if (r == -2 || r == -3) {
        out = r;
        break;
      }
      if (r <= 0) {
        android_read_transport_failed(c, r, err_buf, err_cap);
        out = -1;
        break;
      }
    }
    Res res;
    if (unwrap_once(env, c, &res, err_buf, err_cap) != 0) {
      c->io_err = 1;
      break;
    }
    if (res.status == ST_CLOSED) {
      c->eof = 1;
      if (c->app_in.len > c->app_in.off) continue;
      out = 0;
      break;
    }
    if (res.hs == HS_TASK) {
      run_tasks(env, c);
      if (describe_exception_kind(env, err_buf, err_cap, "TLS read task", &c->last_io_kind)) {
        c->io_err = 1;
        break;
      }
    }
    int hs_after = engine_hs(env, c);
    if (hs_after < 0) {
      set_err(err_buf, err_cap, "TLS read: engine handshake error");
      c->io_err = 1;
      break;
    }
    if (hs_after == HS_WRAP) {
      /* Post-handshake flight (e.g. TLS 1.3 KeyUpdate) sent under write lock. */
      Res wr;
      pthread_mutex_lock(&c->wr);
      int32_t w = wrap_send(env, c, NULL, 0, deadline_ms, c->wake_r, &wr, err_buf, err_cap);
      pthread_mutex_unlock(&c->wr);
      if (w == -2 || w == -3) {
        out = w;
        break;
      }
      if (w < 0) {
        c->io_err = 1;
        break;
      }
      continue;
    }
    if (res.status == ST_UNDERFLOW || (res.consumed == 0 && res.produced == 0)) {
      int r = recv_more_timed(env, c, deadline_ms, c->wake_r);
      if (r == -2 || r == -3) {
        out = r;
        break;
      }
      if (r <= 0) {
        android_read_transport_failed(c, r, err_buf, err_cap);
        out = -1;
        break;
      }
    }
  }
  pthread_mutex_unlock(&c->rd);
  (*env)->ExceptionClear(env);
  (*env)->PopLocalFrame(env, NULL);
  return out;
}

int32_t pion_tls_read(void *h, uint8_t *buf, int32_t max_bytes) {
  if (!h || !buf || max_bytes <= 0) return -1;
  int32_t n = pion_tls_read_ex(h, buf, max_bytes, 0, NULL, 0);
  return (n == -2 || n == -3) ? -1 : n;
}

int32_t pion_tls_wake(void *h) {
  AConn *c = (AConn *)h;
  if (!c || c->wake_w < 0) return -1;
  __atomic_store_n(&c->wake_pending, 1, __ATOMIC_SEQ_CST);
  return android_signal_wake(c->wake_w);
}

int64_t pion_tls_wake_token_of(void *h) {
  return h ? ((AConn *)h)->wake_token : 0;
}

int32_t pion_tls_wake_token(int64_t token) {
  return pion_tls_wake_reg_signal(token);
}

void pion_tls_close(void *h) {
  AConn *c = (AConn *)h;
  if (!c) return;
  if (c->wake_token != 0) {
    pion_tls_wake_reg_remove(c->wake_token);
    c->wake_token = 0;
  }
  int64_t linger_until = pion_linger_now_ms() + PION_TLS_LINGER_MS;
  int linger = c->fd >= 0 && !c->io_err && pion_linger_needed(c->fd, 1);
  JNIEnv *env = ready(NULL, 0);
  if (env && (*env)->PushLocalFrame(env, 16) == 0) {
    char err[8];
    Res res;
    pthread_mutex_lock(&c->wr);
    (*env)->CallVoidMethod(env, c->engine, J.eng_close_out);
    if (!(*env)->ExceptionCheck(env)) {
      (void)wrap_send(env, c, NULL, 0, linger_until, -1, &res, err, (int32_t)sizeof err);
    }
    pthread_mutex_unlock(&c->wr);
    (*env)->ExceptionClear(env);
    (*env)->PopLocalFrame(env, NULL);
  }
  if (linger) pion_linger(c->fd, linger_until);
  if (c->fd >= 0) close(c->fd);
  conn_free(env, c);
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
  (void)host;
  (void)port;
  (void)cert_pem;
  (void)key_pem;
  (void)alpn_csv;
  if (out_fd) *out_fd = -1;
  if (out_port) *out_port = 0;
  set_err(err_buf, err_cap, "unsupported: no TLS server on Android");
  return 0;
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
  return pion_tls_listen_ex(host, port, cert_pem, key_pem, NULL, out_fd, out_port, err_buf, err_cap);
}

void *pion_tls_accept(
    int64_t id,
    int32_t *out_fd,
    char *sni_buf,
    int32_t sni_cap,
    char *err_buf,
    int32_t err_cap) {
  (void)id;
  if (out_fd) *out_fd = -1;
  if (sni_buf && sni_cap > 0) sni_buf[0] = '\0';
  set_err(err_buf, err_cap, "unsupported: no TLS server on Android");
  return NULL;
}

void pion_tls_listener_close(int64_t id) {
  (void)id;
}
