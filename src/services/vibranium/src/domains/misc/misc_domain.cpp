#include "domains/misc/misc_domain.h"

#include "core/fs.h"
#include "core/hooks.h"
#include "core/text.h"
#include "domains/settings/settings_domain.h"
#include "domains/settings/settingslib.h"
#include "store/publication.h"
#include "store/store.h"

#include <algorithm>

namespace vb {
namespace {

bool isFontObserve(const std::string &op)
{
    return op == "fontObserve" || op == "font-observe";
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

std::string stripOneQuotePair(std::string value)
{
    value = text::trimmed(value);
    if (!value.empty() && (value.front() == '\'' || value.front() == '"'))
        value.erase(0, 1);
    if (!value.empty() && (value.back() == '\'' || value.back() == '"'))
        value.pop_back();
    return text::trimmed(value);
}

int cursorSizeOf(const json::Value &value, int fallback)
{
    if (value.isNumber())
        return static_cast<int>(value.number());
    int parsed = 0;
    if (text::parseIntPrefix(value.toString(), &parsed))
        return parsed;
    return fallback;
}

} // namespace

MiscDomain::MiscDomain(Store &store)
    : Domain(store)
{
}

void MiscDomain::seed()
{
    if (seeded_)
        return;
    seeded_ = true;
    json::Value body;
    if (!readManifestPub(store_.paths(), "misc.pub.json", &body))
        return;
    const std::string &rank0 = body["font"]["gsettings"].toString();
    if (!rank0.empty())
        fontRank0_ = rank0;
    // Carry the last scan forward without marking it scanned.
    themes_.clear();
    for (const json::Value &entry : body["cursorPairs"].items()) {
        cursor::ThemeInfo info;
        info.folder = entry["folder"].toString();
        info.display = entry["display"].toString();
        for (const json::Value &size : entry["sizes"].items())
            info.sizes.push_back(size.toInt());
        if (!info.folder.empty())
            themes_.push_back(std::move(info));
    }
    faces_.clear();
    for (const json::Value &entry : body["fonts"].items()) {
        if (entry.isObject()) {
            const std::string family = text::trimmed(entry["family"].toString());
            if (family.empty())
                continue;
            std::string style = text::trimmed(entry["style"].toString());
            if (style.empty())
                style = "Regular";
            const int spacing = entry.contains("spacing") ? entry["spacing"].toInt(-1) : -1;
            faces_.push_back(fonts::Face{family, style, spacing});
        } else if (entry.isString()) {
            // Bare family strings: spacing unknown keeps the picker's
            // monospace filter open.
            const std::string family = text::trimmed(entry.str());
            if (!family.empty())
                faces_.push_back(fonts::Face{family, "Regular", -1});
        }
    }
    // A non-empty carried face list counts as scanned (fontconfig is
    // the expensive scan); an empty one rescans instead of staying
    // empty forever.
    fontsScanned_ = !faces_.empty();
}

void MiscDomain::ensureCursorScanned()
{
    if (cursorScanned_)
        return;
    themes_ = cursor::discover(cursor::defaultSearchDirs());
    cursorScanned_ = true;
}

void MiscDomain::ensureFontsScanned()
{
    if (fontsScanned_)
        return;
    faces_ = fonts::scan();
    fontsScanned_ = true;
}

json::Value MiscDomain::durableCursor() const
{
    bool ok = false;
    const json::Value doc = readJsonObject(store_.paths().settingsFile, &ok);
    if (!ok)
        return json::Value::object();
    const json::Value &raw = doc["misc"]["cursor"];
    const std::string theme = text::trimmed(raw["theme"].toString());
    if (theme.empty())
        return json::Value::object();
    const int size = cursorSizeOf(raw["size"], 0);
    if (size <= 0)
        return json::Value::object();
    json::Value out = json::Value::object();
    out.set("theme", theme);
    out.set("size", size);
    return out;
}

json::Value MiscDomain::effectiveCursorLocked()
{
    json::Value durable = durableCursor();
    if (!durable.empty()) {
        durable.set("source", "durable");
        return durable;
    }
    std::string theme;
    int size = 0;
    bool haveSize = false;
    for (const std::string *ini : {&store_.paths().gtk3SettingsIni, &store_.paths().gtk4SettingsIni}) {
        const auto parsed = cursor::parseGtkIni(fs::readFile(*ini));
        if (theme.empty())
            theme = cursor::gtkThemeOf(parsed);
        int value = 0;
        if (!haveSize && cursor::gtkSizeOf(parsed, &value) && value > 0) {
            size = value;
            haveSize = true;
        }
    }
    json::Value out = json::Value::object();
    out.set("theme", theme.empty() ? std::string("Adwaita") : theme);
    out.set("size", haveSize ? size : 24);
    out.set("source", theme.empty() && !haveSize ? "fallback" : "gtk");
    return out;
}

json::Value MiscDomain::effectiveFontLocked()
{
    seed();
    const std::string rank0 = stripOneQuotePair(fontRank0_);
    std::string raw = "Sans 11";
    int rank = 99;
    std::string source = "default";
    if (!rank0.empty()) {
        raw = rank0;
        rank = 0;
        source = "gsettings";
    } else {
        const std::string gtk4 = text::trimmed(fonts::gtkFontName(fs::readFile(store_.paths().gtk4SettingsIni)));
        const std::string gtk3 = text::trimmed(fonts::gtkFontName(fs::readFile(store_.paths().gtk3SettingsIni)));
        if (!gtk4.empty()) {
            raw = gtk4;
            rank = 1;
            source = "gtk-4.0";
        } else if (!gtk3.empty()) {
            raw = gtk3;
            rank = 2;
            source = "gtk-3.0";
        }
    }
    std::string family;
    int pointSize = 11;
    fonts::parseFontString(raw, &family, &pointSize);
    json::Value font = json::Value::object();
    font.set("raw", raw);
    font.set("family", family);
    font.set("pointSize", pointSize);
    font.set("rank", rank);
    font.set("source", source);
    font.set("gsettings", rank0);
    return font;
}

void MiscDomain::ensureCursorImported()
{
    if (importDone_)
        return;
    importDone_ = true;
    if (!durableCursor().empty())
        return;
    json::Value candidate;
    const auto fromObject = [&candidate](const json::Value &obj) {
        const std::string theme = text::trimmed(obj["theme"].toString());
        if (theme.empty())
            return false;
        int size = 24;
        if (obj["size"].isNumber()) {
            size = static_cast<int>(obj["size"].number());
        } else {
            int parsed = 0;
            if (text::parseIntPrefix(obj["size"].toString(), &parsed) && parsed > 0)
                size = parsed;
        }
        candidate = json::Value::object();
        candidate.set("theme", theme);
        candidate.set("size", size);
        return true;
    };
    const Paths &paths = store_.paths();
    // 1. shell.jsonc: plain JSON under a .jsonc name; whole-line //
    //    comments in hand-edited files are tolerated.
    if (const std::string shellText = fs::readFile(paths.shellStateFile); !shellText.empty()) {
        std::vector<std::string> kept;
        for (const std::string &line : text::split(shellText, '\n')) {
            if (!text::trimmed(line).starts_with("//"))
                kept.push_back(line);
        }
        json::Value doc;
        if (json::parse(text::join(kept, "\n"), &doc) && doc.isObject())
            fromObject(doc["cursor"]);
    }
    // 2. The state-dir cursor-theme.json.
    if (candidate.isNull()) {
        bool ok = false;
        const json::Value doc = readJsonObject(paths.cursorThemeStateFile, &ok);
        if (ok)
            fromObject(doc);
    }
    // 3. A theme named in either GTK ini.
    if (candidate.isNull()) {
        std::string theme;
        int size = 24;
        bool haveSize = false;
        for (const std::string *ini : {&paths.gtk3SettingsIni, &paths.gtk4SettingsIni}) {
            const auto parsed = cursor::parseGtkIni(fs::readFile(*ini));
            if (theme.empty())
                theme = cursor::gtkThemeOf(parsed);
            int value = 0;
            if (!haveSize && cursor::gtkSizeOf(parsed, &value) && value > 0) {
                size = value;
                haveSize = true;
            }
        }
        if (!theme.empty()) {
            candidate = json::Value::object();
            candidate.set("theme", theme);
            candidate.set("size", size);
        }
    }
    if (candidate.isNull())
        return;
    // The import writes the durable pair only; its sources stay.
    store_.settings().writeTopRawLocked("misc", "cursor", candidate);
}

json::Value MiscDomain::pairsJson() const
{
    json::Value pairs = json::Value::array();
    for (const cursor::ThemeInfo &info : themes_) {
        json::Value sizes = json::Value::array();
        for (const int size : info.sizes)
            sizes.push(size);
        json::Value pair = json::Value::object();
        pair.set("folder", info.folder);
        pair.set("display", info.display);
        pair.set("sizes", std::move(sizes));
        pairs.push(std::move(pair));
    }
    return pairs;
}

json::Value MiscDomain::facesJson() const
{
    json::Value out = json::Value::array();
    for (const fonts::Face &face : faces_) {
        json::Value entry = json::Value::object();
        entry.set("family", face.family);
        entry.set("style", face.style);
        entry.set("spacing", face.spacing);
        out.push(std::move(entry));
    }
    return out;
}

json::Value MiscDomain::body()
{
    seed();
    ensureCursorScanned();
    ensureFontsScanned();
    json::Value out = store_.stampedBody();
    out.set("cursor", effectiveCursorLocked());
    out.set("cursorPairs", pairsJson());
    out.set("fonts", facesJson());
    out.set("font", effectiveFontLocked());
    out.set("fault", fault_);
    return out;
}

Reply MiscDomain::transactLocked(uint64_t expectedRevision, const json::Value &opsValue)
{
    store_.reconcileLocked();
    seed();
    ensureCursorImported();
    bool opsOk = false;
    const json::Value ops = opsArray(opsValue, &opsOk);
    if (!opsOk || ops.empty())
        return store_.fail("invalid", "misc ops must be a non-empty array or object");
    bool hasCursorOp = false;
    bool allFont = true;
    for (const json::Value &entry : ops.items()) {
        const std::string &op = entry["op"].toString();
        if (op == "cursor" || entry["key"].toString().starts_with("misc.cursor"))
            hasCursorOp = true;
        if (!isFontObserve(op))
            allFont = false;
    }
    // A font-only batch carries no revision condition of its own.
    const Reply expected = store_.checkExpectedLocked(expectedRevision, ops.size());
    if (!expected.ok && (hasCursorOp || !allFont))
        return expected;

    json::Value working = effectiveCursorLocked();
    std::string theme = working["theme"].toString();
    int size = working["size"].toInt(24);
    bool cursorTouched = false;
    bool adjusted = false;
    bool fontTouched = false;
    for (const json::Value &op : ops.items()) {
        const std::string &opName = op["op"].toString();
        const std::string &key = op["key"].toString();
        if (isFontObserve(opName)) {
            const int rank = op["rank"].isNumber() ? static_cast<int>(op["rank"].number()) : 0;
            const std::string &value = op["value"].toString();
            if (rank != 0 || text::trimmed(value).empty())
                return store_.fail("invalid", "font observe needs rank 0 and a value");
            fontRank0_ = value;
            fontTouched = true;
            continue;
        }
        bool hasTheme = false;
        bool hasSize = false;
        std::string wantTheme;
        int wantSize = 0;
        const auto takeFrom = [&](const json::Value &source) {
            if (source.contains("theme")) {
                hasTheme = true;
                wantTheme = source["theme"].toString();
            }
            if (source.contains("size")) {
                hasSize = true;
                wantSize = source["size"].toInt(-1);
            }
        };
        if (opName == "cursor") {
            takeFrom(op);
        } else if (opName == "set" && key == "misc.cursor") {
            takeFrom(op["value"]);
        } else if (opName == "set" && key == "misc.cursorTheme") {
            hasTheme = true;
            wantTheme = op["value"].toString();
        } else if (opName == "set" && key == "misc.cursorSize") {
            hasSize = true;
            wantSize = op["value"].toInt(-1);
        } else {
            return store_.fail("invalid", "unknown misc op", key);
        }
        const std::string nextTheme = hasTheme ? text::trimmed(wantTheme) : theme;
        if (nextTheme.empty())
            return store_.fail("invalid", "cursor theme must not be empty", "misc.cursorTheme");
        ensureCursorScanned();
        const cursor::ThemeInfo *info = cursor::find(themes_, nextTheme);
        if (hasTheme && info == nullptr)
            return store_.fail("invalid", "unknown cursor theme", "misc.cursorTheme");
        int nextSize = 0;
        bool opAdjusted = false;
        if (info != nullptr && !info->sizes.empty()) {
            const auto offered = [&](int s) {
                return std::find(info->sizes.begin(), info->sizes.end(), s) != info->sizes.end();
            };
            if (hasSize) {
                if (!offered(wantSize))
                    return store_.fail("invalid", "cursor size not available for theme", "misc.cursorSize");
                nextSize = wantSize;
            } else if (offered(size)) {
                nextSize = size;
            } else {
                nextSize = cursor::nearestSize(info->sizes, size);
                opAdjusted = true;
            }
        } else {
            // Nothing discovered to check against: the pair cannot be
            // disproved.
            nextSize = hasSize ? wantSize : size;
        }
        if (nextSize <= 0)
            return store_.fail("invalid", "cursor size must be positive", "misc.cursorSize");
        theme = nextTheme;
        size = nextSize;
        adjusted = adjusted || opAdjusted;
        cursorTouched = true;
    }
    if (!cursorTouched) {
        // Font observations publish at the current revision, no bump.
        if (fontTouched && !store_.publishLocked(false))
            return store_.fail("io", "publication write failed");
        json::Value result = json::Value::object();
        result.set("font", effectiveFontLocked());
        Reply reply = store_.ok(std::move(result));
        reply.propertiesChanged = fontTouched;
        return reply;
    }
    json::Value durable = json::Value::object();
    durable.set("theme", theme);
    durable.set("size", size);
    const Reply written = store_.settings().writeTopRawLocked("misc", "cursor", durable);
    if (!written.ok)
        return written;
    VB_HOOK_POINT("after-data");
    json::Value cursorOut = durable;
    cursorOut.set("source", "durable");
    json::Value result = json::Value::object();
    result.set("cursor", std::move(cursorOut));
    result.set("adjusted", adjusted);
    result.set("font", effectiveFontLocked());
    Reply reply = store_.finishCommitLocked("misc", std::move(result));
    if (reply.ok)
        cursor::applySystem(theme, size);
    return reply;
}

Reply MiscDomain::cursorApplyLocked()
{
    store_.reconcileLocked();
    seed();
    ensureCursorImported();
    const json::Value current = effectiveCursorLocked();
    const bool applied = cursor::applySystem(current["theme"].toString(), current["size"].toInt(24));
    Reply reply = applied ? store_.ok() : store_.fail("io", "cursor apply failed");
    reply.result.set("cursor", current);
    reply.result.set("applied", applied);
    return reply;
}

Reply MiscDomain::cursorGetLocked(bool rescan)
{
    store_.reconcileLocked();
    seed();
    ensureCursorImported();
    if (rescan)
        cursorScanned_ = false;
    ensureCursorScanned();
    json::Value result = json::Value::object();
    result.set("cursor", effectiveCursorLocked());
    result.set("cursorPairs", pairsJson());
    return store_.ok(std::move(result));
}

Reply MiscDomain::fontGetLocked()
{
    store_.reconcileLocked();
    seed();
    const bool wasScanned = fontsScanned_;
    ensureFontsScanned();
    // A fresh scan lands in the publication at the current revision so
    // publication readers see the faces instead of an empty seed.
    if (!wasScanned)
        store_.publishLocked(false);
    json::Value result = json::Value::object();
    result.set("font", effectiveFontLocked());
    result.set("fonts", facesJson());
    Reply reply = store_.ok(std::move(result));
    reply.propertiesChanged = !wasScanned;
    return reply;
}

Reply MiscDomain::fontObserveLocked(const json::Value &body)
{
    json::Value op = json::Value::object();
    op.set("op", "fontObserve");
    op.set("value", body["value"]);
    if (body.contains("rank"))
        op.set("rank", body["rank"]);
    return transactLocked(0, json::Value::array({op}));
}

void MiscDomain::registerVerbs(VerbTable &table)
{
    table.add("misc", "cursor.get", [this](const json::Value &body) { return cursorGetLocked(body["rescan"].toBool()); });
    table.add("misc", "cursor.apply", [this](const json::Value &) { return cursorApplyLocked(); });
    table.add("misc", "cursor.set", [this](const json::Value &body) {
        json::Value op = json::Value::object();
        op.set("op", "cursor");
        if (body.contains("theme"))
            op.set("theme", body["theme"]);
        if (body.contains("size"))
            op.set("size", body["size"]);
        return transactLocked(body["expectedRevision"].toUint64(), json::Value::array({op}));
    });
    table.add("misc", "font.get", [this](const json::Value &) { return fontGetLocked(); });
    table.add("misc", "font.observe", [this](const json::Value &body) { return fontObserveLocked(body); });
    table.add("misc", "transact", [this](const json::Value &body) {
        const json::Value *ops = body.find("ops");
        if (ops == nullptr && !body.contains("op"))
            return store_.fail("invalid", "misc transact needs ops");
        return transactLocked(body["expectedRevision"].toUint64(), ops != nullptr ? *ops : body);
    });
}

void MiscDomain::registerTransacts(TransactTable &table)
{
    table["misc"] = [this](uint64_t expected, const json::Value &ops) { return transactLocked(expected, ops); };
}

std::vector<WatchSpec> MiscDomain::watches() const
{
    std::vector<WatchSpec> out;
    for (const std::string &dir : cursor::defaultSearchDirs())
        out.push_back(WatchSpec{dir, {}, 2000});
    return out;
}

void MiscDomain::adopt(AdoptOutcome &outcome)
{
    const auto serialize = [this] {
        std::string out;
        for (const cursor::ThemeInfo &info : themes_) {
            out += info.folder + "\n" + info.display;
            for (const int size : info.sizes)
                out += " " + std::to_string(size);
            out += "\n";
        }
        return out;
    };
    const std::string before = serialize();
    cursorScanned_ = false;
    ensureCursorScanned();
    if (serialize() == before)
        return;
    store_.bumpRevisionLocked();
    if (store_.publishLocked(false))
        outcome.committedDomains.push_back("misc");
}

} // namespace vb
