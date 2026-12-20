#include "store/publication.h"

#include "core/fs.h"
#include "core/sha256.h"

namespace vb {

json::Value readJsonObject(const std::string &path, bool *ok)
{
    if (ok != nullptr)
        *ok = false;
    bool exists = false;
    const std::string text = fs::readFile(path, &exists);
    json::Value doc;
    if (!exists || !json::parse(text, &doc) || !doc.isObject())
        return json::Value::object();
    if (ok != nullptr)
        *ok = true;
    return doc;
}

namespace {

bool readVerified(const Paths &paths, const std::string &fileName, bool strictEpoch, json::Value *body,
                  uint64_t *revisionOut, std::string *epochOut)
{
    bool manifestOk = false;
    const json::Value manifest = readJsonObject(paths.manifestFile, &manifestOk);
    if (!manifestOk)
        return false;
    const std::string pubPath = paths.pubDir + "/" + fileName;
    bool exists = false;
    const std::string bytes = fs::readFile(pubPath, &exists);
    json::Value doc;
    if (!exists || !json::parse(bytes, &doc) || !doc.isObject())
        return false;
    const uint64_t manifestRevision = manifest["revision"].toUint64();
    const uint64_t pubRevision = doc["revision"].toUint64();
    if (manifestRevision != pubRevision)
        return false;
    const std::string &manifestEpoch = manifest["epoch"].toString();
    const std::string &pubEpoch = doc["epoch"].toString();
    if (strictEpoch ? manifestEpoch != pubEpoch
                    : (!manifestEpoch.empty() && !pubEpoch.empty() && manifestEpoch != pubEpoch))
        return false;
    const std::string &expectedHash = manifest["files"][fileName].toString();
    if (!expectedHash.empty() && sha256Hex(bytes) != expectedHash)
        return false;
    if (revisionOut != nullptr)
        *revisionOut = pubRevision;
    if (epochOut != nullptr)
        *epochOut = pubEpoch;
    if (body != nullptr)
        *body = std::move(doc);
    return true;
}

} // namespace

bool readManifestPub(const Paths &paths, const std::string &fileName, json::Value *body, uint64_t *revisionOut,
                     std::string *epochOut)
{
    return readVerified(paths, fileName, false, body, revisionOut, epochOut);
}

SettingsPublication readSettingsPublication(const Paths &paths)
{
    SettingsPublication pub;
    json::Value doc;
    if (!readVerified(paths, "settings.pub.json", true, &doc, &pub.revision, &pub.epoch))
        return pub;
    pub.valid = true;
    if (doc["values"].isObject())
        pub.values = doc["values"];
    if (doc["raw"].isObject())
        pub.raw = doc["raw"];
    if (doc["idle"].isObject())
        pub.idle = doc["idle"];
    pub.fault = doc["fault"].toString();
    return pub;
}

} // namespace vb
