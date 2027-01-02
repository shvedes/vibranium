#include "vb/paths/paths.h"

#include <filesystem>
#include <pwd.h>
#include <system_error>
#include <unistd.h>

namespace vb::paths {
namespace {

std::string trimTrailingSlashes(std::string value)
{
    while (value.size() > 1 && value.back() == '/')
        value.pop_back();
    return value;
}

std::string envValue(const char *name)
{
    const char *value = ::getenv(name);
    if (value == nullptr || *value == '\0')
        return {};
    return trimTrailingSlashes(value);
}

std::string join(const std::string &base, const std::string &tail)
{
    if (base.empty())
        return tail;
    if (tail.empty())
        return trimTrailingSlashes(base);
    const std::string trimmedBase = trimTrailingSlashes(base);
    std::string trimmedTail(tail);
    while (!trimmedTail.empty() && trimmedTail.front() == '/')
        trimmedTail.erase(0, 1);
    if (trimmedTail.empty())
        return trimmedBase;
    if (trimmedBase == "/")
        return "/" + trimmedTail;
    return trimmedBase + "/" + trimmedTail;
}

std::string xdgDir(const char *variable, const char *fallback)
{
    const std::string explicitValue = envValue(variable);
    if (!explicitValue.empty() && explicitValue.front() == '/')
        return explicitValue;
    const std::string userHome = home();
    if (userHome.empty() || userHome.front() != '/')
        return {};
    return join(userHome, fallback);
}

} // namespace

std::string home()
{
    const std::string value = envValue("HOME");
    if (!value.empty())
        return value;
    const struct passwd *entry = ::getpwuid(::getuid());
    if (entry != nullptr && entry->pw_dir != nullptr && *entry->pw_dir != '\0')
        return trimTrailingSlashes(entry->pw_dir);
    return {};
}

std::string configHome()
{
    return xdgDir("XDG_CONFIG_HOME", "/.config");
}

std::string stateHome()
{
    return xdgDir("XDG_STATE_HOME", "/.local/state");
}

std::string cacheHome()
{
    return xdgDir("XDG_CACHE_HOME", "/.cache");
}

std::string dataHome()
{
    return xdgDir("XDG_DATA_HOME", "/.local/share");
}

std::optional<std::string> runtimeBase()
{
    const std::string value = envValue("XDG_RUNTIME_DIR");
    if (value.empty() || value.front() != '/')
        return std::nullopt;
    return value;
}

std::string vibraniumState()
{
    const std::string override = envValue("VIBRANIUM_STATE");
    if (!override.empty())
        return override;
    return join(stateHome(), "vibranium");
}

std::string vibraniumRuntime()
{
    const std::string override = envValue("VIBRANIUM_RUNTIME");
    if (!override.empty())
        return override;
    const std::optional<std::string> base = runtimeBase();
    if (!base)
        return {};
    return join(*base, "vibranium");
}

std::string vibraniumCache()
{
    const std::string override = envValue("VIBRANIUM_CACHE");
    if (!override.empty())
        return override;
    return join(cacheHome(), "vibranium");
}

std::string appState(std::string_view appId)
{
    if (appId.empty())
        return vibraniumState();
    return join(vibraniumState(), "apps/" + std::string(appId));
}

std::string generationRootForExecutable(const std::string &executable)
{
    if (executable.empty())
        return {};
    std::error_code error;
    const std::filesystem::path resolved =
        std::filesystem::canonical(std::filesystem::path(executable), error);
    if (error || resolved.empty())
        return {};
    const std::filesystem::path binDir = resolved.parent_path();
    if (binDir.empty())
        return {};
    const std::filesystem::path root = binDir.parent_path();
    return (root.empty() ? binDir : root).string();
}

std::string generationRoot()
{
    return generationRootForExecutable("/proc/self/exe");
}

std::string binRootForGeneration(const std::string &root)
{
    return root.empty() ? std::string() : join(root, "bin");
}

std::string libRootForGeneration(const std::string &root)
{
    if (root.empty())
        return {};
    const std::string clean = trimTrailingSlashes(root);
    // The package prefix (root /usr, including a staged <prefix>/usr tree)
    // owns native libraries and QML modules under lib/vibranium; development
    // and generation roots keep their flat lib/ payload.
    if (std::filesystem::path(clean).filename() == "usr")
        return join(clean, "lib/vibranium");
    return join(clean, "lib");
}

std::string shareRootForGeneration(const std::string &root)
{
    return root.empty() ? std::string() : join(root, "share/vibranium");
}

std::string binRoot()
{
    return binRootForGeneration(generationRoot());
}

std::string libRoot()
{
    return libRootForGeneration(generationRoot());
}

std::string shareRoot()
{
    return shareRootForGeneration(generationRoot());
}

std::string assetForGeneration(const std::string &root, std::string_view relative)
{
    if (root.empty())
        return {};
    std::string relativePath(relative);
    while (!relativePath.empty() && relativePath.front() == '/')
        relativePath.erase(0, 1);
    return join(shareRootForGeneration(root), relativePath);
}

std::string asset(std::string_view relative)
{
    return assetForGeneration(generationRoot(), relative);
}

} // namespace vb::paths
