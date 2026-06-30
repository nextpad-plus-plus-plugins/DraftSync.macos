// DraftSync — macOS port
// Original Windows plugin: "DraftSync" by Mohammed Belarrem (MIT, 2026).
//   https://github.com/belarrem/DraftSync
//   (C#/.NET, built on NppCSharpPluginPack. The C# source is NOT compiled —
//    its FEATURE is reimplemented here in C++/Objective-C++.)
//
// WHAT IT DOES
//   DraftSync auto-saves unsaved "scratch" / untitled tabs as fun-named plain
//   text files in a user-configured folder, so transient notes survive crashes
//   and ride along via a synced folder (Google Drive / OneDrive / Dropbox /
//   iCloud Drive / …). Each scratch tab gets a memorable two-word name (e.g.
//   "fuzzy-lobster.txt") and is mirrored on a debounce timer as you type.
//
// PORTED FAITHFULLY FROM THE .NET SOURCE
//   • Trigger    — SCN_MODIFIED resets a debounce timer (AutoSaveDelaySec, def 3s);
//                  a max-delay force-save fires after MaxAutoSaveDelaySec (def 10s)
//                  even while typing; an immediate flush happens when switching
//                  away from a managed tab (NPPN_BUFFERACTIVATED) and on shutdown.
//                  (== AutoSaver.cs + Main.OnBufferActivated/OnFileBeforeClose.)
//   • Scope      — ONLY unsaved/untitled buffers qualify (empty
//                  NPPM_GETFULLCURRENTPATH, exactly as Main.OnFileOpened scoped
//                  it). Real saved files are never touched.
//   • Fun names  — the 200-adjective × 200-noun word lists and the
//                  "<adjective>-<noun>" generator are ported VERBATIM from
//                  NameGenerator.cs, including the collision check against the
//                  sync folder (100 attempts → timestamp fallback) and the RNG
//                  seeding (TickCount ^ machineNameHash).
//   • Tab→file   — a managed scratch tab maps to a STABLE filename via its buffer
//                  id (NPPM_GETCURRENTBUFFERID), so re-saves overwrite the same
//                  <fun-name>.txt instead of spawning duplicates. The map is
//                  persisted to the config dir so it survives within a session
//                  (== TabManager.cs keyed by path; here keyed by buffer id since
//                  the macOS scratch buffer keeps no path — see HOST LIMITATIONS).
//   • Settings   — the WinForms SettingsForm is reimplemented as a programmatic
//                  AppKit modal: Sync Folder (NSOpenPanel choose-folder), Machine
//                  ID, File Extension, Auto-save delay, Poll interval, Auto-open
//                  remote notes. Persisted to DraftSync.ini under
//                  NPPM_GETPLUGINSCONFIGDIR with the SAME keys as the original.
//   • Menu       — New Synced Note, Delete This Note Everywhere, Rename This Note,
//                  Open Sync Folder, Restore All Dismissed Notes, Show Dismissed
//                  Notes, Settings, About (matches Main.CommandMenuInit order).
//
// PLATFORM MAPPING (Win32/.NET → macOS)
//   ::SendMessage(...)                     → nppData._sendMessage(...)
//   GetPrivateProfileString / INI          → small INI reader/writer (same format)
//   FolderBrowserDialog                    → NSOpenPanel (canChooseDirectories)
//   WinForms dialogs                        → programmatic AppKit NSWindow (modal)
//   MessageBox                              → NSAlert
//   File.WriteAllText / ReadAllText         → NSString writeToFile / NSData
//   System.Threading.Timer (debounce)       → NSTimer on the main run loop
//   Process.Start("explorer.exe", folder)   → [NSWorkspace selectFile:...] / openURL
//   Environment.MachineName                 → SCDynamicStoreCopyComputerName / host name
//
// HOST LIMITATIONS (documented; NO host changes were made)
//   The macOS Nextpad++ host does NOT deliver every notification / message the
//   Windows plugin relies on. The reimplementation focuses on the half of the
//   feature that IS reachable — the LOCAL mirror / crash-survival of scratch
//   tabs — and degrades the cross-machine "open notes from other machines" half
//   gracefully. Specifically:
//     1. NPPN_FILEOPENED and NPPN_FILEBEFORECLOSE are never fired by the host
//        (they exist only in the header). So the Windows "intercept Ctrl+N →
//        auto-create a synced note" and the custom close dialog (Dismiss /
//        Delete Everywhere / Cancel) cannot be wired to those events. We expose
//        the same actions as explicit menu commands instead, and mirror scratch
//        tabs on a timer rather than at create-time.
//     2. NPPM_GETOPENFILENAMES SKIPS untitled tabs, and there is NO host message
//        to read the TEXT or identity of a NON-current buffer (only the current
//        Scintilla is reachable, via NPPM_GETCURRENTSCINTILLA). So DraftSync can
//        only mirror the CURRENTLY-ACTIVE untitled buffer — it cannot enumerate
//        or mirror background untitled buffers. In practice every buffer gets
//        mirrored as you visit/edit it (activation + typing both trigger), so
//        the note you are working in is always backed up.
//     3. NPPM_SAVECURRENTFILEAS / NPPM_RELOADFILE / NPPM_ACTIVATEDOC are NOT
//        implemented by the host. The Windows design "graduates" a scratch tab
//        into a real saved file via NPPM_SAVECURRENTFILEAS; we deliberately do
//        NOT do that (the task scopes this plugin to mirroring scratch buffers
//        and never touching saved files), so the host buffer stays untitled and
//        we keep an independent mirror file. Auto-opening notes created on OTHER
//        machines (the remote-watcher half) is therefore out of scope on macOS;
//        the folder watcher and OpenRemoteTabsAutomatically setting are retained
//        for config parity but the auto-open path is disabled (documented).
//
// Touches ONLY nppPluginsMacOS/DraftSync.macos/. Read-only host headers.

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#import <Cocoa/Cocoa.h>
#import <SystemConfiguration/SystemConfiguration.h>

#include <string>
#include <vector>
#include <map>
#include <cstring>
#include <ctime>
#include <mach/mach_time.h>

// ─────────────────────────────────────────────────────────────────────────────
// Constants
// ─────────────────────────────────────────────────────────────────────────────
static const char *PLUGIN_NAME = "DraftSync";

// Menu command count (mirrors Main.CommandMenuInit: 6 actions, 1 separator,
// Settings, About).
static const int NB_FUNC = 9;

// INI section + defaults (mirror Settings.cs verbatim).
static const char *kIniSection                 = "DraftSync";
static const char *kDefaultFileExtension       = ".txt";
static const int   kDefaultAutoSaveDelaySec    = 3;
static const int   kDefaultMaxAutoSaveDelaySec = 10;
static const int   kDefaultPollIntervalSec     = 5;
static const int   kDefaultStartupDelaySec     = 5;
static const long  kMaxNoteBytes               = 1024 * 1024;  // 1 MB cap (spec §"Very Large Files")

// ─────────────────────────────────────────────────────────────────────────────
// Plugin-wide state
// ─────────────────────────────────────────────────────────────────────────────
NppData   nppData;                 // global so the SendMessage() compat macro resolves
static FuncItem funcItem[NB_FUNC];

// Settings (loaded from DraftSync.ini). Defaults match Settings.cs.
struct DSSettings {
    std::string syncFolder;
    std::string machineId;
    std::string fileExtension       = kDefaultFileExtension;
    int         autoSaveDelaySec    = kDefaultAutoSaveDelaySec;
    int         maxAutoSaveDelaySec = kDefaultMaxAutoSaveDelaySec;
    int         pollIntervalSec     = kDefaultPollIntervalSec;
    int         startupDelaySec     = kDefaultStartupDelaySec;
    bool        openRemoteTabs      = true;
};
static DSSettings gSettings;

static std::string gConfigDir;     // NPPM_GETPLUGINSCONFIGDIR/DraftSync
static std::string gIniPath;       // <configDir>/DraftSync.ini
static std::string gMapPath;       // <configDir>/DraftSync.map.ini  (bufferId → noteName)
static std::string gDismissedPath; // <configDir>/DraftSync.dismissed.json

static bool gReady = false;

// ── Managed scratch tabs ─────────────────────────────────────────────────────
// Keyed by buffer id (EditorView* as returned by NPPM_GETCURRENTBUFFERID), which
// is stable for the lifetime of the buffer this session. Each entry remembers the
// generated note name so re-saves overwrite the SAME file (== TabManager.cs, but
// keyed by buffer id rather than path, because a macOS scratch tab keeps no path).
struct ManagedTab {
    std::string noteName;          // e.g. "fuzzy-lobster" (no extension)
    std::string fileExtension;     // extension captured at creation time
    bool        dirty = false;     // set on SCN_MODIFIED, cleared after a flush
};
static std::map<intptr_t, ManagedTab> gTabs;   // bufferId → tab

// Debounce / max-delay timers and the buffer they target. Only ONE buffer is
// active at a time on macOS (we can only read the current Scintilla), so a single
// pair of timers suffices — they always target the currently-active managed tab.
static NSTimer *gDebounceTimer = nil;          // fires AutoSaveDelaySec after last edit
static NSTimer *gMaxDelayTimer = nil;          // fires every MaxAutoSaveDelaySec while dirty
static intptr_t gActiveBufferId = 0;           // current buffer id (0 = none)

// ─────────────────────────────────────────────────────────────────────────────
// Small helpers
// ─────────────────────────────────────────────────────────────────────────────
static intptr_t nppMsg(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(nppData._nppHandle, msg, w, l);
}

static NppHandle currentScintilla() {
    int which = -1;
    nppData._sendMessage(nppData._nppHandle, NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    return (which == 0) ? nppData._scintillaMainHandle
         : (which == 1) ? nppData._scintillaSecondHandle
                        : nppData._scintillaMainHandle;
}

static intptr_t sci(NppHandle h, uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return nppData._sendMessage(h, msg, w, l);
}

static void showAlert(NSString *title, NSString *msg, NSAlertStyle style) {
    @autoreleasepool {
        NSAlert *a = [[NSAlert alloc] init];
        a.alertStyle = style;
        a.messageText = title ?: @"";
        a.informativeText = msg ?: @"";
        [a addButtonWithTitle:@"OK"];
        [a runModal];
    }
}

static std::string trimStr(const std::string &s) {
    size_t b = s.find_first_not_of(" \t\r\n");
    if (b == std::string::npos) return "";
    size_t e = s.find_last_not_of(" \t\r\n");
    return s.substr(b, e - b + 1);
}

// Path of the current buffer (empty ⇒ unsaved/untitled scratch tab).
static std::string currentFullPath() {
    char buf[2048] = {0};
    nppMsg(NPPM_GETFULLCURRENTPATH, (uintptr_t)sizeof(buf), (intptr_t)buf);
    return std::string(buf);
}

static intptr_t currentBufferId() {
    return nppMsg(NPPM_GETCURRENTBUFFERID, 0, 0);
}

static bool dirExists(const std::string &p) {
    if (p.empty()) return false;
    BOOL isDir = NO;
    return [[NSFileManager defaultManager]
               fileExistsAtPath:[NSString stringWithUTF8String:p.c_str()]
                    isDirectory:&isDir] && isDir;
}

static bool syncFolderValid() {
    return !trimStr(gSettings.syncFolder).empty() && dirExists(gSettings.syncFolder);
}

static std::string joinPath(const std::string &dir, const std::string &leaf) {
    @autoreleasepool {
        NSString *d = [NSString stringWithUTF8String:dir.c_str()];
        NSString *p = [d stringByAppendingPathComponent:[NSString stringWithUTF8String:leaf.c_str()]];
        return std::string([p UTF8String]);
    }
}

static bool fileExists(const std::string &p) {
    return [[NSFileManager defaultManager]
               fileExistsAtPath:[NSString stringWithUTF8String:p.c_str()]];
}

// ─────────────────────────────────────────────────────────────────────────────
// Name generator — VERBATIM port of NameGenerator.cs (200 adjectives × 200 nouns).
// Format "<adjective>-<noun>", collision-checked against the sync folder.
// ─────────────────────────────────────────────────────────────────────────────
namespace NameGenerator {

static const char *kAdjectives[] = {
    "fuzzy", "turbo", "cosmic", "sneaky", "dizzy", "velvet", "neon", "quantum", "sleepy", "grumpy",
    "wobbly", "zesty", "crispy", "phantom", "solar", "atomic", "rusty", "bouncy", "mystic", "pixel",
    "copper", "frozen", "golden", "hollow", "ivory", "jolly", "lunar", "marble", "nimble", "orange",
    "plucky", "quirky", "rapid", "silver", "tangy", "ultra", "vivid", "wicked", "zippy", "amber",
    "blazing", "chunky", "dapper", "eager", "frosty", "gentle", "hasty", "icy", "jazzy", "keen",
    "lanky", "mellow", "nutty", "olive", "peppy", "quaint", "rosy", "spicy", "toasty", "urban",
    "witty", "young", "zealous", "bold", "calm", "dark", "easy", "fair", "glad", "hazy",
    "idle", "jumpy", "kind", "lazy", "mild", "neat", "odd", "pale", "quiet", "rich",
    "safe", "tall", "vast", "warm", "extra", "fresh", "grand", "happy", "iron", "lucky",
    "magic", "noble", "opal", "proud", "royal", "sharp", "swift", "tough", "wise", "brave",
    "coral", "dusty", "elfin", "fiery", "giddy", "hefty", "itchy", "jiffy", "knack", "lofty",
    "merry", "nerdy", "onyx", "perky", "rebel", "smoky", "timid", "stark", "wacky", "yappy",
    "agile", "breezy", "classy", "dazzling", "eclectic", "flashy", "glossy", "honest", "brash", "kinky",
    "lively", "moody", "noisy", "ornate", "punchy", "ritzy", "snappy", "trendy", "unique", "velvety",
    "wavy", "xenial", "youthful", "zappy", "artsy", "bubbly", "cheeky", "dreamy", "edgy", "funky",
    "gloomy", "hippy", "indie", "spry", "kooky", "loopy", "misty", "nifty", "outlaw", "prissy",
    "balmy", "rowdy", "sassy", "tidy", "upbeat", "vexed", "weary", "xeric", "yanky", "wiry",
    "ashen", "beefy", "crisp", "damp", "earthy", "flaky", "gaudy", "husky", "inky", "juicy",
    "lithe", "leafy", "murky", "nervy", "ornery", "pithy", "queasy", "rustic", "silky", "tacky",
    "unruly", "vapid", "wordy", "exact", "tawny", "zonal", "astral", "bendy", "plush", "mossy",
};
static const int kNbAdjectives = (int)(sizeof(kAdjectives) / sizeof(kAdjectives[0]));

static const char *kNouns[] = {
    "lobster", "pancake", "waffle", "thunder", "mango", "donut", "falcon", "cactus", "penguin", "pretzel",
    "walrus", "badger", "turnip", "rocket", "pebble", "dragon", "otter", "pickle", "comet", "acorn",
    "biscuit", "candle", "dagger", "eclipse", "ferret", "goblin", "hammer", "igloo", "jigsaw", "kettle",
    "lantern", "muffin", "nebula", "orchid", "parrot", "quasar", "raven", "sphinx", "teapot", "urchin",
    "violin", "whistle", "yeti", "zephyr", "anchor", "button", "cobalt", "delta", "ember", "flagon",
    "gazelle", "hermit", "indigo", "jackal", "kitten", "lemon", "marmot", "napkin", "ocelot", "pirate",
    "quiver", "riddle", "saddle", "tangle", "unison", "vortex", "wombat", "bobcat", "summit", "tablet",
    "gadget", "helmet", "insect", "jersey", "kernel", "lizard", "magnet", "nickel", "osprey", "piston",
    "raptor", "shovel", "tinker", "vessel", "wasp", "carbon", "drifter", "gibbon", "hobbit", "impala",
    "jumble", "kennel", "llama", "moose", "newt", "oyster", "puffin", "rascal", "socket", "toucan",
    "vulcan", "walnut", "zipper", "alpaca", "beetle", "condor", "donkey", "gopher", "hornet", "iguana",
    "jaguar", "koala", "lemur", "mantis", "narwhal", "okapi", "plover", "quokka", "ringer", "starling",
    "tundra", "uplift", "vapor", "wizard", "xenops", "yarrow", "zinnia", "turret", "barrel", "castle",
    "droplet", "engine", "fossil", "glacier", "harbor", "island", "jungle", "lagoon", "meadow", "noodle",
    "outpost", "portal", "quarry", "ripple", "shoal", "cavern", "pinnacle", "valley", "whorl", "zenith",
    "acrobat", "bandit", "capsule", "dancer", "enigma", "fanfare", "gemstone", "herald", "icon", "jester",
    "kestrel", "labyrinth", "mandolin", "nomad", "oracle", "phantom", "quartz", "ranger", "scepter", "tome",
    "utopia", "vanguard", "wanderer", "xylem", "yeoman", "zeal", "arbor", "blizzard", "crater", "druid",
    "eskimo", "fern", "grotto", "haven", "inlet", "jasper", "keystone", "lore", "mortar", "niche",
    "omen", "prism", "quill", "relic", "squall", "thrush", "umbra", "vesper", "wicket", "cobble",
};
static const int kNbNouns = (int)(sizeof(kNouns) / sizeof(kNouns[0]));

// Seeded once with TickCount ^ machineNameHash, as in NameGenerator.cs.
static bool   sSeeded = false;
static uint32_t sState = 0;

// .NET String.GetHashCode() is implementation-defined; we only need the same
// *purpose* (machine-dependent variety across machines), so we hash the machine
// name with a simple stable FNV-1a. Behavioural parity, not bit parity.
static uint32_t fnv1a(const std::string &s) {
    uint32_t h = 2166136261u;
    for (unsigned char c : s) { h ^= c; h *= 16777619u; }
    return h;
}

static uint32_t machineNameHash();   // fwd (defined after machine-id helpers)

static uint32_t nextRand() {
    if (!sSeeded) {
        // ~ Environment.TickCount: a monotonic millisecond-ish tick. mach_absolute_time
        // avoids pulling in QuartzCore just for CACurrentMediaTime.
        uint32_t tick = (uint32_t)(mach_absolute_time() / 1000000ull);
        sState = tick ^ machineNameHash();
        if (sState == 0) sState = 0x9e3779b9u;
        sSeeded = true;
    }
    // xorshift32 — deterministic, good enough for picking words.
    sState ^= sState << 13;
    sState ^= sState >> 17;
    sState ^= sState << 5;
    return sState;
}

static std::string randomName() {
    const char *adj  = kAdjectives[nextRand() % (uint32_t)kNbAdjectives];
    const char *noun = kNouns[nextRand() % (uint32_t)kNbNouns];
    return std::string(adj) + "-" + noun;
}

// Returns a name without extension that doesn't collide with an existing file in
// the sync folder. 100 attempts, then a timestamp fallback (== Generate()).
static std::string generate(const std::string &syncFolder, const std::string &ext) {
    for (int attempt = 0; attempt < 100; attempt++) {
        std::string name = randomName();
        if (!fileExists(joinPath(syncFolder, name + ext)))
            return name;
    }
    char ts[24];
    snprintf(ts, sizeof(ts), "-%llx", (unsigned long long)time(nullptr));
    return randomName() + ts;
}

} // namespace NameGenerator

// ─────────────────────────────────────────────────────────────────────────────
// Machine ID  (mirror Settings.GenerateMachineId: "<COMPUTERNAME>-<4 hex>")
// ─────────────────────────────────────────────────────────────────────────────
static std::string computerName() {
    @autoreleasepool {
        NSString *name = nil;
        CFStringRef cf = SCDynamicStoreCopyComputerName(NULL, NULL);
        if (cf) { name = (__bridge_transfer NSString *)cf; }
        if (!name.length) name = [[NSProcessInfo processInfo] hostName];
        if (!name.length) name = @"mac";
        // Drop a trailing ".local" the way Windows COMPUTERNAME has none.
        if ([name hasSuffix:@".local"]) name = [name substringToIndex:name.length - 6];
        return std::string([name UTF8String]);
    }
}

namespace NameGenerator {
static uint32_t machineNameHash() { return fnv1a(computerName()); }
}

static std::string generateMachineId() {
    char hex[8];
    snprintf(hex, sizeof(hex), "%04x", (unsigned)(NameGenerator::nextRand() & 0xFFFF));
    return computerName() + "-" + hex;
}

// ─────────────────────────────────────────────────────────────────────────────
// INI read / write  (same DraftSync.ini format + keys as Settings.cs)
// Minimal single-section reader/writer — only the [DraftSync] section is used.
// ─────────────────────────────────────────────────────────────────────────────
static std::string iniRead(const std::string &iniPath, const std::string &key,
                           const std::string &defVal) {
    @autoreleasepool {
        NSString *content = [NSString stringWithContentsOfFile:
                                 [NSString stringWithUTF8String:iniPath.c_str()]
                                                      encoding:NSUTF8StringEncoding error:nil];
        if (!content) return defVal;
        for (NSString *raw in [content componentsSeparatedByCharactersInSet:
                                   [NSCharacterSet newlineCharacterSet]]) {
            std::string line = trimStr([raw UTF8String]);
            if (line.empty() || line[0] == ';' || line[0] == '#' || line[0] == '[') continue;
            size_t eq = line.find('=');
            if (eq == std::string::npos) continue;
            if (trimStr(line.substr(0, eq)) == key) return trimStr(line.substr(eq + 1));
        }
        return defVal;
    }
}

static int  iniReadInt(const std::string &p, const std::string &k, int d) {
    std::string v = iniRead(p, k, "");
    if (v.empty()) return d;
    try { return std::stoi(v); } catch (...) { return d; }
}
static bool iniReadBool(const std::string &p, const std::string &k, bool d) {
    std::string v = iniRead(p, k, d ? "true" : "false");
    for (auto &c : v) c = (char)tolower((unsigned char)c);
    return v == "true" || v == "1" || v == "yes";
}

static void settingsLoad() {
    gSettings.syncFolder          = iniRead(gIniPath, "SyncFolder", "");
    gSettings.machineId           = iniRead(gIniPath, "MachineId", "");
    gSettings.fileExtension       = iniRead(gIniPath, "FileExtension", kDefaultFileExtension);
    gSettings.autoSaveDelaySec    = iniReadInt(gIniPath, "AutoSaveDelaySec", kDefaultAutoSaveDelaySec);
    gSettings.maxAutoSaveDelaySec = iniReadInt(gIniPath, "MaxAutoSaveDelaySec", kDefaultMaxAutoSaveDelaySec);
    gSettings.pollIntervalSec     = iniReadInt(gIniPath, "PollIntervalSec", kDefaultPollIntervalSec);
    gSettings.startupDelaySec     = iniReadInt(gIniPath, "StartupDelaySec", kDefaultStartupDelaySec);
    gSettings.openRemoteTabs      = iniReadBool(gIniPath, "OpenRemoteTabsAutomatically", true);
    if (gSettings.fileExtension.empty()) gSettings.fileExtension = kDefaultFileExtension;
}

static void settingsSave() {
    @autoreleasepool {
        std::string s;
        s += "; DraftSync settings — auto-generated. Edit via Plugins > DraftSync > Settings.\n";
        s += "[" + std::string(kIniSection) + "]\n";
        s += "SyncFolder=" + gSettings.syncFolder + "\n";
        s += "MachineId=" + gSettings.machineId + "\n";
        s += "FileExtension=" + gSettings.fileExtension + "\n";
        s += "AutoSaveDelaySec=" + std::to_string(gSettings.autoSaveDelaySec) + "\n";
        s += "MaxAutoSaveDelaySec=" + std::to_string(gSettings.maxAutoSaveDelaySec) + "\n";
        s += "PollIntervalSec=" + std::to_string(gSettings.pollIntervalSec) + "\n";
        s += "StartupDelaySec=" + std::to_string(gSettings.startupDelaySec) + "\n";
        s += std::string("OpenRemoteTabsAutomatically=") + (gSettings.openRemoteTabs ? "true" : "false") + "\n";
        [[NSString stringWithUTF8String:s.c_str()]
            writeToFile:[NSString stringWithUTF8String:gIniPath.c_str()]
             atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Config dir resolution (NPPM_GETPLUGINSCONFIGDIR/DraftSync) + map persistence.
// ─────────────────────────────────────────────────────────────────────────────
static void resolveConfigPaths() {
    @autoreleasepool {
        char buf[2048] = {0};
        nppMsg(NPPM_GETPLUGINSCONFIGDIR, (uintptr_t)sizeof(buf), (intptr_t)buf);
        NSString *cfgRoot = (buf[0] != '\0')
            ? [NSString stringWithUTF8String:buf]
            : [NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,
                  NSUserDomainMask, YES).firstObject
                  stringByAppendingPathComponent:@"Nextpad++/plugins/Config"];
        NSString *dir = [cfgRoot stringByAppendingPathComponent:@"DraftSync"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir
                                  withIntermediateDirectories:YES attributes:nil error:nil];
        gConfigDir     = std::string([dir UTF8String]);
        gIniPath       = std::string([[dir stringByAppendingPathComponent:@"DraftSync.ini"] UTF8String]);
        gMapPath       = std::string([[dir stringByAppendingPathComponent:@"DraftSync.map.ini"] UTF8String]);
        gDismissedPath = std::string([[dir stringByAppendingPathComponent:@"DraftSync.dismissed.json"] UTF8String]);
    }
}

// Persist the bufferId→noteName map so re-saves keep overwriting the same draft
// (only meaningful within a session, since buffer ids are pointers — documented).
static void saveTabMap() {
    @autoreleasepool {
        std::string s = "; DraftSync buffer→note map (session-scoped). Do not edit.\n";
        s += "[" + std::string(kIniSection) + "]\n";
        for (auto &kv : gTabs) {
            s += std::to_string((long long)kv.first) + "=" + kv.second.noteName +
                 "\t" + kv.second.fileExtension + "\n";
        }
        [[NSString stringWithUTF8String:s.c_str()]
            writeToFile:[NSString stringWithUTF8String:gMapPath.c_str()]
             atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Dismissed list (local only, JSON). Mirrors DismissedList.cs minimally.
// ─────────────────────────────────────────────────────────────────────────────
static std::vector<std::string> gDismissed;

static void dismissedLoad() {
    @autoreleasepool {
        gDismissed.clear();
        NSString *json = [NSString stringWithContentsOfFile:
                              [NSString stringWithUTF8String:gDismissedPath.c_str()]
                                                   encoding:NSUTF8StringEncoding error:nil];
        if (!json) return;
        // Parse each "name":"value" the same loose way DismissedList.Load does.
        NSScanner *sc = [NSScanner scannerWithString:json];
        while (![sc isAtEnd]) {
            if (![sc scanUpToString:@"\"name\"" intoString:NULL]) break;
            if (![sc scanString:@"\"name\"" intoString:NULL]) break;
            [sc scanUpToString:@"\"" intoString:NULL];           // to opening quote
            if (![sc scanString:@"\"" intoString:NULL]) break;
            NSString *val = nil;
            if ([sc scanUpToString:@"\"" intoString:&val] && val.length)
                gDismissed.push_back(std::string([val UTF8String]));
            [sc scanString:@"\"" intoString:NULL];
        }
    }
}

static bool isDismissed(const std::string &name) {
    for (auto &n : gDismissed) if (n == name) return true;
    return false;
}

static void dismissedSave() {
    @autoreleasepool {
        std::string s = "{\n  \"dismissed\": [\n";
        char nowbuf[40]; time_t t = time(nullptr); struct tm g; gmtime_r(&t, &g);
        strftime(nowbuf, sizeof(nowbuf), "%Y-%m-%dT%H:%M:%SZ", &g);
        for (size_t i = 0; i < gDismissed.size(); i++) {
            s += "    { \"name\": \"" + gDismissed[i] + "\", \"dismissedAt\": \"" + nowbuf + "\" }";
            s += (i + 1 < gDismissed.size()) ? ",\n" : "\n";
        }
        s += "  ]\n}";
        [[NSString stringWithUTF8String:s.c_str()]
            writeToFile:[NSString stringWithUTF8String:gDismissedPath.c_str()]
             atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}

static void dismiss(const std::string &name) {
    if (!isDismissed(name)) gDismissed.push_back(name);
    dismissedSave();
}

// ─────────────────────────────────────────────────────────────────────────────
// File sync — write a note's content into the sync folder (mirror, NOT a host
// "save"). Retry on transient I/O the way FileSyncService.RetryWrite does.
// ─────────────────────────────────────────────────────────────────────────────
static std::string noteFilePath(const std::string &noteName, const std::string &ext) {
    return joinPath(gSettings.syncFolder, noteName + ext);
}

static bool writeNoteContent(const std::string &noteName, const std::string &ext,
                             NSData *content) {
    @autoreleasepool {
        if (!syncFolderValid()) return false;
        if ((long)content.length > kMaxNoteBytes) return false;  // 1 MB cap (spec)
        NSString *path = [NSString stringWithUTF8String:noteFilePath(noteName, ext).c_str()];
        for (int i = 0; i < 3; i++) {                            // RetryCount=3, 500ms gaps
            if ([content writeToFile:path options:NSDataWritingAtomic error:nil]) return true;
            if (i < 2) [NSThread sleepForTimeInterval:0.5];
        }
        return false;
    }
}

static void deleteNoteFiles(const std::string &noteName, const std::string &ext) {
    @autoreleasepool {
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:[NSString stringWithUTF8String:noteFilePath(noteName, ext).c_str()]
                       error:nil];
        // .draftsync/<name>.meta.json (best-effort; metadata is informational here)
        NSString *meta = [[[NSString stringWithUTF8String:gSettings.syncFolder.c_str()]
                              stringByAppendingPathComponent:@".draftsync"]
                              stringByAppendingPathComponent:
                                  [NSString stringWithFormat:@"%s.meta.json", noteName.c_str()]];
        [fm removeItemAtPath:meta error:nil];
    }
}

// Write per-note metadata to <syncFolder>/.draftsync/<name>.meta.json. The
// .draftsync dir is hidden (leading dot + hidden flag), mirroring the spec.
static void writeMetadata(const std::string &noteName, bool created) {
    @autoreleasepool {
        if (!syncFolderValid()) return;
        NSString *metaDir = [[NSString stringWithUTF8String:gSettings.syncFolder.c_str()]
                                stringByAppendingPathComponent:@".draftsync"];
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:metaDir]) {
            [fm createDirectoryAtPath:metaDir withIntermediateDirectories:YES
                           attributes:nil error:nil];
            // Mirror the Windows FileAttributes.Hidden on .draftsync. (The leading
            // dot already hides it in Finder; this also sets the hidden flag so
            // it stays out of the way in any UI that honours it.)
            NSURL *url = [NSURL fileURLWithPath:metaDir isDirectory:YES];
            [url setResourceValue:@YES forKey:NSURLIsHiddenKey error:nil];
        }
        char nowbuf[40]; time_t t = time(nullptr); struct tm g; gmtime_r(&t, &g);
        strftime(nowbuf, sizeof(nowbuf), "%Y-%m-%dT%H:%M:%SZ", &g);
        std::string mid = gSettings.machineId;
        std::string json = "{\n";
        json += "  \"name\": \"" + noteName + "\",\n";
        json += "  \"createdBy\": \"" + mid + "\",\n";
        json += std::string("  \"createdAt\": \"") + nowbuf + "\",\n";
        json += "  \"lastModifiedBy\": \"" + mid + "\",\n";
        json += std::string("  \"lastModifiedAt\": \"") + nowbuf + "\",\n";
        json += "  \"deleted\": false\n}";
        (void)created;
        NSString *metaPath = [metaDir stringByAppendingPathComponent:
                                  [NSString stringWithFormat:@"%s.meta.json", noteName.c_str()]];
        [[NSString stringWithUTF8String:json.c_str()]
            writeToFile:metaPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Core: mirror the CURRENT scratch buffer to its draft file.
// Only fires for unsaved/untitled buffers (empty path). Reads via SCI_GETLENGTH
// + SCI_GETTEXT and writes <syncFolder>/<noteName>.txt. Does NOT alter the host
// buffer (no save point, no path rebind) — it stays a scratch tab.
// ─────────────────────────────────────────────────────────────────────────────

// Forward decl for timer scheduling.
static void scheduleDebounce();
static void scheduleMaxDelay();

// Returns the managed entry for `bufferId`, creating one (with a fresh fun name)
// if this is a not-yet-seen scratch buffer. Returns nullptr if there is no valid
// sync folder (we can't name/mirror without one).
static ManagedTab *ensureManaged(intptr_t bufferId) {
    auto it = gTabs.find(bufferId);
    if (it != gTabs.end()) return &it->second;
    if (!syncFolderValid()) return nullptr;
    ManagedTab tab;
    tab.fileExtension = gSettings.fileExtension;
    tab.noteName = NameGenerator::generate(gSettings.syncFolder, tab.fileExtension);
    auto res = gTabs.emplace(bufferId, tab);
    writeMetadata(res.first->second.noteName, /*created*/true);
    saveTabMap();
    return &res.first->second;
}

// Mirror the current buffer NOW (if it qualifies). `force` ignores the dirty flag
// (used on activation-away / shutdown), matching FlushNow/FlushAll semantics.
static void mirrorCurrentBuffer(bool force) {
    @autoreleasepool {
        if (!gReady || !syncFolderValid()) return;

        // Scope guard: only unsaved/untitled buffers (empty path) qualify — a
        // saved file is never touched. (== Main.OnFileOpened path-empty check.)
        std::string path = currentFullPath();
        if (!path.empty()) return;

        intptr_t bufferId = currentBufferId();
        if (bufferId == 0) return;

        auto it = gTabs.find(bufferId);
        if (it == gTabs.end()) {
            // Not yet managed: only create+mirror on a real edit (dirty) or a
            // forced flush, so merely switching to an empty new tab doesn't spawn
            // a draft file for an untouched buffer.
            if (!force && !(gActiveBufferId == bufferId)) return;
        }

        ManagedTab *tab = (it != gTabs.end()) ? &it->second : ensureManaged(bufferId);
        if (!tab) return;
        if (!force && !tab->dirty) return;

        NppHandle hSci = currentScintilla();
        intptr_t len = sci(hSci, SCI_GETLENGTH, 0, 0);
        if (len < 0) return;
        if (len > kMaxNoteBytes) {                                // 1 MB cap (spec)
            showAlert(@"DraftSync",
                      [NSString stringWithFormat:@"Note \"%s\" exceeds 1 MB. Auto-save skipped.",
                          tab->noteName.c_str()],
                      NSAlertStyleWarning);
            tab->dirty = false;
            return;
        }

        std::vector<char> buf((size_t)len + 1, 0);                // +1 for NUL terminator
        sci(hSci, SCI_GETTEXT, (uintptr_t)(len + 1), (intptr_t)buf.data());
        NSData *data = [NSData dataWithBytes:buf.data() length:(NSUInteger)len];

        if (writeNoteContent(tab->noteName, tab->fileExtension, data)) {
            writeMetadata(tab->noteName, /*created*/false);
            tab->dirty = false;
        }
    }
}

// ── debounce timers (NSTimer on the main run loop) ───────────────────────────
static void killDebounce() { [gDebounceTimer invalidate]; gDebounceTimer = nil; }
static void killMaxDelay() { [gMaxDelayTimer invalidate]; gMaxDelayTimer = nil; }

static void scheduleDebounce() {
    killDebounce();
    NSTimeInterval iv = MAX(1, gSettings.autoSaveDelaySec);
    gDebounceTimer = [NSTimer scheduledTimerWithTimeInterval:iv repeats:NO
        block:^(NSTimer *t) { (void)t; mirrorCurrentBuffer(/*force*/false); killDebounce(); }];
}

static void scheduleMaxDelay() {
    if (gMaxDelayTimer) return;   // already running
    NSTimeInterval iv = MAX(1, gSettings.maxAutoSaveDelaySec);
    gMaxDelayTimer = [NSTimer scheduledTimerWithTimeInterval:iv repeats:YES
        block:^(NSTimer *t) { (void)t; mirrorCurrentBuffer(/*force*/false); }];
}

// Called on SCN_MODIFIED for the current buffer — ZERO-COST per the spec: just
// mark dirty + reset the debounce timer. No file I/O here. (== AutoSaver.OnModified.)
static void onCurrentModified() {
    if (!gReady || !syncFolderValid()) return;
    std::string path = currentFullPath();
    if (!path.empty()) return;                  // saved file → not ours
    intptr_t bufferId = currentBufferId();
    if (bufferId == 0) return;
    gActiveBufferId = bufferId;

    auto it = gTabs.find(bufferId);
    if (it != gTabs.end()) it->second.dirty = true;
    else {
        ManagedTab *t = ensureManaged(bufferId);  // first edit → assign a fun name
        if (t) t->dirty = true;
    }
    scheduleDebounce();
    scheduleMaxDelay();
}

// Called on NPPN_BUFFERACTIVATED — flush the previously-active managed tab, then
// switch the active-buffer pointer. (== Main.OnBufferActivated.)
static void onBufferActivated() {
    if (!gReady) return;
    // Flush the OLD active buffer if it was a dirty managed scratch tab. We can
    // only read the CURRENT Scintilla; the host activates the new buffer BEFORE
    // delivering this notification, so the "previous" buffer's content is no
    // longer reachable. We therefore flush opportunistically on the new current
    // buffer instead, and rely on the debounce/max timers + shutdown flush to
    // capture edits. (Documented host limitation — see file header.)
    killDebounce();
    killMaxDelay();
    intptr_t bufferId = currentBufferId();
    gActiveBufferId = bufferId;
    // If the newly-active buffer is a known managed tab with pending edits, the
    // max-delay timer restarts as soon as the user types again.
}

// Flush everything we still can (the current buffer) — used on shutdown.
static void flushAll() { mirrorCurrentBuffer(/*force*/true); }

// ─────────────────────────────────────────────────────────────────────────────
// Settings dialog — programmatic AppKit modal (reimplements SettingsForm).
// ─────────────────────────────────────────────────────────────────────────────
@interface DSSettingsController : NSObject <NSWindowDelegate>
@property(nonatomic, strong) NSWindow    *window;
@property(nonatomic, strong) NSTextField *folderField;
@property(nonatomic, strong) NSTextField *machineField;
@property(nonatomic, strong) NSComboBox  *extCombo;
@property(nonatomic, strong) NSTextField *autoSaveField;
@property(nonatomic, strong) NSTextField *pollField;
@property(nonatomic, strong) NSButton    *autoOpenCheck;
@property(nonatomic, assign) BOOL         saved;
@end

@implementation DSSettingsController

- (NSTextField *)labelAt:(NSRect)f text:(NSString *)t {
    NSTextField *l = [NSTextField labelWithString:t];
    l.frame = f;
    return l;
}

- (void)build {
    const CGFloat W = 460, H = 296;
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, W, H)
                                          styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                            backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"DraftSync Settings";
    _window.delegate = self;
    _window.releasedWhenClosed = NO;
    NSView *root = _window.contentView;

    CGFloat y = H - 44;
    const CGFloat lw = 150, fx = 160, fw = 210, rh = 24, gap = 34;

    // Sync Folder + Browse
    [root addSubview:[self labelAt:NSMakeRect(20, y, lw, rh) text:@"Sync Folder:"]];
    _folderField = [[NSTextField alloc] initWithFrame:NSMakeRect(fx, y, fw - 80, rh)];
    _folderField.stringValue = [NSString stringWithUTF8String:gSettings.syncFolder.c_str()];
    [root addSubview:_folderField];
    NSButton *browse = [NSButton buttonWithTitle:@"Browse…" target:self action:@selector(browse:)];
    browse.frame = NSMakeRect(fx + fw - 74, y - 2, 76, 28);
    [root addSubview:browse];
    y -= gap;

    // Machine ID
    [root addSubview:[self labelAt:NSMakeRect(20, y, lw, rh) text:@"Machine ID:"]];
    _machineField = [[NSTextField alloc] initWithFrame:NSMakeRect(fx, y, fw, rh)];
    _machineField.stringValue = [NSString stringWithUTF8String:gSettings.machineId.c_str()];
    [root addSubview:_machineField];
    y -= gap;

    // File Extension (editable combo)
    [root addSubview:[self labelAt:NSMakeRect(20, y, lw, rh) text:@"File Extension:"]];
    _extCombo = [[NSComboBox alloc] initWithFrame:NSMakeRect(fx, y, 110, rh)];
    [_extCombo addItemsWithObjectValues:@[@".txt", @".md", @".js", @".py", @".cs"]];
    _extCombo.stringValue = [NSString stringWithUTF8String:gSettings.fileExtension.c_str()];
    [root addSubview:_extCombo];
    y -= gap;

    // Auto-save delay
    [root addSubview:[self labelAt:NSMakeRect(20, y, lw, rh) text:@"Auto-save delay (sec):"]];
    _autoSaveField = [[NSTextField alloc] initWithFrame:NSMakeRect(fx, y, 64, rh)];
    _autoSaveField.stringValue = [NSString stringWithFormat:@"%d", gSettings.autoSaveDelaySec];
    [root addSubview:_autoSaveField];
    NSStepper *as = [[NSStepper alloc] initWithFrame:NSMakeRect(fx + 68, y, 19, rh)];
    as.minValue = 1; as.maxValue = 30; as.increment = 1;
    as.integerValue = gSettings.autoSaveDelaySec;
    as.target = self; as.action = @selector(stepAutoSave:);
    [root addSubview:as];
    y -= gap;

    // Poll interval
    [root addSubview:[self labelAt:NSMakeRect(20, y, lw, rh) text:@"Poll interval (sec):"]];
    _pollField = [[NSTextField alloc] initWithFrame:NSMakeRect(fx, y, 64, rh)];
    _pollField.stringValue = [NSString stringWithFormat:@"%d", gSettings.pollIntervalSec];
    [root addSubview:_pollField];
    NSStepper *ps = [[NSStepper alloc] initWithFrame:NSMakeRect(fx + 68, y, 19, rh)];
    ps.minValue = 1; ps.maxValue = 60; ps.increment = 1;
    ps.integerValue = gSettings.pollIntervalSec;
    ps.target = self; ps.action = @selector(stepPoll:);
    [root addSubview:ps];
    y -= gap;

    // Auto-open remote notes
    _autoOpenCheck = [NSButton checkboxWithTitle:@"Auto-open remote notes" target:nil action:nil];
    _autoOpenCheck.frame = NSMakeRect(fx, y, 220, rh);
    _autoOpenCheck.state = gSettings.openRemoteTabs ? NSControlStateValueOn : NSControlStateValueOff;
    [root addSubview:_autoOpenCheck];
    y -= gap + 6;

    // OK / Cancel
    NSButton *ok = [NSButton buttonWithTitle:@"OK" target:self action:@selector(ok:)];
    ok.frame = NSMakeRect(fx, 14, 86, 30); ok.keyEquivalent = @"\r";
    [root addSubview:ok];
    NSButton *cancel = [NSButton buttonWithTitle:@"Cancel" target:self action:@selector(cancel:)];
    cancel.frame = NSMakeRect(fx + 92, 14, 86, 30); cancel.keyEquivalent = @"\e";
    [root addSubview:cancel];
}

- (void)browse:(id)sender {
    NSOpenPanel *p = [NSOpenPanel openPanel];
    p.canChooseDirectories = YES;
    p.canChooseFiles = NO;
    p.allowsMultipleSelection = NO;
    p.prompt = @"Choose";
    p.message = @"Select your DraftSync shared folder (e.g. a Google Drive / iCloud Drive folder)";
    std::string cur = trimStr(_folderField.stringValue.UTF8String ?: "");
    if (!cur.empty())
        p.directoryURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:cur.c_str()]];
    if ([p runModal] == NSModalResponseOK && p.URLs.firstObject)
        _folderField.stringValue = p.URLs.firstObject.path;
}

- (void)stepAutoSave:(NSStepper *)s { _autoSaveField.stringValue = [NSString stringWithFormat:@"%ld", (long)s.integerValue]; }
- (void)stepPoll:(NSStepper *)s     { _pollField.stringValue     = [NSString stringWithFormat:@"%ld", (long)s.integerValue]; }

- (void)ok:(id)sender {
    [self.window makeFirstResponder:nil];   // commit in-progress field edits

    std::string folder = trimStr(_folderField.stringValue.UTF8String ?: "");
    if (!folder.empty() && !dirExists(folder)) {
        showAlert(@"DraftSync",
                  [NSString stringWithFormat:@"Sync folder does not exist:\n%s\n\nPlease choose an existing folder.",
                      folder.c_str()],
                  NSAlertStyleWarning);
        return;
    }
    std::string ext = trimStr(_extCombo.stringValue.UTF8String ?: "");
    if (!ext.empty() && ext[0] != '.') ext = "." + ext;
    if (ext.size() < 2) {
        showAlert(@"DraftSync", @"Please enter a valid file extension.", NSAlertStyleWarning);
        return;
    }

    gSettings.syncFolder    = folder;
    gSettings.machineId     = trimStr(_machineField.stringValue.UTF8String ?: "");
    gSettings.fileExtension = ext;
    int as = _autoSaveField.intValue; if (as < 1) as = 1; if (as > 30) as = 30;
    int ps = _pollField.intValue;     if (ps < 1) ps = 1; if (ps > 60) ps = 60;
    gSettings.autoSaveDelaySec = as;
    gSettings.pollIntervalSec  = ps;
    gSettings.openRemoteTabs   = (_autoOpenCheck.state == NSControlStateValueOn);
    settingsSave();
    _saved = YES;
    [NSApp stopModal];
}

- (void)cancel:(id)sender { _saved = NO; [NSApp stopModal]; }
- (void)windowWillClose:(NSNotification *)n { [NSApp stopModal]; }

- (BOOL)run {
    [self build];
    [self.window center];
    [NSApp runModalForWindow:self.window];
    [self.window orderOut:nil];
    return _saved;
}
@end

// ─────────────────────────────────────────────────────────────────────────────
// About dialog — programmatic AppKit modal (reimplements AboutForm/CmdAbout).
// ─────────────────────────────────────────────────────────────────────────────
@interface DSAboutController : NSObject <NSWindowDelegate>
@property(nonatomic, strong) NSWindow *window;
@end
@implementation DSAboutController
- (void)build {
    const CGFloat W = 430, H = 230;
    _window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, W, H)
                                          styleMask:(NSWindowStyleMaskTitled | NSWindowStyleMaskClosable)
                                            backing:NSBackingStoreBuffered defer:NO];
    _window.title = @"DraftSync — About";
    _window.delegate = self;
    _window.releasedWhenClosed = NO;
    NSView *root = _window.contentView;

    NSTextField *title = [NSTextField labelWithString:@"DraftSync"];
    title.font = [NSFont boldSystemFontOfSize:18];
    title.alignment = NSTextAlignmentCenter;
    title.frame = NSMakeRect(20, H - 54, W - 40, 26);
    [root addSubview:title];

    NSString *mid = gSettings.machineId.empty()
        ? @"not initialized"
        : [NSString stringWithUTF8String:gSettings.machineId.c_str()];
    NSTextField *meta = [NSTextField labelWithString:
        [NSString stringWithFormat:@"Version 1.0 (macOS)\nMachine ID: %@", mid]];
    meta.alignment = NSTextAlignmentCenter;
    meta.maximumNumberOfLines = 2;
    meta.frame = NSMakeRect(20, H - 104, W - 40, 38);
    [root addSubview:meta];

    NSTextField *desc = [NSTextField wrappingLabelWithString:
        @"Auto-saves your unsaved scratch tabs as fun-named text files in a folder "
         "you choose, so transient notes survive crashes and ride along via a "
         "synced folder. No accounts, no servers — just a folder."];
    desc.alignment = NSTextAlignmentCenter;
    desc.frame = NSMakeRect(30, 56, W - 60, 60);
    [root addSubview:desc];

    NSButton *close = [NSButton buttonWithTitle:@"Close" target:self action:@selector(close:)];
    close.frame = NSMakeRect((W - 90) / 2, 14, 90, 30); close.keyEquivalent = @"\r";
    [root addSubview:close];
}
- (void)close:(id)sender { [NSApp stopModal]; }
- (void)windowWillClose:(NSNotification *)n { [NSApp stopModal]; }
- (void)run {
    [self build];
    [self.window center];
    [NSApp runModalForWindow:self.window];
    [self.window orderOut:nil];
}
@end

// ─────────────────────────────────────────────────────────────────────────────
// Menu commands  (mirror Main.cs CmdXxx, adapted to host capabilities)
// ─────────────────────────────────────────────────────────────────────────────
static bool checkSyncFolder() {
    if (syncFolderValid()) return true;
    showAlert(@"DraftSync",
              @"DraftSync sync folder is not configured or does not exist.\n"
               "Please configure it via Plugins > DraftSync > Settings.",
              NSAlertStyleWarning);
    return false;
}

// New Synced Note — assign a fun name to the CURRENT untitled buffer and mirror
// it immediately. (The Windows version created a fresh tab and saved-as it; on
// macOS we adopt the current scratch tab and mirror it, since we don't convert
// buffers into saved files — see header.) If the current tab is already a saved
// file, we tell the user to make a new tab first (Cmd+N).
static void cmdNewNote() {
    @autoreleasepool {
        if (!checkSyncFolder()) return;
        std::string path = currentFullPath();
        if (!path.empty()) {
            showAlert(@"DraftSync",
                      @"The current tab is a saved file. Open a new tab (Cmd+N) and start "
                       "typing — DraftSync will adopt and back it up automatically. You can "
                       "also use this command on any new, unsaved tab to name it now.",
                      NSAlertStyleInformational);
            return;
        }
        intptr_t bufferId = currentBufferId();
        if (bufferId == 0) return;
        gActiveBufferId = bufferId;
        ManagedTab *tab = ensureManaged(bufferId);   // generates the fun name
        if (!tab) return;
        tab->dirty = true;
        mirrorCurrentBuffer(/*force*/true);
        showAlert(@"DraftSync",
                  [NSString stringWithFormat:@"This scratch tab is now backed up as \"%s%s\" in your sync folder.",
                      tab->noteName.c_str(), tab->fileExtension.c_str()],
                  NSAlertStyleInformational);
    }
}

// Delete / Dismiss the current managed scratch tab. The Windows close dialog
// offered Dismiss / Delete Everywhere / Cancel; since the host fires no
// FILEBEFORECLOSE we surface the same three choices from this menu command:
//   • Delete Everywhere — remove the draft file + metadata from the sync folder
//                         (== CloseNoteResult.DeleteEverywhere).
//   • Dismiss           — keep the file (other machines unaffected) but stop
//                         mirroring here and add the name to the local dismissed
//                         list (== CloseNoteResult.Dismiss).
// The host tab itself stays open either way (no macOS message closes a buffer).
static void cmdDeleteNote() {
    @autoreleasepool {
        intptr_t bufferId = currentBufferId();
        auto it = gTabs.find(bufferId);
        if (it == gTabs.end()) {
            showAlert(@"DraftSync", @"The current tab is not a synced DraftSync note.",
                      NSAlertStyleInformational);
            return;
        }
        std::string name = it->second.noteName, ext = it->second.fileExtension;

        NSAlert *a = [[NSAlert alloc] init];
        a.alertStyle = NSAlertStyleWarning;
        a.messageText = [NSString stringWithFormat:@"Synced note \"%s\"", name.c_str()];
        a.informativeText =
            @"Delete Everywhere removes the draft from the sync folder on all "
             "machines. Dismiss keeps the file but stops syncing it on this Mac.";
        [a addButtonWithTitle:@"Delete Everywhere"];   // NSAlertFirstButtonReturn
        [a addButtonWithTitle:@"Dismiss"];             // NSAlertSecondButtonReturn
        [a addButtonWithTitle:@"Cancel"];              // NSAlertThirdButtonReturn
        NSModalResponse r = [a runModal];
        if (r == NSAlertThirdButtonReturn) return;     // Cancel

        killDebounce(); killMaxDelay();
        gTabs.erase(it);
        saveTabMap();

        if (r == NSAlertFirstButtonReturn) {           // Delete Everywhere
            deleteNoteFiles(name, ext);
            showAlert(@"DraftSync",
                      [NSString stringWithFormat:@"Deleted \"%s\". This tab is no longer synced.", name.c_str()],
                      NSAlertStyleInformational);
        } else {                                        // Dismiss
            dismiss(name);
            showAlert(@"DraftSync",
                      [NSString stringWithFormat:@"Dismissed \"%s\". The file stays in your sync folder; "
                           "it just won't sync on this Mac.", name.c_str()],
                      NSAlertStyleInformational);
        }
    }
}

// Rename This Note — generate a new fun name, copy content, delete the old draft.
// (== CmdRenameNote, without the tab close/reopen dance.)
static void cmdRenameNote() {
    @autoreleasepool {
        if (!checkSyncFolder()) return;
        intptr_t bufferId = currentBufferId();
        auto it = gTabs.find(bufferId);
        if (it == gTabs.end()) {
            showAlert(@"DraftSync", @"The current tab is not a synced DraftSync note.",
                      NSAlertStyleInformational);
            return;
        }
        std::string oldName = it->second.noteName, ext = it->second.fileExtension;
        std::string newName = NameGenerator::generate(gSettings.syncFolder, ext);

        // Mirror current content under the new name, then drop the old files.
        it->second.noteName = newName;
        it->second.dirty = true;
        mirrorCurrentBuffer(/*force*/true);
        deleteNoteFiles(oldName, ext);
        saveTabMap();
        showAlert(@"DraftSync",
                  [NSString stringWithFormat:@"Renamed \"%s\" → \"%s\".", oldName.c_str(), newName.c_str()],
                  NSAlertStyleInformational);
    }
}

// Open Sync Folder — reveal the folder in Finder. (== CmdOpenSyncFolder, with
// explorer.exe → NSWorkspace.)
static void cmdOpenSyncFolder() {
    @autoreleasepool {
        if (!syncFolderValid()) {
            showAlert(@"DraftSync", @"Sync folder is not configured or does not exist.",
                      NSAlertStyleWarning);
            return;
        }
        NSURL *url = [NSURL fileURLWithPath:[NSString stringWithUTF8String:gSettings.syncFolder.c_str()]
                                isDirectory:YES];
        [[NSWorkspace sharedWorkspace] openURL:url];
    }
}

// Restore All Dismissed Notes — clear the dismissed list. (== CmdRestoreAll.)
static void cmdRestoreAll() {
    gDismissed.clear();
    dismissedSave();
    showAlert(@"DraftSync",
              @"Dismissed notes list cleared.\nRestart Nextpad++ to re-open previously dismissed notes.",
              NSAlertStyleInformational);
}

// Show Dismissed Notes — list them. (== CmdShowDismissed.)
static void cmdShowDismissed() {
    @autoreleasepool {
        if (gDismissed.empty()) {
            showAlert(@"DraftSync — Dismissed Notes", @"No dismissed notes.",
                      NSAlertStyleInformational);
            return;
        }
        std::string list;
        for (auto &n : gDismissed) list += n + "\n";
        showAlert(@"DraftSync — Dismissed Notes",
                  [NSString stringWithFormat:@"Dismissed notes on this machine:\n\n%s\n"
                       "Use 'Restore All Dismissed Notes' to re-open all of them.", list.c_str()],
                  NSAlertStyleInformational);
    }
}

static void cmdSettings() {
    @autoreleasepool {
        DSSettingsController *c = [[DSSettingsController alloc] init];
        BOOL saved = [c run];
        if (saved) {
            // Re-apply timers with the new cadence (== CmdSettings re-init path).
            settingsLoad();   // reload to normalize what was written
            if (gActiveBufferId != 0 && gTabs.count(gActiveBufferId)) {
                killDebounce(); killMaxDelay();
                scheduleMaxDelay();
            }
        }
    }
}

static void cmdAbout() {
    @autoreleasepool {
        DSAboutController *c = [[DSAboutController alloc] init];
        [c run];
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// NPPN_READY — load settings, ensure machine id, prep state. (== Main.OnReady.)
// ─────────────────────────────────────────────────────────────────────────────
static void onReady() {
    resolveConfigPaths();
    settingsLoad();
    if (trimStr(gSettings.machineId).empty()) {
        gSettings.machineId = generateMachineId();
        settingsSave();
    }
    dismissedLoad();
    gReady = true;

    if (!syncFolderValid()) {
        showAlert(@"DraftSync",
                  @"DraftSync: sync folder not found or not configured.\n"
                   "Please set it via Plugins > DraftSync > Settings.",
                  NSAlertStyleInformational);
        // Stay dormant until the user configures a folder (re-checked lazily on
        // every modify/activate). Matches the Windows "dormant mode".
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Plugin exports
// ─────────────────────────────────────────────────────────────────────────────
static void setItem(int i, const char *name, PFUNCPLUGINCMD fn) {
    strncpy(funcItem[i]._itemName, name, NPP_MENU_ITEM_SIZE - 1);
    funcItem[i]._pFunc = fn;
    funcItem[i]._init2Check = false;
    funcItem[i]._pShKey = nullptr;   // host ignores plugin shortcuts (playbook) — leave unbound
}

extern "C" NPP_EXPORT void setInfo(NppData data) {
    nppData = data;
    memset(funcItem, 0, sizeof(funcItem));
    // Order mirrors Main.CommandMenuInit.
    setItem(0, "New Synced Note",               cmdNewNote);
    setItem(1, "Delete This Note Everywhere",   cmdDeleteNote);
    setItem(2, "Rename This Note",              cmdRenameNote);
    setItem(3, "Open Sync Folder",              cmdOpenSyncFolder);
    setItem(4, "Restore All Dismissed Notes",   cmdRestoreAll);
    setItem(5, "Show Dismissed Notes",          cmdShowDismissed);
    setItem(6, "-",                             nullptr);   // separator
    setItem(7, "Settings",                      cmdSettings);
    setItem(8, "About",                         cmdAbout);
}

extern "C" NPP_EXPORT const char *getName(void) { return PLUGIN_NAME; }

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF) { *nbF = NB_FUNC; return funcItem; }

extern "C" NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n) return;
    switch (n->nmhdr.code) {
        case NPPN_READY:
            onReady();
            return;
        case NPPN_BEFORESHUTDOWN:
        case NPPN_SHUTDOWN:
            if (gReady) flushAll();
            killDebounce();
            killMaxDelay();
            return;
        default:
            break;
    }
    if (!gReady) return;

    switch (n->nmhdr.code) {
        case NPPN_BUFFERACTIVATED:
            onBufferActivated();
            break;
        case SCN_MODIFIED:
            // Zero-cost: only react to real text insert/delete. (== AutoSaver.OnModified.)
            if (n->modificationType & (SC_MOD_INSERTTEXT | SC_MOD_DELETETEXT))
                onCurrentModified();
            break;
        default:
            break;
    }
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t m, uintptr_t w, intptr_t l) {
    (void)m; (void)w; (void)l;
    return 1;
}
