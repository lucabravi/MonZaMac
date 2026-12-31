// The folders Metal keeps for MTLBinaryArchive, and clearing the shader files under cache/.
//
// Filling an archive makes a gpuarchiver-XXXXXX folder, a copy of everything in it, in the app's system cache, and Metal
// never deletes it: not when the archive is released, not at exit. The renderer makes a new archive at every save (see
// pipeline_archive_save), so they grew without limit (issue 326: over 100 GB). MonZaMac deletes them itself.
#pragma once
#include <stdbool.h>
#import <Foundation/Foundation.h>
#ifdef __cplusplus
extern "C" {
#endif
// Where this app's folders are; nil without a bundle identifier (a bare build), where every such program shares one place.
NSString *archive_dirs_root(void);
NSSet<NSString *> *archive_dirs_list(NSString *root);
// Deletes one folder by its name; anything that isn't an archive folder is refused.
void archive_dirs_remove(NSString *root, NSString *name);
// Deletes, in the background, the folders of earlier runs: those made before this process started, and only while no other
// MonZaMac runs (each keeps a shared lock from here to its exit). Returns how many it found.
unsigned archive_dirs_purge(NSString *root, dispatch_group_t done);
// Deletes the pipeline archive, the kept shader text and the learned recipes under <dir>. All are made again while playing.
// Only before a game started in this process: a running one has them open.
bool shader_cache_clear(const char *dir);
#ifdef __cplusplus
}
#endif
