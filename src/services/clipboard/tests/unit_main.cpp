// Qt-free unit checks for the clipboard store plus a private-bus
// drive of the service binary over D-Bus.

#include "store.h"

#include <dbus/dbus.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/un.h>
#include <sys/wait.h>
#include <unistd.h>

#ifndef CB_FIXTURES
#define CB_FIXTURES "tests/fixtures"
#endif

#include <cerrno>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

namespace {

int g_checks = 0;
int g_failed = 0;

void check(bool ok, const std::string &label)
{
    g_checks++;
    if (!ok) {
        g_failed++;
        std::printf("FAIL %s\n", label.c_str());
    } else {
        std::printf("ok %s\n", label.c_str());
    }
    std::fflush(stdout);
}

std::string makeTempDir(const char *prefix)
{
    std::string tmpl = std::string("/tmp/") + prefix + "XXXXXX";
    std::vector<char> buf(tmpl.begin(), tmpl.end());
    buf.push_back('\0');
    char *made = ::mkdtemp(buf.data());
    return made != nullptr ? std::string(made) : std::string();
}

std::string stageFile(const std::string &dir, const std::string &bytes)
{
    std::string tmpl = dir + "/stageXXXXXX";
    std::vector<char> buf(tmpl.begin(), tmpl.end());
    buf.push_back('\0');
    const int fd = ::mkstemp(buf.data());
    if (fd < 0)
        return "";
    const char *p = bytes.data();
    std::size_t left = bytes.size();
    while (left > 0) {
        const ssize_t n = ::write(fd, p, left);
        if (n <= 0)
            break;
        p += n;
        left -= static_cast<std::size_t>(n);
    }
    ::close(fd);
    return std::string(buf.data());
}

cb::PayloadIn filePayload(const std::string &dir, const std::string &mime, const std::string &bytes)
{
    cb::PayloadIn p;
    p.mime = mime;
    p.path = stageFile(dir, bytes);
    p.inMem = false;
    p.size = bytes.size();
    return p;
}

cb::PayloadIn memPayload(const std::string &mime, const std::string &bytes)
{
    cb::PayloadIn p;
    p.mime = mime;
    p.inMem = true;
    p.mem = bytes;
    p.size = bytes.size();
    return p;
}

bool fileContains(const std::string &path, const std::string &needle)
{
    const int fd = ::open(path.c_str(), O_RDONLY);
    if (fd < 0)
        return false;
    std::string data;
    char buf[8192];
    ssize_t n;
    while ((n = ::read(fd, buf, sizeof(buf))) > 0)
        data.append(buf, static_cast<std::size_t>(n));
    ::close(fd);
    return data.find(needle) != std::string::npos;
}

std::string readAll(const std::string &path)
{
    const int fd = ::open(path.c_str(), O_RDONLY);
    if (fd < 0)
        return "";
    std::string data;
    char buf[8192];
    ssize_t n;
    while ((n = ::read(fd, buf, sizeof(buf))) > 0)
        data.append(buf, static_cast<std::size_t>(n));
    ::close(fd);
    return data;
}

mode_t fileMode(const std::string &path)
{
    struct stat st {};
    if (::stat(path.c_str(), &st) != 0)
        return 0;
    return st.st_mode & 0777;
}

std::string pngBytes(int w, int h)
{
    std::string bytes(33, '\0');
    const unsigned char sig[8] = {0x89, 'P', 'N', 'G', 13, 10, 26, 10};
    std::memcpy(bytes.data(), sig, 8);
    bytes[12] = 'I'; bytes[13] = 'H'; bytes[14] = 'D'; bytes[15] = 'R';
    bytes[16] = static_cast<char>((w >> 24) & 0xFF);
    bytes[17] = static_cast<char>((w >> 16) & 0xFF);
    bytes[18] = static_cast<char>((w >> 8) & 0xFF);
    bytes[19] = static_cast<char>(w & 0xFF);
    bytes[20] = static_cast<char>((h >> 24) & 0xFF);
    bytes[21] = static_cast<char>((h >> 16) & 0xFF);
    bytes[22] = static_cast<char>((h >> 8) & 0xFF);
    bytes[23] = static_cast<char>(h & 0xFF);
    return bytes;
}

// ---------------------------------------------------------------------------
// Store-level checks

void storeChecks()
{
    // SHA-1 known vector.
    {
        cb::Sha1 sha;
        sha.update("abc", 3);
        const std::vector<unsigned char> digest = sha.finish();
        check(cb::sha1Hex(digest.data(), digest.size()) == "a9993e364706816aba3e25717850c26c9cd0d89d",
              "sha1 abc vector");
    }

    const std::string root = makeTempDir("vb-clip-unit-");
    check(!root.empty(), "temp dir");
    const std::string state = root + "/state";
    const std::string runtime = root + "/runtime";
    ::mkdir(state.c_str(), 0700);
    {
        cb::Store store(state, runtime);
        check(store.open(), "store open fresh");
        check(fileMode(state) == 0700, "state dir mode 0700");
        check(fileMode(state + "/clipboard.db") == 0600, "db mode 0600");

        // Text capture and dedupe move-to-top.
        const auto first = store.addCapture({"text/plain"}, {filePayload(state, "text/plain", "hello world")}, 1000);
        check(first.id != 0 && first.isNew && first.kind == "text", "text capture stored");
        const auto second = store.addCapture({"text/plain"}, {filePayload(state, "text/plain", "second entry")}, 2000);
        check(second.id != 0 && second.id != first.id, "second text distinct id");
        const auto again = store.addCapture({"text/plain"}, {filePayload(state, "text/plain", "hello world")}, 3000);
        check(again.id == first.id && !again.isNew, "text dedupe same id");
        const std::string list = store.listJson(false);
        check(list.find("hello world") != std::string::npos
                  && list.find("hello world") < list.find("second entry"),
              "dedupe moves to top");

        // URI file classification with a real file.
        const std::string someFile = root + "/some-file.txt";
        {
            const int fd = ::open(someFile.c_str(), O_WRONLY | O_CREAT | O_TRUNC, 0600);
            { const ssize_t ignored = ::write(fd, "data", 4); (void)ignored; }
            ::close(fd);
        }
        const std::string uri = "file://" + someFile + "\n";
        const auto fileCap = store.addCapture({"text/uri-list"}, {filePayload(state, "text/uri-list", uri)}, 4000);
        check(fileCap.id != 0 && fileCap.kind == "file", "uri to file kind");
        check(store.listJson(false).find("\"fileSize\":4") != std::string::npos, "file size recorded");

        // Cut marker participates in identity.
        const auto cutCap = store.addCapture({"text/uri-list", "x-special/gnome-copied-files"},
                                             {filePayload(state, "text/uri-list", uri),
                                              filePayload(state, "x-special/gnome-copied-files", "cut\n" + uri)},
                                             5000);
        check(cutCap.id != 0 && cutCap.id != fileCap.id && cutCap.kind == "file", "cut marker distinct identity");

        // Image payload capture: preview materialized, sha recorded.
        const auto imgCap = store.addCapture({"image/png"}, {filePayload(state, "image/png", pngBytes(7, 5))}, 6000);
        check(imgCap.id != 0 && imgCap.kind == "image", "image capture stored");
        const std::string preview = store.previewPathFor(imgCap.id);
        check(!preview.empty() && fileMode(preview) == 0600, "preview file 0600");
        check(fileMode(runtime + "/clipboard-previews") == 0700, "previews dir 0700");
        const std::string imgList = store.listJson(false);
        check(imgList.find("\"imageW\":7") != std::string::npos, "image dims sniffed");
        check(imgList.find("\"imageSha\":\"") != std::string::npos, "image sha recorded");

        // Secret capture: memory only, tombstone in list and pub.
        const auto secCap = store.addCapture({"application/x-keepassxc-secret"},
                                             {memPayload("application/x-keepassxc-secret", "hunter2-value")}, 7000);
        check(secCap.id != 0 && secCap.kind == "secret", "credential capture is secret");
        std::vector<cb::StreamRow> rows;
        store.streamRows(&rows);
        std::string streamed;
        for (const cb::StreamRow &r : rows)
            streamed += r.json;
        check(streamed.find("\"type\":\"secret\"") != std::string::npos, "stream holds secret tombstone");
        check(streamed.find("hunter2-value") == std::string::npos, "stream has no secret bytes");
        check(!fileContains(state + "/clipboard.db", "hunter2-value"), "db has no secret bytes");
        check(store.listJson(false).find("\"raw\":\"\"") != std::string::npos, "secret row raw empty");

        // Pinning and unpinned cap.
        check(store.setPinned(secCap.id, true), "pin secret");
        for (int i = 0; i < 25; i++) {
            const int64_t ts = 8000 + i * 1000;
            const auto r = store.addCapture({"text/plain"},
                                            {filePayload(state, "text/plain", "cap filler " + std::to_string(i))},
                                            ts);
            if (r.id == 0)
                check(false, "cap filler stored");
        }
        {
            const std::string normal = store.listJson(false);
            int count = 0;
            std::size_t pos = 0;
            while ((pos = normal.find("\"type\":", pos)) != std::string::npos) {
                count++;
                pos += 7;
            }
            check(count == 20, "unpinned bucket capped at 20");
        }
        check(store.listJson(true).find("secret") != std::string::npos, "pinned secret kept past cap");

        // Oversized entry rejected whole.
        {
            cb::PayloadIn big;
            big.mime = "text/plain";
            big.path = stageFile(state, "");
            const int fd = ::open(big.path.c_str(), O_WRONLY);
            { const int ignored = ::ftruncate(fd, static_cast<off_t>(cb::kMaxEntryBytes) + 1); (void)ignored; }
            ::close(fd);
            big.size = cb::kMaxEntryBytes + 1;
            const auto r = store.addCapture({"text/plain"}, {big}, 40000);
            check(r.id == 0, "oversized capture rejected");
            ::unlink(big.path.c_str());
        }

        // Delete and clear.
        const auto doomed = store.addCapture({"text/plain"},
                                             {filePayload(state, "text/plain", "delete me")}, 39000);
        check(doomed.id != 0 && store.removeEntry(doomed.id), "delete row");
        check(!store.exists(doomed.id), "deleted row gone");
        const uint32_t cleared = store.clearBucket(false);
        check(cleared > 0 && store.listJson(false) == "[]", "clear normal bucket");
        check(store.clearBucket(true) > 0, "clear pinned bucket");
    }

    // Restart: rows persist, secrets do not.
    {
        cb::Store store(state, runtime);
        check(store.open(), "store reopen");
        check(store.listJson(false) == "[]" && store.listJson(true) == "[]", "empty after clears");

        const auto keep = store.addCapture({"text/plain"}, {filePayload(state, "text/plain", "persist me")}, 50000);
        check(keep.id != 0, "persist seed stored");
        const auto sec = store.addCapture({"text/plain", "x-kde-passwordManagerHint"},
                                          {memPayload("text/plain", "restart-secret"),
                                           memPayload("x-kde-passwordManagerHint", "secret")},
                                          51000);
        check(sec.kind == "secret", "hint secret stored in session");
    }
    {
        cb::Store store(state, runtime);
        check(store.open(), "store second reopen");
        const std::string list = store.listJson(false);
        check(list.find("persist me") != std::string::npos, "row persists across restart");
        check(list.find("restart-secret") == std::string::npos && list.find("\"type\":\"secret\"") == std::string::npos,
              "secret lost across restart");
    }
}

// ---------------------------------------------------------------------------
// Private-bus drive

std::vector<uint32_t> g_changedRevisions;

DBusHandlerResult signalFilter(DBusConnection *, DBusMessage *message, void *)
{
    if (dbus_message_get_type(message) == DBUS_MESSAGE_TYPE_SIGNAL) {
        const char *iface = dbus_message_get_interface(message);
        const char *member = dbus_message_get_member(message);
        if (iface != nullptr && member != nullptr && std::strcmp(iface, "org.vibranium.Clipboard1") == 0
            && std::strcmp(member, "Changed") == 0) {
            DBusMessageIter it;
            if (dbus_message_iter_init(message, &it) && dbus_message_iter_get_arg_type(&it) == DBUS_TYPE_UINT32) {
                uint32_t rev = 0;
                dbus_message_iter_get_basic(&it, &rev);
                g_changedRevisions.push_back(rev);
            }
        }
    }
    return DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
}

int64_t nowMsLocal()
{
    struct timespec ts {};
    ::clock_gettime(CLOCK_REALTIME, &ts);
    return static_cast<int64_t>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}

void pumpBus(DBusConnection *conn, int ms)
{
    const int64_t end = nowMsLocal() + ms;
    while (nowMsLocal() < end) {
        dbus_connection_read_write_dispatch(conn, 50);
        if (dbus_connection_get_dispatch_status(conn) == DBUS_DISPATCH_DATA_REMAINS)
            dbus_connection_dispatch(conn);
    }
}

DBusMessage *callBlock(DBusConnection *conn, const char *member, const char *signature, ...)
{
    DBusMessage *msg = dbus_message_new_method_call("org.vibranium.Clipboard", "/org/vibranium/Clipboard1",
                                                    "org.vibranium.Clipboard1", member);
    if (msg == nullptr)
        return nullptr;
    DBusMessageIter it;
    dbus_message_iter_init_append(msg, &it);
    va_list ap;
    va_start(ap, signature);
    // Only the fixed shapes used below: s, u, ub.
    if (signature != nullptr && std::strcmp(signature, "s") == 0) {
        const char *v = va_arg(ap, const char *);
        dbus_message_iter_append_basic(&it, DBUS_TYPE_STRING, &v);
    } else if (signature != nullptr && std::strcmp(signature, "u") == 0) {
        uint32_t v = static_cast<uint32_t>(va_arg(ap, int));
        dbus_message_iter_append_basic(&it, DBUS_TYPE_UINT32, &v);
    } else if (signature != nullptr && std::strcmp(signature, "ub") == 0) {
        uint32_t v = static_cast<uint32_t>(va_arg(ap, int));
        dbus_bool_t b = va_arg(ap, int) ? TRUE : FALSE;
        dbus_message_iter_append_basic(&it, DBUS_TYPE_UINT32, &v);
        dbus_message_iter_append_basic(&it, DBUS_TYPE_BOOLEAN, &b);
    }
    va_end(ap);
    DBusError error;
    dbus_error_init(&error);
    DBusMessage *reply = dbus_connection_send_with_reply_and_block(conn, msg, 5000, &error);
    dbus_message_unref(msg);
    if (dbus_error_is_set(&error))
        dbus_error_free(&error);
    return reply;
}

bool replyBool(DBusMessage *reply)
{
    if (reply == nullptr || dbus_message_get_type(reply) != DBUS_MESSAGE_TYPE_METHOD_RETURN)
        return false;
    DBusMessageIter it;
    if (!dbus_message_iter_init(reply, &it) || dbus_message_iter_get_arg_type(&it) != DBUS_TYPE_BOOLEAN)
        return false;
    dbus_bool_t v = FALSE;
    dbus_message_iter_get_basic(&it, &v);
    return v == TRUE;
}

uint32_t replyUint(DBusMessage *reply)
{
    if (reply == nullptr || dbus_message_get_type(reply) != DBUS_MESSAGE_TYPE_METHOD_RETURN)
        return UINT32_MAX;
    DBusMessageIter it;
    if (!dbus_message_iter_init(reply, &it) || dbus_message_iter_get_arg_type(&it) != DBUS_TYPE_UINT32)
        return UINT32_MAX;
    uint32_t v = 0;
    dbus_message_iter_get_basic(&it, &v);
    return v;
}

std::string replyString(DBusMessage *reply)
{
    if (reply == nullptr || dbus_message_get_type(reply) != DBUS_MESSAGE_TYPE_METHOD_RETURN)
        return std::string("\x01");
    DBusMessageIter it;
    if (!dbus_message_iter_init(reply, &it) || dbus_message_iter_get_arg_type(&it) != DBUS_TYPE_STRING)
        return std::string("\x01");
    const char *v = nullptr;
    dbus_message_iter_get_basic(&it, &v);
    return v != nullptr ? v : "";
}

std::string serviceBinaryPath()
{
    const char *env = std::getenv("VB_CLIPBOARD_BIN");
    if (env != nullptr && env[0] != '\0')
        return env;
    char exe[4096];
    const ssize_t n = ::readlink("/proc/self/exe", exe, sizeof(exe) - 1);
    if (n <= 0)
        return "vb-core-clipboard";
    exe[n] = '\0';
    std::string path(exe);
    const std::size_t slash = path.rfind('/');
    if (slash == std::string::npos)
        return path;
    return path.substr(0, slash) + "/../bin/vb-core-clipboard";
}

pid_t spawnService(const std::string &binary, const std::string &stateDir, const std::string &runtimeDir,
                   const std::string &busAddress)
{
    const pid_t pid = ::fork();
    if (pid != 0)
        return pid;
    ::setenv("DBUS_SESSION_BUS_ADDRESS", busAddress.c_str(), 1);
    ::setenv("VB_CLIPBOARD_DIR", stateDir.c_str(), 1);
    ::setenv("VB_CLIPBOARD_RUNTIME_DIR", runtimeDir.c_str(), 1);
    ::unsetenv("VB_CLIPBOARD_TEST_MODE");
    const int devnull = ::open("/dev/null", O_WRONLY);
    if (devnull >= 0) {
        ::dup2(devnull, 2);
        ::dup2(devnull, 1);
    }
    ::execl(binary.c_str(), binary.c_str(), "--test-mode", static_cast<char *>(nullptr));
    ::_exit(127);
}

bool waitServiceExit(pid_t pid, int timeoutMs, int *statusOut)
{
    const int64_t end = nowMsLocal() + timeoutMs;
    while (nowMsLocal() < end) {
        int status = 0;
        const pid_t rc = ::waitpid(pid, &status, WNOHANG);
        if (rc == pid) {
            *statusOut = status;
            return true;
        }
        ::usleep(50 * 1000);
    }
    return false;
}

// Sends one Offer on an async pending call, feeding bytes through a
// pipe whose write end the caller feeds and closes.
struct OfferCall {
    DBusPendingCall *pending = nullptr;
    int writeFd = -1;
};

OfferCall startOfferAsync(DBusConnection *conn, const std::string &mime,
                          const char *method = "Offer")
{
    OfferCall call;
    int fds[2];
    if (::pipe(fds) != 0)
        return call;
    DBusMessage *msg = dbus_message_new_method_call("org.vibranium.Clipboard", "/org/vibranium/Clipboard1",
                                                    "org.vibranium.Clipboard1", method);
    if (msg == nullptr) {
        ::close(fds[0]);
        ::close(fds[1]);
        return call;
    }
    DBusMessageIter it;
    dbus_message_iter_init_append(msg, &it);
    const char *mimeText = mime.c_str();
    dbus_message_iter_append_basic(&it, DBUS_TYPE_STRING, &mimeText);
    const int readFd = fds[0];
    dbus_message_iter_append_basic(&it, DBUS_TYPE_UNIX_FD, &readFd);
    ::close(fds[0]);
    if (dbus_connection_send_with_reply(conn, msg, &call.pending, 10000))
        dbus_connection_flush(conn);
    dbus_message_unref(msg);
    call.writeFd = fds[1];
    return call;
}

DBusMessage *finishOfferReply(DBusConnection *conn, OfferCall *call, const std::string &bytes)
{
    if (call->writeFd >= 0) {
        const char *p = bytes.data();
        std::size_t left = bytes.size();
        while (left > 0) {
            const ssize_t n = ::write(call->writeFd, p, left);
            if (n <= 0)
                break;
            p += n;
            left -= static_cast<std::size_t>(n);
        }
        ::close(call->writeFd);
        call->writeFd = -1;
    }
    const int64_t end = nowMsLocal() + 8000;
    while (nowMsLocal() < end) {
        dbus_connection_read_write_dispatch(conn, 50);
        if (call->pending != nullptr && dbus_pending_call_get_completed(call->pending)) {
            DBusMessage *reply = dbus_pending_call_steal_reply(call->pending);
            dbus_pending_call_unref(call->pending);
            call->pending = nullptr;
            return reply;
        }
    }
    return nullptr;
}

bool finishOffer(DBusConnection *conn, OfferCall *call, const std::string &bytes, bool *stored)
{
    DBusMessage *reply = finishOfferReply(conn, call, bytes);
    if (reply == nullptr)
        return false;
    *stored = replyBool(reply);
    dbus_message_unref(reply);
    return true;
}

bool finishOfferSelect(DBusConnection *conn, OfferCall *call, const std::string &bytes,
                       uint32_t *rowId)
{
    DBusMessage *reply = finishOfferReply(conn, call, bytes);
    if (reply == nullptr)
        return false;
    *rowId = replyUint(reply);
    dbus_message_unref(reply);
    return true;
}

DBusMessage *stealCompleted(DBusConnection *conn, OfferCall *call, int timeoutMs)
{
    const int64_t end = nowMsLocal() + timeoutMs;
    while (nowMsLocal() < end) {
        dbus_connection_read_write_dispatch(conn, 50);
        if (call->pending != nullptr && dbus_pending_call_get_completed(call->pending)) {
            DBusMessage *reply = dbus_pending_call_steal_reply(call->pending);
            dbus_pending_call_unref(call->pending);
            call->pending = nullptr;
            return reply;
        }
    }
    return nullptr;
}

// ---------------------------------------------------------------------------
// Probe engine (pure functions; no service, no bus)

void writeFile(const std::string &path, const std::string &bytes)
{
    const int fd = ::open(path.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0)
        return;
    const ssize_t ignored = ::write(fd, bytes.data(), bytes.size());
    (void)ignored;
    ::close(fd);
}

void putBe16(std::string &s, unsigned v) { s.push_back(static_cast<char>((v >> 8) & 0xFF)); s.push_back(static_cast<char>(v & 0xFF)); }
void putBe32(std::string &s, uint32_t v) { putBe16(s, v >> 16); putBe16(s, v & 0xFFFF); }
void putLe16(std::string &s, unsigned v) { s.push_back(static_cast<char>(v & 0xFF)); s.push_back(static_cast<char>((v >> 8) & 0xFF)); }
void putLe32(std::string &s, uint32_t v) { putLe16(s, v & 0xFFFF); putLe16(s, v >> 16); }

std::string box(const char *type, const std::string &body)
{
    std::string b;
    putBe32(b, static_cast<uint32_t>(8 + body.size()));
    b.append(type, 4);
    return b + body;
}

bool sniffBytes(const std::string &bytes, int64_t *w, int64_t *h)
{
    const cb::probe::MemSource src(bytes.data(), bytes.size());
    return cb::probe::sniffImage(src, w, h);
}

void probeChecks()
{
    using namespace cb::probe;
    int64_t w = 0;
    int64_t h = 0;

    check(sniffBytes(pngBytes(7, 5), &w, &h) && w == 7 && h == 5, "sniff png");
    {
        std::string gif = "GIF89a";
        putLe16(gif, 3);
        putLe16(gif, 4);
        gif += std::string(8, '\0');
        check(sniffBytes(gif, &w, &h) && w == 3 && h == 4, "sniff gif");
    }
    {
        std::string bmp = "BM";
        bmp += std::string(12, '\0');
        putLe32(bmp, 40);
        putLe32(bmp, 10);
        putLe32(bmp, static_cast<uint32_t>(-20)); // top-down
        bmp += std::string(8, '\0');
        check(sniffBytes(bmp, &w, &h) && w == 10 && h == 20, "sniff bmp top-down");
    }
    {
        // Frame header past 120 KiB of APPn segments: the old 64 KiB head
        // read never reached it.
        std::string jpg = "\xFF\xD8";
        for (int i = 0; i < 2; i++) {
            jpg += "\xFF\xE1";
            putBe16(jpg, 60002);
            jpg += std::string(60000, 'e');
        }
        jpg += "\xFF\xC0";
        putBe16(jpg, 17);
        jpg.push_back(8);
        putBe16(jpg, 480);
        putBe16(jpg, 640);
        jpg += std::string(10, '\0');
        check(sniffBytes(jpg, &w, &h) && w == 640 && h == 480, "sniff jpeg deep SOF");
    }
    {
        std::string tif = "II*";
        tif.push_back('\0');
        putLe32(tif, 8);
        putLe16(tif, 2);
        putLe16(tif, 256); putLe16(tif, 3); putLe32(tif, 1); putLe16(tif, 1200); putLe16(tif, 0);
        putLe16(tif, 257); putLe16(tif, 4); putLe32(tif, 1); putLe32(tif, 900);
        check(sniffBytes(tif, &w, &h) && w == 1200 && h == 900, "sniff tiff ifd0");
    }
    {
        auto ispe = [](uint32_t iw, uint32_t ih) {
            std::string b(4, '\0');
            putBe32(b, iw);
            putBe32(b, ih);
            return box("ispe", b);
        };
        const std::string ipco = box("ipco", ispe(160, 120) + ispe(4032, 3024));
        const std::string meta = box("meta", std::string(4, '\0') + box("hdlr", std::string(20, '\0')) + box("iprp", ipco));
        const std::string file = box("ftyp", std::string("heic") + std::string(4, '\0') + "mif1heic") + meta;
        check(sniffBytes(file, &w, &h) && w == 4032 && h == 3024, "sniff heic largest ispe");
    }
    check(!sniffBytes("not an image at all", &w, &h) && w == 0 && h == 0, "sniff rejects text");

    auto cls = [](const std::string &s, bool truncated = false) {
        return classifyText(reinterpret_cast<const unsigned char *>(s.data()), s.size(), truncated);
    };
    check(cls("hello\nworld\n").text && cls("hello\nworld\n").body == "hello\nworld\n", "text plain");
    check(cls("").text && cls("").body.empty(), "text empty file");
    check(!cls(std::string("ab\0cd", 5)).text, "nul means binary");
    check(!cls("PK\x03\x04rest-of-zip").text, "zip signature binary");
    check(!cls("%PDF-1.7\n...").text, "pdf signature binary");
    check(cls(std::string("\xFF\xFEh\0i\0", 6)).body == "hi", "utf16le bom transcoded");
    check(cls(std::string("\xFE\xFF\0h\0i", 6)).body == "hi", "utf16be bom transcoded");
    check(cls("caf\xE9").body == "caf\xC3\xA9", "latin1 transcoded");
    check(cls("\x93q\x94").body == "\xE2\x80\x9Cq\xE2\x80\x9D", "cp1252 quotes transcoded");
    check(cls("abc\xE2\x82", true).text && cls("abc\xE2\x82", true).body == "abc", "cut utf8 tail trimmed");
    check(cls("\xEF\xBB\xBF" "bom").body == "bom", "utf8 bom stripped");
    check(!cls(std::string(50, '\x01') + "text").text, "control-heavy binary");

    check(cleanGitRemote("git@github.com:user/repo.git") == "github.com/user/repo", "remote scp");
    check(cleanGitRemote("https://github.com/user/repo.git") == "github.com/user/repo", "remote https");
    check(cleanGitRemote("ssh://git@host:2222/x/y/") == "host:2222/x/y", "remote ssh port");
    check(cleanGitRemote("/srv/git/repo.git") == "/srv/git/repo", "remote local path");
    check(cleanGitRemote("  ") == "", "remote empty");

    {
        GitInfo g;
        g.branch = "main";
        g.upstream = "origin/main";
        g.ahead = 2;
        g.behind = 1;
        g.staged = 3;
        g.unstaged = 2;
        g.chash = "abc1234";
        g.csubject = "Fix it";
        g.cauthor = "Jane Doe";
        g.cemail = "jane@x.org";
        g.ctime = "1700000000";
        g.remote = "example.org/team/proj";
        const std::string json = gitInfoJson(g);
        check(json.find("\"cemail\":\"jane@x.org\"") != std::string::npos && json.find("\"ctime\":\"1700000000\"") != std::string::npos
                  && json.find("\"branch\":\"main\"") != std::string::npos && json.find("\"ahead\":2") != std::string::npos,
              "git json shape");
    }
    {
        const std::string dump =
            "General\n"
            "Complete name                            : /x/a.mp3\n"
            "Format                                   : MPEG Audio\n"
            "Duration                                 : 2 s 38 ms\n"
            "Track name                               : Song\n"
            "Performer                                : The\n"
            "                                           Artist\n"
            "\n"
            "Audio\n"
            "Format                                   : MPEG Audio\n"
            "Channel(s)                               : 2 channels\n"
            "Sampling rate                            : 44.1 kHz\n"
            "Bit rate                                 : 128 kb/s\n";
        const std::string mi = parseMediaInfoJson(dump);
        check(mi.find("\"track\":\"Song\"") != std::string::npos && mi.find("\"artist\":\"The Artist\"") != std::string::npos,
              "mediainfo tags (wrapped value rejoined)");
        check(mi.find("\"duration\":\"2 s 38 ms\"") != std::string::npos && mi.find("\"Channel(s)\":\"2 channels\"") != std::string::npos,
              "mediainfo duration and audio subset");
        check(mi.find("Bit rate") == std::string::npos && mi.find("\"video\"") == std::string::npos, "mediainfo emits only card keys");
        check(parseMediaInfoJson("General\nComplete name : /x\n").empty(), "mediainfo without duration is no card");
    }
    check(isMediaPath("/a/B.MP3") && isMediaPath("/a/x.mkv") && !isMediaPath("/a.mp3/readme") && !isMediaPath("/a/x.txt"),
          "media path gate");

    const std::string root = makeTempDir("vb-clip-probe-");
    {
        ::mkdir((root + "/tree").c_str(), 0700);
        ::mkdir((root + "/tree/sub").c_str(), 0700);
        ::mkdir((root + "/tree/sub/deeper").c_str(), 0700);
        writeFile(root + "/tree/a", "abc");
        writeFile(root + "/tree/sub/b", "12345");
        writeFile(root + "/tree/sub/deeper/c", "1234567");
        const int ignored = ::symlink((root + "/tree/a").c_str(), (root + "/tree/link").c_str());
        (void)ignored;
        TreeWalk walk;
        check(walk.begin(root + "/tree"), "walk begins");
        int slices = 0;
        while (!walk.step(1))
            slices++;
        check(walk.files() == 3 && walk.bytes() == 15 && !walk.capped(), "walk sums files, skips symlinks");
        check(slices > 3, "walk resumes across one-entry slices");
        check(!walk.begin(root + "/tree/a"), "walk refuses a file");
        const PathStat st = statPath(root + "/tree/sub/b");
        check(st.exists && st.reg && st.size == 5 && st.mtime > 0, "stat regular file");
        check(!statPath(root + "/missing").exists, "stat missing path");
        check(textHead(root + "/tree/sub/b").body == "12345", "text head reads file");
        check(!textHead(root + "/tree").text, "text head refuses a directory");
    }
    {
        const std::string repo = root + "/repo";
        ::mkdir(repo.c_str(), 0700);
        ::mkdir((repo + "/.git").c_str(), 0700);
        writeFile(repo + "/.git/HEAD", "ref: refs/heads/main\n");
        writeFile(repo + "/.git/config", "[core]\n\tbare = false\n[remote \"origin\"]\n\turl = \"git@github.com:a/b.git\" ; note\n");
        ::mkdir((repo + "/src").c_str(), 0700);
        ::mkdir((repo + "/src/deep").c_str(), 0700);
        const auto found = discoverGit(repo + "/src/deep");
        check(found.has_value() && found->gitDir == repo + "/.git" && found->commonDir == repo + "/.git", "git discovered upward");
        check(found.has_value() && gitOriginUrl(*found) == "git@github.com:a/b.git", "origin url from config");
        const uint64_t fp1 = found ? gitFingerprint(*found) : 0;
        writeFile(repo + "/.git/HEAD", "ref: refs/heads/other\n");
        check(found.has_value() && gitFingerprint(*found) != fp1, "fingerprint follows HEAD");
        // Linked worktree: .git file + commondir.
        ::mkdir((repo + "/.git/worktrees").c_str(), 0700);
        ::mkdir((repo + "/.git/worktrees/wt").c_str(), 0700);
        writeFile(repo + "/.git/worktrees/wt/HEAD", "ref: refs/heads/wt\n");
        writeFile(repo + "/.git/worktrees/wt/commondir", "../..\n");
        ::mkdir((root + "/wt").c_str(), 0700);
        writeFile(root + "/wt/.git", "gitdir: " + repo + "/.git/worktrees/wt\n");
        const auto wt = discoverGit(root + "/wt");
        check(wt.has_value() && wt->gitDir == repo + "/.git/worktrees/wt" && wt->commonDir == repo + "/.git/worktrees/wt/../..",
              "worktree gitdir and commondir");
        check(!discoverGit(root + "/tree").has_value() || discoverGit(root + "/tree")->gitDir.find(root) != 0,
              "plain folder is no repo of ours");
    }
}

// ---------------------------------------------------------------------------
// Probe worker end to end (real thread, real eventfd, real git if present)

bool waitResult(cb::ProbeWorker &worker, uint32_t id, cb::ProbeResult *out, int timeoutMs)
{
    const int64_t end = nowMsLocal() + timeoutMs;
    while (nowMsLocal() < end) {
        struct pollfd pfd {worker.notifyFd(), POLLIN, 0};
        if (::poll(&pfd, 1, 100) > 0) {
            for (cb::ProbeResult &r : worker.drain()) {
                if (r.id == id && !r.aborted) {
                    *out = std::move(r);
                    return true;
                }
            }
        }
    }
    return false;
}

bool haveBinary(const char *name)
{
    const std::string cmd = std::string("command -v ") + name + " >/dev/null 2>&1";
    return std::system(cmd.c_str()) == 0;
}

std::string fixtureText(const std::string &name)
{
    std::string text = readAll(std::string(CB_FIXTURES) + "/" + name);
    while (!text.empty() && (text.back() == '\n' || text.back() == '\r'))
        text.pop_back();
    return text;
}

std::string wavBytes()
{
    const uint32_t dataSize = 4410u * 4u;
    std::string out = "RIFF";
    putLe32(out, 36u + dataSize);
    out += "WAVEfmt ";
    putLe32(out, 16u);
    putLe16(out, 1u);
    putLe16(out, 2u);
    putLe32(out, 44100u);
    putLe32(out, 44100u * 4u);
    putLe16(out, 4u);
    putLe16(out, 16u);
    out += "data";
    putLe32(out, dataSize);
    out.append(dataSize, '\0');
    return out;
}

void workerChecks()
{
    const std::string root = makeTempDir("vb-clip-worker-");
    ::mkdir((root + "/dir").c_str(), 0700);
    ::mkdir((root + "/dir/sub").c_str(), 0700);
    writeFile(root + "/dir/one", "1");
    writeFile(root + "/dir/sub/two", "22");
    writeFile(root + "/note.txt", "worker preview body\n");
    writeFile(root + "/pic.png", pngBytes(9, 4));
    writeFile(root + "/sample.wav", wavBytes());

    cb::ProbeWorker worker;
    {
        cb::ProbeJob job;
        job.id = 1;
        job.paths = {root + "/dir"};
        job.anatomy = true;
        job.walk = true;
        worker.post(job);
        cb::ProbeResult r;
        check(waitResult(worker, 1, &r, 5000) && r.anatomyDone, "worker anatomy result");
        check(r.anatomy.folders == 1 && r.anatomy.innerFiles == 2 && r.anatomy.bytes == 3 && r.anatomy.walked
                  && r.anatomy.hasMeta && r.anatomy.modified > 0,
              "worker folder walk counts");
    }
    {
        cb::ProbeJob job;
        job.id = 2;
        job.paths = {root + "/dir", root + "/note.txt", root + "/gone"};
        job.anatomy = true;
        job.walk = true;
        worker.post(job);
        cb::ProbeResult r;
        check(waitResult(worker, 2, &r, 5000) && r.anatomy.paths == 3 && r.anatomy.missing == 1
                  && r.anatomy.folders == 1 && r.anatomy.bytes == 3 + 20 && !r.anatomy.hasMeta,
              "worker multi-path anatomy");
    }
    {
        cb::ProbeJob job;
        job.id = 3;
        job.paths = {root + "/pic.png"};
        job.anatomy = true;
        job.image = true;
        worker.post(job);
        cb::ProbeResult r;
        check(waitResult(worker, 3, &r, 5000) && r.anatomy.imageW == 9 && r.anatomy.imageH == 4, "worker path image dims");
    }
    uint64_t tag = 0;
    {
        cb::ProbeJob job;
        job.id = 4;
        job.interactive = true;
        job.paths = {root + "/note.txt"};
        job.preview = true;
        worker.post(job);
        cb::ProbeResult r;
        check(waitResult(worker, 4, &r, 5000) && r.previewDone && r.previewTag != 0
                  && r.previewJson.find("\"kind\":\"textfile\"") != std::string::npos
                  && r.previewJson.find("worker preview body") != std::string::npos,
              "worker text preview");
        tag = r.previewTag;
    }
    {
        cb::ProbeJob job;
        job.id = 4;
        job.interactive = true;
        job.paths = {root + "/note.txt"};
        job.preview = true;
        job.previewTag = tag;
        worker.post(job);
        cb::ProbeResult r;
        check(waitResult(worker, 4, &r, 5000) && r.previewSame && r.previewJson.empty(), "worker preview validator answers same");
    }
    {
        cb::ProbeJob job;
        job.id = 5;
        job.interactive = true;
        job.paths = {root + "/dir"};
        job.git = true;
        worker.post(job);
        cb::ProbeResult r;
        check(waitResult(worker, 5, &r, 5000) && r.gitDone && !r.gitRepo, "worker git: plain folder is no repo (no fork)");
    }
    {
        cb::ProbeJob job;
        job.id = 8;
        job.interactive = true;
        job.paths = {root + "/sample.wav"};
        job.preview = true;
        worker.post(job);
        cb::ProbeResult r;
        const bool got = waitResult(worker, 8, &r, 5000);
        check(got && r.previewDone && r.previewJson == fixtureText("media-wav-preview.json"),
              "worker media preview matches fixture");
    }
    if (haveBinary("git")) {
        const std::string repo = root + "/repo";
        const std::string home = root + "/home";
        ::mkdir(repo.c_str(), 0700);
        ::mkdir(home.c_str(), 0700);
        const auto quote = [](const std::string &s) { return "'" + s + "'"; };
        const std::string q = quote(repo);
        const std::string env = "GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null HOME=" + quote(home) + " "
            "GIT_AUTHOR_NAME=Unit GIT_AUTHOR_EMAIL=unit@test "
            "GIT_AUTHOR_DATE='2023-11-14 22:13:20 +0000' "
            "GIT_COMMITTER_NAME=Unit GIT_COMMITTER_EMAIL=unit@test "
            "GIT_COMMITTER_DATE='2023-11-14 22:13:20 +0000' ";
        const auto git = [&](const std::string &args) { return std::system((env + "git -C " + q + " " + args).c_str()); };
        const int rc = std::system((env + "git -C " + q + " init -q -b main >/dev/null 2>&1 && "
                                    "printf 'x' > " + q + "/f && "
                                    + env + "git -C " + q + " add f && "
                                    + env + "git -C " + q + " commit -q -m 'first commit' && "
                                    + env + "git -C " + q + " remote add origin https://example.org/team/proj.git")
                                       .c_str());
        check(rc == 0, "git fixture repo created");

        const auto probeGit = [&](uint32_t id, cb::ProbeResult *out) {
            cb::ProbeJob job;
            job.id = id;
            job.interactive = true;
            job.paths = {repo};
            job.git = true;
            worker.post(job);
            return waitResult(worker, id, out, 10000);
        };

        cb::ProbeResult clean;
        const bool gotClean = probeGit(6, &clean);
        check(gotClean && clean.gitRepo && cb::probe::gitInfoJson(clean.git) == fixtureText("git-clean-preview.json"),
              "worker git clean preview matches fixture");

        const int dirtyRc = std::system(("printf 'y' > " + q + "/g && " + env + "git -C " + q + " add g && "
                                         "printf 'z' >> " + q + "/f")
                                            .c_str());
        check(dirtyRc == 0, "git fixture dirty state created");
        cb::ProbeResult dirty;
        const bool gotDirty = probeGit(7, &dirty);
        check(gotDirty && dirty.gitRepo && cb::probe::gitInfoJson(dirty.git) == fixtureText("git-dirty-preview.json"),
              "worker git dirty preview matches fixture");

        // Same fingerprint, no force: answered without touching the repository.
        cb::ProbeJob again;
        again.id = 9;
        again.interactive = true;
        again.paths = {repo};
        again.git = true;
        again.gitHavePrev = true;
        again.gitFingerprint = dirty.gitFingerprint;
        again.gitPrev = dirty.git;
        worker.post(again);
        cb::ProbeResult r2;
        check(waitResult(worker, 9, &r2, 5000) && r2.gitRepo && r2.gitUnchanged, "worker git unchanged by fingerprint");

        check(git("reset -q --hard HEAD") == 0 && git("clean -qfd") == 0, "git fixture reset to clean");
        writeFile(repo + "/untracked.txt", "u");
        cb::ProbeResult untracked;
        const bool gotUntracked = probeGit(10, &untracked);
        check(gotUntracked && untracked.gitRepo && untracked.git.staged == 0 && untracked.git.unstaged == 1,
              "worker git counts untracked files as unstaged");
        check(git("clean -qfd") == 0, "git fixture untracked file removed");

        check(git("checkout -q --detach HEAD") == 0, "git fixture detached HEAD");
        cb::ProbeResult detached;
        const bool gotDetached = probeGit(11, &detached);
        check(gotDetached && detached.gitRepo
                  && cb::probe::gitInfoJson(detached.git) == fixtureText("git-detached-preview.json"),
              "worker git detached preview matches fixture");

        check(git("checkout -q main") == 0, "git fixture back on main");
        check(git("update-ref refs/remotes/origin/main HEAD") == 0
                  && git("config branch.main.remote origin") == 0
                  && git("config branch.main.merge refs/heads/main") == 0,
              "git fixture upstream tracking configured");
        cb::ProbeResult tracked;
        const bool gotTracked = probeGit(12, &tracked);
        check(gotTracked && tracked.gitRepo && tracked.git.upstream == "origin/main"
                  && tracked.git.ahead == 0 && tracked.git.behind == 0 && !tracked.git.gone,
              "worker git reports upstream and ahead/behind");
        writeFile(repo + "/ahead.txt", "a\n");
        check(git("add ahead.txt") == 0 && git("commit -q -m ahead") == 0,
              "git fixture ahead commit created");
        cb::ProbeResult ahead;
        const bool gotAhead = probeGit(14, &ahead);
        check(gotAhead && ahead.gitRepo && ahead.git.upstream == "origin/main"
                  && ahead.git.ahead == 1 && ahead.git.behind == 0 && !ahead.git.gone,
              "worker git reports ahead commit");
        check(git("update-ref -d refs/remotes/origin/main") == 0, "git fixture upstream ref removed");
        cb::ProbeResult gone;
        const bool gotGone = probeGit(13, &gone);
        check(gotGone && gone.gitRepo && gone.git.upstream == "origin/main" && gone.git.gone,
              "worker git reports gone upstream");
    } else {
        std::printf("note git not installed; real-repo worker checks skipped\n");
    }
    worker.stop();
}

// ---------------------------------------------------------------------------
// Store projection of probe verdicts and the stream row shape

void anatomyChecks()
{
    const std::string root = makeTempDir("vb-clip-anat-");
    const std::string state = root + "/state";
    const std::string runtime = root + "/runtime";
    ::mkdir((root + "/folder").c_str(), 0700);
    writeFile(root + "/plain.txt", "plain");
    cb::Store store(state, runtime);
    check(store.open(), "anatomy store open");

    // Captured while the folder path did not exist: a plain-file guess.
    const std::string later = root + "/later";
    const cb::AddResult cap = store.addCapture({"text/uri-list"},
                                               {memPayload("text/uri-list", "file://" + later + "\r\n")}, 0);
    check(cap.id != 0 && cap.kind == "file", "missing path captured as file");
    const auto target = store.probeTarget(cap.id);
    check(target.has_value() && target->paths.size() == 1 && !target->git, "probe target for file row");

    cb::Anatomy gone;
    gone.paths = 1;
    gone.missing = 1;
    check(store.applyAnatomy(cap.id, gone), "missing verdict stored");
    check(store.listJson(false).find("\"missing\":true,\"missingText\":\"File not found\"") != std::string::npos,
          "missing flag and notice listed");
    check(!store.applyAnatomy(cap.id, gone), "same verdict changes nothing");

    cb::Anatomy folder;
    folder.paths = 1;
    folder.folders = 1;
    folder.walked = true;
    folder.innerFiles = 3;
    folder.bytes = 15;
    folder.hasMeta = true;
    folder.created = 1700000000;
    folder.modified = 1700000500;
    const uint32_t revBefore = store.revision();
    check(store.applyAnatomy(cap.id, folder) && store.revision() > revBefore, "folder verdict advances revision");
    const std::string list = store.listJson(false);
    check(list.find("\"type\":\"folder\"") != std::string::npos && list.find("\"folderCount\":3") != std::string::npos
              && list.find("\"fileSize\":15") != std::string::npos,
          "file guess corrected to folder with counts");
    check(list.find("\"fileMeta\":{\"created\":1700000000,\"modified\":1700000500}") != std::string::npos
              && list.find("\"missing\":false") != std::string::npos,
          "file meta stored, missing cleared");
    check(store.probeTarget(cap.id).has_value() && store.probeTarget(cap.id)->git, "corrected folder is a git candidate");

    cb::Anatomy capped = folder;
    capped.capped = true;
    store.applyAnatomy(cap.id, capped);
    check(store.listJson(false).find("\"folderCount\"") == std::string::npos, "capped walk reports no count");

    cb::Anatomy wrongShape;
    wrongShape.paths = 2;
    check(!store.applyAnatomy(cap.id, wrongShape), "verdict for another path set is stale");

    const cb::AddResult multi = store.addCapture(
        {"text/uri-list"},
        {memPayload("text/uri-list", "file://" + root + "/folder\r\nfile://" + root + "/plain.txt\r\n")}, 0);
    cb::Anatomy two;
    two.paths = 2;
    two.folders = 1;
    two.walked = true;
    two.innerFiles = 4;
    two.bytes = 99;
    check(multi.id != 0 && store.applyAnatomy(multi.id, two), "multi verdict stored");
    const std::string mlist = store.listJson(false);
    check(mlist.find("\"totalSize\":99") != std::string::npos && mlist.find("\"foldersCount\":1") != std::string::npos
              && mlist.find("\"allFolders\":false") != std::string::npos,
          "multi counts projected");

    check(store.applyGit(cap.id, "{\"branch\":\"main\"}") && store.listJson(false).find("\"git\":{\"branch\":\"main\"}") != std::string::npos,
          "git verdict stored on folder");
    check(!store.applyGit(multi.id, "{\"branch\":\"x\"}"), "git verdict refused on a non-folder");

    // Stream rows: compact, capped, no raw, secrets as tombstones.
    const std::string big(40000, 'x');
    const cb::AddResult text = store.addCapture({"text/plain"}, {memPayload("text/plain", big)}, 0);
    const cb::AddResult sec = store.addCapture({"text/plain", "x-kde-passwordmanagerhint"},
                                               {memPayload("text/plain", "stream-secret-bytes"),
                                                memPayload("x-kde-passwordmanagerhint", "secret")},
                                               0);
    std::vector<cb::StreamRow> rows;
    store.streamRows(&rows);
    const cb::StreamRow *textRow = nullptr;
    const cb::StreamRow *secRow = nullptr;
    for (const cb::StreamRow &r : rows) {
        if (r.id == text.id)
            textRow = &r;
        if (r.id == sec.id)
            secRow = &r;
    }
    check(textRow != nullptr && textRow->json.size() < cb::kStreamPreviewBytes + 300
              && textRow->json.find("\"raw\"") == std::string::npos,
          "stream text row capped, no raw");
    check(textRow != nullptr && textRow->json.find("\"imageW\"") == std::string::npos
              && textRow->json.find("\"pinned\"") == std::string::npos && textRow->json.find("\"git\"") == std::string::npos,
          "stream omits default fields");
    check(secRow != nullptr && secRow->json.find("\"type\":\"secret\"") != std::string::npos
              && secRow->json.find("stream-secret-bytes") == std::string::npos,
          "stream secret tombstone");
    check(!rows.empty() && rows.front().id == sec.id, "stream newest first");
    const std::string cut = std::string(cb::kStreamPreviewBytes - 1, 'a') + "\xE2\x82\xAC";
    const cb::AddResult euro = store.addCapture({"text/plain"}, {memPayload("text/plain", cut)}, 0);
    store.streamRows(&rows);
    for (const cb::StreamRow &r : rows)
        if (r.id == euro.id)
            check(r.json.find("\xE2\x82") == std::string::npos && r.json.find("\\ufffd") == std::string::npos,
                  "stream preview cut on a UTF-8 boundary");
}

// ---------------------------------------------------------------------------
// Command socket stream client

struct LineSock {
    int fd = -1;
    std::string buf;
    ~LineSock()
    {
        if (fd >= 0)
            ::close(fd);
    }
    bool open(const std::string &path)
    {
        fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
        struct sockaddr_un addr {};
        addr.sun_family = AF_UNIX;
        std::snprintf(addr.sun_path, sizeof(addr.sun_path), "%s", path.c_str());
        return fd >= 0 && ::connect(fd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) == 0;
    }
    void send(const std::string &line)
    {
        const std::string l = line + "\n";
        const ssize_t ignored = ::write(fd, l.data(), l.size());
        (void)ignored;
    }
    bool readLine(std::string *out, int timeoutMs)
    {
        const int64_t end = nowMsLocal() + timeoutMs;
        for (;;) {
            const std::size_t nl = buf.find('\n');
            if (nl != std::string::npos) {
                *out = buf.substr(0, nl);
                buf.erase(0, nl + 1);
                return true;
            }
            const int64_t left = end - nowMsLocal();
            if (left <= 0)
                return false;
            struct pollfd pfd {fd, POLLIN, 0};
            if (::poll(&pfd, 1, static_cast<int>(left)) <= 0)
                return false;
            char tmp[65536];
            const ssize_t n = ::read(fd, tmp, sizeof(tmp));
            if (n <= 0)
                return false;
            buf.append(tmp, static_cast<std::size_t>(n));
        }
    }
    // Next line containing `needle` (others skipped), or empty.
    std::string until(const std::string &needle, int timeoutMs)
    {
        const int64_t end = nowMsLocal() + timeoutMs;
        std::string line;
        while (nowMsLocal() < end) {
            if (!readLine(&line, static_cast<int>(end - nowMsLocal())))
                break;
            if (line.find(needle) != std::string::npos)
                return line;
        }
        return "";
    }
};

std::string jsonField(const std::string &frame, const std::string &key)
{
    const std::string k = "\"" + key + "\":";
    const std::size_t at = frame.find(k);
    if (at == std::string::npos)
        return "";
    std::size_t b = at + k.size();
    if (b < frame.size() && frame[b] == '"') {
        const std::size_t e = frame.find('"', b + 1);
        return e == std::string::npos ? "" : frame.substr(b + 1, e - b - 1);
    }
    std::size_t e = b;
    while (e < frame.size() && frame[e] != ',' && frame[e] != '}')
        e++;
    return frame.substr(b, e - b);
}

void streamChecks(DBusConnection *conn, const std::string &root, const std::string &runtime)
{
    const std::string sockPath = runtime + "/clipboard.sock";
    check(fileMode(sockPath) == 0600, "socket mode 0600");
    check(::access((runtime + "/pub").c_str(), F_OK) != 0, "no publication dir");
    LineSock s;
    check(s.open(sockPath), "stream client connects");
    s.send("sub - 0");
    std::string ack;
    check(s.readLine(&ack, 3000) && ack.find("\"t\":\"ack\"") != std::string::npos && ack.find("\"ok\":true") != std::string::npos,
          "sub acked first");
    const std::string full = s.until("\"t\":\"sync\"", 3000);
    check(full.find("\"full\":true") != std::string::npos && full.find("\"order\":[") != std::string::npos, "first sync is full");
    const std::string epoch = jsonField(full, "epoch");
    check(epoch.size() == 16, "sync carries the process epoch");

    s.send("copy hello%20stream%20%E2%9C%93");
    std::string copyAck = s.until("\"t\":\"ack\"", 3000);
    check(copyAck.find("\"ok\":true") != std::string::npos, "copy acked");
    const std::string d1 = s.until("hello stream \xE2\x9C\x93", 3000);
    check(d1.find("\"full\":false") != std::string::npos, "copy reaches the stream as a delta");
    s.send("copy second%20entry");
    s.until("\"t\":\"ack\"", 3000);
    const std::string d2 = s.until("second entry", 3000);
    check(!d2.empty() && d2.find("hello stream") == std::string::npos, "delta carries only changed rows");
    const std::string rev = jsonField(d2, "rev");

    {
        LineSock again;
        again.open(sockPath);
        again.send("sub " + epoch + " " + rev);
        const std::string resync = again.until("\"t\":\"sync\"", 3000);
        check(resync.find("\"full\":false") != std::string::npos && resync.find("\"rows\":[]") != std::string::npos,
              "reconnect at current rev gets an empty delta");
        LineSock other;
        other.open(sockPath);
        other.send("sub 0000000000000000 " + rev);
        check(other.until("\"t\":\"sync\"", 3000).find("\"full\":true") != std::string::npos, "foreign epoch gets a full frame");
    }

    // File row: background anatomy lands in the stream, probe answers a
    // preview, the validator answers same.
    const std::string note = root + "/probe-note.txt";
    writeFile(note, "probe body line\n");
    OfferCall offer = startOfferAsync(conn, "text/uri-list");
    bool stored = false;
    check(finishOffer(conn, &offer, "file://" + note + "\r\n", &stored) && stored, "file row offered");
    const std::string withMeta = s.until("\"fileMeta\":{", 5000);
    check(withMeta.find("probe-note.txt") != std::string::npos && withMeta.find("\"fileSize\":16") != std::string::npos,
          "background anatomy streamed");
    DBusMessage *lr = callBlock(conn, "List", "s", "normal");
    const std::string list = replyString(lr);
    if (lr != nullptr)
        dbus_message_unref(lr);
    const uint32_t fileId = static_cast<uint32_t>(std::atoi(jsonField(list, "id").c_str()));
    s.send("probe " + std::to_string(fileId));
    const std::string prev = s.until("\"t\":\"preview\"", 5000);
    check(prev.find("\"kind\":\"textfile\"") != std::string::npos && prev.find("probe body line") != std::string::npos,
          "probe answers a text preview");
    const std::string tag = jsonField(prev, "tag");
    s.send("probe " + std::to_string(fileId) + " " + tag);
    check(s.until("\"t\":\"preview\"", 5000).find("\"same\":true") != std::string::npos, "probe with current tag answers same");
    s.send("probe 4000000000");
    check(s.until("\"t\":\"ack\"", 3000).find("\"ok\":false") != std::string::npos, "probe of an unknown id refused");
    s.send("copy %zz");
    check(s.until("\"t\":\"ack\"", 3000).find("\"ok\":false") != std::string::npos, "malformed copy refused");

    // Deleting the file makes the next probe flag the row missing.
    ::unlink(note.c_str());
    s.send("probe " + std::to_string(fileId) + " " + tag);
    check(!s.until("\"missing\":true", 5000).empty(), "vanished file flagged missing via the stream");
}

// ---------------------------------------------------------------------------
// File size and deleted-byte hygiene

off_t fileSize(const std::string &path)
{
    struct stat st {};
    return ::stat(path.c_str(), &st) == 0 ? st.st_size : -1;
}

int pragmaOf(const std::string &dbPath, const char *pragma)
{
    sqlite3 *db = nullptr;
    int v = -1;
    if (sqlite3_open_v2(dbPath.c_str(), &db, SQLITE_OPEN_READONLY, nullptr) == SQLITE_OK) {
        sqlite3_stmt *st = nullptr;
        if (sqlite3_prepare_v2(db, pragma, -1, &st, nullptr) == SQLITE_OK) {
            if (sqlite3_step(st) == SQLITE_ROW)
                v = sqlite3_column_int(st, 0);
            sqlite3_finalize(st);
        }
    }
    sqlite3_close(db);
    return v;
}

void vacuumChecks()
{
    const std::string root = makeTempDir("vb-clip-vac-");
    const std::string state = root + "/state";
    const std::string runtime = root + "/runtime";
    const std::string dbPath = state + "/clipboard.db";
    {
        cb::Store store(state, runtime);
        check(store.open(), "vacuum store open");
        for (int i = 0; i < 4; i++)
            store.addCapture({"text/plain"}, {memPayload("text/plain", std::string(1 << 20, static_cast<char>('a' + i)))}, 0);
    }
    check(pragmaOf(dbPath, "PRAGMA auto_vacuum") == 2, "fresh store uses incremental auto-vacuum");
    // An old build's file: no auto-vacuum.
    {
        sqlite3 *db = nullptr;
        sqlite3_open(dbPath.c_str(), &db);
        sqlite3_exec(db, "PRAGMA auto_vacuum=NONE; VACUUM;", nullptr, nullptr, nullptr);
        sqlite3_close(db);
    }
    check(pragmaOf(dbPath, "PRAGMA auto_vacuum") == 0, "legacy file simulated");
    {
        cb::Store store(state, runtime);
        check(store.open(), "legacy store reopens");
        check(pragmaOf(dbPath, "PRAGMA auto_vacuum") == 2, "legacy file converted on open");
        const std::string marker = "zz-secure-delete-marker-0123456789";
        const cb::AddResult row = store.addCapture({"text/plain"}, {memPayload("text/plain", marker)}, 0);
        check(fileContains(dbPath, marker), "marker on disk while the row lives");
        check(store.removeEntry(row.id) && !fileContains(dbPath, marker), "deleted bytes zeroed on disk");
        const off_t full = fileSize(dbPath);
        check(full > 4 * (1 << 20), "file holds the payloads");
        check(store.clearBucket(false) >= 4, "history cleared");
        check(store.compact(), "compaction runs after a clear");
        const off_t after = fileSize(dbPath);
        check(after > 0 && after < 256 * 1024, "file shrinks after compaction (" + std::to_string(full) + " -> " + std::to_string(after) + ")");
        check(!store.compact(), "nothing left to compact");
    }
}

void busChecks()
{
    const std::string root = makeTempDir("vb-clip-bus-");
    check(!root.empty(), "bus temp dir");
    const std::string state = root + "/state";
    const std::string runtime = root + "/runtime";
    ::mkdir(state.c_str(), 0700);
    ::mkdir(runtime.c_str(), 0700);

    // Private session bus.
    std::string busAddress;
    int daemonPid = 0;
    {
        int fds[2];
        check(::pipe(fds) == 0, "daemon pipe");
        const pid_t pid = ::fork();
        if (pid == 0) {
            ::dup2(fds[1], 1);
            ::close(fds[0]);
            ::close(fds[1]);
            ::execlp("dbus-daemon", "dbus-daemon", "--session", "--print-address=1", "--print-pid=1",
                     "--fork", static_cast<char *>(nullptr));
            ::_exit(127);
        }
        ::close(fds[1]);
        std::string out;
        char buf[512];
        ssize_t n;
        const int fd = fds[0];
        // Read two lines with a bound.
        const int64_t deadline = nowMsLocal() + 5000;
        while (nowMsLocal() < deadline) {
            struct pollfd pfd {fd, POLLIN, 0};
            if (::poll(&pfd, 1, 200) > 0) {
                n = ::read(fd, buf, sizeof(buf));
                if (n <= 0)
                    break;
                out.append(buf, static_cast<std::size_t>(n));
                if (out.find('\n') != std::string::npos && out.find('\n', out.find('\n') + 1) != std::string::npos)
                    break;
            }
        }
        ::close(fd);
        const std::size_t nl = out.find('\n');
        if (nl != std::string::npos) {
            busAddress = out.substr(0, nl);
            daemonPid = std::atoi(out.c_str() + nl + 1);
        }
        check(!busAddress.empty(), "private bus started");
    }
    if (busAddress.empty())
        return;

    const std::string binary = serviceBinaryPath();
    const pid_t servicePid = spawnService(binary, state, runtime, busAddress);
    check(servicePid > 0, "service spawned");

    ::setenv("DBUS_SESSION_BUS_ADDRESS", busAddress.c_str(), 1);
    DBusError error;
    dbus_error_init(&error);
    DBusConnection *conn = dbus_bus_get(DBUS_BUS_SESSION, &error);
    check(conn != nullptr, "client connected to private bus");
    if (conn == nullptr) {
        ::kill(servicePid, SIGTERM);
        int status = 0;
        waitServiceExit(servicePid, 3000, &status);
        if (daemonPid > 0)
            ::kill(daemonPid, SIGTERM);
        return;
    }
    dbus_connection_add_filter(conn, &signalFilter, nullptr, nullptr);
    {
        DBusError merr;
        dbus_error_init(&merr);
        dbus_bus_add_match(conn, "type='signal',interface='org.vibranium.Clipboard1'", &merr);
        if (dbus_error_is_set(&merr))
            dbus_error_free(&merr);
    }

    // Wait for the service name.
    bool owned = false;
    for (int i = 0; i < 40 && !owned; i++) {
        DBusMessage *msg = dbus_message_new_method_call("org.freedesktop.DBus", "/org/freedesktop/DBus",
                                                        "org.freedesktop.DBus", "NameHasOwner");
        DBusMessageIter it;
        dbus_message_iter_init_append(msg, &it);
        const char *name = "org.vibranium.Clipboard";
        dbus_message_iter_append_basic(&it, DBUS_TYPE_STRING, &name);
        DBusError e2;
        dbus_error_init(&e2);
        DBusMessage *reply = dbus_connection_send_with_reply_and_block(conn, msg, 1000, &e2);
        dbus_message_unref(msg);
        if (reply != nullptr) {
            DBusMessageIter rit;
            if (dbus_message_iter_init(reply, &rit)) {
                dbus_bool_t v = FALSE;
                dbus_message_iter_get_basic(&rit, &v);
                owned = v == TRUE;
            }
            dbus_message_unref(reply);
        }
        if (dbus_error_is_set(&e2))
            dbus_error_free(&e2);
        if (!owned)
            ::usleep(100 * 1000);
    }
    check(owned, "service owns bus name");

    if (owned) {
        // A second instance must refuse the name.
        const pid_t second = spawnService(binary, state, runtime, busAddress);
        int secondStatus = 0;
        const bool secondExited = waitServiceExit(second, 5000, &secondStatus);
        check(secondExited && WIFEXITED(secondStatus) && WEXITSTATUS(secondStatus) != 0,
              "second instance exits nonzero");

        // Deferred Offer: first holds, second refused at once.
        OfferCall first = startOfferAsync(conn, "text/plain");
        check(first.pending != nullptr, "first offer in flight");
        OfferCall secondCall = startOfferAsync(conn, "text/plain");
        DBusMessage *busyReply = stealCompleted(conn, &secondCall, 3000);
        check(busyReply != nullptr && !replyBool(busyReply), "second offer refused immediately");
        if (busyReply != nullptr)
            dbus_message_unref(busyReply);
        if (secondCall.writeFd >= 0) {
            ::close(secondCall.writeFd);
            secondCall.writeFd = -1;
        }
        bool stored = false;
        check(finishOffer(conn, &first, "bus text entry", &stored) && stored, "first offer stored deferred");

        DBusMessage *listReply = callBlock(conn, "List", "s", "normal");
        const std::string list = replyString(listReply);
        if (listReply != nullptr)
            dbus_message_unref(listReply);
        check(list.find("bus text entry") != std::string::npos, "list shows offered text");

        // Parse the id out of the list row.
        uint32_t textId = 0;
        {
            const std::size_t at = list.find("\"id\":");
            if (at != std::string::npos)
                textId = static_cast<uint32_t>(std::atoi(list.c_str() + at + 5));
        }
        check(textId != 0, "list row id present");

        // Deduped re-copy still answers stored=true.
        {
            OfferCall again = startOfferAsync(conn, "text/plain");
            bool againStored = false;
            check(finishOffer(conn, &again, "bus text entry", &againStored) && againStored,
                  "deduped offer answers true");
        }

        // Image offer and Preview.
        uint32_t imageId = 0;
        {
            OfferCall img = startOfferAsync(conn, "image/png");
            bool imgStored = false;
            check(finishOffer(conn, &img, pngBytes(3, 2), &imgStored) && imgStored, "image offer stored");
            DBusMessage *l2 = callBlock(conn, "List", "s", "normal");
            const std::string list2 = replyString(l2);
            if (l2 != nullptr)
                dbus_message_unref(l2);
            // Newest row is the image.
            const std::size_t at = list2.find("\"id\":");
            if (at != std::string::npos)
                imageId = static_cast<uint32_t>(std::atoi(list2.c_str() + at + 5));
        }
        check(imageId != 0 && imageId != textId, "image row present");
        {
            DBusMessage *prev = callBlock(conn, "Preview", "u", static_cast<int>(imageId));
            const std::string path = replyString(prev);
            if (prev != nullptr)
                dbus_message_unref(prev);
            check(!path.empty() && path[0] == '/' && fileMode(path) == 0600, "preview returns abs path");
            DBusMessage *prevText = callBlock(conn, "Preview", "u", static_cast<int>(textId));
            const std::string textPath = replyString(prevText);
            if (prevText != nullptr)
                dbus_message_unref(prevText);
            check(textPath.empty(), "preview empty for text row");
        }

        // Secret offer stays in memory only.
        {
            OfferCall sec = startOfferAsync(conn, "application/x-keepassxc-secret");
            bool secStored = false;
            check(finishOffer(conn, &sec, "bus-secret-value", &secStored) && secStored, "secret offer stored");
            DBusMessage *l3 = callBlock(conn, "List", "s", "normal");
            const std::string list3 = replyString(l3);
            if (l3 != nullptr)
                dbus_message_unref(l3);
            check(list3.find("\"type\":\"secret\"") != std::string::npos, "secret tombstone listed");
            check(list3.find("bus-secret-value") == std::string::npos, "secret bytes not listed");
        }

        // Activate, Pin, Delete, Clear.
        {
            DBusMessage *act = callBlock(conn, "Activate", "u", static_cast<int>(textId));
            check(replyBool(act), "activate true");
            if (act != nullptr)
                dbus_message_unref(act);
            DBusMessage *pin = callBlock(conn, "Pin", "ub", static_cast<int>(textId), 1);
            check(replyBool(pin), "pin true");
            if (pin != nullptr)
                dbus_message_unref(pin);
            DBusMessage *pinnedList = callBlock(conn, "List", "s", "pinned");
            const std::string pinned = replyString(pinnedList);
            if (pinnedList != nullptr)
                dbus_message_unref(pinnedList);
            check(pinned.find("bus text entry") != std::string::npos, "pinned bucket holds row");
            DBusMessage *del = callBlock(conn, "Delete", "u", static_cast<int>(textId));
            check(replyBool(del), "delete true");
            if (del != nullptr)
                dbus_message_unref(del);
            DBusMessage *clr = callBlock(conn, "Clear", "s", "normal");
            check(replyUint(clr) > 0, "clear returns count");
            if (clr != nullptr)
                dbus_message_unref(clr);
            DBusMessage *after = callBlock(conn, "List", "s", "normal");
            check(replyString(after) == "[]", "normal bucket empty after clear");
            if (after != nullptr)
                dbus_message_unref(after);
        }

        // OfferAndSelect: success returns the row id, second in-flight is 0.
        {
            OfferCall selFirst = startOfferAsync(conn, "text/plain", "OfferAndSelect");
            OfferCall selSecond = startOfferAsync(conn, "text/plain", "OfferAndSelect");
            DBusMessage *selBusy = stealCompleted(conn, &selSecond, 3000);
            check(selBusy != nullptr && replyUint(selBusy) == 0,
                  "second OfferAndSelect refused with 0");
            if (selBusy != nullptr)
                dbus_message_unref(selBusy);
            if (selSecond.writeFd >= 0) {
                ::close(selSecond.writeFd);
                selSecond.writeFd = -1;
            }
            uint32_t selectId = 0;
            check(finishOfferSelect(conn, &selFirst, "select text entry", &selectId)
                      && selectId != 0,
                  "first OfferAndSelect returns stored row id");
            DBusMessage *selList = callBlock(conn, "List", "s", "normal");
            const std::string selectRows = replyString(selList);
            if (selList != nullptr)
                dbus_message_unref(selList);
            check(selectRows.find("select text entry") != std::string::npos,
                  "OfferAndSelect row stored");
            DBusMessage *selAct = callBlock(conn, "Activate", "u", static_cast<int>(selectId));
            check(replyBool(selAct), "OfferAndSelect row activates");
            if (selAct != nullptr)
                dbus_message_unref(selAct);
        }

        // Shell stream over the command socket, then Changed monotonicity.
        streamChecks(conn, root, runtime);
        pumpBus(conn, 300);
        check(!g_changedRevisions.empty(), "changed signals received");
        bool monotonic = true;
        for (std::size_t i = 1; i < g_changedRevisions.size(); i++)
            if (g_changedRevisions[i] <= g_changedRevisions[i - 1])
                monotonic = false;
        check(monotonic, "changed revisions monotonic");
    }

    // Restart persistence over the bus.
    ::kill(servicePid, SIGTERM);
    int status = 0;
    check(waitServiceExit(servicePid, 5000, &status) && WIFEXITED(status) && WEXITSTATUS(status) == 0,
          "service exits 0 on SIGTERM");
    const pid_t again = spawnService(binary, state, runtime, busAddress);
    bool ownedAgain = false;
    for (int i = 0; i < 40 && !ownedAgain; i++) {
        DBusMessage *msg = dbus_message_new_method_call("org.freedesktop.DBus", "/org/freedesktop/DBus",
                                                        "org.freedesktop.DBus", "NameHasOwner");
        DBusMessageIter it;
        dbus_message_iter_init_append(msg, &it);
        const char *name = "org.vibranium.Clipboard";
        dbus_message_iter_append_basic(&it, DBUS_TYPE_STRING, &name);
        DBusError e2;
        dbus_error_init(&e2);
        DBusMessage *reply = dbus_connection_send_with_reply_and_block(conn, msg, 1000, &e2);
        dbus_message_unref(msg);
        if (reply != nullptr) {
            DBusMessageIter rit;
            if (dbus_message_iter_init(reply, &rit)) {
                dbus_bool_t v = FALSE;
                dbus_message_iter_get_basic(&rit, &v);
                ownedAgain = v == TRUE;
            }
            dbus_message_unref(reply);
        }
        if (dbus_error_is_set(&e2))
            dbus_error_free(&e2);
        if (!ownedAgain)
            ::usleep(100 * 1000);
    }
    check(ownedAgain, "service restarts and reowns name");
    if (ownedAgain) {
        DBusMessage *listReply = callBlock(conn, "List", "s", "normal");
        const std::string list = replyString(listReply);
        if (listReply != nullptr)
            dbus_message_unref(listReply);
        check(list.find("\"type\":\"secret\"") == std::string::npos, "secret gone after restart");
    }
    ::kill(again, SIGTERM);
    waitServiceExit(again, 5000, &status);
    if (daemonPid > 0)
        ::kill(daemonPid, SIGTERM);
    dbus_connection_unref(conn);
}

} // namespace

int main()
{
    storeChecks();
    probeChecks();
    workerChecks();
    anatomyChecks();
    vacuumChecks();
    busChecks();
    std::printf("%d checks, %d failed\n", g_checks, g_failed);
    std::fflush(stdout);
    return g_failed == 0 ? 0 : 1;
}
