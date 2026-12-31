#include "vb/paths/paths.h"

#include <cstdio>
#include <cstdlib>
#include <pwd.h>
#include <string>
#include <unistd.h>

namespace {

int failures = 0;

void check(bool ok, const char *label)
{
    if (!ok) {
        ++failures;
        std::fprintf(stderr, "FAIL: %s\n", label);
    }
}

void checkEq(const std::string &actual, const std::string &expected, const char *label)
{
    if (actual != expected) {
        ++failures;
        std::fprintf(stderr, "FAIL: %s (got '%s', want '%s')\n", label, actual.c_str(),
                     expected.c_str());
    }
}

void setEnv(const char *name, const char *value)
{
    if (value == nullptr)
        ::unsetenv(name);
    else
        ::setenv(name, value, 1);
}

void clearEnvironment()
{
    for (const char *name : {"HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME",
                             "XDG_DATA_HOME", "XDG_RUNTIME_DIR", "VIBRANIUM_STATE",
                             "VIBRANIUM_RUNTIME", "VIBRANIUM_CACHE", "VIBRANIUM"})
        ::unsetenv(name);
}

} // namespace

int main()
{
    clearEnvironment();

    // XDG defaults under HOME.
    setEnv("HOME", "/home/tester");
    checkEq(vb::paths::home(), "/home/tester", "home reads HOME");
    checkEq(vb::paths::configHome(), "/home/tester/.config", "configHome default");
    checkEq(vb::paths::stateHome(), "/home/tester/.local/state", "stateHome default");
    checkEq(vb::paths::cacheHome(), "/home/tester/.cache", "cacheHome default");
    checkEq(vb::paths::dataHome(), "/home/tester/.local/share", "dataHome default");
    checkEq(vb::paths::vibraniumState(), "/home/tester/.local/state/vibranium",
            "vibraniumState default");
    checkEq(vb::paths::vibraniumCache(), "/home/tester/.cache/vibranium",
            "vibraniumCache default");
    check(!vb::paths::runtimeBase().has_value(), "runtimeBase missing is an error");
    checkEq(vb::paths::vibraniumRuntime(), "", "vibraniumRuntime missing runtime stays empty");

    // Explicit XDG and VIBRANIUM overrides; trailing slashes are normalized.
    setEnv("XDG_CONFIG_HOME", "/cfg/");
    setEnv("XDG_STATE_HOME", "/state/");
    setEnv("XDG_CACHE_HOME", "/cache/");
    setEnv("XDG_DATA_HOME", "/data/");
    checkEq(vb::paths::configHome(), "/cfg", "configHome override");
    checkEq(vb::paths::stateHome(), "/state", "stateHome override");
    checkEq(vb::paths::cacheHome(), "/cache", "cacheHome override");
    checkEq(vb::paths::dataHome(), "/data", "dataHome override");
    checkEq(vb::paths::vibraniumState(), "/state/vibranium", "vibraniumState XDG");
    checkEq(vb::paths::vibraniumCache(), "/cache/vibranium", "vibraniumCache XDG");

    setEnv("XDG_RUNTIME_DIR", "/run/user/1000/");
    check(vb::paths::runtimeBase().has_value(), "runtimeBase set");
    checkEq(vb::paths::runtimeBase().value_or(""), "/run/user/1000", "runtimeBase override");
    checkEq(vb::paths::vibraniumRuntime(), "/run/user/1000/vibranium",
            "vibraniumRuntime is XDG runtime + vibranium");

    setEnv("VIBRANIUM_STATE", "/explicit/state/");
    setEnv("VIBRANIUM_RUNTIME", "/explicit/runtime/");
    setEnv("VIBRANIUM_CACHE", "/explicit/cache/");
    checkEq(vb::paths::vibraniumState(), "/explicit/state", "vibraniumState override");
    checkEq(vb::paths::vibraniumRuntime(), "/explicit/runtime", "vibraniumRuntime override");
    checkEq(vb::paths::vibraniumCache(), "/explicit/cache", "vibraniumCache override");
    checkEq(vb::paths::appState("org.vibranium.Canvas"),
            "/explicit/state/apps/org.vibranium.Canvas", "appState under state");

    // A relative runtime base is refused.
    setEnv("VIBRANIUM_RUNTIME", nullptr);
    setEnv("XDG_RUNTIME_DIR", "relative/run");
    check(!vb::paths::runtimeBase().has_value(), "relative runtimeBase is an error");
    checkEq(vb::paths::vibraniumRuntime(), "", "relative runtimeBase has no vibranium path");

    // HOME missing falls back to the password database.
    clearEnvironment();
    const struct passwd *entry = ::getpwuid(::getuid());
    const std::string passwdHome =
        entry != nullptr && entry->pw_dir != nullptr ? entry->pw_dir : "";
    checkEq(vb::paths::home(), passwdHome, "home falls back to getpwuid");

    // Asset paths come from the running executable's generation root.
    const std::string expectedRoot = [] {
        std::string exe = "/proc/self/exe";
        char buffer[4096];
        const ssize_t count = ::readlink(exe.c_str(), buffer, sizeof(buffer) - 1);
        if (count <= 0)
            return std::string();
        buffer[count] = '\0';
        std::string resolved(buffer);
        const auto slash = resolved.rfind('/');
        if (slash == std::string::npos)
            return std::string();
        resolved.erase(slash);
        const auto binSlash = resolved.rfind('/');
        if (binSlash == std::string::npos)
            return std::string();
        resolved.erase(binSlash);
        return resolved;
    }();
    check(!expectedRoot.empty(), "test executable resolves its root");
    checkEq(vb::paths::generationRoot(), expectedRoot, "generationRoot is build dir");
    checkEq(vb::paths::binRoot(), expectedRoot + "/bin", "binRoot joins bin");
    checkEq(vb::paths::libRoot(), expectedRoot + "/lib", "libRoot joins lib");
    checkEq(vb::paths::shareRoot(), expectedRoot + "/share/vibranium",
            "shareRoot joins share/vibranium");
    checkEq(vb::paths::binRootForGeneration("/gen/"), "/gen/bin",
            "binRootForGeneration joins explicit root");
    checkEq(vb::paths::libRootForGeneration("/gen"), "/gen/lib",
            "libRootForGeneration joins explicit root");
    checkEq(vb::paths::libRootForGeneration("/usr/"), "/usr/lib/vibranium",
            "package root maps lib to lib/vibranium");
    checkEq(vb::paths::libRootForGeneration("/tmp/stage/usr"),
            "/tmp/stage/usr/lib/vibranium",
            "staged package prefix maps lib to lib/vibranium");
    checkEq(vb::paths::shareRootForGeneration("/gen/"), "/gen/share/vibranium",
            "shareRootForGeneration joins explicit root");
    checkEq(vb::paths::binRootForGeneration(""), "", "empty root has no bin root");
    checkEq(vb::paths::libRootForGeneration(""), "", "empty root has no lib root");
    checkEq(vb::paths::shareRootForGeneration(""), "", "empty root has no share root");
    checkEq(vb::paths::assetForGeneration("", "icons"), "",
            "empty root has no asset path");
    checkEq(vb::paths::assetForGeneration("", ""), "",
            "empty root has no asset root");
    checkEq(vb::paths::binRootForGeneration("/"), "/bin", "root joins bin once");
    checkEq(vb::paths::libRootForGeneration("/"), "/lib", "root joins lib once");
    checkEq(vb::paths::shareRootForGeneration("/"), "/share/vibranium",
            "root joins share once");
    checkEq(vb::paths::assetForGeneration("/", "icons"), "/share/vibranium/icons",
            "root asset joins once");
    checkEq(vb::paths::asset("icons"), expectedRoot + "/share/vibranium/icons",
            "asset joins share/vibranium");
    checkEq(vb::paths::asset("/icons/../icons"), expectedRoot + "/share/vibranium/icons/../icons",
            "asset strips leading slash without canonicalizing");
    checkEq(vb::paths::assetForGeneration("/gen/", "icons/"), "/gen/share/vibranium/icons/",
            "assetForGeneration joins explicit root");

    if (failures == 0)
        std::printf("paths-unit: all checks passed\n");
    return failures == 0 ? 0 : 1;
}
