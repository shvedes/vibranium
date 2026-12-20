#include "store/store.h"

#include "core/env.h"
#include "core/fs.h"
#include "core/hooks.h"
#include "core/sha256.h"
#include "domains/hypr/hypr_domain.h"
#include "domains/misc/misc_domain.h"
#include "domains/settings/settings_domain.h"
#include "domains/theme/theme_domain.h"
#include "domains/wallpaper/wallpaper_domain.h"
#include "store/publication.h"

#include <algorithm>
#include <functional>
#include <unistd.h>

namespace vb {

Store::Store(Paths paths)
    : paths_(std::move(paths))
    , settings_(std::make_unique<SettingsDomain>(*this))
    , hypr_(std::make_unique<HyprDomain>(*this))
    , misc_(std::make_unique<MiscDomain>(*this))
    , theme_(std::make_unique<ThemeDomain>(*this))
    , wallpaper_(std::make_unique<WallpaperDomain>(*this))
{
    // Registration order is publication, property and Faults order.
    domains_ = {settings_.get(), hypr_.get(), misc_.get(), theme_.get(), wallpaper_.get()};
    for (Domain *domain : domains_) {
        domain->registerVerbs(verbs_);
        domain->registerTransacts(transacts_);
    }
    registerCoreVerbs();
}

Store::~Store() = default;

Domain *Store::domain(std::string_view name) const
{
    for (Domain *domain : domains_) {
        if (name == domain->name())
            return domain;
    }
    return nullptr;
}

Catalog &Store::catalog()
{
    if (catalog_.attempted)
        return catalog_;
    catalog_.attempted = true;
    bool exists = false;
    const std::string text = fs::readFile(paths_.catalogFile, &exists);
    if (!exists) {
        catalog_.error = "catalog not readable: " + paths_.catalogFile;
        return catalog_;
    }
    env::debug("catalog " + paths_.catalogFile + " len=" + std::to_string(text.size()));
    std::string error;
    if (!settingslib::parseUnifiedCatalog(text, &catalog_.shell, &catalog_.hypr, &error)) {
        catalog_.error = error.empty() ? "catalog did not parse" : error;
        return catalog_;
    }
    catalog_.ok = true;
    return catalog_;
}

void Store::seedShadowLocked()
{
    if (!paths_.shadow || shadowSeeded_)
        return;
    const Paths &p = paths_;
    fs::makePath(p.shadowDir);
    const auto copyOne = [](const std::string &src, const std::string &dest) {
        if (fs::isSymlink(src)) {
            fs::makePath(fs::parentDir(dest));
            fs::removeFile(dest);
            const int rc = ::symlink(fs::symlinkTarget(src).c_str(), dest.c_str());
            (void)rc;
        } else if (fs::isFile(src)) {
            fs::copyFileAtomic(src, dest);
        }
    };
    std::function<void(const std::string &, const std::string &)> copyTree;
    copyTree = [&](const std::string &srcDir, const std::string &destDir) {
        fs::makePath(destDir);
        for (const std::string &name : fs::list(srcDir, fs::AllEntries | fs::Hidden)) {
            const std::string src = srcDir + "/" + name;
            const std::string dest = destDir + "/" + name;
            if (fs::isSymlink(src) || fs::isFile(src))
                copyOne(src, dest);
            else if (fs::isDir(src))
                copyTree(src, dest);
        }
    };

    // Durable inputs are snapshotted once per pub-shadow lifetime.
    if (!fs::exists(p.settingsFile)) {
        if (fs::exists(p.durableSettingsFile))
            fs::copyFileAtomic(p.durableSettingsFile, p.settingsFile);
        else
            fs::writeAtomic(p.settingsFile, "{}\n");
    }
    if (!fs::isDir(p.hyprDir)) {
        fs::makePath(p.hyprDir);
        for (const char *name : {"input.lua", "look-and-feel.lua", "advanced.lua", "smart-gaps.lua", "animations.lua"}) {
            const std::string src = p.durableHyprDir + "/" + name;
            if (fs::existsOrLink(src))
                copyOne(src, p.hyprDir + "/" + name);
        }
    }
    if (!fs::exists(p.wallpaperFile) && fs::exists(p.durableWallpaperFile))
        fs::copyFileAtomic(p.durableWallpaperFile, p.wallpaperFile);
    if (!fs::exists(p.hiddenWallpapersFile) && fs::exists(p.durableHiddenWallpapersFile))
        fs::copyFileAtomic(p.durableHiddenWallpapersFile, p.hiddenWallpapersFile);
    if (!fs::isDir(p.themeGenerationsDir) && fs::isDir(p.durableThemeGenerationsDir))
        copyTree(p.durableThemeGenerationsDir, p.themeGenerationsDir);
    if (!fs::existsOrLink(p.themeLinkPath)) {
        if (fs::isSymlink(p.durableThemeLinkPath))
            copyOne(p.durableThemeLinkPath, p.themeLinkPath);
        else if (fs::isDir(p.durableThemeLinkPath))
            copyTree(p.durableThemeLinkPath, p.themeLinkPath);
    }
    if (!fs::exists(p.themeNameFile) && fs::exists(p.durableThemeNameFile))
        fs::copyFileAtomic(p.durableThemeNameFile, p.themeNameFile);
    if (!fs::isDir(p.userThemesRoot) && fs::isDir(p.durableUserThemesRoot))
        copyTree(p.durableUserThemesRoot, p.userThemesRoot);

    // The shadow revision starts at the durable revision and epoch
    // observed now, then advances independently.
    if (!fs::exists(p.revisionFile)) {
        bool ok = false;
        json::Value doc = readJsonObject(p.durableRevisionFile, &ok);
        if (!ok)
            doc = readJsonObject(p.durableManifestFile, &ok);
        json::Value revisionDoc = json::Value::object();
        revisionDoc.set("revision", ok ? doc["revision"].toUint64() : 0);
        const std::string &epoch = ok ? doc["epoch"].toString() : std::string();
        revisionDoc.set("epoch", epoch.empty() ? env::uuid() : epoch);
        fs::writeAtomic(p.revisionFile, json::dumpPretty(revisionDoc) + "\n");
    }
    shadowSeeded_ = true;
}

void Store::cleanupStaleTempsLocked()
{
    // Shadow processes sweep only the virtual tree.
    const std::vector<std::string> dirs = paths_.shadow
        ? std::vector<std::string>{paths_.shadowDir, paths_.hyprDir}
        : std::vector<std::string>{paths_.runtimeDir, paths_.pubDir, paths_.daemonStateDir,
                                   fs::parentDir(paths_.settingsFile)};
    for (const std::string &dir : dirs) {
        for (const std::string &name : fs::list(dir, fs::Files | fs::Links)) {
            if (name.find(".tmp.") != std::string::npos)
                fs::removeFile(dir + "/" + name);
        }
    }
}

void Store::reconcileLocked()
{
    seedShadowLocked();
    bool revisionOk = false;
    const json::Value revisionDoc = readJsonObject(paths_.revisionFile, &revisionOk);
    bool manifestOk = false;
    const json::Value manifest = readJsonObject(paths_.manifestFile, &manifestOk);
    const uint64_t manifestRevision = manifestOk ? manifest["revision"].toUint64() : 0;
    if (revisionOk) {
        epoch_ = revisionDoc["epoch"].toString();
        revision_ = revisionDoc["revision"].toUint64();
        revisionDirty_ = false;
        // A crash between steps can leave the manifest ahead; it wins so
        // state converges forward.
        if (manifestOk && manifestRevision > revision_) {
            revision_ = manifestRevision;
            revisionDirty_ = true;
        }
        if (epoch_.empty()) {
            epoch_ = env::uuid();
            revisionDirty_ = true;
        }
    } else {
        epoch_ = env::uuid();
        revision_ = manifestOk ? manifestRevision + 1 : 0;
        revisionDirty_ = true;
    }
    settings_->seed();
}

void Store::startupSeedLocked()
{
    reconcileLocked();
    for (Domain *domain : domains_)
        domain->seed();
}

bool Store::publishLocked(bool writeEnvFile)
{
    if (!fs::makePath(paths_.pubDir) || !fs::makePath(paths_.runtimeDir))
        return false;
    if (!paths_.shadow && !fs::makePath(paths_.daemonStateDir))
        return false;
    if (revisionDirty_) {
        json::Value doc = json::Value::object();
        doc.set("revision", revision_);
        doc.set("epoch", epoch_);
        if (!fs::writeAtomic(paths_.revisionFile, json::dumpPretty(doc) + "\n"))
            return false;
        revisionDirty_ = false;
        VB_HOOK_POINT("after-revision");
    }
    if (writeEnvFile && !fs::writeAtomic(paths_.envFile, settings_->envText()))
        return false;

    json::Value files = json::Value::object();
    bool first = true;
    for (Domain *domain : domains_) {
        const std::string bytes = json::dumpPretty(domain->body()) + "\n";
        const std::string name = std::string(domain->name()) + ".pub.json";
        if (!fs::writeAtomic(paths_.pubDir + "/" + name, bytes))
            return false;
        files.set(name, sha256Hex(bytes));
        if (first) {
            VB_HOOK_POINT("after-pub1");
            first = false;
        }
    }
    VB_HOOK_POINT("before-manifest");
    json::Value manifest = json::Value::object();
    manifest.set("revision", revision_);
    manifest.set("epoch", epoch_);
    manifest.set("files", std::move(files));
    if (!fs::writeAtomic(paths_.manifestFile, json::dumpPretty(manifest) + "\n"))
        return false;
    VB_HOOK_POINT("after-manifest");
    return true;
}

Reply Store::ok(json::Value result) const
{
    Reply reply = okReply();
    reply.revision = revision_;
    reply.epoch = epoch_;
    reply.result = std::move(result);
    return reply;
}

Reply Store::fail(const std::string &code, const std::string &error, const std::string &key) const
{
    Reply reply = makeReply(false, code, error, key);
    reply.revision = revision_;
    reply.epoch = epoch_;
    return reply;
}

Reply Store::checkExpectedLocked(uint64_t expectedRevision, std::size_t opCount) const
{
    if (expectedRevision != 0 && expectedRevision != revision_) {
        Reply reply = fail("conflict", "stale revision");
        reply.result.set("expectedRevision", expectedRevision);
        reply.result.set("revision", revision_);
        return reply;
    }
    if (expectedRevision == 0 && opCount > 1)
        return fail("invalid", "multi-key transactions must be conditional (expectedRevision required)");
    return okReply();
}

void Store::bumpRevisionLocked()
{
    revision_ += 1;
    revisionDirty_ = true;
}

Reply Store::finishCommitLocked(const std::string &domain, json::Value result)
{
    bumpRevisionLocked();
    if (!publishLocked(false))
        return fail("io", "publication write failed");
    VB_HOOK_POINT("before-signal");
    Reply reply = ok(std::move(result));
    reply.committed = true;
    reply.committedDomains = {domain};
    return reply;
}

json::Value Store::stampedBody() const
{
    json::Value out = json::Value::object();
    out.set("revision", revision_);
    out.set("epoch", epoch_);
    return out;
}

void Store::noteOwnSettingsBytes(std::string_view bytes)
{
    ownSettingsHash_ = sha256Hex(bytes);
}

json::Value Store::faultsBody() const
{
    json::Value out = json::Value::object();
    for (const Domain *domain : domains_)
        out.set(domain->name(), domain->fault());
    return out;
}

void Store::registerCoreVerbs()
{
    for (const char *verb : {"status", "ping", "revision"}) {
        verbs_.add("daemon", verb, [this, verb](const json::Value &) {
            reconcileLocked();
            json::Value result = json::Value::object();
            result.set("running", true);
            result.set("fault", settings_->fault());
            if (std::string_view(verb) == "ping")
                result.set("pong", true);
            return ok(std::move(result));
        });
    }
}

Reply Store::dispatchLocked(const std::string &group, const std::string &verb, const json::Value &body)
{
    const json::Value empty = json::Value::object();
    const json::Value &args = body.isObject() ? body : empty;
    if (const VerbHandler *handler = verbs_.find(group, verb))
        return (*handler)(args);
    if (verbs_.hasGroup(group))
        return invalidReply("unknown " + group + " verb");
    return invalidReply("group not implemented in this build");
}

Reply Store::transactLocked(const std::string &domain, uint64_t expectedRevision, const json::Value &ops)
{
    const auto it = transacts_.find(domain);
    if (it == transacts_.end())
        return invalidReply("unknown domain");
    return it->second(expectedRevision, ops);
}

AdoptOutcome Store::adoptLocked(const std::vector<Domain *> &which)
{
    AdoptOutcome outcome;
    if (paths_.shadow)
        return outcome;
    for (Domain *domain : domains_) {
        if (std::find(which.begin(), which.end(), domain) != which.end())
            domain->adopt(outcome);
    }
    return outcome;
}

} // namespace vb
