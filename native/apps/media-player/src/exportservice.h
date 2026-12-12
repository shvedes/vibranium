#pragma once

#include "job.h"
#include "lane.h"

#include <QProcessEnvironment>
#include <QStringList>

#include <memory>
#include <vb/worker/supervisedchild.h>

// Export lane: stages one compose job at a time. The lane copies the
// (small) blur plate into the job's staging directory so the job owns
// its inputs for its whole lifetime, hands the staged document to the
// image-worker child, and publishes the worker's output atomically:
// link-without-clobber, or rename-over only when the frontend confirmed
// an overwrite (the confirmation prompt stays in QML).
class ExportLane : public Lane {
public:
    explicit ExportLane(QObject *parent = nullptr);

protected:
    vb::ipc::Reply execute(const JobPtr &job) override;

private:
    // Created lazily on the lane thread (first execute): QProcess/QTimer
    // children must live on the thread that uses them — constructing
    // them on the dispatcher's event thread then moving the lane made
    // every timer start warn and the idle-stop timer never fire.
    std::unique_ptr<vb::worker::SupervisedChild> _child;
    QStringList _childArgs;
    QProcessEnvironment _childEnv;
    vb::worker::SupervisedChild &child();
};
