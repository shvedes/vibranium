#pragma once

#include "job.h"
#include "lane.h"


// Export lane: stages one compose job at a time. The lane copies the
// (small) blur plate into the job's staging directory so the job owns
// its inputs for its whole lifetime, runs the staged document through the
// in-process image worker, and publishes the output atomically:
// link-without-clobber, or rename-over only when the frontend confirmed
// an overwrite (the confirmation prompt stays in QML).
class ExportLane : public Lane {
public:
    explicit ExportLane(QObject *parent = nullptr);

protected:
    vb::ipc::Reply execute(const JobPtr &job) override;

};
