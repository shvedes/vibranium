#include "domains/theme/theme_domain.h"

#include "core/env.h"
#include "core/fs.h"
#include "core/hooks.h"
#include "core/text.h"
#include "domains/theme/template.h"
#include "domains/wallpaper/wallpaper_domain.h"
#include "store/publication.h"
#include "store/store.h"

#include <cerrno>
#include <cstring>
#include <dirent.h>
#include <fcntl.h>
#include <set>
#include <sys/stat.h>
#include <unistd.h>

namespace vb {
namespace {

constexpr mode_t kSealedDir = 0555;
constexpr mode_t kSealedFile = 0444;
constexpr mode_t kWritableDir = 0775;
constexpr mode_t kWritableFile = 0644;

bool plainName(const std::string &name)
{
    return !name.empty() && !text::contains(name, '/') && !text::contains(name, '\\') && name != "." && name != "..";
}

bool copyPath(const std::string &src, const std::string &dest, bool hardlinkFiles);

bool copyTree(const std::string &srcDir, const std::string &destDir, bool hardlinkFiles)
{
    for (const std::string &name : fs::list(srcDir, fs::AllEntries | fs::Hidden)) {
        if (!copyPath(srcDir + "/" + name, destDir + "/" + name, hardlinkFiles))
            return false;
    }
    return true;
}

// cp -a for one entry: links recreated (absolute target), directories
// recursed with their mode, files copied (backgrounds hardlink first).
bool copyPath(const std::string &src, const std::string &dest, bool hardlinkFiles)
{
    if (fs::isSymlink(src)) {
        fs::removeAny(dest);
        fs::makePath(fs::parentDir(dest));
        return ::symlink(fs::symlinkTarget(src).c_str(), dest.c_str()) == 0;
    }
    if (fs::isDir(src)) {
        if (fs::existsOrLink(dest) && !fs::isDir(dest))
            fs::removeAny(dest);
        fs::makePath(dest);
        if (!copyTree(src, dest, hardlinkFiles))
            return false;
        fs::setMode(dest, fs::mode(src) & 0777);
        return true;
    }
    if (!fs::isFile(src))
        return false;
    fs::removeAny(dest);
    fs::makePath(fs::parentDir(dest));
    bool ok = hardlinkFiles && ::link(src.c_str(), dest.c_str()) == 0;
    if (!ok) {
        bool exists = false;
        const std::string bytes = fs::readFile(src, &exists);
        const int fd = ::open(dest.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        ok = exists && fd >= 0;
        if (fd >= 0) {
            ok = ok && ::write(fd, bytes.data(), bytes.size()) == static_cast<ssize_t>(bytes.size());
            ::close(fd);
        }
    }
    if (ok)
        fs::setMode(dest, fs::mode(src) & 0777);
    return ok;
}

bool copyLayer(const std::string &srcDir, const std::string &stageDir)
{
    for (const std::string &name : fs::list(srcDir, fs::AllEntries | fs::Hidden)) {
        if (name == "backgrounds")
            continue;
        if (!copyPath(srcDir + "/" + name, stageDir + "/" + name, false))
            return false;
    }
    const std::string srcBg = srcDir + "/backgrounds";
    if (fs::isDir(srcBg)) {
        const std::string destBg = stageDir + "/backgrounds";
        fs::makePath(destBg);
        if (!copyTree(srcBg, destBg, true))
            return false;
    }
    return true;
}

template <typename Fn>
void walk(const std::string &root, const Fn &visit)
{
    for (const std::string &name : fs::list(root, fs::AllEntries | fs::Hidden)) {
        const std::string path = root + "/" + name;
        if (fs::isSymlink(path))
            continue;
        if (fs::isDir(path)) {
            walk(path, visit);
            visit(path, true);
        } else if (fs::isFile(path)) {
            visit(path, false);
        }
    }
}

void sealTree(const std::string &root)
{
    walk(root, [](const std::string &path, bool dir) {
        fs::setMode(path, dir ? kSealedDir : kSealedFile);
        if (dir)
            fs::fsyncDir(path);
        else
            fs::fsyncFile(path);
    });
    fs::setMode(root, kSealedDir);
    fs::fsyncDir(root);
}

void makeWritable(const std::string &root)
{
    // Directories first so their entries can be listed and chmodded.
    fs::setMode(root, kWritableDir);
    for (const std::string &name : fs::list(root, fs::AllEntries | fs::Hidden)) {
        const std::string path = root + "/" + name;
        if (fs::isSymlink(path))
            continue;
        if (fs::isDir(path))
            makeWritable(path);
        else
            fs::setMode(path, kWritableFile);
    }
}

bool removeGeneration(const std::string &path)
{
    makeWritable(path);
    fs::removeTree(path);
    return !fs::existsOrLink(path);
}

// A generation is referenced while any other process executes from it,
// works inside it, holds a descriptor into it or maps a file from it.
bool generationReferenced(const std::string &genPath)
{
    const std::string canon = fs::canonical(genPath);
    const std::string root = canon.empty() ? fs::cleanPath(genPath) : canon;
    const std::string withSlash = root + "/";
    const auto matches = [&](const std::string &target) {
        return target == root || target.starts_with(withSlash);
    };
    const std::string self = std::to_string(::getpid());
    for (const std::string &pid : fs::list("/proc", fs::Dirs)) {
        if (pid == self || pid.empty() || pid.find_first_not_of("0123456789") != std::string::npos)
            continue;
        const std::string base = "/proc/" + pid;
        if (matches(fs::symlinkTarget(base + "/exe")) || matches(fs::symlinkTarget(base + "/cwd")))
            return true;
        if (DIR *dir = ::opendir((base + "/fd").c_str()); dir != nullptr) {
            bool hit = false;
            while (const dirent *entry = ::readdir(dir)) {
                if (entry->d_name[0] == '.')
                    continue;
                if (matches(fs::symlinkTarget(base + "/fd/" + entry->d_name))) {
                    hit = true;
                    break;
                }
            }
            ::closedir(dir);
            if (hit)
                return true;
        }
        const std::string maps = fs::readFile(base + "/maps");
        if (text::contains(maps, withSlash) || text::contains(maps, root + " "))
            return true;
    }
    return false;
}

struct ThemeInfo {
    bool hasInfo = false;
    std::string family;
    std::string variant;
    std::string light;
};

// theme.info FAMILY/VARIANT/LIGHT; any non-empty file suppresses the
// folder-name heuristics, as the ThemePicker scan does.
ThemeInfo parseThemeInfo(const std::string &themeDir)
{
    ThemeInfo out;
    const std::string content = fs::readFile(themeDir + "/theme.info");
    if (text::trimmed(content).empty())
        return out;
    out.hasInfo = true;
    for (const std::string &line : text::split(content, '\n')) {
        const std::size_t eq = line.find('=');
        if (eq == std::string::npos)
            continue;
        const std::string key = text::trimmed(std::string_view(line).substr(0, eq));
        const std::string value = text::trimmed(std::string_view(line).substr(eq + 1));
        if (key == "FAMILY")
            out.family = value;
        else if (key == "VARIANT")
            out.variant = value;
        else if (key == "LIGHT")
            out.light = value;
    }
    return out;
}

std::string lightFromInfo(const std::string &themeDir)
{
    for (const std::string &line : text::split(fs::readFile(themeDir + "/theme.info"), '\n')) {
        const std::size_t eq = line.find('=');
        if (eq != std::string::npos && eq > 0 && text::trimmed(std::string_view(line).substr(0, eq)) == "LIGHT")
            return text::trimmed(std::string_view(line).substr(eq + 1));
    }
    return std::string();
}

std::string capFirst(const std::string &s)
{
    if (s.empty())
        return s;
    return text::toUpper(s.substr(0, 1)) + text::toLower(s.substr(1));
}

std::string capWords(const std::string &s)
{
    std::vector<std::string> words;
    for (const std::string &part : text::split(s, '-')) {
        if (!part.empty())
            words.push_back(capFirst(part));
    }
    return text::join(words, " ");
}

bool isHex(char c)
{
    return text::isAsciiDigit(c) || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
}

// colors.list -> {key: "#rrggbb"}: comments and '='-less lines skipped,
// key lowercased, first #rrggbb in the value, lowercased.
json::Value extractColors(const std::string &themeDir)
{
    json::Value out = json::Value::object();
    for (const std::string &rawLine : text::split(fs::readFile(themeDir + "/colors.list"), '\n')) {
        const std::string line = text::trimmed(rawLine);
        if (line.empty() || line[0] == '#')
            continue;
        const std::size_t eq = line.find('=');
        if (eq == std::string::npos)
            continue;
        const std::string key = text::toLower(text::trimmed(std::string_view(line).substr(0, eq)));
        if (key.empty())
            continue;
        const std::string value = line.substr(eq + 1);
        for (std::size_t i = 0; i + 7 <= value.size(); i++) {
            if (value[i] != '#')
                continue;
            bool hex = true;
            for (std::size_t j = 1; j <= 6; j++)
                hex = hex && isHex(value[i + j]);
            if (hex) {
                out.set(key, text::toLower(value.substr(i, 7)));
                break;
            }
        }
    }
    return out;
}

// The daemon's template render pass: flatten the palette, pick templates
// (user themed dir first, force list for outputs that already exist), then
// render through the in-process C++ engine.
bool renderTemplates(const Paths &paths, const std::string &stageDir, const std::string &folder, bool isLight,
                     const std::vector<std::string> &forceTemplates)
{
    const std::string colorsList = stageDir + "/colors.list";
    if (!fs::isFile(colorsList))
        return true;
    theme::Substitutions subs;
    for (const std::string &line : text::split(fs::readFile(colorsList), '\n')) {
        const std::size_t eq = line.find('=');
        if (eq == std::string::npos)
            continue;
        std::string key;
        for (const char c : line.substr(0, eq)) {
            if (c != '"' && c != '\'' && c != ' ' && c != '\t')
                key += c;
        }
        if (key.empty() || key[0] == '#')
            continue;
        std::string value = text::trimmed(std::string_view(line).substr(eq + 1));
        const std::size_t firstQuote = value.find_first_of("\"'");
        if (firstQuote != std::string::npos) {
            const std::string rest = value.substr(firstQuote + 1);
            const std::size_t secondQuote = rest.find_first_of("\"'");
            value = secondQuote != std::string::npos ? rest.substr(0, secondQuote) : rest;
        }
        subs[key] = value;
    }
    subs["is_light"] = isLight ? "true" : "false";

    std::vector<theme::TemplateJob> jobs;
    std::set<std::string> seenOutputs;
    for (const std::string *tplDir : {&paths.userThemedDir, &paths.defaultThemedDir}) {
        if (!fs::isDir(*tplDir))
            continue;
        for (const std::string &entry : fs::list(*tplDir, fs::Files)) {
            if (!entry.ends_with(".tpl"))
                continue;
            const std::string fileName = entry.substr(0, entry.size() - 4);
            const std::string outputPath = stageDir + "/" + fileName;
            if (seenOutputs.contains(outputPath))
                continue;
            bool shouldWrite = !fs::exists(outputPath);
            if (!shouldWrite) {
                for (const std::string &forceEntry : forceTemplates) {
                    const bool negate = forceEntry.starts_with("!");
                    const std::string pattern = negate ? forceEntry.substr(1) : forceEntry;
                    const std::size_t slash = pattern.find('/');
                    if (slash != std::string::npos) {
                        if (text::globMatch(pattern.substr(0, slash), folder)
                            && text::globMatch(pattern.substr(slash + 1), fileName)) {
                            shouldWrite = !negate;
                            break;
                        }
                    } else if (text::globMatch(pattern, fileName)) {
                        shouldWrite = !negate;
                        break;
                    }
                }
            }
            if (shouldWrite) {
                seenOutputs.insert(outputPath);
                jobs.push_back(theme::TemplateJob{*tplDir + "/" + entry, outputPath});
            }
        }
    }
    if (jobs.empty())
        return true;
    std::string error;
    const bool ok = theme::renderTemplates(subs, jobs, &error);
    if (!ok)
        env::debug("theme template render failed: " + error);
    return ok;
}

} // namespace

ThemeDomain::ThemeDomain(Store &store)
    : Domain(store)
{
}

void ThemeDomain::seed()
{
    if (seeded_)
        return;
    seeded_ = true;
    json::Value body;
    if (readManifestPub(store_.paths(), "theme.pub.json", &body)) {
        generation_ = body["generation"].toString();
        folder_ = body["folder"].toString();
        isLight_ = body["isLight"].toBool(false);
    }
    loadLocked();
}

void ThemeDomain::loadLocked()
{
    const Paths &paths = store_.paths();
    std::string generation;
    if (fs::isSymlink(paths.themeLinkPath))
        generation = fs::fileName(fs::symlinkTarget(paths.themeLinkPath));
    std::string folder;
    const std::string nameText = text::trimmed(fs::readFile(paths.themeNameFile));
    if (!nameText.empty())
        folder = text::trimmed(text::split(nameText, '\n').front());
    if (folder.empty() && !generation.empty()) {
        const std::size_t dash = generation.find('-');
        folder = dash != std::string::npos ? generation.substr(dash + 1) : generation;
    }
    bool isLight = isLight_;
    json::Value doc;
    if (json::parse(fs::readFile(paths.pubFile("theme")), &doc) && doc.isObject()
        && doc["generation"].toString() == generation)
        isLight = doc["isLight"].toBool(false);
    if (generation != generation_)
        previous_ = generation_;
    generation_ = generation;
    folder_ = folder;
    isLight_ = isLight;
    seeded_ = true;
}

json::Value ThemeDomain::body()
{
    seed();
    json::Value out = store_.stampedBody();
    out.set("generation", generation_);
    out.set("folder", folder_);
    out.set("isLight", isLight_);
    out.set("fault", fault_);
    return out;
}

Reply ThemeDomain::commitLocked(const json::Value &body, uint64_t expectedRevisionArg)
{
    store_.reconcileLocked();
    seed();
    const Paths &paths = store_.paths();
    const uint64_t expected = body.contains("expectedRevision") ? body["expectedRevision"].toUint64()
                                                                : expectedRevisionArg;
    if (expected != 0 && expected != store_.revision()) {
        Reply reply = store_.fail("conflict", "stale revision");
        reply.result.set("expectedRevision", expected);
        reply.result.set("revision", store_.revision());
        return reply;
    }
    const std::string &folder = body["folder"].toString();
    if (!plainName(folder))
        return store_.fail("invalid", "theme folder must be a plain directory name");
    const std::string source = body["source"].toString().empty() ? std::string("official") : body["source"].str();
    if (source != "official" && source != "user")
        return store_.fail("invalid", "theme source must be official or user");
    std::vector<std::string> forceTemplates;
    for (const json::Value &entry : body["forceTemplates"].items())
        forceTemplates.push_back(entry.toString());
    const std::string officialDir = paths.officialThemesDir + "/" + folder;
    const std::string userDir = paths.userThemesRoot + "/" + folder;
    const std::string baseDir = source == "user" ? userDir : officialDir;
    if (!fs::isDir(baseDir))
        return store_.fail("invalid", "theme folder not found");
    const bool isLight = body.contains("isLight") ? body["isLight"].toBool(false) : lightFromInfo(baseDir) == "true";

    // Fresh-state layout, and repair of a generations dir sealed by an
    // interrupted run: staging and the generation rename both need
    // owner write+execute on the parent.
    const auto ensureLayout = [&paths] {
        if (!fs::makePath(paths.stateDir) || !fs::makePath(paths.themeGenerationsDir))
            return false;
        const mode_t current = fs::mode(paths.themeGenerationsDir);
        if ((current & 0700) != 0700)
            fs::setMode(paths.themeGenerationsDir, current | 0700);
        return fs::isDir(paths.themeGenerationsDir);
    };
    if (!ensureLayout())
        return store_.fail("io", "theme generations directory unavailable");

    // One-time migration of a real theme/ directory into 0-legacy.
    bool migrated = false;
    if (fs::isDir(paths.themeLinkPath) && !fs::isSymlink(paths.themeLinkPath)) {
        const std::string legacy = paths.themeGenerationsDir + "/0-legacy";
        if (fs::existsOrLink(legacy))
            removeGeneration(legacy);
        if (::rename(paths.themeLinkPath.c_str(), legacy.c_str()) != 0)
            return store_.fail("io", "legacy theme migration failed");
        migrated = true;
        fs::fsyncDir(paths.stateDir);
        fs::fsyncDir(paths.themeGenerationsDir);
    }
    const std::string previous = migrated ? std::string("0-legacy") : generation_;
    const uint64_t newRevision = store_.revision() + 1;
    const std::string stageDir = paths.themeGenerationsDir + "/.stage." + std::to_string(newRevision);
    if (fs::existsOrLink(stageDir))
        removeGeneration(stageDir);
    if (!fs::makePath(stageDir + "/backgrounds")) {
        fault_ = "io";
        return store_.fail("io", "theme stage create failed");
    }
    const auto failStage = [&](const std::string &error) {
        removeGeneration(stageDir);
        fault_ = "io";
        return store_.fail("io", error);
    };
    if (!copyLayer(baseDir, stageDir))
        return failStage("theme copy failed");
    if (source == "official" && fs::isDir(userDir) && !copyLayer(userDir, stageDir))
        return failStage("theme overlay copy failed");
    if (!renderTemplates(paths, stageDir, folder, isLight, forceTemplates))
        return failStage("theme template render failed");
    if (fs::fileSize(stageDir + "/colors.lua") <= 0 || fs::fileSize(stageDir + "/hyprland.lua") <= 0)
        return failStage("staged theme is missing its Hyprland configuration");
    sealTree(stageDir);
    const std::string generation = std::to_string(newRevision) + "-" + folder;
    const std::string destDir = paths.themeGenerationsDir + "/" + generation;
    if (fs::existsOrLink(destDir)) {
        // A sealed leftover can survive one pass.
        if (!removeGeneration(destDir) && !removeGeneration(destDir))
            return failStage("theme generation destination stuck");
    }
    if (::rename(stageDir.c_str(), destDir.c_str()) != 0) {
        ensureLayout();
        if (::rename(stageDir.c_str(), destDir.c_str()) != 0)
            return failStage(std::string("theme generation rename failed: ") + std::strerror(errno));
    }
    fs::fsyncDir(paths.themeGenerationsDir);
    const std::string tmpLink = paths.stateDir + "/theme.tmp." + std::to_string(::getpid());
    fs::removeFile(tmpLink);
    if (::symlink(("theme-generations/" + generation).c_str(), tmpLink.c_str()) != 0)
        return store_.fail("io", "theme symlink create failed");
    if (!fs::renameOver(tmpLink, paths.themeLinkPath)) {
        fs::removeFile(tmpLink);
        return store_.fail("io", "theme symlink swap failed");
    }
    if (!fs::writeAtomic(paths.themeNameFile, folder))
        return store_.fail("io", "theme.name write failed");
    generation_ = generation;
    folder_ = folder;
    isLight_ = isLight;
    previous_ = previous;
    fault_.clear();

    // The wallpaper auto-pick rides the theme commit (the only implicit
    // pointer write besides `wallpaper get --reconcile`).
    store_.wallpaper().autoPickForThemeLocked();
    VB_HOOK_POINT("after-data");
    json::Value result = json::Value::object();
    result.set("generation", generation);
    result.set("folder", folder);
    result.set("isLight", isLight);
    Reply reply = store_.finishCommitLocked("theme", std::move(result));
    if (!reply.ok)
        return reply;

    for (const std::string &name : fs::list(paths.themeGenerationsDir, fs::Dirs)) {
        if (name == generation || name == previous)
            continue;
        const std::string candidate = paths.themeGenerationsDir + "/" + name;
        const bool referenced = generationReferenced(candidate);
        env::debug("prune candidate=" + name + " referenced=" + std::to_string(referenced));
        if (!referenced)
            removeGeneration(candidate);
    }
    fs::fsyncDir(paths.themeGenerationsDir);
    return reply;
}

Reply ThemeDomain::listLocked()
{
    store_.reconcileLocked();
    loadLocked();
    const Paths &paths = store_.paths();
    json::Value generations = json::Value::array();
    for (const std::string &name : fs::list(paths.themeGenerationsDir, fs::Dirs)) {
        const std::size_t dash = name.find('-');
        json::Value entry = json::Value::object();
        entry.set("generation", name);
        entry.set("folder", dash != std::string::npos ? name.substr(dash + 1) : name);
        entry.set("current", name == generation_);
        entry.set("previous", name == previous_);
        generations.push(std::move(entry));
    }

    // Every discoverable theme, the ThemePicker scan: official pass
    // first, then user; case-insensitive folder dedupe (official wins);
    // theme.info keys over folder heuristics; colors always present.
    json::Value themes = json::Value::array();
    std::set<std::string> seen;
    const auto folderIsLight = [](const std::string &folder) {
        const std::string lower = text::toLower(folder);
        return lower.ends_with("light") || lower.ends_with("latte") || lower.ends_with("dawn");
    };
    const auto appendCatalog = [&](const std::string &root, const std::string &source) {
        for (const std::string &folder : fs::list(root, fs::Dirs)) {
            if (!seen.insert(text::toLower(folder)).second)
                continue;
            const std::string themeDir = root + "/" + folder;
            const ThemeInfo info = parseThemeInfo(themeDir);
            std::string family;
            std::string variant;
            if (info.hasInfo) {
                family = info.family;
                variant = info.variant;
            } else if (source == "user") {
                variant = capWords(folder);
            } else if (!text::contains(folder, '-')) {
                variant = capFirst(folder);
            } else {
                const std::size_t dash = folder.find('-');
                family = capFirst(folder.substr(0, dash));
                variant = capFirst(text::replaceAll(folder.substr(dash + 1), "-", " "));
            }
            const std::string variantWords = text::replaceAll(variant, "-", " ");
            std::string label = family.empty() ? variantWords : family + " " + variantWords;
            if (text::trimmed(label).empty())
                label = folder;
            const bool isLight = !info.light.empty() ? info.light == "true" : folderIsLight(folder);
            json::Value entry = json::Value::object();
            entry.set("folder", folder);
            entry.set("source", source);
            entry.set("display", label);
            entry.set("label", label);
            entry.set("family", family);
            entry.set("variant", variant);
            entry.set("isLight", isLight);
            entry.set("colors", extractColors(themeDir));
            themes.push(std::move(entry));
        }
    };
    appendCatalog(paths.officialThemesDir, "official");
    appendCatalog(paths.userThemesRoot, "user");

    json::Value result = json::Value::object();
    result.set("themes", std::move(themes));
    result.set("generations", std::move(generations));
    result.set("current", generation_);
    result.set("folder", folder_);
    return store_.ok(std::move(result));
}

Reply ThemeDomain::currentLocked()
{
    store_.reconcileLocked();
    loadLocked();
    json::Value result = json::Value::object();
    result.set("generation", generation_);
    result.set("folder", folder_);
    result.set("isLight", isLight_);
    result.set("path", generation_.empty() ? std::string() : store_.paths().themeGenerationsDir + "/" + generation_);
    return store_.ok(std::move(result));
}

Reply ThemeDomain::renderLocked(const json::Value &body)
{
    const std::string subsFile = body["subsFile"].toString();
    const std::string outmapFile = body["outmapFile"].toString();
    std::vector<std::string> templates;
    for (const json::Value &entry : body["templates"].items())
        templates.push_back(entry.toString());
    if (subsFile.empty() || outmapFile.empty() || templates.empty())
        return store_.fail("invalid", "theme render needs a subs file, an outmap file and at least one template");
    std::string error;
    if (!theme::renderTemplateFiles(subsFile, outmapFile, templates, &error))
        return store_.fail("io", error.empty() ? "theme template render failed" : error);
    json::Value result = json::Value::object();
    result.set("rendered", static_cast<int>(templates.size()));
    return store_.ok(std::move(result));
}

void ThemeDomain::registerVerbs(VerbTable &table)
{
    table.add("theme", "commit",
              [this](const json::Value &body) { return commitLocked(body, body["expectedRevision"].toUint64()); });
    table.add("theme", "list", [this](const json::Value &) { return listLocked(); });
    table.add("theme", "current", [this](const json::Value &) { return currentLocked(); });
    table.add("theme", "render", [this](const json::Value &body) { return renderLocked(body); });
}

void ThemeDomain::registerTransacts(TransactTable &table)
{
    table["theme"] = [this](uint64_t expected, const json::Value &ops) {
        if (!ops.isObject())
            return invalidReply("theme body must be a JSON object");
        return commitLocked(ops, expected);
    };
}

} // namespace vb
