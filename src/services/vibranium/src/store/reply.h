#pragma once

// One dispatch outcome. Every transport renders the same fields:
//   CLI     one compact JSON line, exit code from `code`
//   socket  one JSON line per request frame
//   D-Bus   method return or org.vibranium.Daemon1.Error.<Code>
// Codes: ok | invalid (2) | conflict (3) | unavailable, fault, io (4).

#include "core/json.h"

#include <cstdint>
#include <string>
#include <vector>

namespace vb {

struct Reply {
    bool ok = false;
    int exitCode = 4;
    std::string code;
    std::string error;
    std::string key;
    uint64_t revision = 0;
    std::string epoch;
    json::Value result = json::Value::object();
    // A revision was committed: Committed(revision, domains) follows.
    bool committed = false;
    std::vector<std::string> committedDomains;
    // Publication bodies changed at the current revision
    // (observations, fresh scans): properties refresh, no Committed.
    bool propertiesChanged = false;
};

int exitCodeForCode(const std::string &code);
Reply makeReply(bool ok, const std::string &code, const std::string &error = "", const std::string &key = "");
inline Reply okReply()
{
    return makeReply(true, "ok");
}
inline Reply invalidReply(const std::string &error, const std::string &key = "")
{
    return makeReply(false, "invalid", error, key);
}

// The CLI rendering: {"ok":true,"revision","epoch","result"} or
// {"ok":false,"code","error"} plus conflict detail and invalid key.
json::Value replyToCli(const Reply &reply);
// The socket frame rendering and its inverse.
json::Value replyToFrame(const Reply &reply, const json::Value &id);
Reply replyFromFrame(const json::Value &frame);

} // namespace vb
