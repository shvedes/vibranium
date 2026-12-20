#pragma once

#include <optional>
#include <string>
#include <string_view>

namespace vb::paths {

std::string home();
std::string configHome();
std::string stateHome();
std::string cacheHome();
std::string dataHome();

// Missing or relative XDG_RUNTIME_DIR is an error, never a /tmp fallback.
std::optional<std::string> runtimeBase();

std::string vibraniumState();
std::string vibraniumRuntime();
std::string vibraniumCache();

std::string appState(std::string_view appId);

// Installed generation (or the development component build directory).
// Synthetic paths derived from another needed input, such as the absolute
// executable path, can be passed explicitly.
std::string generationRoot();
std::string generationRootForExecutable(const std::string &executable);

std::string asset(std::string_view relative);
std::string assetForGeneration(const std::string &root, std::string_view relative);

} // namespace vb::paths
