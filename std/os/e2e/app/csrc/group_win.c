/* std/os e2e (Windows): the cases that raise a console Ctrl+Break "for their
 * own process group" do it only on a console that is private to them.
 *
 * GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, 0) reaches every process
 * attached to the caller's console. std/proc gives piped children a console
 * of their own (CREATE_NO_WINDOW); a sender still sharing its launcher's
 * console would break the test driver and the shell running run_e2e.sh. A
 * process cannot make a console private after the fact, so the check is: the
 * parent is not attached to this console. `pion_os_e2e_signal_group`
 * re-checks right before sending and refuses (-2) otherwise. kernel32 only. */
#ifdef _WIN32

#ifndef WIN32_LEAN_AND_MEAN
#define WIN32_LEAN_AND_MEAN
#endif
#include <windows.h>
#include <tlhelp32.h>

#include <stdint.h>
#include <stdio.h>

static DWORD parent_pid(void) {
    DWORD me = GetCurrentProcessId(), pp = 0;
    HANDLE snap = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snap == INVALID_HANDLE_VALUE) return 0;
    PROCESSENTRY32W pe;
    pe.dwSize = sizeof(pe);
    if (Process32FirstW(snap, &pe)) {
        do {
            if (pe.th32ProcessID == me) {
                pp = pe.th32ParentProcessID;
                break;
            }
        } while (Process32NextW(snap, &pe));
    }
    CloseHandle(snap);
    return pp;
}

/* Number of processes attached to this console (0 = none / error). */
static DWORD console_procs(DWORD *list, DWORD cap) {
    DWORD n = GetConsoleProcessList(list, cap);
    return n > cap ? 0 : n;
}

/* Nothing to create on Windows: the console comes from the spawner. */
int32_t pion_os_e2e_lead_group(void) {
    return 0;
}

/* 1 = attached to a console the parent is not attached to. */
int32_t pion_os_e2e_group_private(void) {
    DWORD list[64];
    DWORD n = console_procs(list, 64);
    if (n == 0) return 0;
    DWORD pp = parent_pid();
    if (pp == 0) return 0;
    for (DWORD i = 0; i < n; i++) {
        if (list[i] == pp) return 0;
    }
    return 1;
}

/* 0 pid, 1 processes on this console, 2 parent pid, 3 1 if the parent is on
 * this console (else 0). */
int32_t pion_os_e2e_group_info(int32_t which) {
    DWORD list[64];
    DWORD n;
    switch (which) {
    case 0: return (int32_t)GetCurrentProcessId();
    case 1: return (int32_t)console_procs(list, 64);
    case 2: return (int32_t)parent_pid();
    case 3: {
        n = console_procs(list, 64);
        DWORD pp = parent_pid();
        for (DWORD i = 0; i < n; i++) {
            if (list[i] == pp) return 1;
        }
        return 0;
    }
    default: return -1;
    }
}

int32_t pion_os_e2e_signal_group(int32_t sig) {
    (void)sig;
    if (!pion_os_e2e_group_private()) return -2;
    return GenerateConsoleCtrlEvent(CTRL_BREAK_EVENT, 0) ? 0 : -1;
}

/* Runs `<this program> no-stdin <how>` with no console and no standard handles,
 * as a program started by a service or a GUI is; its exit code, or -1. */
int32_t pion_os_e2e_run_bare(const char *how) {
    WCHAR exe[1024], cmd[1200];
    DWORD len = GetModuleFileNameW(NULL, exe, 1024), code = 0;
    if (len == 0 || len >= 1024) return -1;
    swprintf(cmd, 1200, L"\"%ls\" no-stdin %hs", exe, how);
    STARTUPINFOW si = {.cb = sizeof(si), .dwFlags = STARTF_USESTDHANDLES};
    PROCESS_INFORMATION pi;
    if (!CreateProcessW(exe, cmd, NULL, NULL, FALSE, DETACHED_PROCESS, NULL, NULL, &si, &pi)) return -1;
    DWORD got = WaitForSingleObject(pi.hProcess, 20000);
    if (got != WAIT_OBJECT_0) TerminateProcess(pi.hProcess, 1);
    if (got != WAIT_OBJECT_0 || !GetExitCodeProcess(pi.hProcess, &code)) code = (DWORD)-1;
    CloseHandle(pi.hThread);
    CloseHandle(pi.hProcess);
    return (int32_t)code;
}

void pion_os_e2e_close_stdin(void) { fclose(stdin); }

#endif
