#include "gitservice.h"
#include "pathkey.h"

#include <QJsonObject>
#include <QString>

#include <chrono>
#include <cstdlib>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>

#include <sys/stat.h>
#include <dirent.h>

#ifdef HAVE_LIBGIT2
#include <git2.h>
#endif

namespace {

#ifdef HAVE_LIBGIT2

using Clock = std::chrono::steady_clock;
constexpr auto kGitDeadline = std::chrono::milliseconds(5000);

template<typename T, void (*Free)(T *)>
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
using GitRemote = std::unique_ptr<git_remote, GitDeleter<git_remote, git_remote_free>>;

void initGit()
{
    static std::once_flag once;
    std::call_once(once, [] { git_libgit2_init(); });
}

QString oidHex(const git_oid *oid)
{
    if (oid == nullptr)
        return {};
    char buffer[GIT_OID_HEXSZ + 1];
    git_oid_tostr(buffer, sizeof(buffer), oid);
    return QString::fromLatin1(buffer);
}

QString shortRefName(const char *name)
{
    QString ref = name != nullptr ? QString::fromUtf8(name) : QString();
    const char *prefixes[] = {"refs/remotes/", "refs/heads/", "refs/tags/"};
    for (const char *prefix : prefixes) {
        const QString value = QString::fromLatin1(prefix);
        if (ref.startsWith(value))
            return ref.mid(value.size());
    }
    return ref;
}

bool stopped(const CancelToken &cancel, Clock::time_point deadline)
{
    return cancel.cancelled() || Clock::now() >= deadline;
}

std::string_view trimView(std::string_view value)
{
    std::size_t begin = 0;
    std::size_t end = value.size();
    const auto isSpace = [](char c) {
        return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == '\v';
    };
    while (begin < end && isSpace(value[begin]))
        ++begin;
    while (end > begin && isSpace(value[end - 1]))
        --end;
    return value.substr(begin, end - begin);
}

// Same host/path reduction as the clipboard repository card.
std::string cleanGitRemote(const std::string &urlIn)
{
    std::string url(trimView(urlIn));
    if (url.size() >= 4 && url.compare(url.size() - 4, 4, ".git") == 0)
        url.resize(url.size() - 4);
    if (url.empty())
        return {};
    const auto stripSlashes = [](std::string value) {
        while (!value.empty() && value.back() == '/')
            value.pop_back();
        return value;
    };
    const std::size_t scheme = url.find("://");
    if (scheme == std::string::npos) {
        std::size_t hostStart = 0;
        const std::size_t at = url.find('@');
        const std::size_t colon = url.find(':');
        const std::size_t slash = url.find('/');
        if (at != std::string::npos
            && (slash == std::string::npos || at < slash)
            && (colon == std::string::npos || at < colon)) {
            if (at == 0)
                return url;
            hostStart = at + 1;
        }
        const std::size_t separator = url.find(':', hostStart);
        if (separator == std::string::npos || separator == hostStart
            || separator + 1 >= url.size())
            return url;
        const std::string host = url.substr(hostStart, separator - hostStart);
        if (host.find_first_of("/@") != std::string::npos)
            return url;
        return stripSlashes(host + "/" + url.substr(separator + 1));
    }
    if (scheme == 0)
        return url;
    const char first = url[0];
    if (!((first >= 'a' && first <= 'z') || (first >= 'A' && first <= 'Z')))
        return url;
    for (std::size_t i = 1; i < scheme; ++i) {
        const char c = url[i];
        const bool valid = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
            || (c >= '0' && c <= '9') || c == '+' || c == '.' || c == '-';
        if (!valid)
            return url;
    }
    std::size_t hostStart = scheme + 3;
    const std::size_t slash = url.find('/', hostStart);
    if (slash == std::string::npos || slash + 1 >= url.size())
        return url;
    const std::size_t at = url.find('@', hostStart);
    if (at != std::string::npos && at < slash)
        hostStart = at + 1;
    if (slash == hostStart)
        return url;
    return stripSlashes(url.substr(hostStart, slash - hostStart) + "/"
                        + url.substr(slash + 1));
}


bool canonicalPath(const QByteArray &path, QByteArray *out)
{
    if (path.isEmpty() || out == nullptr)
        return false;
    char *resolved = ::realpath(path.constData(), nullptr);
    if (resolved == nullptr)
        return false;
    *out = QByteArray(resolved);
    ::free(resolved);
    return true;
}

bool hasGitAncestor(const QByteArray &canonicalFolder)
{
    QByteArray at = canonicalFolder;
    for (;;) {
        const QByteArray dotGit = at == "/" ? QByteArrayLiteral("/.git")
                                            : at + QByteArrayLiteral("/.git");
        struct stat info;
        if (::lstat(dotGit.constData(), &info) == 0)
            return true;
        if (at == "/" || at.isEmpty())
            return false;
        const QByteArray parent = parentRawPath(at);
        if (parent.isEmpty() || parent == at)
            return false;
        at = parent;
    }
}

quint16 signBitsFromStatus(unsigned int status)
{
    if ((status & GIT_STATUS_CONFLICTED) != 0)
        return GitSignConflict;
    quint16 bits = GitSignNone;
    if ((status & (GIT_STATUS_INDEX_DELETED | GIT_STATUS_WT_DELETED)) != 0)
        bits |= GitSignDeleted;
    if ((status & (GIT_STATUS_INDEX_MODIFIED | GIT_STATUS_WT_MODIFIED
                   | GIT_STATUS_INDEX_TYPECHANGE | GIT_STATUS_WT_TYPECHANGE)) != 0)
        bits |= GitSignModified;
    if ((status & (GIT_STATUS_INDEX_RENAMED | GIT_STATUS_WT_RENAMED)) != 0)
        bits |= GitSignRenamed;
    if ((status & GIT_STATUS_INDEX_NEW) != 0)
        bits |= GitSignAdded;
    if ((status & GIT_STATUS_WT_NEW) != 0)
        bits |= GitSignUntracked;
    return bits;
}

quint16 stagedBitsFromStatus(unsigned int status)
{
    if ((status & GIT_STATUS_CONFLICTED) != 0)
        return GitSignNone;
    quint16 bits = GitSignNone;
    if ((status & GIT_STATUS_INDEX_DELETED) != 0)
        bits |= GitSignDeleted;
    if ((status & (GIT_STATUS_INDEX_MODIFIED | GIT_STATUS_INDEX_TYPECHANGE)) != 0)
        bits |= GitSignModified;
    if ((status & GIT_STATUS_INDEX_RENAMED) != 0)
        bits |= GitSignRenamed;
    if ((status & GIT_STATUS_INDEX_NEW) != 0)
        bits |= GitSignAdded;
    return bits;
}

quint16 unstagedBitsFromStatus(unsigned int status)
{
    if ((status & GIT_STATUS_CONFLICTED) != 0)
        return GitSignConflict;
    quint16 bits = GitSignNone;
    if ((status & GIT_STATUS_WT_DELETED) != 0)
        bits |= GitSignDeleted;
    if ((status & (GIT_STATUS_WT_MODIFIED | GIT_STATUS_WT_TYPECHANGE)) != 0)
        bits |= GitSignModified;
    if ((status & GIT_STATUS_WT_RENAMED) != 0)
        bits |= GitSignRenamed;
    if ((status & GIT_STATUS_WT_NEW) != 0)
        bits |= GitSignUntracked;
    return bits;
}

void addSignBits(QHash<QByteArray, quint16> *exact,
                 QHash<QByteArray, quint16> *aggregate,
                 QHash<QByteArray, std::array<quint32, 6>> *aggregateCounts,
                 const QByteArray &full, const QByteArray &prefix, quint16 bits)
{
    if (bits == GitSignNone)
        return;
    (*exact)[full] = quint16(exact->value(full, GitSignNone) | bits);
    int slash = full.lastIndexOf('/');
    while (slash > 0) {
        const QByteArray parent = full.left(slash);
        if (!prefix.isEmpty() && parent == prefix)
            break;
        (*aggregate)[parent] = quint16(aggregate->value(parent, GitSignNone) | bits);
        auto &counts = (*aggregateCounts)[parent];
        for (int bit = 0; bit < 6; ++bit) {
            if ((bits & quint16(1u << bit)) != 0)
                ++counts[size_t(bit)];
        }
        slash = parent.lastIndexOf('/');
    }
}

struct SignForeachState {
    const CancelToken *cancel = nullptr;
    Clock::time_point deadline;
    const QByteArray *relPrefix = nullptr;
    GitSignProbe *probe = nullptr;
    int visited = 0;
    bool aborted = false;
};

int collectGitSigns(const char *rawPath, unsigned int status, void *rawState)
{
    auto *state = static_cast<SignForeachState *>(rawState);
    if (state == nullptr)
        return -1;
    if ((++state->visited & 31) == 0
        && (state->cancel->cancelled() || Clock::now() >= state->deadline)) {
        state->aborted = true;
        return -1;
    }
    if (rawPath == nullptr || *rawPath == '\0')
        return 0;
    const quint16 bits = signBitsFromStatus(status);
    const quint16 stagedBits = stagedBitsFromStatus(status);
    const quint16 unstagedBits = unstagedBitsFromStatus(status);
    if (bits == GitSignNone && stagedBits == GitSignNone && unstagedBits == GitSignNone)
        return 0;

    QByteArray full(rawPath);
    while (full.size() > 1 && full.endsWith('/'))
        full.chop(1);
    if (full.isEmpty())
        return 0;

    const QByteArray &prefix = *state->relPrefix;
    QByteArray relative;
    if (prefix.isEmpty()) {
        relative = full;
    } else if (full == prefix) {
        return 0;
    } else if (full.startsWith(prefix + '/')) {
        relative = full.mid(prefix.size() + 1);
    } else {
        return 0;
    }
    if (relative.isEmpty())
        return 0;

    GitSignProbe *probe = state->probe;
    if (stagedBits != GitSignNone)
        ++probe->summary.staged;
    if ((unstagedBits & quint16(~GitSignUntracked)) != 0)
        ++probe->summary.unstaged;
    if ((unstagedBits & GitSignUntracked) != 0)
        ++probe->summary.untracked;
    if ((unstagedBits & GitSignConflict) != 0)
        ++probe->summary.conflicts;
    if ((unstagedBits & (GitSignDeleted | GitSignModified | GitSignRenamed)) != 0)
        ++probe->summary.restorable;
    addSignBits(&probe->exact, &probe->aggregate, &probe->aggregateCounts,
                full, prefix, bits);
    addSignBits(&probe->staged.exact, &probe->staged.aggregate,
                &probe->staged.aggregateCounts, full, prefix, stagedBits);
    addSignBits(&probe->unstaged.exact, &probe->unstaged.aggregate,
                &probe->unstaged.aggregateCounts, full, prefix, unstagedBits);
    return 0;
}

QByteArray statusEntryPath(const git_status_entry *entry)
{
    if (entry == nullptr)
        return {};
    const git_diff_delta *delta = entry->head_to_index != nullptr
        ? entry->head_to_index : entry->index_to_workdir;
    if (delta == nullptr)
        return {};
    // A rename's visible path is the new path; the old path may belong to a
    // different folder and has no row in the current listing.
    if (delta->new_file.path != nullptr && delta->new_file.path[0] != '\0')
        return QByteArray(delta->new_file.path);
    if (delta->old_file.path != nullptr)
        return QByteArray(delta->old_file.path);
    return {};
}

#endif // HAVE_LIBGIT2

} // namespace

bool probeGitRepository(const QByteArray &path, const CancelToken &cancel, GitInfo *info)
{
#ifdef HAVE_LIBGIT2
    if (info == nullptr || path.isEmpty() || cancel.cancelled())
        return false;
    initGit();
    const auto deadline = Clock::now() + kGitDeadline;
    if (stopped(cancel, deadline))
        return false;

    git_repository *rawRepo = nullptr;
    if (git_repository_open_ext(&rawRepo, path.constData(),
                                GIT_REPOSITORY_OPEN_NO_SEARCH, nullptr) != 0) {
        if (rawRepo != nullptr)
            git_repository_free(rawRepo);
        return false;
    }
    GitRepository repo;
    repo.reset(rawRepo);
    if (stopped(cancel, deadline))
        return false;

    GitInfo git;
    GitReference head;
    git_reference *rawHead = nullptr;
    const int headRc = git_repository_head(&rawHead, repo.get());
    if (rawHead != nullptr)
        head.reset(rawHead);
    // No commits yet: HEAD names a branch that does not exist, so read the
    // symbolic target for its name.
    if (headRc == GIT_EUNBORNBRANCH) {
        GitReference symbolic;
        git_reference *rawSymbolic = nullptr;
        if (git_reference_lookup(&rawSymbolic, repo.get(), "HEAD") == 0
            && rawSymbolic != nullptr) {
            symbolic.reset(rawSymbolic);
            git.branch = shortRefName(git_reference_symbolic_target(symbolic.get()));
        }
    } else if (headRc == 0 && head != nullptr) {
        const git_oid *target = git_reference_target(head.get());
        git.oid = oidHex(target);
        if (git_repository_head_detached(repo.get()) == 1) {
            git.detached = true;
        } else {
            const char *branch = nullptr;
            if (git_branch_name(&branch, head.get()) == 0 && branch != nullptr)
                git.branch = QString::fromUtf8(branch);
            else if (const char *shortName = git_reference_shorthand(head.get()))
                git.branch = QString::fromUtf8(shortName);

            if (!git.branch.isEmpty()) {
                git_reference *rawUpstream = nullptr;
                const int upstreamRc = git_branch_upstream(&rawUpstream, head.get());
                if (upstreamRc == 0 && rawUpstream != nullptr) {
                    GitReference upstream;
                    upstream.reset(rawUpstream);
                    if (const char *upstreamName = git_reference_shorthand(upstream.get()))
                        git.upstream = QString::fromUtf8(upstreamName);
                    const git_oid *upstreamOid = git_reference_target(upstream.get());
                    if (target != nullptr && upstreamOid != nullptr) {
                        std::size_t ahead = 0;
                        std::size_t behind = 0;
                        if (git_graph_ahead_behind(&ahead, &behind, repo.get(),
                                                   target, upstreamOid) == 0) {
                            git.ahead = static_cast<qint64>(ahead);
                            git.behind = static_cast<qint64>(behind);
                        }
                    }
                } else {
                    // An upstream is configured but its ref is missing, which means the
                    // remote branch was deleted.
                    git_buf upstreamName = GIT_BUF_INIT;
                    if (git_branch_upstream_name(&upstreamName, repo.get(),
                                                 git_reference_name(head.get())) == 0
                        && upstreamName.ptr != nullptr) {
                        git.upstream = shortRefName(upstreamName.ptr);
                        git.gone = true;
                    }
                    git_buf_dispose(&upstreamName);
                }
            }
        }
    } else {
        return false;
    }

    if (stopped(cancel, deadline))
        return false;

    git_status_options statusOptions = {};
    git_status_options_init(&statusOptions, GIT_STATUS_OPTIONS_VERSION);
    statusOptions.show = GIT_STATUS_SHOW_INDEX_AND_WORKDIR;
    statusOptions.flags = GIT_STATUS_OPT_INCLUDE_UNTRACKED
        | GIT_STATUS_OPT_EXCLUDE_SUBMODULES;
    git_status_list *rawStatuses = nullptr;
    if (git_status_list_new(&rawStatuses, repo.get(), &statusOptions) != 0) {
        if (rawStatuses != nullptr)
            git_status_list_free(rawStatuses);
        return false;
    }
    GitStatusList statuses;
    statuses.reset(rawStatuses);
    constexpr unsigned indexMask = GIT_STATUS_INDEX_NEW | GIT_STATUS_INDEX_MODIFIED
        | GIT_STATUS_INDEX_DELETED | GIT_STATUS_INDEX_RENAMED
        | GIT_STATUS_INDEX_TYPECHANGE;
    constexpr unsigned worktreeMask = GIT_STATUS_WT_NEW | GIT_STATUS_WT_MODIFIED
        | GIT_STATUS_WT_DELETED | GIT_STATUS_WT_TYPECHANGE
        | GIT_STATUS_WT_RENAMED | GIT_STATUS_WT_UNREADABLE;
    const std::size_t statusCount = git_status_list_entrycount(statuses.get());
    for (std::size_t i = 0; i < statusCount; ++i) {
        if (stopped(cancel, deadline))
            return false;
        const git_status_entry *entry = git_status_byindex(statuses.get(), i);
        if (entry == nullptr)
            continue;
        const unsigned bits = static_cast<unsigned>(entry->status);
        if (bits & indexMask)
            ++git.staged;
        if (bits & worktreeMask)
            ++git.unstaged;
        // A conflict needs work on both sides, so it counts as both.
        if (bits & GIT_STATUS_CONFLICTED) {
            ++git.staged;
            ++git.unstaged;
        }
    }

    if (stopped(cancel, deadline))
        return false;

    if (!git.oid.isEmpty()) {
        git_revwalk *rawWalk = nullptr;
        if (git_revwalk_new(&rawWalk, repo.get()) == 0 && rawWalk != nullptr) {
            GitRevwalk walk;
            walk.reset(rawWalk);
            const QByteArray oidText = git.oid.toLatin1();
            git_oid headOid;
            if (git_oid_fromstr(&headOid, oidText.constData()) == 0
                && git_revwalk_push(walk.get(), &headOid) == 0) {
                git_oid commitOid;
                if (git_revwalk_next(&commitOid, walk.get()) == 0) {
                    git_object *rawObject = nullptr;
                    if (git_object_lookup(&rawObject, repo.get(), &commitOid,
                                          GIT_OBJECT_COMMIT) == 0
                        && rawObject != nullptr) {
                        GitObject object;
                        object.reset(rawObject);
                        git_buf shortId = GIT_BUF_INIT;
                        if (git_object_short_id(&shortId, object.get()) == 0
                            && shortId.ptr != nullptr) {
                            git.chash = QString::fromUtf8(shortId.ptr);
                        }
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
                                git.cauthor = QString::fromUtf8(author->name);
                            if (author->email != nullptr)
                                git.cemail = QString::fromUtf8(author->email);
                        }
                        if (committer != nullptr)
                            git.ctime = QString::number(qint64(committer->when.time));
                        if (const char *summary = git_commit_summary(commit.get()))
                            git.csubject = QString::fromUtf8(summary);
                    }
                }
            }
        }
    }

    if (stopped(cancel, deadline))
        return false;

    git_remote *rawRemote = nullptr;
    if (git_remote_lookup(&rawRemote, repo.get(), "origin") == 0
        && rawRemote != nullptr) {
        GitRemote remote;
        remote.reset(rawRemote);
        if (const char *url = git_remote_url(remote.get()))
            git.remote = QString::fromStdString(cleanGitRemote(url));
    } else if (rawRemote != nullptr) {
        git_remote_free(rawRemote);
    }

    *info = std::move(git);
    return true;
#else
    Q_UNUSED(path)
    Q_UNUSED(cancel)
    Q_UNUSED(info)
    return false;
#endif
}


bool probeGitSigns(const QByteArray &folder, const CancelToken &cancel,
                   int deadlineMs, GitSignProbe *probe)
{
    if (probe == nullptr)
        return false;
    *probe = GitSignProbe{};
#ifdef HAVE_LIBGIT2
    if (folder.isEmpty() || cancel.cancelled())
        return false;
    const auto deadline = Clock::now()
        + std::chrono::milliseconds(deadlineMs > 1 ? deadlineMs : 1);
    QByteArray canonicalFolder;
    if (!canonicalPath(folder, &canonicalFolder) || !hasGitAncestor(canonicalFolder))
        return false;
    initGit();
    git_repository *rawRepo = nullptr;
    if (git_repository_open_ext(&rawRepo, canonicalFolder.constData(), 0, nullptr) != 0) {
        if (rawRepo != nullptr)
            git_repository_free(rawRepo);
        return false;
    }
    GitRepository repo;
    repo.reset(rawRepo);
    if (stopped(cancel, deadline))
        return false;
    const char *workdirRaw = git_repository_workdir(repo.get());
    if (workdirRaw == nullptr)
        return false; // bare repository
    QByteArray workdir(workdirRaw);
    while (workdir.size() > 1 && workdir.endsWith('/'))
        workdir.chop(1);
    if (workdir.isEmpty())
        return false;

    QByteArray relPrefix;
    if (canonicalFolder == workdir) {
        relPrefix.clear();
    } else if (workdir == "/") {
        if (!canonicalFolder.startsWith('/'))
            return false;
        relPrefix = canonicalFolder.mid(1);
    } else if (canonicalFolder.startsWith(workdir + '/')) {
        relPrefix = canonicalFolder.mid(workdir.size() + 1);
    } else {
        return false;
    }

    GitSignProbe result;
    result.available = true;
    result.workdir = workdir;
    result.relPrefix = relPrefix;

    git_status_options options = {};
    git_status_options_init(&options, GIT_STATUS_OPTIONS_VERSION);
    options.show = GIT_STATUS_SHOW_INDEX_AND_WORKDIR;
    options.flags = GIT_STATUS_OPT_INCLUDE_UNTRACKED
        | GIT_STATUS_OPT_RECURSE_UNTRACKED_DIRS
        | GIT_STATUS_OPT_EXCLUDE_SUBMODULES
        | GIT_STATUS_OPT_RENAMES_HEAD_TO_INDEX
        | GIT_STATUS_OPT_RENAMES_INDEX_TO_WORKDIR;
    QByteArray pathspec = relPrefix;
    char *pathspecEntry = nullptr;
    git_strarray pathspecArray{};
    if (!pathspec.isEmpty()) {
        pathspecEntry = pathspec.data();
        pathspecArray.strings = &pathspecEntry;
        pathspecArray.count = 1;
        options.pathspec = pathspecArray;
        // A directory literally named a[1] is a path, not a glob.
        options.flags |= GIT_STATUS_OPT_DISABLE_PATHSPEC_MATCH;
    }

    git_status_list *rawStatuses = nullptr;
    if (git_status_list_new(&rawStatuses, repo.get(), &options) != 0) {
        if (rawStatuses != nullptr)
            git_status_list_free(rawStatuses);
        return false;
    }
    GitStatusList statuses;
    statuses.reset(rawStatuses);
    SignForeachState state;
    state.cancel = &cancel;
    state.deadline = deadline;
    state.relPrefix = &result.relPrefix;
    state.probe = &result;
    const std::size_t statusCount = git_status_list_entrycount(statuses.get());
    for (std::size_t i = 0; i < statusCount; ++i) {
        if (stopped(cancel, deadline))
            return false;
        const git_status_entry *entry = git_status_byindex(statuses.get(), i);
        if (entry == nullptr)
            continue;
        const QByteArray path = statusEntryPath(entry);
        if (path.isEmpty())
            continue;
        if (collectGitSigns(path.constData(), static_cast<unsigned>(entry->status),
                            &state) != 0 && state.aborted)
            return false;
    }
    if (state.aborted || cancel.cancelled() || Clock::now() >= deadline)
        return false;
    *probe = std::move(result);
    return true;
#else
    Q_UNUSED(folder)
    Q_UNUSED(cancel)
    Q_UNUSED(deadlineMs)
    return false;
#endif
}

bool gitSignsRepoAvailable(const QByteArray &folder)
{
#ifdef HAVE_LIBGIT2
    if (folder.isEmpty())
        return false;
    QByteArray canonicalFolder;
    if (!canonicalPath(folder, &canonicalFolder) || !hasGitAncestor(canonicalFolder))
        return false;
    initGit();
    git_repository *rawRepo = nullptr;
    if (git_repository_open_ext(&rawRepo, canonicalFolder.constData(), 0, nullptr) != 0) {
        if (rawRepo != nullptr)
            git_repository_free(rawRepo);
        return false;
    }
    const bool worktree = git_repository_workdir(rawRepo) != nullptr;
    git_repository_free(rawRepo);
    return worktree;
#else
    Q_UNUSED(folder)
    return false;
#endif
}

quint16 gitSignsForRelative(const GitSignProbe &probe,
                            const QByteArray &relativePath, bool isDir)
{
    if (!probe.available || relativePath.isEmpty())
        return GitSignNone;
    const QByteArray full = probe.relPrefix.isEmpty()
        ? relativePath : probe.relPrefix + '/' + relativePath;
    quint16 bits = probe.exact.value(full, GitSignNone);
    if (isDir)
        bits = quint16(bits | probe.aggregate.value(full, GitSignNone));
    return bits;
}

quint16 gitStagedForRelative(const GitSignProbe &probe,
                             const QByteArray &relativePath, bool isDir)
{
    if (!probe.available || relativePath.isEmpty())
        return GitSignNone;
    const QByteArray full = probe.relPrefix.isEmpty()
        ? relativePath : probe.relPrefix + '/' + relativePath;
    quint16 bits = probe.staged.exact.value(full, GitSignNone);
    if (isDir)
        bits = quint16(bits | probe.staged.aggregate.value(full, GitSignNone));
    return bits;
}

quint16 gitUnstagedForRelative(const GitSignProbe &probe,
                               const QByteArray &relativePath, bool isDir)
{
    if (!probe.available || relativePath.isEmpty())
        return GitSignNone;
    const QByteArray full = probe.relPrefix.isEmpty()
        ? relativePath : probe.relPrefix + '/' + relativePath;
    quint16 bits = probe.unstaged.exact.value(full, GitSignNone);
    if (isDir)
        bits = quint16(bits | probe.unstaged.aggregate.value(full, GitSignNone));
    return bits;
}

bool gitSignWatchDirs(const QByteArray &folder, QVector<QByteArray> *dirs)
{
    if (dirs == nullptr)
        return false;
    dirs->clear();
#ifdef HAVE_LIBGIT2
    if (folder.isEmpty())
        return false;
    QByteArray canonicalFolder;
    if (!canonicalPath(folder, &canonicalFolder) || !hasGitAncestor(canonicalFolder))
        return false;
    initGit();
    git_repository *rawRepo = nullptr;
    if (git_repository_open_ext(&rawRepo, canonicalFolder.constData(), 0, nullptr) != 0) {
        if (rawRepo != nullptr)
            git_repository_free(rawRepo);
        return false;
    }
    GitRepository repo;
    repo.reset(rawRepo);
    if (git_repository_workdir(repo.get()) == nullptr)
        return false;
    const char *rawGitDir = git_repository_path(repo.get());
    if (rawGitDir == nullptr || *rawGitDir == '\0')
        return false;
    QByteArray gitDir(rawGitDir);
    while (gitDir.size() > 1 && gitDir.endsWith('/'))
        gitDir.chop(1);
    if (gitDir.isEmpty())
        return false;
    dirs->append(gitDir);

    // Loose branch refs can sit in nested directories (feature/foo). Watch
    // each existing directory under refs/heads so a commit or branch update
    // produces an event without touching the object store.
    const QByteArray heads = gitDir + QByteArrayLiteral("/refs/heads");
    struct stat info;
    if (::stat(heads.constData(), &info) == 0 && S_ISDIR(info.st_mode)) {
        QVector<QByteArray> pending;
        pending.append(heads);
        dirs->append(heads);
        while (!pending.isEmpty()) {
            const QByteArray current = pending.takeLast();
            DIR *directory = ::opendir(current.constData());
            if (directory == nullptr)
                continue;
            while (const dirent *entry = ::readdir(directory)) {
                if (entry->d_name[0] == '.'
                    && (entry->d_name[1] == '\0'
                        || (entry->d_name[1] == '.' && entry->d_name[2] == '\0')))
                    continue;
                const QByteArray child = current + '/' + QByteArray(entry->d_name);
                struct stat childInfo;
                if (::stat(child.constData(), &childInfo) == 0 && S_ISDIR(childInfo.st_mode)) {
                    dirs->append(child);
                    pending.append(child);
                }
            }
            ::closedir(directory);
        }
    }
    return true;
#else
    Q_UNUSED(folder)
    return false;
#endif
}

static QString signCountsTextFor(
    const GitSignProbe &probe,
    const QHash<QByteArray, std::array<quint32, 6>> &aggregateCounts,
    const QByteArray &relativePath, bool isDir, quint16 bits)
{
    if (!probe.available || relativePath.isEmpty() || bits == GitSignNone)
        return QString();
    const QByteArray full = probe.relPrefix.isEmpty()
        ? relativePath : probe.relPrefix + '/' + relativePath;
    std::array<quint32, 6> counts{};
    if (isDir) {
        const auto found = aggregateCounts.constFind(full);
        if (found != aggregateCounts.cend())
            counts = found.value();
    }
    for (int bit = 0; bit < 6; ++bit) {
        if ((bits & quint16(1u << bit)) != 0 && counts[size_t(bit)] == 0)
            counts[size_t(bit)] = 1;
    }
    QString out;
    for (int bit = 0; bit < 6; ++bit) {
        if (bit > 0)
            out += QLatin1Char(',');
        out += QString::number(counts[size_t(bit)]);
    }
    return out;
}

QString gitSignCountsText(const GitSignProbe &probe,
                          const QByteArray &relativePath, bool isDir,
                          quint16 bits)
{
    return signCountsTextFor(probe, probe.aggregateCounts, relativePath, isDir, bits);
}

QString gitStagedCountsText(const GitSignProbe &probe,
                            const QByteArray &relativePath, bool isDir,
                            quint16 bits)
{
    return signCountsTextFor(probe, probe.staged.aggregateCounts,
                             relativePath, isDir, bits);
}

QString gitUnstagedCountsText(const GitSignProbe &probe,
                              const QByteArray &relativePath, bool isDir,
                              quint16 bits)
{
    return signCountsTextFor(probe, probe.unstaged.aggregateCounts,
                             relativePath, isDir, bits);
}

QJsonObject gitInfoToJsonObject(const GitInfo &info)
{
    QJsonObject object;
    object.insert(QStringLiteral("branch"), info.branch);
    object.insert(QStringLiteral("upstream"), info.upstream);
    object.insert(QStringLiteral("ahead"), double(info.ahead));
    object.insert(QStringLiteral("behind"), double(info.behind));
    object.insert(QStringLiteral("gone"), info.gone);
    object.insert(QStringLiteral("detached"), info.detached);
    object.insert(QStringLiteral("staged"), double(info.staged));
    object.insert(QStringLiteral("unstaged"), double(info.unstaged));
    object.insert(QStringLiteral("chash"), info.chash);
    object.insert(QStringLiteral("csubject"), info.csubject);
    object.insert(QStringLiteral("cauthor"), info.cauthor);
    object.insert(QStringLiteral("cemail"), info.cemail);
    object.insert(QStringLiteral("ctime"), info.ctime);
    object.insert(QStringLiteral("remote"), info.remote);
    return object;
}

namespace {

#ifdef HAVE_LIBGIT2

struct PreparedGitPath {
    QByteArray relative;
    bool isDir = false;
};

struct PreparedGitPaths {
    GitRepository repo;
    QVector<PreparedGitPath> relative;
    bool wholeRepository = false;
};

struct GitPathspec {
    QVector<char *> pointers;
    git_strarray array{};
};

bool pathIsDirectory(const QByteArray &path)
{
    struct stat info;
    return ::stat(path.constData(), &info) == 0 && S_ISDIR(info.st_mode);
}

// Renames expose the new path in status, but undoing one needs the old path
// in the pathspec as well. Map every detected rename's new path to its old.
QHash<QByteArray, QByteArray> gitRenameOrigins(git_repository *repo)
{
    QHash<QByteArray, QByteArray> origins;
    if (repo == nullptr)
        return origins;
    git_status_options options = {};
    git_status_options_init(&options, GIT_STATUS_OPTIONS_VERSION);
    options.show = GIT_STATUS_SHOW_INDEX_AND_WORKDIR;
    options.flags = GIT_STATUS_OPT_INCLUDE_UNTRACKED
        | GIT_STATUS_OPT_RECURSE_UNTRACKED_DIRS
        | GIT_STATUS_OPT_EXCLUDE_SUBMODULES
        | GIT_STATUS_OPT_RENAMES_HEAD_TO_INDEX
        | GIT_STATUS_OPT_RENAMES_INDEX_TO_WORKDIR;
    git_status_list *rawStatuses = nullptr;
    if (git_status_list_new(&rawStatuses, repo, &options) != 0) {
        if (rawStatuses != nullptr)
            git_status_list_free(rawStatuses);
        return origins;
    }
    GitStatusList statuses;
    statuses.reset(rawStatuses);
    const char *rawWorkdir = git_repository_workdir(repo);
    QByteArray workdir = rawWorkdir != nullptr ? QByteArray(rawWorkdir) : QByteArray();
    while (workdir.size() > 1 && workdir.endsWith('/'))
        workdir.chop(1);
    const auto addDelta = [&origins, &workdir](const git_diff_delta *delta) {
        if (delta == nullptr || delta->old_file.path == nullptr
            || delta->new_file.path == nullptr)
            return;
        const QByteArray oldPath(delta->old_file.path);
        const QByteArray newPath(delta->new_file.path);
        if (oldPath.isEmpty() || newPath.isEmpty() || oldPath == newPath)
            return;
        // Never overwrite a new untracked file the user created at the old
        // name after renaming the old one away.
        if (!workdir.isEmpty()) {
            const QByteArray oldAbsolute = workdir == "/"
                ? QByteArrayLiteral("/") + oldPath : workdir + '/' + oldPath;
            struct stat info;
            if (::lstat(oldAbsolute.constData(), &info) == 0)
                return;
        }
        origins.insert(newPath, oldPath);
    };
    const std::size_t count = git_status_list_entrycount(statuses.get());
    for (std::size_t i = 0; i < count; ++i) {
        const git_status_entry *entry = git_status_byindex(statuses.get(), i);
        if (entry == nullptr)
            continue;
        if ((entry->status & GIT_STATUS_INDEX_RENAMED) != 0)
            addDelta(entry->head_to_index);
        if ((entry->status & GIT_STATUS_WT_RENAMED) != 0)
            addDelta(entry->index_to_workdir);
    }
    return origins;
}

GitActionResult gitActionFailure(const char *code, const char *message)
{
    return {false, QString::fromLatin1(code), QString::fromLatin1(message)};
}

bool prepareGitPaths(const QByteArray &folder, const QVector<QByteArray> &paths,
                     PreparedGitPaths *prepared, GitActionResult *error,
                     bool allowFolder = false)
{
    // Validate and canonicalize the requested folder plus each selection
    // path before handing them to libgit2. Relative paths and paths outside
    // the folder are rejected; the resulting UTF-8 strings are owned by the
    // returned PreparedGitPaths value.
    initGit();
    QByteArray cleanFolder;
    if (!cleanRawPath(folder, &cleanFolder)) {
        *error = gitActionFailure("invalid-path",
            "The folder identity is malformed");
        return false;
    }
    QByteArray canonicalFolder;
    if (!canonicalPath(cleanFolder, &canonicalFolder))
        canonicalFolder = cleanFolder;
    git_repository *rawRepo = nullptr;
    if (git_repository_open_ext(&rawRepo, canonicalFolder.constData(), 0, nullptr) != 0) {
        if (rawRepo != nullptr)
            git_repository_free(rawRepo);
        const git_error *gitError = git_error_last();
        if (gitError != nullptr && gitError->message != nullptr
            && QString::fromUtf8(gitError->message).contains(
                QStringLiteral("could not find repository"), Qt::CaseInsensitive)) {
            *error = gitActionFailure("not-repository",
                "This folder is not inside a Git repository");
        } else {
            *error = gitActionFailure("not-repository",
                "This folder is not inside a Git repository");
        }
        return false;
    }
    prepared->repo.reset(rawRepo);
    if (git_repository_workdir(prepared->repo.get()) == nullptr) {
        *error = gitActionFailure("not-repository",
            "Git actions need a working tree");
        return false;
    }
    const QByteArray rawWorkdir(git_repository_workdir(prepared->repo.get()));
    QByteArray workdir;
    if (!canonicalPath(rawWorkdir, &workdir))
        workdir = rawWorkdir;
    while (workdir.size() > 1 && workdir.endsWith('/'))
        workdir.chop(1);

    QByteArray baseRelative;
    if (canonicalFolder == workdir) {
        baseRelative.clear();
    } else if (workdir == "/") {
        if (!canonicalFolder.startsWith('/')) {
            *error = gitActionFailure("invalid-path",
                "The folder is outside this repository");
            return false;
        }
        baseRelative = canonicalFolder.mid(1);
    } else if (canonicalFolder.startsWith(workdir + '/')) {
        baseRelative = canonicalFolder.mid(workdir.size() + 1);
    } else {
        *error = gitActionFailure("invalid-path",
            "The folder is outside this repository");
        return false;
    }

    if (paths.isEmpty()) {
        *error = gitActionFailure("invalid-argument", "No files are selected");
        return false;
    }
    const QHash<QByteArray, QByteArray> renameOrigins
        = gitRenameOrigins(prepared->repo.get());
    const auto appendPath = [prepared](const QByteArray &relative, bool isDir) {
        for (const PreparedGitPath &existing : prepared->relative) {
            if (existing.relative == relative)
                return;
        }
        prepared->relative.append({relative, isDir});
    };
    for (const QByteArray &rawPath : paths) {
        QByteArray cleanPath;
        if (!cleanRawPath(rawPath, &cleanPath)) {
            *error = gitActionFailure("invalid-path",
                "A selected path identity is malformed");
            return false;
        }
        if (cleanPath == cleanFolder) {
            if (!allowFolder) {
                *error = gitActionFailure("invalid-argument",
                    "The current folder cannot be changed");
                return false;
            }
            if (baseRelative.isEmpty()) {
                prepared->wholeRepository = true;
            } else {
                appendPath(baseRelative, true);
                const QByteArray origin = renameOrigins.value(baseRelative);
                if (!origin.isEmpty())
                    appendPath(origin, false);
            }
            continue;
        }
        QByteArray suffix;
        if (cleanFolder == "/") {
            if (!cleanPath.startsWith('/')) {
                *error = gitActionFailure("invalid-path",
                    "A selected path is outside the current folder");
                return false;
            }
            suffix = cleanPath.mid(1);
        } else if (cleanPath.startsWith(cleanFolder + '/')) {
            suffix = cleanPath.mid(cleanFolder.size() + 1);
        } else {
            *error = gitActionFailure("invalid-path",
                "A selected path is outside the current folder");
            return false;
        }
        if (suffix.isEmpty()) {
            *error = gitActionFailure("invalid-argument",
                "A selected path is outside the current folder");
            return false;
        }
        const QByteArray relative = baseRelative.isEmpty()
            ? suffix : baseRelative + '/' + suffix;
        appendPath(relative, pathIsDirectory(cleanPath));
        const QByteArray origin = renameOrigins.value(relative);
        if (!origin.isEmpty())
            appendPath(origin, false);
    }
    return true;
}

// libgit2's index and reset pathspecs use glob matching by default. Escape
// every glob metacharacter so a literal file or folder name such as app/[id]
// or a* cannot select a sibling, and expand directories to their children.
QByteArray escapedGitPathspec(const QByteArray &path, bool isDir)
{
    QByteArray out;
    out.reserve(path.size() * 2 + 2);
    for (int i = 0; i < path.size(); ++i) {
        const char c = path.at(i);
        if (c == '\\' || c == '*' || c == '?' || c == '[' || c == ']'
            || (i == 0 && c == '!'))
            out += '\\';
        out += c;
    }
    if (isDir)
        out += "/*";
    return out;
}

QVector<QByteArray> globGitPathspecs(const PreparedGitPaths &prepared)
{
    if (prepared.wholeRepository && prepared.relative.isEmpty())
        return {QByteArrayLiteral("*")};
    QVector<QByteArray> out;
    out.reserve(prepared.relative.size() * 2);
    for (const PreparedGitPath &path : prepared.relative) {
        // A folder can be a real directory, a symlink to a directory, or a
        // tracked file replaced by a directory. Include both the literal path
        // and its children so every form is matched without selecting a
        // sibling.
        out.append(escapedGitPathspec(path.relative, false));
        if (path.isDir)
            out.append(escapedGitPathspec(path.relative, true));
    }
    return out;
}

GitPathspec makeGitPathspec(QVector<QByteArray> &relative)
{
    GitPathspec out;
    out.pointers.reserve(relative.size());
    for (QByteArray &path : relative)
        out.pointers.append(path.data());
    out.array.strings = out.pointers.data();
    out.array.count = size_t(out.pointers.size());
    return out;
}

#endif // HAVE_LIBGIT2

} // namespace

static GitActionResult gitStageImpl(const QByteArray &folder,
                                    const QVector<QByteArray> &paths,
                                    bool allowFolder)
{
#ifdef HAVE_LIBGIT2
    PreparedGitPaths prepared;
    GitActionResult failure;
    if (!prepareGitPaths(folder, paths, &prepared, &failure, allowFolder))
        return failure;
    git_index *rawIndex = nullptr;
    if (git_repository_index(&rawIndex, prepared.repo.get()) != 0) {
        if (rawIndex != nullptr)
            git_index_free(rawIndex);
        return gitActionFailure("git-failed", "Could not open the Git index");
    }
    std::unique_ptr<git_index, GitDeleter<git_index, git_index_free>> index(rawIndex);
    QVector<QByteArray> patterns = globGitPathspecs(prepared);
    GitPathspec pathspec = makeGitPathspec(patterns);
    // add_all stages new and modified entries (and resolves conflicts);
    // update_all stages deletions and refreshes tracked content. Together they
    // match `git add -A -- <paths>`.
    if (git_index_add_all(index.get(), &pathspec.array,
                          GIT_INDEX_ADD_DEFAULT, nullptr, nullptr) != 0)
        return gitActionFailure("git-failed", "Could not stage the selected paths");
    if (git_index_update_all(index.get(), &pathspec.array, nullptr, nullptr) != 0)
        return gitActionFailure("git-failed", "Could not stage the selected paths");
    if (git_index_write(index.get()) != 0)
        return gitActionFailure("git-failed", "Could not write the Git index");
    return {true, {}, {}};
#else
    Q_UNUSED(folder)
    Q_UNUSED(paths)
    Q_UNUSED(allowFolder)
    return {false, QStringLiteral("unavailable"),
            QStringLiteral("Git actions require the libgit2 build")};
#endif
}

GitActionResult gitStagePaths(const QByteArray &folder,
                              const QVector<QByteArray> &paths)
{
    return gitStageImpl(folder, paths, false);
}

GitActionResult gitStageAll(const QByteArray &folder)
{
    return gitStageImpl(folder, QVector<QByteArray>{folder}, true);
}

static GitActionResult gitUnstageImpl(const QByteArray &folder,
                                      const QVector<QByteArray> &paths,
                                      bool allowFolder)
{
#ifdef HAVE_LIBGIT2
    PreparedGitPaths prepared;
    GitActionResult failure;
    if (!prepareGitPaths(folder, paths, &prepared, &failure, allowFolder))
        return failure;
    git_object *rawHead = nullptr;
    if (git_revparse_single(&rawHead, prepared.repo.get(), "HEAD^{commit}") != 0)
        rawHead = nullptr; // unborn branch: clearing the index matches HEAD
    GitObject head;
    head.reset(rawHead);
    QVector<QByteArray> patterns = globGitPathspecs(prepared);
    GitPathspec pathspec = makeGitPathspec(patterns);
    if (git_reset_default(prepared.repo.get(), head.get(), &pathspec.array) != 0)
        return gitActionFailure("git-failed", "Could not unstage the selected paths");
    return {true, {}, {}};
#else
    Q_UNUSED(folder)
    Q_UNUSED(paths)
    Q_UNUSED(allowFolder)
    return {false, QStringLiteral("unavailable"),
            QStringLiteral("Git actions require the libgit2 build")};
#endif
}

GitActionResult gitUnstagePaths(const QByteArray &folder,
                                const QVector<QByteArray> &paths)
{
    return gitUnstageImpl(folder, paths, false);
}

GitActionResult gitUnstageAll(const QByteArray &folder)
{
    return gitUnstageImpl(folder, QVector<QByteArray>{folder}, true);
}

static GitActionResult gitDiscardImpl(const QByteArray &folder,
                                      const QVector<QByteArray> &paths,
                                      bool allowFolder)
{
#ifdef HAVE_LIBGIT2
    PreparedGitPaths prepared;
    GitActionResult failure;
    if (!prepareGitPaths(folder, paths, &prepared, &failure, allowFolder))
        return failure;
    git_object *rawHead = nullptr;
    if (git_revparse_single(&rawHead, prepared.repo.get(), "HEAD^{commit}") != 0)
        rawHead = nullptr;
    GitObject head;
    head.reset(rawHead);
    if (prepared.wholeRepository && head.get() != nullptr) {
        git_checkout_options checkout = {};
        git_checkout_options_init(&checkout, GIT_CHECKOUT_OPTIONS_VERSION);
        checkout.checkout_strategy = GIT_CHECKOUT_FORCE | GIT_CHECKOUT_RECREATE_MISSING
            | GIT_CHECKOUT_REMOVE_UNTRACKED;
        if (git_checkout_tree(prepared.repo.get(), head.get(), &checkout) != 0)
            return gitActionFailure("git-failed", "Could not discard the selected changes");
        return {true, {}, {}};
    }
    QVector<QByteArray> resetPaths = globGitPathspecs(prepared);
    GitPathspec resetSpec = makeGitPathspec(resetPaths);
    if (git_reset_default(prepared.repo.get(), head.get(), &resetSpec.array) != 0)
        return gitActionFailure("git-failed", "Could not reset the selected index entries");
    git_index *rawIndex = nullptr;
    if (git_repository_index(&rawIndex, prepared.repo.get()) != 0) {
        if (rawIndex != nullptr)
            git_index_free(rawIndex);
        return gitActionFailure("git-failed", "Could not open the Git index");
    }
    std::unique_ptr<git_index, GitDeleter<git_index, git_index_free>> index(rawIndex);
    git_checkout_options checkout = {};
    git_checkout_options_init(&checkout, GIT_CHECKOUT_OPTIONS_VERSION);
    checkout.checkout_strategy = GIT_CHECKOUT_FORCE | GIT_CHECKOUT_RECREATE_MISSING
        | GIT_CHECKOUT_REMOVE_UNTRACKED;
    // Use the escaped pathspec for checkout too: libgit2's literal pathspec
    // list still consumes backslash escapes even with the disable-match flag.
    checkout.paths = resetSpec.array;
    if (git_checkout_index(prepared.repo.get(), index.get(), &checkout) != 0)
        return gitActionFailure("git-failed", "Could not discard the selected changes");
    return {true, {}, {}};
#else
    Q_UNUSED(folder)
    Q_UNUSED(paths)
    Q_UNUSED(allowFolder)
    return {false, QStringLiteral("unavailable"),
            QStringLiteral("Git actions require the libgit2 build")};
#endif
}

GitActionResult gitDiscardPaths(const QByteArray &folder,
                                const QVector<QByteArray> &paths)
{
    return gitDiscardImpl(folder, paths, false);
}

GitActionResult gitDiscardAll(const QByteArray &folder)
{
    return gitDiscardImpl(folder, QVector<QByteArray>{folder}, true);
}

static GitActionResult gitRestoreImpl(const QByteArray &folder,
                                     const QVector<QByteArray> &paths,
                                     bool allowFolder)
{
#ifdef HAVE_LIBGIT2
    PreparedGitPaths prepared;
    GitActionResult failure;
    if (!prepareGitPaths(folder, paths, &prepared, &failure, allowFolder))
        return failure;
    git_index *rawIndex = nullptr;
    if (git_repository_index(&rawIndex, prepared.repo.get()) != 0) {
        if (rawIndex != nullptr)
            git_index_free(rawIndex);
        return gitActionFailure("git-failed", "Could not open the Git index");
    }
    std::unique_ptr<git_index, GitDeleter<git_index, git_index_free>> index(rawIndex);
    git_checkout_options checkout = {};
    git_checkout_options_init(&checkout, GIT_CHECKOUT_OPTIONS_VERSION);
    checkout.checkout_strategy = GIT_CHECKOUT_FORCE | GIT_CHECKOUT_RECREATE_MISSING;
    QVector<QByteArray> checkoutPaths;
    GitPathspec pathspec;
    if (!prepared.wholeRepository) {
        checkoutPaths = globGitPathspecs(prepared);
        pathspec = makeGitPathspec(checkoutPaths);
        checkout.paths = pathspec.array;
    }
    if (git_checkout_index(prepared.repo.get(), index.get(), &checkout) != 0)
        return gitActionFailure("git-failed", "Could not restore the selected changes");
    return {true, {}, {}};
#else
    Q_UNUSED(folder)
    Q_UNUSED(paths)
    Q_UNUSED(allowFolder)
    return {false, QStringLiteral("unavailable"),
            QStringLiteral("Git actions require the libgit2 build")};
#endif
}

GitActionResult gitRestorePaths(const QByteArray &folder,
                                const QVector<QByteArray> &paths)
{
    return gitRestoreImpl(folder, paths, false);
}

GitActionResult gitRestoreAll(const QByteArray &folder)
{
    return gitRestoreImpl(folder, QVector<QByteArray>{folder}, true);
}
