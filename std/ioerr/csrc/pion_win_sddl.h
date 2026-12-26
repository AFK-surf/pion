/* Header-only Windows owner-only DACL helper shared by std/dial and std/fs
 * (`#include "pion_win_sddl.h"`, `-I../ioerr/csrc`). Loads advapi32.dll from
 * System32 only on first use so callers link zero extra import libraries.
 *
 * Protected owner-only SDs assign Owner to TokenUser and grant GENERIC_ALL
 * exclusively to the current process TokenUser SID and LocalSystem (SY):
 *   files / pipes: O:<UserSid>D:P(A;;GA;;;<UserSid>)(A;;GA;;;SY)
 *   directories:   O:<UserSid>D:P(A;OICI;GA;;;<UserSid>)(A;OICI;GA;;;SY)
 * Setting Owner explicitly avoids elevated processes defaulting new objects to
 * BUILTIN\Administrators, which later fails cross-shell/non-elevated checks.
 */
#ifndef PION_WIN_SDDL_H
#define PION_WIN_SDDL_H

#ifdef _WIN32

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>

#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wchar.h>

#ifndef LOAD_LIBRARY_SEARCH_SYSTEM32
#define LOAD_LIBRARY_SEARCH_SYSTEM32 0x00000800
#endif
#ifndef SDDL_REVISION_1
#define SDDL_REVISION_1 1
#endif
#ifndef SE_FILE_OBJECT
#define SE_FILE_OBJECT 1
#endif
#ifndef OWNER_SECURITY_INFORMATION
#define OWNER_SECURITY_INFORMATION 0x00000001L
#endif
#ifndef DACL_SECURITY_INFORMATION
#define DACL_SECURITY_INFORMATION 0x00000004L
#endif
#ifndef PROTECTED_DACL_SECURITY_INFORMATION
#define PROTECTED_DACL_SECURITY_INFORMATION 0x80000000L
#endif
#ifndef SE_DACL_PRESENT
#define SE_DACL_PRESENT 0x0004
#endif
#ifndef SE_DACL_PROTECTED
#define SE_DACL_PROTECTED 0x1000
#endif
#ifndef ACCESS_ALLOWED_ACE_TYPE
#define ACCESS_ALLOWED_ACE_TYPE 0x0
#endif
#ifndef ACCESS_DENIED_ACE_TYPE
#define ACCESS_DENIED_ACE_TYPE 0x1
#endif
#ifndef INHERIT_ONLY_ACE
#define INHERIT_ONLY_ACE 0x8
#endif
#ifndef SECURITY_MAX_SID_SIZE
#define SECURITY_MAX_SID_SIZE 68
#endif

typedef BOOL(WINAPI *PionOpenProcessTokenFn)(HANDLE, DWORD, PHANDLE);
typedef BOOL(WINAPI *PionGetTokenInformationFn)(HANDLE, TOKEN_INFORMATION_CLASS, LPVOID, DWORD, PDWORD);
typedef BOOL(WINAPI *PionConvertSidToStringSidWFn)(PSID, LPWSTR *);
typedef BOOL(WINAPI *PionConvertStringSDWFn)(LPCWSTR, DWORD, PSECURITY_DESCRIPTOR *, PULONG);
typedef DWORD(WINAPI *PionGetSecurityInfoFn)(HANDLE, DWORD, DWORD, PSID *, PSID *, PACL *, PACL *, PSECURITY_DESCRIPTOR *);
typedef DWORD(WINAPI *PionSetSecurityInfoFn)(HANDLE, DWORD, DWORD, PSID, PSID, PACL, PACL);
typedef BOOL(WINAPI *PionGetSDControlFn)(PSECURITY_DESCRIPTOR, PSECURITY_DESCRIPTOR_CONTROL, LPDWORD);
typedef BOOL(WINAPI *PionGetSDDaclFn)(PSECURITY_DESCRIPTOR, LPBOOL, PACL *, LPBOOL);
typedef BOOL(WINAPI *PionGetAclInfoFn)(PACL, LPVOID, DWORD, ACL_INFORMATION_CLASS);
typedef BOOL(WINAPI *PionGetAceFn)(PACL, DWORD, LPVOID *);
typedef BOOL(WINAPI *PionIsValidSidFn)(PSID);
typedef BOOL(WINAPI *PionEqualSidFn)(PSID, PSID);
typedef DWORD(WINAPI *PionGetLengthSidFn)(PSID);
typedef BOOL(WINAPI *PionCopySidFn)(DWORD, PSID, PSID);
typedef BOOL(WINAPI *PionCreateWellKnownSidFn)(WELL_KNOWN_SID_TYPE, PSID, PSID, DWORD *);

typedef struct {
    INIT_ONCE base_once;
    INIT_ONCE acl_once;
    HMODULE advapi;
    PionConvertSidToStringSidWFn sid_to_str;
    PionConvertStringSDWFn str_to_sd;
    WCHAR file_sddl[512];
    WCHAR dir_sddl[512];
    BYTE user_sid[SECURITY_MAX_SID_SIZE];
    BYTE owner_sid[SECURITY_MAX_SID_SIZE];
    BYTE sy_sid[SECURITY_MAX_SID_SIZE];
    int has_owner_sid;
    int base_ready;
    DWORD base_err;
    PionGetSecurityInfoFn get_sec_info;
    PionSetSecurityInfoFn set_sec_info;
    PionGetSDControlFn get_sd_ctrl;
    PionGetSDDaclFn get_sd_dacl;
    PionGetAclInfoFn get_acl_info;
    PionGetAceFn get_ace;
    PionIsValidSidFn is_valid_sid;
    PionEqualSidFn equal_sid;
    int acl_ready;
    DWORD acl_err;
} PionWinSddlState;

static inline PionWinSddlState *pion_win_sddl_state(void) {
    /* Zero-initialized static storage matches INIT_ONCE_STATIC_INIT on Windows. */
    static PionWinSddlState st;
    return &st;
}

static inline int pion_win_sddl_build(WCHAR *dst, size_t cap, int is_dir, const WCHAR *sid_str) {
    static const WCHAR k_o[] = L"O:";
    static const WCHAR k_d_file[] = L"D:P(A;;GA;;;";
    static const WCHAR k_d_dir[] = L"D:P(A;OICI;GA;;;";
    static const WCHAR k_s_file[] = L")(A;;GA;;;SY)";
    static const WCHAR k_s_dir[] = L")(A;OICI;GA;;;SY)";
    const WCHAR *d = is_dir ? k_d_dir : k_d_file;
    const WCHAR *s = is_dir ? k_s_dir : k_s_file;
    size_t lo = wcslen(k_o);
    size_t ld = wcslen(d);
    size_t ls = wcslen(sid_str);
    size_t lx = wcslen(s);
    if (ls == 0 || lo + ls + ld + ls + lx + 1 > cap) return 0;
    size_t p = 0;
    memcpy(dst + p, k_o, lo * sizeof(WCHAR));
    p += lo;
    memcpy(dst + p, sid_str, ls * sizeof(WCHAR));
    p += ls;
    memcpy(dst + p, d, ld * sizeof(WCHAR));
    p += ld;
    memcpy(dst + p, sid_str, ls * sizeof(WCHAR));
    p += ls;
    memcpy(dst + p, s, (lx + 1) * sizeof(WCHAR));
    return 1;
}

static inline BOOL CALLBACK pion_win_sddl_init_base(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once;
    (void)ctx;
    PionWinSddlState *st = (PionWinSddlState *)param;
    HMODULE mod = LoadLibraryExW(L"advapi32.dll", NULL, LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!mod) {
        st->base_err = GetLastError();
        return TRUE;
    }
    PionOpenProcessTokenFn fn_open_tok =
        (PionOpenProcessTokenFn)(uintptr_t)GetProcAddress(mod, "OpenProcessToken");
    PionGetTokenInformationFn fn_get_tok =
        (PionGetTokenInformationFn)(uintptr_t)GetProcAddress(mod, "GetTokenInformation");
    PionConvertSidToStringSidWFn fn_sid_str =
        (PionConvertSidToStringSidWFn)(uintptr_t)GetProcAddress(mod, "ConvertSidToStringSidW");
    PionConvertStringSDWFn fn_sddl =
        (PionConvertStringSDWFn)(uintptr_t)GetProcAddress(mod, "ConvertStringSecurityDescriptorToSecurityDescriptorW");
    PionGetLengthSidFn fn_len_sid =
        (PionGetLengthSidFn)(uintptr_t)GetProcAddress(mod, "GetLengthSid");
    PionCopySidFn fn_copy_sid =
        (PionCopySidFn)(uintptr_t)GetProcAddress(mod, "CopySid");
    if (!fn_open_tok || !fn_get_tok || !fn_sid_str || !fn_sddl || !fn_len_sid || !fn_copy_sid) {
        st->base_err = GetLastError();
        if (!st->base_err) st->base_err = ERROR_PROC_NOT_FOUND;
        FreeLibrary(mod);
        return TRUE;
    }
    HANDLE tok = NULL;
    if (!fn_open_tok(GetCurrentProcess(), TOKEN_QUERY, &tok)) {
        st->base_err = GetLastError();
        FreeLibrary(mod);
        return TRUE;
    }
    DWORD need = 0;
    (void)fn_get_tok(tok, TokenUser, NULL, 0, &need);
    DWORD ge = GetLastError();
    if (need == 0 || (ge != ERROR_INSUFFICIENT_BUFFER && ge != 0)) {
        st->base_err = ge ? ge : ERROR_ACCESS_DENIED;
        CloseHandle(tok);
        FreeLibrary(mod);
        return TRUE;
    }
    void *buf = malloc((size_t)need);
    if (!buf) {
        st->base_err = ERROR_NOT_ENOUGH_MEMORY;
        CloseHandle(tok);
        FreeLibrary(mod);
        return TRUE;
    }
    if (!fn_get_tok(tok, TokenUser, buf, need, &need)) {
        st->base_err = GetLastError();
        free(buf);
        CloseHandle(tok);
        FreeLibrary(mod);
        return TRUE;
    }
    TOKEN_USER *tu = (TOKEN_USER *)buf;
    DWORD ulen = fn_len_sid(tu->User.Sid);
    if (ulen == 0 || ulen > sizeof(st->user_sid) || !fn_copy_sid(sizeof(st->user_sid), st->user_sid, tu->User.Sid)) {
        st->base_err = ERROR_BUFFER_OVERFLOW;
        free(buf);
        CloseHandle(tok);
        FreeLibrary(mod);
        return TRUE;
    }
    LPWSTR sid_str = NULL;
    if (!fn_sid_str(tu->User.Sid, &sid_str) || !sid_str) {
        st->base_err = GetLastError();
        free(buf);
        CloseHandle(tok);
        FreeLibrary(mod);
        return TRUE;
    }
    free(buf);
    /* Also capture TokenOwner (for elevated tokens where new objects default to Administrators). */
    DWORD oneed = 0;
    (void)fn_get_tok(tok, TokenOwner, NULL, 0, &oneed);
    if (oneed > 0) {
        void *obuf = malloc((size_t)oneed);
        if (obuf && fn_get_tok(tok, TokenOwner, obuf, oneed, &oneed)) {
            TOKEN_OWNER *to = (TOKEN_OWNER *)obuf;
            DWORD olen = to->Owner ? fn_len_sid(to->Owner) : 0;
            if (olen > 0 && olen <= sizeof(st->owner_sid) && fn_copy_sid(sizeof(st->owner_sid), st->owner_sid, to->Owner)) {
                st->has_owner_sid = 1;
            }
        }
        free(obuf);
    }
    CloseHandle(tok);
    int ok_file = pion_win_sddl_build(st->file_sddl, sizeof(st->file_sddl) / sizeof(WCHAR), 0, sid_str);
    int ok_dir = pion_win_sddl_build(st->dir_sddl, sizeof(st->dir_sddl) / sizeof(WCHAR), 1, sid_str);
    LocalFree(sid_str);
    if (!ok_file || !ok_dir) {
        st->base_err = ERROR_BUFFER_OVERFLOW;
        FreeLibrary(mod);
        return TRUE;
    }
    st->advapi = mod;
    st->sid_to_str = fn_sid_str;
    st->str_to_sd = fn_sddl;
    st->base_ready = 1;
    return TRUE;
}

static inline PionWinSddlState *pion_win_sddl_base(DWORD *err_out) {
    PionWinSddlState *st = pion_win_sddl_state();
    InitOnceExecuteOnce(&st->base_once, pion_win_sddl_init_base, st, NULL);
    if (!st->base_ready || !st->str_to_sd) {
        if (err_out) *err_out = st->base_err ? st->base_err : ERROR_PROC_NOT_FOUND;
        return NULL;
    }
    return st;
}

/* Allocates a protected owner-only SECURITY_DESCRIPTOR (free with LocalFree). */
static inline int pion_win_sddl_alloc_sd(int is_dir, PSECURITY_DESCRIPTOR *sd_out, DWORD *err_out) {
    *sd_out = NULL;
    if (err_out) *err_out = 0;
    PionWinSddlState *st = pion_win_sddl_base(err_out);
    if (!st) return 0;
    PSECURITY_DESCRIPTOR sd = NULL;
    if (!st->str_to_sd(is_dir ? st->dir_sddl : st->file_sddl, SDDL_REVISION_1, &sd, NULL) || !sd) {
        DWORD se = GetLastError();
        if (err_out) *err_out = se ? se : ERROR_ACCESS_DENIED;
        return 0;
    }
    *sd_out = sd;
    return 1;
}

static inline BOOL CALLBACK pion_win_sddl_init_acl(PINIT_ONCE once, PVOID param, PVOID *ctx) {
    (void)once;
    (void)ctx;
    PionWinSddlState *st = (PionWinSddlState *)param;
    HMODULE mod = st->advapi;
    if (!mod) {
        st->acl_err = st->base_err ? st->base_err : ERROR_MOD_NOT_FOUND;
        return TRUE;
    }
    st->get_sec_info = (PionGetSecurityInfoFn)(uintptr_t)GetProcAddress(mod, "GetSecurityInfo");
    st->set_sec_info = (PionSetSecurityInfoFn)(uintptr_t)GetProcAddress(mod, "SetSecurityInfo");
    st->get_sd_ctrl = (PionGetSDControlFn)(uintptr_t)GetProcAddress(mod, "GetSecurityDescriptorControl");
    st->get_sd_dacl = (PionGetSDDaclFn)(uintptr_t)GetProcAddress(mod, "GetSecurityDescriptorDacl");
    st->get_acl_info = (PionGetAclInfoFn)(uintptr_t)GetProcAddress(mod, "GetAclInformation");
    st->get_ace = (PionGetAceFn)(uintptr_t)GetProcAddress(mod, "GetAce");
    st->is_valid_sid = (PionIsValidSidFn)(uintptr_t)GetProcAddress(mod, "IsValidSid");
    st->equal_sid = (PionEqualSidFn)(uintptr_t)GetProcAddress(mod, "EqualSid");
    PionCreateWellKnownSidFn fn_wk =
        (PionCreateWellKnownSidFn)(uintptr_t)GetProcAddress(mod, "CreateWellKnownSid");
    if (!st->get_sec_info || !st->set_sec_info || !st->get_sd_ctrl || !st->get_sd_dacl ||
        !st->get_acl_info || !st->get_ace || !st->is_valid_sid || !st->equal_sid || !fn_wk) {
        st->acl_err = GetLastError();
        if (!st->acl_err) st->acl_err = ERROR_PROC_NOT_FOUND;
        return TRUE;
    }
    DWORD sy_len = (DWORD)sizeof(st->sy_sid);
    if (!fn_wk(WinLocalSystemSid, NULL, st->sy_sid, &sy_len)) {
        st->acl_err = GetLastError();
        return TRUE;
    }
    st->acl_ready = 1;
    return TRUE;
}

static inline PionWinSddlState *pion_win_sddl_acl(DWORD *err_out) {
    PionWinSddlState *st = pion_win_sddl_base(err_out);
    if (!st) return NULL;
    InitOnceExecuteOnce(&st->acl_once, pion_win_sddl_init_acl, st, NULL);
    if (!st->acl_ready) {
        if (err_out) *err_out = st->acl_err ? st->acl_err : ERROR_PROC_NOT_FOUND;
        return NULL;
    }
    return st;
}

/* Replaces the DACL on an open file/directory handle (requiring
 * READ_CONTROL | WRITE_DAC) with the protected owner-only DACL.
 * When `allow_set_owner` is non-zero (handle has WRITE_OWNER) and the object
 * is owned by TokenOwner rather than TokenUser (e.g. BUILTIN\Administrators
 * from an elevated shell), normalizes its owner to TokenUser too. */
static inline int pion_win_sddl_apply_handle(HANDLE h, int is_dir, int allow_set_owner, DWORD *err_out) {
    if (err_out) *err_out = 0;
    PionWinSddlState *st = pion_win_sddl_acl(err_out);
    if (!st) return 0;
    PSECURITY_DESCRIPTOR sd = NULL;
    if (!pion_win_sddl_alloc_sd(is_dir, &sd, err_out)) return 0;
    BOOL present = FALSE, defaulted = FALSE;
    PACL dacl = NULL;
    int ok = 0;
    if (!st->get_sd_dacl(sd, &present, &dacl, &defaulted) || !present || !dacl) {
        if (err_out) *err_out = ERROR_INVALID_SECURITY_DESCR;
    } else {
        SECURITY_INFORMATION si = DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION;
        PSID new_owner = NULL;
        if (allow_set_owner) {
            PSID cur_owner = NULL;
            PSECURITY_DESCRIPTOR cur_sd = NULL;
            if (st->get_sec_info(h, SE_FILE_OBJECT, OWNER_SECURITY_INFORMATION,
                                 &cur_owner, NULL, NULL, NULL, &cur_sd) == ERROR_SUCCESS && cur_sd) {
                if (cur_owner && st->is_valid_sid(cur_owner) &&
                    !st->equal_sid(cur_owner, st->user_sid) &&
                    st->has_owner_sid && st->equal_sid(cur_owner, st->owner_sid)) {
                    si |= OWNER_SECURITY_INFORMATION;
                    new_owner = st->user_sid;
                }
                LocalFree(cur_sd);
            }
        }
        DWORD se = st->set_sec_info(h, SE_FILE_OBJECT, si, new_owner, NULL, dacl, NULL);
        if (se == ERROR_SUCCESS) {
            ok = 1;
        } else if (err_out) {
            *err_out = se;
        }
    }
    LocalFree(sd);
    return ok;
}

/* Verifies that an open file/directory handle (requiring READ_CONTROL) has a
 * protected non-NULL DACL granting access exclusively to TokenUser and
 * LocalSystem, and is owned by TokenUser (or TokenOwner when elevated).
 * Returns 1 when the security descriptor was read (*ok_out = 1 if private,
 * 0 if widened with `why` filled); returns 0 on OS/API failure (*err_out). */
static inline int pion_win_sddl_check_handle(HANDLE h, int *ok_out, char *why, size_t why_cap, DWORD *err_out) {
    *ok_out = 0;
    if (why && why_cap > 0) why[0] = '\0';
    if (err_out) *err_out = 0;
    PionWinSddlState *st = pion_win_sddl_acl(err_out);
    if (!st) return 0;
    PSID owner = NULL;
    PACL dacl = NULL;
    PSECURITY_DESCRIPTOR sd = NULL;
    DWORD se = st->get_sec_info(h, SE_FILE_OBJECT,
                                OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
                                &owner, NULL, &dacl, NULL, &sd);
    if (se != ERROR_SUCCESS || !sd) {
        if (err_out) *err_out = se ? se : ERROR_ACCESS_DENIED;
        return 0;
    }
    int ok = 0;
    const char *msg = NULL;
    char sid_utf8[128];
    sid_utf8[0] = '\0';
    SECURITY_DESCRIPTOR_CONTROL ctrl = 0;
    DWORD rev = 0;
    if (!st->get_sd_ctrl(sd, &ctrl, &rev)) {
        if (err_out) *err_out = GetLastError();
        LocalFree(sd);
        return 0;
    }
    if (!(ctrl & SE_DACL_PRESENT) || !dacl) {
        msg = "NULL or missing DACL grants access to everyone";
        goto done;
    }
    if (!(ctrl & SE_DACL_PROTECTED)) {
        msg = "DACL is not protected from parent inheritance";
        goto done;
    }
    if (!owner || !st->is_valid_sid(owner) ||
        (!st->equal_sid(owner, st->user_sid) && !(st->has_owner_sid && st->equal_sid(owner, st->owner_sid)))) {
        msg = "owner is not the current user";
        goto done;
    }
    ACL_SIZE_INFORMATION info;
    if (!st->get_acl_info(dacl, &info, (DWORD)sizeof(info), AclSizeInformation)) {
        if (err_out) *err_out = GetLastError();
        LocalFree(sd);
        return 0;
    }
    if (info.AceCount == 0) {
        msg = "DACL has no allow entries";
        goto done;
    }
    int user_allowed = 0;
    for (DWORD i = 0; i < info.AceCount; i++) {
        void *ace = NULL;
        if (!st->get_ace(dacl, i, &ace) || !ace) {
            msg = "failed to inspect DACL entry";
            goto done;
        }
        ACE_HEADER *hdr = (ACE_HEADER *)ace;
        if (hdr->AceType == ACCESS_DENIED_ACE_TYPE) {
            if (hdr->AceSize < sizeof(ACCESS_DENIED_ACE) ||
                !st->is_valid_sid((PSID)&((ACCESS_DENIED_ACE *)ace)->SidStart)) {
                msg = "malformed deny ACE in DACL";
                goto done;
            }
            continue;
        }
        if (hdr->AceType != ACCESS_ALLOWED_ACE_TYPE) {
            msg = "DACL contains unsupported ACE type";
            goto done;
        }
        if (hdr->AceSize < sizeof(ACCESS_ALLOWED_ACE)) {
            msg = "malformed allow ACE in DACL";
            goto done;
        }
        PSID sid = (PSID)&((ACCESS_ALLOWED_ACE *)ace)->SidStart;
        if (!st->is_valid_sid(sid)) {
            msg = "malformed SID in DACL";
            goto done;
        }
        if (st->equal_sid(sid, st->user_sid)) {
            if (!(hdr->AceFlags & INHERIT_ONLY_ACE)) user_allowed = 1;
            continue;
        }
        if (st->equal_sid(sid, st->sy_sid)) {
            continue;
        }
        LPWSTR ws = NULL;
        if (st->sid_to_str && st->sid_to_str(sid, &ws) && ws) {
            (void)WideCharToMultiByte(CP_UTF8, 0, ws, -1, sid_utf8, (int)sizeof(sid_utf8), NULL, NULL);
            LocalFree(ws);
        }
        msg = sid_utf8[0] ? "DACL grants access to another principal" : "DACL grants access to an unexpected SID";
        goto done;
    }
    if (!user_allowed) {
        msg = "DACL does not grant access to the current user";
        goto done;
    }
    ok = 1;
done:
    LocalFree(sd);
    *ok_out = ok;
    if (!ok && why && why_cap > 0) {
        if (sid_utf8[0]) {
            snprintf(why, why_cap, "%s (%s)", msg ? msg : "DACL is not owner-only", sid_utf8);
        } else {
            snprintf(why, why_cap, "%s", msg ? msg : "DACL is not owner-only");
        }
    }
    return 1;
}

#endif /* _WIN32 */
#endif /* PION_WIN_SDDL_H */
