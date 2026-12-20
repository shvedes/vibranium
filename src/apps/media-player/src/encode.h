#pragma once

#include "job.h"
#include "lane.h"

#include <QString>

#include <functional>

namespace vb::mp {

struct EncodeRequest {
    QString sourcePath;
    QString outputPath;
    qint64 startMs = 0;
    qint64 endMs = 0;
};

struct EncodeOutcome {
    bool ok = false;
    bool cancelled = false;
    QString error;
};

// Transcodes one range to H.264 + AAC MP4 with faststart, writing to
// outputPath (the dispatcher's temporary file beside the destination).
// Progress is a percentage from output timestamps.
EncodeOutcome encodeRange(const EncodeRequest &request, const CancelToken &cancel,
                          const std::function<void(double)> &progress = {});

} // namespace vb::mp

// Encode lane: one trim transcode at a time on its own thread. The
// dispatcher owns validation, the temporary file and no-clobber publish;
// this lane only produces the media file.
class EncodeLane : public Lane {
public:
    using Progress = std::function<void(const JobPtr &, double)>;

    explicit EncodeLane(Progress progress = {}, QObject *parent = nullptr);

protected:
    vb::ipc::Reply execute(const JobPtr &job) override;

private:
    Progress _progress;
};
