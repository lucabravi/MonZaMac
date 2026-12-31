// The server compares the launcher's revision with the one it wants: below it, the player gets a "Launcher update" notice
// at every login. The number belongs to the launcher, not to the module it runs, and is raised by hand: when the server
// asks for the next one the notice comes back, and says that MonZaMac has to be checked against that release first.
#include "lumiose_launcher.h"
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>

#define LAUNCHER_REVISION 2

void lumiose_launcher_write(const char *sdcard) {
    char dir[1200], path[1300], tmp[1300];
    snprintf(dir, sizeof dir, "%s/lumiose", sdcard);
    snprintf(path, sizeof path, "%s/launcher.json", dir);
    snprintf(tmp, sizeof tmp, "%s/launcher.json.tmp", dir);
    mkdir(dir, 0755);
    FILE *f = fopen(tmp, "wb");
    if (!f) return;
    fprintf(f, "{\"rev\": %d, \"seq\": 0, \"version\": \"MonZaMac\", \"version_code\": 0}\n", LAUNCHER_REVISION);
    if (fclose(f) || rename(tmp, path)) unlink(tmp);
}
