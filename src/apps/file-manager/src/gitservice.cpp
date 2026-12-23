#include "gitservice.h"

#include <QJsonObject>
#include <QString>

#include <chrono>
#include <memory>
#include <mutex>
#include <string>
#include <string_view>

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
