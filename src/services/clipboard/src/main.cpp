// vb-core-clipboard entry point: one poll loop over the signal pipe,
// the D-Bus connection, the Wayland connection, capture pipes, the
// in-flight Offer fd, selection send pipes, the command socket and the
// probe worker's completion eventfd. Blocking filesystem/git/media
// probes run on the probe worker thread (worker.h); everything else,
// including every SQLite access, stays on this loop.

#include "json.h"
#include "store.h"
#include "worker.h"
#include "vb/paths/paths.h"

#include <ext-data-control-v1-client-protocol.h>
#include <wlr-data-control-unstable-v1-client-protocol.h>
#include <wayland-client.h>

#include <dbus/dbus.h>
#include <link.h>
#include <malloc.h>
#include <poll.h>
#include <sys/mman.h>

#include <algorithm>
#include <cerrno>
#include <chrono>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <set>
#include <string>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/random.h>
#include <sys/un.h>
#include <unistd.h>
#include <unordered_map>
#include <vector>

namespace {

int g_signalWriteFd = -1;

void onSignal(int)
{
    const int saved = errno;
    if (g_signalWriteFd >= 0) {
        const char byte = 1;
        const ssize_t ignored = ::write(g_signalWriteFd, &byte, 1);
        (void)ignored;
    }
    errno = saved;
}

int64_t nowMs()
{
    struct timespec ts {};
    ::clock_gettime(CLOCK_REALTIME, &ts);
    return static_cast<int64_t>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}

std::string baseNameOf(const char *path)
{
    const char *slash = std::strrchr(path, '/');
    return slash != nullptr ? std::string(slash + 1) : std::string(path);
}

bool writeAllFd(int fd, const void *data, std::size_t len)
{
    const unsigned char *p = static_cast<const unsigned char *>(data);
    std::size_t done = 0;
    while (done < len) {
        const ssize_t n = ::write(fd, p + done, len - done);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return false;
        }
        if (n == 0)
            return false;
        done += static_cast<std::size_t>(n);
    }
    return true;
}

std::string trimAsciiStr(const std::string &s)
{
    std::size_t b = 0;
    std::size_t e = s.size();
    auto ws = [](char c) { return c == ' ' || c == '\t' || c == '\r' || c == '\n'; };
    while (b < e && ws(s[b]))
        b++;
    while (e > b && ws(s[e - 1]))
        e--;
    return s.substr(b, e - b);
}

bool startsWithStr(const std::string &s, const char *prefix)
{
    const std::size_t n = std::strlen(prefix);
    return s.size() >= n && s.compare(0, n, prefix) == 0;
}

// Drops resident clean file-backed pages (shared libraries and this
// binary) so an idle service does not hold library pages it is not
// using. Pages refault from the page cache on next use. Read-only data
// is as safe to drop as text; writable segments (which include the
// relocated RELRO area) are kept because their contents are not in the
// backing file.
void trimResidentPages()
{
    const long pageSize = ::sysconf(_SC_PAGESIZE);
    if (pageSize <= 0)
        return;
    uintptr_t pageMask = static_cast<uintptr_t>(pageSize - 1);
    ::malloc_trim(0);
    ::dl_iterate_phdr(
        [](struct dl_phdr_info *info, size_t, void *data) -> int {
            const uintptr_t pageMask = *static_cast<const uintptr_t *>(data);
            const char *name = info->dlpi_name != nullptr ? info->dlpi_name : "";
            if (name[0] != '\0' && name[0] != '/')
                return 0;
            for (int i = 0; i < info->dlpi_phnum; i++) {
                const ElfW(Phdr) &ph = info->dlpi_phdr[i];
                if (ph.p_type != PT_LOAD || (ph.p_flags & PF_W) != 0 || ph.p_filesz == 0)
                    continue;
                const uintptr_t lo = (info->dlpi_addr + ph.p_vaddr) & ~pageMask;
                const uintptr_t hi = (info->dlpi_addr + ph.p_vaddr + ph.p_filesz + pageMask) & ~pageMask;
                if (hi > lo)
                    ::madvise(reinterpret_cast<void *>(lo), hi - lo, MADV_DONTNEED);
            }
            return 0;
        },
        &pageMask);
}

} // namespace

struct Service {
    cb::Store &store;
    std::string prog;
    bool verbose = false;
    bool quit = false;

    // D-Bus watch state.
    DBusConnection *conn = nullptr;
    int dbusFd = -1;
    unsigned dbusWatchFlags = 0;

    // In-flight Offer/OfferAndSelect (single-flight, deferred reply).
    DBusMessage *heldOffer = nullptr;
    bool offerSelect = false;
    int offerFd = -1;
    int offerStageFd = -1;
    std::string offerStagePath;
    std::string offerMem;
    bool offerInMem = false;
    std::string offerMime;
    uint64_t offerSize = 0;
    int64_t offerDeadlineMs = 0;
    int offerBusyRejections = 0;

    // Wayland.
    wl_display *display = nullptr;
    wl_registry *registry = nullptr;
    void *extManager = nullptr;
    void *zwlrManager = nullptr;
    std::vector<wl_seat *> seats;
    struct Device {
        void *proxy = nullptr;
        bool ext = true;
        wl_seat *seat = nullptr;
    };
    std::vector<Device> devices;
    void *primaryDevice = nullptr;
    bool wlPrepared = false;
    bool wlBroken = false;
    // Set by registry setup once the data-control choice is final; seats
    // announced later (hotplug) get their device on arrival.
    bool devicesReady = false;
    int exitCode = 0;

    struct OfferInfo {
        void *proxy = nullptr;
        bool ext = true;
        bool fromPrimary = false;
        std::vector<std::string> mimes;
    };
    std::vector<OfferInfo> offers;

    struct SourceInfo {
        void *proxy = nullptr;
        bool ext = true;
        uint32_t entryId = 0;
        int tag = 0;
        std::vector<cb::OfferItem> items;
    };
    std::vector<SourceInfo> sources;
    int nextSourceTag = 1;

    // Echo suppression: swallow one exactly-matching mime list per
    // device this process offers or clears the selection on.
    bool echoArmed = false;
    bool echoClear = false;
    std::vector<std::string> echoMimes;
    int echoArmedCount = 0;
    uint32_t currentOfferId = 0;

    struct Stage {
        std::string mime;
        int readFd = -1;
        int stageFd = -1;
        std::string path;
        std::string mem;
        bool inMem = false;
        uint64_t size = 0;
        bool done = false;
        bool bad = false;
    };
    struct Capture {
        bool active = false;
        void *offerProxy = nullptr;
        bool ext = true;
        std::vector<std::string> offered;
        std::vector<std::string> readList;
        std::vector<Stage> stages;
        bool hintPhase = false;
        bool secretLikely = false;
        int64_t deadlineMs = 0;
    };
    Capture capture;

    struct Send {
        int fd = -1;
        int sourceTag = 0;
        cb::OfferItem item;
        sqlite3_blob *blob = nullptr;
        uint64_t blobOff = 0;
        uint64_t blobLen = 0;
        char buf[65536];
        std::size_t bufLen = 0;
        std::size_t bufPos = 0;
        bool eof = false;
    };
    std::vector<Send> sends;

    // Command socket (the shell's mutation channel; see
    // handleSockLine). One line per command, one JSON reply line.
    int sockListenFd = -1;
    std::string sockPath;
    struct SockClient {
        int fd = -1;
        uint64_t token = 0;
        std::string in;
        std::string out;
        std::size_t outPos = 0;
        bool subscribed = false;
        bool dead = false;
        uint64_t rev = 0;
    };
    std::vector<SockClient> sockClients;
    uint64_t nextClientToken = 1;
    static constexpr std::size_t kMaxSockClients = 16;
    static constexpr std::size_t kMaxSockLine = 256 * 1024;
    static constexpr std::size_t kMaxClientBacklog = 32u << 20;

    // Shell stream state (see refreshStream).
    std::string epochHex;
    uint64_t streamRev = 0;
    std::vector<uint32_t> streamOrder;
    struct RowState {
        uint64_t hash = 0;
        uint64_t ver = 0;
    };
    std::unordered_map<uint32_t, RowState> rowState;
    bool streamDirty = false;

    // Probe worker and the per-row probe bookkeeping it feeds.
    cb::ProbeWorker worker;
    static constexpr int64_t kGitStaleMs = 15000;
    static constexpr int64_t kWalkStaleMs = 60000;
    std::unordered_map<uint32_t, int64_t> walkedAt;
    struct GitState {
        bool repo = false;
        uint64_t fingerprint = 0;
        int64_t probedMs = 0;
        cb::probe::GitInfo info;
    };
    std::unordered_map<uint32_t, GitState> gitState;

    static constexpr int64_t kIdleTrimDelayMs = 1500;
    int64_t trimAtMs = 0;

    explicit Service(cb::Store &s) : store(s) {}

    void logLine(const std::string &text)
    {
        std::fprintf(stderr, "%s: %s\n", prog.c_str(), text.c_str());
        std::fflush(stderr);
    }
    void vlog(const std::string &text)
    {
        if (verbose)
            logLine(text);
    }

    // --- change fan-out ---
    // Every store mutation lands here: the D-Bus Changed signal goes
    // out now, the shell stream is marked dirty and flushed once at the
    // end of the loop turn (so a capture that also trims the history
    // reaches subscribers as one frame), and the resident-page trim is
    // pushed back until the service has been quiet for a moment.
    void emitChanged()
    {
        if (conn == nullptr)
            return;
        DBusMessage *msg = dbus_message_new_signal("/org/vibranium/Clipboard1",
                                                   "org.vibranium.Clipboard1", "Changed");
        if (msg == nullptr)
            return;
        const uint32_t rev = store.revision();
        dbus_message_append_args(msg, DBUS_TYPE_UINT32, &rev, DBUS_TYPE_INVALID);
        dbus_connection_send(conn, msg, nullptr);
        dbus_message_unref(msg);
        dbus_connection_flush(conn);
    }

    void publishAndChanged()
    {
        emitChanged();
        streamDirty = true;
        trimAtMs = nowMs() + kIdleTrimDelayMs;
    }

    // --- shell stream -------------------------------------------------
    // Rows are versioned by content: each flush serializes the (small,
    // capped) row set, hashes every row, and stamps the rows whose hash
    // moved with the next stream revision. A subscriber holding
    // revision R receives only the rows stamped after R plus the full
    // id order (which carries deletions and moves). Versions live in
    // memory under a per-process epoch; a client presenting another
    // epoch gets a full frame.
    static uint64_t fnv1a(const std::string &s)
    {
        uint64_t h = 1469598103934665603ull;
        for (const unsigned char c : s) {
            h ^= c;
            h *= 1099511628211ull;
        }
        return h;
    }

    void refreshStream(std::vector<cb::StreamRow> *rows)
    {
        store.streamRows(rows);
        const uint64_t bump = streamRev + 1;
        bool moved = false;
        std::unordered_map<uint32_t, RowState> next;
        next.reserve(rows->size());
        std::vector<uint32_t> newOrder;
        newOrder.reserve(rows->size());
        for (const cb::StreamRow &r : *rows) {
            const uint64_t h = fnv1a(r.json);
            const auto it = rowState.find(r.id);
            if (it != rowState.end() && it->second.hash == h) {
                next.emplace(r.id, it->second);
            } else {
                next.emplace(r.id, RowState{h, bump});
                moved = true;
            }
            newOrder.push_back(r.id);
        }
        if (newOrder != streamOrder)
            moved = true;
        if (moved)
            streamRev = bump;
        rowState.swap(next);
        streamOrder.swap(newOrder);
        // Probe bookkeeping follows the rows it describes.
        for (auto it = gitState.begin(); it != gitState.end();)
            it = rowState.count(it->first) ? std::next(it) : gitState.erase(it);
        for (auto it = walkedAt.begin(); it != walkedAt.end();)
            it = rowState.count(it->first) ? std::next(it) : walkedAt.erase(it);
    }

    void sendSync(SockClient &client, const std::vector<cb::StreamRow> &rows, bool full)
    {
        std::string frame;
        frame.reserve(256);
        frame += "{\"t\":\"sync\",\"epoch\":\"" + epochHex + "\",\"rev\":" + std::to_string(streamRev);
        frame += full ? ",\"full\":true,\"order\":[" : ",\"full\":false,\"order\":[";
        for (std::size_t i = 0; i < streamOrder.size(); i++) {
            if (i > 0)
                frame.push_back(',');
            frame += std::to_string(streamOrder[i]);
        }
        frame += "],\"rows\":[";
        bool first = true;
        for (const cb::StreamRow &r : rows) {
            const auto it = rowState.find(r.id);
            if (!full && it != rowState.end() && it->second.ver <= client.rev)
                continue;
            if (!first)
                frame.push_back(',');
            first = false;
            frame += r.json;
        }
        frame += "]}\n";
        client.rev = streamRev;
        queueOut(client, frame);
    }

    void flushStream()
    {
        if (!streamDirty)
            return;
        streamDirty = false;
        bool any = false;
        for (const SockClient &c : sockClients)
            any = any || (c.subscribed && !c.dead);
        if (!any)
            return; // versions are assigned at the next refresh anyway
        std::vector<cb::StreamRow> rows;
        refreshStream(&rows);
        for (SockClient &c : sockClients)
            if (c.subscribed && !c.dead && c.rev < streamRev)
                sendSync(c, rows, false);
    }

    // --- probes -------------------------------------------------------
    static cb::ProbeJob jobFor(const cb::ProbeTarget &t)
    {
        cb::ProbeJob job;
        job.id = t.id;
        job.paths = t.paths;
        job.anatomy = true;
        job.walk = t.walk;
        job.image = t.image;
        return job;
    }

    void attachGit(cb::ProbeJob &job, bool force)
    {
        job.git = true;
        job.gitForce = force;
        const auto it = gitState.find(job.id);
        if (it != gitState.end() && it->second.repo) {
            job.gitHavePrev = true;
            job.gitFingerprint = it->second.fingerprint;
            job.gitPrev = it->second.info;
        }
    }

    // Background look at one row (fresh capture) or every row (startup).
    void scheduleBackground(const cb::ProbeTarget &t, bool withGit)
    {
        cb::ProbeJob job = jobFor(t);
        if (withGit && t.git)
            attachGit(job, false);
        worker.post(std::move(job));
    }

    void scheduleStartupProbes()
    {
        for (const cb::ProbeTarget &t : store.probeTargets())
            scheduleBackground(t, true);
    }

    void queuePreview(SockClient &client, uint32_t id, uint64_t tag, bool same, const std::string &data)
    {
        std::string frame = "{\"t\":\"preview\",\"id\":" + std::to_string(id);
        if (tag != 0) {
            char hex[24];
            std::snprintf(hex, sizeof(hex), "%016llx", static_cast<unsigned long long>(tag));
            frame += ",\"tag\":\"" + std::string(hex) + "\"";
        }
        if (same)
            frame += ",\"same\":true";
        else
            frame += ",\"data\":" + (data.empty() ? std::string("{\"kind\":\"inline\"}") : data);
        frame += "}\n";
        queueOut(client, frame);
    }

    // The panel settled on a row: refresh its anatomy, revalidate its git
    // card (forced once the verdict is older than kGitStaleMs, since
    // unstaged edits move no repository file) and build its file preview.
    bool requestProbe(SockClient &client, uint32_t id, uint64_t tag)
    {
        const std::optional<cb::ProbeTarget> target = store.probeTarget(id);
        if (!target) {
            if (!store.exists(id))
                return false;
            queuePreview(client, id, 0, false, ""); // nothing on disk to look at
            return true;
        }
        cb::ProbeJob job = jobFor(*target);
        job.interactive = true;
        job.client = client.token;
        const int64_t now = nowMs();
        if (target->paths.size() == 1 && target->kind == "folder") {
            const auto w = walkedAt.find(id);
            job.walk = job.walk || w == walkedAt.end() || now - w->second > kWalkStaleMs;
        }
        if (target->git) {
            const auto g = gitState.find(id);
            attachGit(job, g == gitState.end() || now - g->second.probedMs > kGitStaleMs);
        }
        if (target->kind == "file" && target->paths.size() == 1) {
            job.preview = true;
            job.previewTag = tag;
        }
        worker.post(std::move(job));
        return true;
    }

    void applyProbeResults()
    {
        bool changed = false;
        for (cb::ProbeResult &r : worker.drain()) {
            if (r.aborted)
                continue;
            if (r.anatomyDone) {
                if (r.anatomy.walked)
                    walkedAt[r.id] = nowMs();
                if (store.applyAnatomy(r.id, r.anatomy)) {
                    changed = true;
                    vlog("probe anatomy id=" + std::to_string(r.id));
                    // A plain-file guess corrected to a folder now has a
                    // git card to look for.
                    if (!r.gitDone && !gitState.count(r.id))
                        if (const auto t = store.probeTarget(r.id); t && t->git)
                            scheduleBackground(*t, true);
                }
            }
            if (r.gitDone) {
                GitState &g = gitState[r.id];
                g.probedMs = nowMs();
                if (!r.gitRepo) {
                    g = GitState{false, 0, g.probedMs, {}};
                    changed = store.applyGit(r.id, "") || changed;
                } else if (!r.gitUnchanged) {
                    g.repo = true;
                    g.fingerprint = r.gitFingerprint;
                    g.info = r.git;
                    changed = store.applyGit(r.id, cb::probe::gitInfoJson(r.git)) || changed;
                }
            }
            if (r.interactive) {
                for (SockClient &c : sockClients) {
                    if (c.token != r.client || c.dead)
                        continue;
                    if (r.previewDone)
                        queuePreview(c, r.id, r.previewTag, r.previewSame, r.previewJson);
                    else
                        queuePreview(c, r.id, 0, false, "");
                }
            }
        }
        if (changed)
            publishAndChanged();
        // Probe work (or the worker's idle exit) touched heap and code
        // pages: give them back once things are quiet.
        trimAtMs = nowMs() + kIdleTrimDelayMs;
    }

    // --- command socket ---------------------------------------------
    // <runtimeDir>/clipboard.sock (mode 0600) is the shell's channel.
    // Client lines (one command each, exactly one ack line back):
    //   sub <epoch|-> <rev>        subscribe to the row stream
    //   activate <id> | pin <id> <0|1> | delete <id> | clear <bucket>
    //   probe <id> [<tag>]         look at a row's files (panel selection)
    //   copy <percent-encoded>     store text and take the selection
    // Server frames, one JSON object per line:
    //   {"t":"ack","ok":bool,...}  in command order
    //   {"t":"sync",...}           row stream (subscribers only)
    //   {"t":"preview",...}        answer to probe, requester only
    // Each mutation runs the same store call, Changed emission and
    // stream flush as the D-Bus method of the same name.
    bool listenSocket(const std::string &path)
    {
        ::unlink(path.c_str());
        const int fd = ::socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC | SOCK_NONBLOCK, 0);
        if (fd < 0)
            return false;
        struct sockaddr_un addr {};
        addr.sun_family = AF_UNIX;
        if (path.size() >= sizeof(addr.sun_path)) {
            ::close(fd);
            return false;
        }
        std::memcpy(addr.sun_path, path.data(), path.size());
        addr.sun_path[path.size()] = '\0';
        // The umask covers the bind-to-chmod window.
        const mode_t old = ::umask(0177);
        const bool bound = ::bind(fd, reinterpret_cast<struct sockaddr *>(&addr), sizeof(addr)) == 0;
        ::umask(old);
        if (!bound || ::listen(fd, 8) != 0 || ::chmod(path.c_str(), 0600) != 0) {
            ::close(fd);
            ::unlink(path.c_str());
            return false;
        }
        sockListenFd = fd;
        sockPath = path;
        return true;
    }

    void closeSocket()
    {
        if (sockListenFd >= 0) {
            ::close(sockListenFd);
            sockListenFd = -1;
        }
        for (const SockClient &client : sockClients)
            ::close(client.fd);
        sockClients.clear();
        if (!sockPath.empty()) {
            ::unlink(sockPath.c_str());
            sockPath.clear();
        }
    }

    static bool parseSockId(const std::string &text, uint32_t *id)
    {
        if (text.empty() || text.size() > 10)
            return false;
        uint64_t value = 0;
        for (const char c : text) {
            if (c < '0' || c > '9')
                return false;
            value = value * 10 + static_cast<uint64_t>(c - '0');
        }
        if (value > 0xffffffffULL)
            return false;
        *id = static_cast<uint32_t>(value);
        return *id != 0;
    }

    static bool parseHex64(const std::string &text, uint64_t *out)
    {
        if (text.empty() || text.size() > 16)
            return false;
        uint64_t v = 0;
        for (const char c : text) {
            int d = -1;
            if (c >= '0' && c <= '9')
                d = c - '0';
            else if (c >= 'a' && c <= 'f')
                d = c - 'a' + 10;
            else if (c >= 'A' && c <= 'F')
                d = c - 'A' + 10;
            if (d < 0)
                return false;
            v = (v << 4) | static_cast<uint64_t>(d);
        }
        *out = v;
        return true;
    }

    static bool percentDecodeStrict(const std::string &in, std::string *out)
    {
        out->clear();
        out->reserve(in.size());
        std::size_t next = 0;
        while (next < in.size()) {
            const char c = in[next++];
            if (c != '%') {
                out->push_back(c);
                continue;
            }
            if (next + 1 >= in.size())
                return false;
            uint64_t v = 0;
            if (!parseHex64(in.substr(next, 2), &v))
                return false;
            out->push_back(static_cast<char>(v));
            next += 2;
        }
        return true;
    }

    // Appends to the client's write queue and pushes what the socket
    // takes now; the rest drains on POLLOUT. A client that stops reading
    // is dropped at kMaxClientBacklog and resyncs when it reconnects.
    void queueOut(SockClient &client, const std::string &data)
    {
        if (client.dead)
            return;
        if (client.out.size() - client.outPos + data.size() > kMaxClientBacklog) {
            client.dead = true;
            return;
        }
        client.out += data;
        drainOut(client);
    }

    void drainOut(SockClient &client)
    {
        while (!client.dead && client.outPos < client.out.size()) {
            const ssize_t n = ::send(client.fd, client.out.data() + client.outPos,
                                     client.out.size() - client.outPos, MSG_NOSIGNAL);
            if (n > 0) {
                client.outPos += static_cast<std::size_t>(n);
                continue;
            }
            if (n < 0 && errno == EINTR)
                continue;
            if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
                break;
            client.dead = true;
        }
        if (client.outPos >= client.out.size()) {
            client.out.clear();
            client.out.shrink_to_fit();
            client.outPos = 0;
        } else if (client.outPos > 65536) {
            client.out.erase(0, client.outPos);
            client.outPos = 0;
        }
    }

    std::string handleSockLine(SockClient &client, const std::string &lineIn)
    {
        const std::string line = trimAsciiStr(lineIn);
        std::vector<std::string> tok;
        std::size_t pos = 0;
        while (pos < line.size() && tok.size() < 4) {
            const std::size_t sp = line.find_first_of(" \t", pos);
            tok.push_back(line.substr(pos, sp == std::string::npos ? sp : sp - pos));
            if (sp == std::string::npos)
                break;
            pos = line.find_first_not_of(" \t", sp);
            if (pos == std::string::npos)
                break;
        }
        const auto reply = [](bool ok) {
            return std::string(ok ? "{\"t\":\"ack\",\"ok\":true}\n" : "{\"t\":\"ack\",\"ok\":false}\n");
        };
        if (tok.empty())
            return "{\"t\":\"ack\",\"ok\":false,\"error\":\"bad-command\"}\n";
        const std::string &verb = tok[0];
        if (verb == "sub" && tok.size() == 3) {
            uint64_t rev = 0;
            // A client that is behind gets only the changes. An unknown epoch or a
            // revision from the future gets everything.
            const bool revOk = std::all_of(tok[2].begin(), tok[2].end(), [](char c) { return c >= '0' && c <= '9'; })
                && !tok[2].empty() && tok[2].size() < 20;
            if (revOk)
                rev = std::strtoull(tok[2].c_str(), nullptr, 10);
            std::vector<cb::StreamRow> rows;
            refreshStream(&rows);
            const bool full = !revOk || tok[1] != epochHex || rev > streamRev;
            client.subscribed = true;
            client.rev = full ? 0 : rev;
            // The ack precedes the frame it announces.
            queueOut(client, reply(true));
            sendSync(client, rows, full);
            return std::string();
        }
        if (verb == "probe" && (tok.size() == 2 || tok.size() == 3)) {
            uint32_t id = 0;
            uint64_t tag = 0;
            if (!parseSockId(tok[1], &id) || (tok.size() == 3 && !parseHex64(tok[2], &tag)))
                return reply(false);
            return reply(requestProbe(client, id, tag));
        }
        if (verb == "copy" && tok.size() == 2) {
            std::string text;
            if (!percentDecodeStrict(tok[1], &text) || text.empty() || text.size() > cb::kMaxEntryBytes)
                return reply(false);
            cb::PayloadIn in;
            in.mime = "text/plain;charset=utf-8";
            in.inMem = true;
            in.size = text.size();
            in.mem = std::move(text);
            return reply(commitPayloads({in.mime}, {in}));
        }
        if (tok.size() == 2 && verb == "activate") {
            uint32_t id = 0;
            if (!parseSockId(tok[1], &id))
                return reply(false);
            const bool ok = store.canOffer(id) && store.activatePromote(id, nowMs());
            if (ok) {
                publishAndChanged();
                offerSelectionFor(id);
            }
            return reply(ok);
        }
        if (tok.size() == 3 && verb == "pin" && (tok[2] == "0" || tok[2] == "1")) {
            uint32_t id = 0;
            if (!parseSockId(tok[1], &id))
                return reply(false);
            const uint32_t before = store.revision();
            const bool ok = store.setPinned(id, tok[2] == "1");
            if (ok && store.revision() != before)
                publishAndChanged();
            return reply(ok);
        }
        if (tok.size() == 2 && verb == "delete") {
            uint32_t id = 0;
            if (!parseSockId(tok[1], &id))
                return reply(false);
            // Removing the entry on offer needs a new selection: the front entry, or
            // none when the history is empty.
            const bool wasCurrent = id == currentOfferId;
            const bool ok = store.removeEntry(id);
            if (ok) {
                publishAndChanged();
                if (wasCurrent)
                    reserveAfterRemoval();
            }
            return reply(ok);
        }
        if (tok.size() == 2 && verb == "clear" && (tok[1] == "pinned" || tok[1] == "normal")) {
            const bool pinned = tok[1] == "pinned";
            bool currentPinned = false;
            const bool currentRemoved = currentOfferId != 0
                && store.isPinned(currentOfferId, &currentPinned)
                && currentPinned == pinned;
            const uint32_t removed = store.clearBucket(pinned);
            if (removed > 0) {
                publishAndChanged();
                if (currentRemoved)
                    reserveAfterRemoval();
            }
            return "{\"t\":\"ack\",\"ok\":true,\"removed\":" + std::to_string(removed) + "}\n";
        }
        return "{\"t\":\"ack\",\"ok\":false,\"error\":\"bad-command\"}\n";
    }

    void acceptSockClients()
    {
        for (;;) {
            const int fd = ::accept4(sockListenFd, nullptr, nullptr, SOCK_CLOEXEC | SOCK_NONBLOCK);
            if (fd < 0) {
                if (errno == EINTR)
                    continue;
                return;
            }
            if (sockClients.size() >= kMaxSockClients) {
                ::close(fd);
                continue;
            }
            SockClient client;
            client.fd = fd;
            client.token = nextClientToken++;
            sockClients.push_back(std::move(client));
        }
    }

    void serviceSockClient(SockClient &client, short revents)
    {
        if ((revents & POLLOUT) != 0)
            drainOut(client);
        if ((revents & (POLLIN | POLLHUP | POLLERR)) == 0)
            return;
        char buf[16384];
        bool closed = false;
        for (;;) {
            const ssize_t n = ::read(client.fd, buf, sizeof(buf));
            if (n > 0) {
                client.in.append(buf, static_cast<std::size_t>(n));
                if (client.in.size() > kMaxSockLine && client.in.find('\n') == std::string::npos) {
                    queueOut(client, "{\"t\":\"ack\",\"ok\":false,\"error\":\"bad-command\"}\n");
                    client.in.clear();
                }
                continue;
            }
            if (n < 0 && errno == EINTR)
                continue;
            if (n == 0 || errno != EAGAIN)
                closed = true;
            break;
        }
        // Lines that arrived with the peer's EOF still run: a one-shot
        // `printf 'activate 5\n' | socat - UNIX:...` must not be dropped.
        std::size_t start = 0;
        std::size_t nl = 0;
        while ((nl = client.in.find('\n', start)) != std::string::npos) {
            const std::string reply = handleSockLine(client, client.in.substr(start, nl - start));
            start = nl + 1;
            if (!reply.empty())
                queueOut(client, reply);
        }
        client.in.erase(0, start);
        if (closed)
            client.dead = true;
    }

    void reapSockClients()
    {
        for (std::size_t i = 0; i < sockClients.size();) {
            if (sockClients[i].dead) {
                ::close(sockClients[i].fd);
                sockClients.erase(sockClients.begin() + static_cast<std::ptrdiff_t>(i));
            } else {
                i++;
            }
        }
    }

    // --- selection offering ---
    void flushWl()
    {
        if (display != nullptr && !wlBroken)
            ::wl_display_flush(display);
    }

    void executeOffer(const std::vector<cb::OfferItem> &items, uint32_t entryId)
    {
        if (display == nullptr || devices.empty())
            return;
        echoArmed = true;
        echoClear = false;
        echoMimes.clear();
        for (const cb::OfferItem &item : items)
            echoMimes.push_back(item.mime);
        echoArmedCount = 0;
        for (const Device &dev : devices) {
            void *source = nullptr;
            if (dev.ext) {
                source = ext_data_control_manager_v1_create_data_source(
                    static_cast<struct ext_data_control_manager_v1 *>(extManager));
                for (const cb::OfferItem &item : items)
                    ext_data_control_source_v1_offer(static_cast<struct ext_data_control_source_v1 *>(source),
                                                     item.mime.c_str());
                ext_data_control_source_v1_add_listener(
                    static_cast<struct ext_data_control_source_v1 *>(source), &extSourceListener, this);
            } else {
                source = zwlr_data_control_manager_v1_create_data_source(
                    static_cast<struct zwlr_data_control_manager_v1 *>(zwlrManager));
                for (const cb::OfferItem &item : items)
                    zwlr_data_control_source_v1_offer(static_cast<struct zwlr_data_control_source_v1 *>(source),
                                                      item.mime.c_str());
                zwlr_data_control_source_v1_add_listener(
                    static_cast<struct zwlr_data_control_source_v1 *>(source), &zwlrSourceListener, this);
            }
            SourceInfo info;
            info.proxy = source;
            info.ext = dev.ext;
            info.entryId = entryId;
            info.tag = nextSourceTag++;
            info.items = items;
            sources.push_back(std::move(info));
            if (dev.ext) {
                ext_data_control_device_v1_set_selection(
                    static_cast<struct ext_data_control_device_v1 *>(dev.proxy),
                    static_cast<struct ext_data_control_source_v1 *>(source));
            } else {
                zwlr_data_control_device_v1_set_selection(
                    static_cast<struct zwlr_data_control_device_v1 *>(dev.proxy),
                    static_cast<struct zwlr_data_control_source_v1 *>(source));
            }
            echoArmedCount++;
        }
        flushWl();
    }

    void clearSelectionInternal()
    {
        currentOfferId = 0;
        if (display == nullptr || devices.empty())
            return;
        echoArmed = true;
        echoClear = true;
        echoMimes.clear();
        echoArmedCount = 0;
        for (const Device &dev : devices) {
            if (dev.ext) {
                ext_data_control_device_v1_set_selection(
                    static_cast<struct ext_data_control_device_v1 *>(dev.proxy), nullptr);
            } else {
                zwlr_data_control_device_v1_set_selection(
                    static_cast<struct zwlr_data_control_device_v1 *>(dev.proxy), nullptr);
            }
            echoArmedCount++;
        }
        flushWl();
    }

    void offerSelectionFor(uint32_t id)
    {
        currentOfferId = id;
        if (display == nullptr || devices.empty())
            return;
        std::vector<cb::OfferItem> items;
        if (!store.offerItems(id, &items)) {
            clearSelectionInternal();
            return;
        }
        executeOffer(items, id);
    }

    void reserveAfterRemoval()
    {
        currentOfferId = 0;
        if (const std::optional<uint32_t> front = store.frontId())
            offerSelectionFor(*front);
        else
            clearSelectionInternal();
    }

    // --- capture ingestion ---
    bool commitPayloads(const std::vector<std::string> &offered,
                        const std::vector<cb::PayloadIn> &payloads,
                        uint32_t *idOut = nullptr,
                        bool autoOffer = true)
    {
        const cb::AddResult result = store.addCapture(offered, payloads, nowMs());
        if (result.id == 0)
            return false;
        if (idOut != nullptr)
            *idOut = result.id;
        vlog("capture stored kind=" + result.kind + " id=" + std::to_string(result.id)
             + " new=" + (result.isNew ? "1" : "0"));
        if (result.changed) {
            publishAndChanged();
            // A fresh file-family row gets its anatomy (and git card)
            // in the background; the row is already visible meanwhile.
            if (const std::optional<cb::ProbeTarget> t = store.probeTarget(result.id))
                scheduleBackground(*t, true);
        }
        if (autoOffer) {
            if (result.kind != "secret")
                offerSelectionFor(result.id);
            else
                currentOfferId = result.id;
        }
        return true;
    }

    void stageClose(Stage &stage)
    {
        if (stage.readFd >= 0) {
            ::close(stage.readFd);
            stage.readFd = -1;
        }
        if (stage.stageFd >= 0) {
            ::close(stage.stageFd);
            stage.stageFd = -1;
        }
    }

    void cleanupCapture()
    {
        for (Stage &stage : capture.stages) {
            stageClose(stage);
            if (!stage.path.empty())
                ::unlink(stage.path.c_str());
        }
        capture.stages.clear();
        if (capture.offerProxy != nullptr) {
            if (capture.ext)
                ext_data_control_offer_v1_destroy(static_cast<struct ext_data_control_offer_v1 *>(capture.offerProxy));
            else
                zwlr_data_control_offer_v1_destroy(static_cast<struct zwlr_data_control_offer_v1 *>(capture.offerProxy));
            capture.offerProxy = nullptr;
        }
        capture.active = false;
        capture.hintPhase = false;
        capture.offered.clear();
        capture.readList.clear();
    }

    bool stageInMem(const std::string &mime)
    {
        const std::string base = cb::mimeBase(mime);
        if (base == "x-kde-passwordmanagerhint")
            return true;
        if (cb::isCredentialMime(mime))
            return true;
        if (capture.secretLikely && !startsWithStr(base, "image/"))
            return true;
        return false;
    }

    // Issues receive requests for the given mimes and registers
    // streaming stages for them. Appends to capture.stages.
    void issueReceives(const std::vector<std::string> &mimes)
    {
        std::vector<int> writeEnds;
        for (const std::string &mime : mimes) {
            int fds[2];
            if (::pipe2(fds, O_CLOEXEC | O_NONBLOCK) != 0)
                continue;
            Stage stage;
            stage.mime = mime;
            stage.readFd = fds[0];
            stage.inMem = stageInMem(mime);
            if (!stage.inMem) {
                std::string tmpl = store.stateDir() + "/.ingestXXXXXX";
                std::vector<char> buf(tmpl.begin(), tmpl.end());
                buf.push_back('\0');
                const int fd = ::mkstemp(buf.data());
                if (fd < 0) {
                    ::close(fds[0]);
                    ::close(fds[1]);
                    continue;
                }
                stage.stageFd = fd;
                stage.path = std::string(buf.data());
            }
            if (capture.ext) {
                ext_data_control_offer_v1_receive(
                    static_cast<struct ext_data_control_offer_v1 *>(capture.offerProxy), mime.c_str(), fds[1]);
            } else {
                zwlr_data_control_offer_v1_receive(
                    static_cast<struct zwlr_data_control_offer_v1 *>(capture.offerProxy), mime.c_str(), fds[1]);
            }
            writeEnds.push_back(fds[1]);
            capture.stages.push_back(std::move(stage));
        }
        flushWl();
        for (int fd : writeEnds)
            ::close(fd);
    }

    void startCapture(void *offerProxy, bool ext, const std::vector<std::string> &offered)
    {
        if (capture.active)
            cleanupCapture();
        capture = Capture();
        capture.active = true;
        capture.offerProxy = offerProxy;
        capture.ext = ext;
        capture.offered = offered;
        capture.deadlineMs = nowMs() + cb::kCaptureDeadlineMs;

        struct Cand {
            std::string mime;
            int rank;
            int order;
        };
        std::vector<Cand> allowed;
        std::vector<std::string> always;
        std::set<std::string> seen;
        bool credentialPresent = false;
        bool hintPresent = false;
        std::string hintMime;
        for (std::size_t i = 0; i < offered.size(); i++) {
            const std::string &mime = offered[i];
            const std::string base = cb::mimeBase(mime);
            if (base == "x-kde-passwordmanagerhint" || cb::isMarkerMime(mime)) {
                if (base == "x-kde-passwordmanagerhint") {
                    hintPresent = true;
                    hintMime = mime;
                }
                if (seen.insert(mime).second)
                    always.push_back(mime);
            } else if (cb::isCredentialMime(mime)) {
                credentialPresent = true;
                if (seen.insert(mime).second)
                    always.push_back(mime);
            } else if (base == "text/uri-list") {
                allowed.push_back({mime, 0, static_cast<int>(i)});
            } else if (base == "image/png" || base == "image/jpeg" || base == "image/webp") {
                allowed.push_back({mime, 1, static_cast<int>(i)});
            } else if (base == "text/plain") {
                allowed.push_back({mime, 2, static_cast<int>(i)});
            } else if (base == "text/html") {
                allowed.push_back({mime, 3, static_cast<int>(i)});
            }
        }
        std::sort(allowed.begin(), allowed.end(), [](const Cand &a, const Cand &b) {
            return a.rank != b.rank ? a.rank < b.rank : a.order < b.order;
        });
        if (allowed.size() > static_cast<std::size_t>(cb::kMaxCaptureTypes))
            allowed.resize(static_cast<std::size_t>(cb::kMaxCaptureTypes));

        capture.secretLikely = credentialPresent;
        // The hint decides secret routing for textual payloads, so it
        // is read first and alone; secret bytes never touch a file.
        if (hintPresent && !credentialPresent) {
            capture.hintPhase = true;
            capture.readList.clear();
            for (const Cand &cand : allowed)
                capture.readList.push_back(cand.mime);
            for (const std::string &mime : always)
                if (mime != hintMime)
                    capture.readList.push_back(mime);
            issueReceives({hintMime});
            return;
        }
        capture.readList.clear();
        for (const Cand &cand : allowed)
            capture.readList.push_back(cand.mime);
        for (const std::string &mime : always)
            capture.readList.push_back(mime);
        issueReceives(capture.readList);
    }

    uint64_t captureTotalBytes() const
    {
        uint64_t total = 0;
        for (const Stage &stage : capture.stages)
            total += stage.size;
        return total;
    }

    void pollCaptureStages()
    {
        if (!capture.active)
            return;
        bool oversized = false;
        for (Stage &stage : capture.stages) {
            if (stage.done || stage.readFd < 0)
                continue;
            char buf[65536];
            while (true) {
                const ssize_t n = ::read(stage.readFd, buf, sizeof(buf));
                if (n > 0) {
                    stage.size += static_cast<uint64_t>(n);
                    if (stage.inMem) {
                        stage.mem.append(buf, static_cast<std::size_t>(n));
                    } else if (!writeAllFd(stage.stageFd, buf, static_cast<std::size_t>(n))) {
                        stage.bad = true;
                    }
                    if (captureTotalBytes() > cb::kMaxEntryBytes)
                        oversized = true;
                    continue;
                }
                if (n == 0) {
                    stage.done = true;
                    ::close(stage.readFd);
                    stage.readFd = -1;
                    break;
                }
                if (errno == EINTR)
                    continue;
                if (errno == EAGAIN || errno == EWOULDBLOCK)
                    break;
                stage.done = true;
                stage.bad = true;
                ::close(stage.readFd);
                stage.readFd = -1;
                break;
            }
            if (oversized)
                break;
        }
        if (oversized) {
            vlog("capture dropped oversized");
            cleanupCapture();
            return;
        }
        advanceCapture();
    }

    void advanceCapture()
    {
        if (!capture.active)
            return;
        if (capture.hintPhase) {
            bool hintDone = false;
            for (const Stage &stage : capture.stages)
                if (cb::mimeBase(stage.mime) == "x-kde-passwordmanagerhint" && stage.done)
                    hintDone = true;
            if (!hintDone)
                return;
            bool hintSecret = false;
            for (const Stage &stage : capture.stages) {
                if (cb::mimeBase(stage.mime) == "x-kde-passwordmanagerhint" && !stage.bad
                    && trimAsciiStr(stage.mem) == "secret")
                    hintSecret = true;
            }
            capture.secretLikely = hintSecret;
            capture.hintPhase = false;
            std::vector<std::string> rest = capture.readList;
            capture.readList.clear();
            issueReceives(rest);
            if (rest.empty() || capture.stages.size() == 1)
                finalizeCapture();
            return;
        }
        bool allDone = !capture.stages.empty();
        for (const Stage &stage : capture.stages)
            if (!stage.done)
                allDone = false;
        if (allDone)
            finalizeCapture();
    }

    void finalizeCapture()
    {
        std::vector<cb::PayloadIn> payloads;
        std::vector<std::string> offered = capture.offered;
        for (Stage &stage : capture.stages) {
            stageClose(stage);
            if (!stage.done || stage.bad)
                continue;
            cb::PayloadIn in;
            in.mime = stage.mime;
            in.inMem = stage.inMem;
            in.path = stage.path;
            in.mem = stage.mem;
            in.size = stage.size;
            payloads.push_back(std::move(in));
        }
        // Detach stages from the live capture before committing so a
        // commit-triggered offer cannot disturb the cleanup below.
        std::vector<Stage> finished = std::move(capture.stages);
        capture.stages.clear();
        void *proxy = capture.offerProxy;
        const bool ext = capture.ext;
        capture.active = false;
        capture.offerProxy = nullptr;
        if (!payloads.empty())
            commitPayloads(offered, payloads);
        for (Stage &stage : finished) {
            if (!stage.path.empty())
                ::unlink(stage.path.c_str());
        }
        if (proxy != nullptr) {
            if (ext)
                ext_data_control_offer_v1_destroy(static_cast<struct ext_data_control_offer_v1 *>(proxy));
            else
                zwlr_data_control_offer_v1_destroy(static_cast<struct zwlr_data_control_offer_v1 *>(proxy));
        }
        ::malloc_trim(0);
    }

    void captureDeadlineHit()
    {
        if (!capture.active)
            return;
        if (capture.hintPhase) {
            bool hintDone = false;
            for (const Stage &stage : capture.stages)
                if (cb::mimeBase(stage.mime) == "x-kde-passwordmanagerhint" && stage.done)
                    hintDone = true;
            if (!hintDone) {
                cleanupCapture();
                return;
            }
            advanceCapture();
            if (capture.active && !capture.hintPhase) {
                // Remaining payloads never completed inside the
                // deadline: keep only the hint verdict path simple
                // and drop the entry rather than storing partials
                // past their list.
                cleanupCapture();
            }
            return;
        }
        finalizeCapture();
    }

    // --- Wayland device and offer bookkeeping ---
    OfferInfo *findOffer(void *proxy)
    {
        for (OfferInfo &o : offers)
            if (o.proxy == proxy)
                return &o;
        return nullptr;
    }
    SourceInfo *findSource(void *proxy)
    {
        for (SourceInfo &s : sources)
            if (s.proxy == proxy)
                return &s;
        return nullptr;
    }
    SourceInfo *findSourceByTag(int tag)
    {
        for (SourceInfo &s : sources)
            if (s.tag == tag)
                return &s;
        return nullptr;
    }
    void eraseOffer(void *proxy)
    {
        offers.erase(std::remove_if(offers.begin(), offers.end(),
                                     [proxy](const OfferInfo &o) { return o.proxy == proxy; }),
                     offers.end());
    }

    void destroyOfferProxy(void *proxy, bool ext)
    {
        if (proxy == nullptr)
            return;
        if (ext)
            ext_data_control_offer_v1_destroy(static_cast<struct ext_data_control_offer_v1 *>(proxy));
        else
            zwlr_data_control_offer_v1_destroy(static_cast<struct zwlr_data_control_offer_v1 *>(proxy));
    }

    void destroySourceProxy(void *proxy, bool ext)
    {
        if (proxy == nullptr)
            return;
        if (ext)
            ext_data_control_source_v1_destroy(static_cast<struct ext_data_control_source_v1 *>(proxy));
        else
            zwlr_data_control_source_v1_destroy(static_cast<struct zwlr_data_control_source_v1 *>(proxy));
    }

    void eraseSource(void *proxy)
    {
        int tag = 0;
        for (const SourceInfo &s : sources)
            if (s.proxy == proxy)
                tag = s.tag;
        if (tag != 0) {
            for (Send &send : sends) {
                if (send.sourceTag != tag)
                    continue;
                if (send.blob != nullptr)
                    sqlite3_blob_close(send.blob);
                if (send.fd >= 0)
                    ::close(send.fd);
                send.fd = -1;
            }
            sends.erase(std::remove_if(sends.begin(), sends.end(),
                                        [tag](const Send &s) { return s.sourceTag == tag; }),
                        sends.end());
        }
        sources.erase(std::remove_if(sources.begin(), sources.end(),
                                      [proxy](const SourceInfo &s) { return s.proxy == proxy; }),
                      sources.end());
    }

    void createDevice(wl_seat *seat)
    {
        for (const Device &existing : devices)
            if (existing.seat == seat)
                return;
        Device info;
        info.seat = seat;
        if (extManager != nullptr) {
            info.ext = true;
            info.proxy = ext_data_control_manager_v1_get_data_device(
                static_cast<struct ext_data_control_manager_v1 *>(extManager), seat);
            ext_data_control_device_v1_add_listener(
                static_cast<struct ext_data_control_device_v1 *>(info.proxy), &extDeviceListener, this);
        } else if (zwlrManager != nullptr) {
            info.ext = false;
            info.proxy = zwlr_data_control_manager_v1_get_data_device(
                static_cast<struct zwlr_data_control_manager_v1 *>(zwlrManager), seat);
            zwlr_data_control_device_v1_add_listener(
                static_cast<struct zwlr_data_control_device_v1 *>(info.proxy), &zwlrDeviceListener, this);
        } else {
            return;
        }
        if (devices.empty())
            primaryDevice = info.proxy;
        devices.push_back(info);
    }

    void eraseDevice(void *proxy)
    {
        devices.erase(std::remove_if(devices.begin(), devices.end(),
                                      [proxy](const Device &d) { return d.proxy == proxy; }),
                      devices.end());
        if (primaryDevice == proxy)
            primaryDevice = devices.empty() ? nullptr : devices.front().proxy;
    }

    void handleSelection(void *offerProxy)
    {
        if (offerProxy == nullptr) {
            if (echoArmed && echoClear && --echoArmedCount <= 0)
                echoArmed = false;
            return;
        }
        OfferInfo *info = findOffer(offerProxy);
        if (info == nullptr)
            return;
        if (!info->fromPrimary) {
            destroyOfferProxy(info->proxy, info->ext);
            eraseOffer(info->proxy);
            return;
        }
        if (echoArmed && !echoClear && info->mimes == echoMimes) {
            destroyOfferProxy(info->proxy, info->ext);
            eraseOffer(info->proxy);
            if (--echoArmedCount <= 0)
                echoArmed = false;
            return;
        }
        void *proxy = info->proxy;
        const bool ext = info->ext;
        std::vector<std::string> mimes = info->mimes;
        eraseOffer(proxy);
        startCapture(proxy, ext, mimes);
    }

    void handleSend(void *sourceProxy, const char *mime, int32_t fd)
    {
        SourceInfo *info = findSource(sourceProxy);
        if (info == nullptr || fd < 0) {
            if (fd >= 0)
                ::close(fd);
            return;
        }
        const cb::OfferItem *item = nullptr;
        for (const cb::OfferItem &candidate : info->items)
            if (candidate.mime == mime)
                item = &candidate;
        if (item == nullptr) {
            ::close(fd);
            return;
        }
        const int flags = ::fcntl(fd, F_GETFL, 0);
        if (flags >= 0)
            ::fcntl(fd, F_SETFL, flags | O_NONBLOCK);
        Send send;
        send.fd = fd;
        send.sourceTag = info->tag;
        send.item = *item;
        if (item->src == cb::OfferItem::PayloadBlob) {
            if (sqlite3_blob_open(store.db(), "main", "payloads", "data",
                                  static_cast<sqlite3_int64>(item->payloadRowid), 0, &send.blob) != SQLITE_OK) {
                send.blob = nullptr;
                send.eof = true;
            } else {
                send.blobLen = static_cast<uint64_t>(sqlite3_blob_bytes(send.blob));
            }
        } else if (item->src == cb::OfferItem::RawColumn) {
            if (sqlite3_blob_open(store.db(), "main", "entries", "raw",
                                  static_cast<sqlite3_int64>(item->entryId), 0, &send.blob) != SQLITE_OK) {
                send.blob = nullptr;
                send.eof = true;
            } else {
                send.blobLen = static_cast<uint64_t>(sqlite3_blob_bytes(send.blob));
            }
        }
        sends.push_back(std::move(send));
    }

    void pollSends()
    {
        for (std::size_t i = 0; i < sends.size();) {
            Send &send = sends[i];
            bool dead = false;
            if (send.bufPos >= send.bufLen && !send.eof) {
                if (send.item.src == cb::OfferItem::PayloadBlob || send.item.src == cb::OfferItem::RawColumn) {
                    if (send.blob == nullptr || send.blobOff >= send.blobLen) {
                        send.eof = true;
                    } else {
                        const std::size_t chunk = static_cast<std::size_t>(
                            std::min<uint64_t>(send.blobLen - send.blobOff, sizeof(send.buf)));
                        if (sqlite3_blob_read(send.blob, send.buf, static_cast<int>(chunk),
                                              static_cast<int>(send.blobOff)) != SQLITE_OK) {
                            dead = true;
                        } else {
                            send.blobOff += chunk;
                            send.bufLen = chunk;
                            send.bufPos = 0;
                        }
                    }
                } else if (send.item.src == cb::OfferItem::SecretBytes) {
                    const unsigned char *data = nullptr;
                    std::size_t len = 0;
                    if (!store.secretView(send.item.entryId, &data, &len) || send.blobOff >= len) {
                        send.eof = true;
                    } else {
                        const std::size_t chunk = static_cast<std::size_t>(
                            std::min<uint64_t>(len - send.blobOff, sizeof(send.buf)));
                        std::memcpy(send.buf, data + send.blobOff, chunk);
                        send.blobOff += chunk;
                        send.bufLen = chunk;
                        send.bufPos = 0;
                    }
                } else {
                    // Mem (uri lists, the secret hint): read from the
                    // live source item so a moved string stays valid.
                    SourceInfo *src = findSourceByTag(send.sourceTag);
                    const std::string *bytes = nullptr;
                    if (src != nullptr) {
                        for (const cb::OfferItem &cand : src->items)
                            if (cand.mime == send.item.mime)
                                bytes = &cand.mem;
                    }
                    if (bytes == nullptr || send.blobOff >= bytes->size()) {
                        send.eof = true;
                    } else {
                        const std::size_t chunk = static_cast<std::size_t>(
                            std::min<uint64_t>(bytes->size() - send.blobOff, sizeof(send.buf)));
                        std::memcpy(send.buf, bytes->data() + send.blobOff, chunk);
                        send.blobOff += chunk;
                        send.bufLen = chunk;
                        send.bufPos = 0;
                    }
                }
            }
            if (!dead && send.bufPos < send.bufLen) {
                const ssize_t n = ::write(send.fd, send.buf + send.bufPos, send.bufLen - send.bufPos);
                if (n > 0) {
                    send.bufPos += static_cast<std::size_t>(n);
                } else if (n < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) {
                    dead = true;
                }
            }
            if (send.eof && send.bufPos >= send.bufLen)
                dead = true;
            if (dead) {
                if (send.blob != nullptr)
                    sqlite3_blob_close(send.blob);
                ::close(send.fd);
                sends.erase(sends.begin() + static_cast<std::ptrdiff_t>(i));
                continue;
            }
            i++;
        }
    }

    // --- Wayland listeners ---
    static void registryGlobal(void *data, wl_registry *reg, uint32_t name, const char *iface, uint32_t version)
    {
        auto *self = static_cast<Service *>(data);
        const std::string interfaceName = iface != nullptr ? iface : "";
        if (interfaceName == wl_seat_interface.name) {
            const uint32_t bound = std::min(version, 2u);
            void *seat = wl_registry_bind(reg, name, &wl_seat_interface, bound);
            wl_seat_add_listener(static_cast<wl_seat *>(seat), &seatListener, self);
            self->seats.push_back(static_cast<wl_seat *>(seat));
            if (self->devicesReady)
                self->createDevice(static_cast<wl_seat *>(seat));
        } else if (interfaceName == ext_data_control_manager_v1_interface.name) {
            // Bind only. Devices are created once the initial globals are
            // all known (connectWayland), never created and then dropped:
            // a device destroyed while the compositor is already sending it
            // a data_offer leaves that offer's new object id unregistered
            // in libwayland, and the next offer is a fatal protocol error.
            if (self->extManager == nullptr)
                self->extManager = wl_registry_bind(reg, name, &ext_data_control_manager_v1_interface, 1);
            if (self->devicesReady && self->devices.empty())
                for (wl_seat *seat : self->seats)
                    self->createDevice(seat);
        } else if (interfaceName == zwlr_data_control_manager_v1_interface.name) {
            const uint32_t bound = std::min(version, 2u);
            if (self->zwlrManager == nullptr)
                self->zwlrManager = wl_registry_bind(reg, name, &zwlr_data_control_manager_v1_interface, bound);
            if (self->devicesReady && self->devices.empty())
                for (wl_seat *seat : self->seats)
                    self->createDevice(seat);
        }
    }
    static void registryRemove(void *, wl_registry *, uint32_t) {}
    static void seatCapabilities(void *, wl_seat *, uint32_t) {}
    static void seatName(void *, wl_seat *, const char *) {}
    static inline const wl_seat_listener seatListener = {&seatCapabilities, &seatName};
    static inline const wl_registry_listener registryListener = {&registryGlobal, &registryRemove};

    static void extDataOffer(void *data, ext_data_control_device_v1 *device, ext_data_control_offer_v1 *offer)
    {
        auto *self = static_cast<Service *>(data);
        OfferInfo info;
        info.proxy = offer;
        info.ext = true;
        info.fromPrimary = reinterpret_cast<void *>(device) == self->primaryDevice;
        self->offers.push_back(std::move(info));
        ext_data_control_offer_v1_add_listener(offer, &extOfferListener, self);
    }
    static void extSelection(void *data, ext_data_control_device_v1 *, ext_data_control_offer_v1 *offer)
    {
        static_cast<Service *>(data)->handleSelection(offer);
    }
    static void extFinished(void *data, ext_data_control_device_v1 *device)
    {
        static_cast<Service *>(data)->eraseDevice(device);
    }
    static void extPrimarySelection(void *data, ext_data_control_device_v1 *, ext_data_control_offer_v1 *offer)
    {
        (void)data;
        if (offer != nullptr)
            ext_data_control_offer_v1_destroy(offer);
    }
    static inline const ext_data_control_device_v1_listener extDeviceListener = {
        &extDataOffer, &extSelection, &extFinished, &extPrimarySelection,
    };
    static void extOfferMime(void *data, ext_data_control_offer_v1 *offer, const char *mime)
    {
        auto *self = static_cast<Service *>(data);
        if (OfferInfo *info = self->findOffer(offer))
            info->mimes.emplace_back(mime != nullptr ? mime : "");
    }
    static inline const ext_data_control_offer_v1_listener extOfferListener = {&extOfferMime};
    static void extSend(void *data, ext_data_control_source_v1 *source, const char *mime, int32_t fd)
    {
        static_cast<Service *>(data)->handleSend(source, mime, fd);
    }
    static void extCancelled(void *data, ext_data_control_source_v1 *source)
    {
        auto *self = static_cast<Service *>(data);
        self->eraseSource(source);
        self->destroySourceProxy(source, true);
    }
    static inline const ext_data_control_source_v1_listener extSourceListener = {&extSend, &extCancelled};

    static void zwlrDataOffer(void *data, zwlr_data_control_device_v1 *device, zwlr_data_control_offer_v1 *offer)
    {
        auto *self = static_cast<Service *>(data);
        OfferInfo info;
        info.proxy = offer;
        info.ext = false;
        info.fromPrimary = reinterpret_cast<void *>(device) == self->primaryDevice;
        self->offers.push_back(std::move(info));
        zwlr_data_control_offer_v1_add_listener(offer, &zwlrOfferListener, self);
    }
    static void zwlrSelection(void *data, zwlr_data_control_device_v1 *, zwlr_data_control_offer_v1 *offer)
    {
        static_cast<Service *>(data)->handleSelection(offer);
    }
    static void zwlrFinished(void *data, zwlr_data_control_device_v1 *device)
    {
        static_cast<Service *>(data)->eraseDevice(device);
    }
    static void zwlrPrimarySelection(void *data, zwlr_data_control_device_v1 *, zwlr_data_control_offer_v1 *offer)
    {
        (void)data;
        if (offer != nullptr)
            zwlr_data_control_offer_v1_destroy(offer);
    }
    static inline const zwlr_data_control_device_v1_listener zwlrDeviceListener = {
        &zwlrDataOffer, &zwlrSelection, &zwlrFinished, &zwlrPrimarySelection,
    };
    static void zwlrOfferMime(void *data, zwlr_data_control_offer_v1 *offer, const char *mime)
    {
        auto *self = static_cast<Service *>(data);
        if (OfferInfo *info = self->findOffer(offer))
            info->mimes.emplace_back(mime != nullptr ? mime : "");
    }
    static inline const zwlr_data_control_offer_v1_listener zwlrOfferListener = {&zwlrOfferMime};
    static void zwlrSend(void *data, zwlr_data_control_source_v1 *source, const char *mime, int32_t fd)
    {
        static_cast<Service *>(data)->handleSend(source, mime, fd);
    }
    static void zwlrCancelled(void *data, zwlr_data_control_source_v1 *source)
    {
        auto *self = static_cast<Service *>(data);
        self->eraseSource(source);
        self->destroySourceProxy(source, false);
    }
    static inline const zwlr_data_control_source_v1_listener zwlrSourceListener = {&zwlrSend, &zwlrCancelled};

    bool connectWayland()
    {
        display = ::wl_display_connect(nullptr);
        if (display == nullptr) {
            logLine("no Wayland display");
            return false;
        }
        registry = ::wl_display_get_registry(display);
        ::wl_registry_add_listener(registry, &registryListener, this);
        ::wl_display_roundtrip(display);
        if (extManager == nullptr && zwlrManager == nullptr) {
            logLine("compositor advertises no data-control protocol");
            disconnectWayland();
            return false;
        }
        // The protocol choice is final now (ext preferred, see
        // createDevice): one device per seat, created exactly once.
        devicesReady = true;
        for (wl_seat *seat : seats)
            createDevice(seat);
        if (::wl_display_roundtrip(display) < 0) {
            logLine("Wayland setup failed");
            disconnectWayland();
            return false;
        }
        return true;
    }

    void disconnectWayland()
    {
        if (capture.active)
            cleanupCapture();
        for (Send &send : sends) {
            if (send.blob != nullptr)
                sqlite3_blob_close(send.blob);
            if (send.fd >= 0)
                ::close(send.fd);
        }
        sends.clear();
        for (SourceInfo &s : sources)
            destroySourceProxy(s.proxy, s.ext);
        sources.clear();
        for (OfferInfo &o : offers)
            destroyOfferProxy(o.proxy, o.ext);
        offers.clear();
        for (const Device &d : devices) {
            if (d.ext)
                ext_data_control_device_v1_destroy(static_cast<struct ext_data_control_device_v1 *>(d.proxy));
            else
                zwlr_data_control_device_v1_destroy(static_cast<struct zwlr_data_control_device_v1 *>(d.proxy));
        }
        devices.clear();
        if (extManager != nullptr)
            ext_data_control_manager_v1_destroy(static_cast<struct ext_data_control_manager_v1 *>(extManager));
        if (zwlrManager != nullptr)
            zwlr_data_control_manager_v1_destroy(static_cast<struct zwlr_data_control_manager_v1 *>(zwlrManager));
        extManager = nullptr;
        zwlrManager = nullptr;
        if (registry != nullptr)
            ::wl_registry_destroy(registry);
        registry = nullptr;
        for (wl_seat *seat : seats)
            ::wl_seat_destroy(seat);
        seats.clear();
        if (display != nullptr) {
            ::wl_display_disconnect(display);
            display = nullptr;
        }
        wlPrepared = false;
    }

    // --- D-Bus Offer session ---
    void sendOfferReply(DBusMessage *request, bool select, bool stored, uint32_t entryId)
    {
        if (request == nullptr)
            return;
        DBusMessage *reply = dbus_message_new_method_return(request);
        if (reply == nullptr)
            return;
        if (select) {
            const uint32_t value = stored ? entryId : 0;
            dbus_message_append_args(reply, DBUS_TYPE_UINT32, &value, DBUS_TYPE_INVALID);
        } else {
            const dbus_bool_t value = stored ? TRUE : FALSE;
            dbus_message_append_args(reply, DBUS_TYPE_BOOLEAN, &value, DBUS_TYPE_INVALID);
        }
        dbus_connection_send(conn, reply, nullptr);
        dbus_message_unref(reply);
        dbus_connection_flush(conn);
    }

    void replyHeldOffer(bool stored, uint32_t entryId)
    {
        if (heldOffer == nullptr)
            return;
        DBusMessage *held = heldOffer;
        const bool select = offerSelect;
        heldOffer = nullptr;
        offerSelect = false;
        sendOfferReply(held, select, stored, entryId);
        dbus_message_unref(held);
    }

    void finishOffer(bool stored, uint32_t entryId = 0)
    {
        if (offerFd >= 0) {
            ::close(offerFd);
            offerFd = -1;
        }
        if (offerStageFd >= 0) {
            ::close(offerStageFd);
            offerStageFd = -1;
        }
        if (!offerStagePath.empty()) {
            ::unlink(offerStagePath.c_str());
            offerStagePath.clear();
        }
        offerMem.clear();
        offerMime.clear();
        offerSize = 0;
        replyHeldOffer(stored, entryId);
        ::malloc_trim(0);
    }

    void startOffer(DBusMessage *message, const std::string &mime, int fd, bool select)
    {
        if (heldOffer != nullptr) {
            offerBusyRejections++;
            vlog("offer rejected busy count=" + std::to_string(offerBusyRejections));
            sendOfferReply(message, select, false, 0);
            return;
        }
        if (mime.empty() || fd < 0) {
            sendOfferReply(message, select, false, 0);
            return;
        }
        const int dupFd = ::dup(fd);
        if (dupFd < 0) {
            sendOfferReply(message, select, false, 0);
            return;
        }
        ::fcntl(dupFd, F_SETFD, FD_CLOEXEC);
        const int flags = ::fcntl(dupFd, F_GETFL, 0);
        if (flags >= 0)
            ::fcntl(dupFd, F_SETFL, flags | O_NONBLOCK);
        heldOffer = message;
        dbus_message_ref(message);
        offerSelect = select;
        offerFd = dupFd;
        offerMime = mime;
        offerSize = 0;
        offerInMem = cb::isCredentialMime(mime);
        offerMem.clear();
        offerStagePath.clear();
        offerStageFd = -1;
        if (!offerInMem) {
            std::string tmpl = store.stateDir() + "/.offerXXXXXX";
            std::vector<char> buf(tmpl.begin(), tmpl.end());
            buf.push_back('\0');
            const int stageFd = ::mkstemp(buf.data());
            if (stageFd >= 0) {
                offerStageFd = stageFd;
                offerStagePath = std::string(buf.data());
            } else {
                offerInMem = true;
            }
        }
        offerDeadlineMs = nowMs() + cb::kCaptureDeadlineMs;
    }

    void pollOfferFd()
    {
        if (offerFd < 0)
            return;
        char buf[65536];
        while (true) {
            const ssize_t n = ::read(offerFd, buf, sizeof(buf));
            if (n > 0) {
                offerSize += static_cast<uint64_t>(n);
                if (offerSize > cb::kMaxEntryBytes) {
                    vlog("offer dropped oversized");
                    finishOffer(false);
                    return;
                }
                if (offerInMem) {
                    offerMem.append(buf, static_cast<std::size_t>(n));
                } else if (offerStageFd >= 0 && !writeAllFd(offerStageFd, buf, static_cast<std::size_t>(n))) {
                    finishOffer(false);
                    return;
                }
                continue;
            }
            if (n == 0) {
                const std::string mime = offerMime;
                cb::PayloadIn in;
                in.mime = mime;
                in.inMem = offerInMem;
                in.path = offerStagePath;
                in.mem = offerMem;
                in.size = offerSize;
                if (offerStageFd >= 0) {
                    ::close(offerStageFd);
                    offerStageFd = -1;
                }
                offerMem.clear();
                const bool select = offerSelect;
                uint32_t entryId = 0;
                // OfferAndSelect explicitly takes the selection path Activate
                // uses; Offer keeps its existing automatic re-offer behavior.
                const bool stored = commitPayloads({mime}, {in}, &entryId, !select);
                if (stored && select && store.canOffer(entryId))
                    offerSelectionFor(entryId);
                finishOffer(stored, entryId);
                return;
            }
            if (errno == EINTR)
                continue;
            if (errno == EAGAIN || errno == EWOULDBLOCK)
                return;
            vlog("offer read failed dropped");
            finishOffer(false);
            return;
        }
    }

    // --- D-Bus plumbing ---
    static DBusHandlerResult onMessage(DBusConnection *, DBusMessage *message, void *user)
    {
        auto *self = static_cast<Service *>(user);
        if (dbus_message_get_type(message) != DBUS_MESSAGE_TYPE_METHOD_CALL)
            return DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
        const char *iface = dbus_message_get_interface(message);
        const char *member = dbus_message_get_member(message);
        const char *path = dbus_message_get_path(message);
        if (path == nullptr || std::strcmp(path, "/org/vibranium/Clipboard1") != 0)
            return DBUS_HANDLER_RESULT_NOT_YET_HANDLED;
        const std::string ifaceStr = iface != nullptr ? iface : "";
        const std::string memberStr = member != nullptr ? member : "";

        auto sendBool = [&](bool value) {
            DBusMessage *reply = dbus_message_new_method_return(message);
            if (reply != nullptr) {
                dbus_bool_t v = value ? TRUE : FALSE;
                dbus_message_append_args(reply, DBUS_TYPE_BOOLEAN, &v, DBUS_TYPE_INVALID);
                dbus_connection_send(self->conn, reply, nullptr);
                dbus_message_unref(reply);
                dbus_connection_flush(self->conn);
            }
            return DBUS_HANDLER_RESULT_HANDLED;
        };
        auto sendError = [&]() {
            DBusMessage *reply = dbus_message_new_error(
                message, "org.freedesktop.DBus.Error.UnknownMethod", "unknown method");
            if (reply != nullptr) {
                dbus_connection_send(self->conn, reply, nullptr);
                dbus_message_unref(reply);
                dbus_connection_flush(self->conn);
            }
            return DBUS_HANDLER_RESULT_HANDLED;
        };

        if (ifaceStr == "org.freedesktop.DBus.Introspectable" && memberStr == "Introspect") {
            static const char *xml =
                "<!DOCTYPE node PUBLIC \"-//freedesktop//DTD D-BUS Object Introspection 1.0//EN\" "
                "\"http://www.freedesktop.org/standards/dbus/1.0/introspect.dtd\">\n"
                "<node><interface name=\"org.vibranium.Clipboard1\">"
                "<method name=\"List\"><arg type=\"s\" direction=\"in\"/><arg type=\"s\" direction=\"out\"/></method>"
                "<method name=\"Activate\"><arg type=\"u\" direction=\"in\"/><arg type=\"b\" direction=\"out\"/></method>"
                "<method name=\"Pin\"><arg type=\"u\" direction=\"in\"/><arg type=\"b\" direction=\"in\"/><arg type=\"b\" direction=\"out\"/></method>"
                "<method name=\"Delete\"><arg type=\"u\" direction=\"in\"/><arg type=\"b\" direction=\"out\"/></method>"
                "<method name=\"Clear\"><arg type=\"s\" direction=\"in\"/><arg type=\"u\" direction=\"out\"/></method>"
                "<method name=\"Offer\"><arg type=\"s\" direction=\"in\"/><arg type=\"h\" direction=\"in\"/><arg type=\"b\" direction=\"out\"/></method>"
                "<method name=\"OfferAndSelect\"><arg type=\"s\" direction=\"in\"/><arg type=\"h\" direction=\"in\"/><arg type=\"u\" direction=\"out\"/></method>"
                "<method name=\"Preview\"><arg type=\"u\" direction=\"in\"/><arg type=\"s\" direction=\"out\"/></method>"
                "<signal name=\"Changed\"><arg type=\"u\"/></signal>"
                "</interface>"
                "<interface name=\"org.freedesktop.DBus.Introspectable\">"
                "<method name=\"Introspect\"><arg type=\"s\" direction=\"out\"/></method></interface>"
                "<interface name=\"org.freedesktop.DBus.Peer\">"
                "<method name=\"Ping\"/><method name=\"GetMachineId\"><arg type=\"s\" direction=\"out\"/></method></interface>"
                "</node>";
            DBusMessage *reply = dbus_message_new_method_return(message);
            if (reply != nullptr) {
                const char *text = xml;
                dbus_message_append_args(reply, DBUS_TYPE_STRING, &text, DBUS_TYPE_INVALID);
                dbus_connection_send(self->conn, reply, nullptr);
                dbus_message_unref(reply);
                dbus_connection_flush(self->conn);
            }
            return DBUS_HANDLER_RESULT_HANDLED;
        }
        if (ifaceStr == "org.freedesktop.DBus.Peer" && memberStr == "Ping") {
            DBusMessage *reply = dbus_message_new_method_return(message);
            if (reply != nullptr) {
                dbus_connection_send(self->conn, reply, nullptr);
                dbus_message_unref(reply);
                dbus_connection_flush(self->conn);
            }
            return DBUS_HANDLER_RESULT_HANDLED;
        }
        if (ifaceStr != "org.vibranium.Clipboard1")
            return DBUS_HANDLER_RESULT_NOT_YET_HANDLED;

        // Arguments that are missing or have the wrong type leave the defaults,
        // which the methods below handle.
        auto needIter = [&](DBusMessageIter *it) {
            return dbus_message_iter_init(message, it) != FALSE;
        };

        if (memberStr == "List") {
            DBusMessageIter it;
            const char *bucket = "";
            if (needIter(&it) && dbus_message_iter_get_arg_type(&it) == DBUS_TYPE_STRING)
                dbus_message_iter_get_basic(&it, &bucket);
            const std::string json = self->store.listJson(bucket != nullptr && std::strcmp(bucket, "pinned") == 0);
            DBusMessage *reply = dbus_message_new_method_return(message);
            if (reply != nullptr) {
                const char *text = json.c_str();
                dbus_message_append_args(reply, DBUS_TYPE_STRING, &text, DBUS_TYPE_INVALID);
                dbus_connection_send(self->conn, reply, nullptr);
                dbus_message_unref(reply);
                dbus_connection_flush(self->conn);
            }
            // The list can be large, so give the memory back.
            ::malloc_trim(0);
            return DBUS_HANDLER_RESULT_HANDLED;
        }
        if (memberStr == "Activate") {
            DBusMessageIter it;
            uint32_t id = 0;
            if (needIter(&it) && dbus_message_iter_get_arg_type(&it) == DBUS_TYPE_UINT32)
                dbus_message_iter_get_basic(&it, &id);
            const bool ok = id != 0 && self->store.canOffer(id) && self->store.activatePromote(id, nowMs());
            if (ok) {
                self->publishAndChanged();
                self->offerSelectionFor(id);
            }
            return sendBool(ok);
        }
        if (memberStr == "Pin") {
            DBusMessageIter it;
            uint32_t id = 0;
            dbus_bool_t pinned = FALSE;
            if (needIter(&it) && dbus_message_iter_get_arg_type(&it) == DBUS_TYPE_UINT32) {
                dbus_message_iter_get_basic(&it, &id);
                if (dbus_message_iter_next(&it) && dbus_message_iter_get_arg_type(&it) == DBUS_TYPE_BOOLEAN)
                    dbus_message_iter_get_basic(&it, &pinned);
            }
            const uint32_t before = self->store.revision();
            const bool ok = id != 0 && self->store.setPinned(id, pinned != FALSE);
            if (ok && self->store.revision() != before)
                self->publishAndChanged();
            return sendBool(ok);
        }
        if (memberStr == "Delete") {
            DBusMessageIter it;
            uint32_t id = 0;
            if (needIter(&it) && dbus_message_iter_get_arg_type(&it) == DBUS_TYPE_UINT32)
                dbus_message_iter_get_basic(&it, &id);
            const bool wasCurrent = id == self->currentOfferId;
            const bool ok = id != 0 && self->store.removeEntry(id);
            if (ok) {
                self->publishAndChanged();
                if (wasCurrent)
                    self->reserveAfterRemoval();
            }
            return sendBool(ok);
        }
        if (memberStr == "Clear") {
            DBusMessageIter it;
            const char *bucket = "";
            if (needIter(&it) && dbus_message_iter_get_arg_type(&it) == DBUS_TYPE_STRING)
                dbus_message_iter_get_basic(&it, &bucket);
            const bool pinned = bucket != nullptr && std::strcmp(bucket, "pinned") == 0;
            bool currentPinned = false;
            const bool currentRemoved = self->currentOfferId != 0
                && self->store.isPinned(self->currentOfferId, &currentPinned)
                && currentPinned == pinned;
            const uint32_t removed = self->store.clearBucket(pinned);
            if (removed > 0) {
                self->publishAndChanged();
                if (currentRemoved)
                    self->reserveAfterRemoval();
            }
            DBusMessage *reply = dbus_message_new_method_return(message);
            if (reply != nullptr) {
                dbus_message_append_args(reply, DBUS_TYPE_UINT32, &removed, DBUS_TYPE_INVALID);
                dbus_connection_send(self->conn, reply, nullptr);
                dbus_message_unref(reply);
                dbus_connection_flush(self->conn);
            }
            return DBUS_HANDLER_RESULT_HANDLED;
        }
        if (memberStr == "Preview") {
            DBusMessageIter it;
            uint32_t id = 0;
            if (needIter(&it) && dbus_message_iter_get_arg_type(&it) == DBUS_TYPE_UINT32)
                dbus_message_iter_get_basic(&it, &id);
            const std::string preview = id != 0 ? self->store.previewPathFor(id) : std::string();
            DBusMessage *reply = dbus_message_new_method_return(message);
            if (reply != nullptr) {
                const char *text = preview.c_str();
                dbus_message_append_args(reply, DBUS_TYPE_STRING, &text, DBUS_TYPE_INVALID);
                dbus_connection_send(self->conn, reply, nullptr);
                dbus_message_unref(reply);
                dbus_connection_flush(self->conn);
            }
            return DBUS_HANDLER_RESULT_HANDLED;
        }
        if (memberStr == "Offer" || memberStr == "OfferAndSelect") {
            DBusMessageIter it;
            const char *mime = "";
            int fd = -1;
            if (needIter(&it) && dbus_message_iter_get_arg_type(&it) == DBUS_TYPE_STRING) {
                dbus_message_iter_get_basic(&it, &mime);
                if (dbus_message_iter_next(&it) && dbus_message_iter_get_arg_type(&it) == DBUS_TYPE_UNIX_FD)
                    dbus_message_iter_get_basic(&it, &fd);
            }
            // The reply is sent later, once the data has been read from the fd.
            self->startOffer(message, mime != nullptr ? mime : "", fd,
                             memberStr == "OfferAndSelect");
            return DBUS_HANDLER_RESULT_HANDLED;
        }
        return sendError();
    }

    static dbus_bool_t addWatch(DBusWatch *watch, void *data)
    {
        auto *self = static_cast<Service *>(data);
        self->dbusFd = dbus_watch_get_unix_fd(watch);
        self->dbusWatchFlags = dbus_watch_get_flags(watch);
        return TRUE;
    }
    static void removeWatch(DBusWatch *, void *data)
    {
        auto *self = static_cast<Service *>(data);
        self->dbusFd = -1;
        self->dbusWatchFlags = 0;
    }
    static void toggleWatch(DBusWatch *watch, void *data)
    {
        auto *self = static_cast<Service *>(data);
        self->dbusFd = dbus_watch_get_unix_fd(watch);
        self->dbusWatchFlags = dbus_watch_get_flags(watch);
    }

    bool connectBus()
    {
        DBusError error;
        dbus_error_init(&error);
        conn = dbus_bus_get(DBUS_BUS_SESSION, &error);
        if (conn == nullptr) {
            logLine("no session bus");
            dbus_error_free(&error);
            return false;
        }
        dbus_connection_set_exit_on_disconnect(conn, FALSE);
        dbus_connection_set_watch_functions(conn, &addWatch, &removeWatch, &toggleWatch, this, nullptr);
        static const DBusObjectPathVTable vtable = {nullptr, &onMessage, nullptr, nullptr, nullptr, nullptr};
        if (!dbus_connection_register_object_path(conn, "/org/vibranium/Clipboard1", &vtable, this)) {
            logLine("could not register /org/vibranium/Clipboard1");
            return false;
        }
        const int rc = dbus_bus_request_name(conn, "org.vibranium.Clipboard", DBUS_NAME_FLAG_DO_NOT_QUEUE, &error);
        if (rc != DBUS_REQUEST_NAME_REPLY_PRIMARY_OWNER) {
            logLine("bus name org.vibranium.Clipboard is already owned");
            dbus_error_free(&error);
            return false;
        }
        return true;
    }

    void dispatchBus()
    {
        if (conn == nullptr)
            return;
        int guard = 0;
        while (dbus_connection_read_write_dispatch(conn, 0) == DBUS_DISPATCH_DATA_REMAINS && guard++ < 64) {
        }
        while (dbus_connection_get_dispatch_status(conn) == DBUS_DISPATCH_DATA_REMAINS && guard++ < 128)
            dbus_connection_dispatch(conn);
    }

    // The connection is in a terminal error state (protocol error or
    // broken socket). Nothing on it can recover, and a clipboard manager
    // without its Wayland connection captures nothing: exit nonzero and
    // let the unit's Restart=on-failure bring up a fresh connection.
    void waylandFatal()
    {
        const int err = display != nullptr ? ::wl_display_get_error(display) : 0;
        logLine("Wayland connection failed (" + std::string(std::strerror(err != 0 ? err : errno)) + "); exiting");
        wlBroken = true;
        exitCode = 1;
        quit = true;
    }

    int nearestDeadlineMs() const
    {
        int64_t best = -1;
        const int64_t now = nowMs();
        auto consider = [&](int64_t deadline) {
            const int64_t remain = deadline - now;
            const int64_t clamped = remain < 0 ? 0 : remain;
            if (best < 0 || clamped < best)
                best = clamped;
        };
        if (capture.active)
            consider(capture.deadlineMs);
        if (heldOffer != nullptr)
            consider(offerDeadlineMs);
        if (trimAtMs != 0)
            consider(trimAtMs);
        if (best < 0)
            return -1;
        return best > 1000000 ? 1000000 : static_cast<int>(best);
    }

    void run(int signalReadFd)
    {
        while (!quit) {
            if (display != nullptr && !wlBroken && !wlPrepared) {
                if (::wl_display_prepare_read(display) == 0) {
                    wlPrepared = true;
                } else {
                    if (::wl_display_dispatch_pending(display) < 0) {
                        // A display in error never drains its queue, so
                        // prepare_read would fail forever: without this
                        // the loop spins at 100% CPU and never polls.
                        waylandFatal();
                        continue;
                    }
                    flushWl();
                    continue;
                }
            }

            // The set of descriptors changes all the time, so it is built again for
            // each poll. The tags say which handler each one belongs to.
            enum { TagSignal, TagDbus, TagWl, TagCapture, TagOffer, TagSend, TagSockListen, TagSockClient, TagWorker };
            std::vector<struct pollfd> pfds;
            std::vector<int> tags;
            auto addFd = [&](int fd, short events, int tag) {
                if (fd < 0)
                    return;
                struct pollfd pfd {};
                pfd.fd = fd;
                pfd.events = events;
                pfds.push_back(pfd);
                tags.push_back(tag);
            };
            addFd(signalReadFd, POLLIN, TagSignal);
            if (dbusFd >= 0 && (dbusWatchFlags & DBUS_WATCH_READABLE) != 0)
                addFd(dbusFd, POLLIN, TagDbus);
            int wlFd = -1;
            if (display != nullptr && !wlBroken && wlPrepared) {
                wlFd = ::wl_display_get_fd(display);
                addFd(wlFd, POLLIN, TagWl);
            }
            if (capture.active) {
                for (const Stage &stage : capture.stages)
                    if (!stage.done && stage.readFd >= 0)
                        addFd(stage.readFd, POLLIN, TagCapture);
            }
            if (offerFd >= 0)
                addFd(offerFd, POLLIN, TagOffer);
            for (const Send &send : sends)
                addFd(send.fd, POLLOUT, TagSend);
            addFd(sockListenFd, POLLIN, TagSockListen);
            for (const SockClient &client : sockClients)
                addFd(client.fd, static_cast<short>(POLLIN | (client.outPos < client.out.size() ? POLLOUT : 0)), TagSockClient);
            addFd(worker.notifyFd(), POLLIN, TagWorker);

            const int timeout = nearestDeadlineMs();
            const int ready = ::poll(pfds.data(), pfds.size(), timeout);
            if (ready < 0) {
                if (errno == EINTR)
                    continue;
                logLine("poll failed");
                break;
            }

            bool wlReady = false;
            bool wlHangup = false;
            bool dbusReady = false;
            bool captureReady = false;
            bool offerReady = false;
            bool sendReady = false;
            bool sockListenReady = false;
            bool workerReady = false;
            std::vector<std::pair<int, short>> clientEvents;
            for (std::size_t i = 0; i < pfds.size(); i++) {
                const short revents = pfds[i].revents;
                if (revents == 0)
                    continue;
                switch (tags[i]) {
                case TagSignal: {
                    char buf[64];
                    while (::read(signalReadFd, buf, sizeof(buf)) > 0) {
                    }
                    quit = true;
                    break;
                }
                case TagDbus: dbusReady = true; break;
                case TagWl:
                    wlReady = (revents & POLLIN) != 0;
                    wlHangup = (revents & (POLLHUP | POLLERR)) != 0;
                    break;
                case TagCapture: captureReady = true; break;
                case TagOffer: offerReady = true; break;
                case TagSend: sendReady = true; break;
                case TagSockListen: sockListenReady = true; break;
                case TagSockClient: clientEvents.emplace_back(pfds[i].fd, revents); break;
                case TagWorker: workerReady = true; break;
                default: break;
                }
            }
            if (quit)
                break;

            if (display != nullptr && !wlBroken && wlPrepared) {
                if (wlReady) {
                    const int readRc = ::wl_display_read_events(display);
                    wlPrepared = false;
                    if (readRc < 0 || ::wl_display_dispatch_pending(display) < 0)
                        waylandFatal();
                } else {
                    ::wl_display_cancel_read(display);
                    wlPrepared = false;
                    if (wlHangup) {
                        wlBroken = true;
                        logLine("Wayland connection lost");
                    }
                }
                flushWl();
            }
            if (dbusReady)
                dispatchBus();
            if (captureReady)
                pollCaptureStages();
            if (offerReady)
                pollOfferFd();
            if (sendReady)
                pollSends();
            for (const auto &[fd, revents] : clientEvents)
                for (SockClient &client : sockClients)
                    if (client.fd == fd)
                        serviceSockClient(client, revents);
            if (sockListenReady)
                acceptSockClients();
            if (workerReady)
                applyProbeResults();

            if (capture.active && nowMs() >= capture.deadlineMs)
                captureDeadlineHit();
            if (heldOffer != nullptr && nowMs() >= offerDeadlineMs) {
                vlog("offer read timed out dropped");
                finishOffer(false);
            }
            if (!sends.empty())
                pollSends();
            flushStream();
            reapSockClients();
            if (trimAtMs != 0 && nowMs() >= trimAtMs) {
                trimAtMs = 0;
                if (store.compact())
                    vlog("database compacted");
                trimResidentPages();
            }
        }
    }

    void shutdown()
    {
        worker.stop();
        closeSocket();
        if (heldOffer != nullptr)
            finishOffer(false);
        if (capture.active)
            cleanupCapture();
        disconnectWayland();
        if (conn != nullptr) {
            // The session connection is shared (dbus_bus_get), so it
            // is flushed but never closed or unref'd here.
            dbus_connection_flush(conn);
            conn = nullptr;
        }
    }
};

namespace {

std::string resolveStateDir()
{
    const char *override = std::getenv("VB_CLIPBOARD_DIR");
    if (override != nullptr && *override != '\0')
        return override;
    return vb::paths::vibraniumState() + "/clipboard";
}

std::string resolveRuntimeDir()
{
    const char *override = std::getenv("VB_CLIPBOARD_RUNTIME_DIR");
    if (override != nullptr && *override != '\0')
        return override;
    return vb::paths::vibraniumRuntime();
}

void printHelp(const std::string &prog)
{
    std::printf("Usage: %s [options]\n", prog.c_str());
    std::printf("\n");
    std::printf("Vibranium's clipboard history deamon.\n");
    std::printf("\n");
    std::printf("  -h, --help        Show this help and exit\n");
    std::printf("      --version     Print version and exit\n");
    std::printf("  -v, --verbose     Log capture events to stderr\n");
    std::printf("      --test-mode   Do not connect to Wayland; captures arrive via Offer\n");
}

} // namespace

int main(int argc, char **argv)
{
    ::mallopt(M_ARENA_MAX, 1);
    ::mallopt(M_TRIM_THRESHOLD, 64 * 1024);
    ::mallopt(M_MMAP_THRESHOLD, 64 * 1024);

    const std::string prog = argc > 0 ? baseNameOf(argv[0]) : "vb-core-clipboard";
    bool testMode = ::getenv("VB_CLIPBOARD_TEST_MODE") != nullptr;
    bool verbose = false;
    bool endOptions = false;
    for (int i = 1; i < argc; i++) {
        const std::string arg = argv[i];
        if (endOptions) {
            std::fprintf(stderr, "%s: unexpected argument '%s'\n", prog.c_str(), arg.c_str());
            std::fprintf(stderr, "Try '%s --help' for more information.\n", prog.c_str());
            return 2;
        }
        if (arg == "--") {
            endOptions = true;
        } else if (arg == "-h" || arg == "--help") {
            printHelp(prog);
            return 0;
        } else if (arg == "--version") {
            std::printf("vb-core-clipboard 1.0\n");
            return 0;
        } else if (arg == "-v" || arg == "--verbose") {
            verbose = true;
        } else if (arg == "--test-mode") {
            testMode = true;
        } else if (!arg.empty() && arg[0] == '-') {
            std::fprintf(stderr, "%s: unrecognized option '%s'\n", prog.c_str(), arg.c_str());
            std::fprintf(stderr, "Try '%s --help' for more information.\n", prog.c_str());
            return 2;
        } else {
            std::fprintf(stderr, "%s: unexpected argument '%s'\n", prog.c_str(), arg.c_str());
            std::fprintf(stderr, "Try '%s --help' for more information.\n", prog.c_str());
            return 2;
        }
    }

    std::signal(SIGPIPE, SIG_IGN);
    int signalFds[2];
    if (::pipe2(signalFds, O_CLOEXEC | O_NONBLOCK) != 0) {
        std::fprintf(stderr, "%s: signal pipe failed\n", prog.c_str());
        return 1;
    }
    g_signalWriteFd = signalFds[1];
    std::signal(SIGINT, onSignal);
    std::signal(SIGTERM, onSignal);

    cb::Store store(resolveStateDir(), resolveRuntimeDir());
    if (!store.open()) {
        std::fprintf(stderr, "%s: could not open clipboard database\n", prog.c_str());
        return 1;
    }

    Service service(store);
    service.prog = prog;
    service.verbose = verbose;

    if (!service.connectBus()) {
        ::close(signalFds[0]);
        ::close(signalFds[1]);
        return 1;
    }
    if (!testMode && !service.connectWayland()) {
        service.shutdown();
        ::close(signalFds[0]);
        ::close(signalFds[1]);
        return 75;
    }
    {
        uint64_t epoch = 0;
        if (::getrandom(&epoch, sizeof(epoch), GRND_NONBLOCK) != sizeof(epoch))
            epoch = static_cast<uint64_t>(nowMs()) ^ (static_cast<uint64_t>(::getpid()) << 32);
        char hex[24];
        std::snprintf(hex, sizeof(hex), "%016llx", static_cast<unsigned long long>(epoch));
        service.epochHex = hex;
    }
    if (!service.listenSocket(resolveRuntimeDir() + "/clipboard.sock"))
        service.logLine("socket listen failed; D-Bus only");
    service.scheduleStartupProbes();
    trimResidentPages();
    std::fprintf(stderr, "%s: ready\n", prog.c_str());
    std::fflush(stderr);

    service.run(signalFds[0]);
    service.shutdown();

    ::close(signalFds[0]);
    ::close(signalFds[1]);
    return service.exitCode;
}
