// run argv with crash exceptions answered at once, so no crash report is written
#include <mach/mach.h>
#include <pthread.h>
#include <stdio.h>
#include <sys/wait.h>
#include <unistd.h>
#include <string.h>
static mach_port_t p;
static void *srv(void *x) {
  for (;;) {
    union { mach_msg_header_t h; char b[8192]; } m;
    memset(&m.h, 0, sizeof m.h);
    if (mach_msg(&m.h, MACH_RCV_MSG, 0, sizeof m, p, 0, 0)) continue;
    struct { mach_msg_header_t h; NDR_record_t n; kern_return_t r; } a;
    memset(&a, 0, sizeof a);
    a.h.msgh_bits = MACH_MSGH_BITS(MACH_MSGH_BITS_REMOTE(m.h.msgh_bits), 0);
    a.h.msgh_remote_port = m.h.msgh_remote_port; a.h.msgh_size = sizeof a; a.h.msgh_id = m.h.msgh_id + 100;
    a.n = NDR_record; a.r = KERN_SUCCESS;
    mach_msg(&a.h, MACH_SEND_MSG, sizeof a, 0, 0, 0, 0);
    m.h.msgh_remote_port = 0; mach_msg_destroy(&m.h);
  }
  return x;
}
int main(int c, char **v) {
  mach_port_allocate(mach_task_self(), MACH_PORT_RIGHT_RECEIVE, &p);
  mach_port_insert_right(mach_task_self(), p, p, MACH_MSG_TYPE_MAKE_SEND);
  if (task_set_exception_ports(mach_task_self(), EXC_MASK_CRASH | EXC_MASK_CORPSE_NOTIFY, p, EXCEPTION_DEFAULT | MACH_EXCEPTION_CODES, THREAD_STATE_NONE)) return 96;
  pthread_t t; pthread_create(&t, 0, srv, 0);
  pid_t k = fork(); if (!k) { execvp(v[1], v + 1); _exit(97); }
  int s; while (waitpid(k, &s, 0) < 0); return WIFEXITED(s) ? WEXITSTATUS(s) : 128 + WTERMSIG(s);
}
