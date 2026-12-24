#pragma once

// Domain 2: Hyprland options in the managed lua files under
// hyprland.conf.d (input, look-and-feel, advanced, smart-gaps,
// animations).
//
// Verbs: hypr get|set|observe|preset|smartgaps|reload|file.get|file.set.
// Publication / D-Bus property Hypr: {revision, epoch, desired,
// observed, instance, observedRevision, pendingObservation, fileHashes,
// schema, fault}.
// Schema is the daemon-published hypr subset of the settings catalog
// ({rootWidth, rootTitle, pages}) so the shell never parses the
// catalog itself. Observe with no `values` fetches the compositor
// state over its IPC socket (see core/hypr_ipc.*); `reload` sends
// the IPC reload request. file.get/file.set are the generic
// one-value lua file editor behind vb-hypr-config.
//
// Writes edit fresh file contents in memory (HyprlandEditor port),
// detect conflicts per edited path (the file hash moved AND the path's
// disk value differs from the last published desired), then commit all
// touched files in a fixed order with .bak rollback. Observations from
// the compositor refresh properties without a revision bump.

#include "store/domain.h"

#include <map>
#include <set>

namespace vb {

class HyprDomain final : public Domain {
public:
    explicit HyprDomain(Store &store);

    const char *name() const override { return "hypr"; }
    const char *dbusProperty() const override { return "Hypr"; }
    void seed() override;
    json::Value body() override;
    const std::string &fault() const override { return fault_; }
    void registerVerbs(VerbTable &table) override;
    void registerTransacts(TransactTable &table) override;
    std::vector<WatchSpec> watches() const override;
    void adopt(AdoptOutcome &outcome) override;

    Reply transactLocked(uint64_t expectedRevision, const json::Value &opsValue);
    Reply observeLocked(const json::Value &body);
    // IPC reload request (live apply); no state change, no publish.
    Reply reloadLocked();
    // Generic one-value file editor (vb-hypr-config contract):
    // body {file, path[], value?, opts{scope,output,occurrence}}.
    Reply fileGetLocked(const json::Value &body);
    Reply fileSetLocked(const json::Value &body);
    // Fresh-resolves every managed file and republishes at the current
    // revision.
    Reply getLocked(const std::string &key);

private:
    struct Option {
        std::string key;
        std::string type;
        std::string file;
        std::string expandedFile;
        std::string ctl;
        std::string kind; // option | smartGaps | animPreset
        std::vector<std::string> path;
        json::Value def;
        // Validation mirrors settingslib::Option (observed readback).
        bool hasMin = false;
        bool hasMax = false;
        double min = 0;
        double max = 0;
        std::vector<json::Value> values;
        std::string pattern;
    };

    bool ensureOptions();
    const Option *option(const std::string &key) const;
    // Exact catalog key, else the lua path (`animations.enabled`),
    // else the key without its `hypr.` prefix. Ambiguous short
    // forms do not resolve.
    const Option *resolveOption(const std::string &key) const;
    std::vector<std::string> managedFiles() const;
    // Bare preset names (*.lua bases) from both animation shelves,
    // sorted unique; published body field `presets`.
    json::Value presetNames() const;
    // Raw hypr pages subset of the settings catalog, parsed once alongside
    // the options (see the schema member below).
    void loadSchemaSubset();
    json::Value freshHashes() const;
    json::Value resolveDesired(const std::map<std::string, std::string> &contents) const;
    void trackPendingObservation(const json::Value &before, const json::Value &after);
    std::string expandFile(const std::string &raw) const;

    std::string fault_;
    bool seeded_ = false;
    bool optionsLoaded_ = false;
    bool schemaLoaded_ = false;
    json::Value schemaSubset_ = json::Value::object();
    std::vector<Option> options_;
    json::Value desired_ = json::Value::object();
    json::Value observed_ = json::Value::object();
    std::set<std::string> pendingObservation_;
    json::Value hashes_ = json::Value::object();
    uint64_t observedRevision_ = 0;
    std::string instance_;
    // Preset inventory written by the latest body() (publication or
    // snapshot); adopt compares against it to notice shelf changes.
    json::Value publishedPresets_ = json::Value::array();
    bool havePublishedPresets_ = false;
};

} // namespace vb
