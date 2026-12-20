#pragma once

// Lock-free publication reads. A pub/<domain>.pub.json body is valid
// only when manifest.json agrees with it on revision and epoch and the
// body bytes hash to the manifest's SHA-256 entry; readers otherwise
// keep their last-good values. The manifest is always written last, so
// a crash between pubs exposes the previous complete set.

#include "core/json.h"
#include "store/paths.h"

#include <cstdint>
#include <string>

namespace vb {

bool readManifestPub(const Paths &paths, const std::string &fileName, json::Value *body,
                     uint64_t *revisionOut = nullptr, std::string *epochOut = nullptr);

// settings.pub.json in the stricter shape the CLI fast paths need: the
// epoch must match exactly (an empty one included).
struct SettingsPublication {
    bool valid = false;
    uint64_t revision = 0;
    std::string epoch;
    json::Value values = json::Value::object();
    json::Value raw = json::Value::object();
    json::Value idle = json::Value::object();
    std::string fault;
};
SettingsPublication readSettingsPublication(const Paths &paths);

// A JSON object file, or nullopt-ish: ok=false for missing/invalid.
json::Value readJsonObject(const std::string &path, bool *ok = nullptr);

} // namespace vb
