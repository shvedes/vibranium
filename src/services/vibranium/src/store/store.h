#pragma once

// The single-writer core: revision/epoch bookkeeping, the commit
// protocol, shadow seeding and the domain registry. Methods suffixed
// Locked require the lifetime lock (the resident daemon holds it for
// life, a one-shot writer for one dispatch).
//
// Commit order for every transaction:
//   durable data files (atomic rename; multi-file writes in a fixed
//   order with .bak rollback)
//   -> revision.json (when dirty)
//   -> settings.env (env transactions only)
//   -> every pub/<domain>.pub.json, all stamped with the current
//      revision+epoch whether or not their domain changed
//   -> manifest.json last, with per-file SHA-256

#include "core/json.h"
#include "domains/settings/settingslib.h"
#include "store/domain.h"
#include "store/paths.h"
#include "store/reply.h"

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace vb {

class SettingsDomain;
class HyprDomain;
class MiscDomain;
class ThemeDomain;
class WallpaperDomain;

// The unified catalog, parsed on first use (never at startup).
struct Catalog {
    bool attempted = false;
    bool ok = false;
    std::string error;
    settingslib::Schema shell;
    settingslib::Schema hypr;
};

class Store {
public:
    explicit Store(Paths paths);
    ~Store();
    Store(const Store &) = delete;
    Store &operator=(const Store &) = delete;

    const Paths &paths() const { return paths_; }
    bool isShadow() const { return paths_.shadow; }
    uint64_t revision() const { return revision_; }
    const std::string &epoch() const { return epoch_; }

    // --- lifecycle --------------------------------------------------
    // Remove stale "*.tmp.*" files left by an interrupted writer.
    void cleanupStaleTempsLocked();
    // revision.json is authoritative; a manifest ahead of it wins; a
    // missing/unusable revision file starts a new epoch at
    // manifest+1 (0 without a manifest), dirty until published. Also
    // seeds settings values from the publication when none are cached.
    void reconcileLocked();
    // reconcile + every domain's seed(): the lazy resident startup.
    void startupSeedLocked();
    // Republish every pub at the current revision, manifest last.
    // With writeEnvFile, settings.env is rendered first.
    bool publishLocked(bool writeEnvFile);

    // --- dispatch ---------------------------------------------------
    Reply dispatchLocked(const std::string &group, const std::string &verb, const json::Value &body);
    // D-Bus Transact. Unknown domains answer invalid.
    Reply transactLocked(const std::string &domain, uint64_t expectedRevision, const json::Value &ops);
    // Resident external-edit adoption of the given domains (shadow
    // stores never adopt).
    AdoptOutcome adoptLocked(const std::vector<Domain *> &which);

    // --- helpers for domains -----------------------------------------
    // Reply stamped with the current revision/epoch.
    Reply ok(json::Value result = json::Value::object()) const;
    Reply fail(const std::string &code, const std::string &error, const std::string &key = "") const;
    // expectedRevision 0 is unconditional (single op only); a nonzero
    // mismatch is a conflict carrying expectedRevision + revision.
    Reply checkExpectedLocked(uint64_t expectedRevision, std::size_t opCount) const;
    void bumpRevisionLocked();
    // bump + publish + the committed reply for one domain.
    Reply finishCommitLocked(const std::string &domain, json::Value result);
    // {revision, epoch} as the head of every publication body.
    json::Value stampedBody() const;

    // settings.json bytes this process last wrote or adopted: the
    // adoption self-echo guard.
    void noteOwnSettingsBytes(std::string_view bytes);
    void setOwnSettingsHash(std::string hash) { ownSettingsHash_ = std::move(hash); }
    const std::string &ownSettingsHash() const { return ownSettingsHash_; }

    Catalog &catalog();

    // --- registry ---------------------------------------------------
    SettingsDomain &settings() { return *settings_; }
    HyprDomain &hypr() { return *hypr_; }
    MiscDomain &misc() { return *misc_; }
    ThemeDomain &theme() { return *theme_; }
    WallpaperDomain &wallpaper() { return *wallpaper_; }
    const std::vector<Domain *> &domains() const { return domains_; }
    Domain *domain(std::string_view name) const;
    json::Value faultsBody() const;

private:
    void seedShadowLocked();
    void registerCoreVerbs();

    Paths paths_;
    uint64_t revision_ = 0;
    std::string epoch_;
    bool revisionDirty_ = false;
    bool shadowSeeded_ = false;
    std::string ownSettingsHash_;
    Catalog catalog_;

    std::unique_ptr<SettingsDomain> settings_;
    std::unique_ptr<HyprDomain> hypr_;
    std::unique_ptr<MiscDomain> misc_;
    std::unique_ptr<ThemeDomain> theme_;
    std::unique_ptr<WallpaperDomain> wallpaper_;
    std::vector<Domain *> domains_;
    VerbTable verbs_;
    TransactTable transacts_;
};

} // namespace vb
