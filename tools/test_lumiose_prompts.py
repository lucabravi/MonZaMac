"""The answers runtime/hle/lumiose_prompts.c gives the Lumiose module for its button prompts (no game or mod data)."""
import os
import shlex
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CODE = r'''
#include <assert.h>
#include "../runtime/hle/lumiose_prompts.c"
int16_t g_bind_key[BIND_KEY_COUNT];
static const char *style, *key_name; static int host;
const char *pl_prompt_pick(int *a, bool *b, int *f) { (void)a; (void)b; (void)f; return style; }
int bind_prompt_host(int slot) { (void)slot; return host; }
const char *bind_pad_label(int h, int f) { return h == 9 ? f == 1 ? "LB" : f == 2 ? "L1" : "L" : "Long label"; }
const char *bind_key_label(int sc) { (void)sc; return key_name; }
static void is(uint64_t slot, int shape, const char *label) {
    Cpu c = {0}; c.x[0] = slot; lumiose_button_prompt(&c);
    char s[8] = {0}; memcpy(s, &c.x[0], 7);
    assert((int)(c.x[0] >> 56) == shape && !strcmp(s, label));
}
int main(void) {
    style = NULL; is(BIND_A, 0, "");
    style = "xbox"; host = 9; is(BIND_L, SHAPE_BUTTON, "LB"); is(BIND_PAD_COUNT, 0, ""); is(~0ull, 0, "");
    host = 12; is(BIND_DOWN, SHAPE_BUTTON, "Down"); host = 7; is(BIND_LSTICK, SHAPE_BUTTON, "LS"); host = -1; is(BIND_A, 0, "");
    style = "playstation"; host = 1; is(BIND_A, SHAPE_CIRCLE, ""); host = 8; is(BIND_RSTICK, SHAPE_BUTTON, "R3");
    style = "nintendo"; host = 20; is(BIND_A, SHAPE_BUTTON, "Long la"); host = 6; is(BIND_PLUS, SHAPE_BUTTON, "+");
    style = "keyboard"; is(BIND_A, 0, "");
    g_bind_key[BIND_A] = 4; key_name = "Left Shift"; is(BIND_A, SHAPE_KEY, "LShift");
    key_name = "Left"; is(BIND_A, SHAPE_KEY, "Left"); key_name = "Keypad 5"; is(BIND_A, SHAPE_KEY, "Num 5");
    key_name = "\xc3\xa8"; is(BIND_A, 0, "");
    puts("PASS Lumiose button prompts");
}
'''
with tempfile.NamedTemporaryFile('w', suffix='.c', prefix='.test_prompts_', dir=ROOT / 'tools') as f, tempfile.TemporaryDirectory() as tmp:
    f.write(CODE); f.flush()
    exe = Path(tmp) / 'prompts'
    sdl = subprocess.run(['pkg-config', '--cflags', 'sdl3'], capture_output=True, text=True).stdout.split()
    subprocess.run([*shlex.split(os.environ.get('CC', 'clang')), '-std=gnu11', '-UNDEBUG', '-Iruntime', *sdl, f.name, '-o', str(exe)], cwd=ROOT, check=True)
    print(subprocess.run([str(exe)], capture_output=True, text=True, check=True).stdout, end='')
