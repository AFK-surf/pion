/* The C side of c_bool.pion: true is any word whose low 8 bits are not 0, so 256 is false. */
int pion_from_c(int flag, int i);
int c_flag(int i) {
  static const int words[] = {0, 1, 2, 256, -1};
  return words[i];
}
int c_call(int i) { return pion_from_c(c_flag(i), i); }
void c_fill(unsigned char *p, int n) {
  static const unsigned char bytes[] = {0, 1, 2, 128, 255};
  for (int i = 0; i < n; i++) p[i] = bytes[i];
}
