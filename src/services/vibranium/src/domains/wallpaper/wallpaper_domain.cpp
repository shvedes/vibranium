#include "domains/wallpaper/wallpaper_domain.h"

#include "core/fs.h"
#include "core/hooks.h"
#include "core/text.h"
#include "domains/theme/theme_domain.h"
#include "store/publication.h"
#include "store/store.h"

#include <algorithm>
#include <set>

namespace vb {
namespace {

bool contains(const std::vector<std::string> &list, const std::string &item)
{
    return std::find(list.begin(), list.end(), item) != list.end();
}

int indexOf(const std::vector<std::string> &list, const std::string &item)
{
    const auto it = std::find(list.begin(), list.end(), item);
    return it == list.end() ? -1 : static_cast<int>(it - list.begin());
}

// "<theme>/<base>": exactly one slash, neither side empty.
bool parseKey(const std::string &raw, std::string *theme, std::string *base)
{
    const std::string key = text::trimmed(raw);
    const std::size_t slash = key.find('/');
    if (slash == std::string::npos || slash == 0 || slash == key.size() - 1)
        return false;
    if (key.find('/', slash + 1) != std::string::npos)
        return false;
    *theme = key.substr(0, slash);
    *base = key.substr(slash + 1);
    return true;
}

std::vector<std::string> normalizeHidden(const json::Value &raw)
{
    std::vector<std::string> out;
    std::set<std::string> seen;
    for (const json::Value &entry : raw.items()) {
        std::string theme;
        std::string base;
        if (!parseKey(entry.toString(), &theme, &base))
            continue;
        const std::string key = text::trimmed(entry.toString());
        if (seen.insert(key).second)
            out.push_back(key);
    }
    std::sort(out.begin(), out.end());
    return out;
}

std::vector<std::string> imagesIn(const std::string &dir)
{
    std::vector<std::string> out;
    for (const std::string &name : fs::list(dir, fs::Files)) {
        if (imageExtOk(name))
            out.push_back(name);
    }
    return out;
}

bool plainName(const std::string &name)
{
    return !text::trimmed(name).empty() && !text::contains(name, '/') && !text::contains(name, '\\') && name != "."
        && name != "..";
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

bool imageExtOk(const std::string &name)
{
    static const std::set<std::string> exts{"png", "jpg", "jpeg", "jfif", "webp", "ppm", "pgm", "pbm",
                                            "pnm", "tiff", "tif", "bmp", "svg", "svgz", "jp2", "jpx",
                                            "j2k", "jpc", "tga", "ico", "icns", "wbmp"};
    const std::size_t dot = name.rfind('.');
    if (dot == std::string::npos || dot == name.size() - 1)
        return false;
    return exts.contains(text::toLower(name.substr(dot + 1)));
}

WallpaperDomain::WallpaperDomain(Store &store)
    : Domain(store)
{
}

void WallpaperDomain::seed()
{
    if (seeded_)
        return;
    seeded_ = true;
    json::Value body;
    if (!readManifestPub(store_.paths(), "wallpaper.pub.json", &body))
        return;
    theme_ = body["theme"].toString();
    current_ = body["current"].toString();
    inventory_.clear();
    for (const json::Value &entry : body["inventory"].items())
        inventory_.push_back(entry.toString());
    hidden_.clear();
    for (const json::Value &entry : body["hidden"].items())
        hidden_.push_back(entry.toString());
}

std::string WallpaperDomain::locate(const std::string &theme, const std::string &base) const
{
    const Paths &paths = store_.paths();
    const std::string genBase = paths.themeLinkPath + "/backgrounds/" + base;
    if (fs::isFile(genBase))
        return genBase;
    const std::string userBase = paths.userThemesRoot + "/" + theme + "/backgrounds/" + base;
    if (fs::isFile(userBase))
        return userBase;
    return std::string();
}

// The recorded pointer: generation images as the state-relative
// "theme/backgrounds/<base>", user images as absolute paths.
std::string WallpaperDomain::pointerFor(const std::string &theme, const std::string &base) const
{
    const Paths &paths = store_.paths();
    if (fs::isFile(paths.themeLinkPath + "/backgrounds/" + base))
        return "theme/backgrounds/" + base;
    return paths.userThemesRoot + "/" + theme + "/backgrounds/" + base;
}

std::vector<std::string> WallpaperDomain::inventoryFor(const std::string &theme) const
{
    std::vector<std::string> out;
    if (theme.empty())
        return out;
    std::set<std::string> bases;
    for (const std::string &base : imagesIn(store_.paths().themeLinkPath + "/backgrounds"))
        bases.insert(base);
    for (const std::string &base : imagesIn(store_.paths().userThemesRoot + "/" + theme + "/backgrounds"))
        bases.insert(base);
    for (const std::string &base : bases) {
        if (!contains(hidden_, theme + "/" + base))
            out.push_back(base);
    }
    return out;
}

bool WallpaperDomain::writeState()
{
    json::Value doc = json::Value::object();
    doc.set("data", data_);
    return fs::writeAtomic(store_.paths().wallpaperFile, json::dumpPretty(doc) + "\n");
}

bool WallpaperDomain::writeHidden()
{
    json::Value doc = json::Value::object();
    doc.set("hidden", json::Value::stringArray(hidden_));
    return fs::writeAtomic(store_.paths().hiddenWallpapersFile, json::dumpPretty(doc) + "\n");
}

void WallpaperDomain::loadLocked()
{
    seed();
    ThemeDomain &theme = store_.theme();
    theme.loadLocked();
    theme_ = theme.folder();
    fault_.clear();
    const Paths &paths = store_.paths();
    // Hidden set first: the inventory filter depends on it.
    {
        bool exists = false;
        const std::string bytes = fs::readFile(paths.hiddenWallpapersFile, &exists);
        if (exists && !text::trimmed(bytes).empty()) {
            json::Value doc;
            if (json::parse(bytes, &doc) && doc.isObject() && doc["hidden"].isArray())
                hidden_ = normalizeHidden(doc["hidden"]);
            else
                fault_ = "malformed";
        } else if (!exists) {
            hidden_.clear();
        }
    }
    // Pointer map: {"data": {...}}; a flat pre-wrapper map is adopted
    // wholesale and rewritten wrapped.
    {
        bool exists = false;
        const std::string bytes = fs::readFile(paths.wallpaperFile, &exists);
        if (!exists || text::trimmed(bytes).empty()) {
            data_ = json::Value::object();
        } else {
            json::Value doc;
            if (!json::parse(bytes, &doc) || !doc.isObject()) {
                fault_ = "malformed";
            } else {
                const bool wrapped = doc.contains("data");
                const json::Value &source = wrapped ? doc["data"] : doc;
                json::Value data = json::Value::object();
                for (const auto &[key, value] : source.members()) {
                    if (value.isString())
                        data.set(key, value);
                }
                data_ = std::move(data);
                if (!wrapped && !doc.empty())
                    writeState();
            }
        }
    }
    inventory_ = inventoryFor(theme_);
    current_.clear();
    const std::string &pointer = data_[theme_].toString();
    if (!pointer.empty()) {
        std::string resolved;
        if (pointer.front() == '/') {
            resolved = pointer;
        } else {
            const std::string joined = fs::cleanPath(paths.stateDir + "/" + pointer);
            if (fs::hasPathPrefix(joined, paths.stateDir))
                resolved = joined;
        }
        if (!resolved.empty() && fs::isFile(resolved))
            current_ = resolved;
    }
}

json::Value WallpaperDomain::stateJson() const
{
    json::Value out = json::Value::object();
    out.set("theme", theme_);
    out.set("current", current_);
    out.set("inventory", json::Value::stringArray(inventory_));
    out.set("hidden", json::Value::stringArray(hidden_));
    out.set("fault", fault_);
    return out;
}

json::Value WallpaperDomain::body()
{
    seed();
    json::Value out = store_.stampedBody();
    for (auto &[key, value] : stateJson().members())
        out.set(key, value);
    return out;
}

bool WallpaperDomain::autoPick()
{
    if (theme_.empty() || inventory_.empty())
        return false;
    const std::string base = fs::fileName(data_[theme_].toString());
    if (!base.empty() && contains(inventory_, base))
        return false;
    const std::string &first = inventory_.front();
    data_.set(theme_, pointerFor(theme_, first));
    current_ = locate(theme_, first);
    return true;
}

void WallpaperDomain::autoPickForThemeLocked()
{
    loadLocked();
    if (autoPick())
        writeState();
}

Reply WallpaperDomain::getLocked(bool reconcile)
{
    store_.reconcileLocked();
    loadLocked();
    if (reconcile && fault_ != "malformed" && autoPick()) {
        if (!writeState())
            return store_.fail("io", "wallpaper state write failed");
        VB_HOOK_POINT("after-data");
        return store_.finishCommitLocked("wallpaper", stateJson());
    }
    return store_.ok(stateJson());
}

Reply WallpaperDomain::purgeThemeLocked(const std::string &theme)
{
    store_.reconcileLocked();
    loadLocked();
    if (!plainName(theme))
        return store_.fail("invalid", "purge-theme needs a plain theme name");
    if (fault_ == "malformed")
        return store_.fail("fault", "wallpaper state is malformed");
    int removed = 0;
    const bool pointerRemoved = data_.remove(theme);
    if (pointerRemoved)
        removed += 1;
    const std::string prefix = theme + "/";
    std::vector<std::string> keptHidden;
    for (const std::string &key : hidden_) {
        if (key.starts_with(prefix))
            removed += 1;
        else
            keptHidden.push_back(key);
    }
    const bool hiddenChanged = keptHidden.size() != hidden_.size();
    hidden_ = std::move(keptHidden);
    if (pointerRemoved && !writeState())
        return store_.fail("io", "wallpaper state write failed");
    if (hiddenChanged && !writeHidden())
        return store_.fail("io", "hidden wallpapers write failed");
    VB_HOOK_POINT("after-data");
    if (pointerRemoved && theme == theme_)
        current_.clear();
    inventory_ = inventoryFor(theme_);
    json::Value result = json::Value::object();
    result.set("theme", theme);
    result.set("removed", removed);
    result.set("current", current_);
    result.set("inventory", json::Value::stringArray(inventory_));
    result.set("hidden", json::Value::stringArray(hidden_));
    result.set("fault", fault_);
    return store_.finishCommitLocked("wallpaper", std::move(result));
}

Reply WallpaperDomain::transactLocked(uint64_t expectedRevision, const json::Value &opsValue)
{
    store_.reconcileLocked();
    loadLocked();
    if (fault_ == "malformed")
        return store_.fail("fault", "wallpaper state is malformed");
    bool opsOk = false;
    const json::Value ops = opsArray(opsValue, &opsOk);
    if (!opsOk || ops.empty())
        return store_.fail("invalid", "wallpaper ops must be a non-empty array or object");
    const Reply expected = store_.checkExpectedLocked(expectedRevision, ops.size());
    if (!expected.ok)
        return expected;
    if (theme_.empty()) {
        for (const json::Value &entry : ops.items()) {
            const std::string &op = entry["op"].toString();
            if (op == "step" || op == "set" || op == "import")
                return store_.fail("invalid", "no active theme");
        }
    }
    const Paths &paths = store_.paths();
    const json::Value dataBefore = data_;
    const std::vector<std::string> hiddenBefore = hidden_;

    const auto currentBase = [this] {
        return fs::fileName(!current_.empty() ? current_ : data_[theme_].toString());
    };
    const auto setPointer = [this](const std::string &theme, const std::string &base) {
        data_.set(theme, pointerFor(theme, base));
        if (theme == theme_)
            current_ = locate(theme, base);
    };
    const auto advanceAfterRemoval = [&](const std::string &removedBase, const std::vector<std::string> &before) {
        if (theme_.empty())
            return;
        inventory_ = inventoryFor(theme_);
        if (inventory_.empty()) {
            data_.remove(theme_);
            current_.clear();
            return;
        }
        int idx = indexOf(before, removedBase);
        if (idx < 0)
            idx = 0;
        setPointer(theme_, inventory_[static_cast<std::size_t>(idx) % inventory_.size()]);
    };
    const auto insideDir = [](const std::string &absPath, const std::string &dir) {
        std::string canonPath = fs::canonical(absPath);
        std::string canonDir = fs::canonical(dir);
        if (canonPath.empty())
            canonPath = fs::cleanPath(absPath);
        if (canonDir.empty())
            canonDir = fs::cleanPath(dir);
        return fs::hasPathPrefix(canonPath, canonDir);
    };
    const auto hideKey = [this](const std::string &canonical) {
        if (!contains(hidden_, canonical)) {
            hidden_.push_back(canonical);
            std::sort(hidden_.begin(), hidden_.end());
        }
    };

    for (const json::Value &op : ops.items()) {
        const std::string &opName = op["op"].toString();
        if (opName == "get")
            continue;
        if (opName == "step") {
            const int delta = op["delta"].toInt(0);
            if (delta != 1 && delta != -1)
                return store_.fail("invalid", "step needs delta +1 or -1");
            inventory_ = inventoryFor(theme_);
            if (!inventory_.empty()) {
                int idx = indexOf(inventory_, currentBase());
                if (idx < 0)
                    idx = 0;
                const int count = static_cast<int>(inventory_.size());
                const int next = delta > 0 ? (idx + 1) % count : (idx - 1 + count) % count;
                setPointer(theme_, inventory_[static_cast<std::size_t>(next)]);
            }
            continue;
        }
        if (opName == "set" || opName == "import") {
            const std::string &rawPath = op["path"].toString();
            if (text::trimmed(rawPath).empty())
                return store_.fail("invalid", "set needs a path");
            const std::string absPath = fs::absolute(rawPath);
            if (!fs::isFile(absPath) || !imageExtOk(fs::fileName(absPath)))
                return store_.fail("invalid", "path must exist and be an accepted image");
            std::string destBase = op["destBase"].toString();
            if (destBase.empty())
                destBase = op["base"].toString();
            if (!destBase.empty() && (!plainName(destBase) || !imageExtOk(destBase)))
                return store_.fail("invalid", "destBase must be a plain image basename");
            const std::string genDir = paths.themeLinkPath + "/backgrounds";
            const std::string userDir = paths.userThemesRoot + "/" + theme_ + "/backgrounds";
            std::string base;
            if (insideDir(absPath, genDir) || insideDir(absPath, userDir)) {
                base = fs::fileName(absPath);
            } else {
                // <fnv8>-<name> over the cleaned absolute source path, so
                // a repeated import of one path overwrites one file; an
                // explicit destBase (stable per-URL drops) wins.
                base = destBase.empty() ? text::fnvHash8(absPath) + "-" + fs::fileName(absPath) : destBase;
                fs::makePath(userDir);
                if (!fs::copyFileAtomic(absPath, userDir + "/" + base))
                    return store_.fail("io", "wallpaper import copy failed");
            }
            if (opName == "set")
                setPointer(theme_, base);
            continue;
        }
        if (opName == "hide" || opName == "restore" || opName == "remove") {
            std::string keyTheme;
            std::string keyBase;
            if (!parseKey(op["key"].toString(), &keyTheme, &keyBase))
                return store_.fail("invalid", opName + " needs a <theme>/<base> key");
            const std::string canonical = keyTheme + "/" + keyBase;
            if (opName == "restore") {
                std::erase(hidden_, canonical);
                continue;
            }
            const bool wasCurrent = keyTheme == theme_ && keyBase == currentBase();
            const std::vector<std::string> before = inventoryFor(theme_);
            const std::string userPath = paths.userThemesRoot + "/" + keyTheme + "/backgrounds/" + keyBase;
            if (opName == "remove" && fs::isFile(userPath)) {
                if (!fs::removeFile(userPath))
                    return store_.fail("io", "wallpaper remove failed");
                fs::fsyncDir(fs::parentDir(userPath));
            } else {
                // Built-in images cannot be deleted from a sealed
                // generation: remove hides them.
                hideKey(canonical);
            }
            if (wasCurrent)
                advanceAfterRemoval(keyBase, before);
            continue;
        }
        if (opName == "restoreAll" || opName == "restore-all") {
            hidden_.clear();
            continue;
        }
        return store_.fail("invalid", "unknown wallpaper op");
    }

    // Recompute the inventory and the current file from the pointer.
    inventory_ = inventoryFor(theme_);
    const std::string &pointer = data_[theme_].toString();
    current_.clear();
    if (!pointer.empty() && pointer.front() == '/') {
        if (fs::isFile(pointer))
            current_ = pointer;
    } else if (!pointer.empty()) {
        const std::string joined = fs::cleanPath(paths.stateDir + "/" + pointer);
        if (fs::isFile(joined))
            current_ = joined;
    }
    if (current_.empty() && !pointer.empty())
        current_ = locate(theme_, fs::fileName(pointer));

    if (!json::equal(data_, dataBefore) && !writeState())
        return store_.fail("io", "wallpaper state write failed");
    if (hidden_ != hiddenBefore && !writeHidden())
        return store_.fail("io", "hidden wallpapers write failed");
    VB_HOOK_POINT("after-data");
    return store_.finishCommitLocked("wallpaper", stateJson());
}

void WallpaperDomain::registerVerbs(VerbTable &table)
{
    table.add("wallpaper", "get", [this](const json::Value &body) { return getLocked(body["reconcile"].toBool()); });
    table.add("wallpaper", "purge-theme", [this](const json::Value &body) {
        std::string theme = body["theme"].toString();
        if (theme.empty())
            theme = body["name"].toString();
        if (theme.empty())
            theme = body["key"].toString();
        return purgeThemeLocked(theme);
    });
    table.add("wallpaper", "transact", [this](const json::Value &body) {
        const json::Value *ops = body.find("ops");
        if (ops == nullptr && !body.contains("op"))
            return store_.fail("invalid", "wallpaper transact needs ops");
        return transactLocked(body["expectedRevision"].toUint64(), ops != nullptr ? *ops : body);
    });
    // Single-op verbs: the verb names the op, body fields ride along.
    const auto single = [this](const std::string &opName, std::initializer_list<const char *> fields) {
        std::vector<std::string> keep(fields.begin(), fields.end());
        return [this, opName, keep](const json::Value &body) {
            json::Value op = json::Value::object();
            op.set("op", opName);
            for (const std::string &field : keep) {
                if (body.contains(field) || field == "delta" || field == "path" || field == "key")
                    op.set(field, body[field]);
            }
            return transactLocked(body["expectedRevision"].toUint64(), json::Value::array({op}));
        };
    };
    table.add("wallpaper", "step", single("step", {"delta"}));
    table.add("wallpaper", "set", single("set", {"path", "destBase", "base"}));
    table.add("wallpaper", "import", single("import", {"path", "destBase", "base"}));
    table.add("wallpaper", "hide", single("hide", {"key"}));
    table.add("wallpaper", "restore", single("restore", {"key"}));
    table.add("wallpaper", "restore-all", single("restoreAll", {}));
    table.add("wallpaper", "remove", single("remove", {"key"}));
}

void WallpaperDomain::registerTransacts(TransactTable &table)
{
    table["wallpaper"] = [this](uint64_t expected, const json::Value &ops) { return transactLocked(expected, ops); };
}

std::vector<WatchSpec> WallpaperDomain::watches() const
{
    const Paths &paths = store_.paths();
    return {WatchSpec{paths.stateDir,
                      {fs::fileName(paths.wallpaperFile), fs::fileName(paths.hiddenWallpapersFile),
                       fs::fileName(paths.themeLinkPath), fs::fileName(paths.themeNameFile)},
                      0}};
}

void WallpaperDomain::adopt(AdoptOutcome &outcome)
{
    const json::Value beforeData = data_;
    const std::vector<std::string> beforeHidden = hidden_;
    const std::string beforeCurrent = current_;
    const std::string beforeTheme = theme_;
    loadLocked();
    if (!json::equal(data_, beforeData) || hidden_ != beforeHidden || current_ != beforeCurrent
        || theme_ != beforeTheme) {
        store_.bumpRevisionLocked();
        if (store_.publishLocked(false))
            outcome.committedDomains.push_back("wallpaper");
    }
}

} // namespace vb
