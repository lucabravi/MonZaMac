// The file that tells the Lumiose module, and through it the server, which launcher revision this is.
#pragma once
#include <stddef.h>

// A line the module logged: it names its own version when it starts, before it opens the card.
void lumiose_launcher_note(const char *text, size_t len);
// Writes lumiose/launcher.json in the module's folder on the card, or removes it when the module's version has no revision.
void lumiose_launcher_write(const char *sdcard);
