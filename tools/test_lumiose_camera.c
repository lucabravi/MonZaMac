// Asset-free test of the camera search made for the Lumiose module.
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include "../runtime/hle/lumiose_camera.c"

volatile int g_rt_unwind;

static void put(uint8_t *p) {
    static const uint32_t w[9] = {0, 0x3DCCCCCD, 0x45BB8000, 0x3F000000, 0x3FE38E39, 0xC4700000, 0x44700000, 0xC4070000, 0x44070000};
    memcpy(p, w, sizeof w);
}

int main(void) {
    size_t page = (size_t)sysconf(_SC_PAGESIZE), size = 64u << 20;
    uint8_t *m = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(m != MAP_FAILED);
    uint64_t lo = (uint64_t)(uintptr_t)m, hi = lo + size;
    assert(!lumiose_camera_search(lo, hi));
    // every position in a group of four, a page's last 16 bytes, both sides of a chunk, and the last place that fits
    size_t at[] = {0, 16, 32, 48, page - 16, CHUNK - 16, CHUNK, 3 * CHUNK + 5 * page + 0x230, size - CAMERA_SIZE};
    int n = sizeof at / sizeof *at;
    for (int i = 0; i < n; i++) {
        memset(m, 0, page);
        put(m + at[i]);
        assert(lumiose_camera_search(lo, hi) == lo + at[i]);
        assert(lumiose_camera_search(lo + at[i], hi) == lo + at[i]);
        assert(!lumiose_camera_search(lo + at[i] + 16, hi));
        assert(!lumiose_camera_search(lo, lo + at[i] + CAMERA_SIZE - 16));
        memset(m + at[i], 0, 0x40);
    }
    put(m + 0x100); put(m + 0x140);  // two close together, both found in order
    assert(lumiose_camera_search(lo, hi) == lo + 0x100 && lumiose_camera_search(lo + 0x110, hi) == lo + 0x140);
    m[0x100 + 8] ^= 1;               // another far plane: not a camera
    assert(lumiose_camera_search(lo, hi) == lo + 0x140);
    assert(!lumiose_camera_search(lo + 8, hi) && !lumiose_camera_search(hi, lo) && !lumiose_camera_search(lo, lo));
    g_rt_unwind = 1;
    assert(!lumiose_camera_search(lo, hi));
    puts("PASS Lumiose camera search");
}
