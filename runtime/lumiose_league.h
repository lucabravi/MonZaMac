// The Gym League files of the online version that is running (made by tools/lumiose/league.py).
#pragma once
#include <stdbool.h>
#include <stddef.h>

// The folders to serve over the game's files, first one first: the trainers' teams at this player's level, then the files
// themselves. module: the running subsdk9; top_level: the highest level in the player's team (0: no team yet).
// false: this version has none, or they can't be used (why: *note, for the log).
bool lumiose_league_layers(const char *module, int top_level, char team[1100], char files[1100], const char **note);
