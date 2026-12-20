#pragma once

// Probe worker: the one thread that runs blocking probes (probe.h) off
// the poll loop, so a slow disk, a hung network mount, a 20 000-file
// folder or a git status in a large repository never delays capture,
// replay or the shell's socket.
//
// Scheduling:
//  - Two classes. Interactive jobs (the row the panel has settled on)
//    occupy a single latest-wins slot: posting one cancels a running
//    interactive probe at its next checkpoint and supersedes a queued
//    one. Background jobs (new captures, startup revalidation) wait in a
//    FIFO deduped by row id.
//  - Interactive preempts background. Folder walks are resumable
//    (probe::TreeWalk), so a background walk yields between 512-entry
//    slices and continues where it stopped; background git and media
//    probes stop at their next checkpoint and are retried after the
//    interactive job.
//  - Background work runs SCHED_IDLE and the thread drops to the idle
//    I/O class.
//  - The thread starts on the first job and exits after 30 s without
//    work: an idle service carries no extra thread.
//
// Results come back through a queue and an eventfd the poll loop
// watches. The worker never touches SQLite, Wayland or D-Bus.

#include "probe.h"

#include <cstdint>
#include <memory>
#include <string>
#include <vector>

namespace cb {

struct ProbeJob {
    uint32_t id = 0;
    bool interactive = false;
    uint64_t client = 0; // requester token, echoed back (preview routing)
    std::vector<std::string> paths;

    // Row anatomy: stat every path, walk folders (when `walk`), sniff
    // the dimensions of a single image path (when `image`).
    bool anatomy = false;
    bool walk = false;
    bool image = false;

    // Git card for a single folder path. `gitPrev` is the last verdict
    // the caller holds; with an equal fingerprint and no `gitForce` the
    // worker answers unchanged without reopening the repository, and an
    // unchanged HEAD commit skips the revwalk.
    bool git = false;
    bool gitForce = false;
    bool gitHavePrev = false;
    uint64_t gitFingerprint = 0;
    probe::GitInfo gitPrev;

    // File preview (text head, binary verdict or media card) for a single
    // file path. `previewTag` is the validator of the payload the
    // requester already holds: an equal tag answers `same`.
    bool preview = false;
    uint64_t previewTag = 0;
};

struct Anatomy {
    std::size_t paths = 0;
    std::size_t missing = 0;
    std::size_t folders = 0;
    bool walked = false;  // folder contents were summed
    bool capped = false;  // a walk hit its cap: counts are not reportable
    uint64_t innerFiles = 0;
    uint64_t bytes = 0;   // regular files + walked folder contents
    bool hasMeta = false; // single path only
    int64_t created = 0;
    int64_t modified = 0;
    int64_t imageW = 0;
    int64_t imageH = 0;
};

struct ProbeResult {
    uint32_t id = 0;
    bool interactive = false;
    uint64_t client = 0;
    bool aborted = false; // superseded interactive job; drop it

    bool anatomyDone = false;
    Anatomy anatomy;

    bool gitDone = false;
    bool gitRepo = false;
    bool gitUnchanged = false;
    uint64_t gitFingerprint = 0;
    probe::GitInfo git;

    bool previewDone = false;
    bool previewSame = false;
    uint64_t previewTag = 0;
    std::string previewJson; // {"kind":...} payload
};

class ProbeWorker {
public:
    ProbeWorker();
    ~ProbeWorker();
    ProbeWorker(const ProbeWorker &) = delete;
    ProbeWorker &operator=(const ProbeWorker &) = delete;

    // Readable whenever results are waiting; poll it, then drain().
    int notifyFd() const;
    void post(ProbeJob job);
    std::vector<ProbeResult> drain();
    // Signals the thread and waits briefly for it; a thread stuck in a
    // hung syscall is left behind (its state is shared, not owned).
    void stop();

    struct State;

private:
    std::shared_ptr<State> state_;
};

} // namespace cb
