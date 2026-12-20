#pragma once

// Domain 1: settings.json resolved through the catalog, plus the
// generated settings.env projection.
//
// Verbs: settings get|dump|set|toggle|reset|transact, env ensure|render.
// Publication: {revision, epoch, values, raw, idle, fault}.
// D-Bus property Settings: values plus the effective
// misc.cursorTheme/misc.cursorSize pair (the resolver itself keeps the
// catalog defaults for those two keys; `misc cursor get` is the source
// for the effective cursor).

#include "store/domain.h"

namespace vb {

class SettingsDomain final : public Domain {
public:
    explicit SettingsDomain(Store &store);

    const char *name() const override { return "settings"; }
    const char *dbusProperty() const override { return "Settings"; }
    void seed() override;
    void refresh() override { loadLocked(); }
    json::Value body() override;
    json::Value propertyBody() override;
    const std::string &fault() const override { return fault_; }
    void registerVerbs(VerbTable &table) override;
    void registerTransacts(TransactTable &table) override;
    std::vector<WatchSpec> watches() const override;
    void adopt(AdoptOutcome &outcome) override;

    // Fresh read of settings.json plus revision reconcile. A malformed
    // file keeps the last-good values with fault "malformed".
    void loadLocked();
    Reply transactLocked(uint64_t expectedRevision, const json::Value &ops);
    Reply getLocked(const std::string &key);
    Reply dumpLocked();
    Reply ensureEnvLocked();
    Reply renderEnvLocked();

    // Top-level raw-section leaf write recomposed through the managed
    // writer (how misc.cursor lands in settings.json). On failure the
    // returned reply is the error to forward.
    Reply writeTopRawLocked(const std::string &section, const std::string &key, const json::Value &value);

    bool hasValues() const { return hasValues_; }
    const std::string &envText() const { return envText_; }
    // Ensures the catalog parsed; false records fault "schema".
    bool schemaReady();

private:
    void resolveLocked();
    bool adoptPublication();
    Reply schemaFault() const;

    std::string fault_;
    json::Value values_ = json::Value::object();
    json::Value rawOverrides_ = json::Value::object();
    json::Value idle_ = json::Value::object();
    std::string envText_;
    bool hasValues_ = false;
};

} // namespace vb
