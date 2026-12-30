// vibranium native unit suite: domain transactions, preservation,
// last-good on malformed input, env golden, hypr/misc/theme/wallpaper
// semantics, shadow mode, adoption, and the SettingsLib/HyprlandEditor
// parity corpus (tests/shell/suites/native/fixtures/vibranium-parity).
//
// Prints "<n> checks, <m> failed" (the native-unit wrapper contract);
// exit status 0 only when nothing failed.

#include "golden.h"

#include "core/env.h"
#include "core/fs.h"
#include "core/hyprland_ipc.h"
#include "core/json.h"
#include "core/lock.h"
#include "core/regex.h"
#include "core/sha256.h"
#include "core/text.h"
#include "domains/hypr/hypr_domain.h"
#include "domains/hypr/hypreditor.h"
#include "domains/misc/cursor.h"
#include "domains/misc/misc_domain.h"
#include "domains/settings/settings_domain.h"
#include "domains/settings/settingslib.h"
#include "domains/theme/template.h"
#include "domains/theme/theme_domain.h"
#include "domains/wallpaper/wallpaper_domain.h"
#include "store/publication.h"
#include "store/store.h"

#include "vb/paths/paths.h"

#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <poll.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#include <dbus/dbus.h>
#include <gio/gio.h>

using namespace vb;
using json::Value;

namespace {

int gChecks = 0;
int gFailed = 0;

void check(bool condition, const std::string &label)
{
    gChecks++;
    if (!condition) {
        gFailed++;
        std::printf("FAIL %s\n", label.c_str());
    }
}

std::string repoRoot()
{
    const std::string fromEnv = env::get("VIBRANIUM");
    if (!fromEnv.empty() && fs::exists(fromEnv + "/shell/common/settings/catalog.jsonc"))
        return fromEnv;
    std::string dir = fs::parentDir(fs::readLink("/proc/self/exe"));
    for (int i = 0; i < 10 && !dir.empty(); i++) {
        if (fs::exists(dir + "/shell/common/settings/catalog.jsonc"))
            return dir;
        const std::string parent = fs::parentDir(dir);
        if (parent == dir)
            break;
        dir = parent;
    }
    return fromEnv;
}

std::string readText(const std::string &path)
{
    return fs::readFile(path);
}

void writeText(const std::string &path, const std::string &content)
{
    fs::makePath(fs::parentDir(path));
    fs::writeAtomic(path, content);
}

Value readObject(const std::string &path)
{
    return readJsonObject(path);
}

Value obj(std::initializer_list<std::pair<const char *, Value>> members)
{
    Value out = Value::object();
    for (const auto &[key, value] : members)
        out.set(key, value);
    return out;
}

Value arr(std::initializer_list<Value> items)
{
    return Value::array(std::vector<Value>(items));
}

Value opSet(const std::string &key, Value value)
{
    return obj({{"op", "set"}, {"key", key}, {"value", std::move(value)}});
}

bool contains(const std::string &haystack, const std::string &needle)
{
    return haystack.find(needle) != std::string::npos;
}

bool arrayHas(const Value &array, const std::string &needle)
{
    for (const Value &item : array.items()) {
        if (item.isString() && item.str() == needle)
            return true;
    }
    return false;
}

template <typename Fn>
auto withLock(Store &store, Fn &&fn) -> decltype(fn())
{
    LockHandle lock;
    check(lock.tryAcquire(store.paths().lockFile), "lock acquired");
    auto result = fn();
    lock.release();
    return result;
}

void wipe(const std::string &base)
{
    for (const char *dir : {"/config", "/state", "/run"}) {
        // Sealed generations need write permission back before removal.
        const std::string path = base + dir;
        std::string command = "chmod -R u+w '" + path + "' 2>/dev/null";
        if (std::system(command.c_str()) != 0) {
        }
        fs::removeTree(path);
    }
}

// Wire-format comparison: sorted keys on both sides.
std::string wire(const Value &value)
{
    return json::dump(value);
}

std::string xcursorBytes(const std::vector<int> &sizes)
{
    std::string bytes = "Xcur";
    const auto u32 = [&bytes](uint32_t v) {
        for (int i = 0; i < 4; i++)
            bytes += static_cast<char>((v >> (8 * i)) & 0xff);
    };
    u32(16);
    u32(0x00010000);
    u32(static_cast<uint32_t>(sizes.size()));
    for (const int size : sizes) {
        u32(0xfffd0002u);
        u32(static_cast<uint32_t>(size));
        u32(0);
    }
    return bytes;
}

void writeCursorTheme(const std::string &root, const std::string &folder, const std::string &display,
                      const std::vector<int> &sizes)
{
    const std::string themeDir = root + "/" + folder;
    if (!display.empty())
        writeText(themeDir + "/index.theme", "[Icon Theme]\nName=" + display + "\n");
    writeText(themeDir + "/cursors/default", xcursorBytes(sizes));
}

Paths themePathsFor(const std::string &vbThemeHome)
{
    Paths p = resolvePaths();
    p.vibraniumHome = vbThemeHome;
    p.officialThemesDir = vbThemeHome + "/themes";
    p.defaultThemedDir = vbThemeHome + "/default/themed";
    return p;
}

struct FakeHypr {
    std::string requestsFile;
    pid_t pid = -1;

    bool start(const std::string &instanceDir, int count, const std::string &reply)
    {
        fs::makePath(instanceDir);
        const std::string path = instanceDir + "/.socket.sock";
        fs::removeFile(path);
        requestsFile = instanceDir + "/requests.txt";
        fs::removeFile(requestsFile);
        const int srv = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
        if (srv < 0)
            return false;
        sockaddr_un addr{};
        addr.sun_family = AF_UNIX;
        if (path.size() >= sizeof(addr.sun_path)) {
            ::close(srv);
            return false;
        }
        std::memcpy(addr.sun_path, path.c_str(), path.size() + 1);
        if (::bind(srv, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) != 0 || ::listen(srv, 4) != 0) {
            ::close(srv);
            return false;
        }
        pid = ::fork();
        if (pid == 0) {
            for (int i = 0; i < count; ++i) {
                pollfd pfd{};
                pfd.fd = srv;
                pfd.events = POLLIN;
                if (::poll(&pfd, 1, 3000) <= 0)
                    ::_exit(2);
                const int conn = ::accept(srv, nullptr, nullptr);
                if (conn < 0)
                    ::_exit(3);
                timeval tv{};
                tv.tv_sec = 2;
                ::setsockopt(conn, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
                char buf[4096];
                ssize_t n = ::recv(conn, buf, sizeof(buf) - 1, 0);
                if (n < 0)
                    n = 0;
                fs::writeAtomic(requestsFile, fs::readFile(requestsFile) + std::string(buf, static_cast<std::size_t>(n)) + "\n");
                std::size_t off = 0;
                while (off < reply.size()) {
                    const ssize_t w = ::send(conn, reply.data() + off, reply.size() - off, MSG_NOSIGNAL);
                    if (w <= 0)
                        break;
                    off += static_cast<std::size_t>(w);
                }
                ::close(conn);
            }
            ::close(srv);
            ::_exit(0);
        }
        ::close(srv);
        return pid > 0;
    }

    bool finish()
    {
        if (pid <= 0)
            return false;
        int status = 0;
        ::waitpid(pid, &status, 0);
        pid = -1;
        return WIFEXITED(status) && WEXITSTATUS(status) == 0;
    }
};

struct PrivateBus {
    std::string address;
    pid_t pid = -1;
};

bool startPrivateBus(PrivateBus *bus)
{
    FILE *pipe = ::popen("dbus-daemon --session --fork --print-address=1 --print-pid=1 2>/dev/null", "r");
    if (pipe == nullptr)
        return false;
    char address[1024] = {};
    char pidText[128] = {};
    const bool ok = ::fgets(address, sizeof(address), pipe) != nullptr
        && ::fgets(pidText, sizeof(pidText), pipe) != nullptr;
    ::pclose(pipe);
    if (!ok)
        return false;
    for (char *p = address; *p != '\0'; ++p) {
        if (*p == '\n' || *p == '\r') {
            *p = '\0';
            break;
        }
    }
    bus->address = address;
    bus->pid = static_cast<pid_t>(std::atoi(pidText));
    return !bus->address.empty() && bus->pid > 0;
}

void stopPrivateBus(PrivateBus &bus)
{
    if (bus.pid > 0)
        ::kill(bus.pid, SIGTERM);
    bus.pid = -1;
}

struct FakeSystemd {
    pid_t pid = -1;

    bool start(const std::string &recordFile)
    {
        fs::removeFile(recordFile);
        int pipeFds[2] = {-1, -1};
        if (::pipe(pipeFds) != 0)
            return false;
        pid = ::fork();
        if (pid == 0) {
            ::close(pipeFds[0]);
            DBusError error;
            dbus_error_init(&error);
            DBusConnection *conn = dbus_bus_get_private(DBUS_BUS_SESSION, &error);
            if (conn == nullptr)
                ::_exit(1);
            dbus_connection_set_exit_on_disconnect(conn, FALSE);
            const int rc = dbus_bus_request_name(conn, "org.freedesktop.systemd1", DBUS_NAME_FLAG_DO_NOT_QUEUE, &error);
            if (rc != DBUS_REQUEST_NAME_REPLY_PRIMARY_OWNER)
                ::_exit(2);
            const char ready = '1';
            if (::write(pipeFds[1], &ready, 1) != 1)
                ::_exit(3);
            ::close(pipeFds[1]);
            for (;;) {
                dbus_connection_read_write(conn, 100);
                if (!dbus_connection_get_is_connected(conn))
                    break;
                DBusMessage *message = nullptr;
                while ((message = dbus_connection_pop_message(conn)) != nullptr) {
                    if (dbus_message_is_method_call(message, "org.freedesktop.systemd1.Manager", "SetEnvironment")) {
                        std::string joined;
                        DBusMessageIter it;
                        if (dbus_message_iter_init(message, &it)
                            && dbus_message_iter_get_arg_type(&it) == DBUS_TYPE_ARRAY) {
                            DBusMessageIter array;
                            dbus_message_iter_recurse(&it, &array);
                            while (dbus_message_iter_get_arg_type(&array) == DBUS_TYPE_STRING) {
                                const char *value = nullptr;
                                dbus_message_iter_get_basic(&array, &value);
                                if (value != nullptr) {
                                    if (!joined.empty())
                                        joined += "\n";
                                    joined += value;
                                }
                                dbus_message_iter_next(&array);
                            }
                        }
                        fs::writeAtomic(recordFile, joined + "\n");
                    }
                    if (dbus_message_get_type(message) == DBUS_MESSAGE_TYPE_METHOD_CALL) {
                        DBusMessage *reply = dbus_message_new_method_return(message);
                        if (reply != nullptr) {
                            dbus_connection_send(conn, reply, nullptr);
                            dbus_connection_flush(conn);
                            dbus_message_unref(reply);
                        }
                    }
                    dbus_message_unref(message);
                }
            }
            ::_exit(0);
        }
        ::close(pipeFds[1]);
        char ready = 0;
        const ssize_t n = ::read(pipeFds[0], &ready, 1);
        ::close(pipeFds[0]);
        if (n != 1) {
            if (pid > 0) {
                ::waitpid(pid, nullptr, 0);
                pid = -1;
            }
            return false;
        }
        return true;
    }

    void stop()
    {
        if (pid > 0)
            ::kill(pid, SIGTERM);
        if (pid > 0)
            ::waitpid(pid, nullptr, 0);
        pid = -1;
    }
};

} // namespace

int main()
{
    char tmpl[] = "/tmp/vibranium-unit.XXXXXX";
    const char *made = ::mkdtemp(tmpl);
    check(made != nullptr, "temp root created");
    if (made == nullptr) {
        std::printf("%d checks, %d failed\n", gChecks, gFailed);
        return 1;
    }
    const std::string base = made;
    const std::string repo = repoRoot();
    const auto setRoots = [&](const std::string &root) {
        ::setenv("HOME", (root + "/home").c_str(), 1);
        ::setenv("XDG_CONFIG_HOME", (root + "/config").c_str(), 1);
        ::setenv("XDG_RUNTIME_DIR", (root + "/run").c_str(), 1);
        ::setenv("VIBRANIUM_RUNTIME", (root + "/run/vibranium").c_str(), 1);
        ::setenv("VIBRANIUM_STATE", (root + "/state").c_str(), 1);
    };
    setRoots(base);
    ::setenv("XDG_DATA_HOME", (base + "/home/.local/share").c_str(), 1);
    PrivateBus testBus;
    const bool testBusOk = startPrivateBus(&testBus);
    check(testBusOk, "private session bus started for the unit binary");
    if (testBusOk)
        ::setenv("DBUS_SESSION_BUS_ADDRESS", testBus.address.c_str(), 1);
    ::setenv("GSETTINGS_BACKEND", "memory", 1);
    // Never inherit a resident daemon's test seams or overrides.
    for (const char *name : {"VB_TEST_CRASH_AT", "VB_VIBRANIUM_DEBUG",
                             "VB_VIBRANIUM_HOME", "VB_VIBRANIUM_CATALOG",
                             "VB_VIBRANIUM_SETTINGS_FILE", "VB_VIBRANIUM_ENV_FILE",
                             "VB_VIBRANIUM_HYPR_DIR"})
        ::unsetenv(name);
    ::setenv("VB_VIBRANIUM_HOME", repo.c_str(), 1);
    {
        // The daemon's shared fields and vb::paths agree for a table of
        // environments; VB_VIBRANIUM_HOME is a daemon-only data override
        // and is cleared while comparing the shared fields.
        struct Row {
            const char *label;
            const char *home;
            const char *config;
            const char *state;
            const char *cache;
            const char *data;
            const char *runtime;
            const char *vibState;
            const char *vibRuntime;
            const char *vibCache;
        };
        const Row rows[] = {
            {"defaults", "/home/parity", nullptr, nullptr, nullptr, nullptr, nullptr,
             nullptr, nullptr, nullptr},
            {"xdg", "/home/parity", "/cfg", "/state", "/cache", "/data", "/run/user/1000",
             nullptr, nullptr, nullptr},
            {"overrides", "/home/parity", "/cfg", "/state", "/cache", "/data", "/run/user/1000",
             "/explicit/state", "/explicit/runtime", "/explicit/cache"},
            {"relative-runtime", "/home/parity", "/cfg", "/state", "/cache", "/data", "relative/run",
             nullptr, nullptr, nullptr},
            {"missing-runtime", "/home/parity", nullptr, nullptr, nullptr, nullptr, nullptr,
             nullptr, nullptr, nullptr},
        };
        const auto set = [](const char *name, const char *value) {
            if (value == nullptr)
                ::unsetenv(name);
            else
                ::setenv(name, value, 1);
        };
        ::unsetenv("VB_VIBRANIUM_HOME");
        for (const Row &row : rows) {
            set("HOME", row.home);
            set("XDG_CONFIG_HOME", row.config);
            set("XDG_STATE_HOME", row.state);
            set("XDG_CACHE_HOME", row.cache);
            set("XDG_DATA_HOME", row.data);
            set("XDG_RUNTIME_DIR", row.runtime);
            set("VIBRANIUM_STATE", row.vibState);
            set("VIBRANIUM_RUNTIME", row.vibRuntime);
            set("VIBRANIUM_CACHE", row.vibCache);
            const Paths daemon = resolvePaths();
            check(daemon.runtimeDir == vb::paths::vibraniumRuntime(),
                  std::string("paths parity runtime ") + row.label);
            check(daemon.stateDir == vb::paths::vibraniumState(),
                  std::string("paths parity state ") + row.label);
            check(daemon.configHome == vb::paths::configHome(),
                  std::string("paths parity config ") + row.label);
            check(daemon.vibraniumHome == vb::paths::asset(""),
                  std::string("paths parity generation ") + row.label);
            check(daemon.settingsFile == daemon.configHome + "/vibranium/settings.json",
                  std::string("paths parity settings file ") + row.label);
        }
        set("HOME", (base + "/home").c_str());
        set("XDG_CONFIG_HOME", (base + "/config").c_str());
        set("XDG_STATE_HOME", nullptr);
        set("XDG_CACHE_HOME", nullptr);
        set("XDG_DATA_HOME", (base + "/home/.local/share").c_str());
        set("XDG_RUNTIME_DIR", (base + "/run").c_str());
        set("VIBRANIUM_STATE", (base + "/state").c_str());
        set("VIBRANIUM_RUNTIME", (base + "/run/vibranium").c_str());
        set("VIBRANIUM_CACHE", nullptr);
        ::setenv("VB_VIBRANIUM_HOME", repo.c_str(), 1);
    }

    const Paths paths = resolvePaths();
    const std::string settingsFile = paths.settingsFile;
    const auto freshStore = [] { return std::make_unique<Store>(resolvePaths()); };
    const auto settingsTx = [](Store &store, uint64_t expected, Value ops) {
        return withLock(store, [&] { return store.settings().transactLocked(expected, ops); });
    };

    // --- set, toggle, reset and the default-prune rule -----------------
    {
        wipe(base);
        auto store = freshStore();
        writeText(settingsFile, "{}\n");
        Reply reply = settingsTx(*store, 0, arr({opSet("shell.wallpaper.enabled", false)}));
        check(reply.ok && reply.revision == 1, "set commits at revision 1");
        check(readObject(settingsFile)["shell"]["wallpaper"]["enabled"].toBool(true) == false, "set false persisted");
        reply = settingsTx(*store, 0, arr({obj({{"op", "toggle"}, {"key", "shell.wallpaper.enabled"}})}));
        check(reply.ok, "toggle commits");
        check(!contains(readText(settingsFile), "\"enabled\": false"), "toggle back to default prunes the override");
        check(reply.result["values"]["shell.wallpaper.enabled"].toBool(false) == true,
              "effective value is the default after toggle");
        reply = settingsTx(*store, 0, arr({opSet("shell.wallpaper.enabled", false)}));
        check(reply.ok, "set false again commits");
        reply = settingsTx(*store, 0, arr({obj({{"op", "reset"}, {"key", "shell.wallpaper.enabled"}})}));
        check(reply.ok, "reset commits");
        check(!contains(readText(settingsFile), "false"), "reset removes the false leaf");
    }

    // --- conditional transactions and conflicts -------------------------
    {
        wipe(base);
        auto store = freshStore();
        writeText(settingsFile, "{}\n");
        const Reply first = settingsTx(*store, 0, arr({opSet("shell.idle.enabled", false)}));
        check(first.ok && first.revision == 1, "seed transaction at revision 1");
        const std::string before = readText(settingsFile);
        const Reply conflict =
            settingsTx(*store, 0, arr({opSet("shell.idle.enabled", true), opSet("shell.wallpaper.enabled", false)}));
        check(!conflict.ok && conflict.code == "invalid", "multi-key unconditional transaction rejected");
        check(readText(settingsFile) == before, "rejected transaction wrote nothing");
        const Reply winner =
            settingsTx(*store, first.revision, arr({opSet("shell.idle.enabled", true), opSet("BRIGHTNESS_STEP", 9)}));
        check(winner.ok && winner.revision == first.revision + 1, "conditional transaction commits");
        const Reply loser = settingsTx(*store, first.revision, arr({opSet("shell.idle.enabled", false)}));
        check(!loser.ok && loser.code == "conflict" && loser.exitCode == 3 && loser.revision == winner.revision,
              "stale expectedRevision conflicts with current revision");
        check(loser.result["expectedRevision"].toUint64() == first.revision,
              "conflict carries the expected revision");
    }

    // --- validation rejects the whole transaction ------------------------
    {
        auto store = freshStore();
        writeText(settingsFile, "{}\n");
        const std::string emptySha = sha256Hex(readText(settingsFile));
        Reply reply = settingsTx(*store, 0, arr({opSet("NOPE_KEY", 1)}));
        check(!reply.ok && reply.code == "invalid" && reply.key == "NOPE_KEY", "unknown option rejected with key");
        reply = settingsTx(*store, 0, arr({opSet("RECORDING_FPS", "fast")}));
        check(!reply.ok && reply.code == "invalid", "non-numeric int rejected");
        reply = settingsTx(*store, 0, arr({obj({{"op", "toggle"}, {"key", "RECORDING_FPS"}})}));
        check(!reply.ok && reply.code == "invalid", "toggle of a non-bool rejected");
        check(sha256Hex(readText(settingsFile)) == emptySha, "invalid transactions leave the file untouched");
    }

    // --- unknown-field preservation with original order ------------------
    {
        wipe(base);
        auto store = freshStore();
        writeText(settingsFile, "{\n"
                                "  \"options\": {\"RECORDING_FPS\": 30},\n"
                                "  \"shell\": {\n"
                                "    \"migration\": {\"x\": 1},\n"
                                "    \"customThing\": {\"a\": [1, 2]},\n"
                                "    \"wallpaper\": {\"enabled\": true}\n"
                                "  },\n"
                                "  \"wallpaper\": {\"rawSection\": {\"keep\": [1, 2, 3]}},\n"
                                "  \"foreignTop\": \"keepme\",\n"
                                "  \"zzz\": {\"last\": true}\n"
                                "}\n");
        bool allOk = true;
        for (int i = 0; i < 20; i++)
            allOk = settingsTx(*store, 0, arr({opSet("BRIGHTNESS_STEP", 5 + i)})).ok && allOk;
        check(allOk, "20 preservation transactions commit");
        const Value doc = readObject(settingsFile);
        check(doc["foreignTop"].toString() == "keepme", "foreign top-level key survives");
        check(doc["zzz"]["last"].toBool(false), "trailing foreign key survives");
        check(doc["wallpaper"]["rawSection"]["keep"].size() == 3, "raw wallpaper section survives");
        check(doc["shell"]["migration"]["x"].toInt() == 1, "shell.migration survives");
        check(doc["shell"]["customThing"]["a"].size() == 2, "foreign shell.* subtree survives");
        const std::string content = readText(settingsFile);
        const auto at = [&](const char *needle) { return content.find(needle); };
        check(at("\"options\"") < at("\"shell\"") && at("\"shell\"") < at("\"wallpaper\"")
                  && at("\"wallpaper\"") < at("\"foreignTop\"") && at("\"foreignTop\"") < at("\"zzz\""),
              "original top-level order preserved");
    }

    // --- env and composed goldens against the node projection ------------
    {
        wipe(base);
        auto store = freshStore();
        writeText(settingsFile, "{\n"
                                "  \"options\": {\n"
                                "    \"RECORDING_FPS\": 60,\n"
                                "    \"SEARCH_ENGINE\": \"test engine 'x'\"\n"
                                "  },\n"
                                "  \"shell\": {\n"
                                "    \"debug\": false\n"
                                "  },\n"
                                "  \"wallpaper\": {\n"
                                "    \"rawSection\": {\n"
                                "      \"keep\": [1, 2, 3]\n"
                                "    }\n"
                                "  },\n"
                                "  \"foreignTop\": \"keepme\"\n"
                                "}\n");
        const Reply reply = settingsTx(*store, 0, arr({opSet("RECORDING_FPS", 60)}));
        check(reply.ok, "golden transaction commits");
        check(readText(settingsFile) == kGoldenComposed, "composed settings.json matches the SettingsLib golden");
        check(readText(paths.envFile) == kGoldenEnv, "settings.env matches the renderEnv golden");
        fs::removeFile(paths.envFile);
        Reply ensure = withLock(*store, [&] { return store->settings().ensureEnvLocked(); });
        check(ensure.ok && ensure.result["ensured"].toBool(false), "env ensure recreates a missing file");
        check(readText(paths.envFile) == kGoldenEnv, "ensured env matches the golden");
        ensure = withLock(*store, [&] { return store->settings().ensureEnvLocked(); });
        check(ensure.ok && !ensure.result["ensured"].toBool(true), "env ensure is idempotent when present");
    }

    // --- malformed file: refuse writes, keep last-good publication -------
    {
        wipe(base);
        auto store = freshStore();
        writeText(settingsFile, "{}\n");
        const Reply good = settingsTx(*store, 0, arr({opSet("BRIGHTNESS_STEP", 7)}));
        check(good.ok, "pre-malformed transaction commits");
        const SettingsPublication pubGood = readSettingsPublication(paths);
        check(pubGood.valid && pubGood.values["BRIGHTNESS_STEP"].toInt() == 7, "publication carries the committed value");
        const std::string malformed = "{ not json\n";
        writeText(settingsFile, malformed);
        const Reply refused = settingsTx(*store, 0, arr({opSet("BRIGHTNESS_STEP", 9)}));
        check(!refused.ok && refused.code == "fault" && refused.exitCode == 4, "malformed file refuses writes with fault");
        check(readText(settingsFile) == malformed, "malformed file untouched by refused write");
        auto fresh = freshStore();
        const Reply read = settingsTx(*fresh, 0, arr({opSet("BRIGHTNESS_STEP", 3)}));
        check(!read.ok && read.code == "fault", "fresh store also refuses writes");
        const SettingsPublication pubFault = readSettingsPublication(paths);
        check(pubFault.valid && pubFault.fault == "malformed" && pubFault.values["BRIGHTNESS_STEP"].toInt() == 7,
              "publication keeps last-good values with malformed fault");
    }

    // --- grouped validators: night light pairs and idle timers -----------
    {
        wipe(base);
        auto store = freshStore();
        writeText(settingsFile, "{}\n");
        const Reply seedReply = settingsTx(*store, 0, arr({opSet("BRIGHTNESS_STEP", 5)}));
        check(seedReply.ok && seedReply.revision == 1, "night light seed transaction");
        Reply reply = settingsTx(*store, 0, arr({opSet("shell.nightLight.schedule.dayStart", "19:00")}));
        check(!reply.ok && reply.code == "invalid" && reply.key == "shell.nightLight.schedule.dayStart",
              "dayStart equal to nightStart rejected");
        reply = settingsTx(*store, 0,
                           arr({opSet("shell.nightLight.schedule.dayStart", "08:00"),
                                opSet("shell.nightLight.schedule.nightStart", "20:00")}));
        check(!reply.ok && reply.code == "invalid", "multi-key night light change needs a revision");
        reply = settingsTx(*store, store->revision(),
                           arr({opSet("shell.nightLight.schedule.dayStart", "08:00"),
                                opSet("shell.nightLight.schedule.nightStart", "20:00")}));
        check(reply.ok, "distinct day/night starts commit together");
        reply = settingsTx(*store, 0, arr({opSet("shell.nightLight.schedule.dayStart", "8 am")}));
        check(!reply.ok && reply.code == "invalid", "catalog pattern rejects a malformed time");

        store = freshStore();
        const Value goodTimers = arr({obj({{"minutes", 2}, {"action", "lock"}}),
                                      obj({{"seconds", 300},
                                           {"action", "command"},
                                           {"command", "true"},
                                           {"commandClass", "suspend"}})});
        reply = settingsTx(*store, 0, arr({opSet("shell.idle.timers", goodTimers)}));
        check(reply.ok, "idle timers commit");
        check(contains(readText(settingsFile), "\"seconds\": 120"), "minutes row canonicalized to seconds on write");
        const Value &idle = reply.result["idle"];
        check(idle["effective"].size() == 2 && idle["effective"].items()[0]["seconds"].toInt() == 120,
              "idle effective list is normalized");
        check(idle["raw"].isNull() || idle["raw"].isArray(), "idle raw block published");
        const Value badTimers = arr({obj({{"seconds", 300}, {"action", "lock"}}), obj({{"seconds", 100}, {"action", "suspend"}})});
        reply = settingsTx(*store, 0, arr({opSet("shell.idle.timers", badTimers)}));
        check(!reply.ok && reply.code == "invalid", "non-increasing idle timers rejected");
        reply = settingsTx(*store, 0, arr({opSet("shell.idle.timers", Value::array())}));
        check(reply.ok && reply.result["idle"]["effective"].empty(), "empty idle timer list is legal");
    }

    // --- setRaw through the raw-section path -------------------------------
    {
        wipe(base);
        auto store = freshStore();
        writeText(settingsFile, "{}\n");
        const Reply reply = settingsTx(
            *store, 0, arr({obj({{"op", "setRaw"}, {"section", "wallpaper"}, {"key", "custom"}, {"value", 42}})}));
        check(reply.ok, "setRaw commits");
        check(readObject(settingsFile)["shell"]["wallpaper"]["custom"].toInt() == 42, "setRaw lands under shell.<section>");
    }

    // --- hypr conflict semantics, preset, smart gaps ----------------------
    {
        wipe(base);
        const std::string hyprDir = base + "/config/hypr/hyprland.conf.d";
        const std::string lookFile = hyprDir + "/look-and-feel.lua";
        writeText(lookFile, "hl.config({\n"
                            "    general = {\n"
                            "        border_size = 2,\n"
                            "        gaps_in = 4,\n"
                            "    },\n"
                            "})\n");
        writeText(settingsFile, "{}\n");
        auto store = freshStore();
        const auto hyprSet = [&](Store &s, const std::string &key, Value value) {
            return withLock(s, [&] { return s.hypr().transactLocked(0, arr({opSet(key, std::move(value))})); });
        };
        const auto pending = [&] { return readObject(paths.pubFile("hypr"))["pendingObservation"]; };
        withLock(*store, [&] {
            const Reply baseline = store->hypr().getLocked("");
            return store->hypr().observeLocked(obj({{"instance", "inst-a"},
                                                    {"forRevision", baseline.revision},
                                                    {"values", Value::object()}}));
        });
        Reply reply = hyprSet(*store, "hypr.general.border_size", 5);
        check(reply.ok && reply.committedDomains == std::vector<std::string>{"hypr"},
              "hypr set commits in the hypr domain");
        check(contains(readText(lookFile), "border_size = 5"), "hypr edit rewrites only the addressed option");
        check(readObject(paths.pubFile("hypr"))["desired"]["hypr.general.border_size"].toInt() == 5,
              "hypr publication carries the desired value");
        check(json::equal(pending(), arr({"hypr.general.border_size"})), "only the changed border size awaits observation");

        writeText(lookFile, text::replaceAll(readText(lookFile), "gaps_in = 4", "gaps_in = 9"));
        reply = hyprSet(*store, "hypr.general.border_size", 7);
        check(reply.ok, "unrelated hand edit is not a conflict");
        const std::string afterUnrelated = readText(lookFile);
        check(contains(afterUnrelated, "border_size = 7") && contains(afterUnrelated, "gaps_in = 9"),
              "unrelated hand edit survives the transaction");
        const Value pendingAfterEdit = arr({"hypr.general.border_size", "hypr.general.gaps_in"});
        check(json::equal(pending(), pendingAfterEdit), "the transaction also marks the external edit pending");

        writeText(lookFile, text::replaceAll(afterUnrelated, "border_size = 7", "border_size = 11"));
        const std::string conflictBefore = readText(lookFile);
        reply = hyprSet(*store, "hypr.general.border_size", 3);
        check(!reply.ok && reply.code == "conflict" && reply.exitCode == 3, "same-path hand edit conflicts");
        check(reply.result["file"].toString() == "look-and-feel.lua" && reply.result["path"].toString() == "general.border_size"
                  && reply.result["disk"].toInt() == 11 && reply.result["desired"].toInt() == 7,
              "conflict reply carries file/path/disk/desired");
        check(readText(lookFile) == conflictBefore, "conflict writes nothing");
        check(json::equal(pending(), pendingAfterEdit), "file conflict preserves pending observation");

        auto fresh = freshStore();
        const Reply reseeded = hyprSet(*fresh, "hypr.general.border_size", 3);
        check(!reseeded.ok && reseeded.code == "conflict", "fresh store conflict baseline comes from the publication");
        check(json::equal(fresh->hypr().body()["pendingObservation"], pendingAfterEdit),
              "fresh store restores pending observation from the publication");
        fresh.reset();

        writeText(lookFile, text::replaceAll(conflictBefore, "border_size = 11", "border_size = 7"));
        reply = withLock(*store, [&] { return store->dispatchLocked("hypr", "preset", obj({{"name", "bounce"}})); });
        check(reply.ok, "preset verb commits");
        const std::string animLink = hyprDir + "/animations.lua";
        check(fs::isSymlink(animLink) && fs::symlinkTarget(animLink).ends_with("default/hypr/animations/bounce.lua"),
              "preset replaces the animations symlink atomically");
        check(json::equal(pending(), arr({"hypr.animations.preset", "hypr.general.border_size", "hypr.general.gaps_in"})),
              "preset adds its key to pending observation");
        writeText(base + "/config/hypr/animations/mine.lua", "-- mine\n");
        reply = hyprSet(*store, "hypr.animations.preset", "mine");
        check(reply.ok && fs::symlinkTarget(animLink).ends_with("hypr/animations/mine.lua"),
              "user shelf preset wins over the bundled folder");
        reply = hyprSet(*store, "hypr.animations.preset", "nope");
        check(!reply.ok && reply.code == "invalid", "unknown preset rejected");

        reply = withLock(*store, [&] { return store->dispatchLocked("hypr", "smartgaps", obj({{"on", true}})); });
        const std::string sgFile = hyprDir + "/smart-gaps.lua";
        check(reply.ok && fs::isFile(sgFile) && contains(readText(sgFile), "hl.workspace_rule"),
              "smartgaps on creates the file from the template");
        check(json::equal(pending(), arr({"hypr.animations.preset", "hypr.general.border_size", "hypr.general.gaps_in",
                                         "hypr.general.smart_gaps"})),
              "smartgaps adds its key to pending observation");
        reply = withLock(*store, [&] { return store->dispatchLocked("hypr", "smartgaps", obj({{"on", false}})); });
        check(reply.ok && !fs::existsOrLink(sgFile), "smartgaps off removes the file");
    }

    // --- hypr observed shadow -----------------------------------------
    {
        auto store = freshStore();
        const uint64_t revNow = withLock(*store, [&] {
            store->settings().loadLocked();
            return store->revision();
        });
        const auto observe = [&](const std::string &instance, uint64_t forRevision) {
            return withLock(*store, [&] {
                return store->hypr().observeLocked(obj({{"instance", instance},
                                                        {"forRevision", forRevision},
                                                        {"values", obj({{"general.border_size", 9}})}}));
            });
        };
        const auto pending = [&] { return readObject(paths.pubFile("hypr"))["pendingObservation"]; };
        const Value pendingBeforeObserve = arr({"hypr.animations.preset", "hypr.general.border_size",
                                                "hypr.general.gaps_in", "hypr.general.smart_gaps"});
        Reply reply = observe("inst-b", revNow + 5);
        check(!reply.ok && reply.code == "conflict" && reply.exitCode == 3, "observation for a future revision is stale");
        check(json::equal(pending(), pendingBeforeObserve), "stale observation for a new instance preserves pending keys");
        reply = observe("inst-b", revNow);
        check(reply.ok && !reply.committed && reply.result["observed"]["hypr.general.border_size"].toInt() == 9,
              "ctl-spelled observation maps to the catalog key");
        check(readObject(paths.pubFile("hypr"))["observedRevision"].toUint64() == revNow,
              "accepted observation publishes at the current revision");
        check(json::equal(pending(), Value::array()), "accepted observation clears all pending keys");

        const Value ops = arr({opSet("hypr.general.border_size", 4), opSet("hypr.general.gaps_in", 6)});
        const Reply bad = withLock(*store, [&] { return store->hypr().transactLocked(0, ops); });
        check(!bad.ok && bad.code == "invalid", "multi-key hypr write needs a revision");
        const Reply multi = withLock(*store, [&] { return store->hypr().transactLocked(revNow, ops); });
        check(multi.ok, "conditional multi-key hypr write commits");
        const Value pendingMulti = arr({"hypr.general.border_size", "hypr.general.gaps_in"});
        check(json::equal(pending(), pendingMulti), "multi-key transaction marks both keys pending");

        const Reply bump = settingsTx(*store, 0, arr({opSet("BRIGHTNESS_STEP", 3)}));
        check(bump.ok, "settings commit bumps past the observation");
        reply = observe("inst-b", revNow);
        check(!reply.ok && reply.code == "conflict", "pre-bump observation is stale after a newer write");
        check(json::equal(pending(), pendingMulti), "stale observation for the same instance preserves pending keys");
        reply = observe("inst-c", bump.revision);
        check(reply.ok && reply.result["instance"].toString() == "inst-c",
              "new instance observation accepted at the current revision");
        check(readObject(paths.pubFile("hypr"))["instance"].toString() == "inst-c",
              "shadow instance follows the new observation");
    }

    // --- hypr animations switch mirrors desktop reduced-motion settings ---
    {
        wipe(base);
        const std::string hyprDir = base + "/config/hypr/hyprland.conf.d";
        const std::string lookFile = hyprDir + "/look-and-feel.lua";
        writeText(lookFile, "hl.config({\n"
                            "    general = {\n"
                            "        border_size = 2,\n"
                            "    },\n"
                            "    animations = {\n"
                            "        enabled = true,\n"
                            "    },\n"
                            "})\n");
        const std::string gtk3File = base + "/config/gtk-3.0/settings.ini";
        const std::string gtk4File = base + "/config/gtk-4.0/settings.ini";
        const std::string kdeFile = base + "/config/kdeglobals";
        writeText(gtk3File, "[Settings]\ngtk-theme-name=adw-gtk3-dark\ngtk-enable-animations=1\n");
        writeText(gtk4File, "[Settings]\ngtk-theme-name=adw-gtk3-dark\ngtk-enable-animations=1\n");
        writeText(kdeFile, "[General]\nColorScheme=BreezeDark\n\n[KDE]\nAnimationDurationFactor=2\n");
        writeText(settingsFile, "{}\n");
        auto store = freshStore();
        const auto hyprSet = [&](Store &s, const std::string &key, Value value) {
            return withLock(s, [&] { return s.hypr().transactLocked(0, arr({opSet(key, std::move(value))})); });
        };
        struct GsState {
            bool have = false;
            bool animations = true;
            std::string reduced;
        };
        const auto readGs = [] {
            GsState out;
            GSettingsSchemaSource *source = g_settings_schema_source_get_default();
            if (source == nullptr)
                return out;
            GSettingsSchema *iface = g_settings_schema_source_lookup(source, "org.gnome.desktop.interface", TRUE);
            GSettingsSchema *a11y = g_settings_schema_source_lookup(source, "org.gnome.desktop.a11y.interface", TRUE);
            const bool haveIface = iface != nullptr && g_settings_schema_has_key(iface, "enable-animations");
            const bool haveA11y = a11y != nullptr && g_settings_schema_has_key(a11y, "reduced-motion");
            if (haveIface && haveA11y) {
                GSettings *ifaceSettings = g_settings_new_full(iface, nullptr, nullptr);
                GSettings *a11ySettings = g_settings_new_full(a11y, nullptr, nullptr);
                out.animations = g_settings_get_boolean(ifaceSettings, "enable-animations") != FALSE;
                GVariant *reduced = g_settings_get_value(a11ySettings, "reduced-motion");
                if (reduced != nullptr) {
                    if (g_variant_is_of_type(reduced, G_VARIANT_TYPE_STRING))
                        out.reduced = g_variant_get_string(reduced, nullptr);
                    g_variant_unref(reduced);
                }
                g_object_unref(ifaceSettings);
                g_object_unref(a11ySettings);
                out.have = true;
            }
            if (iface != nullptr)
                g_settings_schema_unref(iface);
            if (a11y != nullptr)
                g_settings_schema_unref(a11y);
            return out;
        };

        Reply reply = hyprSet(*store, "hypr.general.border_size", 4);
        check(reply.ok && contains(readText(gtk3File), "gtk-enable-animations=1")
                  && contains(readText(kdeFile), "AnimationDurationFactor=2"),
              "an unrelated hypr edit leaves desktop motion settings alone");

        reply = hyprSet(*store, "hypr.animations.enabled", false);
        check(reply.ok, "hypr animations off commits with desktop sync");
        check(contains(readText(gtk3File), "gtk-enable-animations=0")
                  && contains(readText(gtk3File), "gtk-theme-name=adw-gtk3-dark"),
              "GTK3 ini disables animations and keeps its other keys");
        check(contains(readText(gtk4File), "gtk-enable-animations=0")
                  && contains(readText(gtk4File), "gtk-interface-reduced-motion=reduce")
                  && contains(readText(gtk4File), "gtk-theme-name=adw-gtk3-dark"),
              "GTK4 ini disables animations and requests reduced motion");
        const std::string kdeOff = readText(kdeFile);
        check(contains(kdeOff, "[KDE]") && contains(kdeOff, "AnimationDurationFactor=0")
                  && contains(kdeOff, "[General]") && contains(kdeOff, "ColorScheme=BreezeDark"),
              "kdeglobals sets animation speed to instant and keeps other sections");
        const GsState off = readGs();
        check(off.have && !off.animations && off.reduced == "reduce",
              "GSettings reports animations off and reduced motion on");

        reply = hyprSet(*store, "hypr.animations.enabled", true);
        check(reply.ok, "hypr animations on commits with desktop sync");
        check(contains(readText(gtk3File), "gtk-enable-animations=1"), "GTK3 ini re-enables animations");
        check(contains(readText(gtk4File), "gtk-enable-animations=1")
                  && contains(readText(gtk4File), "gtk-interface-reduced-motion=no-preference"),
              "GTK4 ini re-enables animations and clears reduced motion");
        check(contains(readText(kdeFile), "AnimationDurationFactor=1"),
              "kdeglobals restores the standard animation speed");
        const GsState on = readGs();
        check(on.have && on.animations && on.reduced == "no-preference",
              "GSettings reports animations on and no reduced-motion preference");

        writeText(lookFile, text::replaceAll(readText(lookFile), "enabled = true", "enabled = false"));
        AdoptOutcome outcome;
        withLock(*store, [&] {
            store->hypr().adopt(outcome);
            return true;
        });
        check(contains(readText(gtk3File), "gtk-enable-animations=0")
                  && contains(readText(kdeFile), "AnimationDurationFactor=0"),
              "adopting an external hypr edit syncs desktop motion");
    }

    // --- cursor discovery golden, pairs, adjustment, import ----------
    {
        wipe(base);
        writeText(settingsFile, "{}\n");
        const std::string iconsA = base + "/iconsA";
        const std::string iconsB = base + "/iconsB";
        const std::string iconsC = base + "/iconsC";
        writeCursorTheme(iconsA, "Alpha", "Alpha Pretty", {24, 48});
        writeCursorTheme(iconsA, "Beta", "Beta", {32});
        // A later root wins on the duplicate folder; without an
        // index.theme the display falls back to the folder.
        writeCursorTheme(iconsB, "Alpha", "", {16});
        writeCursorTheme(iconsC, "Gamma", "Gamma Pretty", {24});
        const auto discovered = cursor::discover({iconsA, iconsB, iconsC});
        check(discovered.size() == 3 && discovered[0].folder == "Alpha" && discovered[0].display == "Alpha"
                  && discovered[0].sizes == std::vector<int>{16} && discovered[1].folder == "Beta"
                  && discovered[1].display == "Beta" && discovered[1].sizes == std::vector<int>{32}
                  && discovered[2].folder == "Gamma" && discovered[2].display == "Gamma Pretty"
                  && discovered[2].sizes == std::vector<int>{24},
              "cursor discovery matches the golden fixture");

        writeCursorTheme(base + "/home/.local/share/icons", "ZzUnitA", "Unit A", {24, 48});
        writeCursorTheme(base + "/home/.local/share/icons", "ZzUnitB", "Unit B", {16, 32});
        auto store = freshStore();
        const auto miscTx = [&](Value op) {
            return withLock(*store, [&] { return store->misc().transactLocked(0, arr({op})); });
        };
        Reply reply = withLock(*store, [&] { return store->misc().cursorGetLocked(false); });
        check(reply.ok && reply.result["cursor"]["theme"].toString() == "Adwaita", "absent cursor falls back to Adwaita/24");
        check(!readObject(settingsFile).contains("misc"), "fallback alone writes no durable cursor");
        reply = miscTx(obj({{"op", "cursor"}, {"theme", "ZzUnitA"}, {"size", 48}}));
        check(reply.ok && !reply.result["adjusted"].toBool(true), "exact cursor pair commits unadjusted");
        const Value durable1 = readObject(settingsFile)["misc"]["cursor"];
        check(durable1["theme"].toString() == "ZzUnitA" && durable1["size"].toInt() == 48,
              "durable misc.cursor lands in the top-level misc section");
        reply = miscTx(obj({{"op", "cursor"}, {"theme", "ZzUnitA"}, {"size", 25}}));
        check(!reply.ok && reply.code == "invalid" && reply.key == "misc.cursorSize", "undiscovered size for the theme is invalid");
        reply = miscTx(obj({{"op", "cursor"}, {"theme", "ZzNoSuchTheme"}, {"size", 24}}));
        check(!reply.ok && reply.code == "invalid" && reply.key == "misc.cursorTheme", "unknown cursor theme is invalid");
        reply = miscTx(opSet("misc.cursorTheme", "ZzUnitB"));
        check(reply.ok && reply.result["adjusted"].toBool(false) && reply.result["cursor"]["size"].toInt() == 32,
              "theme-only change adjusts to the nearest size");

        const auto dropMisc = [&] {
            Value doc = readObject(settingsFile);
            doc.remove("misc");
            writeText(settingsFile, json::stringify(doc, 2) + "\n");
        };
        dropMisc();
        writeText(paths.cursorThemeStateFile, "{\"theme\":\"ZzUnitA\",\"size\":24}\n");
        {
            auto importer = freshStore();
            reply = withLock(*importer, [&] { return importer->misc().cursorGetLocked(false); });
            check(reply.ok && reply.result["cursor"]["theme"].toString() == "ZzUnitA" && fs::exists(paths.cursorThemeStateFile),
                  "cursor-theme.json imports and stays in place");
        }
        dropMisc();
        writeText(paths.shellStateFile, "{\"cursor\":{\"theme\":\"ZzUnitB\",\"size\":16}}\n");
        {
            auto importer = freshStore();
            reply = withLock(*importer, [&] { return importer->misc().cursorGetLocked(false); });
            check(reply.ok && reply.result["cursor"]["theme"].toString() == "ZzUnitB",
                  "shell.jsonc cursor wins over cursor-theme.json");
        }

        writeText(base + "/config/gtk-4.0/settings.ini", "[Settings]\ngtk-font-name=Serif Bold 14\n");
        writeText(base + "/config/gtk-3.0/settings.ini", "[Settings]\ngtk-font-name=Sans 10\n");
        auto fontStore = freshStore();
        reply = withLock(*fontStore, [&] { return fontStore->misc().fontGetLocked(); });
        check(reply.ok && reply.result["font"]["family"].toString() == "Serif Bold" && reply.result["font"]["rank"].toInt() == 1,
              "gtk-4.0 font outranks gtk-3.0");
        reply = withLock(*fontStore, [&] { return fontStore->misc().fontGetLocked(); });
        bool shapesOk = reply.ok;
        for (const Value &face : reply.result["fonts"].items())
            shapesOk = shapesOk && face.isObject() && face["family"].isString() && !face["family"].str().empty()
                && face["style"].isString() && !face["style"].str().empty() && face["spacing"].isNumber();
        check(shapesOk, "font faces carry family/style/spacing");
        reply = withLock(*fontStore, [&] {
            return fontStore->misc().fontObserveLocked(obj({{"rank", 0}, {"value", "Mono 11"}}));
        });
        check(reply.ok && reply.result["font"]["rank"].toInt() == 0 && reply.propertiesChanged && !reply.committed,
              "observed gsettings font outranks the ini files without a bump");
    }

    // --- theme generations, seal, symlink, retention ------------------
    const std::string vbThemeHome = base + "/vbhome";
    {
        wipe(base);
        const std::string themeSrc = vbThemeHome + "/themes/testtheme";
        writeText(themeSrc + "/colors.list", "background = \"#101010\"\nforeground = \"#eeeeee\"\n");
        writeText(themeSrc + "/theme.info", "LIGHT=false\n");
        writeText(themeSrc + "/colors.lua", "-- shipped sentinel\n");
        writeText(themeSrc + "/backgrounds/a.jpg", "fake-a");
        writeText(themeSrc + "/backgrounds/b.png", "fake-b");
        writeText(themeSrc + "/backgrounds/n.txt", "not-image");
        writeText(vbThemeHome + "/default/themed/colors.lua.tpl", "local bg = \"{{background}}\"\n");
        writeText(vbThemeHome + "/default/themed/hyprland.lua.tpl", "hl.config({}) -- {{foreground}}\n");
        writeText(settingsFile, "{}\n");
        writeText(base + "/state/theme/marker.txt", "legacy");

        Store store(themePathsFor(vbThemeHome));
        const auto themeCommit = [&](Value body) {
            return withLock(store, [&] { return store.theme().commitLocked(body, 0); });
        };
        Reply reply = themeCommit(obj({{"folder", "testtheme"}, {"source", "official"}, {"isLight", false}}));
        check(reply.ok && reply.result["generation"].toString() == "1-testtheme", "first theme commit seals generation 1");
        check(fs::exists(base + "/state/theme-generations/0-legacy/marker.txt"), "legacy theme dir migrated to 0-legacy");
        check(fs::isSymlink(base + "/state/theme")
                  && fs::symlinkTarget(base + "/state/theme").ends_with("theme-generations/1-testtheme"),
              "theme symlink points at the new generation");
        check(readText(paths.themeNameFile) == "testtheme", "theme.name written after the link");
        check(readText(base + "/state/theme/colors.lua") == "-- shipped sentinel\n",
              "shipped colors.lua survives without a force entry");
        const std::string genDir = base + "/state/theme-generations/1-testtheme";
        check((fs::mode(genDir) & 0200) == 0 && (fs::mode(genDir + "/colors.lua") & 0200) == 0,
              "generation sealed read-only (dirs 0555, files 0444 class)");

        reply = themeCommit(obj({{"folder", "testtheme"},
                                 {"source", "official"},
                                 {"isLight", false},
                                 {"forceTemplates", arr({"colors.lua"})}}));
        check(reply.ok && readText(base + "/state/theme/colors.lua") == "local bg = \"#101010\"\n",
              "forceTemplates re-renders through the C++ engine");
        check(!fs::existsOrLink(base + "/state/theme-generations/0-legacy"),
              "retention prunes the legacy generation once unreferenced");

        writeText(base + "/config/vibranium/themes/testtheme/extra.txt", "overlay");
        writeText(base + "/config/vibranium/themes/testtheme/backgrounds/c.webp", "user-c");
        reply = themeCommit(obj({{"folder", "testtheme"}, {"source", "official"}, {"isLight", true}}));
        check(reply.ok && readText(base + "/state/theme/extra.txt") == "overlay"
                  && fs::exists(base + "/state/theme/backgrounds/c.webp"),
              "user overlay merges over the official base");
        const auto gens = fs::list(base + "/state/theme-generations", fs::Dirs);
        check(gens == std::vector<std::string>{"2-testtheme", "3-testtheme"}, "retention keeps current and previous only");

        writeText(base + "/config/vibranium/themes/usertheme/colors.list",
                  "accent = \"#AABBCC\"\nbackground = \"#000000\"\n");
        writeText(base + "/config/vibranium/themes/usertheme/theme.info", "FAMILY=UserFam\nVARIANT=UserVar\nLIGHT=true\n");
        reply = withLock(store, [&] { return store.theme().listLocked(); });
        {
            int testthemeCount = 0;
            Value official;
            Value user;
            for (const Value &theme : reply.result["themes"].items()) {
                if (theme["folder"].toString() == "testtheme") {
                    testthemeCount++;
                    official = theme;
                }
                if (theme["folder"].toString() == "usertheme")
                    user = theme;
            }
            check(testthemeCount == 1 && official["source"].toString() == "official",
                  "theme catalog dedupes the user shadow of an official folder");
            check(official["colors"]["background"].toString() == "#101010" && official["isLight"].toBool(true) == false
                      && !official["display"].toString().empty(),
                  "official catalog entry carries colors, isLight and display");
            check(user["source"].toString() == "user" && user["isLight"].toBool(false)
                      && user["label"].toString() == "UserFam UserVar" && user["family"].toString() == "UserFam"
                      && user["variant"].toString() == "UserVar" && user["colors"]["accent"].toString() == "#aabbcc",
                  "user catalog entry honors theme.info and lowercases colors");
            check(reply.result["generations"].size() == 2 && reply.result["current"].toString() == "3-testtheme",
                  "theme list reports generations with the current marked");
        }
        reply = withLock(store, [&] { return store.theme().currentLocked(); });
        check(reply.ok && reply.result["folder"].toString() == "testtheme" && reply.result["isLight"].toBool(false),
              "theme current reports folder and light flag");
        reply = themeCommit(obj({{"folder", "../escape"}, {"source", "official"}}));
        check(!reply.ok && reply.code == "invalid", "theme folder traversal rejected");
        reply = themeCommit(obj({{"folder", "no-such-theme"}, {"source", "official"}}));
        check(!reply.ok && reply.code == "invalid", "missing theme folder rejected");
    }

    // --- fresh-state theme commit -----------------------------------------
    {
        ::setenv("VIBRANIUM_STATE", (base + "/fresh-state").c_str(), 1);
        ::setenv("VIBRANIUM_RUNTIME", (base + "/fresh-run/vibranium").c_str(), 1);
        ::setenv("XDG_RUNTIME_DIR", (base + "/fresh-run").c_str(), 1);
        const Paths freshPaths = themePathsFor(vbThemeHome);
        Store fresh(freshPaths);
        const Value body = obj({{"folder", "testtheme"}, {"source", "official"}});
        Reply reply = withLock(fresh, [&] { return fresh.theme().commitLocked(body, 0); });
        check(reply.ok && reply.result["generation"].toString() == "1-testtheme",
              "fresh state (missing state dir) theme commit succeeds");
        fs::setMode(freshPaths.themeGenerationsDir, 0555);
        reply = withLock(fresh, [&] { return fresh.theme().commitLocked(body, 0); });
        check(reply.ok, "sealed generations dir is repaired and commits");
        setRoots(base);
    }

    // --- wallpaper ops and auto-pick rules ----------------------------
    {
        Store store(themePathsFor(vbThemeHome));
        const auto wp = [&](const std::string &verb, Value body) {
            return withLock(store, [&] { return store.dispatchLocked("wallpaper", verb, body); });
        };
        Reply reply = wp("get", Value::object());
        const Value inventory = reply.result["inventory"];
        check(reply.ok && wire(inventory) == "[\"a.jpg\",\"b.png\",\"c.webp\"]",
              "inventory is sorted generation plus user backgrounds, images only");
        check(reply.result["current"].toString().ends_with("theme/backgrounds/a.jpg"),
              "theme commit auto-picked the first inventory image");
        reply = wp("step", obj({{"delta", 1}}));
        check(reply.ok && reply.result["current"].toString().ends_with("/b.png"), "step advances to the next image");
        wp("step", obj({{"delta", 1}}));
        reply = wp("step", obj({{"delta", 1}}));
        check(reply.ok && reply.result["current"].toString().ends_with("/a.jpg"), "step wraps around the inventory");

        {
            Value doc = readObject(paths.wallpaperFile);
            Value data = doc["data"];
            data.remove("testtheme");
            doc.set("data", data);
            writeText(paths.wallpaperFile, json::dumpPretty(doc));
        }
        const std::string wipedSha = sha256Hex(readText(paths.wallpaperFile));
        reply = wp("get", Value::object());
        check(reply.ok && reply.result["current"].toString().empty() && sha256Hex(readText(paths.wallpaperFile)) == wipedSha,
              "plain get does not auto-pick or write");
        reply = wp("get", obj({{"reconcile", true}}));
        check(reply.ok && reply.result["current"].toString().ends_with("/a.jpg")
                  && readObject(paths.wallpaperFile)["data"].contains("testtheme"),
              "get --reconcile auto-picks inventory[0]");

        const std::string outside = base + "/outside.png";
        writeText(outside, "outside-bytes");
        reply = wp("set", obj({{"path", outside}}));
        const std::string importedBase = text::fnvHash8(outside) + "-outside.png";
        const std::string userBgDir = base + "/config/vibranium/themes/testtheme/backgrounds";
        const std::string importedPath = userBgDir + "/" + importedBase;
        check(reply.ok && fs::exists(importedPath) && reply.result["current"].toString() == importedPath,
              "outside set imports as <hash8>-<basename>");
        reply = wp("hide", obj({{"key", "testtheme/" + importedBase}}));
        check(reply.ok && !arrayHas(reply.result["inventory"], importedBase)
                  && !reply.result["current"].toString().ends_with(importedBase),
              "hiding the current image steps away");
        reply = wp("restore", obj({{"key", "testtheme/" + importedBase}}));
        check(reply.ok && arrayHas(reply.result["inventory"], importedBase), "restore re-admits the image to the inventory");
        reply = wp("remove", obj({{"key", "testtheme/" + importedBase}}));
        check(reply.ok && !fs::exists(importedPath), "remove unlinks a user image");
        reply = wp("remove", obj({{"key", "testtheme/a.jpg"}}));
        check(reply.ok && fs::exists(base + "/state/theme/backgrounds/a.jpg")
                  && arrayHas(readObject(paths.hiddenWallpapersFile)["hidden"], "testtheme/a.jpg"),
              "remove hides a builtin instead of unlinking it");
        reply = wp("restore-all", Value::object());
        check(reply.ok && reply.result["hidden"].empty(), "restore-all clears the hidden set");

        const auto importedCount = [&] {
            int count = 0;
            for (const std::string &name : fs::list(userBgDir, fs::Files))
                count += name.starts_with(text::fnvHash8(outside)) ? 1 : 0;
            return count;
        };
        reply = wp("set", obj({{"path", outside}}));
        check(reply.ok && fs::fileName(reply.result["current"].toString()) == importedBase && importedCount() == 1,
              "repeated import of one path overwrites one hash-named file");
        const std::string outside2 = base + "/outside2.png";
        writeText(outside2, "second-bytes");
        reply = wp("set", obj({{"path", outside2}, {"destBase", importedBase}}));
        check(reply.ok && fs::fileName(reply.result["current"].toString()) == importedBase
                  && readText(importedPath) == "second-bytes" && importedCount() == 1,
              "destBase import overwrites the stable basename");

        reply = wp("hide", obj({{"key", "testtheme/a.jpg"}}));
        const uint64_t revisionBeforePurge = reply.revision;
        reply = wp("purge-theme", obj({{"theme", "testtheme"}}));
        check(reply.ok && reply.revision == revisionBeforePurge + 1 && reply.result["removed"].toInt() == 2
                  && !readObject(paths.wallpaperFile)["data"].contains("testtheme")
                  && !arrayHas(readObject(paths.hiddenWallpapersFile)["hidden"], "testtheme/a.jpg"),
              "purge-theme removes pointer and hidden entries in one bump");
        reply = wp("purge-theme", obj({{"theme", "testtheme"}}));
        check(reply.ok && reply.result["removed"].toInt() == 0, "purge-theme of an absent theme removes nothing");
    }

    // --- native parity corpus (SettingsLib/HyprlandEditor goldens) -----
    {
        const std::string corpusPath = repo + "/tests/shell/suites/native/fixtures/vibranium-parity/corpus.json";
        bool exists = false;
        const std::string corpusText = fs::readFile(corpusPath, &exists);
        check(exists, "parity corpus readable");
        Value corpus;
        std::string corpusError;
        check(json::parse(corpusText, &corpus, &corpusError), "parity corpus parses: " + corpusError);
        settingslib::Schema shell;
        settingslib::Schema hypr;
        std::string parityError;
        check(settingslib::parseUnifiedCatalog(fs::readFile(repo + "/shell/common/settings/catalog.jsonc"), &shell,
                                               &hypr, &parityError),
              "parity catalog parses: " + parityError);
        int cases = 0;
        for (const Value &testCase : corpus["cases"].items()) {
            const std::string &id = testCase["id"].toString();
            const std::string &kind = testCase["kind"].toString();
            const Value &expected = testCase["expected"];
            cases++;
            if (kind == "transact") {
                const settingslib::TransactResult outcome =
                    settingslib::transact(shell, testCase["input"].toString(), testCase["ops"]);
                const bool expectedOk = expected["ok"].toBool();
                check(outcome.ok == expectedOk, id + ": ok flag");
                if (expectedOk && outcome.ok) {
                    check(outcome.composedText == expected["composedText"].toString(), id + ": composed bytes");
                    check(outcome.envText == expected["envText"].toString(), id + ": env bytes");
                    check(wire(outcome.values) == wire(expected["values"]), id + ": values");
                    check(wire(outcome.changed) == wire(expected["changed"]), id + ": changed");
                    check(wire(outcome.idle) == wire(expected["idle"]), id + ": idle block");
                } else if (!expectedOk) {
                    check(outcome.code == expected["code"].toString() && outcome.error == expected["error"].toString()
                              && outcome.key == expected["key"].toString(),
                          id + ": rejection code/error/key (" + outcome.code + "/" + outcome.error + "/" + outcome.key
                              + ")");
                }
            } else if (kind == "resolve") {
                const settingslib::ResolveReadResult outcome = settingslib::resolveRead(shell, testCase["input"].toString());
                check(outcome.ok && outcome.fault == expected["fault"].toString(), id + ": resolve fault");
                check(wire(outcome.values) == wire(expected["values"]), id + ": resolve values");
                check(outcome.envText == expected["envText"].toString(), id + ": resolve env bytes");
                check(wire(outcome.rawOverrides) == wire(expected["rawOverrides"]), id + ": resolve raw overrides");
                check(wire(outcome.idle) == wire(expected["idle"]), id + ": resolve idle block");
            } else if (kind == "hypr-get" || kind == "hypr-edit") {
                std::vector<std::string> path;
                for (const Value &seg : testCase["path"].items())
                    path.push_back(seg.toString());
                const std::string &content = testCase["content"].toString();
                const bool expectedOk = expected["ok"].toBool();
                if (kind == "hypr-get") {
                    const hypreditor::Result outcome = hypreditor::getContent(content, path, testCase["opts"]);
                    check(outcome.ok == expectedOk, id + ": get ok flag");
                    if (expectedOk)
                        check(wire(outcome.toJson()) == wire(expected["value"]), id + ": get value");
                    else
                        check(outcome.error == expected["error"].toString(), id + ": get error");
                } else {
                    const hypreditor::Result outcome =
                        hypreditor::editContent(content, path, testCase["value"], testCase["opts"]);
                    check(outcome.ok == expectedOk, id + ": edit ok flag");
                    if (expectedOk)
                        check(outcome.content == expected["content"].toString(), id + ": edited bytes");
                    else
                        check(outcome.error == expected["error"].toString(), id + ": edit error");
                }
            } else if (kind == "smartgaps") {
                wipe(base);
                writeText(settingsFile, "{}\n");
                auto store = freshStore();
                const Reply reply =
                    withLock(*store, [&] { return store->dispatchLocked("hypr", "smartgaps", obj({{"on", true}})); });
                check(reply.ok
                          && readText(base + "/config/hypr/hyprland.conf.d/smart-gaps.lua")
                              == testCase["expectedContent"].toString(),
                      "smartgaps-template: daemon writes the QS template bytes");
            }
        }
        check(cases > 40, "parity corpus carries its cases");
    }

    // --- shadow mode --------------------------------------------------
    {
        const std::string shadowBase = base + "/shadowtest";
        setRoots(shadowBase);
        const Paths durablePaths = resolvePaths(false);
        const Paths shadowPaths = resolvePaths(true);
        check(shadowPaths.pubDir == durablePaths.runtimeDir + "/pub-shadow"
                  && shadowPaths.settingsFile == shadowPaths.shadowDir + "/settings.json"
                  && shadowPaths.socketFile == shadowPaths.shadowDir + "/vibranium.sock",
              "shadow paths virtualize under pub-shadow");
        writeText(durablePaths.settingsFile, "{}\n");
        uint64_t durableRevision = 0;
        {
            Store durable(durablePaths);
            const Reply reply = settingsTx(durable, 0, arr({opSet("BRIGHTNESS_STEP", 9)}));
            check(reply.ok && reply.revision == 1, "durable commit seeds revision 1");
            durableRevision = reply.revision;
        }
        const std::string durableSettingsSha = sha256Hex(readText(durablePaths.settingsFile));
        const std::string durableManifestSha = sha256Hex(readText(durablePaths.manifestFile));
        {
            Store shadow(shadowPaths);
            const Reply reply = settingsTx(shadow, 0, arr({opSet("RECORDING_FPS", 60)}));
            check(reply.ok && reply.revision == durableRevision + 1, "shadow revision starts from the durable revision");
        }
        check(sha256Hex(readText(durablePaths.settingsFile)) == durableSettingsSha
                  && sha256Hex(readText(durablePaths.manifestFile)) == durableManifestSha,
              "shadow write leaves durable inputs and pub/ untouched");
        check(contains(readText(shadowPaths.settingsFile), "\"RECORDING_FPS\": 60")
                  && contains(readText(shadowPaths.settingsFile), "\"BRIGHTNESS_STEP\": 9"),
              "shadow settings snapshot is cumulative over the durable seed");
        {
            Store shadow2(resolvePaths(true));
            const Reply reply = settingsTx(shadow2, 0, arr({opSet("shell.wallpaper.enabled", false)}));
            check(reply.ok && reply.revision == durableRevision + 2
                      && contains(readText(shadowPaths.settingsFile), "\"RECORDING_FPS\": 60"),
                  "shadow sequence continues across processes");
        }
        // Hypr edits in shadow mode land in the virtual lua dir.
        writeText(durablePaths.hyprDir + "/look-and-feel.lua",
                  "hl.config({\n    general = {\n        border_size = 2,\n    },\n})\n");
        const std::string durableLuaSha = sha256Hex(readText(durablePaths.hyprDir + "/look-and-feel.lua"));
        fs::removeTree(shadowPaths.shadowDir);
        {
            Store shadow(resolvePaths(true));
            const Reply reply =
                withLock(shadow, [&] { return shadow.hypr().transactLocked(0, arr({opSet("hypr.general.border_size", 6)})); });
            check(reply.ok && contains(readText(shadowPaths.hyprDir + "/look-and-feel.lua"), "border_size = 6")
                      && sha256Hex(readText(durablePaths.hyprDir + "/look-and-feel.lua")) == durableLuaSha,
                  "shadow hypr edits stay inside pub-shadow");
        }
        setRoots(base);
    }

    // --- resident external-edit adoption ------------------------------
    {
        wipe(base);
        writeText(settingsFile, "{}\n");
        auto store = freshStore();
        const auto adopt = [&] {
            return withLock(*store, [&] {
                return store->adoptLocked({&store->settings(), &store->hypr(), &store->wallpaper()});
            });
        };
        Reply reply = settingsTx(*store, 0, arr({opSet("RECORDING_FPS", 30)}));
        check(reply.ok && reply.revision == 1, "adoption seed commits");
        AdoptOutcome outcome = adopt();
        check(outcome.committedDomains.empty() && store->revision() == 1,
              "own commit is not re-adopted as a phantom revision");
        const std::string handEdit = "{\"options\":{\"RECORDING_FPS\":61}}\n";
        writeText(settingsFile, handEdit);
        outcome = adopt();
        check(outcome.committedDomains == std::vector<std::string>{"settings"} && store->revision() == 2
                  && readText(settingsFile) == handEdit,
              "external settings edit adopted without write-back");
        reply = withLock(*store, [&] { return store->settings().getLocked("RECORDING_FPS"); });
        check(reply.ok && reply.result["value"].toInt() == 61, "adopted value is live");
        writeText(settingsFile, "{ broken\n");
        outcome = adopt();
        check(outcome.committedDomains.empty() && outcome.propertiesChanged && store->revision() == 2
                  && store->settings().fault() == "malformed",
              "malformed external edit keeps last-good with the fault");
        reply = withLock(*store, [&] { return store->settings().getLocked("RECORDING_FPS"); });
        check(reply.ok && reply.result["value"].toInt() == 61, "last-good value survives the malformed edit");
        writeText(settingsFile, handEdit);
        adopt();
        reply = withLock(*store, [&] { return store->dispatchLocked("hypr", "get", Value::object()); });
        check(reply.ok, "hypr get seeds the desired cache for adoption");
        reply = withLock(*store, [&] {
            return store->hypr().observeLocked(obj({{"instance", "inst-a"},
                                                    {"forRevision", reply.revision},
                                                    {"values", Value::object()}}));
        });
        check(reply.ok, "hypr observation establishes the adoption baseline");
        writeText(base + "/config/hypr/hyprland.conf.d/look-and-feel.lua",
                  "hl.config({\n    general = {\n        border_size = 9,\n    },\n})\n");
        const AdoptOutcome hyprOutcome = adopt();
        check(hyprOutcome.committedDomains == std::vector<std::string>{"hypr"}, "external lua edit adopted as a hypr revision");
        check(json::equal(readObject(paths.pubFile("hypr"))["pendingObservation"], arr({"hypr.general.border_size"})),
              "adopted external edit marks its key pending");

        withLock(*store, [&] { return store->misc().cursorGetLocked(false); });
        writeText(base + "/home/.local/share/icons/ZzAdoptUnique/cursors/default", "x");
        const AdoptOutcome miscOutcome = withLock(*store, [&] { return store->adoptLocked({&store->misc()}); });
        reply = withLock(*store, [&] { return store->misc().cursorGetLocked(false); });
        bool foundAdopted = false;
        for (const Value &pair : reply.result["cursorPairs"].items())
            foundAdopted = foundAdopted || pair["folder"].toString() == "ZzAdoptUnique";
        check(miscOutcome.committedDomains == std::vector<std::string>{"misc"} && foundAdopted,
              "new icon theme adopted by the debounced rescan path");
        // A shadow store never adopts.
        Store shadow(resolvePaths(true));
        const AdoptOutcome none = withLock(shadow, [&] { return shadow.adoptLocked(shadow.domains()); });
        check(none.committedDomains.empty() && !none.propertiesChanged, "shadow stores never adopt");
    }

    // --- dispatch and publication contracts -----------------------------
    {
        wipe(base);
        writeText(settingsFile, "{}\n");
        auto store = freshStore();
        Reply reply = withLock(*store, [&] { return store->dispatchLocked("settings", "frobnicate", Value::object()); });
        check(!reply.ok && reply.code == "invalid" && reply.error == "unknown settings verb", "unknown verb is invalid");
        reply = withLock(*store, [&] { return store->dispatchLocked("nope", "get", Value::object()); });
        check(!reply.ok && reply.code == "invalid", "unknown group is invalid");
        reply = withLock(*store, [&] { return store->transactLocked("nope", 0, Value::array()); });
        check(!reply.ok && reply.code == "invalid", "unknown D-Bus domain is invalid");
        reply = settingsTx(*store, 0, arr({opSet("BRIGHTNESS_STEP", 4)}));
        const Value manifest = readObject(paths.manifestFile);
        bool hashesOk = manifest["revision"].toUint64() == reply.revision;
        for (const char *name : {"settings", "hypr", "misc", "theme", "wallpaper"}) {
            const std::string bytes = readText(paths.pubFile(name));
            hashesOk = hashesOk && manifest["files"][std::string(name) + ".pub.json"].toString() == sha256Hex(bytes);
            Value body;
            hashesOk = hashesOk && json::parse(bytes, &body) && body["revision"].toUint64() == reply.revision;
        }
        check(hashesOk, "every pub carries the manifest revision and hash");
        check(wire(store->faultsBody()) == "{\"hypr\":\"\",\"misc\":\"\",\"settings\":\"\",\"theme\":\"\",\"wallpaper\":\"\"}",
              "faults body names every domain");
        const std::string uuid = env::uuid();
        check(uuid.size() == 36 && uuid[8] == '-' && uuid[13] == '-' && uuid[14] == '4' && uuid[18] == '-'
                  && uuid[23] == '-',
              "epoch is an 8-4-4-4-12 v4 uuid");
        check(json::numberToString(0.1 + 0.2) == "0.30000000000000004" && json::numberToString(1e21) == "1e+21"
                  && json::numberToString(-0.0) == "0" && json::numberToString(1e-7) == "1e-7"
                  && json::numberToString(123456789012345680000.0) == "123456789012345680000",
              "ECMAScript Number::toString edge cases");
    }

    // --- template engine formatting and rendering ---------------------------
    {
        check(theme::formatAwkNumber(0.5) == "0.5" && theme::formatAwkNumber(0.333333333333) == "0.333333"
                  && theme::formatAwkNumber(1.0) == "1" && theme::formatAwkNumber(0.000001) == "1e-06"
                  && theme::formatAwkNumber(0.0000001) == "1e-07" && theme::formatAwkNumber(1.23456789) == "1.23457",
              "awk-style %.6g formatting matches corpus edge cases");
        writeText(base + "/tpl-template", "{{ background }} {{ red|lightness=+0.10 }} {{ red_rgb|alpha=0.333333333 }}\n");
        const theme::Substitutions subs{{"background", "#101010"}, {"red", "#ff0000"}, {"is_light", "false"}};
        const std::vector<theme::TemplateJob> jobs{{base + "/tpl-template", base + "/tpl-output"}};
        std::string error;
        check(theme::renderTemplates(subs, jobs, &error)
                  && readText(base + "/tpl-output") == "#101010 #ff3333 255,0,0,0.333333\n",
              "C++ engine renders substitutions, lightness and formatted rgb alpha");
    }

    // --- hyprland IPC client and cursor fan-out with fakes ----------------
    {
        const std::string w7 = base + "/w7";
        const std::string oldRuntime = env::get("XDG_RUNTIME_DIR");
        const std::string oldSignature = env::get("HYPRLAND_INSTANCE_SIGNATURE");
        const std::string oldBus = env::get("DBUS_SESSION_BUS_ADDRESS");
        const std::string oldBackend = env::get("GSETTINGS_BACKEND");

        ::unsetenv("HYPRLAND_INSTANCE_SIGNATURE");
        hyprland_ipc::Reply reply = hyprland_ipc::request("setcursor Zed 24");
        check(reply.status == hyprland_ipc::Status::Unavailable,
              "missing HYPRLAND_INSTANCE_SIGNATURE is unavailable");
        ::setenv("HYPRLAND_INSTANCE_SIGNATURE", "inst", 1);
        ::unsetenv("XDG_RUNTIME_DIR");
        reply = hyprland_ipc::requestJson("version");
        check(reply.unavailable(), "missing XDG_RUNTIME_DIR is unavailable");
        ::setenv("XDG_RUNTIME_DIR", (w7 + "/run").c_str(), 1);
        reply = hyprland_ipc::requestJson("version");
        check(reply.unavailable(), "missing Hyprland socket is unavailable");

        const std::string instanceDir = w7 + "/run/hypr/inst";
        FakeHypr fakeHypr;
        check(fakeHypr.start(instanceDir, 2, "0.57.2"), "fake Hyprland socket server started");
        reply = hyprland_ipc::requestJson("version");
        check(reply.ok() && reply.data == "0.57.2", "j/version reply arrives from the fake socket");
        reply = hyprland_ipc::request("setcursor Zed 24");
        check(reply.ok() && reply.data == "0.57.2", "plain request reply arrives from the fake socket");
        check(fakeHypr.finish(), "fake Hyprland server handled both connections");
        check(readText(fakeHypr.requestsFile) == "j/version\nsetcursor Zed 24\n",
              "Hyprland requests use the j/ prefix only for JSON and close per request");

        const std::string root = w7 + "/apply";
        const std::string home = root + "/home";
        const std::string dataHome = home + "/.local/share";
        const std::string configHome = root + "/config";
        fs::makePath(dataHome + "/icons/Zed/cursors");
        fs::makePath(configHome + "/gtk-3.0");
        writeText(configHome + "/gtk-3.0/settings.ini", "[Settings]\n");
        writeText(root + "/run/placeholder", "");
        ::setenv("GSETTINGS_BACKEND", "memory", 1);
        ::setenv("HYPRLAND_INSTANCE_SIGNATURE", "inst", 1);
        ::setenv("XDG_RUNTIME_DIR", (w7 + "/run").c_str(), 1);
        FakeHypr applyHypr;
        check(applyHypr.start(instanceDir, 1, "ok"), "fake Hyprland socket server started for applySystem");
        FakeSystemd fakeSystemd;
        check(fakeSystemd.start(w7 + "/systemd-vars"), "fake systemd manager started on the private bus");
        ::setenv("HOME", home.c_str(), 1);
        ::setenv("XDG_CONFIG_HOME", configHome.c_str(), 1);
        ::setenv("XDG_DATA_HOME", dataHome.c_str(), 1);
        const bool applied = cursor::applySystem("Zed", 24);
        check(applied, "cursor applySystem succeeds against the fakes");
        check(applyHypr.finish(), "applySystem completed its Hyprland connection");
        check(readText(applyHypr.requestsFile) == "setcursor Zed 24\n",
              "cursor applySystem sends setcursor over the Hyprland IPC socket");
        bool sawSystemd = false;
        for (int i = 0; i < 200; ++i) {
            if (fs::exists(w7 + "/systemd-vars")) {
                sawSystemd = true;
                break;
            }
            env::sleepMs(10);
        }
        check(sawSystemd && readText(w7 + "/systemd-vars") == "XCURSOR_THEME=Zed\nXCURSOR_SIZE=24\n",
              "cursor applySystem calls systemd SetEnvironment with both cursor variables");
        fakeSystemd.stop();

        GSettingsSchemaSource *source = g_settings_schema_source_get_default();
        GSettingsSchema *schema = source != nullptr
            ? g_settings_schema_source_lookup(source, "org.gnome.desktop.interface", TRUE)
            : nullptr;
        bool gsettingsOk = false;
        if (schema != nullptr) {
            GSettings *settings = g_settings_new_full(schema, nullptr, nullptr);
            gchar *theme = g_settings_get_string(settings, "cursor-theme");
            const int gsSize = g_settings_get_int(settings, "cursor-size");
            gsettingsOk = theme != nullptr && std::string(theme) == "Zed" && gsSize == 24;
            g_free(theme);
            g_object_unref(settings);
            g_settings_schema_unref(schema);
        }
        check(gsettingsOk, "cursor applySystem writes cursor-theme and cursor-size through GIO GSettings");
        check(readText(home + "/.Xresources").find("Xcursor.theme: Zed\n") != std::string::npos
                  && readText(configHome + "/gtk-3.0/settings.ini").find("gtk-cursor-theme-name=Zed") != std::string::npos,
              "cursor applySystem writes GTK and Xresources files without xrdb");

        if (oldRuntime.empty())
            ::unsetenv("XDG_RUNTIME_DIR");
        else
            ::setenv("XDG_RUNTIME_DIR", oldRuntime.c_str(), 1);
        if (oldSignature.empty())
            ::unsetenv("HYPRLAND_INSTANCE_SIGNATURE");
        else
            ::setenv("HYPRLAND_INSTANCE_SIGNATURE", oldSignature.c_str(), 1);
        if (oldBus.empty())
            ::unsetenv("DBUS_SESSION_BUS_ADDRESS");
        else
            ::setenv("DBUS_SESSION_BUS_ADDRESS", oldBus.c_str(), 1);
        if (oldBackend.empty())
            ::unsetenv("GSETTINGS_BACKEND");
        else
            ::setenv("GSETTINGS_BACKEND", oldBackend.c_str(), 1);
        ::setenv("HOME", (base + "/home").c_str(), 1);
        ::setenv("XDG_CONFIG_HOME", (base + "/config").c_str(), 1);
        ::setenv("XDG_DATA_HOME", (base + "/home/.local/share").c_str(), 1);
    }

    // --- the catalog regex subset ------------------------------------------
    {
        const auto test = [](const char *pattern, const char *input) {
            const std::optional<Regex> re = Regex::compile(pattern);
            return re.has_value() && re->search(input);
        };
        const char *hhmm = "^([01][0-9]|2[0-3]):[0-5][0-9]$";
        check(test(hhmm, "07:00") && test(hhmm, "23:59") && !test(hhmm, "24:00") && !test(hhmm, "7:00")
                  && !test(hhmm, " 07:00"),
              "the catalog time pattern matches like JS RegExp");
        check(test("ab+c", "xxabbbcyy") && !test("^ab+c$", "xxabbbc") && test("colou?r", "color")
                  && test("a{2,3}", "caaat") && !test("^a{2,3}$", "aaaa") && test("^a{2,}$", "aaaaa"),
              "quantifiers and unanchored search");
        check(test("^[A-Za-z_][\\w-]*$", "my-key_1") && !test("^[^0-9]+$", "ab1") && test("\\bword\\b", "a word here")
                  && test("^\\d+\\.\\d+$", "1.25") && !test("^\\d+\\.\\d+$", "1x25"),
              "classes, escapes and word boundaries");
        check(test("^(?:on|off)$", "off") && test("^a.*?b$", "axxb") && test("^(a|ab)c$", "abc"),
              "groups, alternation and lazy quantifiers backtrack");
        check(!Regex::compile("(?=x)").has_value() && !Regex::compile("(a)\\1").has_value()
                  && !Regex::compile("[a-").has_value() && !Regex::compile("*a").has_value(),
              "unsupported or malformed patterns do not compile");
    }

    wipe(base);
    if (std::system(("chmod -R u+w '" + base + "' 2>/dev/null").c_str()) != 0) {
    }
    fs::removeTree(base);
    stopPrivateBus(testBus);
    std::printf("%d checks, %d failed\n", gChecks, gFailed);
    return gFailed == 0 ? 0 : 1;
}
