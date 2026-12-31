// Lumiose Online's Gym League: its trainers fight at the player's level. The files (76, tools/lumiose/league.py) are next to
// the running module, in league/romfs; the table of the trainers' teams there holds the levels for a team at level 22. At
// each start of the game a copy for the player's own team is written to league/team, which is served before league/romfs.
#include "lumiose_league.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#define TEAMS "world/ik_data/trainer/trdata/trdata_array.bin"
#define TEAMS_SIZE_MAX (16 << 20)
#define MADE_FOR 22  // the level the published table is made for

// Where each level byte is, how far above the player's best Pokémon it is, and 1 for the Pokémon that come with the
// trainer's strongest one: they stay a level below it at both ends of the range.
static const struct { unsigned at; signed char above, below_ace; } levels[] = {
    {14368, 7, 0}, {14456, 6, 1}, {14544, 6, 1}, {14632, 6, 1}, {14720, 6, 1}, {14808, 6, 1}, {14980, 5, 0},
    {15068, 4, 1}, {15156, 4, 1}, {15244, 4, 1}, {15332, 4, 1}, {15420, 4, 1}, {15660, 4, 0}, {15748, 3, 1},
    {15836, 3, 1}, {15924, 3, 1}, {16012, 3, 1}, {16252, 4, 0}, {16340, 3, 1}, {16428, 3, 1}, {16516, 3, 1},
    {16604, 3, 1}, {16908, 3, 0}, {16996, 2, 1}, {17084, 2, 1}, {17172, 2, 1}, {17476, 3, 0}, {17564, 2, 1},
    {17652, 2, 1}, {17740, 2, 1}, {18048, 2, 0}, {18136, 1, 1}, {18224, 1, 1}, {18312, 1, 1}, {18680, 2, 0},
    {18768, 1, 1}, {18856, 1, 1}, {19224, 1, 0}, {19312, 0, 1}, {19400, 0, 1},
};

static void make_dirs(char *path) {  // the folders above a file
    for (char *p = path + 1; *p; p++) {
        if (*p != '/') continue;
        *p = 0;
        mkdir(path, 0755);  // (an existing one is fine: writing the file says whether it worked)
        *p = '/';
    }
}

static bool write_teams(const char *from, char *to, int top_level) {
    FILE *f = fopen(from, "rb");
    if (!f) return false;
    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    rewind(f);
    unsigned char *data = size > 0 && size <= TEAMS_SIZE_MAX ? malloc((size_t)size) : NULL;
    bool ok = data && fread(data, 1, (size_t)size, f) == (size_t)size;
    fclose(f);
    for (size_t i = 0; ok && i < sizeof levels / sizeof *levels; i++) {
        int low = 10 - levels[i].below_ace, high = 100 - levels[i].below_ace, level = top_level + levels[i].above;
        ok = levels[i].at < (unsigned long)size && data[levels[i].at] == MADE_FOR + levels[i].above;  // (else: another table)
        if (ok) data[levels[i].at] = (unsigned char)(level < low ? low : level > high ? high : level);
    }
    if (ok) {
        make_dirs(to);
        f = fopen(to, "wb");
        ok = f && fwrite(data, 1, (size_t)size, f) == (size_t)size;
        if (f && fclose(f)) ok = false;
    }
    free(data);
    return ok;
}

bool lumiose_league_layers(const char *module, int top_level, char team[1100], char files[1100], const char **note) {
    *note = NULL;
    const char *slash = module ? strrchr(module, '/') : NULL;
    char from[1200], to[1200];
    struct stat sb;
    if (!slash) return false;
    int n = (int)(slash - module);
    if (snprintf(files, 1100, "%.*s/league/romfs", n, module) >= 1100 ||
        snprintf(team, 1100, "%.*s/league/team", n, module) >= 1100 || stat(files, &sb) || !S_ISDIR(sb.st_mode))
        return false;
    if (top_level < 1 || top_level > 100) {
        *note = "off until the save has a team";
        return false;
    }
    if (snprintf(from, sizeof from, "%s/%s", files, TEAMS) >= (int)sizeof from ||
        snprintf(to, sizeof to, "%s/%s", team, TEAMS) >= (int)sizeof to || !write_teams(from, to, top_level)) {
        *note = "off: the trainers' teams could not be made";
        return false;
    }
    return true;
}
