#include "domains/settings/settingslib.h"

#include "core/regex.h"
#include "core/text.h"

#include <cmath>
#include <cstdio>
#include <memory>
#include <optional>
#include <set>
#include <unordered_map>

namespace vb::settingslib {
namespace {

using Type = Value::Type;
using Strings = std::vector<std::string>;

bool isObject(const Value &value)
{
    return value.isObject();
}

// JS String(value) for the scalar/array shapes the catalog uses.
std::string jsString(const Value &value)
{
    switch (value.type()) {
    case Type::Null: return "null";
    case Type::Bool: return value.boolean() ? "true" : "false";
    case Type::Number: return json::numberToString(value.number());
    case Type::String: return value.str();
    case Type::Array: {
        Strings parts;
        for (const Value &entry : value.items())
            parts.push_back(entry.isNull() ? std::string() : jsString(entry));
        return text::join(parts, ",");
    }
    case Type::Object: return "[object Object]";
    }
    return std::string();
}

std::string prettify(const std::string &raw)
{
    std::string out;
    bool capitalizeNext = true;
    for (char ch : raw) {
        if (ch == '_' || ch == '-') {
            out += ' ';
            capitalizeNext = true;
            continue;
        }
        if (ch >= 'A' && ch <= 'Z')
            ch = static_cast<char>(ch - 'A' + 'a');
        if (capitalizeNext && ch >= 'a' && ch <= 'z') {
            out += static_cast<char>(ch - 'a' + 'A');
            capitalizeNext = false;
        } else {
            out += ch;
            capitalizeNext = ch == ' ';
        }
    }
    return out;
}

std::string shellQuote(const std::string &raw)
{
    return "'" + text::replaceAll(raw, "'", "'\\''") + "'";
}

// Number(String(x).replace(',', '.')) gated by /^-?\d+(\.\d+)?$/.
bool toNumberJs(const Value &value, double *out)
{
    if (value.isNumber()) {
        if (!std::isfinite(value.number()))
            return false;
        *out = value.number();
        return true;
    }
    if (!value.isString())
        return false;
    std::string s = text::trimmedJs(value.str());
    const std::size_t comma = s.find(',');
    if (comma != std::string::npos)
        s[comma] = '.';
    if (s.empty())
        return false;
    std::size_t i = 0;
    if (s[0] == '-') {
        i = 1;
        if (s.size() == 1)
            return false;
    }
    bool digits = false;
    while (i < s.size() && text::isAsciiDigit(s[i])) {
        i++;
        digits = true;
    }
    if (!digits)
        return false;
    if (i < s.size() && s[i] == '.') {
        i++;
        bool frac = false;
        while (i < s.size() && text::isAsciiDigit(s[i])) {
            i++;
            frac = true;
        }
        if (!frac)
            return false;
    }
    if (i != s.size())
        return false;
    const double parsed = std::strtod(s.c_str(), nullptr);
    if (!std::isfinite(parsed))
        return false;
    *out = parsed;
    return true;
}

Strings splitDots(std::string_view key)
{
    return text::split(key, '.');
}

Strings tail(const Strings &segs, std::size_t from)
{
    return from >= segs.size() ? Strings() : Strings(segs.begin() + static_cast<long>(from), segs.end());
}

Strings head(const Strings &segs, std::size_t count)
{
    return Strings(segs.begin(), segs.begin() + static_cast<long>(std::min(count, segs.size())));
}

// --- idle timers ------------------------------------------------------

const std::map<std::string, std::string, std::less<>> &idleVerbClass()
{
    static const std::map<std::string, std::string, std::less<>> table{
        {"vb-shell session lock", "lock"},
        {"vb-shell lockscreen lock", "lock"},
        {"vb-shell session suspend", "suspend"},
        {"systemctl suspend", "suspend"},
    };
    return table;
}

std::string declaredIdleClass(const Value &row)
{
    const Value *declared = row.find("commandClass");
    if (declared == nullptr || declared->isNull())
        return std::string();
    return jsString(*declared);
}

bool idleRowSeconds(const Value &row, double *out)
{
    const bool hasSeconds = row.contains("seconds");
    const bool hasMinutes = row.contains("minutes");
    if (hasSeconds == hasMinutes)
        return false;
    const Value *rawPtr = row.find(hasSeconds ? "seconds" : "minutes");
    if (rawPtr == nullptr)
        return false;
    const double raw = rawPtr->isNumber() ? rawPtr->number() : std::nan("");
    if (!std::isfinite(raw) || raw <= 0 || std::floor(raw) != raw)
        return false;
    const double seconds = hasSeconds ? raw : raw * 60;
    if (!std::isfinite(seconds) || seconds < 1 || seconds > 2147483647.0)
        return false;
    *out = seconds;
    return true;
}

// --- path editing on ordered objects ----------------------------------

const Value *readPath(const Value &root, const Strings &segs)
{
    const Value *current = &root;
    for (const std::string &seg : segs) {
        if (current == nullptr || !current->isObject())
            return nullptr;
        current = current->find(seg);
    }
    return current;
}

Value *readPathMut(Value &root, const Strings &segs)
{
    Value *current = &root;
    for (const std::string &seg : segs) {
        if (current == nullptr || !current->isObject())
            return nullptr;
        current = current->find(seg);
    }
    return current;
}

bool writePath(Value *root, const Strings &segs, const Value &value)
{
    Value *current = root;
    for (std::size_t i = 0; i + 1 < segs.size(); i++) {
        Value *next = current->find(segs[i]);
        if (next == nullptr || next->isNull() || (!next->isObject() && !next->isArray())) {
            next = &current->set(segs[i], Value::object());
        } else if (next->isArray()) {
            return false;
        }
        current = next;
    }
    current->set(segs.back(), value);
    return true;
}

void prunePath(Value *root, const Strings &segs)
{
    if (segs.empty())
        return;
    Value *parent = readPathMut(*root, head(segs, segs.size() - 1));
    if (parent == nullptr || !parent->isObject())
        return;
    parent->remove(segs.back());
    for (int i = static_cast<int>(segs.size()) - 2; i >= 0; i--) {
        Value *node = readPathMut(*root, head(segs, static_cast<std::size_t>(i) + 1));
        if (node == nullptr || !node->isObject() || !node->members().empty())
            return;
        Value *grandparent = readPathMut(*root, head(segs, static_cast<std::size_t>(i)));
        if (grandparent == nullptr || !grandparent->isObject())
            return;
        grandparent->remove(segs[static_cast<std::size_t>(i)]);
    }
}

// --- catalog parsing ----------------------------------------------------

bool knownType(const std::string &type)
{
    return type == "bool" || type == "int" || type == "float" || type == "string" || type == "layout"
        || type == "timers";
}

bool shellCrossOk(const std::string &key)
{
    return key == "APP_LAUNCHER_ALWAYS_FOCUS" || key == "PLAYER_FADE_DURATION" || key == "misc.cursorTheme"
        || key == "misc.cursorSize";
}

// /^prefix(\.[A-Za-z0-9_-]+)+$/
bool keyMatches(std::string_view key, std::string_view prefix)
{
    if (key.size() <= prefix.size() + 1 || key.substr(0, prefix.size()) != prefix || key[prefix.size()] != '.')
        return false;
    const std::string_view rest = key.substr(prefix.size());
    std::size_t i = 0;
    while (i < rest.size()) {
        if (rest[i] != '.')
            return false;
        i++;
        const std::size_t start = i;
        while (i < rest.size() && (text::isWordish(rest[i]) || rest[i] == '_' || rest[i] == '-'))
            i++;
        if (i == start)
            return false;
    }
    return i > 0;
}

// /^[A-Z][A-Z0-9_]*$/
bool upperSnake(const std::string &key)
{
    if (key.empty() || !(key[0] >= 'A' && key[0] <= 'Z'))
        return false;
    for (const char c : key) {
        if (!((c >= 'A' && c <= 'Z') || text::isAsciiDigit(c) || c == '_'))
            return false;
    }
    return true;
}

bool isScalar(const Value &v)
{
    return v.isBool() || v.isNumber() || v.isString();
}

std::string normalizeShowIfError(const Value &raw)
{
    if (raw.isNull())
        return std::string();
    const std::vector<Value> list = raw.isArray() ? raw.items() : std::vector<Value>{raw};
    for (const Value &cond : list) {
        if (!isObject(cond))
            return "condition is not an object";
        std::string condKey;
        const Value *keyValue = cond.find("key");
        const Value *varValue = cond.find("var");
        if (keyValue != nullptr && keyValue->isString() && !keyValue->str().empty())
            condKey = keyValue->str();
        else if (varValue != nullptr && varValue->isString())
            condKey = varValue->str();
        if (condKey.empty())
            return "condition missing \"key\"";
        const bool hasEq = cond.contains("eq");
        const bool hasNeq = cond.contains("neq");
        const bool hasIn = cond.contains("in");
        if ((hasEq ? 1 : 0) + (hasNeq ? 1 : 0) + (hasIn ? 1 : 0) != 1)
            return "condition needs exactly one of eq | neq | in";
        if (hasIn) {
            const Value &inList = cond["in"];
            if (!inList.isArray() || inList.items().empty())
                return "\"in\" needs a non-empty array of scalars";
            for (const Value &entry : inList.items()) {
                if (!isScalar(entry))
                    return "\"in\" needs a non-empty array of scalars";
            }
        } else if (hasEq) {
            if (!isScalar(cond["eq"]))
                return "\"eq\" needs a scalar";
        } else if (!isScalar(cond["neq"])) {
            return "\"neq\" needs a scalar";
        }
    }
    return std::string();
}

std::string normalizeFlowError(const Value &raw, const std::string &key)
{
    if (!raw.isArray() || raw.items().empty())
        return key + ": flow must be a non-empty array of steps";
    if (raw.items().size() > 4)
        return key + ": flow holds at most 4 stages";
    for (std::size_t i = 0; i < raw.items().size(); i++) {
        const Value &step = raw.items()[i];
        const std::string at = key + ": flow step " + std::to_string(i);
        if (!isObject(step))
            return at + " is not an object";
        const Value *kindValue = step.find("kind");
        const std::string kind = kindValue != nullptr && kindValue->isString() ? kindValue->str() : std::string();
        if (kind != "select" && kind != "number" && kind != "range" && kind != "text")
            return at + " needs kind select|number|range|text";
        if (kind == "select") {
            const Value *options = step.find("options");
            if (options == nullptr || !options->isArray() || options->items().empty())
                return at + " needs non-empty options";
            for (std::size_t o = 0; o < options->items().size(); o++) {
                const Value &choice = options->items()[o];
                if (!isObject(choice))
                    return at + " option " + std::to_string(o) + " is not an object";
                const Value *v = choice.find("value");
                if (v == nullptr || !(v->isString() || v->isNumber()))
                    return at + " option " + std::to_string(o) + " needs a value";
            }
        } else if (kind == "number" || kind == "range") {
            double stepMin = 0;
            double stepMax = 0;
            bool hasStepMin = false;
            bool hasStepMax = false;
            const Value *minValue = step.find("min");
            if (minValue != nullptr && !minValue->isNull()) {
                if (!minValue->isNumber() || !std::isfinite(minValue->number()))
                    return at + " min must be a number";
                stepMin = minValue->number();
                hasStepMin = true;
            }
            const Value *maxValue = step.find("max");
            if (maxValue != nullptr && !maxValue->isNull()) {
                if (!maxValue->isNumber() || !std::isfinite(maxValue->number()))
                    return at + " max must be a number";
                stepMax = maxValue->number();
                hasStepMax = true;
            }
            if (hasStepMin && hasStepMax && stepMin >= stepMax)
                return at + " min must be < max";
            const Value *stepValue = step.find("step");
            if (stepValue != nullptr && !stepValue->isNull()) {
                if (!stepValue->isNumber() || !(stepValue->number() > 0))
                    return at + " step must be > 0";
            }
        }
    }
    return std::string();
}

bool parseOption(const Value &raw, const std::string &fileNamespace, Option *out, std::string *errorOut)
{
    const auto fail = [errorOut](const std::string &message) {
        *errorOut = message;
        return false;
    };
    if (!isObject(raw))
        return fail("option is not an object");
    std::string key;
    for (const char *field : {"key", "var", "id"}) {
        const Value *candidate = raw.find(field);
        if (candidate != nullptr && candidate->isString() && !candidate->str().empty()) {
            key = candidate->str();
            break;
        }
    }
    if (key.empty())
        return fail("option needs \"key\" (or compat \"var\"/\"id\")");

    bool isHypr = false;
    Value hyprRaw;
    const Value *hyprValue = raw.find("hypr");
    if (hyprValue != nullptr && !hyprValue->isNull()) {
        if (!hyprValue->isObject())
            return fail(key + ": hypr must be an object");
        isHypr = true;
        hyprRaw = *hyprValue;
    } else if (keyMatches(key, "hypr")) {
        isHypr = true;
        hyprRaw = Value::object();
    }
    std::string hyprKind = "option";
    std::string hyprFile;
    std::string hyprCtl;
    Strings hyprPath;
    bool hasHyprPath = false;
    if (isHypr) {
        const Value *kindValue = hyprRaw.find("kind");
        if (kindValue != nullptr && kindValue->isString() && !kindValue->str().empty())
            hyprKind = kindValue->str();
        if (hyprKind != "option" && hyprKind != "smartGaps" && hyprKind != "animPreset")
            return fail(key + ": hypr.kind must be option|smartGaps|animPreset");
        const Value *fileValue = hyprRaw.find("file");
        hyprFile = fileValue != nullptr && fileValue->isString() ? fileValue->str() : std::string();
        // The special kinds have a fixed file of their own.
        if (hyprFile.empty()) {
            if (hyprKind == "smartGaps")
                hyprFile = "$XDG_CONFIG_HOME/hypr/hyprland.conf.d/smart-gaps.lua";
            else if (hyprKind == "animPreset")
                hyprFile = "$XDG_CONFIG_HOME/hypr/hyprland.conf.d/animations.lua";
            else
                return fail(key + ": hypr.file must be a non-empty string");
        }
        const Value *pathValue = hyprRaw.find("path");
        const Value *ctlValue = hyprRaw.find("ctl");
        if (pathValue != nullptr && !pathValue->isNull()) {
            if (pathValue->isArray()) {
                for (const Value &entry : pathValue->items()) {
                    if (!entry.isString() || entry.str().empty())
                        return fail(key + ": hypr.path array must contain non-empty strings");
                    hyprPath.push_back(entry.str());
                }
                if (hyprPath.empty())
                    return fail(key + ": hypr.path must not be empty");
                hasHyprPath = true;
            } else if (pathValue->isString() && !pathValue->str().empty()) {
                hyprPath = text::split(pathValue->str(), ':');
                hasHyprPath = true;
            } else {
                return fail(key + ": hypr.path must be string or array");
            }
        } else if (ctlValue != nullptr && ctlValue->isString() && !ctlValue->str().empty()) {
            hyprPath = text::split(ctlValue->str(), '.');
            hasHyprPath = true;
        } else if (hyprKind == "option") {
            if (!keyMatches(key, "hypr"))
                return fail(key + ": hypr option key must be hypr.*");
            hyprPath = splitDots(std::string_view(key).substr(5));
            hasHyprPath = true;
        }
        hyprCtl = ctlValue != nullptr && ctlValue->isString() && !ctlValue->str().empty()
            ? ctlValue->str()
            : (hasHyprPath ? text::join(hyprPath, ".") : std::string());
        if (hyprKind == "option" && (!hasHyprPath || hyprPath.empty() || hyprCtl.empty()))
            return fail(key + ": hypr option needs path/ctl");
        if (!keyMatches(key, "hypr"))
            return fail(key + ": hypr key must be hypr.* (e.g. hypr.input.sensitivity)");
    }

    // The key decides the namespace: hypr.*, misc.*, shell.*, or an environment
    // variable when it has no dot.
    const bool isMisc = keyMatches(key, "misc");
    const bool isEnv = !isHypr && !isMisc && key.find('.') == std::string::npos;
    const Value *envFlag = raw.find("env");
    if (!isEnv && !isHypr && !isMisc && envFlag != nullptr && envFlag->isBool() && envFlag->boolean())
        return fail(key + ": dotted keys cannot have env:true");
    if (!isHypr && !isMisc && !isEnv && !keyMatches(key, "shell"))
        return fail(key
                    + ": shell key must be a full dotted path starting with \"shell.\" (pages are UI-only)");
    if (!fileNamespace.empty()) {
        const std::string actual = isHypr ? "hypr" : isMisc ? "misc" : isEnv ? "env" : "shell";
        if (actual != fileNamespace && !(fileNamespace == "shell" && shellCrossOk(key)))
            return fail(key + ": namespace mismatch - " + actual + " option in " + fileNamespace + " file");
    }

    const Value *typeValue = raw.find("type");
    std::string type = typeValue != nullptr && typeValue->isString() ? typeValue->str() : std::string();
    if (type == "object")
        type = "layout";
    else if (type == "array")
        type = "timers";
    if (!knownType(type))
        return fail(key + ": unknown type '" + type + "'");
    if (isEnv) {
        if (key.starts_with("VIBRANIUM_"))
            return fail(key + ": drop the VIBRANIUM_ prefix - it is implied");
        if (!upperSnake(key))
            return fail(key + ": env vars must be UPPER_SNAKE_CASE");
    }

    bool hasMin = false;
    bool hasMax = false;
    double min = 0;
    double max = 0;
    const Value *rangeValue = raw.find("range");
    if (rangeValue != nullptr && !rangeValue->isNull()) {
        if (rangeValue->isArray() && rangeValue->items().size() == 2 && rangeValue->items()[0].isNumber()
            && rangeValue->items()[1].isNumber()) {
            if (rangeValue->items()[0].number() >= rangeValue->items()[1].number())
                return fail(key + ": range min must be < max");
            min = rangeValue->items()[0].number();
            max = rangeValue->items()[1].number();
            hasMin = hasMax = true;
        } else if (rangeValue->isObject()) {
            const Value *rangeMin = rangeValue->find("min");
            const Value *rangeMax = rangeValue->find("max");
            if (rangeMin != nullptr && rangeMax != nullptr && rangeMin->isNumber() && rangeMax->isNumber()) {
                if (!(rangeMin->number() < rangeMax->number()))
                    return fail(key + ": range min must be < max");
                min = rangeMin->number();
                max = rangeMax->number();
                hasMin = hasMax = true;
            } else {
                return fail(key + ": range must be {min,max}");
            }
        } else {
            return fail(key + ": range must be {min,max}");
        }
    }
    if (hasMin && type == "bool")
        return fail(key + ": range not allowed on bool");

    std::vector<Value> values;
    const Value *valuesValue = raw.find("values");
    if (valuesValue != nullptr && valuesValue->isArray()) {
        for (const Value &entry : valuesValue->items()) {
            if (type == "int" || type == "float") {
                if (entry.isNumber() && std::isfinite(entry.number()))
                    values.push_back(entry);
            } else if (entry.isString() && !entry.str().empty()) {
                values.push_back(entry);
            }
        }
    }

    if (const Value *showIf = raw.find("showIf"); showIf != nullptr && !showIf->isNull()) {
        const std::string showError = normalizeShowIfError(*showIf);
        if (!showError.empty())
            return fail(key + ": malformed showIf - " + showError);
    }
    if (const Value *disabledIf = raw.find("disabledIf"); disabledIf != nullptr && !disabledIf->isNull()) {
        const std::string showError = normalizeShowIfError(*disabledIf);
        if (!showError.empty())
            return fail(key + ": malformed disabledIf - " + showError);
    }

    // requires / legacy when: validation only (the daemon never
    // evaluates these gates; a malformed declaration drops the option).
    {
        const Value *requiresValue = raw.find("requires");
        const Value *when = raw.find("when");
        const Value *disabled = raw.find("disabled");
        if (requiresValue != nullptr && !requiresValue->isNull()) {
            if (!requiresValue->isObject())
                return fail(key + ": requires must be an object");
            bool any = false;
            for (const char *field : {"chassis", "binary"}) {
                const Value *entry = requiresValue->find(field);
                if (entry != nullptr && !entry->isNull()) {
                    if (!entry->isString() || text::trimmed(entry->str()).empty())
                        return fail(key + ": requires." + field + " must be non-empty string");
                    any = true;
                }
            }
            if (!any)
                return fail(key + ": requires needs at least chassis or binary");
        } else if (when != nullptr || disabled != nullptr) {
            const std::string w = when != nullptr && when->isString() ? text::trimmedJs(when->str()) : std::string();
            if (!w.empty() && !text::contains(w, "wiremix")
                && !(text::contains(w, "CHASSIS_TYPE") && text::contains(w, "laptop"))
                && !(text::contains(w, "CHASSIS_TYPE") && text::contains(w, "!= vm")))
                return fail(key + ": when not translatable - use requires");
        }
    }

    if (const Value *flow = raw.find("flow"); flow != nullptr && !flow->isNull()) {
        const std::string flowError = normalizeFlowError(*flow, key);
        if (!flowError.empty())
            return fail(flowError);
    }

    Option opt;
    opt.key = key;
    opt.type = type;
    opt.env = isEnv;
    opt.misc = isMisc;
    opt.hypr = isHypr;
    const Value *hookValue = raw.find("hook");
    opt.hook = hookValue != nullptr && hookValue->isString() ? hookValue->str() : std::string();
    const Value *allowEmpty = raw.find("allowEmpty");
    opt.allowEmpty = allowEmpty != nullptr && allowEmpty->isBool() && allowEmpty->boolean();
    const Value *patternValue = raw.find("pattern");
    opt.pattern = patternValue != nullptr && patternValue->isString() ? patternValue->str() : std::string();
    const Value *patternHint = raw.find("patternHint");
    opt.patternHint = patternHint != nullptr && patternHint->isString() ? patternHint->str() : std::string();
    opt.hasMin = hasMin;
    opt.hasMax = hasMax;
    opt.min = min;
    opt.max = max;
    opt.values = std::move(values);
    opt.hyprFile = hyprFile;
    opt.hyprCtl = hyprCtl;
    opt.hyprKind = hyprKind;
    opt.hyprPath = hyprPath;

    const Value *defaultValue = raw.find("default");
    if (defaultValue == nullptr)
        return fail(key + ": bad default undefined (expected a value)");
    const ValidateResult check = validateValue(opt, *defaultValue);
    if (!check.ok)
        return fail(key + ": bad default " + json::stringify(*defaultValue) + " (" + check.error + ")");
    opt.def = check.value;
    *out = std::move(opt);
    return true;
}

void parseSection(const Value &raw, const std::string &fallback, const std::string &fileNamespace,
                  std::vector<Option> *flatOptions, Section *outSection)
{
    Section section;
    if (!isObject(raw)) {
        section.label = prettify(fallback);
        *outSection = section;
        return;
    }
    const Value *groupValue = raw.find("group");
    if (groupValue != nullptr && groupValue->isString() && !groupValue->str().empty())
        section.group = groupValue->str();
    std::string label;
    const Value *labelValue = raw.find("label");
    const Value *titleValue = raw.find("title");
    if (labelValue != nullptr && labelValue->isString())
        label = labelValue->str();
    else if (titleValue != nullptr && titleValue->isString())
        label = titleValue->str();
    if (label.empty())
        label = prettify(fallback);
    section.label = label;

    const Value *optionsValue = raw.find("options");
    if (optionsValue != nullptr && optionsValue->isArray()) {
        std::set<std::string, std::less<>> seen;
        for (const Value &entry : optionsValue->items()) {
            Option opt;
            std::string error;
            if (!parseOption(entry, fileNamespace, &opt, &error))
                continue;
            if (seen.contains(opt.key))
                continue;
            seen.insert(opt.key);
            section.optionIndexes.push_back(static_cast<int>(flatOptions->size()));
            flatOptions->push_back(std::move(opt));
        }
    }
    *outSection = std::move(section);
}

// Catalog patterns are JS RegExp sources (see core/regex.h for the
// supported subset). Compiled once per distinct pattern; a pattern that
// does not compile never rejects a value, as SettingsLib consumers
// skipped invalid expressions.
const Regex *compiledPattern(const std::string &pattern)
{
    static std::unordered_map<std::string, std::optional<Regex>> cache;
    auto it = cache.find(pattern);
    if (it == cache.end())
        it = cache.emplace(pattern, Regex::compile(pattern)).first;
    return it->second ? &*it->second : nullptr;
}

ValidateResult failWith(const std::string &error)
{
    ValidateResult result;
    result.error = error;
    return result;
}

ValidateResult okWith(Value value)
{
    ValidateResult result;
    result.ok = true;
    result.value = std::move(value);
    return result;
}

std::string listedValues(const std::vector<Value> &values)
{
    Strings parts;
    for (const Value &entry : values)
        parts.push_back(jsString(entry));
    return text::join(parts, ", ");
}

std::string fixed6(double value)
{
    char buf[512];
    std::snprintf(buf, sizeof(buf), "%.6f", value);
    return buf;
}

std::string formatBashValue(const Option &opt, const Value *value)
{
    const Value missing;
    const Value &v = value != nullptr ? *value : missing;
    if (opt.type == "bool")
        return v.isBool() && v.boolean() ? "true" : "false";
    if (opt.type == "int") {
        if (!v.isNumber())
            return "NaN";
        return json::numberToString(std::floor(v.number() + 0.5));
    }
    if (opt.type == "float") {
        if (!v.isNumber())
            return "undefined";
        std::string out = json::numberToString(v.number());
        if (out.find('e') != std::string::npos || out.find('E') != std::string::npos)
            out = fixed6(v.number());
        return out;
    }
    if (opt.type == "string")
        return shellQuote(v.isNull() && value == nullptr ? std::string("undefined") : jsString(v));
    return "''";
}

constexpr const char *kIdleKey = "shell.idle.timers";

Value idleEffectiveValue(const Schema &schema, const Value &values)
{
    const Option *opt = schema.option(kIdleKey);
    const Value *current = values.find(kIdleKey);
    if (current != nullptr && validateIdleTimers(*current).empty())
        return normalizeIdleTimers(*current);
    if (opt != nullptr)
        return normalizeIdleTimers(opt->def);
    return Value::array();
}

Value idleBlock(const Schema &schema, const Value &values, const Value &rawOverrides)
{
    Value block = Value::object();
    const Value *rawTimers = rawOverrides.find(kIdleKey);
    block.set("raw", rawTimers != nullptr ? *rawTimers : Value());
    block.set("effective", idleEffectiveValue(schema, values));
    return block;
}

TransactResult transactFail(const std::string &code, const std::string &error, const std::string &key)
{
    TransactResult result;
    result.code = code;
    result.error = error;
    result.key = key;
    return result;
}

} // namespace

bool parseUnifiedCatalog(std::string_view catalogText, Schema *shellSchema, Schema *hyprSchema,
                         std::string *error)
{
    const std::string stripped = stripJsonc(catalogText);
    Value root;
    std::string parseError;
    if (!json::parse(stripped, &root, &parseError) || !root.isObject()) {
        *error = parseError.empty() ? "unified catalog must be an object with pages" : parseError;
        return false;
    }
    const Value *pagesValue = root.find("pages");
    const Value *sectionsValue = root.find("sections");
    const Value *rawSections = nullptr;
    if (pagesValue != nullptr && pagesValue->isArray())
        rawSections = pagesValue;
    else if (sectionsValue != nullptr && sectionsValue->isArray())
        rawSections = sectionsValue;
    if (rawSections == nullptr) {
        *error = "unified catalog needs a pages array";
        return false;
    }
    std::vector<Section> sections;
    std::vector<Option> options;
    std::set<std::string, std::less<>> allKeys;
    for (std::size_t i = 0; i < rawSections->items().size(); i++) {
        const Value &rawPage = rawSections->items()[i];
        std::string group;
        if (isObject(rawPage)) {
            const Value *groupValue = rawPage.find("group");
            if (groupValue != nullptr && groupValue->isString())
                group = groupValue->str();
        }
        const std::string ns = (group == "shell" || group == "env" || group == "hypr") ? group : std::string();
        Section section;
        parseSection(rawPage, "section " + std::to_string(i + 1), ns, &options, &section);
        for (const int index : section.optionIndexes) {
            const std::string &key = options[static_cast<std::size_t>(index)].key;
            if (allKeys.contains(key)) {
                *error = "duplicate option: " + key;
                return false;
            }
            allKeys.insert(key);
        }
        sections.push_back(std::move(section));
    }
    const auto build = [&](bool hypr, Schema *schema) {
        for (const Section &section : sections) {
            const bool wanted = hypr ? section.group == "hypr" : (section.group == "shell" || section.group == "env");
            if (!wanted)
                continue;
            Section remapped = section;
            for (std::size_t k = 0; k < remapped.optionIndexes.size(); k++) {
                const Option &opt = options[static_cast<std::size_t>(section.optionIndexes[k])];
                remapped.optionIndexes[k] = static_cast<int>(schema->options.size());
                schema->byKey[opt.key] = static_cast<int>(schema->options.size());
                schema->options.push_back(opt);
            }
            schema->sections.push_back(std::move(remapped));
        }
    };
    build(false, shellSchema);
    build(true, hyprSchema);
    return true;
}

std::string stripJsonc(std::string_view input)
{
    std::string withoutComments;
    withoutComments.reserve(input.size());
    std::size_t pos = 0;
    while (pos < input.size()) {
        std::size_t lineEnd = input.find('\n', pos);
        const bool hasNewline = lineEnd != std::string_view::npos;
        if (!hasNewline)
            lineEnd = input.size();
        std::size_t probe = pos;
        while (probe < lineEnd && (input[probe] == ' ' || input[probe] == '\t'))
            probe++;
        const bool isComment = probe + 1 < lineEnd && input[probe] == '/' && input[probe + 1] == '/';
        if (!isComment)
            withoutComments.append(input.substr(pos, lineEnd - pos + (hasNewline ? 1 : 0)));
        pos = hasNewline ? lineEnd + 1 : input.size();
    }
    std::string out;
    out.reserve(withoutComments.size());
    std::size_t i = 0;
    while (i < withoutComments.size()) {
        if (withoutComments[i] == ',') {
            std::size_t j = i + 1;
            while (j < withoutComments.size()) {
                std::size_t len = 1;
                const unsigned char c = static_cast<unsigned char>(withoutComments[j]);
                bool space = c == ' ' || (c >= 0x09 && c <= 0x0D);
                if (!space && c >= 0x80) {
                    // Multi-byte whitespace (QChar::isSpace) between the
                    // comma and the bracket.
                    const std::string probeText = text::trimmedLeft(std::string_view(withoutComments).substr(j));
                    const std::size_t consumed = withoutComments.size() - j - probeText.size();
                    if (consumed > 0) {
                        space = true;
                        len = consumed;
                    }
                }
                if (!space)
                    break;
                j += len;
            }
            if (j < withoutComments.size() && (withoutComments[j] == '}' || withoutComments[j] == ']')) {
                out.append(withoutComments, i + 1, j - i);
                i = j + 1;
                continue;
            }
        }
        out += withoutComments[i++];
    }
    return out;
}

ValidateResult validateValue(const Option &opt, const Value &value)
{
    if (opt.type == "bool") {
        if (value.isBool())
            return okWith(value);
        if (value.isString() && value.str() == "true")
            return okWith(Value(true));
        if (value.isString() && value.str() == "false")
            return okWith(Value(false));
        return failWith("expected true or false");
    }
    if (opt.type == "int" || opt.type == "float") {
        double n = 0;
        if (!toNumberJs(value, &n))
            return failWith("expected a number");
        if (opt.type == "int" && std::floor(n) != n)
            return failWith("expected an integer");
        if (opt.hasMin && n < opt.min)
            return failWith("minimum is " + json::numberToString(opt.min));
        if (opt.hasMax && n > opt.max)
            return failWith("maximum is " + json::numberToString(opt.max));
        if (!opt.values.empty()) {
            bool listed = false;
            for (const Value &entry : opt.values) {
                if (entry.isNumber() && entry.number() == n)
                    listed = true;
            }
            if (!listed)
                return failWith("expected one of: " + listedValues(opt.values));
        }
        return okWith(Value(n));
    }
    if (opt.type == "string") {
        if (!value.isString())
            return failWith("expected a string");
        const std::string trimmedValue = text::trimmed(value.str());
        if (trimmedValue.empty()) {
            if (opt.allowEmpty)
                return okWith(Value(std::string()));
            return failWith("expected a non-empty string");
        }
        if (!opt.values.empty()) {
            bool listed = false;
            for (const Value &entry : opt.values) {
                if (entry.isString() && entry.str() == trimmedValue)
                    listed = true;
            }
            if (!listed)
                return failWith("expected one of: " + listedValues(opt.values));
        }
        if (!opt.pattern.empty()) {
            const Regex *re = compiledPattern(opt.pattern);
            if (re != nullptr && !re->search(trimmedValue))
                return failWith(!opt.patternHint.empty() ? opt.patternHint : "expected the declared shape");
        }
        return okWith(Value(trimmedValue));
    }
    if (opt.type == "layout") {
        if (!isObject(value))
            return failWith("expected an object");
        Value zones = Value::object();
        for (const char *zoneName : {"left", "center", "right", "disabled"}) {
            std::vector<Value> ids;
            const Value *list = value.find(zoneName);
            if (list != nullptr) {
                if (!list->isArray())
                    return failWith(std::string("layout.") + zoneName + " must be an array");
                for (const Value &entry : list->items()) {
                    if (!entry.isString() || entry.str().empty())
                        return failWith(std::string("layout.") + zoneName + " must hold non-empty strings");
                    bool seen = false;
                    for (const Value &existing : ids) {
                        if (existing.str() == entry.str())
                            seen = true;
                    }
                    if (!seen)
                        ids.push_back(entry);
                }
            }
            zones.set(zoneName, Value::array(std::move(ids)));
        }
        return okWith(std::move(zones));
    }
    if (opt.type == "timers") {
        const std::string err = validateIdleTimers(value);
        if (!err.empty())
            return failWith(err);
        return okWith(value);
    }
    return failWith("unknown type");
}

std::string validateIdleTimers(const Value &list)
{
    if (!list.isArray())
        return "timers must be an array";
    std::set<double> seenSeconds;
    std::map<std::string, int, std::less<>> seenActions;
    double previous = -1;
    for (std::size_t i = 0; i < list.items().size(); i++) {
        const Value &row = list.items()[i];
        const std::string n = std::to_string(i + 1);
        if (!isObject(row))
            return "timer " + n + " must be an object";
        double seconds = 0;
        if (!idleRowSeconds(row, &seconds))
            return "timer " + n + " needs one positive integer seconds or minutes field";
        const Value *actionValue = row.find("action");
        const std::string action = actionValue != nullptr && actionValue->isString() ? actionValue->str() : std::string();
        if (action != "lock" && action != "suspend" && action != "command")
            return "timer " + n + " action must be lock, suspend or command";
        const Value *commandValue = row.find("command");
        if (action == "command" && (commandValue == nullptr || !commandValue->isString()))
            return "timer " + n + " command action needs a command string";
        const std::string declared = declaredIdleClass(row);
        if (!declared.empty() && declared != "lock" && declared != "suspend")
            return "timer " + n + " commandClass must be lock, suspend or empty";
        if (seenSeconds.contains(seconds))
            return "duplicate timer seconds: " + json::numberToString(seconds);
        seenSeconds.insert(seconds);
        if (seconds <= previous)
            return "timers must be strictly increasing by seconds";
        previous = seconds;
        const std::string actionKey =
            action == "command" ? "command:" + declared + ":" + text::trimmedJs(commandValue->str()) : action;
        if (const auto found = seenActions.find(actionKey); found != seenActions.end())
            return "timer " + n + " duplicates the action of timer " + std::to_string(found->second);
        seenActions[actionKey] = static_cast<int>(i + 1);
    }
    return std::string();
}

Value normalizeIdleTimers(const Value &list)
{
    if (!list.isArray())
        return list;
    Value out = Value::array();
    for (const Value &row : list.items()) {
        if (!isObject(row))
            return list;
        double seconds = 0;
        if (!idleRowSeconds(row, &seconds))
            return list;
        Value clean = Value::object();
        const Value *actionValue = row.find("action");
        clean.set("seconds", seconds);
        clean.set("action", actionValue != nullptr ? *actionValue : Value());
        const Value *commandValue = row.find("command");
        const bool isCommand = actionValue != nullptr && actionValue->isString() && actionValue->str() == "command"
            && commandValue != nullptr && commandValue->isString();
        if (isCommand)
            clean.set("command", *commandValue);
        const std::string declared = declaredIdleClass(row);
        if (!declared.empty()) {
            clean.set("commandClass", declared);
        } else if (isCommand) {
            const auto found = idleVerbClass().find(text::trimmedJs(commandValue->str()));
            if (found != idleVerbClass().end())
                clean.set("commandClass", found->second);
        }
        out.push(std::move(clean));
    }
    return out;
}

Value buildIdleTimerRows(const Value &list)
{
    Value clean = Value::array();
    if (!list.isArray())
        return clean;
    for (const Value &row : list.items()) {
        double seconds = 0;
        idleRowSeconds(row, &seconds);
        Value entry = Value::object();
        entry.set("seconds", seconds);
        const Value *actionValue = row.find("action");
        entry.set("action", actionValue != nullptr ? *actionValue : Value());
        if (actionValue != nullptr && actionValue->isString() && actionValue->str() == "command") {
            if (const Value *commandValue = row.find("command"))
                entry.set("command", *commandValue);
            const std::string declared = declaredIdleClass(row);
            if (!declared.empty())
                entry.set("commandClass", declared);
        }
        clean.push(std::move(entry));
    }
    return clean;
}

SourceResult parseUserSource(std::string_view sourceText)
{
    SourceResult result;
    const std::string stripped = stripJsonc(sourceText);
    if (text::trimmed(stripped).empty()) {
        result.raw = Value::object();
        return result;
    }
    Value parsed;
    if (!json::parse(stripped, &parsed) || !parsed.isObject()) {
        result.raw = Value::object();
        result.malformed = true;
        return result;
    }
    result.raw = std::move(parsed);
    return result;
}

Value extractOverrides(const Schema &schema, const Value &userData)
{
    Value out = Value::object();
    if (!userData.isObject())
        return out;
    const Value *opts = userData.find("options");
    if (opts != nullptr && opts->isObject()) {
        for (const auto &[key, value] : opts->members()) {
            const Option *opt = schema.option(key);
            if (opt != nullptr && !opt->hypr && !opt->misc)
                out.set(key, value);
        }
    }
    const Value *shellValue = userData.find("shell");
    const Value shellObject = shellValue != nullptr && shellValue->isObject() ? *shellValue : Value::object();
    for (const Option &opt : schema.options) {
        if (opt.env || opt.hypr || opt.misc)
            continue;
        if (const Value *value = readPath(shellObject, tail(splitDots(opt.key), 1)))
            out.set(opt.key, *value);
    }
    return out;
}

ResolveResult resolveValues(const Schema &schema, const Value &userData)
{
    ResolveResult result;
    Value values = Value::object();
    for (const Option &opt : schema.options)
        values.set(opt.key, opt.def);
    Value validOverrides = Value::object();
    const Value rawOverrides = extractOverrides(schema, userData);
    for (const auto &[key, original] : rawOverrides.members()) {
        Value override = original;
        if ((key == "shell.statusbar.volumeRightClick" || key == "shell.statusbar.volumeMicRightClick")
            && override.isString()
            && (override.str() == "vb-shell app audioMixer" || override.str() == "vb-shell app toggle audioMixer"))
            override = Value("vb-shell app toggle audioSettings");
        const Option *opt = schema.option(key);
        const ValidateResult check = validateValue(*opt, override);
        if (check.ok) {
            values.set(key, check.value);
            validOverrides.set(key, check.value);
        } else {
            result.issues.push_back(key + ": " + check.error + " - using default");
        }
    }
    result.values = std::move(values);
    result.validOverrides = std::move(validOverrides);
    result.rawOverrides = rawOverrides;
    return result;
}

Value composeManaged(const Schema &schema, const Value &raw, const Value &validOverrides)
{
    Value out = isObject(raw) ? raw : Value::object();
    for (const Option &opt : schema.options) {
        if (opt.hypr || opt.misc)
            continue;
        Strings segs;
        if (opt.env) {
            segs = {"options", opt.key};
        } else {
            segs = {"shell"};
            for (std::string &seg : tail(splitDots(opt.key), 1))
                segs.push_back(std::move(seg));
        }
        if (const Value *override = validOverrides.find(opt.key)) {
            writePath(&out, segs, *override);
            continue;
        }
        const Value *current = readPath(out, segs);
        if (current == nullptr || !validateValue(opt, *current).ok)
            continue;
        prunePath(&out, segs);
    }
    return out;
}

Value writeRawSection(const Value &raw, const std::string &section, const std::string &key, const Value &value)
{
    Value next = raw.isObject() ? raw : Value::object();
    const Value *shell = next.find("shell");
    Value shellObject = shell != nullptr && shell->isObject() ? *shell : Value::object();
    const Value *sectionObject = shellObject.find(section);
    Value sectionCopy = sectionObject != nullptr && sectionObject->isObject() ? *sectionObject : Value::object();
    sectionCopy.set(key, value);
    shellObject.set(section, std::move(sectionCopy));
    next.set("shell", std::move(shellObject));
    return next;
}

std::string renderEnv(const Schema &schema, const Value &values)
{
    Strings lines{"# Generated by Vibranium shell. DO NOT EDIT.",
                  "# Source of truth: ~/.config/vibranium/settings.json"};
    for (const Section &section : schema.sections) {
        bool wroteHeader = false;
        for (const int index : section.optionIndexes) {
            const Option &opt = schema.options[static_cast<std::size_t>(index)];
            if (!opt.env || opt.hypr || opt.misc)
                continue;
            if (!wroteHeader) {
                lines.emplace_back();
                lines.push_back("# " + section.label);
                wroteHeader = true;
            }
            lines.push_back(opt.key + "=" + formatBashValue(opt, values.find(opt.key)));
        }
    }
    return text::join(lines, "\n") + "\n";
}

ResolveReadResult resolveRead(const Schema &schema, std::string_view rawText)
{
    ResolveReadResult result;
    const SourceResult source = parseUserSource(rawText);
    const Value parsed = source.malformed ? Value::object() : source.raw;
    const ResolveResult resolved = resolveValues(schema, parsed);
    const Value rawOverrides = extractOverrides(schema, parsed);
    Value values = resolved.values;
    values.set(kIdleKey, idleEffectiveValue(schema, values));
    result.ok = true;
    result.fault = source.malformed ? "malformed" : "";
    result.idle = idleBlock(schema, resolved.values, rawOverrides);
    result.envText = renderEnv(schema, values);
    result.values = std::move(values);
    result.rawOverrides = rawOverrides;
    return result;
}

TransactResult transact(const Schema &schema, std::string_view rawText, const Value &ops)
{
    const SourceResult source = parseUserSource(rawText);
    if (source.malformed)
        return transactFail("fault", "settings file is malformed", "");
    const ResolveResult resolved = resolveValues(schema, source.raw);
    Value values = resolved.values;
    Value overrides = resolved.validOverrides;
    const Value rawOverrides = extractOverrides(schema, source.raw);
    Value rawDoc = source.raw;
    Strings touched;
    std::set<std::string, std::less<>> seen;
    // A value equal to its default is removed from the overrides.
    const auto commitOne = [&](const std::string &key, const Value &v) {
        const Option *opt = schema.option(key);
        values.set(key, v);
        if (opt != nullptr && json::sameJs(v, opt->def))
            overrides.remove(key);
        else
            overrides.set(key, v);
        if (!seen.contains(key)) {
            seen.insert(key);
            touched.push_back(key);
        }
    };
    const std::vector<Value> empty;
    const std::vector<Value> &opList = ops.isArray() ? ops.items() : empty;
    for (std::size_t i = 0; i < opList.size(); i++) {
        const Value &op = opList[i];
        const std::string n = std::to_string(i + 1);
        if (!op.isObject())
            return transactFail("invalid", "op " + n + " is not an object", "");
        const std::string opName = op["op"].toString();
        if (opName == "setRaw") {
            if (!op["section"].isString() || !op["key"].isString())
                return transactFail("invalid", "setRaw needs section and key", "");
            rawDoc = writeRawSection(rawDoc, op["section"].str(), op["key"].str(), op["value"]);
            continue;
        }
        const std::string key = op["key"].toString();
        if (!op["key"].isString() || key.empty())
            return transactFail("invalid", "op " + n + " needs a key", "");
        const Option *opt = schema.option(key);
        if (opt == nullptr)
            return transactFail("invalid", "unknown option", key);
        if (opt->hypr || opt->misc)
            return transactFail("invalid", "option is not owned by domain 1", key);
        if (opName == "set") {
            const ValidateResult check = validateValue(*opt, op["value"]);
            if (!check.ok)
                return transactFail("invalid", check.error, key);
            Value v = check.value;
            if (key == kIdleKey && opt->type == "timers")
                v = buildIdleTimerRows(check.value);
            commitOne(key, v);
        } else if (opName == "toggle") {
            if (opt->type != "bool")
                return transactFail("invalid", "toggle needs a bool option", key);
            const Value *current = values.find(key);
            const bool toggled = !(current != nullptr && current->isBool() && current->boolean());
            const ValidateResult check = validateValue(*opt, Value(toggled));
            if (!check.ok)
                return transactFail("invalid", check.error, key);
            commitOne(key, check.value);
        } else if (opName == "reset") {
            commitOne(key, opt->def);
        } else {
            return transactFail("invalid", "unknown op " + opName, key);
        }
    }
    // The ops are valid one by one. Now check values that depend on each other.
    const Value *dayStart = values.find("shell.nightLight.schedule.dayStart");
    const Value *nightStart = values.find("shell.nightLight.schedule.nightStart");
    if (dayStart != nullptr && nightStart != nullptr && json::sameJs(*dayStart, *nightStart))
        return transactFail("invalid", "dayStart must differ from nightStart", "shell.nightLight.schedule.dayStart");
    const auto pairCheck = [&](const char *k1, const char *k2, double lo, double hi, const std::string &label,
                               TransactResult *out) {
        const Value *a = values.find(k1);
        const Value *b = values.find(k2);
        if (a == nullptr || !a->isNumber() || a->number() < lo || a->number() > hi) {
            *out = transactFail("invalid", label + " out of range", k1);
            return false;
        }
        if (b == nullptr || !b->isNumber() || b->number() < lo || b->number() > hi) {
            *out = transactFail("invalid", label + " out of range", k2);
            return false;
        }
        return true;
    };
    TransactResult pairFailure;
    if (!pairCheck("shell.nightLight.schedule.dayTemperature", "shell.nightLight.schedule.nightTemperature", 1000,
                   20000, "temperature", &pairFailure)
        || !pairCheck("shell.nightLight.schedule.dayGamma", "shell.nightLight.schedule.nightGamma", 0, 200,
                      "gamma", &pairFailure))
        return pairFailure;
    const Value *idleValue = values.find(kIdleKey);
    const std::string idleError = idleValue != nullptr ? validateIdleTimers(*idleValue) : "timers must be an array";
    if (!idleError.empty())
        return transactFail("invalid", idleError, kIdleKey);

    const Value composed = composeManaged(schema, rawDoc, overrides);
    Value effectiveValues = values;
    effectiveValues.set(kIdleKey, idleEffectiveValue(schema, values));
    Value changed = Value::array();
    // Report only the keys whose value really changed, each with its hook.
    // An op can set a value to what it already was.
    for (const std::string &key : touched) {
        const Value *before = resolved.values.find(key);
        const Value *after = values.find(key);
        const Value previous = before != nullptr ? *before : Value();
        const Value next = after != nullptr ? *after : Value();
        if (!json::sameJs(next, previous)) {
            const Option *opt = schema.option(key);
            Value change = Value::object();
            change.set("key", key);
            change.set("hook", opt != nullptr ? opt->hook : std::string());
            changed.push(std::move(change));
        }
    }
    TransactResult result;
    result.ok = true;
    result.composedText = json::stringify(composed, 2) + "\n";
    result.envText = renderEnv(schema, effectiveValues);
    result.idle = idleBlock(schema, values, rawOverrides);
    result.values = std::move(effectiveValues);
    result.rawOverrides = rawOverrides;
    result.changed = std::move(changed);
    return result;
}

WriteTopRawResult writeTopRaw(const Schema &schema, std::string_view rawText, const std::string &section,
                              const std::string &key, const Value &value)
{
    WriteTopRawResult result;
    const SourceResult source = parseUserSource(rawText);
    if (source.malformed) {
        result.code = "fault";
        result.error = "settings file is malformed";
        return result;
    }
    const ResolveResult resolved = resolveValues(schema, source.raw);
    Value rawDoc = source.raw;
    const Value *existing = rawDoc.find(section);
    Value sec = existing != nullptr && existing->isObject() ? *existing : Value::object();
    sec.set(key, value);
    rawDoc.set(section, std::move(sec));
    const Value composed = composeManaged(schema, rawDoc, resolved.validOverrides);
    result.ok = true;
    result.composedText = json::stringify(composed, 2) + "\n";
    return result;
}

} // namespace vb::settingslib
