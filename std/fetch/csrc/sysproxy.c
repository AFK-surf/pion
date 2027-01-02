/*
 * std/fetch `use_system_proxy`: the operating system's proxy settings for
 * one request as one malloc'd UTF-8 text, `<proxy list>\n<bypass list>` in
 * WinHTTP syntax (`http=host:port;https=host:port`, entries `;`-separated)
 * or, for a Windows automatic configuration answer, `!<PAC list>\n`
 * (`PROXY host:port; DIRECT`), parsed in pure Pion (std/fetch/sysproxy.pion).
 *
 * The settings are read as a job, so a lookup that takes time (Windows
 * WPAD / PAC) can be waited for in short steps between which the caller
 * checks its deadline and cancel flag:
 *   pion_fetch_sysproxy_start(url)        -> job (NULL: no settings)
 *   pion_fetch_sysproxy_wait(job, ms)     -> 1 once the job finished
 *   pion_fetch_sysproxy_finish(job)       -> the text (NULL: none) and lets
 *     go of the job without waiting; a lookup still running is cancelled.
 * Only Windows has a job that runs on; elsewhere the job is the text itself.
 *
 * No system framework or library is linked: Apple platforms (macOS, iOS) open
 * CFNetwork and CoreFoundation by absolute path with dlopen on first use
 * (required functions are looked up once, all or nothing; proxy dictionary
 * keys fall back to literal CFString values when a symbol is not exported, as
 * on iOS), Windows loads winhttp.dll from System32 on first use
 * (InitOnceExecuteOnce) and keeps it, every function through GetProcAddress,
 * every buffer WinHTTP returned freed. Elsewhere there is no system setting:
 * NULL. Programs that call `use_system_proxy` or `resolve_system_proxy` keep
 * this code through dead stripping.
 */
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#if defined(_WIN32)
#include <windows.h>
#elif defined(__APPLE__)
#include <dlfcn.h>
#include <pthread.h>
#endif

void *pion_fetch_sysproxy_start(const char *url);
int32_t pion_fetch_sysproxy_wait(void *job, int32_t ms);
char *pion_fetch_sysproxy_finish(void *job);

#if defined(_WIN32) || defined(__APPLE__)
/* A growing text. `ok == 0` after an allocation failure (then dropped). */
typedef struct {
  char *p;
  size_t len;
  size_t cap;
  int ok;
} SpBuf;

static void sp_put(SpBuf *b, const char *s, size_t n) {
  if (!b->ok) return;
  if (b->len + n + 1 > b->cap) {
    size_t cap = b->cap ? b->cap : 256;
    while (b->len + n + 1 > cap) cap *= 2;
    char *q = (char *)realloc(b->p, cap);
    if (!q) {
      b->ok = 0;
      return;
    }
    b->p = q;
    b->cap = cap;
  }
  memcpy(b->p + b->len, s, n);
  b->len += n;
  b->p[b->len] = 0;
}

static void sp_puts(SpBuf *b, const char *s) { sp_put(b, s, strlen(s)); }

static char *sp_finish(SpBuf *b) {
  if (!b->ok || b->len == 0) {
    free(b->p);
    return NULL;
  }
  return b->p;
}

/* A host name or exception from the system goes into the text only when it
 * cannot change its structure (no separator, blank or control byte). */
static int sp_clean(const char *s) {
  if (!s[0]) return 0;
  for (const unsigned char *c = (const unsigned char *)s; *c; c++) {
    if (*c <= 0x20 || *c == 0x7f || *c == ';' || *c == '=' || *c == ',') return 0;
  }
  return 1;
}
#endif

#if defined(__APPLE__)
/* CoreFoundation types and constants, declared here so nothing refers to the
 * frameworks at link time. */
typedef const void *SpCFTypeRef;
typedef unsigned long SpCFTypeID;
typedef long SpCFIndex;
typedef SpCFTypeRef (*SpCopySettings)(void);
typedef SpCFTypeRef (*SpDictGet)(SpCFTypeRef, const void *);
typedef SpCFTypeID (*SpGetTypeID)(SpCFTypeRef);
typedef SpCFTypeID (*SpTypeID)(void);
typedef unsigned char (*SpNumberGet)(SpCFTypeRef, SpCFIndex, void *);
typedef unsigned char (*SpStringGet)(SpCFTypeRef, char *, SpCFIndex, uint32_t);
typedef SpCFIndex (*SpArrayCount)(SpCFTypeRef);
typedef SpCFTypeRef (*SpArrayAt)(SpCFTypeRef, SpCFIndex);
typedef void (*SpRelease)(SpCFTypeRef);
typedef SpCFTypeRef (*SpStringCreate)(const void *, const char *, uint32_t);
typedef void *(*SpSymFn)(void *, const char *);

#define SP_CF_NUMBER_SINT32 3
#define SP_CF_UTF8 0x08000100u
#define SP_KEY_PREFIX_LEN (sizeof("kCFNetworkProxies") - 1)

enum {
  K_HTTP_ENABLE,
  K_HTTP_PROXY,
  K_HTTP_PORT,
  K_HTTPS_ENABLE,
  K_HTTPS_PROXY,
  K_HTTPS_PORT,
  K_SOCKS_ENABLE,
  K_SOCKS_PROXY,
  K_SOCKS_PORT,
  K_EXCEPTIONS,
  K_EXCLUDE_SIMPLE,
  K_COUNT
};

static const char *const sp_key_names[K_COUNT] = {
  "kCFNetworkProxiesHTTPEnable",   "kCFNetworkProxiesHTTPProxy",  "kCFNetworkProxiesHTTPPort",
  "kCFNetworkProxiesHTTPSEnable",  "kCFNetworkProxiesHTTPSProxy", "kCFNetworkProxiesHTTPSPort",
  "kCFNetworkProxiesSOCKSEnable",  "kCFNetworkProxiesSOCKSProxy", "kCFNetworkProxiesSOCKSPort",
  "kCFNetworkProxiesExceptionsList", "kCFNetworkProxiesExcludeSimpleHostnames",
};

static struct {
  int ready;
  SpCopySettings copy_settings;
  SpDictGet dict_get;
  SpGetTypeID get_type_id;
  SpTypeID string_type_id, number_type_id, array_type_id;
  SpNumberGet number_get;
  SpStringGet string_get;
  SpArrayCount array_count;
  SpArrayAt array_at;
  SpRelease release;
  SpCFTypeRef keys[K_COUNT];
} sp_cf;

static pthread_once_t sp_cf_once = PTHREAD_ONCE_INIT;

static void *sp_sym(void *h, const char *name) { return h ? dlsym(h, name) : NULL; }

/* Prefer CFNetwork's exported CFStringRef constant (zero allocation); when
 * absent (iOS omits non-HTTP keys even though CFNetworkCopySystemProxySettings
 * still populates those entries by string name), construct the literal CFString
 * once for the process's life. */
static void sp_resolve_keys(SpSymFn lookup, void *net, SpStringCreate str_create) {
  for (int i = 0; i < K_COUNT; i++) {
    SpCFTypeRef *k = (SpCFTypeRef *)lookup(net, sp_key_names[i]);
    if (k && *k) {
      sp_cf.keys[i] = *k;
    } else if (str_create) {
      sp_cf.keys[i] = str_create(NULL, sp_key_names[i] + SP_KEY_PREFIX_LEN, SP_CF_UTF8);
    } else {
      sp_cf.keys[i] = NULL;
    }
  }
}

/* Required functions are all or nothing: on any failure both handles are
 * closed again and the table stays empty (`ready == 0`), so no loader
 * reference is kept. Individual proxy keys may fall back to literal CFStrings. */
static void sp_cf_load(void) {
  void *cf = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", RTLD_LAZY | RTLD_LOCAL);
  void *net = dlopen("/System/Library/Frameworks/CFNetwork.framework/CFNetwork", RTLD_LAZY | RTLD_LOCAL);
  if (!cf || !net) goto fail;
  /* (POSIX: dlsym's object pointer converts to a function pointer) */
  *(void **)&sp_cf.copy_settings = sp_sym(net, "CFNetworkCopySystemProxySettings");
  *(void **)&sp_cf.dict_get = sp_sym(cf, "CFDictionaryGetValue");
  *(void **)&sp_cf.get_type_id = sp_sym(cf, "CFGetTypeID");
  *(void **)&sp_cf.string_type_id = sp_sym(cf, "CFStringGetTypeID");
  *(void **)&sp_cf.number_type_id = sp_sym(cf, "CFNumberGetTypeID");
  *(void **)&sp_cf.array_type_id = sp_sym(cf, "CFArrayGetTypeID");
  *(void **)&sp_cf.number_get = sp_sym(cf, "CFNumberGetValue");
  *(void **)&sp_cf.string_get = sp_sym(cf, "CFStringGetCString");
  *(void **)&sp_cf.array_count = sp_sym(cf, "CFArrayGetCount");
  *(void **)&sp_cf.array_at = sp_sym(cf, "CFArrayGetValueAtIndex");
  *(void **)&sp_cf.release = sp_sym(cf, "CFRelease");
  if (!sp_cf.copy_settings || !sp_cf.dict_get || !sp_cf.get_type_id || !sp_cf.string_type_id ||
      !sp_cf.number_type_id || !sp_cf.array_type_id || !sp_cf.number_get || !sp_cf.string_get ||
      !sp_cf.array_count || !sp_cf.array_at || !sp_cf.release) {
    goto fail;
  }
  SpStringCreate str_create = NULL;
  *(void **)&str_create = sp_sym(cf, "CFStringCreateWithCString");
  sp_resolve_keys(sp_sym, net, str_create);
  int have_any = 0;
  for (int i = 0; i < K_COUNT; i++) {
    if (sp_cf.keys[i]) {
      have_any = 1;
      break;
    }
  }
  if (!have_any) goto fail;
  /* Kept open for the process's life (the table points into both). */
  sp_cf.ready = 1;
  return;
fail:
  memset(&sp_cf, 0, sizeof(sp_cf));
  if (net) dlclose(net);
  if (cf) dlclose(cf);
}

static SpCFTypeRef sp_get(SpCFTypeRef dict, int key, SpTypeID want) {
  if (!sp_cf.keys[key]) return NULL;
  SpCFTypeRef v = sp_cf.dict_get(dict, sp_cf.keys[key]);
  return (v && sp_cf.get_type_id(v) == want()) ? v : NULL;
}

static int sp_int(SpCFTypeRef dict, int key) {
  SpCFTypeRef v = sp_get(dict, key, sp_cf.number_type_id);
  int32_t n = 0;
  if (!v || !sp_cf.number_get(v, SP_CF_NUMBER_SINT32, &n)) return 0;
  return (int)n;
}

static int sp_str(SpCFTypeRef s, char *out, SpCFIndex cap) {
  return s && sp_cf.get_type_id(s) == sp_cf.string_type_id() && sp_cf.string_get(s, out, cap, SP_CF_UTF8) && sp_clean(out);
}

/* `scheme=host:port;` for an enabled proxy with a host name. */
static void sp_proxy(SpBuf *b, SpCFTypeRef dict, const char *scheme, int enable, int host_key, int port_key) {
  char host[1024];
  if (!sp_int(dict, enable) || !sp_str(sp_get(dict, host_key, sp_cf.string_type_id), host, sizeof(host))) return;
  int port = sp_int(dict, port_key);
  char num[16];
  int n = 0;
  if (port > 0 && port < 65536) {
    char rev[8];
    int r = 0;
    while (port > 0) {
      rev[r++] = (char)('0' + port % 10);
      port /= 10;
    }
    num[n++] = ':';
    while (r > 0) num[n++] = rev[--r];
  }
  num[n] = 0;
  sp_puts(b, scheme);
  sp_puts(b, "=");
  /* An IPv6 literal gets brackets so its colons are not read as a port. */
  int v6 = strchr(host, ':') != NULL && host[0] != '[';
  if (v6) sp_puts(b, "[");
  sp_puts(b, host);
  if (v6) sp_puts(b, "]");
  sp_puts(b, num);
  sp_puts(b, ";");
}

static char *sp_settings_from_dict(SpCFTypeRef dict) {
  SpBuf b = {NULL, 0, 0, 1};
  sp_proxy(&b, dict, "http", K_HTTP_ENABLE, K_HTTP_PROXY, K_HTTP_PORT);
  sp_proxy(&b, dict, "https", K_HTTPS_ENABLE, K_HTTPS_PROXY, K_HTTPS_PORT);
  sp_proxy(&b, dict, "socks", K_SOCKS_ENABLE, K_SOCKS_PROXY, K_SOCKS_PORT);
  if (b.len > 0) {
    sp_puts(&b, "\n");
    if (sp_int(dict, K_EXCLUDE_SIMPLE)) sp_puts(&b, "<local>;");
    SpCFTypeRef ex = sp_get(dict, K_EXCEPTIONS, sp_cf.array_type_id);
    SpCFIndex n = ex ? sp_cf.array_count(ex) : 0;
    for (SpCFIndex i = 0; i < n; i++) {
      char e[1024];
      if (sp_str(sp_cf.array_at(ex, i), e, sizeof(e))) {
        sp_puts(&b, e);
        sp_puts(&b, ";");
      }
    }
  }
  return sp_finish(&b);
}

static char *sp_settings(void) {
  pthread_once(&sp_cf_once, sp_cf_load);
  if (!sp_cf.ready) return NULL;
  SpCFTypeRef dict = sp_cf.copy_settings();
  if (!dict) return NULL;
  char *out = sp_settings_from_dict(dict);
  /* Values from CFDictionaryGetValue / CFArrayGetValueAtIndex are borrowed:
   * the copied dictionary is the one reference to release. */
  sp_cf.release(dict);
  return out;
}


/* Apple platforms (macOS, iOS) read settings at once: the job is the text. */
void *pion_fetch_sysproxy_start(const char *url) {
  (void)url;
  return sp_settings();
}

int32_t pion_fetch_sysproxy_wait(void *job, int32_t ms) {
  (void)job;
  (void)ms;
  return 1;
}

char *pion_fetch_sysproxy_finish(void *job) {
  return (char *)job;
}

#elif defined(_WIN32)
/* WinHTTP's structures and constants, declared here (winhttp.h is not
 * needed to build, and nothing refers to winhttp.dll at link time). */
typedef struct {
  BOOL fAutoDetect;
  LPWSTR lpszAutoConfigUrl;
  LPWSTR lpszProxy;
  LPWSTR lpszProxyBypass;
} SpIeConfig;

typedef struct {
  DWORD dwAccessType;
  LPWSTR lpszProxy;
  LPWSTR lpszProxyBypass;
} SpProxyInfo;

/* WINHTTP_AUTOPROXY_OPTIONS */
typedef struct {
  DWORD dwFlags;
  DWORD dwAutoDetectFlags;
  LPCWSTR lpszAutoConfigUrl;
  LPVOID lpvReserved;
  DWORD dwReserved;
  BOOL fAutoLogonIfChallenged;
} SpAutoOptions;

/* WINHTTP_PROXY_RESULT_ENTRY / WINHTTP_PROXY_RESULT */
typedef struct {
  BOOL fProxy;
  BOOL fBypass;
  int ProxyScheme; /* INTERNET_SCHEME */
  LPWSTR pwszProxy;
  WORD ProxyPort; /* INTERNET_PORT */
} SpProxyEntry;

typedef struct {
  DWORD cEntries;
  SpProxyEntry *pEntries;
} SpProxyResult;

/* WINHTTP_ASYNC_RESULT */
typedef struct {
  DWORD_PTR dwResult;
  DWORD dwError;
} SpAsyncResult;

typedef void(CALLBACK *SpStatusCallback)(void *, DWORD_PTR, DWORD, LPVOID, DWORD);
typedef BOOL(WINAPI *SpGetIeConfig)(SpIeConfig *);
typedef BOOL(WINAPI *SpGetDefault)(SpProxyInfo *);
typedef void *(WINAPI *SpOpen)(LPCWSTR, DWORD, LPCWSTR, LPCWSTR, DWORD);
typedef DWORD(WINAPI *SpCreateResolver)(void *, void **);
typedef SpStatusCallback(WINAPI *SpSetCallback)(void *, SpStatusCallback, DWORD, DWORD_PTR);
typedef BOOL(WINAPI *SpSetOption)(void *, DWORD, LPVOID, DWORD);
typedef DWORD(WINAPI *SpGetForUrlEx)(void *, LPCWSTR, SpAutoOptions *, DWORD_PTR);
typedef DWORD(WINAPI *SpGetResult)(void *, SpProxyResult *);
typedef void(WINAPI *SpFreeResult)(SpProxyResult *);
typedef BOOL(WINAPI *SpClose)(void *);

#define SP_ACCESS_TYPE_NO_PROXY 1
#define SP_ACCESS_TYPE_NAMED_PROXY 3
#define SP_FLAG_ASYNC 0x10000000
#define SP_AUTOPROXY_AUTO_DETECT 0x1
#define SP_AUTOPROXY_CONFIG_URL 0x2
#define SP_AUTO_DETECT_TYPE_DHCP 0x1
#define SP_AUTO_DETECT_TYPE_DNS_A 0x2
#define SP_OPTION_CONTEXT_VALUE 45
#define SP_STATUS_HANDLE_CLOSING 0x00000800
#define SP_STATUS_REQUEST_ERROR 0x00200000
#define SP_STATUS_GETPROXYFORURL_COMPLETE 0x01000000
#define SP_CALLBACK_FLAGS (SP_STATUS_HANDLE_CLOSING | SP_STATUS_REQUEST_ERROR | SP_STATUS_GETPROXYFORURL_COMPLETE)
#define SP_INVALID_CALLBACK ((SpStatusCallback)(intptr_t)-1)
#define SP_SCHEME_HTTP 1
#define SP_SCHEME_HTTPS 2
#define SP_SCHEME_SOCKS 4
/* winhttp.dll, loaded once for the process's life (like CFNetwork on
 * macOS): a late WinHTTP callback can never run after it was unloaded. */
static struct {
  int ready;
  SpGetIeConfig get_ie;
  SpGetDefault get_def;
  SpOpen open;
  SpCreateResolver create;
  SpSetCallback set_cb;
  SpSetOption set_opt;
  SpGetForUrlEx for_url;
  SpGetResult get_result;
  SpFreeResult free_result;
  SpClose close;
} sp_w;

static INIT_ONCE sp_w_once = INIT_ONCE_STATIC_INIT;

/* One asynchronous session for every lookup, opened on the first one and
 * kept for the process's life (WinHTTP keeps its WPAD / PAC caches per
 * session): a job never closes a WinHTTP handle from a callback. */
static void *sp_session;
static INIT_ONCE sp_session_once = INIT_ONCE_STATIC_INIT;

static void *sp_proc(HMODULE mod, const char *name) { return (void *)GetProcAddress(mod, name); }

static BOOL CALLBACK sp_w_load(PINIT_ONCE once, PVOID param, PVOID *ctx) {
  (void)once;
  (void)param;
  (void)ctx;
  HMODULE mod = LoadLibraryExW(L"winhttp.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
  if (!mod) return TRUE;
  sp_w.get_ie = (SpGetIeConfig)sp_proc(mod, "WinHttpGetIEProxyConfigForCurrentUser");
  sp_w.get_def = (SpGetDefault)sp_proc(mod, "WinHttpGetDefaultProxyConfiguration");
  /* The lookup's functions: all or none (none before Windows 8). */
  sp_w.open = (SpOpen)sp_proc(mod, "WinHttpOpen");
  sp_w.create = (SpCreateResolver)sp_proc(mod, "WinHttpCreateProxyResolver");
  sp_w.set_cb = (SpSetCallback)sp_proc(mod, "WinHttpSetStatusCallback");
  sp_w.set_opt = (SpSetOption)sp_proc(mod, "WinHttpSetOption");
  sp_w.for_url = (SpGetForUrlEx)sp_proc(mod, "WinHttpGetProxyForUrlEx");
  sp_w.get_result = (SpGetResult)sp_proc(mod, "WinHttpGetProxyResult");
  sp_w.free_result = (SpFreeResult)sp_proc(mod, "WinHttpFreeProxyResult");
  sp_w.close = (SpClose)sp_proc(mod, "WinHttpCloseHandle");
  sp_w.ready = sp_w.open && sp_w.create && sp_w.set_cb && sp_w.set_opt && sp_w.for_url && sp_w.get_result &&
               sp_w.free_result && sp_w.close;
  return TRUE;
}

static BOOL CALLBACK sp_session_open(PINIT_ONCE once, PVOID param, PVOID *ctx) {
  (void)once;
  (void)param;
  (void)ctx;
  sp_session = sp_w.open(L"pion/fetch", SP_ACCESS_TYPE_NO_PROXY, NULL, NULL, SP_FLAG_ASYNC);
  return TRUE;
}

/* A job: settled (`text`, `pending` 0) or an automatic configuration lookup
 * running on WinHTTP's threads (`pending` 1). A lookup job has two owners
 * once its callback is registered: the caller, until finish, and the
 * resolver handle, until its HANDLE_CLOSING notification (its last one);
 * whichever lets go last frees it (`sp_job_release`), so finish never waits
 * for WinHTTP and a late notification never finds the job freed. */
typedef struct {
  volatile LONG refs;
  int pending;
  char *text;
  void *resolver;
  HANDLE done;         /* set when the lookup completed or failed */
  volatile LONG error; /* 0 once the lookup completed, else its error */
  LPWSTR pac_url;      /* the setup script address (GlobalFree) */
  WCHAR *wurl;
  SpAutoOptions opts;
} SpJob;

/* Appends `w` as UTF-8, its line breaks turned into `;` (they would end the
 * proxy list early). */
static void sp_put_wide(SpBuf *b, const WCHAR *w) {
  if (!w || !w[0]) return;
  int n = WideCharToMultiByte(CP_UTF8, 0, w, -1, NULL, 0, NULL, NULL);
  if (n <= 1) return;
  char *s = (char *)malloc((size_t)n);
  if (!s) {
    b->ok = 0;
    return;
  }
  if (WideCharToMultiByte(CP_UTF8, 0, w, -1, s, n, NULL, NULL) == n) {
    for (int i = 0; i < n - 1; i++) {
      if (s[i] == '\r' || s[i] == '\n') s[i] = ';';
    }
    sp_put(b, s, (size_t)(n - 1));
  }
  free(s);
}

static void sp_free(LPWSTR p) {
  if (p) GlobalFree((HGLOBAL)p);
}

/* `<proxy list>\n<bypass list>` of a named proxy. */
static void sp_put_named(SpBuf *b, const SpProxyInfo *pi) {
  if (pi->dwAccessType != SP_ACCESS_TYPE_NAMED_PROXY || !pi->lpszProxy || !pi->lpszProxy[0]) return;
  sp_put_wide(b, pi->lpszProxy);
  sp_puts(b, "\n");
  sp_put_wide(b, pi->lpszProxyBypass);
}

/* WinHTTP's default proxy (`netsh winhttp set proxy`), or NULL. */
static char *sp_default(void) {
  SpBuf b = {NULL, 0, 0, 1};
  SpProxyInfo pi;
  memset(&pi, 0, sizeof(pi));
  if (sp_w.get_def && sp_w.get_def(&pi)) {
    sp_put_named(&b, &pi);
    sp_free(pi.lpszProxy);
    sp_free(pi.lpszProxyBypass);
  }
  return sp_finish(&b);
}

/* The answer as `!<PAC list>\n`: `DIRECT`, `PROXY host:port` for an HTTP
 * proxy, or `HTTPS` / `SOCKS` / `OTHER host:port`, with malformed hosts
 * dropped. */
static char *sp_pac_text(const SpProxyResult *r) {
  SpBuf b = {NULL, 0, 0, 1};
  sp_puts(&b, "!");
  for (DWORD i = 0; i < r->cEntries; i++) {
    const SpProxyEntry *e = &r->pEntries[i];
    if (!e->fProxy) {
      sp_puts(&b, "DIRECT;");
      continue;
    }
    SpBuf h = {NULL, 0, 0, 1};
    sp_put_wide(&h, e->pwszProxy);
    if (h.ok && h.len > 0 && sp_clean(h.p)) {
      const char *kw = e->ProxyScheme == SP_SCHEME_HTTP    ? "PROXY "
                       : e->ProxyScheme == SP_SCHEME_HTTPS ? "HTTPS "
                       : e->ProxyScheme == SP_SCHEME_SOCKS ? "SOCKS "
                                                           : "OTHER ";
      int v6 = strchr(h.p, ':') != NULL && h.p[0] != '[';
      /* `:port` only for a port: 0 (INTERNET_DEFAULT_PORT) leaves it to the
       * parser's default for that scheme. */
      char rev[8], port[8];
      int r2 = 0, n = 0;
      unsigned p = e->ProxyPort;
      while (p > 0) {
        rev[r2++] = (char)('0' + p % 10);
        p /= 10;
      }
      if (r2 > 0) port[n++] = ':';
      while (r2 > 0) port[n++] = rev[--r2];
      port[n] = 0;
      sp_puts(&b, kw);
      if (v6) sp_puts(&b, "[");
      sp_puts(&b, h.p);
      if (v6) sp_puts(&b, "]");
      sp_puts(&b, port);
      sp_puts(&b, ";");
    } else if (!h.ok) {
      b.ok = 0;
    }
    free(h.p);
  }
  sp_puts(&b, "\n");
  return sp_finish(&b);
}

/* Drops one owner; the last one frees the job (no WinHTTP call: it may run
 * inside the resolver's HANDLE_CLOSING notification). */
static void sp_job_release(SpJob *j) {
  if (InterlockedDecrement(&j->refs) != 0) return;
  if (j->done) CloseHandle(j->done);
  sp_free(j->pac_url);
  free(j->wurl);
  free(j->text);
  free(j);
}

/* Runs on a WinHTTP thread with the job as context (the resolver's context
 * value and WinHttpGetProxyForUrlEx's pContext, the same pointer). */
static void CALLBACK sp_callback(void *h, DWORD_PTR ctx, DWORD status, LPVOID info, DWORD len) {
  SpJob *j = (SpJob *)ctx;
  (void)h;
  (void)len;
  if (!j) return;
  if (status == SP_STATUS_GETPROXYFORURL_COMPLETE) {
    InterlockedExchange(&j->error, 0);
    SetEvent(j->done);
  } else if (status == SP_STATUS_REQUEST_ERROR) {
    const SpAsyncResult *r = (const SpAsyncResult *)info;
    InterlockedExchange(&j->error, (LONG)(r && r->dwError ? r->dwError : 1));
    SetEvent(j->done);
  } else if (status == SP_STATUS_HANDLE_CLOSING) {
    sp_job_release(j); /* the resolver's ownership */
  }
}

/* Starts the automatic configuration lookup for `url` on a resolver of the
 * shared asynchronous session. The job when it runs; NULL when it is
 * unavailable (no such exports, before Windows 8) or could not start, its
 * resources released (a registered callback's ownership with the
 * resolver's close). */
static SpJob *sp_lookup_start(LPWSTR pac_url, BOOL auto_detect, const char *url) {
  if (sp_w.ready) InitOnceExecuteOnce(&sp_session_once, sp_session_open, NULL, NULL);
  if (!sp_w.ready || !sp_session || !url || !url[0]) {
    sp_free(pac_url);
    return NULL;
  }
  SpJob *j = (SpJob *)calloc(1, sizeof(SpJob));
  if (!j) {
    sp_free(pac_url);
    return NULL;
  }
  j->refs = 1;
  j->pac_url = pac_url;
  int wn = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, url, -1, NULL, 0);
  if (wn <= 1) goto fail;
  j->wurl = (WCHAR *)malloc((size_t)wn * sizeof(WCHAR));
  if (!j->wurl || MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, url, -1, j->wurl, wn) != wn) goto fail;
  j->done = CreateEventW(NULL, TRUE, FALSE, NULL);
  if (!j->done) goto fail;
  if (sp_w.create(sp_session, &j->resolver) != ERROR_SUCCESS || !j->resolver) {
    j->resolver = NULL;
    goto fail;
  }
  DWORD_PTR ctx = (DWORD_PTR)j;
  /* The resolver's context value is what HANDLE_CLOSING reports; without
   * it the job's second owner could not be found, so no lookup. Until the
   * callback is registered the resolver closes with no notification. */
  if (!sp_w.set_opt(j->resolver, SP_OPTION_CONTEXT_VALUE, &ctx, sizeof(ctx))) goto fail;
  j->refs = 2;
  if (sp_w.set_cb(j->resolver, sp_callback, SP_CALLBACK_FLAGS, 0) == SP_INVALID_CALLBACK) {
    j->refs = 1;
    goto fail;
  }
  if (auto_detect) {
    j->opts.dwFlags |= SP_AUTOPROXY_AUTO_DETECT;
    j->opts.dwAutoDetectFlags = SP_AUTO_DETECT_TYPE_DHCP | SP_AUTO_DETECT_TYPE_DNS_A;
  }
  if (j->pac_url && j->pac_url[0]) {
    j->opts.dwFlags |= SP_AUTOPROXY_CONFIG_URL;
    j->opts.lpszAutoConfigUrl = j->pac_url;
  }
  j->opts.fAutoLogonIfChallenged = TRUE;
  InterlockedExchange(&j->error, 1);
  j->pending = 1;
  if (sp_w.for_url(j->resolver, j->wurl, &j->opts, ctx) != ERROR_IO_PENDING) {
    sp_w.close(j->resolver); /* HANDLE_CLOSING releases the second owner */
    sp_job_release(j);
    return NULL;
  }
  return j;
fail:
  if (j->resolver) sp_w.close(j->resolver);
  sp_job_release(j);
  return NULL;
}

static SpJob *sp_settled(char *text) {
  if (!text) return NULL;
  SpJob *j = (SpJob *)calloc(1, sizeof(SpJob));
  if (!j) {
    free(text);
    return NULL;
  }
  j->refs = 1;
  j->text = text;
  return j;
}

/* The current user's manual proxy; else, with automatic configuration on,
 * a lookup of its answer for `url`; else a direct connection (NULL).
 * WinHTTP's default proxy (`netsh winhttp set proxy`) applies only when
 * `WinHttpGetIEProxyConfigForCurrentUser` cannot be read (e.g. a Windows
 * service without a user profile), so an interactive user who turned proxy
 * off is never overridden by a stale machine-wide WinHTTP setting. */
void *pion_fetch_sysproxy_start(const char *url) {
  InitOnceExecuteOnce(&sp_w_once, sp_w_load, NULL, NULL);
  SpIeConfig ie;
  memset(&ie, 0, sizeof(ie));
  if (!sp_w.get_ie || !sp_w.get_ie(&ie)) return sp_settled(sp_default());
  char *text = NULL;
  SpJob *j = NULL;
  if (ie.lpszProxy && ie.lpszProxy[0]) {
    SpBuf b = {NULL, 0, 0, 1};
    sp_put_wide(&b, ie.lpszProxy);
    sp_puts(&b, "\n");
    sp_put_wide(&b, ie.lpszProxyBypass);
    text = sp_finish(&b);
  } else if (ie.fAutoDetect || (ie.lpszAutoConfigUrl && ie.lpszAutoConfigUrl[0])) {
    j = sp_lookup_start(ie.lpszAutoConfigUrl, ie.fAutoDetect, url);
    ie.lpszAutoConfigUrl = NULL; /* the lookup's now (or freed) */
  }
  sp_free(ie.lpszAutoConfigUrl);
  sp_free(ie.lpszProxy);
  sp_free(ie.lpszProxyBypass);
  if (j) return j;
  return sp_settled(text);
}

int32_t pion_fetch_sysproxy_wait(void *job, int32_t ms) {
  SpJob *j = (SpJob *)job;
  if (!j || !j->pending) return 1;
  return WaitForSingleObject(j->done, ms > 0 ? (DWORD)ms : 0) == WAIT_OBJECT_0;
}

/* Never waits: a lookup still running is cancelled by closing its resolver,
 * whose HANDLE_CLOSING frees the job whenever it comes. */
char *pion_fetch_sysproxy_finish(void *job) {
  SpJob *j = (SpJob *)job;
  if (!j) return NULL;
  if (!j->pending) {
    char *text = j->text;
    free(j);
    return text;
  }
  char *text = NULL;
  if (WaitForSingleObject(j->done, 0) == WAIT_OBJECT_0 && InterlockedCompareExchange(&j->error, 0, 0) == 0) {
    SpProxyResult r;
    memset(&r, 0, sizeof(r));
    if (sp_w.get_result(j->resolver, &r) == ERROR_SUCCESS) {
      text = sp_pac_text(&r);
      sp_w.free_result(&r);
    }
  }
  sp_w.close(j->resolver);
  sp_job_release(j);
  return text;
}

#else
/* Linux, Android and the rest: no system-wide proxy setting to read (desktop
 * environments keep theirs in their own stores); a direct connection. */
void *pion_fetch_sysproxy_start(const char *url) {
  (void)url;
  return NULL;
}

int32_t pion_fetch_sysproxy_wait(void *job, int32_t ms) {
  (void)job;
  (void)ms;
  return 1;
}

char *pion_fetch_sysproxy_finish(void *job) {
  return (char *)job;
}
#endif
