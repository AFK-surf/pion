// Reference decoder for packages/webp: libwebp's WebPDecodeRGBA on the same file,
// the same number of times, writing the last decoded RGBA8888 to stdout.
#include <stdio.h>
#include <stdlib.h>
#include <webp/decode.h>

int main(int argc, char **argv) {
  if (argc < 3) { fprintf(stderr, "usage: libwebp_decode_bench <webp_file> <iters>\n"); return 2; }
  FILE *f = fopen(argv[1], "rb");
  if (!f) { perror(argv[1]); return 1; }
  fseek(f, 0, SEEK_END); long n = ftell(f); fseek(f, 0, SEEK_SET);
  uint8_t *data = malloc((size_t)n);
  if (!data || fread(data, 1, (size_t)n, f) != (size_t)n) return 1;
  fclose(f);
  int iters = atoi(argv[2]);
  int w = 0, h = 0;
  uint8_t *last = NULL;
  for (int i = 0; i < iters; i++) {
    if (last) WebPFree(last);
    last = WebPDecodeRGBA(data, (size_t)n, &w, &h);
    if (!last) { fprintf(stderr, "decode failed\n"); return 1; }
  }
  fwrite(last, 1, (size_t)w * (size_t)h * 4, stdout);
  return 0;
}
