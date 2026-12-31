// Start screen, shown before the game boots (user 2026-10-08, styled after Dusklight's launcher): PLAY, SETTINGS, QUIT, game-files status at the lower left. Nothing of the game ships with
// MonZaMac: on first launch the user picks the folder with their own game files (Pokémon Legends: Z-A v2.0.2), we check the main
// module's build id, copy the files and build the game's data image; PLAY stays disabled until that worked. The background is a frame of the game's own title movie (from the user's files) once extracted.
//
// Skipped with --play, LARECOMP_NO_LAUNCHER=1, or any scripted test run (LARECOMP_INPUT): tests boot straight in.
// The in-game menu's "Title screen" comes back here without leaving the process (runtime/main.c reboots the game).
#ifdef __APPLE__
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#endif
#include <SDL3/SDL.h>
#include <ctype.h>
#include <dirent.h>
#include <ftw.h>
#include <sys/stat.h>
#include <pthread.h>
#include <string>
#include <sys/stat.h>
#include <sys/statvfs.h>
#include <unistd.h>
#include <map>
#include <vector>
#include <algorithm>
#include <atomic>

#include "i18n.h"
#include "imgui.h"
#include "imgui_internal.h"  // (SetKeyOwner)
#include "option_rows.h"
#include "osk.h"
#ifdef __APPLE__
#include "imgui_impl_metal.h"
#else
#include "imgui_impl_vulkan.h"
#endif
#include "imgui_impl_sdl3.h"

extern "C" {
#include <libavcodec/avcodec.h>
#include <libavformat/avformat.h>
#include <libswscale/swscale.h>
#include "platform.h"
#include "paths.h"
#include "gamebuild.h"
#include "gamecheck.h"
#ifdef LUMIOSE_ONLINE
#include "online_prep.h"
#include "online_view.h"
#endif
#include "gameimport.h"
#include "gamelib.h"
extern "C" void input_mouse_release(SDL_Window *w);  // runtime/hle/input.c
#include "romfs_build.h"
#include "settings.h"
#include "save_info.h"
#include "saves.h"
#include "input_bind.h"
#include "archive_dirs.h"
#include "precompile_stamp.h"
void controls_bindings_draw(float scale);  // ui/controls_ui.mm
void ui_window_init(void);
SDL_Window *ui_window(void);
void menu_language_rows(void);  // runtime/ui/menu.mm
extern "C" bool menu_is_fullscreen_key(const SDL_Event *e);  // runtime/ui/menu.mm
#ifdef __APPLE__
void *ui_metal_layer(void);
void *ui_metal_device(void);
#else
// runtime/nvn/vulkan: window frames and ImGui plumbing
bool vk_frame_begin(const float clear[4]);
void vk_frame_end(const char *shot_path);
void *vk_frame_cmd(void);
bool vk_imgui_backend_init(void);
void vk_imgui_backend_shutdown(void);
uint64_t vk_imgui_texture_rgba(const void *rgba, int w, int h);
#endif
}
#ifdef __APPLE__
#import <ImageIO/ImageIO.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>

// (test) BGRA texture -> PNG (the game renderer's saver isn't up yet before the game boots)
static void save_png(id<MTLTexture> tex, const char *path) {
    size_t w = tex.width, h = tex.height;
    std::vector<uint8_t> px(w * h * 4);
    [tex getBytes:px.data() bytesPerRow:w * 4 fromRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0];
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(px.data(), w, h, 8, w * 4, cs,
                                             kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
    CGImageRef img = CGBitmapContextCreateImage(ctx);
    CFURLRef url = CFURLCreateFromFileSystemRepresentation(NULL, (const UInt8 *)path, strlen(path), false);
    CGImageDestinationRef dest = CGImageDestinationCreateWithURL(url, (__bridge CFStringRef)UTTypePNG.identifier, 1, NULL);
    if (dest) {  // (NULL when the file can't be created, e.g. its folder isn't there: CFRelease(NULL) traps)
        CGImageDestinationAddImage(dest, img, NULL);
        CGImageDestinationFinalize(dest);
        CFRelease(dest);
    } else fprintf(stderr, "[launcher] can't write %s\n", path);
    CFRelease(url), CGImageRelease(img), CGContextRelease(ctx), CGColorSpaceRelease(cs);
}
#endif

static const uint8_t BUILD_ID[8] = {0xb1, 0xf1, 0x2f, 0xd9, 0x19, 0xea, 0xe8, 0x6a};  // Pokémon Legends: Z-A v2.0.2 main
// The release tag this build is (also names the release files; Makefile / tools/bundle_macos.sh / make_dmg.sh read
// it): v<major>.<minor>.<patch>, 0.x until 1.0.
#define LARECOMP_VERSION "v0.4.10"

#include "online_env.h"
#include "menu.h"

// ------------------------------------------------------------------ update check
// The start screen asks GitHub for the project's releases once per launch (a background curl, which macOS and
// Windows 10+ ship) and offers the best one if it outranks this build: v<major>.<minor>.<patch> tags by version;
// other tags are ignored. Offline / no curl / anything unexpected: nothing is shown.
#define RELEASES_URL "https://api.github.com/repos/lucabravi/MonZaMac/releases?per_page=100"
#define RELEASE_PAGE "https://github.com/lucabravi/MonZaMac/releases/tag/"

static long long tag_rank(const std::string &t) {
    int a, b, c;
    char end;
    if (sscanf(t.c_str(), "v%d.%d.%d%c", &a, &b, &c, &end) == 3 && a >= 0 && b >= 0 && c >= 0 && b < 4096 && c < 4096)
        return ((long long)a << 24) + ((long long)b << 12) + c;
    return -1;
}

// "0.1.1" (with_word: "Version 0.1.1")
static std::string tag_label(const std::string &t, bool with_word) {
    std::string v = t.size() > 1 && t[0] == 'v' ? t.substr(1) : t;
    return with_word ? "Version " + v : v;
}

// The build's version for the in-game menu ("0.1.1")
extern "C" const char *rt_version_label(void) {
    static std::string v = tag_label(LARECOMP_VERSION, false);
    return v.c_str();
}

static std::string g_update_tag;  // a newer release's tag (g_update_lock)
static bool g_update_started, g_update_done;  // the check was started this launch / has an answer, even "none" (g_update_lock)
static pthread_mutex_t g_update_lock = PTHREAD_MUTEX_INITIALIZER;

static void *update_thread(void *) {
    std::string body;
    if (const char *t = getenv("LARECOMP_UPDATE_TAGS")) {  // (test) "v0.2.0,v1.0.0": these releases, no network
        for (const char *p = t; *p;) {
            const char *c = strchr(p, ',');
            body += "\"tag_name\": \"" + std::string(p, c ? c - p : strlen(p)) + "\"\n";
            p = c ? c + 1 : p + strlen(p);
        }
    } else {
#ifdef _WIN32
        const char *sr = getenv("SystemRoot");
        std::string curl = std::string(sr ? sr : "C:\\Windows") + "\\System32\\curl.exe";
#else
        std::string curl = "/usr/bin/curl";
#endif
        std::string out = std::string(rt_data_root()) + "/cache/releases.json";
        mkdir((std::string(rt_data_root()) + "/cache").c_str(), 0755);
        const char *av[] = {curl.c_str(), "-fsSL", "--max-time", "15", "-H", "Accept: application/vnd.github+json",
                            "-A", "MonZaMac/" LARECOMP_VERSION, RELEASES_URL, NULL};
        PlatProc p = plat_spawn(av, out.c_str(), false);
        if (!p || plat_proc_wait(p, true) != 0) {  // (no answer: no newer release is known)
            remove(out.c_str());
            pthread_mutex_lock(&g_update_lock);
            g_update_done = true;
            pthread_mutex_unlock(&g_update_lock);
            return NULL;
        }
        if (FILE *f = fopen(out.c_str(), "rb")) {
            char buf[8192];
            size_t n;
            while ((n = fread(buf, 1, sizeof buf, f)) > 0 && body.size() < (8u << 20)) body.append(buf, n);
            fclose(f);
        }
        remove(out.c_str());
    }
    std::string best;
    long long best_rank = tag_rank(LARECOMP_VERSION);
    for (size_t at = 0; (at = body.find("\"tag_name\"", at)) != std::string::npos;) {
        size_t q1 = body.find('"', body.find(':', at) + 1), q2 = q1 == std::string::npos ? q1 : body.find('"', q1 + 1);
        if (q2 == std::string::npos) break;
        std::string tag = body.substr(q1 + 1, q2 - q1 - 1);
        size_t next = body.find("\"tag_name\"", q2);  // (a release marked as a pre-release is not offered: its flag follows its tag)
        size_t pre = body.find("\"prerelease\"", q2);
        bool prerelease = false;
        if (pre != std::string::npos && (next == std::string::npos || pre < next)) {
            size_t v = body.find(':', pre);
            while (v != std::string::npos && ++v < body.size() && body[v] == ' ') {}
            prerelease = v < body.size() && body.compare(v, 4, "true") == 0;
        }
        if (!prerelease && tag_rank(tag) > best_rank) best_rank = tag_rank(tag), best = tag;
        at = q2;
    }
    if (!best.empty()) fprintf(stderr, "[launcher] update available: %s (this build %s)\n", best.c_str(), LARECOMP_VERSION);
    pthread_mutex_lock(&g_update_lock);
    g_update_tag = best;
    g_update_done = true;
    pthread_mutex_unlock(&g_update_lock);
    return NULL;
}

// ------------------------------------------------------------------ game files
static std::string g_root;  // extracted game: <root>/exefs, <root>/romfs

static bool file_exists(const std::string &p) {
    struct stat st;
    return stat(p.c_str(), &st) == 0;
}

// Pokémon Z-A's button icons redrawn for the keyboard and the controllers (textures/prompts/<style>/romfs.patch, the
// one runtime/hle/pl.c picks at boot: runtime/services/fs.c lays it over the game's icon fonts) from the player's own
// game files by zaprompts (tools/za/prompt_textures.py frozen: tools/zaprompts.spec). Each icon names the key or button
// bound to its input, so they are made for one set of bindings: textures/prompts/.made holds the stamp they were made
// for (PROMPTS_VERSION + a hash of the bindings), and they are made again when it differs - at the setup (waited for:
// the first boot has them), when the start screen opens and right after a rebind in the Controls tab (both in the
// background: from the next start). zaprompts --install draws them into textures/prompts.new and swaps that in whole
// itself (a game never sees half a set). Up to 3 tries per stamp (textures/prompts.tried): failing leaves the game's
// own icons. Log: textures/prompts.log.
#define PROMPTS_VERSION "2"
static std::atomic<bool> g_prompts_busy{false};
static PlatProc g_prompts_proc;  // (the one left running: a newer rebind ends it and starts over)
static std::string prompts_stamp(void) {
    uint64_t h = 0xcbf29ce484222325ull;
    auto mix = [&](const void *p, size_t n) {
        for (size_t i = 0; i < n; i++) h = (h ^ ((const uint8_t *)p)[i]) * 0x100000001b3ull;
    };
    mix(g_bind_pad, sizeof g_bind_pad);
    mix(g_bind_key, sizeof g_bind_key);
    char s[48];
    snprintf(s, sizeof s, "%s-%016llx", PROMPTS_VERSION, (unsigned long long)h);
    return s;
}
// a marker file holding this stamp, and (textures/prompts.tried: "<stamp> <tries>") its count
static bool pictures_wanted(void);
// the tries' stamp: the sets' own, and a run for the online pictures counts apart (they are wanted again on their own when
// their version moves on, and the made sets' runs must not use up their tries)
static std::string tried_stamp(void) { return prompts_stamp() + (pictures_wanted() ? "+pictures" : ""); }
static bool prompts_marked(const char *path, int *tries = NULL) {
    FILE *f = fopen(path, "rb");
    if (!f) return false;
    char v[48] = "";
    int n = 0;
    bool ok = fscanf(f, "%47s %d", v, &n) >= 1 && (tries ? tried_stamp() : prompts_stamp()) == v;
    fclose(f);
    if (tries) *tries = ok ? n : 0;
    return ok;
}
static bool prompts_tool(char *tool, size_t n) {
    return rt_resource("zaprompts/zaprompts", "build/helper/zaprompts/zaprompts", tool, n);
}
// (3 tries: a game closed before zaprompts is done may end it with the process)
// Also the 160 px Pokemon and item pictures (the saves' team rows; the Lumiose Online mod's cards: runtime/hle/pl.c) and
// the game's UI font (the mod's windows), once: textures/lumiose/.made says "3" (1: before the items, 2: before the font)
static bool pictures_wanted(void) {
    char v[8] = "";
    if (FILE *f = fopen("textures/lumiose/.made", "rb")) { if (!fgets(v, sizeof v, f)) v[0] = 0; fclose(f); }
    return strcmp(v, "3") != 0 || !file_exists("textures/lumiose-ui.otf");  // (the font sits beside the folder)
}
static bool prompts_wanted(void) {
    char tool[1100];
    int tries = 0;
    prompts_marked("textures/prompts.tried", &tries);
    return prompts_tool(tool, sizeof tool) && file_exists(g_root + "/romfs.bin") &&
           (!prompts_marked("textures/prompts/.made") || pictures_wanted()) && tries < 3;
}
// zaprompts still running (started by the start screen, a rebind): reaped when it has ended
static bool prompts_running(void) {
    if (!g_prompts_proc) return false;
    if (plat_proc_wait(g_prompts_proc, false) < 0) return true;
    g_prompts_proc = 0;
    return false;
}
// wait: until made (the setup), else started and left running (the start screen, a rebind)
static bool make_prompts(bool wait) {
    char tool[1100];
    if (g_prompts_busy.exchange(true)) return false;
    if (!prompts_tool(tool, sizeof tool)) {
        g_prompts_busy = false;
        return false;
    }
    if (g_prompts_proc && plat_proc_wait(g_prompts_proc, false) < 0) plat_proc_kill(g_prompts_proc);  // (made for old bindings)
    g_prompts_proc = 0;
    mkdir("textures", 0755);
    std::string stamp = prompts_stamp();
    int tries = 0;
    prompts_marked("textures/prompts.tried", &tries);
    if (FILE *f = fopen("textures/prompts.tried", "wb")) fprintf(f, "%s %d", tried_stamp().c_str(), tries + 1), fclose(f);
    std::string romfs = g_root + "/romfs.bin";
    const char *ini = getenv("LARECOMP_SETTINGS");  // (as runtime/settings.c: the bindings the icons name)
    if (!ini || !*ini) ini = "larecomp.ini";
    const char *argv[] = {tool, "--romfs", romfs.c_str(), "--settings", ini, "--mods", "mods", "--out", "textures/prompts",
                          "--install", stamp.c_str(), pictures_wanted() ? "--pictures" : NULL, "textures/lumiose", NULL};
    PlatProc p = plat_spawn(argv, "textures/prompts.log", false);
    if (!wait || !p) {
        fprintf(stderr, "[launcher] button icons: %s\n", p ? "being made (zaprompts, textures/prompts.log)" : "zaprompts didn't start");
        g_prompts_proc = p;
        g_prompts_busy = false;
        return p != 0;
    }
    int r = plat_proc_wait(p, true);
    fprintf(stderr, "[launcher] button icons: %s (zaprompts exit %d; textures/prompts.log)\n", r == 0 ? "made" : "not made", r);
    g_prompts_busy = false;
    return r == 0;
}
// runtime/ui/controls_ui.mm, a binding changed (larecomp.ini saved): the icons made again for it, from the next start
extern "C" void launcher_prompts_refresh(void) {
    if (!g_root.empty() && prompts_wanted()) make_prompts(false);
}

// The copied game files alone ("" = there), without the game code built from them
static std::string check_copied_files(const std::string &root) {
    FILE *f = fopen((root + "/exefs/main").c_str(), "rb");
    if (!f) return "No game files";
    uint8_t id[8] = {0};
    fseek(f, 0x40, SEEK_SET);
    size_t n = fread(id, 1, 8, f);
    fclose(f);
    if (n != 8 || memcmp(id, BUILD_ID, 8)) return "Wrong game version (needs v2.0.2)";
    for (const char *name : {"main.npdm", "rtld", "sdk"})
        if (!file_exists(root + "/exefs/" + name)) return "Game code files missing";
    if (!file_exists(root + "/romfs/arc/data.trpfd") || !file_exists(root + "/romfs.bin")) return "Game data missing";
    return "";
}

// "" = ready to play, else what is wrong
static std::string check_game_files(const std::string &root) {
    std::string why = check_copied_files(root);
    if (why.empty() && !gamelib_present(root.c_str())) return "Game code not built yet";
    return why;
}

// ------------------------------------------------------------------ setup (background thread)
// The player brings their own game files: a folder holding exefs/ and romfs/. They're copied into the data root (APFS
// clones / hard links where the file system allows) and the data image the game reads is built from romfs/
// (runtime/romfs_build.c).
static pthread_mutex_t g_lock = PTHREAD_MUTEX_INITIALIZER;
static std::string g_src;           // the picked folder
static std::string g_base, g_update, g_keys, g_dlc;  // (g_dlc: optional Mega Dimension NSP)
static int g_import_mode;           // 0: packages, 1: extracted folder, 2: Switch 2 Edition .nup
static bool g_ownership;            // explicit confirmation for this setup; never persisted
static std::string g_job;           // current setup step / result for the status line
static std::string g_job_hint;      // a failure: what to do about it (shown under it)
static std::string g_bad_input;     // selector associated with a failed package/folder check
static bool g_busy, g_job_failed;
static bool g_confirm_delete;       // game-files page: "Delete the game files?" shown
static std::string g_drop_path;
static ImVec2 g_drop_pos;
static bool g_drop_pending;

static void set_job(const std::string &s, bool failed = false, const std::string &hint = "") {
    pthread_mutex_lock(&g_lock);
    g_job = s;
    g_job_failed = failed;
    g_job_hint = hint;
    pthread_mutex_unlock(&g_lock);
}

extern "C" void ui_loading_cover_show(SDL_Window *w, int instant);
// The cover goes up on this window, then the program is replaced (a game with the module has run here): the pause lets it show.
static void exec_under_cover(SDL_Window *w, char **argv) {
    ui_loading_cover_show(w, 0);
    for (Uint64 t0 = SDL_GetTicks(); SDL_GetTicks() - t0 < 450;) { SDL_PumpEvents(); SDL_Delay(8); }
    plat_exec(argv);
}
extern "C" int g_game_booted;  // runtime/main.c
static std::atomic<bool> g_play_request;  // Play online: the environment is set, the game starts from this process

#ifdef LUMIOSE_ONLINE
bool saves_use_latest(void);  // ui/saves_ui.mm (declared again below)

// ---- PLAY ONLINE (tools/lumiose/, runtime/online_prep.c): one entry. The first time it prepares the online version (a
// minute or more, with the bar), then it starts the game again with the module: the game library loads once per process,
// so offline <-> online is a restart. For now a source checkout only: the scripts run with its Python (LUMIOSE_PYTHON, or
// tools/venv); LUMIOSE_SOURCE names the checkout that owns the game's object cache when it is not the one holding the tools.
enum OnlineStage { OU_START, OU_QUERY, OU_READY, OU_NEEDS, OU_SETUP, OU_ERROR, OU_OFF };
static OnlineStage g_ou = OU_START;
static OnlinePrepStatus g_ou_status;  // the last result (ready: dir, version, endpoint)
static std::string g_ou_note;         // why the last attempt stopped
static std::string g_ou_tools, g_ou_python;

// Where the online tools are: a source checkout's scripts with its Python (LUMIOSE_TOOLS, or a few folders up from the
// program), else the app's bundled helper (Resources/lasgen: `lasgen online <tool>`) with its headers and compiler.
static bool g_ou_app;                 // the app's helper (else a checkout)
static std::string g_ou_include, g_ou_cc;  // (the app: Resources/gamelib-src, "<zig> cc")

static bool online_find_tools() {
    if (!g_ou_tools.empty()) return true;
    const char *env = getenv("LUMIOSE_TOOLS");
    std::string dir = env ? env : "";
    if (dir.empty()) {
        char exe[4096];
        if (plat_exe_path(exe, sizeof exe)) {
            dir = exe;
            for (int i = 0; i < 6 && !dir.empty(); i++) {  // the checkout holding the build: a few folders up from the program
                size_t slash = dir.rfind('/');
                if (slash == std::string::npos || slash == 0) { dir.clear(); break; }
                dir.resize(slash);
                if (access((dir + "/tools/lumiose/setup_online.py").c_str(), F_OK) == 0) break;
                if (i == 5) dir.clear();
            }
        }
    }
    const char *py = getenv("LUMIOSE_PYTHON");
    std::string python = py ? py : dir + "/tools/venv/bin/python";
    if (!dir.empty() && access((dir + "/tools/lumiose/setup_online.py").c_str(), F_OK) == 0 && access(python.c_str(), X_OK) == 0) {
        g_ou_tools = dir; g_ou_python = python;
        return true;
    }
    char helper[1100], zig[1100], inc[1100];
    if (!rt_resource("lasgen/lasgen", NULL, helper, sizeof helper) || !rt_resource("zig/zig", NULL, zig, sizeof zig) ||
        !rt_resource("gamelib-src/lumiose_cpu.h", NULL, inc, sizeof inc))
        return false;
    *strrchr(inc, '/') = 0;
    g_ou_app = true;
    g_ou_tools = std::string(rt_data_root()) + "/lumiose-online";  // (the app: prepared versions and downloads)
    g_ou_python = helper;
    g_ou_include = inc;
    g_ou_cc = "'" + std::string(zig) + "' cc -Xclang -O1 -g0";  // (prepare.py splits it as a shell would: the path may hold spaces; the flags: gamebuild.c)
    return true;
}
static std::string online_versions() { return g_ou_tools + (g_ou_app ? "/prepared" : "/build/lumiose-prepared"); }

// argv of one tool (activate, setup_online), then its arguments; `keep` holds the strings
static std::vector<const char *> online_tool(const char *tool, std::vector<std::string> &keep) {
    if (g_ou_app) keep.insert(keep.begin(), {g_ou_python, "online", tool});
    else keep.insert(keep.begin(), {g_ou_python, g_ou_tools + "/tools/lumiose/" + tool + ".py"});
    std::vector<const char *> argv;
    for (const std::string &k : keep) argv.push_back(k.c_str());
    argv.push_back(NULL);
    return argv;
}

static bool online_query() {
    std::vector<std::string> keep = {"--root", online_versions(), "status"};
    return online_prep_start(online_tool("activate", keep).data());
}

static void online_click();
static bool online_setup() {
    char exe[4096], game[4096];
    if (!plat_exe_path(exe, sizeof exe) || !realpath(g_root.c_str(), game)) return false;
    std::vector<std::string> keep = {"--runtime", exe, "--game", game, "--root", online_versions()};
    if (g_ou_app) {  // the kept game code build (runtime/gamebuild.c), the bundled headers and compiler, downloads here
        keep.insert(keep.end(), {"--cache", std::string(game) + "/.gamebuild", "--include", g_ou_include, "--cc", g_ou_cc,
                                 "--modules", g_ou_tools + "/modules"});
        mkdir(g_ou_tools.c_str(), 0755);
    } else {
        const char *src = getenv("LUMIOSE_SOURCE");
        keep.insert(keep.end(), {"--source", src ? src : g_ou_tools});
    }
    return online_prep_start(online_tool("setup_online", keep).data());
}

// Said once, before the first online start (online_consent_popup, drawn with the legal notice): what goes where. The answer
// is kept in a marker file of the data folder.
static bool g_ou_consent_open;  // the question is to be shown
static bool g_ou_pick_open;  // the online save has to be chosen: the window is to be shown
static std::string online_marker() { return std::string(rt_data_root()) + "/lumiose-online-consent"; }
static bool online_consent_given() { return access(online_marker().c_str(), F_OK) == 0; }

// Start the game again with the active online version (this process only returns if that fails)
// Online play needs the current MonZaMac: while a newer release is known (the start screen's update check), it waits for
// the update. With no answer (offline, GitHub unreachable, the check turned off) nothing is known and online play is not held.
// `pending`: the check was started and has not answered yet.
static bool online_outdated(std::string *newer, bool *pending) {
    pthread_mutex_lock(&g_update_lock);
    std::string tag = g_update_tag;
    bool wait = g_update_started && !g_update_done;
    pthread_mutex_unlock(&g_update_lock);
    if (newer) *newer = tag;
    if (pending) *pending = wait;
    return !tag.empty();
}

static bool pack_gate(bool *pending);  // (the file check, below)

static void online_launch() {
    {   bool pending;
        if (pack_gate(&pending) || pending) { g_ou_note = "The game files are not the original ones: online play stays off."; return; }
    }
    if (online_outdated(NULL, NULL)) { g_ou_note = "A newer version of MonZaMac is out: update it to play online."; return; }
    if (g_ou_status.endpoint[0] == 0) {
        g_ou_note = "Could not find the Lumiose Online server. Check your connection.";
        return;
    }
    char exe[4096];
    if (!plat_exe_path(exe, sizeof exe)) { g_ou_note = "Could not find the program to restart."; return; }
    std::string dir = g_ou_status.dir;
    const char *running = getenv("LUMIOSE_TEST_MODULE");  // (the version this process already runs, when it runs one)
    bool same = g_game_booted == 2 && running && (dir + "/subsdk9") == running;
    setenv("LUMIOSE_TEST_MODULE", (dir + "/subsdk9").c_str(), 1);
    setenv("LUMIOSE_TEST_LIBRARY", (dir + "/lumiose.dylib").c_str(), 1);
    setenv("LARECOMP_GAME_LIB", (dir + "/lasgame.dylib").c_str(), 1);
    setenv("LUMIOSE_TEST_NETWORK", "1", 1);
    setenv("LUMIOSE_TEST_SERVER", g_ou_status.endpoint, 1);
    if (!g_settings.online_save[0] || !saves_slot_online(g_settings.online_save)) {  // (the start screen chose it before: the last stop)
        g_ou_note = "Choose the online save first.";
        return;
    }
    saves_select(g_settings.online_save);  // (never the offline save the start screen's CONTINUE has: saves.h)
    settings_save();
    setenv("LARECOMP_PLAY_SAVE", g_settings.online_save, 1);  // (--play would take the most recent one)
    // A loaded game library cannot be swapped: the same process only when none is loaded yet or the verified version is the
    // one already running (a different one needs a new process).
    if ((!g_game_booted || same) && !getenv("LARECOMP_ONLINE_RESTART")) {
        rt_online_env_sanitize();  // (the game starts in this process: the debug variables are off online)
        g_play_request = true;
        return;
    }
    setenv("LARECOMP_LOADING_COVER", "1", 1);  // (the new process covers its window while the game starts)
    char *argv[] = {exe, (char *)g_root.c_str(), (char *)"--play", NULL};  // (LARECOMP_ONLINE_RESTART=1: the old way, a new process; it switches them off itself)
    exec_under_cover(ui_window(), argv);
    g_ou_note = "Could not restart the game for online play.";
}

// Once per frame on the home page: moves the state on and fills what the column shows. `files`: "" when the game files are
// there and are the right version, else why not (the launcher's check: it needs the exact 2.0.2 build).
// The online save's folder, for the trainer card of the column (looked up every couple of seconds, not every frame)
static const char *online_save_path() {
    static char path[96];
    static double at = -10;
    double now = ImGui::GetTime();
    if (now - at > 2.0) {
        at = now;
        path[0] = 0;
        SaveSlot all[SAVE_SLOTS_MAX];
        int n = saves_list(all, SAVE_SLOTS_MAX);
        for (int i = 0; i < n; i++)
            if (all[i].online && !strcmp(all[i].id, g_settings.online_save)) snprintf(path, sizeof path, "%s", all[i].path);
    }
    return path;
}

static void online_view(const std::string &files, bool busy, OnlineView *v) {
    static char headline[192], line[512], build[128], button[192];
    *v = {headline, line, build, false, false, false, button, false, -1.0f, online_save_path()};
    snprintf(button, sizeof button, "Play online");
    snprintf(build, sizeof build, "Not prepared yet");
    snprintf(line, sizeof line, "Lumiose Online (separate service)");
    if (const char *test = getenv("LARECOMP_ONLINE_STATE_TEST")) {  // (UI check: ready, needs, setup, error, noserver (not found), off)
        snprintf(headline, sizeof headline, "Set up on first play");
        if (!strcmp(test, "ready")) { snprintf(headline, sizeof headline, "Service ready"); snprintf(build, sizeof build, ui_tr("Ready \xc2\xb7 %s"), "1.4.3"); v->good = v->build_good = v->on = true; }
        else if (!strcmp(test, "setup")) { snprintf(headline, sizeof headline, "Preparing the online version"); snprintf(line, sizeof line, "Compiling the module"); snprintf(button, sizeof button, ui_tr("Preparing  %d%%"), 42); v->progress = 0.42f; }
        else if (!strcmp(test, "error")) { snprintf(headline, sizeof headline, "Could not prepare"); snprintf(line, sizeof line, "Unsupported Lumiose build."); snprintf(button, sizeof button, "Try again"); v->bad = v->on = true; }
        else if (!strcmp(test, "noserver")) { snprintf(headline, sizeof headline, "Server not found"); snprintf(line, sizeof line, "Check your connection and try again."); snprintf(build, sizeof build, ui_tr("Ready \xc2\xb7 %s"), "1.4.3"); v->build_good = v->bad = true; }
        else if (!strcmp(test, "off")) { snprintf(headline, sizeof headline, "Not available here"); snprintf(line, sizeof line, "This build has no online setup."); v->bad = true; }
        else v->on = true;
        return;
    }
    if (!files.empty() || busy) {
        bool version = files.rfind("Wrong game version", 0) == 0;
        snprintf(headline, sizeof headline, version ? "Needs game version 2.0.2" : "Game files needed");
        snprintf(line, sizeof line, version ? "Your game files are another version." : "Set up the game files first.");
        v->bad = version;
        return;
    }
    {   // a newer MonZaMac is out (or the check has not answered yet): nothing starts until it is updated
        std::string newer;
        bool pending;
        if (online_outdated(&newer, &pending)) {
            snprintf(headline, sizeof headline, "Update MonZaMac first");
            snprintf(line, sizeof line, ui_tr("Version %s is out. Update to play online."), tag_label(newer, false).c_str());
            v->bad = true;
            return;
        }
        if (pending) {
            snprintf(headline, sizeof headline, "Checking...");
            return;
        }
    }
    {   // the game data must be the original 2.0.2 (the start screen's pack check): changed or damaged packs keep it off
        bool pending;
        if (pack_gate(&pending)) {  // (the count of damaged packs is in the notice the start screen shows for them)
            snprintf(headline, sizeof headline, "Game files changed");
            snprintf(line, sizeof line, "The game data is not the original of version 2.0.2.");
            v->bad = true;
            return;
        }
        if (pending) {
            snprintf(headline, sizeof headline, "Checking...");
            return;
        }
    }
    // the game's UI font for the mod being made: the mod reads it once, when the game starts, so Play online waits for it
    // (the pictures come later, asked for while playing; a run that keeps failing leaves the mod on its own fallbacks)
    if (!file_exists("textures/lumiose-ui.otf") && pictures_wanted() && prompts_running()) {
        snprintf(headline, sizeof headline, "Preparing the online version");
        snprintf(line, sizeof line, "The game font for the online windows...");
        return;
    }
    if (g_ou == OU_START) {
        if (!online_find_tools()) g_ou = OU_OFF;
        else g_ou = online_query() ? OU_QUERY : OU_NEEDS;
    }
    OnlinePrepStatus st;
    online_prep_get(&st);
    if (g_ou == OU_QUERY && !st.running) {
        bool ok = !strcmp(st.state, "ready");
        g_ou_status = st;
        g_ou = ok ? OU_READY : OU_NEEDS;
    }
    if (g_ou == OU_SETUP && !st.running) {
        if (!strcmp(st.state, "ready") && st.dir[0]) {
            g_ou_status = st;
            g_ou = OU_READY;
            g_ou_note.clear();
            online_launch();
        } else {
            g_ou = OU_ERROR;
            g_ou_note = st.message[0] ? st.message : "The online version could not be prepared.";
        }
    }
    if (getenv("LARECOMP_ONLINE_AUTOPLAY") && (g_ou == OU_READY || g_ou == OU_NEEDS)) {  // (test: Play online pressed, once)
        static bool pressed;
        if (!pressed) { pressed = true; online_click(); }
    }
    switch (g_ou) {
    case OU_OFF:
        snprintf(headline, sizeof headline, "Not available here");
        snprintf(line, sizeof line, "This build has no online setup.");
        v->bad = true;
        break;
    case OU_START: case OU_QUERY:
        snprintf(headline, sizeof headline, "Checking...");
        break;
    case OU_READY:
        snprintf(build, sizeof build, ui_tr("Ready \xc2\xb7 %s"), g_ou_status.version);
        v->build_good = true;
        if (!g_ou_status.endpoint[0]) {
            snprintf(headline, sizeof headline, "Server not found");  // (the name did not resolve: no network, most likely)
            snprintf(line, sizeof line, "Check your connection and try again.");
            v->bad = true;
        } else {
            snprintf(headline, sizeof headline, g_ou_note.empty() ? "Service ready" : "Could not start");
            if (!g_ou_note.empty()) snprintf(line, sizeof line, "%s", g_ou_note.c_str()), v->bad = true;
            else v->good = true;
            v->on = true;
        }
        break;
    case OU_NEEDS:
        snprintf(headline, sizeof headline, "Set up on first play");
        snprintf(line, sizeof line, "Prepared once on this Mac; it takes a few minutes.");
        v->on = true;
        break;
    case OU_SETUP:
        snprintf(headline, sizeof headline, "%s", !strcmp(st.step, "Checking for updates") ? "Checking for updates" :
                                                  !strcmp(st.step, "Updating the online version") ? "Updating the online version" :
                                                  "Preparing the online version");
        snprintf(line, sizeof line, "%s", st.step[0] ? st.step : "Starting...");
        snprintf(button, sizeof button, ui_tr("Preparing  %d%%"), (int)(st.fraction * 100));
        v->progress = st.fraction;
        break;
    case OU_ERROR:
        snprintf(headline, sizeof headline, "Could not prepare");
        snprintf(line, sizeof line, "%s", g_ou_note.c_str());
        snprintf(button, sizeof button, "Try again");
        v->bad = v->on = true;
        break;
    }
}

// What a press does once the player has agreed: start online with the prepared version, or prepare it first
// The app prepares from the game code build kept by the start screen (runtime/gamebuild.c): there and of the library in use
static bool g_ou_rebuild_request, g_ou_after_rebuild;  // build the game code first (an install made before it was kept)
static bool online_cache_ok() {
    if (!g_ou_app) return true;
    auto first_line = [](const std::string &path) {
        std::string v;
        if (FILE *f = fopen(path.c_str(), "rb")) {
            char b[128] = "";
            if (fgets(b, sizeof b, f)) v = b;
            fclose(f);
        }
        while (!v.empty() && (v.back() == '\n' || v.back() == '\r')) v.pop_back();
        return v;
    };
    std::string kept = first_line(g_root + "/.gamebuild/gamelib.id");
    return !kept.empty() && kept == first_line(g_root + "/" GAMELIB_NAME ".id");
}

// After consent, setup_online.py verifies the module against the published SHA-256 before every online launch.
static void online_proceed() {
    if (!online_cache_ok()) { g_ou_rebuild_request = g_ou_after_rebuild = true; return; }
    g_ou = online_setup() ? OU_SETUP : OU_ERROR;
    if (g_ou == OU_ERROR) g_ou_note = "Could not start the online setup.";
}

// After the consent: the online save. The one chosen before, else the online save played last; with none, the player chooses
// (online_pick_popup: a new online game, or one of their saves made the online one).
static void online_continue() {
    SaveSlot slots[SAVE_SLOTS_MAX];
    int n = saves_list(slots, SAVE_SLOTS_MAX), pick = -1;
    for (int i = 0; i < n; i++)
        if (slots[i].online && !strcmp(slots[i].id, g_settings.online_save)) pick = i;
    for (int i = 0; pick < 0 && i < n; i++)
        if (slots[i].online && (pick < 0 || slots[i].played > slots[pick].played)) pick = i;
    if (pick >= 0) {
        snprintf(g_settings.online_save, sizeof g_settings.online_save, "%s", slots[pick].id);
        online_proceed();
    } else g_ou_pick_open = true;
}

static void online_click() {
    if (getenv("LARECOMP_ONLINE_STATE_TEST")) return;
    if (g_ou != OU_READY && g_ou != OU_NEEDS && g_ou != OU_ERROR) return;
    bool pending;
    if (online_outdated(NULL, &pending) || pending) return;  // (the column says why)
    if (pack_gate(&pending) || pending) return;
    if (!file_exists("textures/lumiose-ui.otf") && pictures_wanted() && prompts_running()) return;  // (online_view says why)
    g_ou_note.clear();
    if (online_consent_given()) online_continue();
    else g_ou_consent_open = true;
}
#endif

// SDL gives drop coordinates in window space; ImGui rows use that same logical coordinate space.
static bool take_drop_on_item(std::string &path) {
    if (!g_drop_pending) return false;
    ImVec2 a = ImGui::GetItemRectMin(), b = ImGui::GetItemRectMax();
    if (g_drop_pos.x < a.x || g_drop_pos.x > b.x || g_drop_pos.y < a.y || g_drop_pos.y > b.y) return false;
    path = g_drop_path;
    g_drop_path.clear();
    g_drop_pending = false;
    return true;
}

// macOS filenames are often decomposed (e + combining acute); the launcher font covers the precomposed Latin glyphs.
static std::string display_path(const std::string &path) {
#ifdef __APPLE__
    @autoreleasepool {
        NSString *s = [[NSString alloc] initWithBytes:path.data() length:path.size() encoding:NSUTF8StringEncoding];
        const char *utf8 = [[s precomposedStringWithCanonicalMapping] UTF8String];
        if (utf8) return utf8;
    }
#endif
    return path;
}

// Setup failures: a short headline and what to do next (also LARECOMP_LAUNCHER_SHOT=<f>:fail<1-6>, screenshots)
enum { FAIL_NOT_FOUND = 1, FAIL_UNUSABLE, FAIL_COPY, FAIL_VERSION, FAIL_MISSING, FAIL_BUILD };
static void set_failure(int k) {
    static const char *const head[] = {"", "No game files found in that folder", "Those files can't be used",
                                       "Setup didn't finish", "Wrong version of the game", "Game files incomplete",
                                       "The game code didn't build"};
    static const char *const hint[] = {
        "",
        "Choose the folder that holds the game files.",
        "Choose the folder that holds the game files.",
        "Make sure there's about 12 GB free and try again.",
        "MonZaMac needs version 2.0.2 of Pokémon Legends: Z-A.",
        "Some files are missing. Choose the folder again; if it happens again, copy your extracted game files again.",
        "Make sure there's about 2 GB free and try again. If it keeps happening, report it on GitHub."};
    if (k >= 1 && k <= 6) set_job(head[k], true, hint[k]);
    if (k == FAIL_NOT_FOUND || k == FAIL_UNUSABLE || k == FAIL_VERSION) {
        pthread_mutex_lock(&g_lock);
        g_bad_input = "folder";
        pthread_mutex_unlock(&g_lock);
    }
}

static bool is_dir(const std::string &p) {
    struct stat st;
    return stat(p.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}

// exefs: the folder with main and main.npdm; romfs: the folder with arc/data.trpfd (Z-A's pack index). Found
// in the picked folder or a few levels below it (some folder layouts nest them).
static void find_game(const std::string &dir, int depth, std::string &exefs, std::string &romfs, bool &unusable) {
    if (depth > 4 || (!exefs.empty() && !romfs.empty())) return;
    if (exefs.empty() && file_exists(dir + "/main") && file_exists(dir + "/main.npdm")) exefs = dir;
    if (romfs.empty() && file_exists(dir + "/arc/data.trpfd")) romfs = dir;
    DIR *d = opendir(dir.c_str());
    if (!d) return;
    std::vector<std::string> sub;
    while (struct dirent *e = readdir(d)) {
        std::string n = e->d_name;
        if (n[0] == '.') continue;
        std::string ext = n.size() > 4 ? n.substr(n.size() - 4) : "";
        for (auto &ch : ext) ch = (char)tolower((unsigned char)ch);
        if (ext == ".xci" || ext == ".nsp" || ext == ".nca" || ext == ".nsz" || ext == ".xcz") unusable = true;
        if (n != "arc" && n != "audio" && n != "system" && is_dir(dir + "/" + n)) sub.push_back(dir + "/" + n);
    }
    closedir(d);
    std::sort(sub.begin(), sub.end());
    for (auto &s : sub) find_game(s, depth + 1, exefs, romfs, unusable);
}

static bool build_id_ok(const std::string &main_path) {
    FILE *f = fopen(main_path.c_str(), "rb");
    if (!f) return false;
    uint8_t id[8] = {0};
    fseek(f, 0x40, SEEK_SET);
    size_t n = fread(id, 1, 8, f);
    fclose(f);
    return n == 8 && !memcmp(id, BUILD_ID, 8);
}

// progress (the overlay's bar): the romfs copy, then the image build - each about the size of romfs/
static std::atomic<unsigned long long> g_done, g_total;
// The bar: copying and the data image are the first tenth, building the game code (runtime/gamebuild.c) the rest
static unsigned long long g_phase_base;
static std::atomic<float> g_build_frac{-1};  // -1: not building
static bool g_copy_skipped;                  // (only the game code to build: the bar is all of that)
static void setup_progress(uint64_t done, uint64_t) { g_done = g_phase_base + done; }
static void build_progress(double f, const char *step) {
    g_build_frac = (float)f;
    static const char *last;
    if (step != last) last = step, set_job(step);
}
static std::atomic<float> g_import_frac{-1};
static std::atomic<bool> g_from_packages{false};
static void import_progress(double f, const char *step) { g_import_frac = (float)f; set_job(step); }
static float extract_progress(void) {
    unsigned long long t = g_total, d = g_done;
    float b = g_build_frac, f = b >= 0 ? (g_copy_skipped ? b : 0.1f + 0.9f * b) : t ? 0.1f * (float)((double)d / (double)t) : 0;
    if (g_from_packages) f = b >= 0 ? 0.4f + 0.6f * b : t ? 0.3f + 0.1f * (float)((double)d / t) : 0.3f * g_import_frac;
    return f < 0 ? 0 : f > 0.99f ? 0.99f : f;
}

// Builds the game code from the copied files (a few minutes); false = failed (the job line says so)
static bool build_game_code(const std::string &root) {
    int cores = SDL_GetNumLogicalCPUCores(), ram_gb = SDL_GetSystemRAM() / 1024;
    GameBuildOpts o = {build_progress, cores < ram_gb - 2 ? cores : ram_gb - 2 > 1 ? ram_gb - 2 : 1};
    char why[256] = "";
    g_build_frac = 0;
    bool ok = gamebuild_run(root.c_str(), &o, why, sizeof why);
    if (!ok) {
        fprintf(stderr, "[launcher] game code: %s\n", why);
        set_failure(FAIL_BUILD);
    }
    return ok;
}

static int rm_entry(const char *path, const struct stat *, int, struct FTW *) { return remove(path); }
static void romfs_remove_tree(const char *dir) { nftw(dir, rm_entry, 16, FTW_DEPTH | FTW_PHYS); }

static void *extract_thread(void *) {
    std::string src, base, update, keys, dlc, exefs, romfs, destination;
    bool packages, nup, confirmed, staged = false, unusable = false;
    char stage[1100] = "", why[256] = "";
    pthread_mutex_lock(&g_lock);
    src = g_src; base = g_base; update = g_update; keys = g_keys; dlc = g_dlc;
    packages = g_import_mode == 0; nup = g_import_mode == 2; confirmed = g_ownership;
    g_bad_input.clear();
    pthread_mutex_unlock(&g_lock);
    g_done = 0; g_total = 0; g_phase_base = 0; g_build_frac = -1; g_copy_skipped = false;
    g_import_frac = 0; g_from_packages = packages || nup;
    if (!confirmed) { set_job("Confirm ownership and permission before setup.", true); goto done; }
    if (!packages && !nup && src.empty() && check_copied_files(g_root).empty()) {
        g_copy_skipped = true;
        if (!rt_game_setup_begin(g_root.c_str(), true, stage, sizeof stage, why, sizeof why)) {
            set_job("Couldn't start setup", true, why); goto done;
        }
        staged = true; destination = stage;
        if (!romfs_copy_tree((g_root + "/exefs").c_str(), (destination + "/exefs").c_str(), NULL)) {
            set_failure(FAIL_COPY); goto done;
        }
        if (!build_game_code(destination)) goto done;
        if (!rt_game_setup_end(true, why, sizeof why)) {
            staged = false; set_job("Couldn't update game code", true, why); goto done;
        }
        staged = false; goto check;
    }
    if (packages && (base.empty() || update.empty() || keys.empty())) {
        set_job("Choose your base game, update and prod.keys before setup.", true); goto done;
    }
    if (nup && base.empty()) {
        set_job("Choose the game's .nup file before setup.", true); goto done;
    }
    if (!rt_game_setup_begin(g_root.c_str(), false, stage, sizeof stage, why, sizeof why)) {
        set_job("Couldn't start setup", true, why); goto done;
    }
    staged = true; destination = stage;
    if (packages || nup) {
        char bad_field[16] = "";
        bool ok = packages ? gameimport_run(base.c_str(), update.c_str(), keys.c_str(), dlc.c_str(), stage, BUILD_ID,
                                            import_progress, bad_field, sizeof bad_field, why, sizeof why)
                           : gameimport_run_nup(base.c_str(), stage, BUILD_ID, import_progress, bad_field,
                                                sizeof bad_field, why, sizeof why);
        if (!ok) {
            pthread_mutex_lock(&g_lock);
            g_bad_input = bad_field;
            pthread_mutex_unlock(&g_lock);
            set_job("Game-file preparation didn't finish", true, why); goto done;
        }
        exefs = destination + "/exefs"; romfs = destination + "/romfs";
        // Optional DLC: each extracted add-on folder becomes aoc/<title id>.bin (what aoc:u lists)
        std::string tree = destination + "/aoc-tree";
        if (DIR *d = opendir(tree.c_str())) {
            mkdir((destination + "/aoc").c_str(), 0755);
            while (struct dirent *e = readdir(d))
                if (e->d_name[0] != '.')
                    romfs_build((tree + "/" + e->d_name).c_str(), (destination + "/aoc/" + e->d_name + ".bin").c_str(),
                                NULL, why, sizeof why);
            closedir(d);
            romfs_remove_tree(tree.c_str());
        }
    } else {
        set_job("Looking for the game files...");
        find_game(src, 0, exefs, romfs, unusable);
        if (exefs.empty() || romfs.empty()) { set_failure(unusable ? FAIL_UNUSABLE : FAIL_NOT_FOUND); goto done; }
        if (!build_id_ok(exefs + "/main")) { set_failure(FAIL_VERSION); goto done; }
        char source[4096];
        if (realpath(exefs.c_str(), source) && !strncmp(source, stage, strlen(stage))) {
            set_failure(FAIL_NOT_FOUND); goto done;
        }
    }
    {
        unsigned long long rbytes = romfs_dir_bytes(romfs.c_str());
        struct statvfs fs;
        if (statvfs(stage, &fs) || (unsigned long long)fs.f_bavail * fs.f_frsize <
            rbytes * ((packages || nup) ? 1 : 2) + (3ull << 30)) {
            set_job("Not enough free space", true, "Free space for the game files, data image and compilation, then retry."); goto done;
        }
        if (!packages && !nup) {
            g_total = 2 * rbytes;
            set_job("Copying the game files...");
            if (!romfs_copy_tree(exefs.c_str(), (destination + "/exefs").c_str(), NULL) ||
                !romfs_copy_tree(romfs.c_str(), (destination + "/romfs").c_str(), setup_progress)) {
                set_failure(FAIL_COPY); goto done;
            }
            g_phase_base = rbytes; g_done = rbytes;
        } else { g_total = rbytes; g_done = 0; }
        set_job("Building the game data image...");
        if (!romfs_build((destination + "/romfs").c_str(), (destination + "/romfs.bin").c_str(),
                         setup_progress, why, sizeof why)) {
            set_job("Couldn't build the game data image", true, "Check free disk space and retry."); goto done;
        }
        if (!build_game_code(destination)) goto done;
        std::string checked = check_game_files(destination);
        if (!checked.empty()) { set_job("Game files incomplete", true, checked); goto done; }
        if (!rt_game_setup_end(true, why, sizeof why)) {
            staged = false; set_job("Couldn't install the prepared game", true, why); goto done;
        }
        staged = false;
    }
check:
    {
        std::string checked = check_game_files(g_root);
        if (checked.empty() && prompts_wanted()) {
            set_job("Drawing the button icons for your controller...");
            make_prompts(true);
        }
        if (checked.empty()) set_job("Game files ready.");
        else set_failure(checked.find("version") != std::string::npos ? FAIL_VERSION : FAIL_MISSING);
    }
done:
    if (staged) rt_game_setup_end(false, why, sizeof why);
    pthread_mutex_lock(&g_lock);
    g_busy = false;
    pthread_mutex_unlock(&g_lock);
    return NULL;
}

// ------------------------------------------------------------------ folder dialog (SDL calls back on any thread)
static void SDLCALL picked(void *, const char *const *files, int) {
    if (!files || !files[0]) return;
    pthread_mutex_lock(&g_lock);
    g_src = files[0];
    g_ownership = false;
    if (g_bad_input.empty() || g_bad_input == "folder") {
        g_bad_input.clear(); g_job.clear(); g_job_hint.clear(); g_job_failed = false;
    }
    pthread_mutex_unlock(&g_lock);
}

static void SDLCALL picked_package(void *which, const char *const *files, int) {
    if (!files || !files[0]) return;
    pthread_mutex_lock(&g_lock);
    int i = (int)(intptr_t)which;
    (i == 0 ? g_base : i == 1 ? g_update : i == 2 ? g_keys : g_dlc) = files[0];
    g_ownership = false;
    const char *field = i == 0 ? "base" : i == 1 ? "update" : i == 2 ? "keys" : "dlc";
    if (g_bad_input.empty() || g_bad_input == field) {
        g_bad_input.clear(); g_job.clear(); g_job_hint.clear(); g_job_failed = false;
    }
    pthread_mutex_unlock(&g_lock);
}

// Adding the DLC to an installed game: pick the .nsp, then prod.keys; only aoc/<id>.bin is written (no rebuild)
static ImFont *g_font_title, *g_font_menu, *g_font_small;
void ui_check(ImDrawList *dl, ImVec2 c, float r, ImU32 col);  // runtime/ui/saves_ui.mm
ImFont *g_font_column_title;  // (the start screen's column titles, saves_ui.mm: big enough not to be drawn upscaled)
static std::string g_dlc_pick, g_dlc_keys, g_dlc_msg;
static std::atomic<bool> g_dlc_busy{false};
static bool g_dlc_open;  // (the UI thread's: show dlc_popup)
static void *dlc_add_thread(void *arg) {
    std::string keys = *(std::string *)arg; delete (std::string *)arg;
    std::string dlc, work = g_root + "/.dlc-work", msg = "DLC added.";
    pthread_mutex_lock(&g_lock); dlc = g_dlc_pick; pthread_mutex_unlock(&g_lock);
    char why[256] = "";
    mkdir(work.c_str(), 0755);
    bool ok = gameimport_dlc(dlc.c_str(), keys.c_str(), work.c_str(), why, sizeof why);
    if (ok) {
        mkdir((g_root + "/aoc").c_str(), 0755);
        int n = 0;
        if (DIR *d = opendir((work + "/aoc-tree").c_str())) {
            while (struct dirent *e = readdir(d))
                if (e->d_name[0] != '.' && romfs_build((work + "/aoc-tree/" + e->d_name).c_str(),
                                                       (g_root + "/aoc/" + e->d_name + ".bin").c_str(), NULL, why, sizeof why)) n++;
            closedir(d);
        }
        if (!n) ok = false, snprintf(why, sizeof why, "Couldn't write the DLC file.");
    }
    romfs_remove_tree(work.c_str());
    if (!ok) msg = why;
    pthread_mutex_lock(&g_lock); g_dlc_msg = msg; pthread_mutex_unlock(&g_lock);
    g_dlc_busy = false;
    return NULL;
}
static void SDLCALL dlc_file_picked(void *which, const char *const *files, int) {
    if (!files || !files[0]) return;
    pthread_mutex_lock(&g_lock);
    (which ? g_dlc_keys : g_dlc_pick) = files[0];
    pthread_mutex_unlock(&g_lock);
}

// What Add DLC needs, said before any file dialog opens (macOS dialogs look alike and do not say what they ask for)
static void dlc_popup(float s, SDL_Window *win) {
    ImVec2 ds = ImGui::GetIO().DisplaySize;
    if (g_dlc_open) { ImGui::OpenPopup("##add_dlc"); g_dlc_open = false; }
    ImGui::SetNextWindowPos(ImVec2(ds.x * 0.5f, ds.y * 0.5f), ImGuiCond_Always, ImVec2(0.5f, 0.5f));
    ImGui::SetNextWindowSize(ImVec2(fminf(ds.x * 0.92f, 600 * s), fminf(ds.y * 0.9f, 340 * s)));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(28 * s, 24 * s));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowRounding, 16 * s);
    ImGui::PushStyleColor(ImGuiCol_PopupBg, ImVec4(0.04f, 0.07f, 0.14f, 1));
    bool open = ImGui::BeginPopupModal("##add_dlc", NULL, ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoResize | ImGuiWindowFlags_NoMove);
    ImGui::PopStyleColor();
    ImGui::PopStyleVar(2);
    if (!open) return;
    pthread_mutex_lock(&g_lock);
    std::string dlc = g_dlc_pick, keys = g_dlc_keys;
    pthread_mutex_unlock(&g_lock);
    ImGui::PushFont(g_font_small);
    ImGui::SetWindowFontScale(1.35f);
    ImGui::TextColored(ImVec4(0.28f, 0.84f, 1, 1), "%s", ui_tr("Add the Mega Dimension DLC"));
    ImGui::SetWindowFontScale(1.1f);
    ImGui::Dummy(ImVec2(0, 12 * s));
    ImGui::PushTextWrapPos(0);
    ImGui::TextWrapped("%s", ui_tr("Choose these two files. They are read on this Mac only to add the DLC, and the game code is not rebuilt."));
    ImGui::PopTextWrapPos();
    ImGui::Dummy(ImVec2(0, 12 * s));
    static SDL_DialogFileFilter nf[] = {{"DLC package", "nsp"}, {"All files", "*"}};
    nf[0].name = ui_tr("DLC package"); nf[1].name = ui_tr("All files");
    static SDL_DialogFileFilter kf[] = {{"Switch keys", "keys"}};
    kf[0].name = ui_tr("Switch keys");
    struct { const char *label; const std::string &value; } rows[] = {{ui_tr("1. DLC package (.nsp)"), dlc}, {ui_tr("2. Your prod.keys"), keys}};
    for (int i = 0; i < 2; i++) {
        ImGui::PushID(i);
        ImGui::AlignTextToFramePadding();
        ImGui::TextUnformatted(rows[i].label);
        ImGui::SameLine(250 * s);
        if (ui_button(ui_tr("Choose..."), ImVec2(120 * s, 34 * s)))
            SDL_ShowOpenFileDialog(dlc_file_picked, i ? (void *)1 : NULL, win, i ? kf : nf, i ? 1 : 2, NULL, false);
        ImGui::SameLine();
        const char *name = strrchr(rows[i].value.c_str(), '/');
        if (rows[i].value.empty()) ImGui::TextDisabled("%s", ui_tr("Not chosen"));
        else ImGui::TextColored(ImVec4(0.45f, 0.95f, 0.55f, 1), "%s", name ? name + 1 : rows[i].value.c_str());
        ImGui::PopID();
        ImGui::Dummy(ImVec2(0, 6 * s));
    }
    float bw = 170 * s, gap = 16 * s;
    ImGui::SetCursorPos(ImVec2((ImGui::GetWindowWidth() - 2 * bw - gap) * 0.5f, ImGui::GetWindowHeight() - 62 * s));
    bool back = ui_button(ui_tr("Cancel"), ImVec2(bw, 38 * s)) || ImGui::IsKeyPressed(ImGuiKey_Escape, false);
    ImGui::SameLine(0, gap);
    bool ready = !dlc.empty() && !keys.empty();
    ImGui::BeginDisabled(!ready);
    bool go = ui_button(ui_tr("Add DLC"), ImVec2(bw, 38 * s));
    ImGui::EndDisabled();
    ImGui::PopFont();
    if (back || go) ImGui::CloseCurrentPopup();
    ImGui::EndPopup();
    if (go) {
        g_dlc_busy = true;
        pthread_t th;
        pthread_create(&th, NULL, dlc_add_thread, new std::string(keys));
        pthread_detach(th);
    }
}

// ------------------------------------------------------------------ the user's own Nintendo fonts (not shipped)
// runtime/hle/pl.c loads fonts/ first, else a close substitute (Hiragino Sans). Import copies recognized files only.
static const char *FONT_STD[] = {"nintendo_udsg-r_std_003.bfttf", "nintendo_udsg-r_std_003.ttf",
                                 "nintendo_udsgr_std_003.ttf", "nintendo_udsgr_std_003.bfttf"};
static const char *FONT_EXT[] = {"nintendo_ext_003.bfttf", "nintendo_ext_003.ttf"};
static std::vector<std::string> g_font_picks;
static std::string g_font_msg;
static int g_fonts_imported = -1, g_fonts_unrecognized;

static bool have_font(const char *const *names, int n) {
    for (int i = 0; i < n; i++)
        if (file_exists(std::string("fonts/") + names[i])) return true;
    return false;
}

static void SDLCALL picked_fonts(void *, const char *const *files, int) {
    if (!files) return;
    pthread_mutex_lock(&g_lock);
    for (int i = 0; files[i]; i++) g_font_picks.push_back(files[i]);
    pthread_mutex_unlock(&g_lock);
}

static void import_fonts() {
    pthread_mutex_lock(&g_lock);
    std::vector<std::string> picks;
    picks.swap(g_font_picks);
    pthread_mutex_unlock(&g_lock);
    if (picks.empty()) return;
    mkdir("fonts", 0755);
    int ok = 0, skipped = 0;
    for (auto &src : picks) {
        std::string base = src.substr(src.find_last_of('/') + 1), low = base;
        for (auto &c : low) c = (char)tolower(c);
        bool known = false;
        for (auto n : FONT_STD) known |= low == n;
        for (auto n : FONT_EXT) known |= low == n;
        if (!known) { skipped++; continue; }
        FILE *in = fopen(src.c_str(), "rb"), *out = fopen(("fonts/" + low).c_str(), "wb");
        if (in && out) {
            char buf[65536];
            size_t n;
            while ((n = fread(buf, 1, sizeof buf, in)) > 0) fwrite(buf, 1, n, out);
            ok++;
        }
        if (in) fclose(in);
        if (out) fclose(out);
    }
    g_fonts_imported = ok, g_fonts_unrecognized = skipped;
    g_font_msg.clear(); // format in the currently selected language when drawn
}

static void remove_fonts() {
    for (auto n : FONT_STD) unlink((std::string("fonts/") + n).c_str());
    for (auto n : FONT_EXT) unlink((std::string("fonts/") + n).c_str());
    g_fonts_imported = -1;
    g_font_msg = "Imported fonts removed: the substitute font is used.";
}

// ------------------------------------------------------------------ background: a title movie frame
#ifdef __APPLE__
static id<MTLTexture> g_bg;
#define BG_TEXID ((ImTextureID)(__bridge void *)g_bg)
typedef id<MTLDevice> GpuDevice;
#else
static uint64_t g_bg;  // ImGui texture id (Vulkan descriptor set)
#define BG_TEXID ((ImTextureID)g_bg)
typedef void *GpuDevice;
#endif
static int g_bg_w, g_bg_h;

// The app's logo (the icon), for the start screen's header. Apple only; without it the header is just the name.
#ifdef __APPLE__
static id<MTLTexture> g_logo, g_banner;
static size_t g_banner_h;
#define LOGO_TEXID ((ImTextureID)(__bridge void *)g_logo)
#define BANNER_TEXID ((ImTextureID)(__bridge void *)g_banner)
// An image file of the app's resources (or the repo, when run from it) as a texture `w` pixels wide (height by its aspect).
static id<MTLTexture> load_tex(id<MTLDevice> dev, const char *name, const char *dev_rel, size_t w, size_t *out_h) {
    char p[1024];
    if (!rt_resource(name, dev_rel, p, sizeof p)) return nil;
    id<MTLTexture> tex = nil;
    CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(p)], NULL);
    CGImageRef img = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
    if (img) {
        size_t h = out_h ? (size_t)((double)w * CGImageGetHeight(img) / CGImageGetWidth(img)) : w;
        std::vector<uint8_t> px(w * h * 4);
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef cg = CGBitmapContextCreate(px.data(), w, h, 8, w * 4, cs, kCGImageAlphaPremultipliedLast);
        CGContextSetInterpolationQuality(cg, kCGInterpolationHigh);
        CGContextDrawImage(cg, CGRectMake(0, 0, w, h), img);
        CGContextRelease(cg);
        CGColorSpaceRelease(cs);
        MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                      width:w height:h mipmapped:NO];
        tex = [dev newTextureWithDescriptor:td];
        [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:px.data() bytesPerRow:w * 4];
        if (out_h) *out_h = h;
    }
    if (img) CGImageRelease(img);
    if (src) CFRelease(src);
    return tex;
}
// A Pokemon's 160 px picture made from the player's own game files (textures/lumiose: tools/za/prompt_textures.py
// --pictures, as for the Lumiose Online mod), for the saves' team rows (runtime/ui/saves_ui.mm). 0: none (yet): the
// row draws its ball. Kept once loaded; a missing one is looked for again after a few seconds (they may be in the making).
static id<MTLDevice> g_ui_dev;
ImTextureID launcher_mon_picture(unsigned species, unsigned form, bool shiny) {
    static std::map<uint32_t, id<MTLTexture>> have;
    static std::map<uint32_t, Uint64> missed;
    if (!g_ui_dev || !species) return (ImTextureID)0;
    uint32_t key = species | form << 16 | (shiny ? 1u << 31 : 0);
    auto it = have.find(key);
    if (it != have.end()) return (ImTextureID)(__bridge void *)it->second;
    Uint64 now = SDL_GetTicks();
    auto m = missed.find(key);
    if (m != missed.end() && now - m->second < 5000) return (ImTextureID)0;
    char p[96];
    snprintf(p, sizeof p, "textures/lumiose/pm%u_%u_0_%d.png", species, form, shiny ? 1 : 0);
    if (!file_exists(p) && form) snprintf(p, sizeof p, "textures/lumiose/pm%u_0_0_%d.png", species, shiny ? 1 : 0);  // (the base form)
    id<MTLTexture> tex = nil;
    if (file_exists(p)) {
        CGImageSourceRef src = CGImageSourceCreateWithURL((__bridge CFURLRef)[NSURL fileURLWithPath:@(p)], NULL);
        CGImageRef img = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
        if (img) {
            const size_t w = 160, h = 160;
            std::vector<uint8_t> px(w * h * 4);
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            CGContextRef cg = CGBitmapContextCreate(px.data(), w, h, 8, w * 4, cs, kCGImageAlphaPremultipliedLast);
            CGContextSetInterpolationQuality(cg, kCGInterpolationHigh);
            CGContextDrawImage(cg, CGRectMake(0, 0, w, h), img);
            CGContextRelease(cg);
            CGColorSpaceRelease(cs);
            MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                          width:w height:h mipmapped:NO];
            tex = [g_ui_dev newTextureWithDescriptor:td];
            [tex replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:px.data() bytesPerRow:w * 4];
            CGImageRelease(img);
        }
        if (src) CFRelease(src);
    }
    if (!tex) { missed[key] = now; return (ImTextureID)0; }
    have[key] = tex;
    return (ImTextureID)(__bridge void *)tex;
}
static void load_logo(id<MTLDevice> dev) {
    g_ui_dev = dev;
    if (!g_logo) g_logo = load_tex(dev, "icon.png", "docs/icon/icon_1024.png", 256, NULL);  // (the 1024 px icon, scaled down once)
#ifdef LUMIOSE_ONLINE
    if (!g_banner) g_banner = load_tex(dev, "lumiose_banner.jpg", "docs/icon/lumiose_banner.jpg", 1400, &g_banner_h);
#endif
}
#else
ImTextureID launcher_mon_picture(unsigned, unsigned, bool) { return (ImTextureID)0; }  // (Apple only for now: the ball)
#define LOGO_TEXID ((ImTextureID)0)
#define BANNER_TEXID ((ImTextureID)0)
static size_t g_banner_h;
#endif

static void load_background(GpuDevice dev) {
    std::string path = g_root + "/romfs/region_common/movie/title.webm";
    AVFormatContext *fmt = NULL;
    if (avformat_open_input(&fmt, path.c_str(), NULL, NULL) < 0) return;
    int si = av_find_best_stream(fmt, AVMEDIA_TYPE_VIDEO, -1, -1, NULL, 0);
    if (si >= 0 && avformat_find_stream_info(fmt, NULL) >= 0) {
        AVStream *st = fmt->streams[si];
        const AVCodec *codec = avcodec_find_decoder(st->codecpar->codec_id);
        AVCodecContext *cc = avcodec_alloc_context3(codec);
        avcodec_parameters_to_context(cc, st->codecpar);
        if (codec && avcodec_open2(cc, codec, NULL) == 0) {
            AVPacket *pkt = av_packet_alloc();
            AVFrame *fr = av_frame_alloc();
            int64_t want = (int64_t)(6.0 / av_q2d(st->time_base));  // a few seconds in: the island, not black
            av_seek_frame(fmt, si, want, AVSEEK_FLAG_BACKWARD);
            bool got = false;
            while (!got && av_read_frame(fmt, pkt) >= 0) {
                if (pkt->stream_index == si && avcodec_send_packet(cc, pkt) == 0)
                    while (avcodec_receive_frame(cc, fr) == 0)
                        if (fr->best_effort_timestamp >= want) { got = true; break; }
                av_packet_unref(pkt);
            }
            if (got) {
                int w = fr->width, h = fr->height;
                std::vector<uint8_t> rgba((size_t)w * h * 4);
                SwsContext *sws = sws_getContext(w, h, (AVPixelFormat)fr->format, w, h, AV_PIX_FMT_RGBA, SWS_BILINEAR, NULL, NULL, NULL);
                uint8_t *dst[1] = {rgba.data()};
                int dst_ls[1] = {w * 4};
                sws_scale(sws, fr->data, fr->linesize, 0, h, dst, dst_ls);
                sws_freeContext(sws);
#ifdef __APPLE__
                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                                              width:w height:h mipmapped:NO];
                g_bg = [dev newTextureWithDescriptor:td];
                [g_bg replaceRegion:MTLRegionMake2D(0, 0, w, h) mipmapLevel:0 withBytes:rgba.data() bytesPerRow:w * 4];
#else
                (void)dev;
                g_bg = vk_imgui_texture_rgba(rgba.data(), w, h);
#endif
                g_bg_w = w, g_bg_h = h;
            }
            av_frame_free(&fr);
            av_packet_free(&pkt);
        }
        avcodec_free_context(&cc);
    }
    avformat_close_input(&fmt);
}

// ------------------------------------------------------------------ screen
enum Page { MAIN, SETTINGS, SETUP, SAVES };  // SETTINGS: the in-game menu's tabs (runtime/ui/menu.mm)
static int g_refocus = MAIN;  // back on the main page: select the item of the page we came from (controllers)

// A big menu line: gold + a marker when focused / hovered (keyboard, gamepad or mouse), grey when disabled
static bool g_menu_small;  // sub pages: buttons in the small font
void menu_tabs_draw(float scale, ImFont *font, ImFont *font_big, bool in_game, void (*prelaunch)(float));  // menu.mm
void menu_tabs_focus(bool first_tab);
extern int g_tab_request_ext;
extern "C" void menu_apply_window_requests(void *sdl_window);
extern "C" { int g_start_screen; int g_saves_first; }  // the start screen is up (no game loaded); open on the save picker
static bool g_play_focused;  // PLAY has the controller's selection (false: put it there again)
static Uint64 g_fs_entered;  // SDL_GetTicks() when the window finished entering fullscreen
void saves_screen_open(void);  // ui/saves_ui.mm
int saves_screen_draw(float scale, ImFont *body, ImFont *small_, float top_y = 0, float hint_x = 0, float hint_y = 0);
int saves_home_draw(ImFont *small_, bool ready, bool show_setup, bool focus_first, bool local_chip, float rx, float ry, float rw, float rh);
#ifdef LUMIOSE_ONLINE
int saves_online_draw(ImFont *small_, ImTextureID bg, float bg_aspect, const OnlineView &v, float rx, float ry, float rw, float rh);
#endif
void saves_new_game_begin(void);
bool saves_use_latest(void);
void saves_name_glyphs(ImFontGlyphRangesBuilder *b);  // runtime/ui/saves_ui.mm

// The launcher's font is Latin only; the saves' names (a trainer or a Pokémon of a game in another language) are not.
// The characters they use are taken from a system font, merged into the font just added (none shipped; macOS only).
static void merge_name_fonts(ImGuiIO &io, float size) {
#ifdef __APPLE__
    static ImVector<ImWchar> wanted;
    static bool built;
    if (!built) {
        built = true;
        ImFontGlyphRangesBuilder b;
        saves_name_glyphs(&b);
        b.BuildRanges(&wanted);  // (the atlas keeps the pointer: it stays)
    }
    ui_merge_translation_fonts(io, size * 0.78f);
    if (wanted.Size <= 1) return;
    static const char *const sys[] = {"/System/Library/Fonts/PingFang.ttc", "/System/Library/Fonts/Hiragino Sans GB.ttc",
                                      "/System/Library/Fonts/AppleSDGothicNeo.ttc",
                                      "/System/Library/Fonts/Supplemental/Arial Unicode.ttf"};
    for (const char *f : sys) {
        if (!file_exists(f)) continue;
        ImFontConfig cfg;
        cfg.MergeMode = true;  // (a glyph an earlier font has is kept)
        io.Fonts->AddFontFromFileTTF(f, size * 0.78f, &cfg, wanted.Data);  // (the launcher's font runs small: these look big beside it)
    }
#endif
}
bool saves_new_game_draw(float scale, ImFont *body, ImFont *small_);
static float g_menu_gap = 0.35f;  // space under each item, in line heights

// Informational access to the same ownership rules used by game-file setup.
static bool g_legal_test;  // LARECOMP_LAUNCHER_SHOT=<frame>:legal
static bool g_precompile_test;  // LARECOMP_LAUNCHER_SHOT=<frame>:precompile
static bool g_precompile_go;  // "Compile" was chosen: start the game, which precompiles every shader first

// ---- the home page's frame (user 2026-11-08, a landscape layout): a header across the top (logo, name, Settings, Quit and
// the legal notice), the column(s) in the middle, and a bar along the bottom (game files state, the shader chips, the
// version). Metrics in pixels, set each frame by home_chrome and read by the chips below.
static float g_hdr_h, g_bar_y, g_bar_h, g_legal_right;  // (g_legal_right: the running left edge of the header chips)
// The header chips share one bar: no box of their own, a highlight when hot, a thin divider between neighbours.
static void nav_chip(ImDrawList *dl, ImVec2 p, ImVec2 q, bool hot, float s, bool divider) {
    if (hot) dl->AddRectFilled(p, q, IM_COL32(40, 78, 120, 200), 9 * s);
    if (divider) dl->AddLine(ImVec2(q.x + 6 * s, p.y + 8 * s), ImVec2(q.x + 6 * s, q.y - 8 * s), IM_COL32(76, 100, 137, 150), 1.0f * s);
}

// The header's language chip: the interface language's flag; a click lists every language (Automatic follows the system).
static void language_chip(float s, float by, float bh, float *right) {
    ImDrawList *dl = ImGui::GetWindowDrawList();
    float fw = 38 * s, fh = 26 * s, w = fw + 36 * s;
    ImVec2 p(*right - w, by), q(p.x + w, p.y + bh);
    ImGui::SetCursorScreenPos(p);
    bool clicked = ImGui::InvisibleButton("##hdr-language", ImVec2(w, bh), ImGuiButtonFlags_EnableNav);
    bool hovered = ImGui::IsItemHovered(), hot = hovered || ImGui::IsItemFocused();
    nav_chip(dl, p, q, hot, s, true);
    int cur = g_settings.ui_language > UI_LANG_AUTO && g_settings.ui_language < UI_LANGUAGE_COUNT ? g_settings.ui_language : ui_auto_language();
    ui_draw_flag(dl, cur, p.x + 18 * s, p.y + (bh - fh) * 0.5f, fw, fh);
    if (hovered && !ImGui::IsPopupOpen("##uilang")) ImGui::SetTooltip("%s: %s", ui_tr("Interface language"),  // (not while the mouse is elsewhere: the chip keeps the focus after a click)
                               g_settings.ui_language == UI_LANG_AUTO ? ui_tr("Automatic") : ui_language_names[g_settings.ui_language]);
    *right = p.x - 12 * s;
    if (clicked) ImGui::OpenPopup("##uilang");
    ImGui::SetNextWindowPos(ImVec2(q.x, q.y + 6 * s), ImGuiCond_Always, ImVec2(1, 0));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowRounding, 14 * s);
    ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(8 * s, 8 * s));
    ImGui::PushStyleVar(ImGuiStyleVar_ItemSpacing, ImVec2(0, 3 * s));
    ImGui::PushStyleColor(ImGuiCol_PopupBg, ImVec4(0.04f, 0.08f, 0.16f, 0.98f));
    ImGui::PushStyleColor(ImGuiCol_Border, ImVec4(1, 1, 1, 0.16f));
    ImGui::PushStyleColor(ImGuiCol_Header, ImVec4(0, 0, 0, 0));
    ImGui::PushStyleColor(ImGuiCol_HeaderHovered, ImVec4(0, 0, 0, 0));
    ImGui::PushStyleColor(ImGuiCol_HeaderActive, ImVec4(0, 0, 0, 0));
    if (ImGui::BeginPopup("##uilang")) {
        if (ui_language_list(s)) ImGui::CloseCurrentPopup();
        ImGui::EndPopup();
    }
    ImGui::PopStyleColor(5);
    ImGui::PopStyleVar(3);
}

// Draws the header and the bottom bar; returns 4 when Settings was chosen, 6 for Quit, else 0
static int home_chrome(float s, ImVec2 ds) {
    g_hdr_h = 84 * s;
    g_bar_h = 80 * s;
    g_bar_y = ds.y - g_bar_h;
    ImDrawList *dl = ImGui::GetWindowDrawList();
    const ImU32 glass = IM_COL32(4, 10, 26, 215), edge = IM_COL32(76, 100, 137, 180);
    dl->AddRectFilled(ImVec2(0, 0), ImVec2(ds.x, g_hdr_h), glass);
    dl->AddRectFilledMultiColor(ImVec2(0, g_hdr_h - 1.5f * s), ImVec2(ds.x * 0.5f, g_hdr_h), IM_COL32(72, 214, 255, 0), IM_COL32(72, 214, 255, 170),
                                IM_COL32(72, 214, 255, 170), IM_COL32(72, 214, 255, 0));
    dl->AddRectFilledMultiColor(ImVec2(ds.x * 0.5f, g_hdr_h - 1.5f * s), ImVec2(ds.x, g_hdr_h), IM_COL32(72, 214, 255, 170), IM_COL32(72, 214, 255, 0),
                                IM_COL32(72, 214, 255, 0), IM_COL32(72, 214, 255, 170));
    dl->AddRectFilled(ImVec2(0, g_bar_y), ImVec2(ds.x, ds.y), glass);
    dl->AddLine(ImVec2(0, g_bar_y), ImVec2(ds.x, g_bar_y), edge, 1.0f * s);

    float ls = 56 * s, x = 40 * s, y = (g_hdr_h - ls) * 0.5f;
    dl->AddImage(LOGO_TEXID, ImVec2(x, y), ImVec2(x + ls, y + ls));
    float ts = 34 * s;
    ImVec2 tp(x + ls + 16 * s, y - 2 * s);
    for (float d : {3.0f, 1.5f}) dl->AddText(g_font_title, ts, ImVec2(tp.x + d, tp.y + d), IM_COL32(0, 4, 20, 140), ui_tr("MonZaMac"));
    dl->AddText(g_font_title, ts, tp, IM_COL32(238, 244, 255, 255), ui_tr("MonZaMac"));
    dl->AddText(g_font_small, 20 * s, ImVec2(tp.x + 2 * s, tp.y + ts + 2 * s), IM_COL32(166, 185, 207, 255), ui_tr("Pok\xc3\xa9mon Legends: Z-A \xc2\xb7 Apple Silicon"));

    int act = 0;
    ImVec2 saved = ImGui::GetCursorScreenPos();
    {   // the logo, name and subtitle are one button: back to the home page (from Settings or Saves)
        const char *sub = ui_tr("Pok\xc3\xa9mon Legends: Z-A \xc2\xb7 Apple Silicon");
        float tw = fmaxf(g_font_title->CalcTextSizeA(ts, FLT_MAX, 0, ui_tr("MonZaMac")).x, g_font_small->CalcTextSizeA(20 * s, FLT_MAX, 0, sub).x);
        ImVec2 a0(x - 10 * s, y - 8 * s), a1(tp.x + tw + 14 * s, y + ls + 8 * s);
        ImGui::SetCursorScreenPos(a0);
        if (ImGui::InvisibleButton("##hdr-home", ImVec2(a1.x - a0.x, a1.y - a0.y), ImGuiButtonFlags_EnableNav)) act = 7;
        if (ImGui::IsItemHovered() || ImGui::IsItemFocused()) dl->AddRectFilled(a0, a1, IM_COL32(255, 255, 255, 18), 12 * s);
    }
    float bh = 40 * s, by = (g_hdr_h - bh) * 0.5f, right = ds.x - 40 * s;
    if (g_legal_right > 0 && g_legal_right < right)  // (g_legal_right still holds the last frame's final left edge)
        dl->AddRectFilled(ImVec2(g_legal_right + 2 * s, by - 6 * s), ImVec2(right + 10 * s, by + bh + 6 * s), IM_COL32(8, 18, 35, 225), 14 * s),
        dl->AddRect(ImVec2(g_legal_right + 2 * s, by - 6 * s), ImVec2(right + 10 * s, by + bh + 6 * s), edge, 14 * s);
    auto button = [&](const char *label, const char *id, bool gear) {
        float w = g_font_small->CalcTextSizeA(24 * s, FLT_MAX, 0, ui_tr(label)).x + 24 * s * 2 + 32 * s;
        ImVec2 p(right - w, by), q(p.x + w, p.y + bh);
        ImGui::SetCursorScreenPos(p);
        bool clicked = ImGui::InvisibleButton(id, ImVec2(w, bh), ImGuiButtonFlags_EnableNav);
        bool hot = ImGui::IsItemHovered() || ImGui::IsItemFocused();
        nav_chip(dl, p, q, hot, s, gear);  // (Quit is the last chip: no divider after it)
        ImVec2 t = g_font_small->CalcTextSizeA(24 * s, FLT_MAX, 0, ui_tr(label));
        const ImU32 ink = IM_COL32(238, 244, 255, 255);
        float tx = p.x + 24 * s + 32 * s;
        dl->AddText(g_font_small, 24 * s, ImVec2(tx, p.y + (bh - t.y) * 0.5f), ink, ui_tr(label));
        ImVec2 ic(p.x + 24 * s + 10 * s, p.y + bh * 0.5f);  // the icon: a gear, or the power symbol
        if (gear) {
            dl->AddCircle(ic, 6 * s, ink, 16, 2.2f * s);
            for (int k = 0; k < 8; k++) {
                float a = k * 0.7854f;
                dl->AddLine(ImVec2(ic.x + cosf(a) * 8 * s, ic.y + sinf(a) * 8 * s), ImVec2(ic.x + cosf(a) * 11 * s, ic.y + sinf(a) * 11 * s), ink, 3.2f * s);
            }
        } else {
            dl->PathArcTo(ic, 9 * s, -1.2f, 4.34f, 18);
            dl->PathStroke(ink, 0, 2.2f * s);
            dl->AddLine(ImVec2(ic.x, ic.y - 11 * s), ImVec2(ic.x, ic.y - 1 * s), ink, 2.2f * s);
        }
        right = p.x - 12 * s;
        return clicked;
    };
    if (button("Quit", "##hdr-quit", false)) act = 6;
    if (button("Settings", "##hdr-settings", true)) act = 4;
    language_chip(s, by, bh, &right);
    g_legal_right = right;
    ImGui::SetCursorScreenPos(saved);
    return act;
}
static void shader_catalog_badge(float s) {
#ifdef __APPLE__
    static bool checked;
    const char *test = getenv("LARECOMP_CATALOG_STATUS_TEST");
    if (!checked && !test && !getenv("LARECOMP_NO_UPDATE_CHECK")) checked = menu_catalog_check();
    int state = menu_catalog_status();
    if (test) {
        if (!strcmp(test, "available")) state = CATALOG_AVAILABLE;
        else if (!strcmp(test, "current")) state = CATALOG_CURRENT;
        else if (!strcmp(test, "unpublished")) state = CATALOG_UNPUBLISHED;
        else if (!strcmp(test, "checking")) state = CATALOG_CHECKING;
        else state = CATALOG_ERROR;
    }
    // Nothing to show until the project has published a catalog (and it could be checked): no badge, and the one below moves up.
    if (state != CATALOG_CURRENT && state != CATALOG_AVAILABLE && state != CATALOG_UPDATING && state != CATALOG_UPDATE_ERROR) {
        return;
    }
    const char *status = "Not checked";
    switch (state) {
    case CATALOG_CHECKING: status = "Checking..."; break;
    case CATALOG_CURRENT: status = "Up to date"; break;
    case CATALOG_AVAILABLE: status = "Update available"; break;
    case CATALOG_UNPUBLISHED: status = "Not published yet"; break;
    case CATALOG_ERROR: status = "Unable to check"; break;
    case CATALOG_UPDATING: status = "Updating..."; break;
    case CATALOG_UPDATE_ERROR: status = "Update failed"; break;
    }
    bool action = state == CATALOG_AVAILABLE || state == CATALOG_UPDATE_ERROR || state == CATALOG_UNKNOWN || state == CATALOG_ERROR;
    ImVec2 ds = ImGui::GetIO().DisplaySize, saved = ImGui::GetCursorScreenPos();
    ImFont *font = g_font_small;
    // a header chip like the legal notice's: a status dot and the name; when there is something to do (update, check again)
    // the whole chip is the button
    float fs = 24 * s, h = 40 * s;
    float w = font->CalcTextSizeA(fs, FLT_MAX, 0, ui_tr("Shader catalog")).x + 24 * s * 2 + 32 * s;
    ImVec2 p(g_legal_right - w, (g_hdr_h - h) * 0.5f), q(p.x + w, p.y + h);
    g_legal_right = p.x - 12 * s;
    ImDrawList *dl = ImGui::GetWindowDrawList();
    bool click = false, hot = false;
    ImGui::SetCursorScreenPos(p);
    if (action) {
        click = ImGui::InvisibleButton("##catalog-quick-action", ImVec2(w, h), ImGuiButtonFlags_EnableNav);
        hot = ImGui::IsItemHovered() || ImGui::IsItemFocused();
    } else {
        ImGui::InvisibleButton("##catalog-status", ImVec2(w, h));
        hot = ImGui::IsItemHovered();
    }
    nav_chip(dl, p, q, hot, s, true);
    ImU32 color = state == CATALOG_CURRENT ? IM_COL32(125, 229, 165, 255) :
                  state == CATALOG_AVAILABLE ? IM_COL32(255, 201, 100, 255) : IM_COL32(166, 185, 207, 255);
    dl->AddCircleFilled(ImVec2(p.x + 34 * s, p.y + h * 0.5f), 8 * s, color);
    ImVec2 text = font->CalcTextSizeA(fs, FLT_MAX, 0, ui_tr("Shader catalog"));
    dl->AddText(font, fs, ImVec2(p.x + 24 * s + 32 * s, p.y + (h - text.y) * 0.5f), IM_COL32(238, 244, 255, 255), ui_tr("Shader catalog"));
    if (click) { if (state == CATALOG_AVAILABLE || state == CATALOG_UPDATE_ERROR) menu_catalog_update(); else checked = menu_catalog_check(); }
    if (hot) {
        const char *act = (state == CATALOG_AVAILABLE || state == CATALOG_UPDATE_ERROR) ? ui_tr(" Click to update.") : action ? ui_tr(" Click to check again.") : "";
        ImGui::SetTooltip(ui_tr("Official shader recipe catalog: %s.%s No game data is uploaded. Compilation runs at game start or when shaders are registered."), ui_tr(status), act);
    }
    ImGui::SetCursorScreenPos(saved);
#endif
}

static void legal_notice(float s) {
    ImVec2 ds = ImGui::GetIO().DisplaySize, saved = ImGui::GetCursorScreenPos();
    ImFont *font = g_font_small;
    float fs = 24 * s, h = 40 * s;
    ImVec2 text = font->CalcTextSizeA(fs, FLT_MAX, 0, ui_tr("Legal notice"));
    float w = text.x + 24 * s * 2 + 32 * s;
    ImVec2 p(g_legal_right - w, (g_hdr_h - h) * 0.5f), q(p.x + w, p.y + h);
    g_legal_right = p.x - 12 * s;  // (the chips after it go further left)
    ImGui::SetCursorScreenPos(p);
    bool clicked = ImGui::InvisibleButton("Legal notice", ImVec2(w, h), ImGuiButtonFlags_EnableNav);
    bool hot = ImGui::IsItemHovered() || ImGui::IsItemFocused();
    ImDrawList *dl = ImGui::GetWindowDrawList();
    nav_chip(dl, p, q, hot, s, true);
    ImVec2 c(p.x + 34 * s, p.y + h * 0.5f);
    // a warning until the notice has been opened once (a marker file in the data folder), then the same check as the other "ok" chips
    static int seen = -1;
    std::string marker = std::string(rt_data_root()) + "/legal-notice-seen";
    if (seen < 0) seen = access(marker.c_str(), F_OK) == 0;
    if (seen) {
        dl->AddCircleFilled(c, 11 * s, IM_COL32(125, 229, 165, 255));
        ui_check(dl, c, 11 * s, IM_COL32(17, 25, 40, 255));
    } else {
        dl->AddTriangleFilled(ImVec2(c.x, c.y - 9 * s), ImVec2(c.x + 10 * s, c.y + 9 * s),
                              ImVec2(c.x - 10 * s, c.y + 9 * s), IM_COL32(255, 195, 85, 255));
        dl->AddLine(ImVec2(c.x, c.y - 3.8f * s), ImVec2(c.x, c.y + 2.5f * s), IM_COL32(17, 25, 40, 255), 2 * s);
        dl->AddCircleFilled(ImVec2(c.x, c.y + 5.5f * s), 1.1f * s, IM_COL32(17, 25, 40, 255));
    }
    dl->AddText(font, fs, ImVec2(p.x + 24 * s + 32 * s, p.y + (h - text.y) * 0.5f), IM_COL32(238, 244, 255, 255), ui_tr("Legal notice"));
    if (ImGui::IsItemHovered()) ImGui::SetTooltip("%s", ui_tr("Ownership, non-affiliation and responsible use"));
    ImGui::SetCursorScreenPos(saved);
    if (clicked || g_legal_test) {
        ImGui::OpenPopup("##legal_notice");
        g_legal_test = false;
        if (!seen) { if (FILE *f = fopen(marker.c_str(), "w")) { fputs("seen\n", f); fclose(f); } seen = 1; }
    }

    ImGui::SetNextWindowPos(ImVec2(ds.x * 0.5f, ds.y * 0.5f), ImGuiCond_Always, ImVec2(0.5f, 0.5f));
    ImGui::SetNextWindowSize(ImVec2(fminf(ds.x * 0.92f, 830 * s), fminf(ds.y * 0.9f, 470 * s)));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(28 * s, 24 * s));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowRounding, 16 * s);
    ImGui::PushStyleColor(ImGuiCol_PopupBg, ImVec4(0.04f, 0.07f, 0.14f, 1));
    bool open = ImGui::BeginPopupModal("##legal_notice", NULL, ImGuiWindowFlags_NoTitleBar |
                                     ImGuiWindowFlags_NoResize | ImGuiWindowFlags_NoMove);
    ImGui::PopStyleColor();
    ImGui::PopStyleVar(2);
    if (!open) return;
    ImGui::PushFont(g_font_small);
    ImGui::SetWindowFontScale(0.82f);
    ImGui::TextColored(ImVec4(0.28f, 0.84f, 1, 1), "%s", ui_tr("Legal notice & responsible use"));
    ImGui::Dummy(ImVec2(0, 12 * s));
    ImGui::BeginChild("##legal_text", ImVec2(0, -68 * s), false);
    ImGui::PushTextWrapPos(0);
    ImGui::TextUnformatted(ui_tr("Independent and unofficial"));
    ImGui::TextWrapped("%s", ui_tr("Neither MonZaMac nor this application is affiliated with, endorsed by, sponsored by or approved by "
                       "Nintendo, GAME FREAK, Creatures Inc. or The Pokémon Company."));
    ImGui::Dummy(ImVec2(0, 12 * s));
    ImGui::TextUnformatted(ui_tr("Your game, your responsibility"));
    ImGui::TextWrapped("%s", ui_tr("By using MonZaMac, you confirm that you own an original copy of Pokémon Legends: Z-A and are entitled "
                       "under applicable law to use the game files, updates, DLC and keys you provide. You are responsible "
                       "for obtaining and using those files lawfully."));
    ImGui::Dummy(ImVec2(0, 12 * s));
    ImGui::TextWrapped("%s", ui_tr("MonZaMac does not provide game files or keys. Ownership alone does not authorize downloading someone "
                       "else's dump or redistributing the game. Do not distribute game dumps, keys, extracted assets or "
                       "builds containing game content."));
    ImGui::Dummy(ImVec2(0, 12 * s));
    ImGui::TextUnformatted(ui_tr("Rights and trademarks"));
    ImGui::TextWrapped("%s", ui_tr("Pokémon and related names, characters and trademarks belong to their respective owners. "
                       "The project's open-source license covers its software, not the game or its content. "
                       "This notice does not grant additional rights or replace applicable law."));
#ifdef LUMIOSE_ONLINE
    ImGui::Dummy(ImVec2(0, 12 * s));
    ImGui::TextUnformatted(ui_tr("Online play (Lumiose Online)"));
    ImGui::TextWrapped("%s", ui_tr("Play online is optional. If you use it, game data is shared with Lumiose Online while you play. "
                       "Lumiose Online is a separate service run by its own team, not by MonZaMac, and MonZaMac does not "
                       "control it or what it does with that data. Playing offline does not use it."));
#endif
    ImGui::PopTextWrapPos();
    ImGui::EndChild();
    ImGui::Dummy(ImVec2(0, 10 * s));
    ImGui::SetCursorPosX((ImGui::GetWindowWidth() - 160 * s) * 0.5f);
    if (ui_button(ui_tr("Close"), ImVec2(160 * s, 42 * s)) || ImGui::IsKeyPressed(ImGuiKey_Escape, false) ||
        ImGui::IsKeyPressed(ImGuiKey_GamepadFaceRight, false)) ImGui::CloseCurrentPopup();
    ImGui::PopFont();
    ImGui::EndPopup();
}

#ifdef LUMIOSE_ONLINE
// The first Play online asks once, in a window like the legal notice. Continue is remembered and goes on with what was pressed.
static void online_consent_popup(float s) {
    ImVec2 ds = ImGui::GetIO().DisplaySize;
    if (g_ou_consent_open) { ImGui::OpenPopup("##online_consent"); g_ou_consent_open = false; }
    ImGui::SetNextWindowPos(ImVec2(ds.x * 0.5f, ds.y * 0.5f), ImGuiCond_Always, ImVec2(0.5f, 0.5f));
    ImGui::SetNextWindowSize(ImVec2(fminf(ds.x * 0.92f, 600 * s), fminf(ds.y * 0.9f, 300 * s)));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(28 * s, 24 * s));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowRounding, 16 * s);
    ImGui::PushStyleColor(ImGuiCol_PopupBg, ImVec4(0.04f, 0.07f, 0.14f, 1));
    bool open = ImGui::BeginPopupModal("##online_consent", NULL, ImGuiWindowFlags_NoTitleBar |
                                       ImGuiWindowFlags_NoResize | ImGuiWindowFlags_NoMove);
    ImGui::PopStyleColor();
    ImGui::PopStyleVar(2);
    if (!open) return;
    ImGui::PushFont(g_font_small);
    ImGui::SetWindowFontScale(0.82f);
    ImGui::TextColored(ImVec4(0.28f, 0.84f, 1, 1), ui_tr("Play online with Lumiose Online?"));
    ImGui::Dummy(ImVec2(0, 12 * s));
    ImGui::BeginChild("##online_consent_text", ImVec2(0, -60 * s), false);
    ImGui::PushTextWrapPos(0);
    ImGui::TextWrapped("%s", ui_tr("Lumiose Online is a separate service run by its own team, not by MonZaMac."));
    ImGui::Dummy(ImVec2(0, 12 * s));
    ImGui::TextWrapped("%s", ui_tr("If you continue, your game data will be shared with Lumiose Online while you play. MonZaMac does not "
                       "control it or what it does with that data."));
    ImGui::Dummy(ImVec2(0, 12 * s));
    ImGui::TextWrapped("%s", ui_tr("The first time, the online version is prepared on this Mac (it can take a few minutes). You can play "
                       "offline at any time."));
    ImGui::PopTextWrapPos();
    ImGui::EndChild();
    ImGui::Dummy(ImVec2(0, 10 * s));
    float bw = 170 * s, gap = 16 * s;
    ImGui::SetCursorPosX((ImGui::GetWindowWidth() - 2 * bw - gap) * 0.5f);
    bool back = ui_button(ui_tr("Cancel"), ImVec2(bw, 38 * s)) || ImGui::IsKeyPressed(ImGuiKey_Escape, false) ||
                ImGui::IsKeyPressed(ImGuiKey_GamepadFaceRight, false);
    ImGui::SameLine(0, gap);
    if (ImGui::IsWindowAppearing()) ImGui::SetKeyboardFocusHere();
    bool go = ui_button(ui_tr("Continue"), ImVec2(bw, 38 * s));
    ImGui::PopFont();
    if (back || go) ImGui::CloseCurrentPopup();
    ImGui::EndPopup();
    if (go) {
        if (FILE *f = fopen(online_marker().c_str(), "w")) { fputs("accepted\n", f); fclose(f); }
        online_continue();
    }
}

// A line cut to `room` with an ellipsis (whole UTF-8 characters)
static const char *online_fit(ImFont *font, float size, const char *text, float room, char *out, size_t n) {
    snprintf(out, n, "%s", text);
    if (font->CalcTextSizeA(size, FLT_MAX, 0, out).x <= room) return out;
    size_t len = strlen(out);
    while (len > 1) {
        do len--; while (len > 1 && (out[len] & 0xC0) == 0x80);
        snprintf(out + len, n - len, "\xe2\x80\xa6");
        if (font->CalcTextSizeA(size, FLT_MAX, 0, out).x <= room) break;
    }
    return out;
}

// One save of the choice: its name, the trainer, play time, money, when it was played and the team
void ui_check(ImDrawList *dl, ImVec2 c, float r, ImU32 col);  // runtime/ui/saves_ui.mm
static void online_pick_row(const SaveSlot &sl, ImVec2 a, ImVec2 b, float s, bool selected, bool hovered) {
    ImDrawList *dl = ImGui::GetWindowDrawList();
    if (selected || hovered) {  // (the choice must be plain to see: a tint, an outline, a bar and a check mark on the chosen one)
        dl->AddRectFilled(a, b, selected ? IM_COL32(72, 214, 255, 44) : IM_COL32(72, 214, 255, 18), 10 * s);
        if (selected) {
            dl->AddRect(a, b, IM_COL32(72, 214, 255, 255), 10 * s, 0, 2 * s);
            dl->AddRectFilled(ImVec2(a.x + 2 * s, a.y + 8 * s), ImVec2(a.x + 6 * s, b.y - 8 * s), IM_COL32(72, 214, 255, 255), 2 * s);
            ImVec2 c(b.x - 22 * s, (a.y + b.y) * 0.5f + 8 * s);
            dl->AddCircleFilled(c, 12 * s, IM_COL32(72, 214, 255, 255), 24);
            ui_check(dl, c, 12 * s, IM_COL32(4, 12, 28, 255));
        }
    }
    ImFont *font = ImGui::GetFont();
    const float fs = ImGui::GetFontSize(), big = fs * 1.12f, small = fs * 0.88f;
    const ImU32 white = IM_COL32(236, 242, 255, 255), sub = IM_COL32(176, 196, 226, 230), accent = IM_COL32(72, 214, 255, 255),
                gold = IM_COL32(244, 194, 72, 255);
    const SaveInfo *si = save_info(sl.path);
    float x = a.x + 14 * s, right = b.x - 14 * s, y = a.y + 7 * s;
    char cut[160], line[192], when[96];
    dl->PushClipRect(a, b, true);
    // when it was last written (the Saves page's wording)
    time_t t = (time_t)sl.played;
    char date[48];
    strftime(date, sizeof date, "%Y-%m-%d %H:%M", localtime(&t));
    long d = (long)(difftime(time(NULL), t) / 86400);
    char ago[64];
    if (d <= 0) snprintf(ago, sizeof ago, "%s", ui_tr("today"));
    else if (d == 1) snprintf(ago, sizeof ago, "%s", ui_tr("yesterday"));
    else snprintf(ago, sizeof ago, ui_tr("%ld days ago"), d);
    snprintf(when, sizeof when, "%s  \xc2\xb7  %s", date, ago);
    float ww = font->CalcTextSizeA(small, FLT_MAX, 0, when).x;
    dl->AddText(font, small, ImVec2(right - ww, y + (big - small) * 0.5f), sub, when);
    dl->AddText(font, big, ImVec2(x, y), white, online_fit(font, big, sl.name, right - x - ww - 16 * s, cut, sizeof cut));
    y += big + 5 * s;
    if (si) {
        char money[24], digits[16];
        int k = snprintf(digits, sizeof digits, "%u", si->money), w = 0;
        for (int i = 0; i < k && w + 2 < (int)sizeof money; i++) {
            if (i && (k - i) % 3 == 0) money[w++] = ' ';
            money[w++] = digits[i];
        }
        money[w] = 0;
        int hours = (int)(si->played / 3600), mins = ((int)si->played % 3600) / 60;
        snprintf(line, sizeof line, "%s %s  \xc2\xb7  ID %06u  \xc2\xb7  %s %dh %02dm  \xc2\xb7  %s %s", ui_tr("Trainer"),
                 si->trainer[0] ? si->trainer : "-", si->id, ui_tr("Play time"), hours, mins, ui_tr("Money"), money);
        dl->AddText(font, small, ImVec2(x, y), accent, online_fit(font, small, line, right - x, cut, sizeof cut));
        y += small + 4 * s;
        if (si->party_n) {
            std::string team = std::string(ui_tr("Team")) + ": ";
            for (int k = 0; k < si->party_n; k++) {
                char one[64];
                snprintf(one, sizeof one, "%s%s Lv. %u", k ? "  \xc2\xb7  " : "", si->party[k].egg ? ui_tr("Egg") : si->party[k].name,
                         si->party[k].level);
                team += one;
            }
            dl->AddText(font, small, ImVec2(x, y), gold, online_fit(font, small, team.c_str(), right - x, cut, sizeof cut));
        } else dl->AddText(font, small, ImVec2(x, y), sub, ui_tr("No Pokémon yet"));
    }
    dl->PopClipRect();
}

// The online save is chosen once: a new online game (recommended), or one of the player's saves made the online one. Nothing
// is converted without this choice and the warning in it: Lumiose Online checks a save for anything done to it outside online
// play, and the save is only ever started online from then on (saves.h).
static void online_pick_popup(float s) {
    static SaveSlot slots[SAVE_SLOTS_MAX];  // the saves that can become the online one (offline, with progress)
    static int n, mode, pick;               // mode 0: a new online game, 1: one of them
    ImVec2 ds = ImGui::GetIO().DisplaySize;
    if (g_ou_pick_open) {
        SaveSlot all[SAVE_SLOTS_MAX];
        int total = saves_list(all, SAVE_SLOTS_MAX);
        n = 0;
        for (int i = 0; i < total; i++)
            if (!all[i].online && all[i].played) slots[n++] = all[i];
        mode = 0, pick = n ? 0 : -1;
        ImGui::OpenPopup("##online_pick");
        g_ou_pick_open = false;
    }
    ImGui::SetNextWindowPos(ImVec2(ds.x * 0.5f, ds.y * 0.5f), ImGuiCond_Always, ImVec2(0.5f, 0.5f));
    ImGui::SetNextWindowSize(ImVec2(fminf(ds.x * 0.94f, 760 * s), fminf(ds.y * 0.94f, 700 * s)));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(28 * s, 24 * s));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowRounding, 16 * s);
    ImGui::PushStyleColor(ImGuiCol_PopupBg, ImVec4(0.04f, 0.07f, 0.14f, 1));
    bool open = ImGui::BeginPopupModal("##online_pick", NULL, ImGuiWindowFlags_NoTitleBar |
                                       ImGuiWindowFlags_NoResize | ImGuiWindowFlags_NoMove);
    ImGui::PopStyleColor();
    ImGui::PopStyleVar(2);
    if (!open) return;
    ImGui::PushFont(g_font_small);
    ImGui::SetWindowFontScale(0.82f);
    ImGui::TextColored(ImVec4(0.28f, 0.84f, 1, 1), "%s", ui_tr("Choose your online save"));
    ImGui::Dummy(ImVec2(0, 10 * s));
    if (ImGui::RadioButton(ui_tr("New online game (recommended)"), mode == 0)) mode = 0;
    ImGui::BeginDisabled(!n);
    if (ImGui::RadioButton(ui_tr("Use one of my saves as the online save"), mode == 1)) mode = 1;
    ImGui::EndDisabled();
    if (mode == 1) {
        float rowh = ImGui::GetFontSize() * 4.5f;
        ImGui::BeginChild("##online_pick_list", ImVec2(0, fminf(rowh * 3.3f, ImGui::GetContentRegionAvail().y * 0.55f)), true);
        for (int i = 0; i < n; i++) {
            ImGui::PushID(i);
            ImVec2 a = ImGui::GetCursorScreenPos();
            float w = ImGui::GetContentRegionAvail().x;
            if (ImGui::Selectable("##slot", false, 0, ImVec2(w, rowh - 4 * s))) pick = i;
            online_pick_row(slots[i], a, ImVec2(a.x + w, a.y + rowh - 4 * s), s, pick == i, ImGui::IsItemHovered());
            ImGui::PopID();
        }
        ImGui::EndChild();
    } else ImGui::Dummy(ImVec2(0, 8 * s));
    ImGui::Dummy(ImVec2(0, 6 * s));
    ImGui::BeginChild("##online_pick_text", ImVec2(0, -60 * s), false);
    ImGui::PushTextWrapPos(0);
    ImGui::PushStyleColor(ImGuiCol_Text, ImVec4(1.0f, 0.72f, 0.25f, 1));
    ImGui::TextWrapped("%s", ui_tr("WARNING: once this save is used online, it can no longer be played offline!"));
    ImGui::Dummy(ImVec2(0, 8 * s));
    ImGui::TextWrapped("%s", ui_tr("Any action used to get around the block and make progress in the game offline may get you banned from Lumiose Online!"));
    ImGui::Dummy(ImVec2(0, 8 * s));
    ImGui::TextWrapped("%s", ui_tr("The save will be checked: any tampering with it will get you banned from Lumiose Online!"));
    ImGui::PopStyleColor();
    ImGui::PopTextWrapPos();
    ImGui::EndChild();
    ImGui::Dummy(ImVec2(0, 10 * s));
    float bw = 200 * s, gap = 16 * s;
    ImGui::SetCursorPosX((ImGui::GetWindowWidth() - 2 * bw - gap) * 0.5f);
    bool back = ui_button(ui_tr("Cancel"), ImVec2(bw, 38 * s)) || ImGui::IsKeyPressed(ImGuiKey_Escape, false) ||
                ImGui::IsKeyPressed(ImGuiKey_GamepadFaceRight, false);
    ImGui::SameLine(0, gap);
    bool go = ui_button(mode == 1 ? ui_tr("Use as online save") : ui_tr("Play online"), ImVec2(bw, 38 * s)) && (mode == 0 || pick >= 0);
    ImGui::PopFont();
    if (back || go) ImGui::CloseCurrentPopup();
    ImGui::EndPopup();
    if (!go) return;
    char id[SAVE_NAME_MAX + 1] = "";
    bool ok = false;
    if (mode == 0) {
        for (int k = 1; k <= 9 && !ok; k++) {  // (a free name: "Online game", "Online game 2", ...)
            char name[48];
            if (k == 1) snprintf(name, sizeof name, "Online game"); else snprintf(name, sizeof name, "Online game %d", k);
            ok = saves_create_online(name, id);
        }
    } else {
        snprintf(id, sizeof id, "%s", slots[pick].id);
        if (!id[0]) {  // (the original save/ moves into a slot of its own first: an empty id would mean "none chosen")
            for (int k = 1; k <= 9 && !ok; k++) {
                char name[48];
                if (k == 1) snprintf(name, sizeof name, "Main save online"); else snprintf(name, sizeof name, "Main save online %d", k);
                ok = saves_rename("", name, id);
            }
        } else ok = true;
        ok = ok && saves_set_online(id);
    }
    if (!ok) { g_ou_note = "Could not make the online save."; return; }
    snprintf(g_settings.online_save, sizeof g_settings.online_save, "%s", id);
    if (!strcmp(g_settings.save_slot, id) || mode == 1) g_settings.save_slot[0] = 0;  // (the offline CONTINUE picks another one)
    settings_save();
    online_proceed();
}
#endif

// "Prepare all shaders": a badge under the catalog's (green check: done and still good for this MonZaMac, macOS, GPU and
// game files; yellow triangle: not done or out of date), and what clicking it says. Compile starts the game, which
// precompiles first (the translator needs the running game's memory window); Cancel closes it.
static void precompile_badge(float s) {
#ifdef __APPLE__
    static PrecompileState state = PRECOMPILE_NOT_DONE;
    static char reason[160] = "Not done yet.";
    static double checked_at = -10;
    double now = ImGui::GetTime();
    if (now - checked_at > 1.5 || g_precompile_test) {  // (a few stat calls and a device lookup: not every frame)
        checked_at = now;
        state = precompile_state(g_root.c_str(), reason, sizeof reason);
        if (getenv("LARECOMP_PRECOMPILE_STATUS_TEST")) state = (PrecompileState)atoi(getenv("LARECOMP_PRECOMPILE_STATUS_TEST"));
    }
    bool good = state == PRECOMPILE_CURRENT;
    ImVec2 ds = ImGui::GetIO().DisplaySize, saved = ImGui::GetCursorScreenPos();
    ImFont *font = g_font_small;
    float fs = 24 * s, h = 40 * s, w = font->CalcTextSizeA(fs, FLT_MAX, 0, ui_tr("All shaders")).x + 24 * s * 2 + 32 * s;
    ImVec2 p(g_legal_right - w, (g_hdr_h - h) * 0.5f), q(p.x + w, p.y + h);
    g_legal_right = p.x - 12 * s;  // (a header chip like the legal notice's; its state is the icon)
    ImGui::SetCursorScreenPos(p);
    bool clicked = ImGui::InvisibleButton("##precompile-badge", ImVec2(w, h), ImGuiButtonFlags_EnableNav);
    bool hot = ImGui::IsItemHovered() || ImGui::IsItemFocused();
    ImDrawList *dl = ImGui::GetWindowDrawList();
    nav_chip(dl, p, q, hot, s, true);
    ImVec2 c(p.x + 34 * s, p.y + h * 0.5f);
    if (good) {
        dl->AddCircleFilled(c, 11 * s, IM_COL32(125, 229, 165, 255));
        ui_check(dl, c, 11 * s, IM_COL32(17, 25, 40, 255));
    } else {
        dl->AddTriangleFilled(ImVec2(c.x, c.y - 10 * s), ImVec2(c.x + 11 * s, c.y + 9 * s), ImVec2(c.x - 11 * s, c.y + 9 * s),
                              IM_COL32(255, 195, 85, 255));
        dl->AddLine(ImVec2(c.x, c.y - 4.5f * s), ImVec2(c.x, c.y + 2.5f * s), IM_COL32(17, 25, 40, 255), 2 * s);
        dl->AddCircleFilled(ImVec2(c.x, c.y + 5.5f * s), 1.1f * s, IM_COL32(17, 25, 40, 255));
    }
    dl->AddText(font, fs, ImVec2(p.x + 24 * s + 32 * s, p.y + (h - fs) * 0.5f), IM_COL32(238, 244, 255, 255), ui_tr("All shaders"));
    if (ImGui::IsItemHovered())
        ImGui::SetTooltip(ui_tr("Compile every shader of the game before you play (%s)"),
                          ui_tr(good ? "precompiled" : state == PRECOMPILE_OUTDATED ? "out of date" : "not done yet"));
    ImGui::SetCursorScreenPos(saved);
    static const char *cleared;  // what "Clear shader cache" answered, until the window closes
    if (clicked || g_precompile_test) { ImGui::OpenPopup("##precompile"); g_precompile_test = false; cleared = NULL; }

    ImGui::SetNextWindowPos(ImVec2(ds.x * 0.5f, ds.y * 0.5f), ImGuiCond_Always, ImVec2(0.5f, 0.5f));
    ImGui::SetNextWindowSize(ImVec2(fminf(ds.x * 0.92f, 840 * s), fminf(ds.y * 0.92f, 450 * s)));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(28 * s, 24 * s));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowRounding, 16 * s);
    ImGui::PushStyleColor(ImGuiCol_PopupBg, ImVec4(0.04f, 0.07f, 0.14f, 1));
    bool open = ImGui::BeginPopupModal("##precompile", NULL, ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoResize | ImGuiWindowFlags_NoMove);
    ImGui::PopStyleColor();
    ImGui::PopStyleVar(2);
    if (!open) return;
    ImGui::PushFont(g_font_small);
    ImGui::SetWindowFontScale(0.82f);
    ImGui::TextColored(ImVec4(0.28f, 0.84f, 1, 1), "%s", ui_tr("Prepare all shaders"));
    ImGui::Dummy(ImVec2(0, 10 * s));
    ImGui::TextColored(good ? ImVec4(0.49f, 0.9f, 0.65f, 1) : ImVec4(1, 0.79f, 0.39f, 1), "%s", ui_tr(cleared ? cleared : reason));
    ImGui::Dummy(ImVec2(0, 8 * s));
    ImGui::BeginChild("##precompile_text", ImVec2(0, -68 * s), false);
    ImGui::PushTextWrapPos(0);
    ImGui::TextWrapped("%s", ui_tr("Compiles every graphics program of the game now, on your Mac, so most scenes load without the stalls "
                       "of a first visit. Some variants can still compile when first used."));
    ImGui::Dummy(ImVec2(0, 10 * s));
    ImGui::TextWrapped("%s", ui_tr("Time: several minutes (about 5 on a 10-core M5, longer elsewhere), using every CPU core: the Mac gets "
                       "warm. You can stop any time; what was compiled is kept."));
    ImGui::TextWrapped("%s", ui_tr("Space: about 400 MB in Metal's shader cache and 120 MB of temporary files, deleted at the end."));
    ImGui::Dummy(ImVec2(0, 10 * s));
    ImGui::TextWrapped("%s", ui_tr("Nothing is uploaded. It starts the game, which does this, then comes back here. Redo it when MonZaMac, macOS, your GPU "
                       "or the game files change: the badge turns yellow then."));
    bool can_clear = !g_game_booted;  // (a game started in this process has those files open)
    if (can_clear) {
        ImGui::Dummy(ImVec2(0, 10 * s));
        ImGui::TextWrapped("%s", ui_tr("If the game stays on the loading screen, clear the shader cache. Saves are not touched; the first minutes can stutter."));
    }
    ImGui::PopTextWrapPos();
    ImGui::EndChild();
    ImGui::Dummy(ImVec2(0, 10 * s));
    float bw = 250 * s, gap = 16 * s;
    int buttons = can_clear ? 3 : 2;
    ImGui::SetCursorPosX((ImGui::GetWindowWidth() - buttons * bw - (buttons - 1) * gap) * 0.5f);
    if (ui_button(good ? ui_tr("Compile again") : ui_tr("Compile all shaders"), ImVec2(bw, 42 * s))) {
        g_settings.precompile_request = true; g_precompile_go = true; ImGui::CloseCurrentPopup();
    }
    ImGui::SameLine(0, gap);
    if (can_clear) {
        if (ui_button(ui_tr("Clear shader cache"), ImVec2(bw, 42 * s)))
            cleared = shader_cache_clear("cache") ? "Shader cache cleared." : "Couldn't clear the shader cache.";
        ImGui::SameLine(0, gap);
    }
    if (ui_button(ui_tr("Cancel"), ImVec2(bw, 42 * s)) || ImGui::IsKeyPressed(ImGuiKey_Escape, false) ||
        ImGui::IsKeyPressed(ImGuiKey_GamepadFaceRight, false)) ImGui::CloseCurrentPopup();
    ImGui::PopFont();
    ImGui::EndPopup();
#endif
}

// The first PLAY ever (settings.menu_tip_seen): a note on opening the MonZaMac menu in game (it isn't obvious),
// OK starts the game. Returns true once OK is pressed.
static bool g_tip_test;  // (LARECOMP_LAUNCHER_SHOT=<frame>:tip)
// First PLAY ever, before the menu note: authentic 16:9 or the unlocked (fill the window) aspect ratio.
static bool aspect_prompt(float s) {
    bool done = false;
    ImVec2 ds = ImGui::GetIO().DisplaySize;
    ImGui::SetNextWindowPos(ImVec2(ds.x * 0.5f, ds.y * 0.5f), ImGuiCond_Always, ImVec2(0.5f, 0.5f));
    ImGui::SetNextWindowSize(ImVec2(fminf(ds.x * 0.8f, 760 * s), 0));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(36 * s, 28 * s));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowRounding, 16 * s);
    ImGui::PushStyleColor(ImGuiCol_PopupBg, ImVec4(0.03f, 0.04f, 0.05f, 0.94f));
    bool open = ImGui::BeginPopupModal("##aspect", NULL, ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoResize |
                                       ImGuiWindowFlags_NoMove | ImGuiWindowFlags_AlwaysAutoResize);
    ImGui::PopStyleColor();
    ImGui::PopStyleVar(2);
    if (open) {
        ImGui::SetWindowFontScale(1.25f);
        ImGui::PushTextWrapPos(0);
        ImGui::TextUnformatted(ui_tr("How would you like to play?"));
        ImGui::Spacing();
        ImGui::TextDisabled("%s", ui_tr("You can change this any time in Settings."));
        ImGui::PopTextWrapPos();
        ImGui::Dummy(ImVec2(0, 14 * s));
        float bw = 300 * s, gap = 20 * s;
        ImGui::SetCursorPosX((ImGui::GetWindowWidth() - 2 * bw - gap) * 0.5f);
        int pick = -1;
        ImGui::SetItemDefaultFocus();
        if (ui_button(ui_tr("Authentic 16:9"), ImVec2(bw, 44 * s))) pick = ASPECT_ORIGINAL;
        ImGui::SameLine(0, gap);
        if (ui_button(ui_tr("Unlocked (fill the screen)"), ImVec2(bw, 44 * s))) pick = ASPECT_UNLOCKED;
        if (pick >= 0) {
            g_settings.aspect = pick;
            g_settings.aspect_asked = true;
            settings_save();
            ImGui::CloseCurrentPopup();
            done = true;
        }
        ImGui::EndPopup();
    }
    return done;
}

static bool menu_tip(float s) {
    bool go = false;
    ImVec2 ds = ImGui::GetIO().DisplaySize;
    ImGui::SetNextWindowPos(ImVec2(ds.x * 0.5f, ds.y * 0.5f), ImGuiCond_Always, ImVec2(0.5f, 0.5f));
    ImGui::SetNextWindowSize(ImVec2(fminf(ds.x * 0.8f, 760 * s), 0));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(36 * s, 28 * s));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowRounding, 16 * s);
    ImGui::PushStyleColor(ImGuiCol_PopupBg, ImVec4(0.03f, 0.04f, 0.05f, 0.94f));
    bool open = ImGui::BeginPopupModal("##menutip", NULL, ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoResize |
                                       ImGuiWindowFlags_NoMove | ImGuiWindowFlags_AlwaysAutoResize);
    ImGui::PopStyleColor();
    ImGui::PopStyleVar(2);
    if (open) {
        ImGui::SetWindowFontScale(1.25f);
        // the controller's home button first (what players reach for: the PS button on a DualSense), the combo second
        static const char *const home[] = {"Home button", "Xbox button", "PlayStation button"};  // (bind_label_family)
        static const char *const pad[] = {"Minus + Plus", "View + Menu", "Create + Options"};
        ImGui::PushTextWrapPos(0);
        ImGui::TextUnformatted(ui_tr("MonZaMac has its own menu for settings, controls, graphics and more."));
        ImGui::Spacing();
        int fam = bind_label_family() % 3;
        ImGui::Text(ui_tr("Open it in game with F1 or Esc, or on a controller with the %s (or %s together)."), ui_tr(home[fam]), ui_tr(pad[fam]));
        ImGui::PopTextWrapPos();
        ImGui::Dummy(ImVec2(0, 14 * s));
        ImGui::SetCursorPosX((ImGui::GetWindowWidth() - 180 * s) * 0.5f);
        ImGui::SetItemDefaultFocus();
        if (ui_button(ui_tr("OK"), ImVec2(180 * s, 44 * s)) || ImGui::IsKeyPressed(ImGuiKey_Enter) ||
            ImGui::IsKeyPressed(ImGuiKey_GamepadFaceDown)) {
            g_settings.menu_tip_seen = true;
            settings_save();
            ImGui::CloseCurrentPopup();
            go = true;
        }
        ImGui::EndPopup();
    }
    return go;
}

// Start-screen text: a soft drop shadow, then the text with a top-to-bottom colour gradient (top == bottom: flat)
static void text_fx(ImDrawList *dl, ImFont *font, float size, ImVec2 p, ImU32 top, ImU32 bottom, const char *t,
                    float shadow) {
    if (shadow > 0)
        for (float d : {shadow, shadow * 0.5f}) dl->AddText(font, size, ImVec2(p.x + d, p.y + d), IM_COL32(4, 8, 30, 110), t);
    int v0 = dl->VtxBuffer.Size;
    dl->AddText(font, size, p, top, t);
    if (top == bottom) return;
    float y0 = p.y + size * 0.2f, y1 = p.y + size * 0.85f;
    for (int i = v0; i < dl->VtxBuffer.Size; i++) {
        float f = (dl->VtxBuffer[i].pos.y - y0) / (y1 - y0);
        f = f < 0 ? 0 : f > 1 ? 1 : f;
        ImVec4 a = ImGui::ColorConvertU32ToFloat4(top), b = ImGui::ColorConvertU32ToFloat4(bottom);
        dl->VtxBuffer[i].col = ImGui::ColorConvertFloat4ToU32(ImVec4(a.x + (b.x - a.x) * f, a.y + (b.y - a.y) * f,
                                                                     a.z + (b.z - a.z) * f, a.w + (b.w - a.w) * f));
    }
}

// A four-point sparkle (PLAY's twinkle): k = 0..1 grows and fades it
static void sparkle(ImDrawList *dl, ImVec2 c, float r, float k, float spin) {
    if (k <= 0) return;
    ImVec2 pts[8];
    for (int i = 0; i < 8; i++) {
        float a = spin + i * 3.14159265f / 4, rr = (i & 1 ? r * 0.22f : r) * k;
        pts[i] = ImVec2(c.x + cosf(a) * rr, c.y + sinf(a) * rr);
    }
    dl->AddCircleFilled(c, r * 0.55f * k, IM_COL32(255, 230, 150, (int)(60 * k)));  // soft glow
    dl->AddConvexPolyFilled(pts, 8, IM_COL32(255, 248, 215, (int)(235 * k)));
}

// split .. split_end: that part of the label in its own colour
static bool menu_item(const char *label, bool enabled, bool *hovered = NULL, const char *split = NULL, ImU32 col2 = 0,
                      const char *split_end = NULL) {
    ImGui::PushFont(g_menu_small ? g_font_small : g_font_menu);
    ImGui::BeginDisabled(!enabled);
    ImVec2 at = ImGui::GetCursorScreenPos();
    // (the ID from the label's fixed part: PLAY's changes with the seed shown, and a new ID loses the selection)
    ImGui::PushID(label, split ? split : label + strlen(label));
    ImVec2 sz = ImGui::CalcTextSize(split ? label : ui_tr(label));
    // (EnableNav: otherwise an InvisibleButton can't be reached with the d-pad / arrow keys - ImGui 1.91)
    ImGui::PushStyleColor(ImGuiCol_NavCursor, ImVec4(0, 0, 0, 0));  // (the hover band shows the selection, no box)
    bool clicked = ImGui::InvisibleButton("##b", ImVec2(sz.x + 40, sz.y + 6), ImGuiButtonFlags_EnableNav);
    ImGui::PopStyleColor();
    bool hot = ImGui::IsItemFocused() || ImGui::IsItemHovered();
    ImGui::PopID();
    if (hovered) *hovered = hot;
    ImU32 col = !enabled ? IM_COL32(170, 175, 200, 140) : hot ? IM_COL32(72, 214, 255, 255) : IM_COL32(250, 250, 255, 255);
    ImDrawList *dl = ImGui::GetWindowDrawList();
    if (hot && enabled) {  // a shadow band behind the item (like the version corner's), feathered, with a warm glow
        float x0 = ImGui::GetWindowPos().x, x1 = at.x + sz.x * 0.75f, x2 = at.x + sz.x + sz.y * 3.5f;
        float f = sz.y * 0.22f, y0 = at.y - f * 0.4f, y1 = y0 + f, y3 = at.y + sz.y + f * 0.2f, y2 = y3 - f;
        ImU32 c = IM_COL32(6, 10, 34, 150), g = IM_COL32(80, 170, 255, 34), n = IM_COL32(6, 10, 34, 0), ng = IM_COL32(80, 170, 255, 0);
        for (int pass = 0; pass < 2; pass++) {  // dark band, then the glow over it
            ImU32 a = pass ? g : c, z = pass ? ng : n;
            dl->AddRectFilledMultiColor(ImVec2(x0, y1), ImVec2(x1, y2), a, a, a, a);
            dl->AddRectFilledMultiColor(ImVec2(x1, y1), ImVec2(x2, y2), a, z, z, a);
            dl->AddRectFilledMultiColor(ImVec2(x0, y0), ImVec2(x1, y1), z, z, a, a);  // (feathered top / bottom)
            dl->AddRectFilledMultiColor(ImVec2(x1, y0), ImVec2(x2, y1), z, z, z, a);
            dl->AddRectFilledMultiColor(ImVec2(x0, y2), ImVec2(x1, y3), a, a, z, z);
            dl->AddRectFilledMultiColor(ImVec2(x1, y2), ImVec2(x2, y3), a, z, z, z);
        }
    }
    ImU32 col_b = hot && enabled ? IM_COL32(60, 150, 255, 255) : col;
    if (split && enabled) {
        std::string head(label, split - label);
        text_fx(dl, ImGui::GetFont(), ImGui::GetFontSize(), at, col, col_b, head.c_str(), sz.y * 0.05f);
        std::string mid = split_end ? std::string(split, split_end - split) : std::string(split);
        ImVec2 p2(at.x + ImGui::CalcTextSize(label, split).x, at.y);
        text_fx(dl, ImGui::GetFont(), ImGui::GetFontSize(), p2, col2, col2, mid.c_str(), sz.y * 0.05f);
        if (split_end)
            text_fx(dl, ImGui::GetFont(), ImGui::GetFontSize(), ImVec2(at.x + ImGui::CalcTextSize(label, split_end).x, at.y),
                    col, col, split_end, sz.y * 0.05f);
    } else
        text_fx(dl, ImGui::GetFont(), ImGui::GetFontSize(), at, col, col_b, ui_tr(label), enabled ? sz.y * 0.05f : 0);
    if (g_menu_gap >= 0) ImGui::Dummy(ImVec2(0, sz.y * g_menu_gap));  // line spacing
    else ImGui::SetCursorPosY(ImGui::GetCursorPosY() + sz.y * g_menu_gap);  // (tighter than the font's line height)
    ImGui::EndDisabled();
    ImGui::PopFont();
    return clicked;
}

// Controllers, as in the in-game menu (runtime/ui/menu.mm): read straight from SDL, Nintendo layout - the right face
// button (A) confirms, the bottom one (B) goes back; d-pad / left stick move. (ImGui's own SDL gamepad handling is
// switched off: it used the Xbox layout and, per the user, didn't work on the start screen.)
static ImGuiKey launcher_pad_key(Uint8 b) {
    switch (b) {
    case SDL_GAMEPAD_BUTTON_EAST: return ImGuiKey_GamepadFaceDown;   // A: activate
    case SDL_GAMEPAD_BUTTON_SOUTH: return ImGuiKey_GamepadFaceRight; // B: back
    case SDL_GAMEPAD_BUTTON_NORTH: return ImGuiKey_GamepadFaceUp;
    case SDL_GAMEPAD_BUTTON_WEST: return ImGuiKey_GamepadFaceLeft;
    case SDL_GAMEPAD_BUTTON_DPAD_UP: return ImGuiKey_GamepadDpadUp;
    case SDL_GAMEPAD_BUTTON_DPAD_DOWN: return ImGuiKey_GamepadDpadDown;
    case SDL_GAMEPAD_BUTTON_DPAD_LEFT: return ImGuiKey_GamepadDpadLeft;
    case SDL_GAMEPAD_BUTTON_DPAD_RIGHT: return ImGuiKey_GamepadDpadRight;
    case SDL_GAMEPAD_BUTTON_LEFT_SHOULDER: return ImGuiKey_GamepadL1;
    case SDL_GAMEPAD_BUTTON_RIGHT_SHOULDER: return ImGuiKey_GamepadR1;
    case SDL_GAMEPAD_BUTTON_START: return ImGuiKey_GamepadStart;
    case SDL_GAMEPAD_BUTTON_BACK: return ImGuiKey_GamepadBack;
    default: return ImGuiKey_None;
    }
}

static void launcher_pad_open_all(void) {
    int n = 0;
    SDL_JoystickID *ids = SDL_GetGamepads(&n);
    for (int i = 0; ids && i < n; i++) SDL_OpenGamepad(ids[i]);
    SDL_free(ids);
}

// true when the event was a controller event (handled here)
static bool launcher_pad_event(const SDL_Event &e) {
    ImGuiIO &io = ImGui::GetIO();
    switch (e.type) {
    case SDL_EVENT_GAMEPAD_ADDED:
        SDL_OpenGamepad(e.gdevice.which);
        io.BackendFlags |= ImGuiBackendFlags_HasGamepad;
        return true;
    case SDL_EVENT_GAMEPAD_BUTTON_DOWN: case SDL_EVENT_GAMEPAD_BUTTON_UP: {
        ImGuiKey k = launcher_pad_key(e.gbutton.button);
        if (k != ImGuiKey_None) io.AddKeyEvent(k, e.type == SDL_EVENT_GAMEPAD_BUTTON_DOWN);
        return true;
    }
    case SDL_EVENT_GAMEPAD_AXIS_MOTION: {
        float v = e.gaxis.value / 32767.0f;
        // the left stick also works as the d-pad (ImGui moves between items with the d-pad only; the stick scrolls):
        // pressed past half way, released under 0.3
        if (e.gaxis.axis == SDL_GAMEPAD_AXIS_LEFTX || e.gaxis.axis == SDL_GAMEPAD_AXIS_LEFTY) {
            static bool held[4];  // left, right, up, down
            bool x = e.gaxis.axis == SDL_GAMEPAD_AXIS_LEFTX;
            int neg = x ? 0 : 2, pos = neg + 1;
            const ImGuiKey keys[4] = {ImGuiKey_GamepadDpadLeft, ImGuiKey_GamepadDpadRight, ImGuiKey_GamepadDpadUp,
                                      ImGuiKey_GamepadDpadDown};
            for (int i : {neg, pos}) {
                float m = i == neg ? -v : v;
                bool now = held[i] ? m > 0.3f : m > 0.5f;
                if (now != held[i]) { held[i] = now; io.AddKeyEvent(keys[i], now); }
            }
        }
        if (e.gaxis.axis == SDL_GAMEPAD_AXIS_LEFTX) {
            io.AddKeyAnalogEvent(ImGuiKey_GamepadLStickLeft, v < -0.3f, v < -0.3f ? -v : 0);
            io.AddKeyAnalogEvent(ImGuiKey_GamepadLStickRight, v > 0.3f, v > 0.3f ? v : 0);
        } else if (e.gaxis.axis == SDL_GAMEPAD_AXIS_LEFTY) {
            io.AddKeyAnalogEvent(ImGuiKey_GamepadLStickUp, v < -0.3f, v < -0.3f ? -v : 0);
            io.AddKeyAnalogEvent(ImGuiKey_GamepadLStickDown, v > 0.3f, v > 0.3f ? v : 0);
        }
        return true;
    }
    default: return false;
    }
}

// Returns when PLAY is chosen (seed stored in g_settings.rando_seed); QUIT exits.
// Settings' first tab, on the start screen only: the extracted game files (size, delete) and the user's own Switch
// fonts (import / back to the substitute)
// Open a folder in Finder / Explorer (relative paths are in the data root, the working directory)
static void reveal_folder(const std::string &dir) {
    std::string path = dir;
    bool abs = !path.empty() && (path[0] == '/' || path[0] == '\\' || (path.size() > 1 && path[1] == ':'));
    if (!abs) path = std::string(rt_data_root()) + "/" + path;
    std::string url = "file://";
    if (path[0] != '/') url += "/";  // (Windows: file:///C:/...)
    for (char ch : path) {
        if (ch == '\\') ch = '/';
        if (ch == ' ') url += "%20";
        else if (ch == '%') url += "%25";
        else if (ch == '#') url += "%23";
        else url += ch;
    }
    SDL_OpenURL(url.c_str());
}

static SDL_Window *g_launcher_win;
static bool g_files_deleted;  // set here: the start screen goes back to setting the game files up
static void prelaunch_tab(float sc) {
    opt_begin("##prelaunch", ImGui::GetFontSize() / 34);  // (option rows with the description on the right, like Video / Audio)
    menu_language_rows();  // (first on the first page; the header flag does the same)
    opt_section("Game files");
    static double gb = -1;
    if (gb < 0) gb = rt_game_files_size(g_root.c_str()) / 1e9;
#ifdef _WIN32
    if (opt_button("Show in Explorer", "Open the folder holding MonZaMac's copy of the game files.")) reveal_folder(g_root);
#elif defined(__linux__)
    if (opt_button("Open folder", "Open the folder holding MonZaMac's copy of the game files.")) reveal_folder(g_root);
#else
    if (opt_button("Show in Finder", "Open the folder holding MonZaMac's copy of the game files.")) reveal_folder(g_root);
#endif
    static bool shot_del = getenv("LARECOMP_LAUNCHER_SHOT") && strstr(getenv("LARECOMP_LAUNCHER_SHOT"), ":askdelete");
    if (opt_button("Delete game files", "Deletes MonZaMac's copy of the game files. Saves, seeds and settings are kept, and your own game files are not touched.") || shot_del)
        ImGui::OpenPopup("##delfiles"), shot_del = false;  // (test: :askdelete)
    if (ImGui::BeginPopupModal("##delfiles", NULL, ImGuiWindowFlags_AlwaysAutoResize | ImGuiWindowFlags_NoTitleBar)) {
        ImGui::PushFont(g_font_menu);
        ImGui::TextColored(ImVec4(1, 0.72f, 0.4f, 1), "%s", ui_tr("Are you sure?"));
        ImGui::PopFont();
        ImGui::Text(ui_tr("This deletes MonZaMac's copy of the game files (%.1f GB)."), gb);
        ImGui::TextDisabled("%s", ui_tr("Saves, seeds and settings are kept. Your own game files aren't touched."));
        if (rt_dev_mode()) {  // (a source checkout: the files are the project's own extracted/)
            bool abs = !g_root.empty() && (g_root[0] == '/' || (g_root.size() > 1 && g_root[1] == ':'));
            std::string where = abs ? g_root : std::string(rt_data_root()) + "/" + g_root;
            ImGui::TextColored(ImVec4(1, 0.5f, 0.4f, 1), ui_tr("Dev checkout: this is %s"), where.c_str());
        }
        ImGui::Spacing();
        if (ui_button(ui_tr("Delete"), ImVec2(220 * sc, 0))) {
            bool ok = rt_remove_game_files(g_root.c_str());  // (runtime/paths.c: only what the extraction made)
            set_job(ok ? "Game files deleted." : "Could not delete the game files (not in MonZaMac's data folder?).", !ok);
            g_files_deleted = true, gb = -1;
            ImGui::CloseCurrentPopup();
        }
        ImGui::SameLine();
        ImGui::SetItemDefaultFocus();
        if (ui_button(ui_tr("Cancel"), ImVec2(220 * sc, 0)) || ImGui::IsKeyPressed(ImGuiKey_GamepadFaceRight, false) ||
            ImGui::IsKeyPressed(ImGuiKey_Escape, false))
            ImGui::CloseCurrentPopup();
        ImGui::EndPopup();
    }
    opt_section("Game font");
    import_fonts();
    bool fs = have_font(FONT_STD, 4), fe = have_font(FONT_EXT, 2);
    {
        char state[96];
        snprintf(state, sizeof state, "%s  \xc2\xb7  %s", ui_tr(fs ? "Text: imported" : "Text: substitute"), ui_tr(fe ? "Icons: imported" : "Icons: substitute"));  // (whole phrases: the words agree in gender and number)
        static SDL_DialogFileFilter font_f[] = {{"Switch fonts", "bfttf;ttf"}};
        font_f[0].name = ui_tr("Switch fonts");
        if (opt_action("Import fonts", state, "Fonts aren't included. For the original look, import your own copies of: nintendo_udsg-r_std_003.bfttf (text) and nintendo_ext_003.bfttf (button icons). .ttf versions with the same names work too.", true, false, true))
            SDL_ShowOpenFileDialog(picked_fonts, NULL, g_launcher_win, font_f, 1, NULL, true);
    }
    if ((fs || fe) && opt_button("Use substitute font", "Go back to the substitute fonts (Hiragino Sans for text).")) remove_fonts();
    opt_end();
    if (g_fonts_imported >= 0) ImGui::Text(ui_tr("Imported fonts: %d. Unrecognized files: %d. Active after the next game start."),
                                          g_fonts_imported, g_fonts_unrecognized);
    else if (!g_font_msg.empty()) ImGui::Text("%s", ui_tr(g_font_msg.c_str()));
}

// ---- the game files checked pack by pack (runtime/gamecheck.c): once per data.trpfs, in the background, a few seconds
static std::atomic<int> g_pack_state;  // 0 = not started, 1 = checking, 2 = done
static std::atomic<bool> g_pack_redo;  // the files changed while it ran: check again
static GameCheck g_pack;               // (valid when done)
static bool g_pack_fresh, g_pack_shown, g_pack_delete_failed;  // (this check has just run: the notice is for that, not for every start)
static void *pack_check_thread(void *) {
    GameCheck r;
    bool fresh = false;
    const char *test = getenv("LARECOMP_TEST_PACKCHECK");  // (test: "damaged" shows the notice without a damaged file)
    if (test && !strcmp(test, "damaged")) {
        memset(&r, 0, sizeof r);
        r.known = fresh = true, r.packs = 13181, r.damaged = 3;
        r.ids[0] = 0x0123456789abcdefull, r.ids[1] = 0xfedcba9876543210ull, r.ids[2] = 0x1ca32f998c45c23ull;
    } else if (!gamecheck_ensure(g_root.c_str(), &r, &fresh)) memset(&r, 0, sizeof r);
    g_pack = r;
    g_pack_fresh = fresh;
    g_pack_state = g_pack_redo.exchange(false) ? 0 : 2;
    return NULL;
}
static void pack_check_kick() {  // (every frame while the game is ready: only the first does anything)
    int none = 0;
    if (!g_pack_state.compare_exchange_strong(none, 1)) return;
    g_pack_shown = g_pack_delete_failed = false;
    pthread_t t;
    if (pthread_create(&t, NULL, pack_check_thread, NULL) == 0) pthread_detach(t);
    else g_pack_state = 2;
}
#ifdef LUMIOSE_ONLINE
// Online play needs the game data checked and the original: true when it is not (packs differ, or the file is not a known
// version at all); `pending`: the check has not finished.
static bool pack_gate(bool *pending) {
    int state = g_pack_state;
    *pending = state != 2;
    if (state != 2) return false;
    return !g_pack.known || g_pack.damaged != 0;
}
#endif
static void pack_check_reset() {  // (other game files: setup finished, or they were deleted)
    int done = 2;
    if (g_pack_state == 1) g_pack_redo = true;
    else g_pack_state.compare_exchange_strong(done, 0);
}

// A check that has just found damaged packs: a window like the legal notice, with the way out
static void pack_damaged_popup(float s) {
    if (g_pack_state == 2 && g_pack_fresh && g_pack.known && g_pack.damaged && !g_pack_shown) {
        ImGui::OpenPopup("##pack_damaged");
        g_pack_shown = true;
    }
    ImVec2 ds = ImGui::GetIO().DisplaySize;
    ImGui::SetNextWindowPos(ImVec2(ds.x * 0.5f, ds.y * 0.5f), ImGuiCond_Always, ImVec2(0.5f, 0.5f));
    ImGui::SetNextWindowSize(ImVec2(fminf(ds.x * 0.92f, 760 * s), fminf(ds.y * 0.9f, 430 * s)));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(28 * s, 24 * s));
    ImGui::PushStyleVar(ImGuiStyleVar_WindowRounding, 16 * s);
    ImGui::PushStyleColor(ImGuiCol_PopupBg, ImVec4(0.04f, 0.07f, 0.14f, 1));
    bool open = ImGui::BeginPopupModal("##pack_damaged", NULL, ImGuiWindowFlags_NoTitleBar | ImGuiWindowFlags_NoResize | ImGuiWindowFlags_NoMove);
    ImGui::PopStyleColor();
    ImGui::PopStyleVar(2);
    if (!open) return;
    ImGui::PushFont(g_font_small);
    ImGui::SetWindowFontScale(0.82f);
    ImGui::TextColored(ImVec4(1, 0.72f, 0.4f, 1), "%s", ui_tr("Your game files look damaged"));
    ImGui::Dummy(ImVec2(0, 12 * s));
    ImGui::BeginChild("##pack_text", ImVec2(0, -68 * s), false);
    ImGui::PushTextWrapPos(0);
    ImGui::TextWrapped(ui_tr("%u of %u parts of the game data differ from the original files of version 2.0.2."), g_pack.damaged, g_pack.packs);
    ImGui::Dummy(ImVec2(0, 10 * s));
    ImGui::TextWrapped("%s", ui_tr("This is usually a damaged download of the update, and the game crashes when it loads the damaged part. "
                       "Get the update again, from your own Switch or another download, then delete the game files and set them up again. "
                       "Saves, mods and settings are kept."));
    ImGui::Dummy(ImVec2(0, 10 * s));
    for (unsigned i = 0; i < g_pack.damaged && i < GAMECHECK_IDS; i++)
        ImGui::TextDisabled("%016llx", (unsigned long long)g_pack.ids[i]);  // (what a bug report can name; the game's log has them too)
    if (g_pack_delete_failed) {
        ImGui::Dummy(ImVec2(0, 10 * s));
        ImGui::TextColored(ImVec4(1, 0.5f, 0.4f, 1), "%s", ui_tr("Could not delete the game files (not in MonZaMac's data folder?)."));
    }
    ImGui::PopTextWrapPos();
    ImGui::EndChild();
    ImGui::Dummy(ImVec2(0, 10 * s));
    float bw = 280 * s, gap = 16 * s;
    ImGui::SetCursorPosX((ImGui::GetWindowWidth() - 2 * bw - gap) * 0.5f);
    if (ui_button(ui_tr("Delete game files"), ImVec2(bw, 42 * s))) {
        bool ok = rt_remove_game_files(g_root.c_str());  // (runtime/paths.c: only what the extraction made)
        if (ok) {
            set_job("Game files deleted.");
            g_files_deleted = true;
            pack_check_reset();
            ImGui::CloseCurrentPopup();
        } else g_pack_delete_failed = true;  // (still there: the window stays, with why)
    }
    ImGui::SameLine(0, gap);
    ImGui::SetItemDefaultFocus();
    if (ui_button(ui_tr("Play anyway"), ImVec2(bw, 42 * s)) || ImGui::IsKeyPressed(ImGuiKey_Escape, false) ||
        ImGui::IsKeyPressed(ImGuiKey_GamepadFaceRight, false)) ImGui::CloseCurrentPopup();
    ImGui::PopFont();
    ImGui::EndPopup();
}

// boot_fn: what starts the game (runtime/main.c). On PLAY it runs on a worker thread while this loop goes on drawing the loading
// screen, so the spinning ball keeps spinning; true is returned when it did (LARECOMP_BOOT_ON_MAIN=1: not, main boots as before).
extern "C" int g_launch_loading;  // runtime/nvn/metal.m: the cover over the window until the game's first frame
static std::atomic<bool> g_boot_done;
static void *launcher_boot_thread(void *arg) {
    auto *job = (std::pair<void (*)(const char *), const char *> *)arg;
    job->first(job->second);
    g_boot_done = true;
    return NULL;
}
extern "C" bool launcher_run(const char *root, void (*boot_fn)(const char *)) {
    bool boot_started = false;
    g_play_request = false;  // (a Play online from an earlier visit must not start a game as this one opens)
    pthread_t boot_thread;
    std::pair<void (*)(const char *), const char *> boot_job(boot_fn, root);
    g_root = root;
    g_ownership = false;
    g_start_screen = 1;
    static bool update_checked;  // (once per launch, not again after a "Title screen" reboot)
    if (!update_checked && !getenv("LARECOMP_NO_UPDATE_CHECK")) {
        update_checked = true;
        pthread_t t;
        if (pthread_create(&t, NULL, update_thread, NULL) == 0) {
            pthread_mutex_lock(&g_update_lock);
            g_update_started = true;
            pthread_mutex_unlock(&g_update_lock);
            pthread_detach(t);
        }
    }
    ui_window_init();
    SDL_Window *win = ui_window();
    input_mouse_release(win);  // (from a game session: relative mouse mode hides the cursor)
#ifdef __APPLE__
    // The file dialogs show hidden files: prod.keys is often in a hidden folder. Only this app's dialogs, not the Finder's.
    [[NSUserDefaults standardUserDefaults] registerDefaults:@{@"AppleShowAllFiles": @YES}];
#endif
    g_launcher_win = win;
#ifdef __APPLE__
    CAMetalLayer *layer = (__bridge CAMetalLayer *)ui_metal_layer();
    id<MTLDevice> dev = (__bridge id<MTLDevice>)ui_metal_device();
    id<MTLCommandQueue> queue = [dev newCommandQueue];
#else
    GpuDevice dev = NULL;
#endif

    IMGUI_CHECKVERSION();
    ImGuiContext *prev_ctx = ImGui::GetCurrentContext();  // the in-game menu's, when back here after a reboot
    ImGuiContext *ctx = ImGui::CreateContext();
    ImGui::SetCurrentContext(ctx);
    ImGuiIO &io = ImGui::GetIO();
    io.ConfigFlags |= ImGuiConfigFlags_NavEnableKeyboard | ImGuiConfigFlags_NavEnableGamepad;
    io.IniFilename = NULL;
    // fonts belong to this context: back here via "Title screen" (in-place reboot) the previous run's are gone with
    // its context, so load them again (a stale pointer here aborted in PushFont - user, 0.1 RC)
    g_font_small = g_font_menu = g_font_title = NULL;
    // Baloo 2 SemiBold (OFL, shipped: third_party/fonts/Baloo2) - rounded, game-like; it runs small, hence the sizes
    char baloo[1024];
    std::string own = rt_resource("Baloo2-SemiBold.ttf", "third_party/fonts/Baloo2/Baloo2-SemiBold.ttf", baloo, sizeof baloo) ? baloo : "";
    const char *fonts[] = {getenv("LARECOMP_LAUNCHER_FONT") ? getenv("LARECOMP_LAUNCHER_FONT") : "",  // (test)
                           own.c_str(), "fonts/nintendo_udsgr_std_003.ttf", "/System/Library/Fonts/Avenir Next.ttc",
                           "/System/Library/Fonts/Helvetica.ttc", "C:/Windows/Fonts/segoeui.ttf"};
    static const ImWchar ranges[] = {0x20, 0xFF, 0x2039, 0x203A, 0x2192, 0x2192, 0x2713, 0x2713, 0x25B8, 0x25B8, 0};  // + ‹ › → ✓ ▸
    for (const char *p : fonts) {
        if (g_font_menu || !*p || !file_exists(p)) continue;
        bool b2 = p == own.c_str() || getenv("LARECOMP_LAUNCHER_FONT");
        g_font_small = io.Fonts->AddFontFromFileTTF(p, 30 * (b2 ? 1.75f : 1), NULL, ranges);
        merge_name_fonts(io, 30 * (b2 ? 1.75f : 1));
        g_font_menu = io.Fonts->AddFontFromFileTTF(p, 52 * (b2 ? 1.85f : 1), NULL, ranges);
        merge_name_fonts(io, 52 * (b2 ? 1.85f : 1));
        g_font_title = io.Fonts->AddFontFromFileTTF(p, 92 * (b2 ? 2.3f : 1), NULL, ranges);
    }
    if (!g_font_menu) g_font_small = g_font_menu = g_font_title = io.Fonts->AddFontDefault();
    g_font_column_title = g_font_menu;
    ImGuiStyle &st = ImGui::GetStyle();
    st.Colors[ImGuiCol_Header] = ImVec4(0, 0, 0, 0);
    st.Colors[ImGuiCol_HeaderHovered] = ImVec4(1, 1, 1, 0.08f);
    st.Colors[ImGuiCol_HeaderActive] = ImVec4(1, 1, 1, 0.14f);
    st.Colors[ImGuiCol_NavCursor] = ImVec4(0.28f, 0.84f, 1.0f, 1);
    st.FrameRounding = st.WindowRounding = 10;
#ifdef __APPLE__
    ImGui_ImplSDL3_InitForMetal(win);
    ImGui_ImplMetal_Init(dev);
#else
    ImGui_ImplSDL3_InitForVulkan(win);
    vk_imgui_backend_init();
#endif
    ImGui_ImplSDL3_SetGamepadMode(ImGui_ImplSDL3_GamepadMode_Manual, NULL, 0);  // (controllers: launcher_pad_event)
    launcher_pad_open_all();
    io.BackendFlags |= ImGuiBackendFlags_HasGamepad;

#ifdef __APPLE__
    load_logo(dev);
#endif
    std::string status = check_game_files(g_root);
    if (!status.empty() && check_copied_files(g_root).empty()) g_import_mode = 1;
    if (status.empty()) load_background(dev);
    if (status.empty() && prompts_wanted()) make_prompts(false);  // (never made, or made for other bindings: aside, for the next start)
    Page page = status.empty() ? MAIN : SETUP;
    g_saves_first = 0;
    bool play = false;
    // LARECOMP_LAUNCHER_SHOT=<frame>[:<page>] (test): save build/launcher.png at that frame and exit; page: settings[:<tab>] / askdelete / setup / setup-error-update / saves / saves-import=<path>
    long shot_at = getenv("LARECOMP_LAUNCHER_SHOT") ? atol(getenv("LARECOMP_LAUNCHER_SHOT")) : 0, frame = 0;
    if (shot_at) {
#ifdef __APPLE__
        layer.framebufferOnly = NO;
#endif
        const char *pg = strchr(getenv("LARECOMP_LAUNCHER_SHOT"), ':');
        if (pg && (!strncmp(pg + 1, "settings", 8) || !strcmp(pg + 1, "askdelete"))) page = SETTINGS, menu_tabs_focus(true);
        if (pg && !strcmp(pg + 1, "setup")) page = SETUP;
        if (pg && !strcmp(pg + 1, "saves")) saves_screen_open(), page = SAVES;
        if (pg && !strncmp(pg + 1, "saves-import=", 13)) {
            void saves_screen_test_import(const char *src);
            saves_screen_open(), page = SAVES, saves_screen_test_import(pg + 14);
        }
        if (pg && !strcmp(pg + 1, "setup-error-update")) {
            page = SETUP;
            g_bad_input = "update";
            set_job("Game-file preparation didn't finish", true,
                    "This file is a 7z archive despite its .nsp name. Choose an uncompressed NSP or XCI game package.");
        }
        if (pg && !strncmp(pg + 1, "fail", 4)) page = SETUP, set_failure(atoi(pg + 5));  // (the failure messages)
        if (pg && !strncmp(pg + 1, "settings", 8) && pg[9] == ':') g_tab_request_ext = atoi(pg + 10);  // settings:<tab>
        if (pg && !strcmp(pg + 1, "delete")) page = SETUP, g_confirm_delete = true;
        if (pg && !strcmp(pg + 1, "legal")) page = MAIN, g_legal_test = true;
        if (pg && !strcmp(pg + 1, "precompile")) page = MAIN, g_precompile_test = true;
        if (pg && !strcmp(pg + 1, "tip")) g_settings.menu_tip_seen = false, g_tip_test = true;
        if (pg && !strcmp(pg + 1, "aspect")) g_settings.aspect_asked = g_settings.menu_tip_seen = false, g_tip_test = true;
    }

    static int runs;  // (test: =once - only the first time, so a "Title screen" reboot lands on the start screen)
    const char *ap = getenv("LARECOMP_LAUNCHER_AUTOPLAY");
    if (ap && status.empty() && !(runs && !strcmp(ap, "once"))) play = true;  // (test: PLAY at once)
    runs++;
    if (getenv("LARECOMP_LAUNCHER_IMPORT_BASE")) {
        g_base = getenv("LARECOMP_LAUNCHER_IMPORT_BASE");
        const char *update = getenv("LARECOMP_LAUNCHER_IMPORT_UPDATE"), *keys = getenv("LARECOMP_LAUNCHER_IMPORT_KEYS");
        g_update = update ? update : ""; g_keys = keys ? keys : "";
        g_import_mode = 0; g_ownership = getenv("LARECOMP_LAUNCHER_OWNERSHIP") != NULL;
        g_busy = true; extract_thread(NULL);
        fprintf(stderr, "[launcher] import: %s (%s) -> %s\n", g_job.c_str(), g_job_hint.c_str(),
                check_game_files(g_root).empty() ? "READY" : "NOT READY");
        exit(g_job_failed ? 1 : 0);
    }
    if (const char *nup = getenv("LARECOMP_LAUNCHER_IMPORT_NUP")) {  // (test) <file.nup>: set up, log, exit
        g_base = nup; g_import_mode = 2; g_ownership = getenv("LARECOMP_LAUNCHER_OWNERSHIP") != NULL;
        g_busy = true; extract_thread(NULL);
        fprintf(stderr, "[launcher] import: %s (%s) -> %s\n", g_job.c_str(), g_job_hint.c_str(),
                check_game_files(g_root).empty() ? "READY" : "NOT READY");
        exit(g_job_failed ? 1 : 0);
    }
    if (const char *t = getenv("LARECOMP_LAUNCHER_EXTRACT")) {  // (test) <folder>: set the game files up, log, exit
        g_src = t; g_import_mode = 1; g_ownership = getenv("LARECOMP_LAUNCHER_OWNERSHIP") != NULL;
        g_busy = true;
        extract_thread(NULL);
        fprintf(stderr, "[launcher] setup: %s -> %s\n", g_job.c_str(), check_game_files(g_root).empty() ? "READY" : "NOT READY");
        exit(0);
    }
    if (const char *t = getenv("LARECOMP_LAUNCHER_SETUP")) {  // (test) <folder>: Set up started on the start screen
        g_src = t; g_import_mode = 1; g_ownership = getenv("LARECOMP_LAUNCHER_OWNERSHIP") != NULL;
        g_busy = true;
        page = SETUP;
        pthread_t th;
        pthread_create(&th, NULL, extract_thread, NULL);
        pthread_detach(th);
    }
    if (getenv("LARECOMP_LAUNCHER_DELETE")) {  // (test) what DELETE GAME FILES does, logged; then the start screen
        double gb = rt_game_files_size(g_root.c_str()) / 1e9;
        bool ok = rt_remove_game_files(g_root.c_str());
        status = check_game_files(g_root);
        fprintf(stderr, "[launcher] delete %.1f GB: %s -> %s\n", gb, ok ? "ok" : "refused", status.c_str());
        if (!status.empty()) { g_bg = 0; page = SETUP; }
    }
    // The game files are there and only the game code is missing or older than this release (a release that changes what it
    // is built from needs it built again): rebuild it at once, as "Update game code" does, instead of waiting for a press.
    // The files were already set up with the ownership confirmation. Once per start: if it fails the page says why and the
    // button is still there. LARECOMP_NO_AUTO_REBUILD=1 turns it off.
    if (!status.empty() && check_copied_files(g_root).empty() && !shot_at && !getenv("LARECOMP_LAUNCHER_SETUP") &&
        !getenv("LARECOMP_LAUNCHER_DELETE") && !getenv("LARECOMP_NO_AUTO_REBUILD")) {
        g_import_mode = 1; g_src.clear(); g_ownership = true;
        g_busy = true;
        page = SETUP;
        pthread_t th;
        pthread_create(&th, NULL, extract_thread, NULL);
        pthread_detach(th);
    }
    const bool test_busy = getenv("LARECOMP_LAUNCHER_SHOT") && strstr(getenv("LARECOMP_LAUNCHER_SHOT"), ":extracting");
    Uint64 play_at = 0;  // when PLAY was pressed (ms): the screen fades to black with a spinning ball and "Starting..." before the game takes the window
    auto loading_ms = [&]() { return play_at ? (float)(SDL_GetTicks() - play_at) : 0.0f; };
    while (!play || !play_at || loading_ms() < 600 || (boot_started && !g_boot_done)) {  // (play_at: set at the top of the first pass after PLAY)
        if (g_play_request) play = true;
        if (play && !play_at && !g_play_request && g_game_booted == 2) {  // offline after an online game here: a new process
            settings_save();
            static const char *const online_env[] = {"LUMIOSE_TEST_MODULE", "LUMIOSE_TEST_LIBRARY", "LUMIOSE_TEST_NETWORK",
                                                     "LUMIOSE_TEST_SERVER", "LARECOMP_GAME_LIB"};
            for (const char *e : online_env) unsetenv(e);
            rt_online_env_restore();  // (the debug variables switched off for the online game: an offline one follows)
            setenv("LARECOMP_LOADING_COVER", "1", 1);
            setenv("LARECOMP_PLAY_SAVE", g_settings.save_slot, 1);
            char exe[4096];
            if (plat_exe_path(exe, sizeof exe)) {
                char *argv[] = {exe, (char *)g_root.c_str(), (char *)"--play", NULL};
                exec_under_cover(win, argv);
            }
        }
        if (play && !play_at) { play_at = SDL_GetTicks(); g_launch_loading = 1; ui_loading_cover_show(win, 0); }  // (the cover over the window, fading in, until the game's first frame: runtime/nvn/metal.m)
        if (play && getenv("LARECOMP_LOADING_LOG")) { static int n; if (n++ % 15 == 0) fprintf(stderr, "[loading] %.0f ms, boot %s\n", loading_ms(), g_boot_done ? "done" : boot_started ? "running" : "not started"); }
        if (play && !boot_started && boot_fn && !getenv("LARECOMP_BOOT_ON_MAIN") && loading_ms() >= 350) {  // (after the fade: the game starts behind it)
            g_boot_done = false;
            boot_started = pthread_create(&boot_thread, NULL, launcher_boot_thread, &boot_job) == 0;
        }
        menu_apply_window_requests(win);  // (the Video tab's Fullscreen)
        if (status.empty() && !play) pack_check_kick();
        if (g_files_deleted) {  // (Settings > Prelaunch deleted them)
            g_files_deleted = false;
            pack_check_reset();
            status = check_game_files(g_root);
            if (!status.empty()) { g_bg = 0; bind_capture_cancel(); settings_save(); page = SETUP; }
        }
        pthread_mutex_lock(&g_lock);
        bool busy = g_busy || test_busy;
        pthread_mutex_unlock(&g_lock);
        SDL_Event e;
        while (SDL_PollEvent(&e)) {
            if (e.type == SDL_EVENT_QUIT) exit(0);
            if (play) continue;  // (the game is starting: nothing more to click)
            if (e.type == SDL_EVENT_WINDOW_ENTER_FULLSCREEN) g_fs_entered = SDL_GetTicks();
            if (menu_is_fullscreen_key(&e)) {  // (the game's shortcuts work here too)
                g_settings.fullscreen = !(SDL_GetWindowFlags(win) & SDL_WINDOW_FULLSCREEN);
                SDL_SetWindowFullscreen(win, g_settings.fullscreen);
                settings_save();
                continue;
            }
            if (busy) {  // the progress overlay is modal: no underlying mouse, keyboard or pad input (a pad plugged in meanwhile is still opened)
                if (e.type == SDL_EVENT_GAMEPAD_ADDED) launcher_pad_event(e);
                continue;
            }
            if (e.type == SDL_EVENT_DROP_FILE) {
                if (page == SETUP && e.drop.windowID == SDL_GetWindowID(win) && e.drop.data) {
                    g_drop_path = e.drop.data;  // SDL owns the event string; retain a copy for the UI frame.
                    g_drop_pos = ImVec2(e.drop.x, e.drop.y);
                    g_drop_pending = true;
                }
                continue;
            }
            if (page == SETTINGS && bind_capture_event(&e)) continue;  // (waiting for a new binding: controls_ui.mm)
            if (!launcher_pad_event(e)) ImGui_ImplSDL3_ProcessEvent(&e);
        }
        // extraction finished: re-check, load the background
        pthread_mutex_lock(&g_lock);
        busy = g_busy || test_busy;
        pthread_mutex_unlock(&g_lock);
        static bool was_busy;
        if (was_busy && !busy) {
            io.ClearInputKeys();
            io.ClearInputMouse();
            pack_check_reset();  // (new game files: checked again)
            status = check_game_files(g_root);
            if (status.empty()) { load_background(dev); page = MAIN; }
#ifdef LUMIOSE_ONLINE
            if (g_ou_after_rebuild) {  // (built for Play online: go on with it)
                g_ou_after_rebuild = false;
                if (status.empty() && online_cache_ok()) online_proceed();
                else if (status.empty()) { g_ou = OU_ERROR; g_ou_note = "The game code build for online play could not be kept."; }  // (never build again in a loop)
            }
#endif
        }
#ifdef LUMIOSE_ONLINE
        if (g_ou_rebuild_request && !busy) {  // the game code build Play online needs, as Update game code does
            g_ou_rebuild_request = false;
            g_import_mode = 1; g_src.clear(); g_ownership = true;
            g_busy = busy = true;
            page = SETUP;
            pthread_t th;
            pthread_create(&th, NULL, extract_thread, NULL);
            pthread_detach(th);
        }
#endif
        was_busy = busy;

#ifdef __APPLE__
        int w, h;
        SDL_GetWindowSizeInPixels(win, &w, &h);
        layer.drawableSize = CGSizeMake(w, h);
        // the window opening or entering fullscreen: macOS stretches the frames while it animates, so show the plain
        // background until the size has held still for a few frames
        static int last_w, last_h, still;
        still = (w == last_w && h == last_h) ? still + 1 : 0;
        last_w = w, last_h = h;
        @autoreleasepool {
            id<CAMetalDrawable> drawable = [layer nextDrawable];
            if (!drawable) { SDL_Delay(16); continue; }
            MTLRenderPassDescriptor *rp = [MTLRenderPassDescriptor renderPassDescriptor];
            rp.colorAttachments[0].texture = drawable.texture;
            rp.colorAttachments[0].loadAction = MTLLoadActionClear;
            rp.colorAttachments[0].clearColor = MTLClearColorMake(0.04, 0.05, 0.06, 1);
            rp.colorAttachments[0].storeAction = MTLStoreActionStore;
            id<MTLCommandBuffer> cb = [queue commandBuffer];
            id<MTLRenderCommandEncoder> enc = [cb renderCommandEncoderWithDescriptor:rp];
            ImGui_ImplMetal_NewFrame(rp);
#else
        {
            // one frame per refresh of the window's display: the swapchain presents without waiting (mailbox, for the
            // game's own pacing: device.c), so the start screen alone would draw as fast as the GPU goes
            static uint64_t next_frame;
            const SDL_DisplayMode *dm = SDL_GetCurrentDisplayMode(SDL_GetDisplayForWindow(win));
            uint64_t period = (uint64_t)(1e9 / (dm && dm->refresh_rate > 1 ? dm->refresh_rate : 60.0f)), now = plat_now_ns();
            bool on_time = next_frame > now && next_frame - now <= period;  // (else late, or the rate changed: start over)
            if (on_time) plat_sleep_until_ns(next_frame);
            next_frame = (on_time ? next_frame : now) + period;
            static const float clear_col[4] = {0.04f, 0.05f, 0.06f, 1};
            if (!vk_frame_begin(clear_col)) { SDL_Delay(16); continue; }
            ImGui_ImplVulkan_NewFrame();
#endif
            ImGui_ImplSDL3_NewFrame();
            // the backend (manual mode, no gamepads of its own) clears HasGamepad every frame, and ImGui then drops the
            // controller presses launcher_pad_event fed in and turns gamepad navigation off: set it again while a
            // controller is connected
            if (SDL_HasGamepad()) io.BackendFlags |= ImGuiBackendFlags_HasGamepad;
            ImGui::NewFrame();

            ImVec2 ds = io.DisplaySize;
            float s = ds.y / 720.0f;  // layout scale (fonts are built for ~2x)
            ImGui::GetIO().FontGlobalScale = s * 0.5f;
            ImDrawList *bg = ImGui::GetBackgroundDrawList();
            if (g_bg) {  // cover the window, keep the aspect
                float ia = (float)g_bg_w / g_bg_h, wa = ds.x / ds.y;
                ImVec2 uv0(0, 0), uv1(1, 1);
                if (wa > ia) { float v = ia / wa; uv0.y = (1 - v) / 2; uv1.y = 1 - uv0.y; }
                else { float u = wa / ia; uv0.x = (1 - u) / 2; uv1.x = 1 - uv0.x; }
                bg->AddImage(BG_TEXID, ImVec2(0, 0), ds, uv0, uv1);
            } else {
                bg->AddRectFilledMultiColor(ImVec2(0, 0), ds, IM_COL32(18, 34, 40, 255), IM_COL32(40, 70, 64, 255),
                                            IM_COL32(12, 20, 24, 255), IM_COL32(8, 12, 16, 255));
            }
            {  // a shadow banner fading in from the left behind the menu, and one from the right behind the version
                const float stops[][2] = {{0.0f, 225}, {0.3f, 215}, {0.44f, 165}, {0.55f, 95}, {0.64f, 35}, {0.74f, 0}};
                for (int i = 0; i + 1 < (int)(sizeof stops / sizeof stops[0]); i++) {
                    ImU32 a = IM_COL32(6, 10, 34, (int)stops[i][1]), b = IM_COL32(6, 10, 34, (int)stops[i + 1][1]);
                    bg->AddRectFilledMultiColor(ImVec2(ds.x * stops[i][0], 0), ImVec2(ds.x * stops[i + 1][0], ds.y), a, b, b, a);
                }
                float y0 = ds.y - 190 * s, y1 = ds.y - 135 * s, y2 = ds.y - 40 * s, y3 = ds.y, x0r = ds.x * 0.5f;
                ImU32 c0 = IM_COL32(6, 10, 34, 0), c1 = IM_COL32(6, 10, 34, 235);
                bg->AddRectFilledMultiColor(ImVec2(x0r, y0), ImVec2(ds.x, y1), c0, c0, c1, c0);  // (feathered top)
                bg->AddRectFilledMultiColor(ImVec2(x0r, y1), ImVec2(ds.x, y2), c0, c1, c1, c0);
                bg->AddRectFilledMultiColor(ImVec2(x0r, y2), ImVec2(ds.x, y3), c0, c1, c0, c0);  // (feathered bottom)
            }

            ImGui::SetNextWindowPos(ImVec2(0, 0));
            ImGui::SetNextWindowSize(ds);
            ImGui::PushStyleColor(ImGuiCol_WindowBg, ImVec4(0, 0, 0, 0));
            ImGui::BeginDisabled(busy);  // mouse clicks and ImGui navigation cannot reach the launcher under progress
            ImGui::Begin("##launcher", NULL, ImGuiWindowFlags_NoDecoration | ImGuiWindowFlags_NoMove |
                                                 ImGuiWindowFlags_NoSavedSettings | ImGuiWindowFlags_NoBringToFrontOnFocus);
            ImGui::SetScrollX(0);  // (the start screen never scrolls; a long seed name or a stray nav move mustn't shift it)
            ImGui::SetScrollY(0);
            float x0 = 90 * s;
            ImGui::SetCursorPos(ImVec2(x0, 120 * s));
            ImGui::SetCursorPos(ImVec2(x0, 285 * s));
            // typing in a text field / the on-screen keyboard (osk.h): B / Esc are for it, not "back" (from the frame
            // before too, so the Esc that ends the typing doesn't also leave the page)
            static bool typed_before;
            bool typing = typed_before || ui_text_busy();

            if (page == MAIN) {
                bool ready = status.empty();
                int act = home_chrome(s, ds);  // (the header's Settings and Quit)
                pack_damaged_popup(s);
                {   // the columns, centered between the header and the bar: offline, and with LUMIOSE_ONLINE Lumiose Online beside it
                    float pad = 24 * s, ch = g_bar_y - g_hdr_h - 2 * pad, top = g_hdr_h + pad;
#ifdef LUMIOSE_ONLINE
                    float gap = 28 * s, cw = ds.x - 2 * pad - 20 * s, lw = (cw - gap) * 0.5f, x0 = (ds.x - cw) * 0.5f;
                    int col = saves_home_draw(g_font_small, ready, !ready || busy, !g_play_focused, false, x0, top, lw, ch);
                    if (col) act = col;
                    OnlineView ov;
                    online_view(status, busy, &ov);
                    if (saves_online_draw(g_font_small, BANNER_TEXID, g_banner_h ? 1400.0f / g_banner_h : 0, ov, x0 + lw + gap, top, cw - lw - gap, ch)) online_click();
                    online_consent_popup(s);
                    online_pick_popup(s);
#else
                    float cw = fminf(ds.x - 2 * pad, 835 * s);
                    int col = saves_home_draw(g_font_small, ready, !ready || busy, !g_play_focused, true, (ds.x - cw) * 0.5f, top, cw, ch);
                    if (col) act = col;
#endif
                }
                g_play_focused = true;
                bool pressed = act == 1;
                if (pressed) saves_use_latest();  // CONTINUE: the save chosen on the Saves page, else the most recent
                if (act == 2) saves_new_game_begin();
                if (act == 3) saves_screen_open(), page = SAVES;
                if (act == 4) {
                    static bool opened;
                    menu_tabs_focus(!opened);  // (first time this session: Prelaunch; later: the selected tab)
                    opened = true;
                    page = SETTINGS;
                }
                if (act == 5) page = SETUP;
                if (act == 6) exit(0);
                if (saves_new_game_draw(s, g_font_menu, g_font_small)) pressed = true;  // (the new save is selected)
                // first PLAY ever: the aspect ratio question, then how to reach our menu, then the game
                if (pressed) {
                    g_settings.aspect_asked = true;  // (no question: the saved aspect ratio, authentic 16:9 until changed in Settings)
                    if (!g_settings.menu_tip_seen) ImGui::OpenPopup("##menutip");
                    else play = true;
                }
                if (g_tip_test) ImGui::OpenPopup(g_settings.aspect_asked ? "##menutip" : "##aspect"), g_tip_test = false;
                if (aspect_prompt(s)) {
                    if (g_settings.menu_tip_seen) play = true;
                    else ImGui::OpenPopup("##menutip");
                }
                if (menu_tip(s)) play = true;
                legal_notice(s);
                shader_catalog_badge(s);
                if (ready) precompile_badge(s);
                if (g_precompile_go) g_precompile_go = false, saves_use_latest(), play = true;  // (a save as CONTINUE, though the game goes back here once the shaders are done)
            } else if (page == SAVES) {
                // framed like Settings: the home page's header, a "Saves" title and a Back button in the corner, the list under them
                int chrome = home_chrome(s, ds);
                if (chrome == 6) exit(0);
                if (chrome == 7) { settings_save(); page = MAIN, g_play_focused = false; }  // (the logo and name: back to the home page)
                if (chrome == 4) {  // (the header's Settings: leave the list, as from the home page)
                    static bool opened;
                    menu_tabs_focus(!opened);
                    opened = true;
                    page = SETTINGS;
                }
                legal_notice(s);
                shader_catalog_badge(s);
                if (status.empty()) precompile_badge(s);
                float sc = ds.y / 1080.0f;
                bool back = false;
                float hint_x = 0, hint_y = 0;
                {
                    ImDrawList *dl = ImGui::GetWindowDrawList();
                    ImVec2 wp = ImGui::GetWindowPos();
                    dl->AddRectFilled(ImVec2(wp.x, wp.y + g_hdr_h), ImVec2(wp.x + ds.x, wp.y + ds.y), IM_COL32(10, 18, 36, 250));
                    float ty = wp.y + g_hdr_h + 28 * sc;
                    dl->AddText(g_font_menu, 39.4f * s, ImVec2(wp.x + 48 * sc, ty), IM_COL32(72, 214, 255, 255), ui_tr("Saves"));
                    const char *label = ui_tr("Back");
                    float fs = 24 * s, bh = 40 * s, bw = g_font_small->CalcTextSizeA(fs, FLT_MAX, 0, label).x + 24 * s * 2 + 32 * s;
                    ImVec2 p(wp.x + ds.x - 40 * s - bw, ty), q(p.x + bw, p.y + bh);
                    hint_x = p.x - 24 * s, hint_y = p.y + bh * 0.5f;  // (the team hint sits left of Back, on its row)
                    ImGui::SetCursorScreenPos(p);
                    ImGui::PushStyleColor(ImGuiCol_NavCursor, ImVec4(0, 0, 0, 0));
                    back = ImGui::InvisibleButton("##back", ImVec2(bw, bh), ImGuiButtonFlags_EnableNav);
                    ImGui::PopStyleColor();
                    bool hot = ImGui::IsItemHovered() || ImGui::IsItemFocused();
                    const ImU32 ink = IM_COL32(238, 244, 255, 255);
                    dl->AddRectFilled(p, q, hot ? IM_COL32(25, 49, 78, 245) : IM_COL32(8, 18, 35, 225), 9 * s);
                    dl->AddRect(p, q, hot ? IM_COL32(72, 214, 255, 230) : IM_COL32(76, 100, 137, 180), 9 * s);
                    ImVec2 c(p.x + 24 * s + 10 * s, p.y + bh * 0.5f);  // an arrow pointing left
                    dl->AddLine(ImVec2(c.x - 10 * s, c.y), ImVec2(c.x + 10 * s, c.y), ink, 2.4f * s);
                    dl->AddLine(ImVec2(c.x - 10 * s, c.y), ImVec2(c.x - 3 * s, c.y - 7 * s), ink, 2.4f * s);
                    dl->AddLine(ImVec2(c.x - 10 * s, c.y), ImVec2(c.x - 3 * s, c.y + 7 * s), ink, 2.4f * s);
                    dl->AddText(g_font_small, fs, ImVec2(p.x + 24 * s + 32 * s, p.y + (bh - fs) * 0.5f), ink, label);
                }
                ImGui::PushFont(g_font_menu);
                int pick = saves_screen_draw(sc, g_font_menu, g_font_small, g_hdr_h + 128 * sc, hint_x, hint_y);
                ImGui::PopFont();
                if (back) settings_save(), pick = -1;
                if (pick) page = MAIN, g_play_focused = false;  // (a chosen save is selected and remembered; the home page's CONTINUE plays it)
            } else if (page == SETTINGS) {
                // the in-game menu's tabs (runtime/ui/menu.mm), over the whole window under the home page's header (outside
                // the game there is nothing else to see); tabs that need a loaded game say so
                int chrome = home_chrome(s, ds);
                if (chrome == 6) exit(0);  // (Settings in the header: already here)
                if (chrome == 7) { bind_capture_cancel(); settings_save(); page = MAIN, g_play_focused = false; }  // (the logo and name: back to the home page)
                legal_notice(s);
                shader_catalog_badge(s);
                if (status.empty()) precompile_badge(s);
                if (g_precompile_go) g_precompile_go = false, saves_use_latest(), play = true;  // (a save as CONTINUE, though the game goes back here once the shaders are done)
                float sc = ds.y / 1080.0f, w = ds.x, h = ds.y - g_hdr_h;
                ImVec2 wp = ImGui::GetWindowPos();
                ImGui::SetCursorScreenPos(ImVec2(wp.x, wp.y + g_hdr_h));
                ImGui::PushStyleColor(ImGuiCol_ChildBg, ImVec4(0.04f, 0.07f, 0.14f, 0.98f));
                ImGui::PushStyleVar(ImGuiStyleVar_ChildRounding, 0);
                ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(48 * sc, 28 * sc));
                ImGui::BeginChild("##settings", ImVec2(w, h), ImGuiChildFlags_AlwaysUseWindowPadding, ImGuiWindowFlags_NavFlattened);
                ImGui::PopStyleVar(2);
                ImGui::PopStyleColor();
                ImGui::SetWindowFontScale(0.82f);  // (the start screen's fonts are sized for its big type)
                ImGui::PushFont(g_font_small);
                ImGui::PushFont(g_font_menu);
                ImGui::TextColored(ImVec4(0.28f, 0.84f, 1.0f, 1), "%s", ui_tr("Settings"));
                ImGui::PopFont();
                bool back;
                {  // a Back button in the corner, drawn like the header's (B / Esc too)
                    const char *label = ui_tr("Back");
                    float fs = 24 * s, bh = 40 * s, bw = g_font_small->CalcTextSizeA(fs, FLT_MAX, 0, label).x + 24 * s * 2 + 32 * s;
                    ImGui::SameLine();
                    ImVec2 p = ImGui::GetCursorScreenPos();
                    p.x = ImGui::GetWindowPos().x + ds.x - 40 * s - bw;  // (the right edge of the header's Quit)
                    ImVec2 q(p.x + bw, p.y + bh);
                    ImGui::SetCursorScreenPos(p);
                    ImGui::PushStyleColor(ImGuiCol_NavCursor, ImVec4(0, 0, 0, 0));
                    back = ImGui::InvisibleButton("##back", ImVec2(bw, bh), ImGuiButtonFlags_EnableNav);
                    ImGui::PopStyleColor();
                    bool hot = ImGui::IsItemHovered() || ImGui::IsItemFocused();
                    ImDrawList *dl = ImGui::GetWindowDrawList();
                    const ImU32 ink = IM_COL32(238, 244, 255, 255);
                    dl->AddRectFilled(p, q, hot ? IM_COL32(25, 49, 78, 245) : IM_COL32(8, 18, 35, 225), 9 * s);
                    dl->AddRect(p, q, hot ? IM_COL32(72, 214, 255, 230) : IM_COL32(76, 100, 137, 180), 9 * s);
                    ImVec2 c(p.x + 24 * s + 10 * s, p.y + bh * 0.5f);  // an arrow pointing left
                    dl->AddLine(ImVec2(c.x - 10 * s, c.y), ImVec2(c.x + 10 * s, c.y), ink, 2.4f * s);
                    dl->AddLine(ImVec2(c.x - 10 * s, c.y), ImVec2(c.x - 3 * s, c.y - 7 * s), ink, 2.4f * s);
                    dl->AddLine(ImVec2(c.x - 10 * s, c.y), ImVec2(c.x - 3 * s, c.y + 7 * s), ink, 2.4f * s);
                    dl->AddText(g_font_small, fs, ImVec2(p.x + 24 * s + 32 * s, p.y + (bh - fs) * 0.5f), ink, label);
                }
                bool popup = ImGui::IsPopupOpen("", ImGuiPopupFlags_AnyPopupId);  // (before the pages run, like the menu)
                menu_tabs_draw(sc, g_font_small, g_font_menu, false, prelaunch_tab);
                int cap_dev;
                bind_capture_active(&cap_dev, NULL, NULL);
                if (!popup && !typing && cap_dev < 0 && ImGui::IsWindowFocused(ImGuiFocusedFlags_RootAndChildWindows) &&
                    (ImGui::IsKeyPressed(ImGuiKey_GamepadFaceRight, false) || ImGui::IsKeyPressed(ImGuiKey_Escape, false)))
                    back = true;
                ImGui::PopFont();
                ImGui::EndChild();
                if (back) {
                    bind_capture_cancel();
                    settings_save();
                    page = MAIN, g_play_focused = false;
                }
            } else {
                // SETUP: the game files, in a window like Settings (option rows: runtime/ui/option_rows.h) - choose the
                // folder with the game files, set up; once set up, delete. Each row's explanation on the right.
                float sc = ds.y / 1080.0f, w = fminf(ds.x * 0.9f, 1500 * sc), h = ds.y - 2 * 18 * sc;
                ImGui::GetWindowDrawList()->AddRectFilled(ImGui::GetWindowPos(), ImVec2(ImGui::GetWindowPos().x + ds.x,
                                                          ImGui::GetWindowPos().y + ds.y), IM_COL32(0, 0, 0, 110));
                ImVec2 wp = ImGui::GetWindowPos();
                ImGui::SetCursorScreenPos(ImVec2(wp.x + (ds.x - w) * 0.5f, wp.y + (ds.y - h) * 0.5f));
                ImGui::PushStyleColor(ImGuiCol_ChildBg, ImVec4(0.04f, 0.07f, 0.14f, 0.96f));
                ImGui::PushStyleVar(ImGuiStyleVar_ChildRounding, 14 * sc);
                ImGui::PushStyleVar(ImGuiStyleVar_WindowPadding, ImVec2(28 * sc, 24 * sc));
                ImGui::BeginChild("##setup", ImVec2(w, h), ImGuiChildFlags_AlwaysUseWindowPadding, ImGuiWindowFlags_NavFlattened);
                ImGui::PopStyleVar(2);
                ImGui::PopStyleColor();
                ImGui::PushFont(g_font_small);
                ImGui::PushFont(g_font_menu);
                ImGui::TextColored(ImVec4(0.28f, 0.84f, 1.0f, 1), "%s", ui_tr("Game Files"));
                ImGui::PopFont();
                bool back = false;
                if (!busy) {  // close: the drawn X in the corner, as Settings (B / Esc too)
                    float bx = 44 * sc;
                    ImGui::SameLine(ImGui::GetWindowWidth() - ImGui::GetStyle().WindowPadding.x - bx);
                    ImVec2 p = ImGui::GetCursorScreenPos();
                    ImGui::PushStyleColor(ImGuiCol_NavCursor, ImVec4(0, 0, 0, 0));
                    back = ImGui::InvisibleButton("##close", ImVec2(bx, bx), ImGuiButtonFlags_EnableNav);
                    ImGui::PopStyleColor();
                    bool hot = ImGui::IsItemHovered() || ImGui::IsItemFocused();
                    ImU32 col = hot ? IM_COL32(72, 214, 255, 255) : IM_COL32(220, 216, 205, 255);
                    float m = bx * 0.3f, t = (hot ? 3.0f : 2.4f) * sc * 1.5f;
                    ImDrawList *dl = ImGui::GetWindowDrawList();
                    if (hot) dl->AddRectFilled(p, ImVec2(p.x + bx, p.y + bx), IM_COL32(255, 255, 255, 20), 8 * sc);
                    dl->AddLine(ImVec2(p.x + m, p.y + m), ImVec2(p.x + bx - m, p.y + bx - m), col, t);
                    dl->AddLine(ImVec2(p.x + bx - m, p.y + m), ImVec2(p.x + m, p.y + bx - m), col, t);
                }
                ImGui::Spacing();

                pthread_mutex_lock(&g_lock);
                std::string src = g_src, base = g_base, update = g_update, keys = g_keys, dlc = g_dlc;
                std::string job = g_job, job_hint = g_job_hint, bad_input = g_bad_input;
                bool failed = g_job_failed;
                pthread_mutex_unlock(&g_lock);
                bool ready = status.empty() && !busy;  // (set up: the window offers to delete them)
                static double files_gb = -1;
                // chosen: "Selected" with a green check (long paths ran over the label); the path is in the
                // explanation, and choosing again opens the picker again
                std::string src_v = src.empty() ? "Choose..." : "Selected";
                auto check_left_of_value = [&](const std::string &v) {
                    if (v != "Selected") return;
                    ImVec2 rb = ImGui::GetItemRectMax(), ra = ImGui::GetItemRectMin();
                    float fs = ImGui::GetFontSize(), vw = ImGui::CalcTextSize(ui_tr(v.c_str())).x;
                    float x = rb.x - 16 * sc - vw - fs * 0.95f, cy = (ra.y + rb.y) * 0.5f, u = fs * 0.62f;
                    ImU32 g = IM_COL32(120, 220, 120, 255);
                    ImDrawList *dl = ImGui::GetWindowDrawList();
                    dl->AddLine(ImVec2(x, cy), ImVec2(x + u * 0.35f, cy + u * 0.35f), g, fs * 0.11f);
                    dl->AddLine(ImVec2(x + u * 0.35f, cy + u * 0.35f), ImVec2(x + u, cy - u * 0.4f), g, fs * 0.11f);
                };
                auto mark_input_error = [&](const char *field) {
                    if (bad_input != field) return;
                    ImVec2 a = ImGui::GetItemRectMin(), b = ImGui::GetItemRectMax();
                    ImGui::GetWindowDrawList()->AddRect(a, b, IM_COL32(255, 82, 72, 255), 9 * sc, 0, 2.5f * sc);
                };
                std::string src_d = ui_tr("The folder with your own game folders (exefs/romfs) of Pokémon Legends: Z-A "
                                    "for Nintendo Switch, version 2.0.2. The game isn't included with MonZaMac.");
                if (!src.empty()) src_d += std::string("\n\n") + ui_tr("Chosen: ") + display_path(src);
                // the step that's running / its result, under the rows and in the Set up row's explanation
                const std::string &job_line = job;
                std::string ex_d = ui_tr("Copies the game files MonZaMac needs and recompiles the game from them. This only "
                                   "needs to be done once and may take a while. Your own files aren't changed.");
                if (!job.empty()) ex_d += "\n\n" + std::string(ui_tr(job.c_str())) + (job_hint.empty() ? "" : ".\n" + std::string(ui_tr(job_hint.c_str())));

                // the controller's cursor starts on the first row (not the X), a few frames while the window lays out
                static int seen_frame = -10, focus_first;  // (not drawn last frame: the window has just opened)
                if (seen_frame != ImGui::GetFrameCount() - 1) focus_first = 4;
                seen_frame = ImGui::GetFrameCount();
                auto first_row = [&] {
                    if (focus_first > 0 && focus_first--) ImGui::SetFocusID(ImGui::GetItemID(), ImGui::GetCurrentWindow());
                };
                opt_begin("##files", sc);
                if (!ready) {
                    opt_section("Your copy of the game");
                    ImGui::TextWrapped("%s", ui_tr("MonZaMac does not include or provide game files or keys. Use only files you "
                                           "have the right to use, in accordance with applicable law."));
                    static const char *modes[] = {"Game packages", "Extracted folder", "Switch 2 Edition (.nup)"};
                    if (busy) opt_disable_next();
                    int was_mode = g_import_mode;
                    if (opt_choice("Import from", &g_import_mode, modes, 3, 0,
                               "Game packages: choose your base NSP/XCI, update NSP and prod.keys. "
                               "Extracted folder: use exefs/romfs prepared elsewhere. "
                               "Switch 2 Edition: one .nup container with base, update and DLC; no keys.")) {
                        pthread_mutex_lock(&g_lock);
                        if (g_import_mode == 2 || was_mode == 2) g_base.clear();  // (.nup and base NSP share the field)
                        g_ownership = false;
                        g_bad_input.clear(); g_job.clear(); g_job_hint.clear(); g_job_failed = false;
                        pthread_mutex_unlock(&g_lock);
                    }
                    ImGui::Dummy(ImVec2(0, 12 * sc));
                    if (g_import_mode == 0) {
                        static SDL_DialogFileFilter bf[] = {{"Game packages", "nsp;xci"}, {"All files", "*"}};
                        bf[0].name = ui_tr("Game packages"); bf[1].name = ui_tr("All files");
                        static SDL_DialogFileFilter uf[] = {{"Update package", "nsp"}, {"All files", "*"}};
                        uf[0].name = ui_tr("Update package"); uf[1].name = ui_tr("All files");
                        static SDL_DialogFileFilter kf[] = {{"Switch keys", "keys"}};
                        kf[0].name = ui_tr("Switch keys");
                        const char *labels[] = {"Base game", "Update (2.0.2)", "prod.keys", "DLC (optional)"};
                        std::string values[] = {base, update, keys, dlc};
                        for (int i = 0; i < 4; i++) {
                            const char *field = i == 0 ? "base" : i == 1 ? "update" : i == 2 ? "keys" : "dlc";
                            if (busy) opt_disable_next();
                            const char *hint = i == 2 ? "Drop prod.keys here or choose it. Read locally for setup; not copied or uploaded." :
                                               i == 3 ? "Optional: the Mega Dimension DLC .nsp. Leave empty to play without it." :
                                                       "Drop the matching dump here or choose it. Compressed NSZ/XCZ files are not supported.";
                            std::string detail = ui_tr(hint);
                            if (!values[i].empty()) detail += std::string("\n\n") + ui_tr("Chosen: ") + display_path(values[i]);
                            bool chosen = opt_action(labels[i], values[i].empty() ? "Choose..." : "Selected", detail.c_str(), true);
                            mark_input_error(field);
                            bool dropped = !busy && take_drop_on_item(values[i]);
                            if (dropped) {
                                pthread_mutex_lock(&g_lock);
                                if (i == 0) g_base = values[i];
                                else if (i == 1) g_update = values[i];
                                else if (i == 2) g_keys = values[i];
                                else g_dlc = values[i];
                                g_ownership = false;
                                if (g_bad_input.empty() || g_bad_input == field) {
                                    g_bad_input.clear(); g_job.clear(); g_job_hint.clear(); g_job_failed = false;
                                }
                                pthread_mutex_unlock(&g_lock);
                            }
                            if (chosen)
                                SDL_ShowOpenFileDialog(picked_package, (void *)(intptr_t)i, win,
                                                       i == 0 ? bf : i == 2 ? kf : uf, i == 2 ? 1 : 2, NULL, false);
                            first_row();
                        }
                        if (!gameimport_available())
                            ImGui::TextWrapped("%s", ui_tr("Package import tools are missing. Install the complete app or use an extracted folder."));
                    } else if (g_import_mode == 2) {
                        static SDL_DialogFileFilter nf[] = {{"Switch 2 Edition package", "nup"}, {"All files", "*"}};
                        nf[0].name = ui_tr("Switch 2 Edition package"); nf[1].name = ui_tr("All files");
                        if (busy) opt_disable_next();
                        std::string detail = ui_tr("A .nup container packed from your own dump: base game, update and DLC, already decrypted. "
                                                   "No prod.keys needed.");
                        if (!base.empty()) detail += std::string("\n\n") + ui_tr("Chosen: ") + display_path(base);
                        bool chosen = opt_action("Switch 2 Edition .nup", base.empty() ? "Choose..." : "Selected",
                                                 detail.c_str(), true);
                        mark_input_error("base");
                        bool dropped = !busy && take_drop_on_item(base);
                        if (dropped) {
                            pthread_mutex_lock(&g_lock);
                            g_base = base;
                            g_ownership = false;
                            if (g_bad_input.empty() || g_bad_input == "base") {
                                g_bad_input.clear(); g_job.clear(); g_job_hint.clear(); g_job_failed = false;
                            }
                            pthread_mutex_unlock(&g_lock);
                        }
                        if (chosen)
                            SDL_ShowOpenFileDialog(picked_package, (void *)(intptr_t)0, win, nf, 2, NULL, false);
                        first_row();
                        if (!gameimport_nup_available())
                            ImGui::TextWrapped("%s", ui_tr("Package import tools are missing. Install the complete app or use an extracted folder."));
                    } else {
                        if (busy) opt_disable_next();
                        bool chosen = opt_action("Game files folder", src_v.c_str(), src_d.c_str(), true);
                        mark_input_error("folder");
                        std::string dropped_path;
                        bool dropped = !busy && take_drop_on_item(dropped_path);
                        if (dropped) {
                            if (is_dir(dropped_path)) {
                                pthread_mutex_lock(&g_lock);
                                g_src = dropped_path;
                                g_ownership = false;
                                if (g_bad_input.empty() || g_bad_input == "folder") {
                                    g_bad_input.clear(); g_job.clear(); g_job_hint.clear(); g_job_failed = false;
                                }
                                pthread_mutex_unlock(&g_lock);
                            } else {
                                set_job("Choose or drop the extracted game folder.", true,
                                        "The dropped item isn't a folder containing exefs/ and romfs/.");
                            }
                        }
                        if (chosen)
                            SDL_ShowOpenFolderDialog(picked, NULL, win, NULL, false);
                        check_left_of_value(src_v);
                        first_row();
                    }
                    ImGui::Dummy(ImVec2(0, 16 * sc));
                    ImGui::BeginDisabled(busy);
                    ImGui::Checkbox(ui_tr("I own an original copy of Pokémon Legends: Z-A"), &g_ownership);
                    ImGui::TextWrapped("%s", ui_tr("By continuing, I confirm that I have permission to use the selected game files and keys."));
                    ImGui::EndDisabled();
                    ImGui::Dummy(ImVec2(0, 10 * sc));
                    opt_section("Set up");
                    if (busy || !g_ownership || (g_import_mode == 0 ?
                        (base.empty() || update.empty() || keys.empty() || !gameimport_available()) :
                        g_import_mode == 2 ? (base.empty() || !gameimport_nup_available()) :
                        (src.empty() && !check_copied_files(g_root).empty()))) opt_disable_next();
                    bool rebuild = g_import_mode == 1 && src.empty() && check_copied_files(g_root).empty();
                    if (opt_action(rebuild ? "Update game code" : "Set up game files", busy ? "Working..." : "", ex_d.c_str(), true)) {
                        char bad_field[16] = "", why[256] = "";
                        bool valid = g_import_mode == 1 ||
                            (g_import_mode == 0 ? gameimport_preflight(base.c_str(), update.c_str(), keys.c_str(),
                                                                       bad_field, sizeof bad_field, why, sizeof why)
                                                : gameimport_preflight_nup(base.c_str(), bad_field, sizeof bad_field,
                                                                           why, sizeof why));
                        if (!valid) {
                            pthread_mutex_lock(&g_lock);
                            g_bad_input = bad_field;
                            pthread_mutex_unlock(&g_lock);
                            set_job("File check failed", true, why);
                        } else {
                            pthread_mutex_lock(&g_lock);
                            g_bad_input.clear(); g_job.clear(); g_job_hint.clear(); g_job_failed = false;
                            g_busy = true;
                            pthread_mutex_unlock(&g_lock);
                            pthread_t t;
                            pthread_create(&t, NULL, extract_thread, NULL);
                            pthread_detach(t);
                        }
                    }
                    files_gb = -1;  // (re-measured after a setup)
                }
                if (ready || (!busy && rt_game_files_size(g_root.c_str()) > 0)) {
                    // DELETE: frees MonZaMac's copy (runtime/paths.c removes only what the setup made, only inside
                    // the data root). Saves, seeds, settings and the user's own files stay.
                    if (files_gb < 0) files_gb = rt_game_files_size(g_root.c_str()) / 1e9;
                    char gb[32];
                    snprintf(gb, sizeof gb, "%.1f GB", files_gb);
                    opt_section("Game files");
                    if (!g_confirm_delete) {
                        if (opt_action("Delete game files", gb, "Frees the space MonZaMac's copy of the game files takes. "
                                       "Saves, seeds and settings are kept, and your own game files aren't touched: you can "
                                       "set the game files up again from them.", true))
                            g_confirm_delete = true;
                        first_row();
                    } else {
                        if (opt_action("Yes, delete them", gb, "Deletes the extracted game files now.", true)) {
                            bool ok = rt_remove_game_files(g_root.c_str());
                            status = check_game_files(g_root);
                            if (ok) set_job("Game files deleted.");
                            else set_job("Couldn't delete the game files", true, "They aren't in MonZaMac's data folder, "
                                         "so they were left alone.");
                            if (!status.empty()) g_bg = 0;
                            g_confirm_delete = false, files_gb = -1;
                        }
                        if (opt_action("Cancel", "", "Keeps the game files.", true)) g_confirm_delete = false;
                    }
                }
                if (!job_line.empty()) {  // the current step / result
                    ImGui::Dummy(ImVec2(0, 14 * sc));
                    ImGui::PushTextWrapPos(0);
                    ImGui::TextColored(failed ? ImVec4(1, 0.5f, 0.4f, 1) : busy ? ImVec4(0.28f, 0.84f, 1.0f, 1)
                                              : ImVec4(0.45f, 0.95f, 0.55f, 1), "%s", job_line.c_str());
                    if (failed && !job_hint.empty())  // (what to do next, in the rows' own text colour)
                        ImGui::TextColored(ImVec4(0.86f, 0.85f, 0.80f, 1), "%s", job_hint.c_str());
                    ImGui::PopTextWrapPos();
                }
                opt_end();
                if (g_drop_pending) {
                    g_drop_pending = false;
                    g_drop_path.clear();
                    set_job("Drop the item onto its matching field.", true,
                            "Drop the base game, update, prod.keys, or extracted folder on its row.");
                }
                if (g_confirm_delete && (ImGui::IsKeyPressed(ImGuiKey_GamepadFaceRight, false) ||
                                         ImGui::IsKeyPressed(ImGuiKey_Escape, false)))
                    g_confirm_delete = false;  // (B / Esc: back out of the question first)
                else if (!busy && !typing && (ImGui::IsKeyPressed(ImGuiKey_GamepadFaceRight, false) ||
                                              ImGui::IsKeyPressed(ImGuiKey_Escape, false)))
                    back = true;
                ImGui::PopFont();
                ImGui::EndChild();
                if (back && !busy) {
                    settings_save();
                    g_confirm_delete = false;
                    page = MAIN, g_play_focused = false;
                }
                if (busy || test_busy) {  // extracting: everything dimmed, a progress bar in front (input waits)
                    ImDrawList *fg = ImGui::GetForegroundDrawList();
                    ImVec2 o = ImGui::GetMainViewport()->Pos;
                    fg->AddRectFilled(o, ImVec2(o.x + ds.x, o.y + ds.y), IM_COL32(0, 0, 0, 170));
                    float f = test_busy ? 0.42f : extract_progress();
                    // (while the game code is built: what's happening, on whose files - runtime/gamebuild.c)
                    bool recompiling = g_build_frac >= 0;
                    const char *title = ui_tr(recompiling ? "Recompiling the game" : "Setting up the game files");
                    static const char *const notes[] = {"This only needs to be done once and may take a while."};
                    int nnotes = recompiling ? 1 : 0;
                    float tfs = g_font_menu->FontSize * 0.75f, sfs = g_font_small->FontSize * 0.85f;
                    ImVec2 ts = g_font_menu->CalcTextSizeA(tfs, FLT_MAX, 0, title);
                    float line_h = g_font_small->CalcTextSizeA(sfs, FLT_MAX, 0, ui_tr("A")).y;
                    float pw = fminf(ds.x * 0.6f, 900 * sc), bar_y = 36 * sc + ts.y + 30 * sc;
                    for (int i = 0; i < nnotes; i++)  // (wide enough for its text, within the window)
                        pw = fmaxf(pw, g_font_small->CalcTextSizeA(sfs, FLT_MAX, 0, ui_tr(notes[i])).x + 96 * sc);
                    pw = fminf(fmaxf(pw, ts.x + 96 * sc), ds.x - 32 * sc);
                    float ph = bar_y + 24 * sc + 26 * sc + line_h + (nnotes ? 14 * sc + nnotes * line_h : 0) + 40 * sc;
                    ImVec2 a(o.x + (ds.x - pw) * 0.5f, o.y + (ds.y - ph) * 0.5f), b(a.x + pw, a.y + ph);
                    fg->AddRectFilled(a, b, IM_COL32(15, 23, 20, 250), 14 * sc);
                    fg->AddRect(a, b, IM_COL32(236, 194, 84, 140), 14 * sc, 0, 1.5f * sc);
                    fg->AddText(g_font_menu, tfs, ImVec2((a.x + b.x - ts.x) * 0.5f, a.y + 36 * sc), IM_COL32(72, 214, 255, 255), title);
                    ImVec2 ba(a.x + 48 * sc, a.y + bar_y), bb(b.x - 48 * sc, a.y + bar_y + 24 * sc);
                    fg->AddRectFilled(ba, bb, IM_COL32(255, 255, 255, 25), 12 * sc);
                    if (f > 0) fg->AddRectFilled(ba, ImVec2(ba.x + (bb.x - ba.x) * f, bb.y), IM_COL32(72, 214, 255, 255), 12 * sc);
                    char line[200];
                    snprintf(line, sizeof line, "%s   %d%%", test_busy ? ui_tr("Setting up the game files...") : ui_tr(job.c_str()),
                             (int)(f * 100));
                    ImVec2 ls = g_font_small->CalcTextSizeA(sfs, FLT_MAX, 0, line);
                    fg->AddText(g_font_small, sfs, ImVec2((a.x + b.x - ls.x) * 0.5f, bb.y + 26 * sc), IM_COL32(220, 216, 205, 255), line);
                    for (int i = 0; i < nnotes; i++) {
                        ImVec2 ns = g_font_small->CalcTextSizeA(sfs, FLT_MAX, 0, ui_tr(notes[i]));
                        fg->AddText(g_font_small, sfs, ImVec2((a.x + b.x - ns.x) * 0.5f, bb.y + 26 * sc + (i + 1) * line_h + 14 * sc),
                                    IM_COL32(150, 148, 140, 255), ui_tr(notes[i]));
                    }
                }
            }

            // status (lower left) and version (lower right) - not under the Settings / Game Files windows
            if (page == MAIN) {
            ImGui::PushFont(g_font_small);
            // (the lines under the home panel, the width of the panel: its left and right edges)
            float fx = 40 * s, fy = g_bar_y + 12 * s, fw = ds.x - 80 * s, fu = 22 * s;  // (the bottom bar's lines)
            x0 = fx;
            ImGui::SetWindowFontScale(fu * 0.8f / ImGui::GetFontSize());
            fy = g_bar_y + (g_bar_h - (2 * ImGui::GetTextLineHeight() + ImGui::GetStyle().ItemSpacing.y)) * 0.5f;  // (the two lines centred in the bar)
            ImGui::SetCursorScreenPos(ImVec2(fx, fy));
            if (status.empty()) {
                {  // a drawn check mark (the Switch font has no ✓)
                    ImVec2 p = ImGui::GetCursorScreenPos();
                    float u = ImGui::GetTextLineHeight();
                    ImU32 g = IM_COL32(140, 230, 140, 255);
                    ui_check(ImGui::GetWindowDrawList(), ImVec2(p.x + u * 0.5f, p.y + u * 0.5f), u * 0.7f, g);
                    ImGui::SetCursorPosX(x0 + u * 1.3f);
                }
                ImGui::TextColored(ImVec4(0.45f, 0.95f, 0.55f, 1), "%s", ui_tr("Game files ready."));
                ImGui::SetCursorPosX(x0);
                {
                    // The Mega Dimension add-on is one aoc/<id>.bin RomFS image (tools/game_extract.py --dlc). Not just any
                    // .bin: a Switch 2 Edition .nup also installs the upgrade add-on (...5001), which is not the DLC.
                    bool dlc = file_exists(g_root + "/aoc/0100f43008c45002.bin");
                    ImGui::TextColored(ImVec4(0.66f, 0.76f, 0.98f, 1), ui_tr("Nintendo Switch  \xc2\xb7  v2.0.2  \xc2\xb7  %s"),
                                       ui_tr(dlc ? "DLC found" : "DLC not found"));
                    if (!dlc && !busy) {
                        ImGui::SameLine();
                        if (g_dlc_busy) ImGui::TextDisabled("%s", ui_tr("Adding DLC..."));
                        else if (ImGui::SmallButton(ui_tr("Add DLC..."))) {
                            pthread_mutex_lock(&g_lock);
                            g_dlc_msg.clear(); g_dlc_pick.clear(); g_dlc_keys.clear();
                            pthread_mutex_unlock(&g_lock);
                            g_dlc_open = true;
                        }
                    }
                    dlc_popup(s, win);
                    pthread_mutex_lock(&g_lock); std::string dm = g_dlc_msg; pthread_mutex_unlock(&g_lock);
                    if (!dm.empty()) { ImGui::SetCursorPosX(x0); ImGui::TextDisabled("%s", ui_tr(dm.c_str())); }
                }
            } else {
                ImGui::TextColored(ImVec4(1, 0.72f, 0.4f, 1), ui_tr("!  %s"), busy ? ui_tr("Setting up the game files...") : ui_tr(status.c_str()));
                ImGui::SetCursorPosX(x0);
                ImGui::TextDisabled("%s", ui_tr("Set up the game files to play."));
            }
            if (const char *f = getenv("LARECOMP_LAUNCHER_FONT")) {  // (test) which typeface this window shows
                const char *b = strrchr(f, '/');
                ImGui::GetWindowDrawList()->AddText(ImVec2(ImGui::GetWindowPos().x + 20 * s, ImGui::GetWindowPos().y + 16 * s),
                                                    IM_COL32(255, 255, 255, 255), b ? b + 1 : f);
            }
            {  // version, and a newer release when the update check found one (lower right). The background is
               // always the title movie's still: bright clouds here, under a shadow banner from the right
                ImDrawList *dl = ImGui::GetWindowDrawList();
                ImFont *font = ImGui::GetFont();
                float fs = fu * 0.8f, right = fx + fw;
                auto text = [&](ImVec2 p, float size, ImU32 col, const char *t, bool bold) {
                    for (float d : {2.5f, 1.5f, 0.8f}) dl->AddText(font, size, ImVec2(p.x + d * s, p.y + d * s), IM_COL32(4, 8, 30, 150), t);
                    dl->AddText(font, size, p, col, t);
                    if (bold) dl->AddText(font, size, ImVec2(p.x + 0.7f * s, p.y), col, t);
                };
                const std::string ver = tag_label(LARECOMP_VERSION, true), by = "by Rhapsodos93";  // (the build first: bug reports name it)
                float vs = fs;
                ImVec2 vsz = font->CalcTextSizeA(vs, FLT_MAX, 0, ver.c_str()), bsz = font->CalcTextSizeA(vs, FLT_MAX, 0, by.c_str());
                float y = g_bar_y + (g_bar_h - 2 * vsz.y) * 0.5f;  // (centred in the bar like the lines on the left)
                text(ImVec2(right - vsz.x, y), vs, IM_COL32(255, 255, 255, 255), ver.c_str(), false);
                text(ImVec2(right - bsz.x, y + vsz.y), vs, IM_COL32(255, 255, 255, 255), by.c_str(), false);
                y += vsz.y;  // (the update link sits under the credit)
                pthread_mutex_lock(&g_update_lock);
                std::string upd = g_update_tag;
                pthread_mutex_unlock(&g_update_lock);
                if (!upd.empty()) {
                    const char *arrow = font->FindGlyphNoFallback(0x2192) ? " \xe2\x86\x92" : " \xe2\x96\xb8";
                    std::string pre = ui_tr("Update available!  "), link = std::string(ui_tr("DOWNLOAD ")) + tag_label(upd, false) + arrow;
                    float wp = font->CalcTextSizeA(fs, FLT_MAX, 0, pre.c_str()).x;
                    ImVec2 lsz = font->CalcTextSizeA(fs, FLT_MAX, 0, link.c_str());
                    ImVec2 lp(right - lsz.x, y + vsz.y + 2 * s);
                    text(ImVec2(lp.x - wp, lp.y), fs, IM_COL32(200, 214, 250, 255), pre.c_str(), false);
                    ImGui::SetCursorScreenPos(lp);
                    bool click = ImGui::InvisibleButton("update", lsz);
                    bool hover = ImGui::IsItemHovered();
                    // the menu's hover colours (yellow to orange), lighter while the link itself is hovered
                    ImU32 col = hover ? IM_COL32(255, 238, 150, 255) : IM_COL32(255, 214, 64, 255);
                    ImU32 col_b = hover ? IM_COL32(255, 196, 110, 255) : IM_COL32(255, 160, 50, 255);
                    text_fx(dl, font, fs, lp, col, col_b, link.c_str(), 1.5f * s);
                    text_fx(dl, font, fs, ImVec2(lp.x + 0.7f * s, lp.y), col, col_b, link.c_str(), 0);  // (faux bold)
                    if (hover) {
                        dl->AddLine(ImVec2(lp.x, lp.y + lsz.y), ImVec2(lp.x + lsz.x, lp.y + lsz.y), col, 1.5f * s);
                        ImGui::SetMouseCursor(ImGuiMouseCursor_Hand);
                    }
                    if (click) SDL_OpenURL((RELEASE_PAGE + upd).c_str());
                }
            }
            ImGui::PopFont();
            ImGui::SetWindowFontScale(1);
            }
            ImGui::End();
            ImGui::EndDisabled();
            ImGui::PopStyleColor();
            osk_draw(g_font_menu, s * 0.7f);  // (a text field activated with the controller)
            typed_before = ui_text_busy();

#ifdef __APPLE__
            // (the size is final at once, the picture is not: macOS animates into fullscreen and says so when done)
            bool fs_wait = g_settings.fullscreen && (g_fs_entered ? SDL_GetTicks() - g_fs_entered < 300 : SDL_GetTicks() < 3000);
            if ((still < 20 || fs_wait) && !shot_at)
                ImGui::GetForegroundDrawList()->AddRectFilled(ImVec2(0, 0), ds, IM_COL32(10, 13, 15, 255));
#endif
            ImGui::Render();
#ifdef __APPLE__
            ImGui_ImplMetal_RenderDrawData(ImGui::GetDrawData(), cb, enc);
            [enc endEncoding];
            id<MTLTexture> shot = nil;
            if (shot_at && ++frame == shot_at) {
                MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:drawable.texture.pixelFormat
                                             width:drawable.texture.width height:drawable.texture.height mipmapped:NO];
                td.storageMode = MTLStorageModeShared;
                shot = [dev newTextureWithDescriptor:td];
                id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
                [bl copyFromTexture:drawable.texture toTexture:shot];
                [bl endEncoding];
            }
            [cb presentDrawable:drawable];
            [cb commit];
            if (shot) {
                [cb waitUntilCompleted];
                save_png(shot, getenv("LARECOMP_SHOT_PATH") ? getenv("LARECOMP_SHOT_PATH") : "build/launcher.png");
                exit(0);
            }
#else
            ImGui_ImplVulkan_RenderDrawData(ImGui::GetDrawData(), (VkCommandBuffer)vk_frame_cmd());
            bool shot = shot_at && ++frame == shot_at;
            vk_frame_end(shot ? getenv("LARECOMP_SHOT_PATH") ? getenv("LARECOMP_SHOT_PATH") : "build/launcher.png" : NULL);
            if (shot) exit(0);
#endif
        }
    }
    // play: hand the window to the game
    settings_save();
#ifdef __APPLE__
    ImGui_ImplMetal_Shutdown();
#else
    vk_imgui_backend_shutdown();
#endif
    ImGui_ImplSDL3_Shutdown();
    ImGui::DestroyContext(ctx);
    ImGui::SetCurrentContext(prev_ctx);
    g_bg = 0;
    g_start_screen = 0;
    if (boot_started) pthread_join(boot_thread, NULL);
    return boot_started;
}
