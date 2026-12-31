#include "store/paths.h"

#include "core/env.h"
#include "core/fs.h"
#include "vb/paths/paths.h"

namespace vb {

Paths resolvePaths(bool shadow)
{
    Paths p;
    p.runtimeDir = vb::paths::vibraniumRuntime();
    p.stateDir = vb::paths::vibraniumState();
    p.configHome = vb::paths::configHome();
    p.vibraniumHome = env::get("VB_VIBRANIUM_HOME");
    if (p.vibraniumHome.empty())
        p.vibraniumHome = vb::paths::asset("");

    p.settingsFile = env::get("VB_VIBRANIUM_SETTINGS_FILE");
    if (p.settingsFile.empty())
        p.settingsFile = p.configHome + "/vibranium/settings.json";
    p.envFile = env::get("VB_VIBRANIUM_ENV_FILE");
    if (p.envFile.empty())
        p.envFile = p.runtimeDir + "/settings.env";

    p.daemonStateDir = p.stateDir + "/daemon";
    p.pubDir = p.runtimeDir + "/pub";
    p.manifestFile = p.pubDir + "/manifest.json";
    p.revisionFile = p.daemonStateDir + "/revision.json";
    p.lockFile = p.runtimeDir + "/vibranium.lock";
    p.socketFile = p.runtimeDir + "/vibranium.sock";

    p.catalogFile = env::get("VB_VIBRANIUM_CATALOG");
    if (p.catalogFile.empty())
        p.catalogFile = vb::paths::asset("shell/common/settings/catalog.jsonc");

    p.hyprDir = env::get("VB_VIBRANIUM_HYPR_DIR");
    if (p.hyprDir.empty())
        p.hyprDir = p.configHome + "/hypr/hyprland.conf.d";

    p.wallpaperFile = p.stateDir + "/wallpaper.json";
    p.hiddenWallpapersFile = p.stateDir + "/hidden-wallpapers.json";
    p.themeLinkPath = p.stateDir + "/theme";
    p.themeNameFile = p.stateDir + "/theme.name";
    p.themeGenerationsDir = p.stateDir + "/theme-generations";
    p.cursorThemeStateFile = p.stateDir + "/cursor-theme.json";
    p.shellStateFile = p.stateDir + "/shell.jsonc";

    p.officialThemesDir = p.vibraniumHome + "/themes";
    p.userThemesRoot = p.configHome + "/vibranium/themes";
    // Packages stage these under default/; a checkout keeps them under data/.
    const auto shareAsset = [&](const std::string &installed, const std::string &checkout) {
        const std::string checkoutPath = p.vibraniumHome + checkout;
        return fs::isDir(checkoutPath) ? checkoutPath : p.vibraniumHome + installed;
    };
    p.defaultThemedDir = shareAsset("/default/themed", "/data/templates");
    p.userThemedDir = p.configHome + "/vibranium/themed";
    p.defaultAnimationsDir = shareAsset("/default/hypr/animations", "/data/hypr/animations");
    p.userAnimationsDir = p.configHome + "/hypr/animations";
    p.gtk3SettingsIni = p.configHome + "/gtk-3.0/settings.ini";
    p.gtk4SettingsIni = p.configHome + "/gtk-4.0/settings.ini";
    p.kdeglobalsFile = p.configHome + "/kdeglobals";

    if (shadow) {
        p.shadow = true;
        p.shadowDir = p.runtimeDir + "/pub-shadow";
        p.durableSettingsFile = p.settingsFile;
        p.durableRevisionFile = p.revisionFile;
        p.durableManifestFile = p.manifestFile;
        p.durableHyprDir = p.hyprDir;
        p.durableWallpaperFile = p.wallpaperFile;
        p.durableHiddenWallpapersFile = p.hiddenWallpapersFile;
        p.durableThemeLinkPath = p.themeLinkPath;
        p.durableThemeNameFile = p.themeNameFile;
        p.durableThemeGenerationsDir = p.themeGenerationsDir;
        p.durableUserThemesRoot = p.userThemesRoot;

        const std::string &sd = p.shadowDir;
        p.pubDir = sd;
        p.manifestFile = sd + "/manifest.json";
        p.revisionFile = sd + "/revision.json";
        p.envFile = sd + "/settings.env";
        p.settingsFile = sd + "/settings.json";
        p.lockFile = sd + "/vibranium.lock";
        p.socketFile = sd + "/vibranium.sock";
        p.hyprDir = sd + "/hyprland.conf.d";
        p.wallpaperFile = sd + "/wallpaper.json";
        p.hiddenWallpapersFile = sd + "/hidden-wallpapers.json";
        p.themeLinkPath = sd + "/theme";
        p.themeNameFile = sd + "/theme.name";
        p.themeGenerationsDir = sd + "/theme-generations";
        p.userThemesRoot = sd + "/user-themes";
    }
    return p;
}

} // namespace vb
