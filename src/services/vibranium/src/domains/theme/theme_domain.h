#pragma once

// The active theme as sealed generations.
//
// Verbs: theme commit|list|current|render.
// Publication / D-Bus property Theme: {revision, epoch, generation,
// folder, isLight, fault}.
//
// A commit stages the theme (official folder, user overlay, rendered
// templates from data/templates (staged to default/themed) through the C++ template engine),
// seals it read-only under theme-generations/<rev>-<folder>, swaps the
// `theme` symlink and theme.name atomically, auto-picks a wallpaper
// for the new theme, commits, then prunes generations no live process
// references (current and previous always stay).

#include "store/domain.h"

namespace vb {

class ThemeDomain final : public Domain {
public:
    explicit ThemeDomain(Store &store);

    const char *name() const override { return "theme"; }
    const char *dbusProperty() const override { return "Theme"; }
    void seed() override;
    json::Value body() override;
    const std::string &fault() const override { return fault_; }
    void registerVerbs(VerbTable &table) override;
    void registerTransacts(TransactTable &table) override;

    // Re-read the theme link and theme.name (no publication).
    void loadLocked();
    const std::string &folder() const { return folder_; }
    const std::string &generation() const { return generation_; }

    Reply commitLocked(const json::Value &body, uint64_t expectedRevision);
    Reply listLocked();
    Reply currentLocked();
    Reply renderLocked(const json::Value &body);

private:
    std::string fault_;
    bool seeded_ = false;
    std::string generation_;
    std::string folder_;
    bool isLight_ = false;
    std::string previous_;
};

} // namespace vb
