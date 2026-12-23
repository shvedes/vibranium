// The CLI command table. Each row parses its words/stdin into a request
// body and either answers from a verified publication (reads) or sends
// it to the store (socket first, one-shot writer otherwise).

#include "cli/cli.h"

#include "core/fs.h"
#include "core/text.h"
#include "store/publication.h"

#include <cstdlib>
#include <unistd.h>

namespace vb::cli {
namespace {

using json::Value;

Reply pubReply(uint64_t revision, const std::string &epoch, Value result)
{
    Reply reply = okReply();
    reply.revision = revision;
    reply.epoch = epoch;
    reply.result = std::move(result);
    return reply;
}

Value object(std::initializer_list<std::pair<const char *, Value>> members)
{
    Value out = Value::object();
    for (const auto &[key, value] : members)
        out.set(key, value);
    return out;
}

// A stdin JSON object forwarded as the body, or the invalid reply.
std::function<int(Invocation &)> stdinObject(std::string group, std::string verb, std::string notObject)
{
    return [group, verb, notObject](Invocation &in) {
        Value value;
        std::string error;
        if (!in.readStdin(&value, &error))
            return in.invalid(error);
        if (!value.isObject())
            return in.invalid(notObject);
        return in.sendAndPrint(group, verb, value);
    };
}

std::function<int(Invocation &)> noBody(std::string group, std::string verb)
{
    return [group, verb](Invocation &in) { return in.sendAndPrint(group, verb, Value::object()); };
}

// One positional argument forwarded as body[field].
std::function<int(Invocation &)> oneArg(std::string group, std::string verb, std::string field, std::string missing,
                                        bool absolutePath = false)
{
    return [=](Invocation &in) {
        std::string value = in.arg(0);
        if (value.empty())
            return in.invalid(missing);
        if (absolutePath)
            value = fs::absolute(value);
        return in.sendAndPrint(group, verb, object({{field.c_str(), value}}));
    };
}

// --- hypr edit: the vb-hypr-config one-line contract ---
//
// The Hyprland config VM cannot observe a child exit status, so it
// reads exactly one stdout line: the value on get, the resolved file
// path on set, or "err: <message>" on any failure. Usage errors
// additionally write the usage block to stderr plus "err: usage" on
// stdout; help (-h/--help through vb-hypr-config) keeps stdout empty.
// Argument typing/splitting mirrors the former Node editor CLI.

int editUsage(int code)
{
    std::fprintf(stderr,
                 "Usage:\n"
                 "  vibranium hypr edit get <path> <file> [options]\n"
                 "  vibranium hypr edit set <path> <value> <file> [options]\n"
                 "\n"
                 "Arguments:\n"
                 "  <path>    colon-separated option path, e.g. general:border_size\n"
                 "  <value>   boolean, number or string; only valid with \"set\"\n"
                 "  <file>    config file to read or rewrite\n"
                 "\n"
                 "Options:\n"
                 "  --scope <config|monitor>   root the path at an hl.config or hl.monitor block\n"
                 "                             (default: config)\n"
                 "  --output <name>            monitor block to select; required for monitor scope\n"
                 "  --occurrence <n>           select the nth match instead of the first\n"
                 "  -h, --help                 display this help and exit\n");
    if (code != 0)
        std::printf("err: usage\n");
    std::fflush(stdout);
    return code;
}

int editFail(const std::string &message)
{
    std::printf("err: %s\n", message.c_str());
    std::fflush(stdout);
    return 1;
}

std::string editEnvOrXdg(const std::string &name)
{
    std::string value;
    if (const char *v = std::getenv(name.c_str()); v != nullptr)
        value = v;
    if (value.empty()) {
        const char *home = std::getenv("HOME");
        if (home != nullptr && *home != '\0') {
            if (name == "XDG_CONFIG_HOME")
                value = std::string(home) + "/.config";
            else if (name == "XDG_STATE_HOME")
                value = std::string(home) + "/.local/state";
            else if (name == "XDG_CACHE_HOME")
                value = std::string(home) + "/.cache";
            else if (name == "XDG_DATA_HOME")
                value = std::string(home) + "/.local/share";
        }
    }
    return value;
}

std::string expandEditPath(const std::string &path)
{
    std::string p = path;
    if (!p.empty() && p[0] == '~') {
        if (const char *home = std::getenv("HOME"); home != nullptr && *home != '\0') {
            if (p == "~")
                p = home;
            else if (p.rfind("~/", 0) == 0)
                p = home + p.substr(1);
        }
    }
    std::string out;
    for (std::size_t i = 0; i < p.size();) {
        if (p[i] != '$') {
            out += p[i++];
            continue;
        }
        std::string name;
        std::size_t advance = 1;
        if (i + 1 < p.size() && p[i + 1] == '{') {
            const std::size_t close = p.find('}', i + 2);
            if (close != std::string::npos) {
                name = p.substr(i + 2, close - (i + 2));
                advance = close - i + 1;
            }
        }
        if (name.empty()) {
            std::size_t j = i + 1;
            while (j < p.size()) {
                const char c = p[j];
                const bool ok = (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '_' || (j > i + 1 && c >= '0' && c <= '9');
                if (!ok)
                    break;
                j++;
            }
            if (j > i + 1) {
                name = p.substr(i + 1, j - (i + 1));
                advance = j - i;
            }
        }
        if (name.empty()) {
            out += p[i++];
            continue;
        }
        const std::string value = editEnvOrXdg(name);
        out += value.empty() ? p.substr(i, advance) : value;
        i += advance;
    }
    return out;
}

Value inferEditValue(const std::string &raw)
{
    if (raw == "true")
        return Value(true);
    if (raw == "false")
        return Value(false);
    if (raw.size() >= 2
        && ((raw.front() == '"' && raw.back() == '"') || (raw.front() == '\'' && raw.back() == '\'')))
        return Value(raw.substr(1, raw.size() - 2));
    const std::string trimmed = text::trimmed(raw);
    if (!trimmed.empty()) {
        char *end = nullptr;
        const double number = std::strtod(trimmed.c_str(), &end);
        if (end == trimmed.c_str() + static_cast<long>(trimmed.size()))
            return Value(number);
    }
    return Value(raw);
}

std::string editScalarLine(const Value &value)
{
    if (value.isString())
        return value.toString();
    if (value.isBool())
        return value.toBool() ? "true" : "false";
    if (value.isNumber())
        return json::dump(value);
    if (value.isArray()) {
        std::string out;
        for (const Value &item : value.items()) {
            if (!out.empty())
                out += ",";
            out += editScalarLine(item);
        }
        return out;
    }
    if (value.isObject())
        return "[object Object]";
    return "null";
}

int editFileRun(Invocation &in, bool isSet)
{
    std::vector<std::string> positional;
    std::string scope = "config";
    std::string output;
    bool hasOutput = false;
    long long occurrence = 0;
    bool hasOccurrence = false;
    std::size_t next = 0;
    while (next < in.argCount()) {
        const std::string arg = in.arg(next++);
        if (arg.rfind("--", 0) != 0) {
            positional.push_back(arg);
            continue;
        }
        if (next >= in.argCount())
            return editFail(arg + " requires an argument");
        const std::string operand = in.arg(next++);
        if (arg == "--scope") {
            if (operand != "config" && operand != "monitor")
                return editFail("invalid scope '" + operand + "'");
            scope = operand;
        } else if (arg == "--output") {
            output = operand;
            hasOutput = true;
        } else if (arg == "--occurrence") {
            std::size_t digits = (!operand.empty() && operand[0] == '-') ? 1 : 0;
            bool ok = digits < operand.size();
            for (; digits < operand.size(); digits++)
                ok = ok && operand[digits] >= '0' && operand[digits] <= '9';
            if (!ok)
                return editFail("--occurrence requires an integer, got '" + operand + "'");
            occurrence = std::strtoll(operand.c_str(), nullptr, 10);
            hasOccurrence = true;
        } else {
            return editFail("unknown option '" + arg + "'");
        }
    }
    const std::size_t operands = isSet ? 3 : 2;
    if (positional.size() != operands)
        return editUsage(1);
    // Colon-split path; a trailing "name@N" component (last one wins)
    // sets the occurrence unless --occurrence was given explicitly.
    std::vector<std::string> components;
    {
        std::size_t start = 0;
        const std::string &rawPath = positional[0];
        for (std::size_t i = 0; i <= rawPath.size(); i++) {
            if (i == rawPath.size() || rawPath[i] == ':') {
                components.push_back(rawPath.substr(start, i - start));
                start = i + 1;
            }
        }
    }
    if (components.empty() || (components.size() == 1 && components[0].empty()))
        return editFail("empty path");
    Value pathArray = Value::array();
    for (const std::string &component : components) {
        std::string name = component;
        const std::size_t at = component.rfind('@');
        if (at != std::string::npos && at + 1 < component.size()) {
            std::size_t digits = at + 1;
            if (component[digits] == '-')
                digits++;
            bool ok = digits < component.size();
            for (; digits < component.size(); digits++)
                ok = ok && component[digits] >= '0' && component[digits] <= '9';
            if (ok) {
                name = component.substr(0, at);
                occurrence = std::strtoll(component.c_str() + at + 1, nullptr, 10);
                hasOccurrence = true;
            }
        }
        pathArray.push(Value(name));
    }
    if (scope == "monitor" && !hasOutput)
        return editFail("--output is required when --scope is monitor");
    const std::string file = expandEditPath(positional.back());
    Value opts = Value::object();
    opts.set("scope", scope);
    if (hasOutput)
        opts.set("output", output);
    if (hasOccurrence)
        opts.set("occurrence", Value(static_cast<int64_t>(occurrence)));
    // The daemon does the file access, so get and set share its locking.
    if (!isSet) {
        const Reply reply = in.send("hypr", "file.get", object({{"file", file}, {"path", pathArray}, {"opts", opts}}));
        if (!reply.ok)
            return editFail(reply.error.empty() ? "get failed" : reply.error);
        const Value *value = reply.result.find("value");
        std::printf("%s\n", value != nullptr ? editScalarLine(*value).c_str() : "undefined");
        std::fflush(stdout);
        return 0;
    }
    const Reply reply = in.send("hypr", "file.set",
                                object({{"file", file}, {"path", pathArray}, {"opts", opts}, {"value", inferEditValue(positional[1])}}));
    if (!reply.ok)
        return editFail(reply.error.empty() ? "edit failed" : reply.error);
    std::printf("%s\n", file.c_str());
    std::fflush(stdout);
    return 0;
}

// revision.json first (the authoritative counter), the publication
// when no revision file exists yet.
void fallbackRevision(const Paths &paths, const SettingsPublication &pub, uint64_t *revision, std::string *epoch)
{
    const Value doc = readJsonObject(paths.revisionFile);
    *revision = doc["revision"].toUint64();
    *epoch = doc["epoch"].toString();
    if (*revision == 0 && pub.valid) {
        *revision = pub.revision;
        *epoch = pub.epoch;
    }
}

Group settingsGroup()
{
    Group g{"settings", "Read and change Vibranium settings",
            "Read and change settings.json through the catalog. `settings get` answers the catalog-resolved "
            "value; for the effective cursor pair use `cursor get`.",
            {}};
    g.commands.push_back({{"get"}, "KEY", "Print one resolved value", [](Invocation &in) {
                              const std::string key = in.arg(0);
                              if (key.empty())
                                  return in.invalid("get needs a key", key);
                              const SettingsPublication pub = readSettingsPublication(in.paths());
                              if (pub.valid) {
                                  const Value *value = pub.values.find(key);
                                  if (value == nullptr)
                                      return in.invalid("unknown option", key);
                                  return in.print(
                                      pubReply(pub.revision, pub.epoch, object({{"key", key}, {"value", *value}})));
                              }
                              return in.sendAndPrint("settings", "get", object({{"key", key}}));
                          }});
    g.commands.push_back({{"dump"}, "", "Print every resolved value", [](Invocation &in) {
                              const SettingsPublication pub = readSettingsPublication(in.paths());
                              if (pub.valid)
                                  return in.print(pubReply(pub.revision, pub.epoch, pub.values));
                              return in.sendAndPrint("settings", "dump", Value::object());
                          }});
    g.commands.push_back({{"set"}, "KEY", "Set KEY to the JSON value on stdin", [](Invocation &in) {
                              const std::string key = in.arg(0);
                              if (key.empty())
                                  return in.invalid("set needs a key", key);
                              Value value;
                              std::string error;
                              if (!in.readStdin(&value, &error))
                                  return in.invalid(error, key);
                              return in.sendAndPrint("settings", "set", object({{"key", key}, {"value", value}}));
                          }});
    for (const char *verb : {"toggle", "reset"}) {
        g.commands.push_back({{verb}, "KEY",
                              std::string(verb) == "toggle" ? "Flip a boolean KEY" : "Reset KEY to its default",
                              [verb](Invocation &in) {
                                  const std::string key = in.arg(0);
                                  if (key.empty())
                                      return in.invalid("verb needs a key", key);
                                  return in.sendAndPrint("settings", verb, object({{"key", key}}));
                              }});
    }
    g.commands.push_back({{"transact"}, "", "Apply {\"expectedRevision\":N,\"ops\":[...]} from stdin",
                          [](Invocation &in) {
                              Value value;
                              std::string error;
                              if (!in.readStdin(&value, &error))
                                  return in.invalid(error);
                              if (!value.isObject())
                                  return in.invalid("transact stdin must be an object");
                              if (!value["ops"].isArray())
                                  return in.invalid("transact needs an ops array");
                              return in.sendAndPrint("settings", "transact", value);
                          }});
    return g;
}

Group envGroup()
{
    Group g{"env", "Ensure or re-render settings.env", "Ensure or re-render the generated settings.env file.", {}};
    g.commands.push_back({{"ensure"}, "", "Render settings.env only when it is missing", [](Invocation &in) {
                              // Shell-free presence fast path: no lock, no
                              // catalog (vb-lib-core runs this per login).
                              if (::access(in.paths().envFile.c_str(), R_OK) == 0) {
                                  uint64_t revision = 0;
                                  std::string epoch;
                                  fallbackRevision(in.paths(), readSettingsPublication(in.paths()), &revision, &epoch);
                                  return in.print(pubReply(revision, epoch,
                                                           object({{"ensured", false},
                                                                   {"present", true},
                                                                   {"path", in.paths().envFile}})));
                              }
                              return in.sendAndPrint("env", "ensure", Value::object());
                          }});
    g.commands.push_back({{"render"}, "", "Re-render settings.env", noBody("env", "render")});
    return g;
}

Group daemonGroup()
{
    Group g{"daemon", "Daemon lifeness actions",
            "Ask the resident daemon (or, without one, its publications) for liveness.", {}};
    g.commands.push_back({{"ping"}, "", "Liveness of the resident or the publications", [](Invocation &in) {
                              Reply reply;
                              if (in.ask("daemon", "ping", Value::object(), &reply))
                                  return in.print(reply);
                              const SettingsPublication pub = readSettingsPublication(in.paths());
                              if (pub.valid)
                                  return in.print(pubReply(
                                      pub.revision, pub.epoch,
                                      object({{"pong", true}, {"running", false}, {"via", "publication"}})));
                              return in.print(makeReply(false, "unavailable", "daemon not running"));
                          }});
    for (const char *verb : {"status", "revision"}) {
        g.commands.push_back(
            {{verb}, "", std::string(verb) == "status" ? "Resident state and fault" : "Current revision and epoch",
             [verb](Invocation &in) {
                 const bool wantRevision = std::string(verb) == "revision";
                 Reply reply;
                 if (in.ask("daemon", verb, Value::object(), &reply)) {
                     if (wantRevision)
                         reply.result = object({{"revision", reply.revision}, {"epoch", reply.epoch}});
                     return in.print(reply);
                 }
                 const SettingsPublication pub = readSettingsPublication(in.paths());
                 uint64_t revision = 0;
                 std::string epoch;
                 fallbackRevision(in.paths(), pub, &revision, &epoch);
                 Value result = object({{"running", false}, {"fault", pub.valid ? pub.fault : std::string()}});
                 if (wantRevision) {
                     result.set("revision", revision);
                     result.set("epoch", epoch);
                 }
                 return in.print(pubReply(revision, epoch, std::move(result)));
             }});
    }
    return g;
}

Group hyprGroup()
{
    Group g{"hypr", "Read and change Hyprland options",
            "Hyprland options in the managed lua files under hyprland.conf.d.", {}};
    g.commands.push_back({{"get"}, "[KEY]", "Desired values (and observed ones)", [](Invocation &in) {
                              const std::string key = in.arg(0);
                              Value pub;
                              uint64_t revision = 0;
                              std::string epoch;
                              if (readManifestPub(in.paths(), "hypr.pub.json", &pub, &revision, &epoch)
                                  && !pub["desired"].empty()) {
                                  const Value &desired = pub["desired"];
                                  // Short forms (`animations.enabled`, the lua path)
                                  // resolve against the published full keys; anything
                                  // unresolved falls through to the domain, which
                                  // resolves by option path or rejects it.
                                  std::string resolved = key;
                                  if (!key.empty() && !desired.contains(key)) {
                                      resolved.clear();
                                      const std::string prefixed = "hypr." + key;
                                      const std::string suffix = "." + key;
                                      for (const auto &member : desired.members()) {
                                          if (member.first == prefixed || member.first.ends_with(suffix)) {
                                              if (!resolved.empty()) {
                                                  resolved.clear();
                                                  break; // ambiguous short form
                                              }
                                              resolved = member.first;
                                          }
                                      }
                                  }
                                  if (key.empty() || !resolved.empty()) {
                                      Value result = Value::object();
                                      if (key.empty()) {
                                          result.set("desired", desired);
                                          result.set("observed", pub["observed"]);
                                          result.set("observedRevision", pub["observedRevision"]);
                                          result.set("instance", pub["instance"]);
                                      } else {
                                          result.set("key", resolved);
                                          result.set("value", desired[resolved]);
                                          if (const Value *seen = pub["observed"].find(resolved))
                                              result.set("observed", *seen);
                                      }
                                      return in.print(pubReply(revision, epoch, std::move(result)));
                                  }
                              }
                              Value body = Value::object();
                              if (!key.empty())
                                  body.set("key", key);
                              return in.sendAndPrint("hypr", "get", body);
                          }});
    g.commands.push_back({{"set"}, "", "Apply set/toggle/reset ops (JSON on stdin)", [](Invocation &in) {
                              Value value;
                              std::string error;
                              if (!in.readStdin(&value, &error))
                                  return in.invalid(error);
                              Value body = value.isObject() && value.contains("ops") ? value : object({{"ops", value}});
                              return in.sendAndPrint("hypr", "set", body);
                          }});
    g.commands.push_back({{"observe"}, "", "Record compositor values {instance,forRevision,values}, or fetch them live (no stdin)",
                          [](Invocation &in) {
                              if (::isatty(STDIN_FILENO))
                                  return in.sendAndPrint("hypr", "observe", Value::object());
                              Value value;
                              std::string error;
                              if (!in.readStdin(&value, &error))
                                  return in.invalid(error);
                              if (value.isNull())
                                  value = Value::object();
                              if (!value.isObject())
                                  return in.invalid("observe stdin must be an object");
                              return in.sendAndPrint("hypr", "observe", value);
                          }});
    g.commands.push_back({{"preset"}, "NAME", "Switch the animation preset",
                          oneArg("hypr", "preset", "name", "preset needs a name")});
    g.commands.push_back({{"smartgaps"}, "on|off", "Toggle smart gaps", [](Invocation &in) {
                              const std::string mode = in.arg(0);
                              if (mode != "on" && mode != "off")
                                  return in.invalid("smartgaps needs on or off");
                              return in.sendAndPrint("hypr", "smartgaps", object({{"on", mode == "on"}}));
                          }});
    g.commands.push_back({{"reload"}, "", "Reload the compositor config over IPC", noBody("hypr", "reload")});
    // Bare `hypr edit` is the old editor CLI's argv[0] surface: usage
    // on no/unknown mode, help on -h/--help (the one-line contract).
    g.commands.push_back({{"edit"}, "", "File editor entry (get/set subcommands; one-line contract)",
                          [](Invocation &in) {
                              if (in.argCount() == 0)
                                  return editUsage(1);
                              const std::string mode = in.arg(0);
                              if (mode == "-h" || mode == "--help")
                                  return editUsage(0);
                              return editFail("unknown mode '" + mode + "', expected 'get' or 'set'");
                          }});
    g.commands.push_back({{"edit", "get"}, "<path> <file> [options]",
                          "Read one hl.config/hl.monitor value from a file (one-line contract)",
                          [](Invocation &in) { return editFileRun(in, false); }});
    g.commands.push_back({{"edit", "set"}, "<path> <value> <file> [options]",
                          "Write one hl.config/hl.monitor value in a file (one-line contract)",
                          [](Invocation &in) { return editFileRun(in, true); }});
    return g;
}

Group cursorGroup()
{
    Group g{"cursor", "Set cursor theme and size", "The cursor theme/size pair.", {}};
    g.commands.push_back({{"get"}, "[--rescan]", "Effective pair plus every discovered theme", [](Invocation &in) {
                              const bool rescan = in.hasFlag("--rescan");
                              Value pub;
                              uint64_t revision = 0;
                              std::string epoch;
                              if (!rescan && readManifestPub(in.paths(), "misc.pub.json", &pub, &revision, &epoch))
                                  return in.print(pubReply(revision, epoch,
                                                           object({{"cursor", pub["cursor"]},
                                                                   {"cursorPairs", pub["cursorPairs"]}})));
                              return in.sendAndPrint("misc", "cursor.get", object({{"rescan", rescan}}));
                          }});
    g.commands.push_back({{"set"}, "", "Set the pair from stdin {\"theme\":T,\"size\":N}",
                          stdinObject("misc", "cursor.set", "cursor set stdin must be an object")});
    g.commands.push_back({{"apply"}, "", "Re-apply the effective pair to the system",
                          noBody("misc", "cursor.apply")});
    return g;
}

Group fontGroup()
{
    Group g{"font", "Set fonts", "The UI font.", {}};
    g.commands.push_back({{"get"}, "", "Effective font and installed faces", [](Invocation &in) {
                              Value pub;
                              uint64_t revision = 0;
                              std::string epoch;
                              if (readManifestPub(in.paths(), "misc.pub.json", &pub, &revision, &epoch)
                                  && !pub["fonts"].empty())
                                  return in.print(pubReply(revision, epoch,
                                                           object({{"font", pub["font"]}, {"fonts", pub["fonts"]}})));
                              return in.sendAndPrint("misc", "font.get", Value::object());
                          }});
    g.commands.push_back({{"observe"}, "", "Record the gsettings font {\"rank\":0,\"value\":V}",
                          stdinObject("misc", "font.observe", "font observe stdin must be an object")});
    return g;
}

Group themeGroup()
{
    Group g{"theme", "Get and set themes", "Sealed theme generations. commit reads its JSON body from stdin.",
            {}};
    g.commands.push_back({{"commit"}, "", "Render and switch to {\"folder\",\"source\",...}",
                          stdinObject("theme", "commit", "theme commit stdin must be an object")});
    g.commands.push_back({{"render"}, "<subs> <outmap> <template>...",
                          "Render template files through the C++ template engine", [](Invocation &in) {
                              if (in.argCount() < 3)
                                  return in.invalid("theme render needs <subs> <outmap> and at least one template");
                              Value templates = Value::array();
                              for (std::size_t i = 2; i < in.argCount(); i++)
                                  templates.push(in.arg(i));
                              return in.sendAndPrint("theme", "render",
                                                     object({{"subsFile", in.arg(0)},
                                                             {"outmapFile", in.arg(1)},
                                                             {"templates", std::move(templates)}}));
                          }});
    g.commands.push_back({{"list"}, "", "Available themes and generations", noBody("theme", "list")});
    g.commands.push_back({{"current"}, "", "The active generation", [](Invocation &in) {
                              Value pub;
                              uint64_t revision = 0;
                              std::string epoch;
                              if (readManifestPub(in.paths(), "theme.pub.json", &pub, &revision, &epoch)
                                  && pub.contains("generation")) {
                                  const std::string &generation = pub["generation"].toString();
                                  return in.print(pubReply(
                                      revision, epoch,
                                      object({{"generation", pub["generation"]},
                                              {"folder", pub["folder"]},
                                              {"isLight", pub["isLight"]},
                                              {"path", generation.empty()
                                                           ? std::string()
                                                           : in.paths().themeGenerationsDir + "/" + generation}})));
                              }
                              return in.sendAndPrint("theme", "current", Value::object());
                          }});
    return g;
}

Group wallpaperGroup()
{
    Group g{"wallpaper", "Get and set wallpapers",
            "Wallpaper inventory and selection per theme. KEY is <theme>/<file>.", {}};
    g.commands.push_back({{"get"}, "[--reconcile]", "Current wallpaper and inventory", [](Invocation &in) {
                              const bool reconcile = in.hasFlag("--reconcile");
                              Value pub;
                              uint64_t revision = 0;
                              std::string epoch;
                              if (!reconcile
                                  && readManifestPub(in.paths(), "wallpaper.pub.json", &pub, &revision, &epoch))
                                  return in.print(pubReply(revision, epoch,
                                                           object({{"theme", pub["theme"]},
                                                                   {"current", pub["current"]},
                                                                   {"inventory", pub["inventory"]},
                                                                   {"hidden", pub["hidden"]},
                                                                   {"fault", pub["fault"]}})));
                              return in.sendAndPrint("wallpaper", "get", object({{"reconcile", reconcile}}));
                          }});
    g.commands.push_back({{"step"}, "+1|-1", "Next or previous image", [](Invocation &in) {
                              const std::string a = in.arg(0);
                              if (a != "+1" && a != "1" && a != "-1")
                                  return in.invalid("step needs +1 or -1");
                              return in.sendAndPrint("wallpaper", "step", object({{"delta", a == "-1" ? -1 : 1}}));
                          }});
    g.commands.push_back({{"set"}, "PATH", "Select an image (imported when outside the theme)",
                          oneArg("wallpaper", "set", "path", "verb needs a path", true)});
    g.commands.push_back({{"import"}, "PATH", "Copy an image into the user theme",
                          oneArg("wallpaper", "import", "path", "verb needs a path", true)});
    g.commands.push_back(
        {{"hide"}, "KEY", "Hide an image from the inventory", oneArg("wallpaper", "hide", "key", "verb needs a key")});
    g.commands.push_back({{"restore"}, "KEY", "Undo a hide", oneArg("wallpaper", "restore", "key", "verb needs a key")});
    g.commands.push_back({{"restore-all"}, "", "Undo every hide", noBody("wallpaper", "restore-all")});
    g.commands.push_back({{"remove"}, "KEY", "Delete a user image (hide a built-in one)",
                          oneArg("wallpaper", "remove", "key", "verb needs a key")});
    g.commands.push_back({{"purge-theme"}, "NAME", "Drop a theme's pointer and hidden entries",
                          oneArg("wallpaper", "purge-theme", "theme", "purge-theme needs a theme name")});
    return g;
}

} // namespace

const std::vector<Group> &groups()
{
    static const std::vector<Group> table{settingsGroup(), envGroup(),   daemonGroup(), cursorGroup(),
                                          fontGroup(),     hyprGroup(),  themeGroup(),  wallpaperGroup()};
    return table;
}

} // namespace vb::cli
