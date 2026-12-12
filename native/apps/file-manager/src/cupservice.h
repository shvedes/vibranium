#pragma once

#include "reply.h"

#include <QJsonArray>
#include <QJsonObject>
#include <QString>

#include <memory>

class CancelToken;

// Printing through the CUPS client library.
//
// The library is loaded at runtime from its versioned shared object, so a
// build with CUPS development files still starts on a system where the runtime
// library is absent. Every entry point reports the missing capability instead
// of failing the process.
//
// All methods except diagnostic() are confined to the dispatcher's Print lane:
// the instance connection, printer attributes and supported document formats
// are only touched there. Every request is bounded by a monotonic deadline and
// the job's cooperative cancellation flag. diagnostic() is a static, cache-free
// snapshot used by the Inventory lane's diagnostics reply.
class CupsService {
public:
    CupsService();
    ~CupsService();

    CupsService(const CupsService &) = delete;
    CupsService &operator=(const CupsService &) = delete;

    // True when this binary was built against the CUPS development files.
    // Runtime availability is reported per reply (`library`, `server`).
    static bool compiled();

    // Dependency rows for Settings > Diagnostics. Never blocks on a missing
    // library and distinguishes the library, the server and the default
    // printer.
    static QJsonArray diagnostic();

    // {"paths": [...]} -> discovery snapshot plus, when paths are present,
    // whether the default and every queue can accept those documents.
    Reply status(const QJsonObject &request, const CancelToken &cancel);

    // {"printer": name, "paths": [...], "stored": {...}} -> printer
    // capabilities, supported values, constraints and resolved initial values.
    Reply capabilities(const QJsonObject &request, const CancelToken &cancel);

    // {"printer": name, "paths": [...], "options": {...}, "title": ...}
    Reply submit(const QJsonObject &request, const CancelToken &cancel);

    // {"printer": name} -> pending, active and recently finished jobs.
    Reply jobs(const QJsonObject &request, const CancelToken &cancel);

    // {"printer": name, "job": id}
    Reply cancelJob(const QJsonObject &request, const CancelToken &cancel);

private:
    struct Impl;
    std::unique_ptr<Impl> _impl;
};
