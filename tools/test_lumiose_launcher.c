// Asset-free test of the launcher revision given to the Lumiose module.
#include <assert.h>
#include <stdlib.h>
#include <string.h>
#include "../runtime/lumiose_launcher.c"

int main(void) {
    char card[] = "/tmp/monzamac-launcher-XXXXXX", dir[200], path[200], text[200] = "";
    assert(mkdtemp(card));
    snprintf(dir, sizeof dir, "%s/lumiose", card);
    snprintf(path, sizeof path, "%s/launcher.json", dir);
    for (int i = 0; i < 2; i++) {  // a new card, then one that has the file (here cut short)
        lumiose_launcher_write(card);
        FILE *f = fopen(path, "rb");
        assert(f && fgets(text, sizeof text, f) && !fclose(f));
        assert(!strcmp(text, "{\"rev\": 2, \"seq\": 0, \"version\": \"MonZaMac\", \"version_code\": 0}\n"));
        assert(!truncate(path, 3));
    }
    assert(!unlink(path) && !rmdir(dir) && !rmdir(card));  // no temporary file left
    puts("PASS Lumiose launcher revision");
}
