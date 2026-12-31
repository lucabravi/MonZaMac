#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#include "archive_dirs.h"
#include "../rt.h"

static struct timespec g_started;
__attribute__((constructor)) static void note_start(void) { clock_gettime(CLOCK_REALTIME, &g_started); }

static bool is_archive_dir(NSString *name) {
    return [name hasPrefix:@"gpuarchiver-"] && ![name containsString:@"/"];
}

NSString *archive_dirs_root(void) {
    NSString *app = NSBundle.mainBundle.bundleIdentifier;
    char base[1024];
    size_t n = confstr(_CS_DARWIN_USER_CACHE_DIR, base, sizeof base);
    if (!app.length || !n || n > sizeof base) return nil;
    return [[@(base) stringByAppendingPathComponent:app] stringByAppendingPathComponent:@"com.apple.gpuarchiver"];
}

NSSet<NSString *> *archive_dirs_list(NSString *root) {
    NSMutableSet *out = [NSMutableSet new];
    if (root) for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:root error:nil])
        if (is_archive_dir(name)) [out addObject:name];
    return out;
}

void archive_dirs_remove(NSString *root, NSString *name) {
    if (root && name && is_archive_dir(name)) [NSFileManager.defaultManager removeItemAtPath:[root stringByAppendingPathComponent:name] error:nil];
}

unsigned archive_dirs_purge(NSString *root, dispatch_group_t done) {
    if (!root) return 0;
    [NSFileManager.defaultManager createDirectoryAtPath:root withIntermediateDirectories:YES attributes:nil error:nil];
    int fd = open([root stringByAppendingPathComponent:@"monzamac.lock"].fileSystemRepresentation, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) return 0;
    bool alone = flock(fd, LOCK_EX | LOCK_NB) == 0;
    NSMutableArray *old = [NSMutableArray new];
    if (alone) for (NSString *name in archive_dirs_list(root)) {
        struct stat s;
        if (lstat([root stringByAppendingPathComponent:name].fileSystemRepresentation, &s) == 0 && S_ISDIR(s.st_mode) &&
            (s.st_birthtimespec.tv_sec < g_started.tv_sec || (s.st_birthtimespec.tv_sec == g_started.tv_sec &&
             s.st_birthtimespec.tv_nsec < g_started.tv_nsec))) [old addObject:name];
    }
    // Shared from here on, and never closed: another MonZaMac starting now must not take this one's folders for old ones.
    flock(fd, LOCK_SH | LOCK_NB);
    if (!old.count) return 0;
    if (done) dispatch_group_enter(done);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ @autoreleasepool {
        for (NSString *name in old) archive_dirs_remove(root, name);
        LOG("[shader] deleted %u pipeline archive folders Metal left behind\n", (unsigned)old.count);
        if (done) dispatch_group_leave(done);
    }});
    return (unsigned)old.count;
}

static bool remove_file(const char *dir, const char *name) {
    char path[1200];
    snprintf(path, sizeof path, "%s/%s", dir, name);
    return unlink(path) == 0 || errno == ENOENT;
}

bool shader_cache_clear(const char *dir) {
    static const char *const files[] = {"pipelines.bin", "pipelines.bin.tmp", "pipelines.saving", "pipelines.crashed", "shader-recipes/recipes.jsonl"};
    bool ok = true;
    for (size_t i = 0; i < sizeof files / sizeof *files; i++) ok &= remove_file(dir, files[i]);
    char shaders[1100];
    snprintf(shaders, sizeof shaders, "%s/shaders", dir);
    DIR *d = opendir(shaders);
    if (!d) return ok && errno == ENOENT;
    struct dirent *e;
    while ((e = readdir(d))) {
        size_t n = strlen(e->d_name);
        if (n > 6 && !strcmp(e->d_name + n - 6, ".metal")) ok &= remove_file(shaders, e->d_name);
    }
    closedir(d);
    return ok;
}
