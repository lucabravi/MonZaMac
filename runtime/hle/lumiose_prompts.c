// The Lumiose module (from 1.5.9 build 23) asks what to draw for a Switch button in its own windows: the key or controller
// button the player has bound to it. Without an answer it draws the Switch's own letter.
#include <SDL3/SDL.h>
#include <stdio.h>
#include <string.h>
#include "../hle.h"
#include "../input_bind.h"

// What the module draws around the label. The PlayStation face buttons are drawn as shapes, with no label.
enum { SHAPE_BUTTON = 1, SHAPE_KEY, SHAPE_CROSS, SHAPE_CIRCLE, SHAPE_SQUARE, SHAPE_TRIANGLE };

// The answer's layout: the shape in the top byte, up to 7 ASCII characters below it, the first one lowest.
static uint64_t pack(int shape, const char *label) {
    uint64_t v = (uint64_t)shape << 56;
    for (int i = 0; i < 7 && label[i]; i++) {
        if (label[i] < 0x20 || label[i] > 0x7e) return 0;
        v |= (uint64_t)label[i] << (8 * i);
    }
    return v;
}

static uint64_t pad_prompt(int host, int family) {
    static const char *const ways[] = {"Up", "Down", "Left", "Right"};
    if (host < 0 || host >= PADB_HOST_COUNT) return 0;
    if (family == 2 && host < 4) return pack(SHAPE_CROSS + host, "");  // (SDL's order: south, east, west, north)
    if (host == 7 || host == 8) return pack(SHAPE_BUTTON, family == 2 ? host == 7 ? "L3" : "R3" : host == 7 ? "LS" : "RS");
    if (family == 0 && (host == 4 || host == 6)) return pack(SHAPE_BUTTON, host == 6 ? "+" : "-");
    if (host >= 11 && host <= 14) return pack(SHAPE_BUTTON, ways[host - 11]);
    return pack(SHAPE_BUTTON, bind_pad_label(host, family));
}

static uint64_t key_prompt(int scancode) {
    if (scancode <= 0) return 0;
    const char *name = bind_key_label(scancode);
    char s[64];
    // (7 characters: "Left Shift" is "LShift", "Keypad 5" is "Num 5")
    if (!strncmp(name, "Left ", 5)) snprintf(s, sizeof s, "L%s", name + 5);
    else if (!strncmp(name, "Right ", 6)) snprintf(s, sizeof s, "R%s", name + 6);
    else if (!strncmp(name, "Keypad ", 7)) snprintf(s, sizeof s, "Num %s", name + 7);
    else snprintf(s, sizeof s, "%s", name);
    return pack(SHAPE_KEY, s);
}

HLE_FUNC("vmp_recomp_button_prompt", lumiose_button_prompt) {
    extern const char *pl_prompt_pick(int *setting, bool *pad, int *family);  // runtime/hle/pl.c
    uint64_t slot = c->x[0];
    c->x[0] = 0;  // (the module's own letter)
    if (slot >= BIND_PAD_COUNT) return;
    const char *style = pl_prompt_pick(NULL, NULL, NULL);
    if (!style) return;
    if (!strcmp(style, "keyboard")) c->x[0] = key_prompt(g_bind_key[slot]);
    else c->x[0] = pad_prompt(bind_prompt_host((int)slot), !strcmp(style, "xbox") ? 1 : !strcmp(style, "playstation") ? 2 : 0);
}
