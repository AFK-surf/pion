#include <stdint.h>
#include <stdio.h>
#include <string.h>

extern int64_t (*tab[])(int64_t, int64_t, char *);
char buf[8192];

static uint64_t mix64(uint64_t x) {
  x += UINT64_C(0x9e3779b97f4a7c15);
  x = (x ^ (x >> 30)) * UINT64_C(0xbf58476d1ce4e5b9);
  x = (x ^ (x >> 27)) * UINT64_C(0x94d049bb133111eb);
  return x ^ (x >> 31);
}

int main(void) {
  static const int64_t in[] = {
      0,
      1,
      -1,
      2,
      31,
      63,
      255,
      256,
      INT64_C(0x7fffffff),
      -INT64_C(0x80000000),
      INT64_C(0xffffffff),
      INT64_C(0x100000000),
      INT64_C(0x7fffffffffffffff),
      (int64_t)UINT64_C(0x8000000000000000),
      INT64_C(0x123456789abcdef),
      -77,
  };
  int n = (int)(sizeof in / sizeof *in);
  for (int k = 0; k < NF; k++) {
    uint64_t h1 = UINT64_C(0x243f6a8885a308d3);
    uint64_t h2 = UINT64_C(0x13198a2e03707344);
    uint64_t step = 0;
    for (int i = 0; i < n; i++) {
      for (int j = 0; j < 4; j++) {
        for (int q = 0; q < 8192; q++) {
          buf[q] = (char)(q * 37 + 11);
        }
        uint64_t r = (uint64_t)tab[k](in[i], in[(i * 5 + j * 3 + 1) % n], buf);
        step++;
        uint64_t step_k = mix64(step);
        uint64_t mr = mix64(r ^ step_k);
        h1 = mix64(h1 ^ mr);
        h2 = (h2 ^ mr) * UINT64_C(0x9e3779b97f4a7c15) + step_k;
        for (int q = 0; q < 4096; q += 8) {
          uint64_t m;
          memcpy(&m, buf + q, 8);
          uint64_t mm = mix64(m ^ (step_k + (uint64_t)q));
          h1 = (h1 ^ mm) * UINT64_C(0xd6e8feb86659fd93);
          h1 ^= h1 >> 32;
          h2 = (h2 + mm) * UINT64_C(0x9e3779b97f4a7c15);
          h2 ^= h2 >> 29;
        }
      }
    }
    h1 = mix64(h1);
    h2 = mix64(h2);
    printf("%d %016llx%016llx\n", k, (unsigned long long)h1, (unsigned long long)h2);
  }
  return 0;
}
