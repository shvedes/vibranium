#pragma once

// Wallpaper selection per theme.
//
// Verbs: wallpaper get|step|set|import|hide|restore|restore-all|remove|
// purge-theme|transact.
// Publication / D-Bus property Wallpaper: {revision, epoch, theme,
// current, inventory, hidden, fault}.
//
// State: wallpaper.json ({"data": {theme: pointer}}) and
// hidden-wallpapers.json ({"hidden": ["theme/base", ...]}) in the state
// dir. The inventory is every image under the active generation's
// backgrounds/ plus the user theme's backgrounds/, minus hidden
// entries, sorted. Imports land in the user theme's backgrounds/ as
// <fnv8(abs path)>-<basename> so a repeated import overwrites.

#include "store/domain.h"

namespace vb {

// The image extensions Qt decodes (ImageExts.js), lowercase.
bool imageExtOk(const std::string &name);

class WallpaperDomain final : public Domain {
public:
    explicit WallpaperDomain(Store &store);

    const char *name() const override { return "wallpaper"; }
    const char *dbusProperty() const override { return "Wallpaper"; }
    void seed() override;
    json::Value body() override;
    const std::string &fault() const override { return fault_; }
    void registerVerbs(VerbTable &table) override;
    void registerTransacts(TransactTable &table) override;
    std::vector<WatchSpec> watches() const override;
    void adopt(AdoptOutcome &outcome) override;

    // Theme commit hook: point the new theme at its first image when
    // its pointer is missing or outside the inventory.
    void autoPickForThemeLocked();

    Reply getLocked(bool reconcile);
    Reply transactLocked(uint64_t expectedRevision, const json::Value &opsValue);
    Reply purgeThemeLocked(const std::string &theme);

private:
    void loadLocked();
    std::vector<std::string> inventoryFor(const std::string &theme) const;
    std::string locate(const std::string &theme, const std::string &base) const;
    std::string pointerFor(const std::string &theme, const std::string &base) const;
    bool writeState();
    bool writeHidden();
    bool autoPick();
    json::Value stateJson() const;

    std::string fault_;
    bool seeded_ = false;
    json::Value data_ = json::Value::object();
    std::vector<std::string> hidden_;
    std::string theme_;
    std::string current_;
    std::vector<std::string> inventory_;
};

} // namespace vb
