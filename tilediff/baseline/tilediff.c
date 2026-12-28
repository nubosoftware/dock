/* Same algorithm as ../main.blood, in C, for comparison. */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#define TILE 64
typedef uint32_t v8 __attribute__((vector_size(32)));
static inline int tile_differs(const uint8_t *c, const uint8_t *p, size_t stride, size_t x0, size_t y0, size_t tw, size_t th) {
    size_t bytes = tw * 4;
    for (size_t y = 0; y < th; y++) {
        size_t row = (y0 + y) * stride + x0 * 4, i = 0;
        for (; i + 32 <= bytes; i += 32) {
            v8 a, b; memcpy(&a, c + row + i, 32); memcpy(&b, p + row + i, 32);
            v8 d = a ^ b; if (__builtin_reduce_or(d)) return 1;
        }
        for (; i < bytes; i++) if (c[row + i] != p[row + i]) return 1;
    }
    return 0;
}
__attribute__((noinline)) static size_t diff(const uint8_t *c, const uint8_t *p, size_t w, size_t h, uint8_t *dirty) {
    size_t cols = (w + TILE - 1) / TILE, rows = (h + TILE - 1) / TILE, n = 0;
    for (size_t ty = 0; ty < rows; ty++) for (size_t tx = 0; tx < cols; tx++) {
        size_t x0 = tx * TILE, y0 = ty * TILE;
        int hit = tile_differs(c, p, w * 4, x0, y0, w - x0 < TILE ? w - x0 : TILE, h - y0 < TILE ? h - y0 : TILE);
        dirty[ty * cols + tx] = hit; n += hit;
    }
    return n;
}
static uint64_t now(void) { return clock_gettime_nsec_np(CLOCK_UPTIME_RAW); }
static uint64_t bench(int changed) {
    size_t w = 1920, h = 1080, len = w * h * 4; uint8_t dirty[510];
    uint8_t *p = malloc(len), *c = malloc(len); memset(p, 37, len); memset(c, 37, len);
    if (changed) for (size_t t = 0; t < 20; t++) c[(t * 50 * w + t * 90) * 4] = 99;
    volatile size_t total = 0; uint64_t s = now();
    for (int f = 0; f < 3000; f++) { c[0] = f & 1; total += diff(c, p, w, h, dirty); }
    uint64_t ns = now() - s; free(p); free(c); return ns / 3000;
}
int main(void) {
    for (int r = 0; r < 5; r++) { uint64_t a = bench(0), b = bench(1);
        printf("round %d: 1080p mostly-idle %llu us/frame, 20 changes %llu us/frame\n", r, a / 1000, b / 1000); }
}
