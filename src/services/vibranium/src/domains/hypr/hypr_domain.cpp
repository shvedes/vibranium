#include "domains/hypr/hypr_domain.h"

#include "core/env.h"
#include "core/fs.h"
#include "core/hooks.h"
#include "core/hypr_ipc.h"
#include "core/sha256.h"
#include "core/text.h"
#include "domains/hypr/desktop_motion.h"
#include "domains/hypr/hypreditor.h"
#include "store/publication.h"
#include "store/store.h"

#include <algorithm>
#include <cerrno>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <set>
#include <unistd.h>

namespace vb {
namespace {

// The smart-gaps body, byte-identical to HyprlandSettings'
// _writeSmartGaps enabled branch (the shipped template is that
// literal). Disabling unlinks the file.
constexpr const char kSmartGapsContent[] = "hl.workspace_rule({\n"
                                           "  workspace = \"w[tv1] w[g0] s[false]\",\n"
                                           "  gaps_out = 0,\n"
                                           "  gaps_in = 0,\n"
                                           "})\n"
                                           "\n"
                                           "hl.window_rule({\n"
                                           "  match = {\n"
                                           "    float = false,\n"
                                           "    workspace = \"w[tv1] w[g0] s[false]\",\n"
                                           "  },\n"
                                           "  decorate = false,\n"
                                           "  rounding = 0\n"
                                           "})\n";

// Managed files in their fixed commit order.
constexpr const char *kManaged[] = {"input.lua", "look-and-feel.lua", "advanced.lua", "smart-gaps.lua",
                                    "animations.lua"};

int commitOrder(const std::string &path)
{
    const std::string base = fs::fileName(path);
    for (int i = 0; i < 5; i++) {
        if (base == kManaged[i])
            return i;
    }
    return 5;
}

// content sha256 for files, sha256("link:<target>") for the
// animations symlink, "" when absent.
std::string fileHash(const std::string &path)
{
    if (fs::isSymlink(path))
        return sha256Hex("link:" + fs::symlinkTarget(path));
    if (!fs::isFile(path))
        return std::string();
    return sha256Hex(fs::readFile(path));
}

bool smartGapsEnabledAt(const std::string &path)
{
    return fs::isFile(path) && !text::trimmed(fs::readFile(path)).empty();
}

std::string animPresetAt(const std::string &path, const std::string &fallback)
{
    if (!fs::isSymlink(path))
        return fallback;
    const std::string target = fs::symlinkTarget(path);
    if (target.empty())
        return fallback;
    std::string base = fs::fileName(target);
    if (base.ends_with(".lua"))
        base.resize(base.size() - 4);
    return base.empty() ? fallback : base;
}

struct WriteStep {
    std::string path;
    enum class Kind { Write, Unlink, Link } kind = Kind::Write;
    std::string bytes;
    std::string linkTarget;
};

// All temps first (plus .bak.<pid> copies of every existing regular
// target), then renames in the fixed order. A failed rename restores
// the already-renamed files before returning false.
bool executeWrites(std::vector<WriteStep> steps)
{
    std::stable_sort(steps.begin(), steps.end(),
                     [](const WriteStep &a, const WriteStep &b) { return commitOrder(a.path) < commitOrder(b.path); });
    struct Prepared {
        WriteStep step;
        std::string tmpPath;
        std::string bakPath;
        bool hadExisting = false;
        bool wasSymlink = false;
        std::string oldLinkTarget;
    };
    std::vector<Prepared> prepared;
    const std::string pid = std::to_string(::getpid());
    const auto cleanup = [&prepared] {
        for (const Prepared &item : prepared) {
            if (!item.tmpPath.empty())
                fs::removeFile(item.tmpPath);
            if (!item.bakPath.empty())
                fs::removeFile(item.bakPath);
        }
    };
    for (const WriteStep &step : steps) {
        Prepared item;
        item.step = step;
        item.wasSymlink = fs::isSymlink(step.path);
        item.hadExisting = item.wasSymlink || fs::exists(step.path);
        if (item.wasSymlink)
            item.oldLinkTarget = fs::symlinkTarget(step.path);
        if (item.hadExisting && !item.wasSymlink && fs::isFile(step.path)) {
            item.bakPath = step.path + ".bak." + pid;
            if (!fs::copyFileAtomic(step.path, item.bakPath)) {
                cleanup();
                return false;
            }
        }
        if (step.kind == WriteStep::Kind::Write) {
            if (!fs::writeTmpSibling(step.path, step.bytes, &item.tmpPath)) {
                prepared.push_back(item);
                cleanup();
                return false;
            }
        } else if (step.kind == WriteStep::Kind::Link) {
            item.tmpPath = step.path + ".tmp." + pid;
            fs::removeFile(item.tmpPath);
            if (::symlink(step.linkTarget.c_str(), item.tmpPath.c_str()) != 0) {
                item.tmpPath.clear();
                prepared.push_back(item);
                cleanup();
                return false;
            }
        }
        prepared.push_back(item);
    }
    std::vector<const Prepared *> done;
    bool failed = false;
    for (const Prepared &item : prepared) {
        bool ok = true;
        if (item.step.kind == WriteStep::Kind::Unlink) {
            ok = fs::removeFile(item.step.path);
            if (ok)
                fs::fsyncDir(fs::parentDir(item.step.path));
        } else {
            ok = fs::renameOver(item.tmpPath, item.step.path);
        }
        if (!ok) {
            failed = true;
            break;
        }
        done.push_back(&item);
    }
    if (failed) {
        for (auto it = done.rbegin(); it != done.rend(); ++it) {
            const Prepared &item = **it;
            if (item.wasSymlink) {
                fs::removeFile(item.step.path);
                const int restored = ::symlink(item.oldLinkTarget.c_str(), item.step.path.c_str());
                (void)restored;
            } else if (!item.bakPath.empty()) {
                fs::copyFileAtomic(item.bakPath, item.step.path);
            } else if (!item.hadExisting) {
                fs::removeFile(item.step.path);
            }
            fs::fsyncDir(fs::parentDir(item.step.path));
        }
        cleanup();
        return false;
    }
    cleanup();
    return true;
}

json::Value opsArray(const json::Value &value, bool *ok)
{
    *ok = value.isArray() || value.isObject();
    if (value.isArray())
        return value;
    if (value.isObject())
        return json::Value::array({value});
    return json::Value::array();
}

} // namespace

HyprDomain::HyprDomain(Store &store)
    : Domain(store)
{
}

void HyprDomain::seed()
{
    if (seeded_)
        return;
    seeded_ = true;
    json::Value body;
    if (!readManifestPub(store_.paths(), "hypr.pub.json", &body))
        return;
    if (body["desired"].isObject())
        desired_ = body["desired"];
    if (body["observed"].isObject())
        observed_ = body["observed"];
    const json::Value &pending = body["pendingObservation"];
    if (pending.isArray()) {
        for (const json::Value &key : pending.items()) {
            if (key.isString())
                pendingObservation_.insert(key.toString());
        }
    }
    if (body["fileHashes"].isObject())
        hashes_ = body["fileHashes"];
    observedRevision_ = body["observedRevision"].toUint64();
    instance_ = body["instance"].toString();
}

// $XDG_CONFIG_HOME / ${VAR} / ~ expansion as HyprlandEditor.expand_path
// does, with paths inside the session's hyprland.conf.d rebased onto
// this store's lua dir (the shadow tree, or a VB_*_HYPR_DIR override).
std::string HyprDomain::expandFile(const std::string &raw) const
{
    const Paths &paths = store_.paths();
    const std::string home = env::home();
    std::string out;
    if (raw.starts_with("$XDG_CONFIG_HOME/")) {
        out = paths.configHome + raw.substr(16);
    } else if (raw.starts_with("${XDG_CONFIG_HOME}/")) {
        out = paths.configHome + raw.substr(18);
    } else if (raw == "$XDG_CONFIG_HOME" || raw == "${XDG_CONFIG_HOME}") {
        out = paths.configHome;
    } else if (raw.starts_with("$HOME/")) {
        out = home + raw.substr(5);
    } else if (raw.starts_with("${HOME}/")) {
        out = home + raw.substr(7);
    } else if (raw == "~") {
        out = home;
    } else if (raw.starts_with("~/")) {
        out = home + raw.substr(1);
    } else {
        std::size_t i = 0;
        while (i < raw.size()) {
            if (raw[i] == '$') {
                std::string name;
                std::size_t advance = 1;
                if (i + 1 < raw.size() && raw[i + 1] == '{') {
                    const std::size_t close = raw.find('}', i + 2);
                    if (close != std::string::npos) {
                        name = raw.substr(i + 2, close - (i + 2));
                        advance = close - i + 1;
                    }
                } else {
                    std::size_t j = i + 1;
                    while (j < raw.size() && (text::isWordish(raw[j]) || raw[j] == '_'))
                        j++;
                    if (j > i + 1) {
                        name = raw.substr(i + 1, j - (i + 1));
                        advance = j - i;
                    }
                }
                if (!name.empty()) {
                    std::string value = env::get(name.c_str());
                    if (value.empty()) {
                        if (name == "HOME")
                            value = home;
                        else if (name == "XDG_CONFIG_HOME")
                            value = env::xdg("XDG_CONFIG_HOME", "/.config");
                        else if (name == "XDG_STATE_HOME")
                            value = env::xdg("XDG_STATE_HOME", "/.local/state");
                        else if (name == "XDG_CACHE_HOME")
                            value = env::xdg("XDG_CACHE_HOME", "/.cache");
                        else if (name == "XDG_DATA_HOME")
                            value = env::xdg("XDG_DATA_HOME", "/.local/share");
                    }
                    out += value.empty() ? raw.substr(i, advance) : value;
                    i += advance;
                    continue;
                }
            }
            out += raw[i];
            i++;
        }
    }
    const std::string sessionDir = paths.configHome + "/hypr/hyprland.conf.d";
    const std::string clean = fs::cleanPath(out);
    if (fs::parentDir(clean) == fs::cleanPath(sessionDir))
        return paths.hyprDir + "/" + fs::fileName(clean);
    return clean;
}

bool HyprDomain::ensureOptions()
{
    if (optionsLoaded_)
        return true;
    const Catalog &catalog = store_.catalog();
    if (!catalog.ok) {
        fault_ = "schema";
        return false;
    }
    options_.clear();
    for (const settingslib::Option &src : catalog.hypr.options) {
        Option opt;
        opt.key = src.key;
        opt.type = src.type;
        opt.file = src.hyprFile;
        opt.ctl = src.hyprCtl;
        opt.kind = src.hyprKind;
        opt.path = src.hyprPath;
        opt.def = src.def;
        opt.hasMin = src.hasMin;
        opt.hasMax = src.hasMax;
        opt.min = src.min;
        opt.max = src.max;
        opt.values = src.values;
        opt.pattern = src.pattern;
        opt.expandedFile = expandFile(opt.file);
        options_.push_back(std::move(opt));
    }
    optionsLoaded_ = true;
    loadSchemaSubset();
    fault_.clear();
    return true;
}

void HyprDomain::loadSchemaSubset()
{
    if (schemaLoaded_)
        return;
    schemaLoaded_ = true;
    schemaSubset_ = json::Value::object();
    schemaSubset_.set("width", 0);
    schemaSubset_.set("title", std::string());
    schemaSubset_.set("pages", json::Value::array());
    const std::string text = fs::readFile(store_.paths().catalogFile);
    if (text.empty())
        return;
    json::Value root;
    std::string error;
    if (!json::parse(settingslib::stripJsonc(text), &root, &error) || !root.isObject())
        return;
    if (root.contains("width"))
        schemaSubset_.set("width", root["width"]);
    if (root.contains("title"))
        schemaSubset_.set("title", root["title"]);
    const json::Value *pages = root.find("pages");
    if (pages == nullptr)
        pages = root.find("sections");
    if (pages == nullptr || !pages->isArray())
        return;
    json::Value kept = json::Value::array();
    for (const json::Value &page : pages->items()) {
        if (!page.isObject() || page["group"].toString() != "hypr")
            continue;
        json::Value copy = page;
        if (const json::Value *options = copy.find("options"); options != nullptr && options->isArray()) {
            json::Value filtered = json::Value::array();
            for (const json::Value &opt : options->items()) {
                if (opt.isObject() && opt["key"].toString().rfind("hypr.", 0) == 0)
                    filtered.push(opt);
            }
            copy.set("options", std::move(filtered));
        }
        kept.push(std::move(copy));
    }
    schemaSubset_.set("pages", std::move(kept));
}

const HyprDomain::Option *HyprDomain::option(const std::string &key) const
{
    for (const Option &opt : options_) {
        if (opt.key == key)
            return &opt;
    }
    return nullptr;
}

const HyprDomain::Option *HyprDomain::resolveOption(const std::string &key) const
{
    if (const Option *exact = option(key); exact != nullptr)
        return exact;
    const Option *match = nullptr;
    for (const Option &opt : options_) {
        std::string joined;
        for (const std::string &seg : opt.path) {
            if (!joined.empty())
                joined += ".";
            joined += seg;
        }
        const bool byPath = !joined.empty() && joined == key;
        const bool bySuffix = opt.key == "hypr." + key;
        if (!byPath && !bySuffix)
            continue;
        if (match != nullptr)
            return nullptr; // ambiguous short form
        match = &opt;
    }
    return match;
}

std::vector<std::string> HyprDomain::managedFiles() const
{
    std::vector<std::string> out;
    for (const char *name : kManaged)
        out.push_back(store_.paths().hyprFile(name));
    return out;
}

json::Value HyprDomain::freshHashes() const
{
    json::Value hashes = json::Value::object();
    for (const std::string &file : managedFiles()) {
        const std::string hash = fileHash(file);
        if (!hash.empty())
            hashes.set(fs::fileName(file), hash);
    }
    return hashes;
}

json::Value HyprDomain::resolveDesired(const std::map<std::string, std::string> &contents) const
{
    const settingslib::Schema &schema = store_.catalog().hypr;
    json::Value opts = json::Value::object();
    opts.set("occurrence", 1);
    json::Value desired = json::Value::object();
    for (const Option &opt : options_) {
        if (opt.kind == "option") {
            const auto it = contents.find(opt.expandedFile);
            const hypreditor::Result got =
                hypreditor::getContent(it != contents.end() ? it->second : std::string(), opt.path, opts);
            json::Value value = opt.def;
            if (got.ok) {
                if (const settingslib::Option *sopt = schema.option(opt.key)) {
                    const settingslib::ValidateResult check = settingslib::validateValue(*sopt, got.toJson());
                    if (check.ok)
                        value = check.value;
                }
            }
            desired.set(opt.key, std::move(value));
        } else if (opt.kind == "smartGaps") {
            desired.set(opt.key, smartGapsEnabledAt(store_.paths().hyprFile("smart-gaps.lua")));
        } else if (opt.kind == "animPreset") {
            desired.set(opt.key, animPresetAt(store_.paths().hyprFile("animations.lua"), opt.def.toString("default")));
        } else {
            desired.set(opt.key, opt.def);
        }
    }
    return desired;
}

void HyprDomain::trackPendingObservation(const json::Value &before, const json::Value &after)
{
    for (const Option &opt : options_) {
        if (!json::equal(before[opt.key], after[opt.key]))
            pendingObservation_.insert(opt.key);
    }
}

json::Value HyprDomain::body()
{
    seed();
    ensureOptions();
    json::Value out = store_.stampedBody();
    out.set("desired", desired_);
    out.set("observed", observed_);
    out.set("observedRevision", observedRevision_);
    json::Value pending = json::Value::array();
    for (const std::string &key : pendingObservation_)
        pending.push(key);
    out.set("pendingObservation", std::move(pending));
    out.set("instance", instance_);
    out.set("fileHashes", hashes_);
    out.set("schema", schemaSubset_);
    const json::Value presets = presetNames();
    // Only the first body seeds the adoption baseline; later bodies
    // (including Snapshot reads) must not hide a shelf change from adopt.
    if (!havePublishedPresets_) {
        publishedPresets_ = presets;
        havePublishedPresets_ = true;
    }
    out.set("presets", presets);
    out.set("fault", fault_);
    return out;
}

Reply HyprDomain::transactLocked(uint64_t expectedRevision, const json::Value &opsValue)
{
    store_.reconcileLocked();
    seed();
    bool opsOk = false;
    const json::Value ops = opsArray(opsValue, &opsOk);
    if (!opsOk)
        return store_.fail("invalid", "hypr ops must be an array or object");
    const Reply expected = store_.checkExpectedLocked(expectedRevision, ops.size());
    if (!expected.ok)
        return expected;
    if (!ensureOptions())
        return store_.fail("fault", "hypr schema unavailable");
    const settingslib::Schema &schema = store_.catalog().hypr;
    const Paths &paths = store_.paths();

    std::map<std::string, std::string> contents;
    for (const std::string &file : managedFiles())
        contents[file] = fs::readFile(file);
    const json::Value hashesFresh = freshHashes();
    const json::Value desiredFresh = resolveDesired(contents);
    const bool animationsBefore = desiredFresh["hypr.animations.enabled"].toBool(true);
    bool animationsTouched = false;

    struct Action {
        const Option *opt = nullptr;
        json::Value value;
        std::string presetSource;
    };
    // Check every op before anything is written.
    std::vector<Action> actions;
    for (const json::Value &op : ops.items()) {
        std::string opName = op["op"].toString();
        std::string key = op["key"].toString();
        const json::Value &value = op["value"];
        // "preset" and "smartgaps" are short forms of "set".
        if (opName == "preset") {
            opName = "set";
            key = "hypr.animations.preset";
        } else if (opName == "smartgaps") {
            opName = "set";
            key = "hypr.general.smart_gaps";
        }
        if (key.empty())
            return store_.fail("invalid", "hypr op needs a key");
        const Option *opt = option(key);
        if (opt == nullptr)
            return store_.fail("invalid", "unknown option", key);
        json::Value nextValue = value;
        if (opName == "toggle") {
            if (opt->kind != "option")
                return store_.fail("invalid", "toggle needs an option", key);
            nextValue = json::Value(!desiredFresh[key].toBool(false));
        } else if (opName == "reset") {
            nextValue = opt->def;
        } else if (opName != "set") {
            return store_.fail("invalid", "unknown hypr op", key);
        }
        Action action;
        action.opt = opt;
        if (opt->kind == "option") {
            const settingslib::ValidateResult checked = settingslib::validateValue(*schema.option(key), nextValue);
            if (!checked.ok)
                return store_.fail("invalid", checked.error.empty() ? "value rejected" : checked.error, key);
            action.value = checked.value;
        } else if (opt->kind == "smartGaps") {
            if (!nextValue.isBool())
                return store_.fail("invalid", "smart gaps needs a bool", key);
            action.value = nextValue;
        } else if (opt->kind == "animPreset") {
            const std::string preset = nextValue.toString();
            if (preset.empty() || text::contains(preset, '/') || text::contains(preset, '\\') || preset == "."
                || preset == "..")
                return store_.fail("invalid", "invalid animation preset", key);
            // The user shelf wins over the bundled presets.
            const std::string userSource = paths.userAnimationsDir + "/" + preset + ".lua";
            const std::string defaultSource = paths.defaultAnimationsDir + "/" + preset + ".lua";
            if (fs::isFile(userSource))
                action.presetSource = userSource;
            else if (fs::isFile(defaultSource))
                action.presetSource = defaultSource;
            else
                return store_.fail("invalid", "unknown animation preset", key);
            action.value = preset;
        } else {
            return store_.fail("invalid", "unsupported hypr kind", key);
        }
        if (action.opt->key == "hypr.animations.enabled")
            animationsTouched = true;
        actions.push_back(std::move(action));
    }

    // Conflict: a touched file whose hash moved since the last commit
    // AND whose edited path now differs from the published desired.
    for (const Action &action : actions) {
        const std::string base = fs::fileName(action.opt->expandedFile);
        const std::string &recorded = hashes_[base].toString();
        if (recorded.empty() || hashesFresh[base].toString() == recorded)
            continue;
        const json::Value &diskValue = desiredFresh[action.opt->key];
        const json::Value desiredValue =
            desired_.contains(action.opt->key) ? desired_[action.opt->key] : action.opt->def;
        if (json::equal(diskValue, desiredValue))
            continue;
        Reply reply = store_.fail("conflict", "hypr file changed on disk", action.opt->key);
        reply.result.set("file", base);
        reply.result.set("path", text::join(action.opt->path, "."));
        reply.result.set("disk", diskValue);
        reply.result.set("desired", desiredValue);
        return reply;
    }

    json::Value editOpts = json::Value::object();
    editOpts.set("occurrence", 1);
    std::map<std::string, WriteStep> plan;
    const auto planFor = [&plan](const std::string &path) -> WriteStep & {
        WriteStep &step = plan[path];
        step.path = path;
        return step;
    };
    json::Value newDesired = desiredFresh;
    json::Value changed = json::Value::array();
    for (const Action &action : actions) {
        newDesired.set(action.opt->key, action.value);
        json::Value change = json::Value::object();
        change.set("key", action.opt->key);
        change.set("value", action.value);
        changed.push(std::move(change));
        if (action.opt->kind == "option") {
            const std::string &path = action.opt->expandedFile;
            const hypreditor::Result edited = hypreditor::editContent(contents[path], action.opt->path, action.value,
                                                                      editOpts);
            if (!edited.ok)
                return store_.fail("invalid", edited.error.empty() ? "edit failed" : edited.error, action.opt->key);
            contents[path] = edited.content;
            WriteStep &step = planFor(path);
            step.kind = WriteStep::Kind::Write;
            step.bytes = edited.content;
        } else if (action.opt->kind == "smartGaps") {
            WriteStep &step = planFor(paths.hyprFile("smart-gaps.lua"));
            if (action.value.toBool(false)) {
                step.kind = WriteStep::Kind::Write;
                step.bytes = kSmartGapsContent;
            } else {
                step.kind = WriteStep::Kind::Unlink;
                step.bytes.clear();
            }
        } else if (action.opt->kind == "animPreset") {
            WriteStep &step = planFor(paths.hyprFile("animations.lua"));
            step.kind = WriteStep::Kind::Link;
            step.linkTarget = action.presetSource;
            step.bytes.clear();
        }
    }

    std::vector<WriteStep> steps;
    for (auto &[path, step] : plan) {
        if (step.kind == WriteStep::Kind::Write) {
            bool exists = false;
            const std::string onDisk = fs::readFile(path, &exists);
            if ((exists && onDisk == step.bytes) || (!exists && step.bytes.empty()))
                continue;
        }
        steps.push_back(step);
    }
    if (!steps.empty() && !executeWrites(std::move(steps)))
        return store_.fail("io", "hypr file write failed");
    VB_HOOK_POINT("after-data");

    trackPendingObservation(desired_, newDesired);
    desired_ = newDesired;
    hashes_ = freshHashes();
    fault_.clear();
    json::Value result = json::Value::object();
    result.set("values", desired_);
    result.set("desired", desired_);
    result.set("changed", std::move(changed));
    const bool animationsAfter = newDesired["hypr.animations.enabled"].toBool(true);
    Reply reply = store_.finishCommitLocked("hypr", std::move(result));
    if (reply.ok && animationsTouched && animationsAfter != animationsBefore && !store_.isShadow())
        motion::syncDesktopMotion(paths, animationsAfter);
    return reply;
}

Reply HyprDomain::observeLocked(const json::Value &body)
{
    store_.reconcileLocked();
    seed();
    // No `values` in the body: fetch the compositor state ourselves
    // over its IPC socket (the shell's old hyprctl batch readback,
    // moved in-house). `skip` names keys whose reload has not landed
    // yet; they stay unobserved this round. Manual reports keep the
    // historical shape {instance, forRevision, values}.
    const bool selfFetch = !body.contains("values");
    std::string instance;
    uint64_t forRevision = store_.revision();
    json::Value filtered = json::Value::object();
    if (selfFetch) {
        if (store_.isShadow())
            return store_.fail("unavailable", "shadow mode does not observe the compositor");
        if (!ensureOptions())
            return store_.fail("fault", "hypr schema unavailable");
        instance = body["instance"].toString();
        if (body.contains("forRevision"))
            forRevision = body["forRevision"].toUint64();
        std::set<std::string> skip;
        if (const json::Value *skipList = body.find("skip"); skipList != nullptr && skipList->isArray()) {
            for (const json::Value &entry : skipList->items()) {
                if (entry.isString())
                    skip.insert(entry.toString());
            }
        }
        std::vector<const Option *> targets;
        std::vector<std::string> ctls;
        for (const Option &opt : options_) {
            if (opt.kind == "option" && !opt.ctl.empty() && !skip.contains(opt.key)) {
                targets.push_back(&opt);
                ctls.push_back(opt.ctl);
            }
        }
        if (!ctls.empty()) {
            std::vector<json::Value> replies;
            std::string fetchedInstance;
            std::string ipcError;
            if (!hypr_ipc::getOptions(ctls, &replies, &fetchedInstance, &ipcError))
                return store_.fail("unavailable", ipcError);
            if (instance.empty())
                instance = fetchedInstance;
            for (std::size_t i = 0; i < targets.size() && i < replies.size(); i++) {
                const Option &opt = *targets[i];
                const json::Value &reply = replies[i];
                if (!reply.isObject())
                    continue;
                json::Value converted;
                bool have = false;
                const auto cssFirst = [&reply]() -> double {
                    const std::string css = reply["css"].toString();
                    const std::size_t space = css.find(' ');
                    return std::strtod(css.substr(0, space).c_str(), nullptr);
                };
                if (opt.type == "bool" && reply["bool"].isBool()) {
                    converted = json::Value(reply["bool"].toBool());
                    have = true;
                } else if (opt.type == "int") {
                    if (reply["int"].isNumber()) {
                        converted = json::Value(static_cast<int64_t>(reply["int"].toNumber()));
                        have = true;
                    } else if (reply["css"].isString()) {
                        converted = json::Value(static_cast<int64_t>(std::llround(cssFirst())));
                        have = true;
                    }
                } else if (opt.type == "float") {
                    if (reply["float"].isNumber()) {
                        converted = json::Value(reply["float"].toNumber());
                        have = true;
                    } else if (reply["css"].isString()) {
                        converted = json::Value(cssFirst());
                        have = true;
                    }
                } else if (opt.type == "string" && reply["str"].isString()) {
                    converted = json::Value(reply["str"].toString());
                    have = true;
                }
                if (!have)
                    continue;
                settingslib::Option shim;
                shim.key = opt.key;
                shim.type = opt.type;
                shim.hasMin = opt.hasMin;
                shim.hasMax = opt.hasMax;
                shim.min = opt.min;
                shim.max = opt.max;
                shim.values = opt.values;
                shim.pattern = opt.pattern;
                const settingslib::ValidateResult check = settingslib::validateValue(shim, converted);
                if (check.ok)
                    filtered.set(opt.key, check.value);
            }
        }
    } else {
        instance = body["instance"].toString();
        if (instance.empty() || !body.contains("forRevision") || !body["values"].isObject())
            return store_.fail("invalid", "observe needs instance, forRevision and values");
        forRevision = body["forRevision"].toUint64();
    }
    const bool instanceChanged = instance_ != instance;
    if (instanceChanged) {
        // A new compositor instance resets the observed shadow first.
        instance_ = instance;
        observed_ = json::Value::object();
        observedRevision_ = 0;
    }
    if (forRevision != store_.revision()) {
        if (instanceChanged)
            store_.publishLocked(false);
        Reply reply = store_.fail("conflict", "stale observation");
        reply.result.set("instance", instance_);
        reply.result.set("observedRevision", observedRevision_);
        reply.propertiesChanged = instanceChanged;
        return reply;
    }
    if (!selfFetch) {
    // Catalog keys verbatim, ctl spellings mapped back to keys; other
    // keys are dropped (the shadow only describes managed options).
    const json::Value &values = body["values"];
    if (ensureOptions()) {
        std::map<std::string, std::string> byCtl;
        for (const Option &opt : options_) {
            if (!opt.ctl.empty())
                byCtl[opt.ctl] = opt.key;
        }
        for (const auto &[key, value] : values.members()) {
            if (option(key) != nullptr)
                filtered.set(key, value);
            else if (const auto it = byCtl.find(key); it != byCtl.end())
                filtered.set(it->second, value);
        }
    } else {
        filtered = values;
    }
    }
    observed_ = std::move(filtered);
    observedRevision_ = store_.revision();
    pendingObservation_.clear();
    if (!store_.publishLocked(false))
        return store_.fail("io", "publication write failed");
    json::Value result = json::Value::object();
    result.set("instance", instance_);
    result.set("observedRevision", observedRevision_);
    result.set("observed", observed_);
    Reply reply = store_.ok(std::move(result));
    reply.propertiesChanged = true;
    return reply;
}

Reply HyprDomain::reloadLocked()
{
    if (store_.isShadow())
        return store_.fail("unavailable", "shadow mode does not reload the compositor");
    std::string ipcError;
    if (!hypr_ipc::reload(&ipcError))
        return store_.fail("unavailable", ipcError);
    json::Value result = json::Value::object();
    result.set("reloaded", true);
    return store_.ok(std::move(result));
}

namespace {

std::vector<std::string> pathFromBody(const json::Value &body)
{
    std::vector<std::string> path;
    if (const json::Value *value = body.find("path"); value != nullptr && value->isArray()) {
        for (const json::Value &seg : value->items())
            path.push_back(seg.toString());
    }
    return path;
}

// In-place rewrite (never temp+rename): the file may be a symlink
// into the managed set, and replacing the link with a regular file
// would silently break that contract -- the same reason the old
// Node editor wrote in place.
bool writeFileInPlace(const std::string &file, const std::string &content, std::string *error)
{
    // Node fs error shape ("ENOENT: no such file or directory, open
    // '<path>'"): the vb-hypr-config contract forwards this text.
    const auto describe = [&file, error](int err) {
        const char *code = "EIO";
        switch (err) {
        case ENOENT: code = "ENOENT"; break;
        case EISDIR: code = "EISDIR"; break;
        case EACCES: code = "EACCES"; break;
        case EPERM: code = "EPERM"; break;
        case ENOTDIR: code = "ENOTDIR"; break;
        case EROFS: code = "EROFS"; break;
        default: break;
        }
        std::string message = err == EISDIR ? "illegal operation on a directory" : std::strerror(err);
        if (!message.empty() && message[0] >= 'A' && message[0] <= 'Z')
            message[0] = static_cast<char>(message[0] - 'A' + 'a');
        *error = std::string(code) + ": " + message + ", open '" + file + "'";
    };
    const int fd = ::open(file.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) {
        describe(errno);
        return false;
    }
    std::size_t sent = 0;
    while (sent < content.size()) {
        const ssize_t n = ::write(fd, content.data() + sent, content.size() - sent);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            describe(errno);
            ::close(fd);
            return false;
        }
        sent += static_cast<std::size_t>(n);
    }
    ::close(fd);
    return true;
}

} // namespace

Reply HyprDomain::fileGetLocked(const json::Value &body)
{
    const std::string file = body["file"].toString();
    const json::Value opts = body["opts"].isObject() ? body["opts"] : json::Value::object();
    const hypreditor::Result res = hypreditor::getContent(fs::readFile(file), pathFromBody(body), opts);
    if (!res.ok)
        return store_.fail("invalid", res.error.empty() ? "get failed" : res.error);
    json::Value result = json::Value::object();
    switch (res.kind) {
    case hypreditor::Result::Kind::Bool: result.set("value", json::Value(res.boolean)); break;
    case hypreditor::Result::Kind::Number: result.set("value", json::Value(res.number)); break;
    case hypreditor::Result::Kind::String: result.set("value", json::Value(res.str)); break;
    case hypreditor::Result::Kind::None: result.set("value", json::Value()); break;
    }
    return store_.ok(std::move(result));
}

Reply HyprDomain::fileSetLocked(const json::Value &body)
{
    const std::string file = body["file"].toString();
    const json::Value opts = body["opts"].isObject() ? body["opts"] : json::Value::object();
    const hypreditor::Result res =
        hypreditor::editContent(fs::readFile(file), pathFromBody(body), body["value"], opts);
    if (!res.ok)
        return store_.fail("invalid", res.error.empty() ? "edit failed" : res.error);
    std::string writeError;
    if (!writeFileInPlace(file, res.content, &writeError))
        return store_.fail("io", writeError);
    json::Value result = json::Value::object();
    result.set("path", file);
    return store_.ok(std::move(result));
}

Reply HyprDomain::getLocked(const std::string &key)
{
    store_.reconcileLocked();
    seed();
    if (!ensureOptions())
        return store_.fail("fault", "hypr schema unavailable");
    std::map<std::string, std::string> contents;
    for (const std::string &file : managedFiles())
        contents[file] = fs::readFile(file);
    json::Value newDesired = resolveDesired(contents);
    trackPendingObservation(desired_, newDesired);
    desired_ = std::move(newDesired);
    hashes_ = freshHashes();
    fault_.clear();
    store_.publishLocked(false);
    if (key.empty()) {
        json::Value result = json::Value::object();
        result.set("desired", desired_);
        result.set("observed", observed_);
        result.set("observedRevision", observedRevision_);
        result.set("instance", instance_);
        return store_.ok(std::move(result));
    }
    const Option *opt = resolveOption(key);
    if (opt == nullptr)
        return invalidReply("unknown option", key);
    json::Value result = json::Value::object();
    result.set("key", opt->key);
    result.set("value", desired_[opt->key]);
    if (const json::Value *seen = observed_.find(opt->key))
        result.set("observed", *seen);
    return store_.ok(std::move(result));
}

void HyprDomain::registerVerbs(VerbTable &table)
{
    table.add("hypr", "get", [this](const json::Value &body) { return getLocked(body["key"].toString()); });
    table.add("hypr", "set", [this](const json::Value &body) {
        const json::Value *ops = body.find("ops");
        if (ops == nullptr && !body.contains("op"))
            return store_.fail("invalid", "hypr set needs ops");
        return transactLocked(body["expectedRevision"].toUint64(), ops != nullptr ? *ops : body);
    });
    table.add("hypr", "observe", [this](const json::Value &body) { return observeLocked(body); });
    table.add("hypr", "reload", [this](const json::Value &) { return reloadLocked(); });
    table.add("hypr", "file.get", [this](const json::Value &body) { return fileGetLocked(body); });
    table.add("hypr", "file.set", [this](const json::Value &body) { return fileSetLocked(body); });
    table.add("hypr", "preset", [this](const json::Value &body) {
        std::string name = body["value"].toString();
        if (name.empty())
            name = body["name"].toString();
        if (name.empty())
            name = body["preset"].toString();
        json::Value op = json::Value::object();
        op.set("op", "set");
        op.set("key", "hypr.animations.preset");
        op.set("value", name);
        return transactLocked(body["expectedRevision"].toUint64(), json::Value::array({op}));
    });
    table.add("hypr", "smartgaps", [this](const json::Value &body) {
        const bool on = body.contains("on") ? body["on"].toBool(false) : body["value"].toBool(false);
        json::Value op = json::Value::object();
        op.set("op", "set");
        op.set("key", "hypr.general.smart_gaps");
        op.set("value", on);
        return transactLocked(body["expectedRevision"].toUint64(), json::Value::array({op}));
    });
}

void HyprDomain::registerTransacts(TransactTable &table)
{
    table["hypr"] = [this](uint64_t expected, const json::Value &ops) {
        if (ops.isObject() && ops["op"].toString() == "observe")
            return observeLocked(ops);
        return transactLocked(expected, ops);
    };
    table["hypr.observe"] = [this](uint64_t, const json::Value &ops) {
        if (!ops.isObject())
            return invalidReply("observe body must be a JSON object");
        return observeLocked(ops);
    };
}

json::Value HyprDomain::presetNames() const
{
    std::set<std::string> names;
    for (const std::string &dir : {store_.paths().defaultAnimationsDir, store_.paths().userAnimationsDir}) {
        for (const std::string &entry : fs::list(dir, fs::Files)) {
            if (entry.ends_with(".lua") && entry.size() > 4)
                names.insert(entry.substr(0, entry.size() - 4));
        }
    }
    json::Value out = json::Value::array();
    for (const std::string &name : names)
        out.push(json::Value(name));
    return out;
}

std::vector<WatchSpec> HyprDomain::watches() const
{
    WatchSpec spec;
    spec.dir = store_.paths().hyprDir;
    for (const char *name : kManaged)
        spec.names.emplace_back(name);
    // Preset shelves: any entry change republishes the preset
    // inventory (adopt bumps when the bare-name set moved).
    WatchSpec presets;
    presets.dir = store_.paths().defaultAnimationsDir;
    presets.debounceMs = 250;
    WatchSpec userPresets;
    userPresets.dir = store_.paths().userAnimationsDir;
    userPresets.debounceMs = 250;
    return {spec, presets, userPresets};
}

void HyprDomain::adopt(AdoptOutcome &outcome)
{
    // An empty cache was never seeded: the fresh resolve seeds it
    // without a bump.
    const json::Value before = desired_;
    // Compare against the inventory last published, not against a
    // second listing taken now: both listings would already show the
    // change, so a shelf edit alone never bumped the revision.
    const json::Value presetsBefore = publishedPresets_;
    const bool hadPublishedPresets = havePublishedPresets_;
    const Reply fresh = getLocked(std::string());
    const json::Value presetsNow = presetNames();
    const bool presetsChanged = hadPublishedPresets && !json::equal(presetsNow, presetsBefore);
    publishedPresets_ = presetsNow;
    havePublishedPresets_ = true;
    if (fresh.ok && !before.empty() && (!json::equal(desired_, before) || presetsChanged)) {
        store_.bumpRevisionLocked();
        if (store_.publishLocked(false))
            outcome.committedDomains.push_back("hypr");
    }
    if (fresh.ok && !store_.isShadow() && !before.empty()
        && !json::equal(before["hypr.animations.enabled"], desired_["hypr.animations.enabled"]))
        motion::syncDesktopMotion(store_.paths(), desired_["hypr.animations.enabled"].toBool(true));
}

} // namespace vb
