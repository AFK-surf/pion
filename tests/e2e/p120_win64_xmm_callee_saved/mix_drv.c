#include <stdio.h>
void p120_sink(void *a, void *b) { (void)a; (void)b; }
void p120_sink3(void *a, void *b, void *c) { (void)a; (void)b; (void)c; }
extern long long mix48_call(void);
extern long long mix48_leaf(void);
extern long long mix4816_call(void);
int main(void) {
  long long r1 = mix48_call();
  long long r2 = mix48_leaf();
  long long r3 = mix4816_call();
  if (r1 || r2 || r3) {
    fprintf(stderr, "BAD mix_alloc: r1=%lld r2=%lld r3=%lld\n", r1, r2, r3);
    return 1;
  }
  return 0;
}
