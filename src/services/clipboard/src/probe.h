#pragma once

// Probe engine: every filesystem, git and media inspection the shell
// used to run as child processes from QML. These functions block (they
// stat, read and inspect), so the service only calls them from the probe
// worker thread (worker.h), never from the poll loop. They touch no
// SQLite state and no Wayland/D-Bus objects: inputs are paths, outputs
// are plain structs and JSON fragments.

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <optional>
#include <string>
#include <string_view>
#include <vector>

namespace cb::probe {

// ---------------------------------------------------------------------------
// Random-access byte source for format sniffers (file or memory).

class Source {
public:
    virtual ~Source() = default;
    // Reads up to n bytes at off; returns the count read (0 at EOF or error).
    virtual std::size_t read(uint64_t off, void *buf, std::size_t n) const = 0;
    virtual uint64_t size() const = 0;
};

class MemSource final : public Source {
public:
    MemSource(const void *data, std::size_t len) : data_(static_cast<const unsigned char *>(data)), len_(len) {}
    std::size_t read(uint64_t off, void *buf, std::size_t n) const override;
    uint64_t size() const override { return len_; }

private:
    const unsigned char *data_;
    std::size_t len_;
};

class FdSource final : public Source {
public:
    explicit FdSource(int fd);
    std::size_t read(uint64_t off, void *buf, std::size_t n) const override;
    uint64_t size() const override { return size_; }

private:
    int fd_;
    uint64_t size_ = 0;
};

// Pixel dimensions from the container header alone: PNG, JPEG (marker
// walk, any SOF depth), GIF, BMP, WebP (VP8/VP8L/VP8X), TIFF (IFD0) and
// ISO-BMFF stills (AVIF/HEIC `ispe`, largest wins). Seeks instead of
// slurping, so a 30 MiB JPEG with a fat EXIF block costs a few preads.
bool sniffImage(const Source &src, int64_t *w, int64_t *h);
bool sniffImageFile(const std::string &path, int64_t *w, int64_t *h);

// ---------------------------------------------------------------------------
// Path facts.

struct PathStat {
    bool exists = false;
    bool dir = false;
    bool reg = false;
    int64_t size = 0;
    int64_t btime = 0; // seconds, 0 when the filesystem keeps none
    int64_t mtime = 0;
    int64_t mtimeNs = 0;
    uint64_t ino = 0;
    uint64_t dev = 0;
};

// statx(2) following symlinks: the row names what the user copied, and
// a link to a folder is shown as that folder.
PathStat statPath(const std::string &path);

// Bounded, resumable, single-filesystem walk summing regular-file sizes
// below a directory: the `find -xdev -type f` contract without a fork.
//
// The walk is an explicit-stack DFS over directory fds (openat relative
// to the parent, O_NOFOLLOW below the root) with one shared getdents64
// buffer. Each directory is fully listed before any child is entered,
// so only the subdirectory names still to visit are held per level and
// the buffer never carries a parent's unread entries across a descent.
// step() runs a bounded number of entries and returns, which lets the
// worker preempt a background walk for an interactive probe and resume
// it afterwards from exactly where it stopped.
class TreeWalk {
public:
    static constexpr uint64_t kMaxFiles = 20000;
    static constexpr int kMaxDepth = 64;
    static constexpr int64_t kMaxActiveMs = 10000;

    TreeWalk() = default;
    ~TreeWalk();
    TreeWalk(const TreeWalk &) = delete;
    TreeWalk &operator=(const TreeWalk &) = delete;

    // Starts a walk at root (a directory; symlink allowed at the root
    // only). Returns false when root cannot be opened as a directory.
    bool begin(const std::string &root);
    // Processes up to `budget` directory entries. True once finished
    // (complete or capped); the counters are final from then on.
    bool step(unsigned budget);
    void abort();

    uint64_t files() const { return files_; }
    uint64_t bytes() const { return bytes_; }
    // True when the walk hit a cap; files()/bytes() are then a lower
    // bound and must not be reported as the folder's size.
    bool capped() const { return capped_; }

private:
    struct Frame {
        int fd = -1;
        bool listed = false;
        std::vector<std::string> pending;
    };
    bool fill(Frame &top);
    void popFrame();

    std::vector<Frame> stack_;
    std::vector<char> buf_;
    std::size_t bufPos_ = 0;
    std::size_t bufLen_ = 0;
    uint64_t rootDev_ = 0;
    uint64_t files_ = 0;
    uint64_t bytes_ = 0;
    int64_t activeMs_ = 0;
    bool capped_ = false;
    bool done_ = true;
};

// ---------------------------------------------------------------------------
// File preview: text head or binary verdict.

struct TextHead {
    bool text = false;
    std::string body; // valid UTF-8, at most the cap
};

inline constexpr std::size_t kTextHeadBytes = 24576;

// The `file --mime` + isTextMime decision, natively: known binary
// signatures and NUL bytes are binary; UTF-8 (truncation at the cap
// tolerated) and UTF-16 with a BOM are text; otherwise Latin-1 text
// when every byte is printable in ISO-8859-1. Control bytes other than
// TAB/LF/CR/FF/VT/BS/ESC above 1% of the head mean binary. Only
// regular files are opened (O_NONBLOCK, so a FIFO cannot hang it).
TextHead textHead(const std::string &path, std::size_t cap = kTextHeadBytes);
// The classifier over an in-memory head, for tests.
TextHead classifyText(const unsigned char *data, std::size_t len, bool truncated, std::size_t cap = kTextHeadBytes);

// ---------------------------------------------------------------------------
// Git.

struct GitRepo {
    std::string gitDir;    // per-worktree git dir
    std::string commonDir; // shared dir (config, packed-refs, refs)
};

// Repository discovery from a directory upward without crossing a
// filesystem boundary (git's own default), honouring `.git` files
// (worktrees, submodules) and `commondir`. No fork.
std::optional<GitRepo> discoverGit(const std::string &dir);

// A cheap change validator over the files a status/log answer depends
// on: HEAD, index, packed-refs, logs/HEAD, FETCH_HEAD and config
// (ino, size, mtime). Equal fingerprints mean the cached verdict still
// stands except for unstaged worktree edits, which callers age out.
uint64_t gitFingerprint(const GitRepo &repo);

// `[remote "origin"] url` from the repository config, unquoted.
std::string gitOriginUrl(const GitRepo &repo);
// host/path reduction of a remote URL (scp syntax, scheme URLs, rest).
std::string cleanGitRemote(const std::string &url);

struct GitInfo {
    std::string branch;
    std::string upstream;
    int64_t ahead = 0;
    int64_t behind = 0;
    bool gone = false;
    bool detached = false;
    int64_t staged = 0;
    int64_t unstaged = 0;
    std::string oid; // full HEAD commit id, empty before the first commit
    std::string chash;
    std::string csubject;
    std::string cauthor;
    std::string cemail;
    std::string ctime;
    std::string remote;
};

std::string gitInfoJson(const GitInfo &info);

// ---------------------------------------------------------------------------
// Media.

// The shell's MUSIC_EXTS + VIDEO_EXTS: these previews go to
// `vb::mediainfo`, every other file to the text head.
bool isMediaPath(const std::string &path);
// Plain media-info dump into the card payload the shell renders, or
// empty when the dump carries no media facts (no General Duration).
// Only the keys the card reads are emitted.
std::string parseMediaInfoJson(std::string_view dump);

} // namespace cb::probe
