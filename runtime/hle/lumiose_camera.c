// The Lumiose module (from 1.5.9 build 23) looks for the game's camera in memory to place the names above the players.
// It asks the runtime for the next place that can be one: a word-by-word search in translated code takes too long.
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include "../hle.h"

extern volatile int g_rt_unwind;  // runtime/kernel.c: a reboot waits for the threads

#define CAMERA_SIZE 0xC0u  // the block the module reads from the address it gets
#define CHUNK 0x400000u    // memory checked at a time: the search stops here for a reboot

// The start of a camera block: near plane 0.1 and far plane 6000 behind a zero, then the picture's edges (-960, 960, -540, 540).
static bool is_camera(const uint8_t *p) {
    static const uint32_t edges[4] = {0xC4700000u, 0x44700000u, 0xC4070000u, 0x44070000u};
    uint32_t far_plane;
    memcpy(&far_plane, p + 8, 4);
    return far_plane == 0x45BB8000u && !memcmp(p + 0x14, edges, sizeof edges);
}

static uint64_t find_in(uint64_t a, uint64_t end, uint64_t last) {
    const uint64_t head = 0x3DCCCCCD00000000ull;
    for (; a < end && a <= last; a += 16) {
        const volatile uint64_t *w = (const volatile uint64_t *)(uintptr_t)a;
        if (end - a >= 64 && w[0] != head && w[2] != head && w[4] != head && w[6] != head) {  // (four places at a time)
            a += 48;
            continue;
        }
        if (*w == head && is_camera((const uint8_t *)(uintptr_t)a)) return a;
    }
    return 0;
}

// The first possible camera at or after start that fits before end, or 0. Pages never touched hold only zeros: they are
// skipped, because reading them would make the system allocate them.
uint64_t lumiose_camera_search(uint64_t start, uint64_t end) {
    static uint64_t page;
    if (!page) page = (uint64_t)sysconf(_SC_PAGESIZE);
    if ((start & 15) || end < start || end - start < CAMERA_SIZE) return 0;
    uint64_t last = end - CAMERA_SIZE;
    for (uint64_t a = start; a <= last && !g_rt_unwind;) {
        uint64_t base = a & ~(page - 1), stop = base + CHUNK < end ? base + CHUNK : end;
        unsigned char used[CHUNK / 4096];
        bool known = mincore((void *)(uintptr_t)base, stop - base, (void *)used) == 0;
        for (uint64_t p = base; p < stop; p += page) {
            if (known && !used[(p - base) / page]) continue;
            uint64_t found = find_in(p > a ? p : a, p + page < stop ? p + page : stop, last);
            if (found) return found;
        }
        a = stop;
    }
    return 0;
}

HLE_FUNC("vmp_recomp_camera_find", lumiose_camera_find) { c->x[0] = lumiose_camera_search(c->x[0], c->x[1]); }
