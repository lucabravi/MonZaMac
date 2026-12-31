// Asset-free test of the launcher revision given to the Lumiose module.
#include <assert.h>
#include <stdlib.h>
#include "../runtime/lumiose_launcher.c"

static char card[] = "/tmp/monzamac-launcher-XXXXXX";

static int revision(const char *line) {
    char path[200];
    int rev = 0;
    atomic_store(&module_version, 0);
    lumiose_launcher_note(line, strlen(line));
    lumiose_launcher_write(card);
    snprintf(path, sizeof path, "%s/lumiose/launcher.json", card);
    FILE *f = fopen(path, "rb");
    if (!f) return 0;
    assert(fscanf(f, "{\"rev\": %d, \"seq\": 0,", &rev) == 1);
    fclose(f);
    return rev;
}

int main(void) {
    assert(mkdtemp(card));
    assert(revision("[update] this build is 1.5.9 build 23 (platform 3, channel 0)\n") == 2);
    assert(revision("[update] this build is 1.5.9 build 16 (platform 2, channel 0)\n") == 0);  // the file from before is gone
    assert(revision("[update] this build is 1.5.10 build 1 (platform 3, channel 0)\n") == 2);
    assert(revision("[update] this build is 1.5.9 build 23") == 2);
    assert(revision("[update] this build is unknown\n") == 0);
    assert(revision("[update] offer 1.6.0 build 1: signature ok\n") == 0);
    char path[200];
    snprintf(path, sizeof path, "%s/lumiose", card);
    assert(!rmdir(path) && !rmdir(card));  // no temporary file left
    puts("PASS Lumiose launcher revision");
}
