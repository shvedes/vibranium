#include "exportservice.h"

#include "imageworker.h"
#include "localworker.h"

#include <vb/image/image.h>

#include <QCryptographicHash>
#include <QDir>
#include <QJsonArray>
#include <QFile>
#include <QFileInfo>
#include <QJsonDocument>
#include <QProcessEnvironment>
#include <QUuid>

#include <cerrno>
#include <cstring>
#include <sys/stat.h>
#include <unistd.h>

namespace {

bool copyFileCancellable(const QString &from, const QString &to, const JobPtr &job)
{
    QFile in(from);
    if (!in.open(QIODevice::ReadOnly))
        return false;
    QFile out(to);
    if (!out.open(QIODevice::WriteOnly | QIODevice::Truncate))
        return false;
    char buffer[256 * 1024];
    while (!job->cancelled()) {
        const qint64 n = in.read(buffer, sizeof(buffer));
        if (n < 0)
            return false;
        if (n == 0)
            break;
        if (out.write(buffer, n) != n)
            return false;
    }
    out.close();
    if (job->cancelled())
        return false;
    out.setPermissions(QFileDevice::ReadOwner | QFileDevice::WriteOwner);
    return true;
}

QByteArray formatForSuffix(const QString &destPath)
{
    const QString suffix = QFileInfo(destPath).completeSuffix().toLower();
    if (suffix == QLatin1String("png")) return "PNG";
    if (suffix == QLatin1String("jpg") || suffix == QLatin1String("jpeg")) return "JPG";
    if (suffix == QLatin1String("bmp")) return "BMP";
    if (suffix == QLatin1String("webp")) return "WEBP";
    if (suffix == QLatin1String("gif")) return "GIF";
    if (suffix == QLatin1String("tif") || suffix == QLatin1String("tiff")) return "TIFF";
    if (suffix == QLatin1String("ppm") || suffix == QLatin1String("pgm")
        || suffix == QLatin1String("pbm")) return "PPM";
    if (suffix == QLatin1String("exr")) return "EXR";
    return {};
}

bool blurFollowsInk(const QJsonArray &strokes)
{
    bool hasInk = false;
    for (const QJsonValue &value : strokes) {
        const QString tool = value.toObject().value(QStringLiteral("tool")).toString();
        if (tool != QLatin1String("blur"))
            hasInk = true;
        else if (hasInk)
            return true;
    }
    return false;
}

// Bounding box of a stroke segment in doc coords, padded by the widest
// stroke (text bounds estimated from the same metrics the preview uses:
// 0.6*fontSize per char, 1.2 leading).
QRect segmentBBox(const QJsonArray &strokes, double docW, double docH)
{
    double minX = docW, minY = docH, maxX = 0, maxY = 0;
    double pad = 4;
    bool any = false;
    for (const QJsonValue &value : strokes) {
        const QJsonObject stroke = value.toObject();
        const QString tool = stroke.value(QStringLiteral("tool")).toString();
        const double width = stroke.value(QStringLiteral("width")).toDouble(3);
        pad = std::max(pad, width / 2 + 2);
        const QJsonArray points = stroke.value(QStringLiteral("points")).toArray();
        for (const QJsonValue &pt : points) {
            const QJsonArray pair = pt.toArray();
            if (pair.size() != 2)
                continue;
            any = true;
            minX = std::min(minX, pair.at(0).toDouble());
            maxX = std::max(maxX, pair.at(0).toDouble());
            minY = std::min(minY, pair.at(1).toDouble());
            maxY = std::max(maxY, pair.at(1).toDouble());
        }
        if (tool == QLatin1String("text") && !points.isEmpty()) {
            const double fs = stroke.value(QStringLiteral("fontSize")).toDouble(24);
            const QString text = stroke.value(QStringLiteral("text")).toString();
            const QStringList lines = text.split(QLatin1Char('\n'));
            double widest = 0;
            for (const QString &line : lines)
                widest = std::max(widest, line.length() * fs * 0.6);
            maxX = std::max(maxX, points.first().toArray().at(0).toDouble() + widest);
            maxY = std::max(maxY, points.first().toArray().at(1).toDouble()
                                    + lines.size() * fs * 1.2);
            pad = std::max(pad, fs * 0.3);
        }
    }
    if (!any)
        return {};
    const int x = qBound(0, int(std::floor(minX - pad)), int(docW) - 1);
    const int y = qBound(0, int(std::floor(minY - pad)), int(docH) - 1);
    const int x1 = qBound(x + 1, int(std::ceil(maxX + pad)), int(docW));
    const int y1 = qBound(y + 1, int(std::ceil(maxY + pad)), int(docH));
    return {x, y, x1 - x, y1 - y};
}

QJsonArray rectArray(const QRect &rect)
{
    return QJsonArray{rect.x(), rect.y(), rect.width(), rect.height()};
}

} // namespace

ExportLane::ExportLane(QObject *parent)
    : Lane(parent)
{
}

vb::ipc::Reply ExportLane::execute(const JobPtr &job)
{
    QJsonObject doc = job->request.value(QStringLiteral("doc")).toObject();
    const QString destPath = job->request.value(QStringLiteral("destPath")).toString();
    const bool overwrite = job->request.value(QStringLiteral("overwrite")).toBool();
    const QString sourcePath = doc.value(QStringLiteral("sourcePath")).toString();
    if (sourcePath.isEmpty() || !sourcePath.startsWith(QLatin1Char('/'))
        || destPath.isEmpty() || !destPath.startsWith(QLatin1Char('/')))
        return vb::ipc::Reply::fail(QStringLiteral("invalid-argument"),
                                     QStringLiteral("Source and destination paths are required."));
    if (job->cancelled())
        return vb::ipc::Reply::fail(QStringLiteral("cancelled"),
                                     QStringLiteral("The export was cancelled."));

    const QByteArray format = formatForSuffix(destPath);
    if (format.isEmpty()
        || !vb::image::supportedSaveFormats().contains(QString::fromLatin1(format))) {
        return vb::ipc::Reply::fail(
            QStringLiteral("unsupported-format"),
            QStringLiteral("The destination format is not supported for export. "
                           "Supported: PNG, JPG, WEBP, TIFF, GIF, EXR where available."));
    }

    const QString destDir = QFileInfo(destPath).absolutePath();
    if (!QDir(destDir).exists())
        return vb::ipc::Reply::fail(QStringLiteral("invalid-destination"),
                                     QStringLiteral("The destination folder does not exist."));
    const QFileInfo sourceInfo(sourcePath);
    if (!sourceInfo.isFile())
        return vb::ipc::Reply::fail(QStringLiteral("unavailable"),
                                     QStringLiteral("The source image is unavailable."));

    const QString staging = destDir + QStringLiteral("/.vb-media-export-")
        + QUuid::createUuid().toString(QUuid::WithoutBraces);
    if (!QDir().mkpath(staging))
        return vb::ipc::Reply::fail(QStringLiteral("failed"),
                                     QStringLiteral("Could not create the export staging folder."));
    const auto cleanup = [&staging] { QDir(staging).removeRecursively(); };
    const auto fail = [&cleanup](const QString &code, const QString &message) {
        cleanup();
        return vb::ipc::Reply::fail(code, message);
    };

    const double docW = doc.value(QStringLiteral("docW")).toDouble();
    const double docH = doc.value(QStringLiteral("docH")).toDouble();
    const QJsonArray strokes = doc.value(QStringLiteral("strokes")).toArray();
    const bool ordered = blurFollowsInk(strokes);

    // Stage the blur plate (small, bounded by the 2048 plate).
    QString stagedPlate;
    const QString platePath = doc.value(QStringLiteral("platePath")).toString();
    bool hasBlurStroke = false;
    for (const QJsonValue &value : strokes)
        if (value.toObject().value(QStringLiteral("tool")).toString() == QLatin1String("blur"))
            hasBlurStroke = true;
    if (!platePath.isEmpty() && hasBlurStroke && !ordered) {
        stagedPlate = staging + QStringLiteral("/plate");
        if (!copyFileCancellable(platePath, stagedPlate, job))
            return fail(QStringLiteral("cancelled"),
                        QStringLiteral("The export was cancelled."));
    } else if (hasBlurStroke && !ordered && platePath.isEmpty()) {
        return fail(QStringLiteral("plate-unavailable"),
                    QStringLiteral("The blur layer is unavailable."));
    }

    // Build the op sequence. Ink segments are rasterized by the worker
    // into doc-space bounding-box layers (sparse annotations never
    // materialize a full-resolution plate); blur ops run in export
    // space inside the compose worker.
    QJsonArray ops;
    QJsonArray segment;
    int layerIndex = 0;
    const auto flushSegment = [&]() -> bool {
        if (segment.isEmpty())
            return true;
        const QRect bbox = segmentBBox(segment, docW, docH);
        if (bbox.isEmpty())
            return true;
        const QString layerPath = staging + QStringLiteral("/layer-%1.png").arg(layerIndex++);
        const QJsonObject annotate{
            {QStringLiteral("kind"), QStringLiteral("annotate")},
            {QStringLiteral("outPath"), layerPath},
            {QStringLiteral("bbox"), rectArray(bbox)},
            {QStringLiteral("fontFamily"), doc.value(QStringLiteral("fontFamily"))},
            {QStringLiteral("strokes"), segment}};
        const QByteArray message =
            QJsonDocument(annotate).toJson(QJsonDocument::Compact) + '\n';
        LocalWorkerResult result;
        if (!imageWorkerAvailable()) {
            result.status = LocalWorkerResult::Status::Unavailable;
        } else {
            result = LocalWorkerRunner::call(
                message.size(), 64 * 1024 * 1024,
                [message] { return imageWorkerHandle(message); },
                64 * 1024, 120000,
                [this, &job] { return job->cancelled(); });
        }
        using Status = LocalWorkerResult::Status;
        if (result.status == Status::Cancelled || job->cancelled())
            return false;
        if (result.status != Status::Ok || result.payload != QByteArrayLiteral("OK"))
            return false;
        ops.append(QJsonObject{{QStringLiteral("op"), QStringLiteral("layer")},
                               {QStringLiteral("file"), layerPath},
                               {QStringLiteral("rect"), rectArray(bbox)}});
        segment = QJsonArray{};
        return true;
    };

    if (ordered) {
        for (const QJsonValue &value : strokes) {
            const QJsonObject stroke = value.toObject();
            if (stroke.value(QStringLiteral("tool")).toString() == QLatin1String("blur")) {
                if (!flushSegment())
                    return fail(QStringLiteral("cancelled"),
                                QStringLiteral("The export was cancelled."));
                const QJsonArray points = stroke.value(QStringLiteral("points")).toArray();
                if (points.size() >= 2) {
                    const double x0 = points.first().toArray().at(0).toDouble();
                    const double y0 = points.first().toArray().at(1).toDouble();
                    const double x1 = points.last().toArray().at(0).toDouble();
                    const double y1 = points.last().toArray().at(1).toDouble();
                    ops.append(QJsonObject{
                        {QStringLiteral("op"), QStringLiteral("blur")},
                        {QStringLiteral("rect"),
                         QJsonArray{qMin(x0, x1), qMin(y0, y1), qAbs(x1 - x0), qAbs(y1 - y0)}}});
                }
            } else {
                segment.append(stroke);
            }
        }
        if (!flushSegment())
            return fail(QStringLiteral("cancelled"),
                        QStringLiteral("The export was cancelled."));
    } else {
        for (const QJsonValue &value : strokes) {
            const QJsonObject stroke = value.toObject();
            if (stroke.value(QStringLiteral("tool")).toString() == QLatin1String("blur")) {
                const QJsonArray points = stroke.value(QStringLiteral("points")).toArray();
                if (points.size() >= 2) {
                    const double x0 = points.first().toArray().at(0).toDouble();
                    const double y0 = points.first().toArray().at(1).toDouble();
                    const double x1 = points.last().toArray().at(0).toDouble();
                    const double y1 = points.last().toArray().at(1).toDouble();
                    ops.append(QJsonObject{
                        {QStringLiteral("op"), QStringLiteral("plate")},
                        {QStringLiteral("rect"),
                         QJsonArray{qMin(x0, x1), qMin(y0, y1), qAbs(x1 - x0), qAbs(y1 - y0)}}});
                }
            } else {
                segment.append(stroke);
            }
        }
        if (!flushSegment())
            return fail(QStringLiteral("cancelled"),
                        QStringLiteral("The export was cancelled."));
        if (hasBlurStroke && stagedPlate.isEmpty())
            return fail(QStringLiteral("plate-unavailable"),
                        QStringLiteral("The blur layer is unavailable."));
    }

    const QString outTemp = staging + QStringLiteral("/out");
    QJsonObject plan = doc;
    plan.remove(QStringLiteral("strokes"));
    plan.insert(QStringLiteral("kind"), QStringLiteral("compose"));
    plan.insert(QStringLiteral("platePath"), stagedPlate);
    plan.insert(QStringLiteral("outTemp"), outTemp);
    plan.insert(QStringLiteral("outFormat"), QString::fromLatin1(format));
    plan.insert(QStringLiteral("ops"), ops);
    const QByteArray message =
        QJsonDocument(plan).toJson(QJsonDocument::Compact) + '\n';
    LocalWorkerResult result;
    if (!imageWorkerAvailable()) {
        result.status = LocalWorkerResult::Status::Unavailable;
    } else {
        result = LocalWorkerRunner::call(
            message.size(), 64 * 1024 * 1024,
            [message] { return imageWorkerHandle(message); },
            64 * 1024, 300000,
            [this, &job] { return job->cancelled(); });
    }
    using Status = LocalWorkerResult::Status;
    if (result.status != Status::Ok || result.payload != QByteArrayLiteral("OK")) {
        if (result.status == Status::Cancelled || job->cancelled())
            return fail(QStringLiteral("cancelled"),
                        QStringLiteral("The export was cancelled."));
        const QString detail = QString::fromUtf8(result.payload);
        if (detail.contains(QStringLiteral("plate-unavailable")))
            return fail(QStringLiteral("plate-unavailable"),
                        QStringLiteral("The blur layer is unavailable."));
        if (detail.contains(QStringLiteral("source-unreadable")))
            return fail(QStringLiteral("unavailable"),
                        QStringLiteral("The source image could not be read."));
        if (detail.contains(QStringLiteral("unsupported-format")))
            return fail(QStringLiteral("unsupported-format"),
                        QStringLiteral("The destination format is not supported for export."));
        return fail(QStringLiteral("failed"), QStringLiteral("The export failed."));
    }

    bool published = false;
    int publishErrno = 0;
    if (overwrite) {
        published = ::rename(outTemp.toUtf8().constData(),
                             destPath.toUtf8().constData()) == 0;
        publishErrno = errno;
    } else {
        published = ::link(outTemp.toUtf8().constData(),
                           destPath.toUtf8().constData()) == 0;
        publishErrno = errno;
    }
    cleanup();
    if (!published) {
        if (!overwrite && publishErrno == EEXIST)
            return vb::ipc::Reply::fail(QStringLiteral("exists"),
                                         QStringLiteral("The destination already exists."));
        return vb::ipc::Reply::fail(QStringLiteral("failed"),
                                     QStringLiteral("Could not publish the exported image."));
    }
    return vb::ipc::Reply::ok({{QStringLiteral("path"), destPath}});
}
