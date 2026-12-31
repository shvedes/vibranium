#pragma once

// Native port of shell/common/settings/SettingsLib.js plus the daemon
// bridge composition (resolve -> per-op validate/commit -> cross-key
// checks -> composeManaged + renderEnv). Output bytes are pinned by the
// parity corpus in tests/shell/fixtures/native/fixtures/vibranium-parity
// and by js/daemon-parity; change the algorithm only together with the
// JS original.

#include "core/json.h"

#include <map>
#include <string>
#include <vector>

namespace vb::settingslib {

using json::Value;

struct Option {
    std::string key;
    std::string type; // bool | int | float | string | layout | timers
    Value def;
    bool env = false;
    bool misc = false;
    bool hypr = false;
    bool allowEmpty = false;
    std::string hook;
    std::string pattern;
    std::string patternHint;
    bool hasMin = false;
    bool hasMax = false;
    double min = 0;
    double max = 0;
    std::vector<Value> values;
    // Normalized hypr meta (kind option|smartGaps|animPreset).
    std::string hyprFile;
    std::string hyprCtl;
    std::string hyprKind;
    std::vector<std::string> hyprPath;
};

struct Section {
    std::string label;
    std::string group; // "" when absent
    std::vector<int> optionIndexes;
};

struct Schema {
    std::vector<Section> sections;
    std::vector<Option> options;
    std::map<std::string, int, std::less<>> byKey;

    const Option *option(std::string_view key) const
    {
        const auto it = byKey.find(key);
        return it == byKey.end() ? nullptr : &options[static_cast<std::size_t>(it->second)];
    }
};

// Unified catalog -> domain-1 schema (shell+env pages) and the hypr
// schema (hypr pages). Fails only where the JS throws (bad JSON after
// JSONC stripping, non-object root, no pages, duplicate option);
// per-option authoring errors drop that option fail-soft.
bool parseUnifiedCatalog(std::string_view catalogText, Schema *shellSchema, Schema *hyprSchema,
                         std::string *error);

// Whole-line // comments, then trailing commas before } or ].
std::string stripJsonc(std::string_view text);

struct SourceResult {
    Value raw;
    bool malformed = false;
};
SourceResult parseUserSource(std::string_view text);

struct ValidateResult {
    bool ok = false;
    Value value;
    std::string error;
};
ValidateResult validateValue(const Option &opt, const Value &value);

Value extractOverrides(const Schema &schema, const Value &userData);

struct ResolveResult {
    Value values;
    Value validOverrides;
    Value rawOverrides;
    std::vector<std::string> issues;
};
ResolveResult resolveValues(const Schema &schema, const Value &userData);
Value composeManaged(const Schema &schema, const Value &raw, const Value &validOverrides);
Value writeRawSection(const Value &raw, const std::string &section, const std::string &key,
                      const Value &value);
std::string renderEnv(const Schema &schema, const Value &values);

std::string validateIdleTimers(const Value &list);
Value normalizeIdleTimers(const Value &list);
Value buildIdleTimerRows(const Value &list);

// resolveRead: ok is false only on an internal fault; a malformed user
// file is ok with fault "malformed" and values resolved from {}.
struct ResolveReadResult {
    bool ok = false;
    std::string code;
    std::string error;
    std::string fault;
    Value values;
    Value rawOverrides;
    Value idle;
    std::string envText;
};
ResolveReadResult resolveRead(const Schema &schema, std::string_view rawText);

// One settings transaction. On ok, composedText/envText are the exact
// bytes to persist.
struct TransactResult {
    bool ok = false;
    std::string code;
    std::string error;
    std::string key;
    std::string composedText;
    std::string envText;
    Value values;
    Value rawOverrides;
    Value idle;
    Value changed;
};
TransactResult transact(const Schema &schema, std::string_view rawText, const Value &ops);

// Top-level raw-section leaf write (misc.cursor) recomposed through
// composeManaged with the pre-write valid overrides.
struct WriteTopRawResult {
    bool ok = false;
    std::string code;
    std::string error;
    std::string composedText;
};
WriteTopRawResult writeTopRaw(const Schema &schema, std::string_view rawText, const std::string &section,
                              const std::string &key, const Value &value);

} // namespace vb::settingslib
