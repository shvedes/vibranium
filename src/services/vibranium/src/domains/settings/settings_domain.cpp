#include "domains/settings/settings_domain.h"

#include "core/env.h"
#include "core/fs.h"
#include "core/hooks.h"
#include "core/sha256.h"
#include "domains/misc/misc_domain.h"
#include "domains/settings/settingslib.h"
#include "store/publication.h"
#include "store/store.h"

namespace vb {

SettingsDomain::SettingsDomain(Store &store)
    : Domain(store)
{
}

bool SettingsDomain::adoptPublication()
{
    const SettingsPublication pub = readSettingsPublication(store_.paths());
    if (!pub.valid)
        return false;
    values_ = pub.values;
    rawOverrides_ = pub.raw;
    idle_ = pub.idle;
    hasValues_ = true;
    return true;
}

void SettingsDomain::seed()
{
    if (!hasValues_)
        adoptPublication();
}

bool SettingsDomain::schemaReady()
{
    const Catalog &catalog = store_.catalog();
    if (!catalog.ok) {
        fault_ = "schema";
        return false;
    }
    if (fault_ == "schema")
        fault_.clear();
    return true;
}

Reply SettingsDomain::schemaFault() const
{
    return store_.fail("fault", "schema unavailable: " + store_.catalog().error);
}

void SettingsDomain::loadLocked()
{
    store_.reconcileLocked();
    resolveLocked();
}

void SettingsDomain::resolveLocked()
{
    if (!schemaReady()) {
        if (!hasValues_)
            adoptPublication();
        return;
    }
    bool exists = false;
    const std::string rawText = fs::readFile(store_.paths().settingsFile, &exists);
    settingslib::ResolveReadResult resolved =
        settingslib::resolveRead(store_.catalog().shell, exists ? rawText : std::string());
    env::debug("resolve ok=" + std::to_string(resolved.ok) + " fault=" + resolved.fault);
    if (!resolved.ok) {
        fault_ = resolved.code.empty() ? "io" : resolved.code;
        return;
    }
    if (resolved.fault == "malformed") {
        // Keep the last-good values; with no cache yet adopt a valid
        // publication, else the defaults resolved from {}.
        if (!hasValues_)
            adoptPublication();
        if (!hasValues_) {
            values_ = std::move(resolved.values);
            rawOverrides_ = std::move(resolved.rawOverrides);
            idle_ = std::move(resolved.idle);
            envText_ = std::move(resolved.envText);
            hasValues_ = true;
        }
        fault_ = "malformed";
        return;
    }
    fault_.clear();
    values_ = std::move(resolved.values);
    rawOverrides_ = std::move(resolved.rawOverrides);
    idle_ = std::move(resolved.idle);
    envText_ = std::move(resolved.envText);
    hasValues_ = true;
}

json::Value SettingsDomain::body()
{
    json::Value out = store_.stampedBody();
    out.set("values", values_);
    out.set("raw", rawOverrides_);
    out.set("fault", fault_);
    out.set("idle", idle_);
    return out;
}

json::Value SettingsDomain::propertyBody()
{
    json::Value out = values_;
    const json::Value cursor = store_.misc().effectiveCursorLocked();
    out.set("misc.cursorTheme", cursor["theme"]);
    out.set("misc.cursorSize", cursor["size"]);
    return out;
}

Reply SettingsDomain::transactLocked(uint64_t expectedRevision, const json::Value &ops)
{
    loadLocked();
    if (fault_ == "schema")
        return schemaFault();
    if (fault_ == "malformed") {
        // Republish last-good with the fault recorded at the same
        // revision, then refuse. The user's file stays untouched.
        store_.publishLocked(false);
        return store_.fail("fault", "settings file is malformed");
    }
    const Reply expected = store_.checkExpectedLocked(expectedRevision, ops.size());
    if (!expected.ok)
        return expected;

    const Paths &paths = store_.paths();
    bool exists = false;
    const std::string rawText = fs::readFile(paths.settingsFile, &exists);
    settingslib::TransactResult outcome =
        settingslib::transact(store_.catalog().shell, exists ? rawText : std::string(), ops);
    if (!outcome.ok) {
        const std::string code = outcome.code.empty() ? "io" : outcome.code;
        return store_.fail(code, outcome.error.empty() ? "transaction failed" : outcome.error, outcome.key);
    }
    if (!fs::writeAtomic(paths.settingsFile, outcome.composedText))
        return store_.fail("io", "settings file write failed: " + paths.settingsFile);
    if (!fs::writeAtomic(paths.envFile, outcome.envText))
        return store_.fail("io", "env file write failed: " + paths.envFile);
    store_.noteOwnSettingsBytes(outcome.composedText);
    VB_HOOK_POINT("after-data");

    values_ = std::move(outcome.values);
    rawOverrides_ = std::move(outcome.rawOverrides);
    idle_ = std::move(outcome.idle);
    envText_ = std::move(outcome.envText);
    hasValues_ = true;
    fault_.clear();

    json::Value result = json::Value::object();
    result.set("changed", std::move(outcome.changed));
    result.set("values", values_);
    result.set("idle", idle_);
    return store_.finishCommitLocked("settings", std::move(result));
}

Reply SettingsDomain::getLocked(const std::string &key)
{
    if (!hasValues_)
        return store_.fail("unavailable", "no settings values loaded");
    const json::Value *value = values_.find(key);
    if (value == nullptr)
        return store_.fail("invalid", "unknown option", key);
    json::Value result = json::Value::object();
    result.set("key", key);
    result.set("value", *value);
    return store_.ok(std::move(result));
}

Reply SettingsDomain::dumpLocked()
{
    return store_.ok(values_);
}

Reply SettingsDomain::ensureEnvLocked()
{
    loadLocked();
    if (fault_ == "schema")
        return schemaFault();
    const std::string &envFile = store_.paths().envFile;
    const bool present = fs::exists(envFile);
    bool ensured = false;
    if (!present || fault_ == "malformed") {
        if (!store_.publishLocked(true))
            return store_.fail("io", "env render failed");
        ensured = true;
    }
    json::Value result = json::Value::object();
    result.set("ensured", ensured);
    result.set("present", true);
    result.set("path", envFile);
    return store_.ok(std::move(result));
}

Reply SettingsDomain::renderEnvLocked()
{
    loadLocked();
    if (fault_ == "schema")
        return schemaFault();
    if (!store_.publishLocked(true))
        return store_.fail("io", "env render failed");
    json::Value result = json::Value::object();
    result.set("rendered", true);
    result.set("path", store_.paths().envFile);
    return store_.ok(std::move(result));
}

Reply SettingsDomain::writeTopRawLocked(const std::string &section, const std::string &key,
                                        const json::Value &value)
{
    if (!schemaReady())
        return schemaFault();
    const std::string &settingsFile = store_.paths().settingsFile;
    bool exists = false;
    const std::string rawText = fs::readFile(settingsFile, &exists);
    const settingslib::WriteTopRawResult outcome =
        settingslib::writeTopRaw(store_.catalog().shell, exists ? rawText : std::string(), section, key, value);
    if (!outcome.ok) {
        const std::string code = outcome.code.empty() ? "io" : outcome.code;
        return store_.fail(code, outcome.error.empty() ? "settings write failed" : outcome.error);
    }
    if (!fs::writeAtomic(settingsFile, outcome.composedText))
        return store_.fail("io", "settings file write failed");
    store_.noteOwnSettingsBytes(outcome.composedText);
    return store_.ok();
}

void SettingsDomain::registerVerbs(VerbTable &table)
{
    table.add("settings", "get", [this](const json::Value &body) {
        loadLocked();
        const std::string &key = body["key"].toString();
        if (key.empty())
            return invalidReply("get needs a key");
        return getLocked(key);
    });
    table.add("settings", "dump", [this](const json::Value &) {
        loadLocked();
        return dumpLocked();
    });
    table.add("settings", "set", [this](const json::Value &body) {
        const std::string &key = body["key"].toString();
        if (key.empty())
            return invalidReply("set needs a key");
        json::Value op = json::Value::object();
        op.set("op", "set");
        op.set("key", key);
        op.set("value", body["value"]);
        return transactLocked(0, json::Value::array({op}));
    });
    for (const char *verb : {"toggle", "reset"}) {
        table.add("settings", verb, [this, verb](const json::Value &body) {
            const std::string &key = body["key"].toString();
            if (key.empty())
                return invalidReply("verb needs a key");
            json::Value op = json::Value::object();
            op.set("op", verb);
            op.set("key", key);
            return transactLocked(0, json::Value::array({op}));
        });
    }
    table.add("settings", "transact", [this](const json::Value &body) {
        if (!body["ops"].isArray())
            return invalidReply("transact needs an ops array");
        return transactLocked(body["expectedRevision"].toUint64(), body["ops"]);
    });
    table.add("env", "ensure", [this](const json::Value &) { return ensureEnvLocked(); });
    table.add("env", "render", [this](const json::Value &) { return renderEnvLocked(); });
}

void SettingsDomain::registerTransacts(TransactTable &table)
{
    table["settings"] = [this](uint64_t expected, const json::Value &ops) {
        if (!ops.isArray())
            return invalidReply("opsJson must be a JSON array");
        return transactLocked(expected, ops);
    };
}

std::vector<WatchSpec> SettingsDomain::watches() const
{
    const std::string &file = store_.paths().settingsFile;
    // Debounce external edits: a non-atomic writer truncates the file before
    // writing its new bytes, and adopting the transient empty file would look
    // like a valid {} settings reset that bumps the revision. A short settle
    // window lets the complete write land before adopt() reads it.
    return {WatchSpec{fs::parentDir(file), {fs::fileName(file)}, 50}};
}

void SettingsDomain::adopt(AdoptOutcome &outcome)
{
    // Self-echo guard: bytes this process wrote (or last adopted) are
    // not an external edit. The transaction cache keeps pre-op raw
    // overrides, so value comparison alone would re-adopt own commits.
    bool exists = false;
    const std::string bytes = fs::readFile(store_.paths().settingsFile, &exists);
    const std::string fileHash = exists ? sha256Hex(bytes) : std::string();
    if (!fileHash.empty() && fileHash == store_.ownSettingsHash())
        return;
    const json::Value beforeValues = values_;
    const json::Value beforeRaw = rawOverrides_;
    const json::Value beforeIdle = idle_;
    const std::string beforeEnv = envText_;
    const std::string beforeFault = fault_;
    loadLocked();
    store_.setOwnSettingsHash(fileHash);
    if (fault_ == "malformed" && beforeFault != "malformed") {
        if (store_.publishLocked(false))
            outcome.propertiesChanged = true;
    } else if (!json::equal(values_, beforeValues) || !json::equal(rawOverrides_, beforeRaw)
               || !json::equal(idle_, beforeIdle) || envText_ != beforeEnv) {
        store_.bumpRevisionLocked();
        if (store_.publishLocked(false))
            outcome.committedDomains.push_back("settings");
    } else if (fault_ != beforeFault) {
        if (store_.publishLocked(false))
            outcome.propertiesChanged = true;
    }
}

} // namespace vb
