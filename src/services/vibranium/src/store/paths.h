#pragma once

// Resolved filesystem layout for one process. Shared XDG and
// Vibranium paths come from vb::paths; daemon-specific data paths use
// explicit VB_VIBRANIUM_* overrides or the running generation's
// share/vibranium tree.

#include <string>

namespace vb {

struct Paths {
    std::string vibraniumHome;
    std::string configHome;
    std::string runtimeDir;
    std::string stateDir;
    std::string daemonStateDir;
    std::string settingsFile;
    std::string envFile;
    std::string pubDir;
    std::string manifestFile;
    std::string revisionFile;
    std::string lockFile;
    std::string socketFile;
    std::string catalogFile;
    std::string hyprDir;
    std::string wallpaperFile;
    std::string hiddenWallpapersFile;
    std::string themeLinkPath;
    std::string themeNameFile;
    std::string themeGenerationsDir;
    std::string cursorThemeStateFile;
    std::string shellStateFile;
    std::string officialThemesDir;
    std::string userThemesRoot;
    std::string defaultThemedDir;
    std::string userThemedDir;
    std::string defaultAnimationsDir;
    std::string userAnimationsDir;
    std::string gtk3SettingsIni;
    std::string gtk4SettingsIni;
    std::string kdeglobalsFile;

    // Shadow mode: every durable input above is virtualized under
    // shadowDir; the durable* fields keep the production locations that
    // seeding copies from once. Outside reads (official themes,
    // templates, GTK ini, legacy cursor state) stay production paths.
    bool shadow = false;
    std::string shadowDir;
    std::string durableSettingsFile;
    std::string durableRevisionFile;
    std::string durableManifestFile;
    std::string durableHyprDir;
    std::string durableWallpaperFile;
    std::string durableHiddenWallpapersFile;
    std::string durableThemeLinkPath;
    std::string durableThemeNameFile;
    std::string durableThemeGenerationsDir;
    std::string durableUserThemesRoot;

    // pub/<domain>.pub.json
    std::string pubFile(const std::string &domain) const { return pubDir + "/" + domain + ".pub.json"; }
    std::string hyprFile(const char *name) const { return hyprDir + "/" + name; }
};

Paths resolvePaths(bool shadow = false);

} // namespace vb
