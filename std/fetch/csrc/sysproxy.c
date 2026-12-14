/*
 * std/fetch `use_system_proxy`: the operating system's manual proxy settings
 * as one malloc'd UTF-8 text, `<proxy list>\n<bypass list>` in WinHTTP
 * syntax (`http=host:port;https=host:port`, entries `;`-separated), parsed
 * in pure Pion (std/fetch/sysproxy.pion). NULL: no settings, or they could
 * not be read (a direct connection).
 *
 * No system framework or library is linked: macOS opens CFNetwork and
 * CoreFoundation by absolute path with dlopen on first use (the symbols are
 * looked up once, all or nothing), Windows loads winhttp.dll from System32
 * for each call and frees it after (every buffer WinHTTP returned has been
 * GlobalFree'd by then). Elsewhere there is no system setting: NULL.
 * Called only through `use_system_proxy`, so a program that never calls it
 * links none of this (per-function sections, dead stripping).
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

char *pion_fetch_sysproxy(void);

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

/* A host name or exception from the system goes into the text only when it
 * cannot change its structure (no separator, blank or control byte). */
static int sp_clean(const char *s) {
  if (!s[0]) return 0;
  for (const unsigned char *c = (const unsigned char *)s; *c; c++) {
    if (*c <= 0x20 || *c == 0x7f || *c == ';' || *c == '=' || *c == ',') return 0;
  }
  return 1;
}

#define SP_CF_NUMBER_SINT32 3
#define SP_CF_UTF8 0x08000100u

enum {
  K_HTTP_ENABLE,
  K_HTTP_PROXY,
  K_HTTP_PORT,
  K_HTTPS_ENABLE,
  K_HTTPS_PROXY,
  K_HTTPS_PORT,
  K_EXCEPTIONS,
  K_EXCLUDE_SIMPLE,
  K_COUNT
};

static const char *const sp_key_names[K_COUNT] = {
  "kCFNetworkProxiesHTTPEnable",   "kCFNetworkProxiesHTTPProxy",  "kCFNetworkProxiesHTTPPort",
  "kCFNetworkProxiesHTTPSEnable",  "kCFNetworkProxiesHTTPSProxy", "kCFNetworkProxiesHTTPSPort",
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

/* All or nothing: on any failure both handles are closed again and the
 * table stays empty (`ready == 0`), so no loader reference is kept. */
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
  /* The dictionary keys are CFStringRef constants exported by CFNetwork. */
  for (int i = 0; i < K_COUNT; i++) {
    SpCFTypeRef *k = (SpCFTypeRef *)sp_sym(net, sp_key_names[i]);
    if (!k || !*k) goto fail;
    sp_cf.keys[i] = *k;
  }
  /* Kept open for the process's life (the table points into both). */
  sp_cf.ready = 1;
  return;
fail:
  memset(&sp_cf, 0, sizeof(sp_cf));
  if (net) dlclose(net);
  if (cf) dlclose(cf);
}

static SpCFTypeRef sp_get(SpCFTypeRef dict, int key, SpTypeID want) {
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

char *pion_fetch_sysproxy(void) {
  pthread_once(&sp_cf_once, sp_cf_load);
  if (!sp_cf.ready) return NULL;
  SpCFTypeRef dict = sp_cf.copy_settings();
  if (!dict) return NULL;
  SpBuf b = {NULL, 0, 0, 1};
  sp_proxy(&b, dict, "http", K_HTTP_ENABLE, K_HTTP_PROXY, K_HTTP_PORT);
  sp_proxy(&b, dict, "https", K_HTTPS_ENABLE, K_HTTPS_PROXY, K_HTTPS_PORT);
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
  /* Values from CFDictionaryGetValue / CFArrayGetValueAtIndex are borrowed:
   * the copied dictionary is the one reference to release. */
  sp_cf.release(dict);
  return sp_finish(&b);
}

#elif defined(_WIN32)
/* WinHTTP's structures, declared here (winhttp.h is not needed to build). */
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

typedef BOOL(WINAPI *SpGetIeConfig)(SpIeConfig *);
typedef BOOL(WINAPI *SpGetDefault)(SpProxyInfo *);

#define SP_WINHTTP_ACCESS_TYPE_NAMED_PROXY 3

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

char *pion_fetch_sysproxy(void) {
  HMODULE mod = LoadLibraryExW(L"winhttp.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
  if (!mod) return NULL;
  SpGetIeConfig get_ie = (SpGetIeConfig)(void (*)(void))GetProcAddress(mod, "WinHttpGetIEProxyConfigForCurrentUser");
  SpGetDefault get_def = (SpGetDefault)(void (*)(void))GetProcAddress(mod, "WinHttpGetDefaultProxyConfiguration");
  SpBuf b = {NULL, 0, 0, 1};
  int have = 0;
  SpIeConfig ie;
  memset(&ie, 0, sizeof(ie));
  if (get_ie && get_ie(&ie)) {
    if (ie.lpszProxy && ie.lpszProxy[0]) {
      sp_put_wide(&b, ie.lpszProxy);
      sp_puts(&b, "\n");
      sp_put_wide(&b, ie.lpszProxyBypass);
      have = 1;
    }
    sp_free(ie.lpszAutoConfigUrl);
    sp_free(ie.lpszProxy);
    sp_free(ie.lpszProxyBypass);
  }
  if (!have && get_def) {
    SpProxyInfo pi;
    memset(&pi, 0, sizeof(pi));
    if (get_def(&pi)) {
      if (pi.dwAccessType == SP_WINHTTP_ACCESS_TYPE_NAMED_PROXY && pi.lpszProxy && pi.lpszProxy[0]) {
        sp_put_wide(&b, pi.lpszProxy);
        sp_puts(&b, "\n");
        sp_put_wide(&b, pi.lpszProxyBypass);
      }
      sp_free(pi.lpszProxy);
      sp_free(pi.lpszProxyBypass);
    }
  }
  FreeLibrary(mod);
  return sp_finish(&b);
}

#else
/* Linux, Android and the rest: no system-wide proxy setting to read (desktop
 * environments keep theirs in their own stores); a direct connection. */
char *pion_fetch_sysproxy(void) { return NULL; }
#endif
