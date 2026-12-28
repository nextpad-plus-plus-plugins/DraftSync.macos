// DsyProbe — in-app probe for DraftSync.macos. NOT part of the plugin.
// PREREQ (orchestrator seeds before launch): plugins/Config/DraftSync.ini with
//   [DraftSync]
//   SyncFolder=/tmp/claude-502/g08f-probe/dsy-sync
//   MachineId=probe-mac
//   AutoSaveDelaySec=1
//   MaxAutoSaveDelaySec=3
//   PollIntervalSec=1
//   StartupDelaySec=0
//   OpenRemoteTabsAutomatically=false
// and an empty /tmp/claude-502/g08f-probe/dsy-sync directory.
// Writes /tmp/claude-502/g08f-probe/dsy-probe.log + dsy-probe-done.
//
// Compile:
//   clang++ -std=c++17 -fobjc-arc -ObjC++ -dynamiclib -O2 -arch arm64 -arch x86_64 \
//     -I ../../notepad-plus-plus-macos/src -I ../../notepad-plus-plus-macos/scintilla/include \
//     -framework Cocoa probe/DsyProbe.mm -o probe/DsyProbe.dylib

#import <Cocoa/Cocoa.h>
#include <sys/stat.h>
#include <dirent.h>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>
#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"

#define IDM_FILE_NEW   41001
#define IDM_FILE_CLOSE 41003
static const char *kDir  = "/tmp/claude-502/g08f-probe";
static const char *kSync = "/tmp/claude-502/g08f-probe/dsy-sync";

static NppData g_npp;
static FuncItem g_item[1];
static FILE *g_log = nullptr;
static int g_pass = 0, g_fail = 0;
static NSTimer *g_pump = nil;
static int g_pending = -1;
static CFAbsoluteTime g_due = 0;
static bool g_inPump = false;
static std::string g_noteFile;

static intptr_t npp(uint32_t m, uintptr_t w = 0, intptr_t l = 0) {
    return g_npp._sendMessage(g_npp._nppHandle, m, w, l);
}
static intptr_t sci(uint32_t m, uintptr_t w = 0, intptr_t l = 0) {
    return g_npp._sendMessage(g_npp._scintillaMainHandle, m, w, l);
}
static void logf(const char *fmt, ...) {
    if (!g_log) return;
    va_list a; va_start(a, fmt); vfprintf(g_log, fmt, a); va_end(a);
    fputc('\n', g_log); fflush(g_log);
}
static void check(bool ok, const char *what) {
    (ok ? g_pass : g_fail)++;
    logf("[%s] %s", ok ? "PASS" : "FAIL", what);
}
static void next(int s, double d) { g_pending = s; g_due = CFAbsoluteTimeGetCurrent() + d; }
static void finish() {
    logf("RESULT: %s (%d pass, %d fail)", g_fail ? "FAILURES" : "ALL PASS", g_pass, g_fail);
    if (g_log) fclose(g_log); g_log = nullptr;
    char p[256]; snprintf(p, sizeof(p), "%s/dsy-probe-done", kDir);
    FILE *f = fopen(p, "w"); if (f) fclose(f);
    [g_pump invalidate]; g_pump = nil;
}

static std::vector<std::string> syncFiles() {
    std::vector<std::string> out;
    DIR *d = opendir(kSync);
    if (!d) return out;
    while (dirent *e = readdir(d)) {
        std::string n = e->d_name;
        if (n.size() > 4 && n.substr(n.size() - 4) == ".txt") out.push_back(n);
    }
    closedir(d);
    return out;
}
static std::string readFile(const std::string &path) {
    FILE *f = fopen(path.c_str(), "r");
    if (!f) return "";
    char buf[4096]; size_t n = fread(buf, 1, sizeof(buf) - 1, f);
    fclose(f); buf[n] = 0;
    return buf;
}
static bool menuItemExists(const char *plugin, const char *item) {
    for (NSMenuItem *top in NSApp.mainMenu.itemArray) {
        if (![top.submenu.title isEqualToString:@"Plugins"]) continue;
        for (NSMenuItem *p in top.submenu.itemArray) {
            if (![p.title isEqualToString:@(plugin)]) continue;
            for (NSMenuItem *c in p.submenu.itemArray)
                if ([c.title isEqualToString:@(item)]) return true;
        }
    }
    return false;
}

static void step(int s) {
    switch (s) {
    case 0: {
        check(syncFiles().empty(), "sync folder starts empty");
        check(menuItemExists("DraftSync", "New Synced Note"), "menu 'New Synced Note' present");
        check(menuItemExists("DraftSync", "Open Sync Folder"), "menu 'Open Sync Folder' present");
        npp(NPPM_MENUCOMMAND, 0, IDM_FILE_NEW);   // untitled scratch tab
        next(1, 1.0);
        break;
    }
    case 1: {
        sci(SCI_SETTEXT, 0, (intptr_t)"draftsync probe note alpha");
        next(2, 3.0);   // AutoSaveDelaySec=1 + margin
        break;
    }
    case 2: {
        auto files = syncFiles();
        char line[256];
        snprintf(line, sizeof(line), "one mirror file appeared (got %zu)", files.size());
        check(files.size() == 1, line);
        if (files.size() == 1) {
            g_noteFile = std::string(kSync) + "/" + files[0];
            logf("  mirror: %s", files[0].c_str());
            std::string c = readFile(g_noteFile);
            check(c.find("draftsync probe note alpha") != std::string::npos,
                  "mirror content matches the scratch text");
        }
        sci(SCI_APPENDTEXT, 6, (intptr_t)" beta.");
        next(3, 3.0);
        break;
    }
    case 3: {
        std::string c = g_noteFile.empty() ? "" : readFile(g_noteFile);
        check(c.find("beta.") != std::string::npos, "edit mirrored into the same file");
        char line[128];
        snprintf(line, sizeof(line), "still exactly one mirror file (got %zu)", syncFiles().size());
        check(syncFiles().size() == 1, line);
        // drop the scratch tab silently
        sci(SCI_SETSAVEPOINT);
        npp(NPPM_MENUCOMMAND, 0, IDM_FILE_CLOSE);
        next(4, 1.2);
        break;
    }
    case 4: finish(); break;
    }
}

static void pump() {
    if (g_inPump) return;
    g_inPump = true;
    if (g_pending >= 0 && CFAbsoluteTimeGetCurrent() >= g_due) {
        int s = g_pending; g_pending = -1; step(s);
    }
    g_inPump = false;
}

extern "C" {
NPP_EXPORT void setInfo(struct NppData d) { g_npp = d; }
NPP_EXPORT const char *getName() { return "DsyProbe"; }
static void noop() {}
NPP_EXPORT FuncItem *getFuncsArray(int *n) {
    strncpy(g_item[0]._itemName, "DsyProbe (no-op)", sizeof(g_item[0]._itemName) - 1);
    g_item[0]._pFunc = &noop;
    *n = 1;
    return g_item;
}
NPP_EXPORT void beNotified(SCNotification *n) {
    if (!n || n->nmhdr.code != NPPN_READY) return;
    mkdir("/tmp/claude-502", 0755); mkdir(kDir, 0755); mkdir(kSync, 0755);
    char p[256]; snprintf(p, sizeof(p), "%s/dsy-probe.log", kDir);
    g_log = fopen(p, "w");
    logf("DsyProbe start");
    g_pump = [NSTimer timerWithTimeInterval:0.1 repeats:YES block:^(NSTimer *) { pump(); }];
    [NSRunLoop.mainRunLoop addTimer:g_pump forMode:NSRunLoopCommonModes];
    next(0, 2.0);
}
NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) { return 1; }
NPP_EXPORT int isUnicode() { return 1; }
}
