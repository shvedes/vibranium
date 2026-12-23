// Probe worker implementation. See worker.h for the scheduling model.

#include "worker.h"

#include "json.h"

#include <git2.h>
#include <pthread.h>
#include <signal.h>
#include <sys/eventfd.h>
#include <sys/syscall.h>
#include <unistd.h>
#include <vb/mediainfo/card.h>

#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstring>
#include <deque>
#include <functional>
#include <mutex>
#include <optional>

namespace cb {

struct ProbeWorker::State {
    std::mutex mu;
    std::condition_variable cv;
    std::condition_variable exited;
    std::deque<ProbeJob> bg;
    std::optional<ProbeJob> fg;
    std::deque<ProbeResult> results;
    std::atomic<uint64_t> fgGen{0};
    std::atomic<bool> fgPending{false};
    std::atomic<bool> stop{false};
    bool alive = false;
    int efd = -1;
};

namespace {

using probe::GitInfo;

constexpr unsigned kWalkSlice = 512;
constexpr auto kIdleExit = std::chrono::seconds(30);
constexpr int kPreviewDeadlineMs = 5000;

using Clock = std::chrono::steady_clock;

struct Deadline {
    explicit Deadline(int ms) : at(Clock::now() + std::chrono::milliseconds(ms)) {}
    bool expired() const { return Clock::now() >= at; }
    Clock::time_point at;
};

enum class StopState { Running, Cancelled, TimedOut };

StopState stopState(const std::function<bool()> &cancel, const Deadline &deadline)
{
    if (cancel && cancel())
        return StopState::Cancelled;
    if (deadline.expired())
        return StopState::TimedOut;
    return StopState::Running;
}

void setIoClass(bool idle)
{
    // ioprio_set(IOPRIO_WHO_PROCESS, this thread): IDLE (3) or BE (2)/4.
    const int value = idle ? (3 << 13) : ((2 << 13) | 4);
    ::syscall(SYS_ioprio_set, 1, 0, value);
}

uint64_t fnvMix(uint64_t h, uint64_t v)
{
    for (int i = 0; i < 8; i++) {
        h ^= (v >> (i * 8)) & 0xFF;
        h *= 1099511628211ull;
    }
    return h;
}

template <typename T, void (*Free)(T *)>
struct GitDeleter {
    void operator()(T *ptr) const
    {
        if (ptr != nullptr)
            Free(ptr);
    }
};

using GitRepository = std::unique_ptr<git_repository, GitDeleter<git_repository, git_repository_free>>;
using GitReference = std::unique_ptr<git_reference, GitDeleter<git_reference, git_reference_free>>;
using GitStatusList = std::unique_ptr<git_status_list, GitDeleter<git_status_list, git_status_list_free>>;
using GitRevwalk = std::unique_ptr<git_revwalk, GitDeleter<git_revwalk, git_revwalk_free>>;
using GitObject = std::unique_ptr<git_object, GitDeleter<git_object, git_object_free>>;
using GitCommit = std::unique_ptr<git_commit, GitDeleter<git_commit, git_commit_free>>;

void initGit()
{
    static std::once_flag once;
    std::call_once(once, [] { git_libgit2_init(); });
}

std::string oidHex(const git_oid *oid)
{
    if (oid == nullptr)
        return {};
    char buf[GIT_OID_HEXSZ + 1];
    git_oid_tostr(buf, sizeof(buf), oid);
    return std::string(buf);
}

std::string shortRefName(const char *name)
{
    std::string ref = name != nullptr ? name : "";
    for (const char *prefix : {"refs/remotes/", "refs/heads/", "refs/tags/"}) {
        const std::size_t n = std::strlen(prefix);
        if (ref.rfind(prefix, 0) == 0)
            return ref.substr(n);
    }
    return ref;
}

struct Task {
    explicit Task(ProbeJob j) : job(std::move(j))
    {
        res.id = job.id;
        res.interactive = job.interactive;
        res.client = job.client;
    }
    ProbeJob job;
    ProbeResult res;
    enum Phase { PAnatomy, PGit, PPreview, PDone } phase = PAnatomy;
    std::size_t pathIdx = 0;
    probe::TreeWalk walk;
    bool walking = false;
};

enum class Outcome { Done, Cancelled };

Outcome runGit(Task &t, const std::function<bool()> &cancel)
{
    ProbeResult &res = t.res;
    const std::string &path = t.job.paths[0];
    const Deadline deadline(kPreviewDeadlineMs);
    initGit();

    const std::optional<probe::GitRepo> repoInfo = probe::discoverGit(path);
    res.gitDone = true;
    if (!repoInfo) {
        res.gitRepo = false;
        return Outcome::Done;
    }
    res.gitFingerprint = probe::gitFingerprint(*repoInfo);
    // Nothing changed since the last probe, so skip the slow status scan.
    if (t.job.gitHavePrev && !t.job.gitForce && res.gitFingerprint == t.job.gitFingerprint) {
        res.gitRepo = true;
        res.gitUnchanged = true;
        return Outcome::Done;
    }
    StopState stop = stopState(cancel, deadline);
    if (stop == StopState::Cancelled) {
        res.gitDone = false;
        return Outcome::Cancelled;
    }
    if (stop == StopState::TimedOut) {
        res.gitRepo = false;
        return Outcome::Done;
    }

    git_repository *rawRepo = nullptr;
    if (git_repository_open_ext(&rawRepo, path.c_str(), 0, nullptr) != 0) {
        res.gitRepo = false;
        return Outcome::Done;
    }
    GitRepository repo;
    repo.reset(rawRepo);

    GitInfo g;
    GitReference head;
    git_reference *rawHead = nullptr;
    const int headRc = git_repository_head(&rawHead, repo.get());
    if (rawHead != nullptr)
        head.reset(rawHead);
    // No commits yet: HEAD names a branch that does not exist.
    if (headRc == GIT_EUNBORNBRANCH) {
        GitReference symbolic;
        git_reference *rawSymbolic = nullptr;
        if (git_reference_lookup(&rawSymbolic, repo.get(), "HEAD") == 0 && rawSymbolic != nullptr) {
            symbolic.reset(rawSymbolic);
            g.branch = shortRefName(git_reference_symbolic_target(symbolic.get()));
        }
    } else if (headRc == 0 && head != nullptr) {
        const git_oid *target = git_reference_target(head.get());
        g.oid = oidHex(target);
        if (git_repository_head_detached(repo.get()) == 1) {
            g.detached = true;
        } else {
            const char *branch = nullptr;
            if (git_branch_name(&branch, head.get()) == 0 && branch != nullptr)
                g.branch = branch;
            else if (const char *shortName = git_reference_shorthand(head.get()))
                g.branch = shortName;

            if (!g.branch.empty()) {
                git_reference *rawUpstream = nullptr;
                const int upRc = git_branch_upstream(&rawUpstream, head.get());
                if (upRc == 0 && rawUpstream != nullptr) {
                    GitReference upstream;
                    upstream.reset(rawUpstream);
                    if (const char *upName = git_reference_shorthand(upstream.get()))
                        g.upstream = upName;
                    const git_oid *upOid = git_reference_target(upstream.get());
                    if (target != nullptr && upOid != nullptr) {
                        std::size_t ahead = 0;
                        std::size_t behind = 0;
                        if (git_graph_ahead_behind(&ahead, &behind, repo.get(), target, upOid) == 0) {
                            g.ahead = static_cast<int64_t>(ahead);
                            g.behind = static_cast<int64_t>(behind);
                        }
                    }
                } else {
                    // An upstream is configured but its ref is missing, which means the
                    // remote branch was deleted.
                    git_buf upstreamName = GIT_BUF_INIT;
                    if (git_branch_upstream_name(&upstreamName, repo.get(), git_reference_name(head.get())) == 0
                        && upstreamName.ptr != nullptr) {
                        g.upstream = shortRefName(upstreamName.ptr);
                        g.gone = true;
                    }
                    git_buf_dispose(&upstreamName);
                }
            }
        }
    } else {
        res.gitRepo = false;
        return Outcome::Done;
    }

    stop = stopState(cancel, deadline);
    if (stop == StopState::Cancelled) {
        res.gitDone = false;
        return Outcome::Cancelled;
    }
    if (stop == StopState::TimedOut) {
        res.gitRepo = false;
        return Outcome::Done;
    }

    git_status_options statusOpts = {};
    git_status_options_init(&statusOpts, GIT_STATUS_OPTIONS_VERSION);
    statusOpts.show = GIT_STATUS_SHOW_INDEX_AND_WORKDIR;
    statusOpts.flags = GIT_STATUS_OPT_INCLUDE_UNTRACKED | GIT_STATUS_OPT_EXCLUDE_SUBMODULES;
    git_status_list *rawStatuses = nullptr;
    if (git_status_list_new(&rawStatuses, repo.get(), &statusOpts) != 0) {
        res.gitRepo = false;
        return Outcome::Done;
    }
    GitStatusList statuses;
    statuses.reset(rawStatuses);
    constexpr unsigned kIndexMask = GIT_STATUS_INDEX_NEW | GIT_STATUS_INDEX_MODIFIED
        | GIT_STATUS_INDEX_DELETED | GIT_STATUS_INDEX_RENAMED | GIT_STATUS_INDEX_TYPECHANGE;
    constexpr unsigned kWorktreeMask = GIT_STATUS_WT_NEW | GIT_STATUS_WT_MODIFIED
        | GIT_STATUS_WT_DELETED | GIT_STATUS_WT_TYPECHANGE | GIT_STATUS_WT_RENAMED
        | GIT_STATUS_WT_UNREADABLE;
    const std::size_t statusCount = git_status_list_entrycount(statuses.get());
    for (std::size_t i = 0; i < statusCount; i++) {
        const git_status_entry *entry = git_status_byindex(statuses.get(), i);
        if (entry == nullptr)
            continue;
        const unsigned bits = static_cast<unsigned>(entry->status);
        if (bits & kIndexMask)
            g.staged++;
        if (bits & kWorktreeMask)
            g.unstaged++;
        // A conflict needs work on both sides, so it counts as both.
        if (bits & GIT_STATUS_CONFLICTED) {
            g.staged++;
            g.unstaged++;
        }
    }

    stop = stopState(cancel, deadline);
    if (stop == StopState::Cancelled) {
        res.gitDone = false;
        return Outcome::Cancelled;
    }
    if (stop == StopState::TimedOut) {
        res.gitRepo = false;
        return Outcome::Done;
    }

    if (!g.oid.empty()) {
        // A commit never changes, so its details can be reused.
        if (t.job.gitHavePrev && t.job.gitPrev.oid == g.oid && !t.job.gitPrev.chash.empty()) {
            g.chash = t.job.gitPrev.chash;
            g.csubject = t.job.gitPrev.csubject;
            g.cauthor = t.job.gitPrev.cauthor;
            g.cemail = t.job.gitPrev.cemail;
            g.ctime = t.job.gitPrev.ctime;
        } else {
            git_revwalk *rawWalk = nullptr;
            if (git_revwalk_new(&rawWalk, repo.get()) == 0 && rawWalk != nullptr) {
                GitRevwalk walk;
                walk.reset(rawWalk);
                git_oid headOid;
                if (git_oid_fromstr(&headOid, g.oid.c_str()) == 0
                    && git_revwalk_push(walk.get(), &headOid) == 0) {
                    git_oid commitOid;
                    if (git_revwalk_next(&commitOid, walk.get()) == 0) {
                        git_object *rawObj = nullptr;
                        if (git_object_lookup(&rawObj, repo.get(), &commitOid, GIT_OBJECT_COMMIT) == 0
                            && rawObj != nullptr) {
                            GitObject obj;
                            obj.reset(rawObj);
                            git_buf shortId = GIT_BUF_INIT;
                            if (git_object_short_id(&shortId, obj.get()) == 0 && shortId.ptr != nullptr)
                                g.chash = shortId.ptr;
                            git_buf_dispose(&shortId);
                        }
                        git_commit *rawCommit = nullptr;
                        if (git_commit_lookup(&rawCommit, repo.get(), &commitOid) == 0
                            && rawCommit != nullptr) {
                            GitCommit commit;
                            commit.reset(rawCommit);
                            const git_signature *author = git_commit_author(commit.get());
                            const git_signature *committer = git_commit_committer(commit.get());
                            if (author != nullptr) {
                                if (author->name != nullptr)
                                    g.cauthor = author->name;
                                if (author->email != nullptr)
                                    g.cemail = author->email;
                            }
                            if (committer != nullptr)
                                g.ctime = std::to_string(static_cast<long long>(committer->when.time));
                            if (const char *summary = git_commit_summary(commit.get()))
                                g.csubject = summary;
                        }
                    }
                }
            }
            stop = stopState(cancel, deadline);
            if (stop == StopState::Cancelled) {
                res.gitDone = false;
                return Outcome::Cancelled;
            }
        }
    }
    g.remote = probe::cleanGitRemote(probe::gitOriginUrl(*repoInfo));
    res.gitRepo = true;
    res.git = std::move(g);
    return Outcome::Done;
}

Outcome runPreview(Task &t, const std::function<bool()> &cancel)
{
    ProbeResult &res = t.res;
    const std::string &path = t.job.paths[0];
    const probe::PathStat st = probe::statPath(path);
    uint64_t tag = 0;
    if (st.exists) {
        tag = 1469598103934665603ull;
        tag = fnvMix(tag, st.ino);
        tag = fnvMix(tag, st.dev);
        tag = fnvMix(tag, static_cast<uint64_t>(st.size));
        tag = fnvMix(tag, static_cast<uint64_t>(st.mtimeNs));
        tag |= 1; // never 0: 0 means "nothing held"
    }
    res.previewTag = tag;
    res.previewDone = true;
    if (tag != 0 && tag == t.job.previewTag) {
        res.previewSame = true;
        return Outcome::Done;
    }
    if (!st.exists || !st.reg) {
        res.previewJson = "{\"kind\":\"binary\"}";
        return Outcome::Done;
    }
    if (probe::isMediaPath(path)) {
        const Deadline deadline(kPreviewDeadlineMs);
        StopState stop = stopState(cancel, deadline);
        if (stop == StopState::Cancelled) {
            res.previewDone = false;
            return Outcome::Cancelled;
        }
        std::string mi;
        if (stop == StopState::Running) {
            std::string dump;
            const bool ok = vb::mediainfo::mediaInfoTextDump(path, &dump, 512u << 10);
            stop = stopState(cancel, deadline);
            if (stop == StopState::Cancelled) {
                res.previewDone = false;
                return Outcome::Cancelled;
            }
            if (ok && stop == StopState::Running)
                mi = probe::parseMediaInfoJson(dump);
        }
        res.previewJson = "{\"kind\":\"mediainfo\",\"mi\":" + (mi.empty() ? std::string("null") : mi) + "}";
        return Outcome::Done;
    }
    const probe::TextHead head = probe::textHead(path);
    if (head.text) {
        std::string json = "{\"kind\":\"textfile\",\"content\":";
        jsonEscapeInto(json, head.body);
        json.push_back('}');
        res.previewJson = std::move(json);
    } else {
        res.previewJson = "{\"kind\":\"binary\"}";
    }
    return Outcome::Done;
}

// Sums up the files behind a row one path or walk slice at a time, then moves
// the task on to the git phase.
void stepAnatomy(Task &t)
{
    if (!t.job.anatomy) {
        t.phase = Task::PGit;
        return;
    }
    Anatomy &a = t.res.anatomy;
    if (t.walking) {
        if (!t.walk.step(kWalkSlice))
            return;
        if (t.walk.capped()) {
            a.capped = true;
        } else {
            a.innerFiles += t.walk.files();
            a.bytes += t.walk.bytes();
        }
        t.walking = false;
        t.pathIdx++;
        return;
    }
    if (t.pathIdx < t.job.paths.size()) {
        const std::string &p = t.job.paths[t.pathIdx];
        const probe::PathStat st = probe::statPath(p);
        if (t.job.paths.size() == 1 && st.exists) {
            a.hasMeta = true;
            a.created = st.btime;
            a.modified = st.mtime;
        }
        if (!st.exists) {
            a.missing++;
        } else if (st.dir) {
            a.folders++;
            if (t.job.walk && t.walk.begin(p)) {
                t.walking = true;
                return;
            }
        } else if (st.reg) {
            a.bytes += static_cast<uint64_t>(st.size);
        }
        t.pathIdx++;
        return;
    }
    a.paths = t.job.paths.size();
    a.walked = t.job.walk;
    if (t.job.image && t.job.paths.size() == 1 && a.missing == 0)
        probe::sniffImageFile(t.job.paths[0], &a.imageW, &a.imageH);
    t.res.anatomyDone = true;
    t.phase = Task::PGit;
}

// Advances one task. Returns true once it is finished; false means
// "call again" (more walk slices, or a git/media probe cancelled by
// preemption that must be retried).
bool stepTask(Task &t, const std::function<bool()> &cancel)
{
    switch (t.phase) {
    case Task::PAnatomy:
        stepAnatomy(t);
        return false;
    case Task::PGit:
        if (t.job.git && !t.job.paths.empty() && runGit(t, cancel) == Outcome::Cancelled)
            return false;
        t.phase = Task::PPreview;
        return false;
    case Task::PPreview:
        if (t.job.preview && !t.job.paths.empty() && runPreview(t, cancel) == Outcome::Cancelled)
            return false;
        t.phase = Task::PDone;
        return true;
    case Task::PDone:
        return true;
    }
    return true;
}

void publish(ProbeWorker::State &s, ProbeResult res)
{
    {
        std::lock_guard<std::mutex> lk(s.mu);
        s.results.push_back(std::move(res));
    }
    const uint64_t one = 1;
    const ssize_t ignored = ::write(s.efd, &one, sizeof(one));
    (void)ignored;
}

void runWorker(const std::shared_ptr<ProbeWorker::State> &sp)
{
    ProbeWorker::State &s = *sp;
    sigset_t all;
    sigfillset(&all);
    ::pthread_sigmask(SIG_BLOCK, &all, nullptr);
    std::unique_ptr<Task> bgTask;
    for (;;) {
        std::optional<ProbeJob> fgJob;
        uint64_t gen = 0;
        {
            std::unique_lock<std::mutex> lk(s.mu);
            for (;;) {
                if (s.stop.load()) {
                    s.alive = false;
                    s.exited.notify_all();
                    return;
                }
                if (s.fg) {
                    fgJob = std::move(*s.fg);
                    s.fg.reset();
                    s.fgPending.store(false);
                    gen = s.fgGen.load();
                    break;
                }
                if (bgTask)
                    break;
                if (!s.bg.empty()) {
                    bgTask = std::make_unique<Task>(std::move(s.bg.front()));
                    s.bg.pop_front();
                    break;
                }
                const bool woke = s.cv.wait_for(lk, kIdleExit, [&] {
                    return s.stop.load() || s.fg.has_value() || !s.bg.empty();
                });
                if (!woke) {
                    s.alive = false;
                    s.exited.notify_all();
                    // Wake the loop with no results: its drain schedules the
                    // idle trim that returns what this thread used.
                    const uint64_t one = 1;
                    const ssize_t ignored = ::write(s.efd, &one, sizeof(one));
                    (void)ignored;
                    return;
                }
            }
        }
        if (fgJob) {
            setIoClass(false);
            Task t(std::move(*fgJob));
            const auto superseded = [&] { return s.fgGen.load() != gen || s.stop.load(); };
            while (!stepTask(t, superseded)) {
                if (superseded()) {
                    t.res.aborted = true;
                    break;
                }
            }
            if (!t.res.aborted)
                publish(s, std::move(t.res));
            continue;
        }
        setIoClass(true);
        const auto preempted = [&] { return s.fgPending.load() || s.stop.load(); };
        bool finished = false;
        while (!(finished = stepTask(*bgTask, preempted))) {
            if (preempted())
                break;
        }
        if (finished) {
            publish(s, std::move(bgTask->res));
            bgTask.reset();
        }
    }
}

void *threadMain(void *arg)
{
    std::unique_ptr<std::shared_ptr<ProbeWorker::State>> holder(static_cast<std::shared_ptr<ProbeWorker::State> *>(arg));
    runWorker(*holder);
    return nullptr;
}

} // namespace

ProbeWorker::ProbeWorker() : state_(std::make_shared<State>())
{
    state_->efd = ::eventfd(0, EFD_CLOEXEC | EFD_NONBLOCK);
}

ProbeWorker::~ProbeWorker()
{
    stop();
}

int ProbeWorker::notifyFd() const { return state_->efd; }

void ProbeWorker::post(ProbeJob job)
{
    State &s = *state_;
    std::lock_guard<std::mutex> lk(s.mu);
    if (s.stop.load())
        return;
    if (job.interactive) {
        s.fg = std::move(job);
        s.fgGen.fetch_add(1);
        s.fgPending.store(true);
    } else {
        bool merged = false;
        for (ProbeJob &q : s.bg) {
            if (q.id != job.id)
                continue;
            q.paths = std::move(job.paths);
            q.anatomy = q.anatomy || job.anatomy;
            q.walk = q.walk || job.walk;
            q.image = q.image || job.image;
            if (job.git) {
                q.git = true;
                q.gitForce = q.gitForce || job.gitForce;
                q.gitHavePrev = job.gitHavePrev;
                q.gitFingerprint = job.gitFingerprint;
                q.gitPrev = std::move(job.gitPrev);
            }
            merged = true;
            break;
        }
        if (!merged)
            s.bg.push_back(std::move(job));
    }
    if (!s.alive) {
        pthread_attr_t attr;
        pthread_attr_init(&attr);
        pthread_attr_setstacksize(&attr, 256 * 1024);
        pthread_attr_setdetachstate(&attr, PTHREAD_CREATE_DETACHED);
        auto *arg = new std::shared_ptr<State>(state_);
        pthread_t tid;
        if (::pthread_create(&tid, &attr, &threadMain, arg) == 0)
            s.alive = true;
        else
            delete arg;
        pthread_attr_destroy(&attr);
    }
    s.cv.notify_one();
}

std::vector<ProbeResult> ProbeWorker::drain()
{
    State &s = *state_;
    uint64_t counter = 0;
    const ssize_t ignored = ::read(s.efd, &counter, sizeof(counter));
    (void)ignored;
    std::vector<ProbeResult> out;
    std::lock_guard<std::mutex> lk(s.mu);
    out.reserve(s.results.size());
    for (ProbeResult &r : s.results)
        out.push_back(std::move(r));
    s.results.clear();
    return out;
}

void ProbeWorker::stop()
{
    State &s = *state_;
    std::unique_lock<std::mutex> lk(s.mu);
    s.stop.store(true);
    s.bg.clear();
    s.fg.reset();
    s.cv.notify_all();
    s.exited.wait_for(lk, std::chrono::milliseconds(500), [&] { return !s.alive; });
    if (!s.alive && s.efd >= 0) {
        ::close(s.efd);
        s.efd = -1;
    }
}

} // namespace cb
