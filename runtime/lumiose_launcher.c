// Each version of Lumiose Online belongs with a launcher revision, a number the server compares with the one it wants: below
// it, the player gets a "Launcher update" notice at every login. MonZaMac gives the revision that belongs with the module
// that is really running, never a higher one: when the server asks for the next, the notice comes back, and says that
// MonZaMac has to be checked against it before a line is added here.
#include "lumiose_launcher.h"
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define MOD(major, minor, patch, build) ((uint32_t)(major) << 24 | (minor) << 16 | (patch) << 8 | (build))
static const struct { uint32_t from; int revision; } revisions[] = {
    {MOD(1, 5, 9, 23), 2},  // (newest first)
};

static _Atomic uint32_t module_version;  // 0: not known

void lumiose_launcher_note(const char *text, size_t len) {
    static const char key[] = "[update] this build is ";
    const char *hit = len < 200 ? memmem(text, len, key, sizeof key - 1) : NULL;
    if (!hit) return;
    char line[64];
    unsigned v[4];
    snprintf(line, sizeof line, "%.*s", (int)(text + len - hit - (sizeof key - 1)), hit + sizeof key - 1);
    if (sscanf(line, "%3u.%3u.%3u build %3u", &v[0], &v[1], &v[2], &v[3]) == 4 && v[0] < 256 && v[1] < 256 && v[2] < 256 && v[3] < 256)
        atomic_store(&module_version, MOD(v[0], v[1], v[2], v[3]));
}

void lumiose_launcher_write(const char *sdcard) {
    char dir[1200], path[1300], tmp[1300];
    snprintf(dir, sizeof dir, "%s/lumiose", sdcard);
    snprintf(path, sizeof path, "%s/launcher.json", dir);
    snprintf(tmp, sizeof tmp, "%s/launcher.json.tmp", dir);
    int revision = 0;
    uint32_t version = atomic_load(&module_version);
    for (size_t i = 0; i < sizeof revisions / sizeof *revisions && !revision; i++)
        if (version >= revisions[i].from) revision = revisions[i].revision;
    if (!revision) { unlink(path); return; }  // (a card used before with a newer module)
    mkdir(dir, 0755);
    FILE *f = fopen(tmp, "wb");
    if (!f) return;
    fprintf(f, "{\"rev\": %d, \"seq\": 0, \"version\": \"MonZaMac\", \"version_code\": 0}\n", revision);
    if (fclose(f) || rename(tmp, path)) unlink(tmp);
}
