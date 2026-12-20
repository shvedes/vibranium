#include "store/reply.h"

namespace vb {

int exitCodeForCode(const std::string &code)
{
    if (code == "ok")
        return 0;
    if (code == "invalid")
        return 2;
    if (code == "conflict")
        return 3;
    return 4;
}

Reply makeReply(bool ok, const std::string &code, const std::string &error, const std::string &key)
{
    Reply reply;
    reply.ok = ok;
    reply.code = code;
    reply.exitCode = exitCodeForCode(code);
    reply.error = error;
    reply.key = key;
    return reply;
}

json::Value replyToCli(const Reply &reply)
{
    json::Value out = json::Value::object();
    out.set("ok", reply.ok);
    if (reply.ok) {
        out.set("revision", reply.revision);
        out.set("epoch", reply.epoch);
        out.set("result", reply.result);
        return out;
    }
    out.set("code", reply.code);
    if (!reply.error.empty())
        out.set("error", reply.error);
    if (reply.code == "conflict") {
        out.set("revision", reply.revision);
        // Hyprland file and observation conflicts carry their detail
        // at the top level.
        for (const char *field : {"expectedRevision", "file", "path", "disk", "desired", "instance",
                                  "observedRevision"}) {
            if (const json::Value *value = reply.result.find(field))
                out.set(field, *value);
        }
    }
    if (reply.code == "invalid" && !reply.key.empty())
        out.set("key", reply.key);
    return out;
}

json::Value replyToFrame(const Reply &reply, const json::Value &id)
{
    json::Value out = json::Value::object();
    out.set("id", id.isNumber() ? id : json::Value(0));
    out.set("ok", reply.ok);
    out.set("code", reply.ok ? std::string("ok") : reply.code);
    out.set("revision", reply.revision);
    out.set("epoch", reply.epoch);
    if (reply.ok || !reply.result.empty())
        out.set("result", reply.result);
    if (!reply.error.empty())
        out.set("error", reply.error);
    if (!reply.key.empty())
        out.set("key", reply.key);
    return out;
}

Reply replyFromFrame(const json::Value &frame)
{
    Reply reply;
    reply.ok = frame["ok"].toBool(false);
    reply.code = frame["code"].toString(reply.ok ? "ok" : "unavailable");
    reply.error = frame["error"].toString();
    reply.key = frame["key"].toString();
    reply.revision = frame["revision"].toUint64();
    reply.epoch = frame["epoch"].toString();
    reply.result = frame["result"].isObject() ? frame["result"] : json::Value::object();
    reply.exitCode = reply.ok ? 0 : exitCodeForCode(reply.code);
    if (reply.code == "conflict" && reply.result.empty() && frame.contains("expectedRevision"))
        reply.result.set("expectedRevision", frame["expectedRevision"]);
    return reply;
}

} // namespace vb
