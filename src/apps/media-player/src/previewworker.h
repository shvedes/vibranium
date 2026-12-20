#pragma once

#include <QByteArray>

#include <memory>

// In-process preview decoder: one context per PreviewLane, reused across
// consecutive jobs for the same file (validated by the lane's fingerprint).
// Each instance is used by one pool task at a time; a lane discards the
// worker after an abandoned call so a lingering decode cannot race the next.
class PreviewWorker {
public:
    PreviewWorker();
    ~PreviewWorker();

    PreviewWorker(const PreviewWorker &) = delete;
    PreviewWorker &operator=(const PreviewWorker &) = delete;

    // Initializes FFmpeg once and probes the VAAPI device (software fallback
    // when none works). Call from the dispatcher thread before lanes run.
    static bool available();

    // Handles one JSON request line; returns JPEG bytes or an empty payload.
    QByteArray handle(const QByteArray &line);

private:
    struct Impl;
    std::unique_ptr<Impl> _impl;
};
