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
// The executable is expected directly under the generation's bin/
// directory; the generation root is that directory's parent. An
// executable staged elsewhere fabricates whatever two-components-up
// root that derivation yields, so callers outside the sealed layout
// must pass the root explicitly instead of relying on this derivation.
// Synthetic paths derived from another needed input, such as the absolute
// executable path, can be passed explicitly.
std::string generationRoot();
std::string generationRootForExecutable(const std::string &executable);

// Three-root runtime layout derived from a generation root:
// <root>/bin, <root>/lib, <root>/share/vibranium. Empty root yields empty
// for every derivation here, including assetForGeneration().
std::string binRoot();
std::string libRoot();
std::string shareRoot();
std::string binRootForGeneration(const std::string &root);
std::string libRootForGeneration(const std::string &root);
std::string shareRootForGeneration(const std::string &root);

std::string asset(std::string_view relative);
std::string assetForGeneration(const std::string &root, std::string_view relative);

} // namespace vb::paths
