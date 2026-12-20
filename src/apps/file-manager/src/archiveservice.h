#pragma once

#include "cancel.h"
#include "reply.h"
#include "stagedoutput.h"

#include <QJsonObject>
#include <functional>
#include <memory>

namespace ArchiveService {
struct Counts {
    qint64 bytes = 0;
    qint64 files = 0;
    qint64 folders = 0;
};

enum class Phase { Preparing, Running };
using Progress = std::function<void(Phase, const QString &, qint64, qint64,
                                    const Counts &, const Counts &)>;

Reply capabilities();
QJsonObject diagnostic();
QJsonObject xzDiagnostic();
QJsonObject zipDiagnostic();
Reply access(const QJsonObject &request);
Reply compress(const QJsonObject &request, const CancelToken &cancel, const Progress &progress,
               const ObserveStagedOutput &observe);

// Confined to the archive lane. At most one extraction waits for a decision.
class ExtractionSession {
public:
    ExtractionSession();
    ~ExtractionSession();

    Reply extract(const QJsonObject &request, const CancelToken &cancel, const Progress &progress,
                  const ObserveStagedOutput &observe);
    Reply resolve(const QJsonObject &request, const CancelToken &cancel);
    Reply discard(const QJsonObject &request);

private:
    struct Staged;
    std::unique_ptr<Staged> pending;
};
}
