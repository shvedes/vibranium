#pragma once

// Native port of shell/common/settings/HyprlandEditor.js: line-based
// get/edit of scalar options inside hl.config({...}) / hl.monitor({...})
// tables. Untouched lines survive byte-for-byte; edited bytes are
// pinned by the parity corpus (hypr-get / hypr-edit cases).

#include "core/json.h"

#include <string>
#include <vector>

namespace vb::hypreditor {

struct Result {
    bool ok = false;
    std::string error;
    std::string content; // edit outcome
    enum class Kind { None, Bool, Number, String } kind = Kind::None;
    bool boolean = false;
    double number = 0;
    std::string str;

    json::Value toJson() const;
};

// opts: {scope: "config"|"monitor", output, occurrence}
Result getContent(const std::string &content, const std::vector<std::string> &path, const json::Value &opts);
// value: a scalar, or an object of scalars for a batch table edit
// (keys applied in insertion order).
Result editContent(const std::string &content, const std::vector<std::string> &path, const json::Value &value,
                   const json::Value &opts);

} // namespace vb::hypreditor
