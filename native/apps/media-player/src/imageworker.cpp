// Image worker child process (--image-worker): two job families over one
// supervised pipe.
//  - annotate: QtGui rasterizes one stroke segment into a transparent
//    PNG layer (doc-space bounding box). Text/vector semantics stay
//    pixel-faithful to the QML preview because they are the same port.
//  - compose/info/thumb/preview/tile: libvips (vb::image) pipelines.
//    Composition never materializes a full-resolution annotation plate:
//    only segment bounding boxes are rasterized, then composited in
//    export space by the vips pipeline.
// Replies are tiny statuses or (thumb/preview/tile) encoded image bytes;
// full-resolution buffers never cross JSON IPC.

#include <vb/image/image.h>
#include <vb/worker/supervisedchild.h>

#include <QFile>
#include <QGuiApplication>
#include <QImage>
#include <QDir>
#include <QImageWriter>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QPainter>
#include <QPainterPath>
#include <QPen>
#include <QTemporaryFile>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <memory>
#include <unistd.h>

namespace {

struct Point {
    double x = 0, y = 0;
};

struct Stroke {
    QString tool;
    QString color;
    double width = 3;
    double fontSize = 24;
    QString text;
    QVector<Point> points;
};

QRectF normRect(const Stroke &stroke)
{
    if (stroke.points.size() < 2)
        return {};
    const double x0 = std::min(stroke.points.first().x, stroke.points.last().x);
    const double y0 = std::min(stroke.points.first().y, stroke.points.last().y);
    const double x1 = std::max(stroke.points.first().x, stroke.points.last().x);
    const double y1 = std::max(stroke.points.first().y, stroke.points.last().y);
    return {x0, y0, x1 - x0, y1 - y0};
}

std::pair<QPointF, QPointF> arrowHead(const Point &from, const Point &tip,
                                      double headLen)
{
    const double dx = tip.x - from.x;
    const double dy = tip.y - from.y;
    const double len = std::hypot(dx, dy);
    const double ang = std::atan2(dy, dx);
    const double spread = 25.0 * M_PI / 180.0;
    if (len <= 0)
        return std::pair<QPointF, QPointF>{QPointF(tip.x, tip.y), QPointF(tip.x, tip.y)};
    return std::pair<QPointF, QPointF>{
        QPointF(tip.x - len * std::cos(ang - spread), tip.y - len * std::sin(ang - spread)),
        QPointF(tip.x - len * std::cos(ang + spread), tip.y - len * std::sin(ang + spread))};
}

Point elbowMid(const Point &a, const Point &b)
{
    if (std::abs(b.x - a.x) >= std::abs(b.y - a.y))
        return {b.x, a.y};
    return {a.x, b.y};
}

void paintStroke(QPainter &painter, const Stroke &stroke, const QString &family)
{
    if (stroke.points.isEmpty() || stroke.tool == QLatin1String("blur"))
        return;
    const double width = stroke.width > 0 ? stroke.width : 3;
    QColor color(stroke.color);
    if (!color.isValid())
        color = QColor(Qt::red);
    QPen pen(color);
    pen.setWidthF(width);
    pen.setCapStyle(Qt::RoundCap);
    pen.setJoinStyle(Qt::RoundJoin);
    painter.setPen(pen);
    painter.setBrush(color);

    // Every tool paints from the same record: brush strokes are
    // polylines, line and arrow tools use only the endpoints,
    // shapes use the normalised rect, and text replays per line.
    // The arrow head follows the final leg (b - a, or b - elbowMid
    // for arrowCorner) and is drawn filled, with no pen outline.
    const QVector<Point> &pts = stroke.points;
    auto toPoint = [](const Point &pt) { return QPointF(pt.x, pt.y); };

    if (stroke.tool == QLatin1String("brush")) {
        QPainterPath path;
        path.moveTo(toPoint(pts.first()));
        for (qsizetype i = 1; i < pts.size(); ++i)
            path.lineTo(toPoint(pts[i]));
        if (pts.size() == 1)
            path.lineTo(toPoint(pts.first()) + QPointF(0.01, 0));
        painter.drawPath(path);
    } else if (stroke.tool == QLatin1String("line") || stroke.tool == QLatin1String("arrow")) {
        const Point a = pts.first();
        const Point b = pts.last();
        const double headLen = std::max(14.0, width * 5);
        if (stroke.tool == QLatin1String("arrow")) {
            const double dx = b.x - a.x, dy = b.y - a.y;
            const double len = std::hypot(dx, dy);
            const Point base = len > 0
                ? Point{b.x - dx / len * headLen * 0.85, b.y - dy / len * headLen * 0.85}
                : b;
            QPainterPath path;
            path.moveTo(toPoint(a));
            path.lineTo(toPoint(base));
            painter.drawPath(path);
            const auto head = arrowHead(a, b, headLen);
            QPainterPath headPath;
            headPath.moveTo(toPoint(b));
            headPath.lineTo(head.first);
            headPath.lineTo(head.second);
            headPath.closeSubpath();
            painter.setPen(Qt::NoPen);
            painter.drawPath(headPath);
            painter.setPen(pen);
        } else {
            QPainterPath path;
            path.moveTo(toPoint(a));
            path.lineTo(toPoint(b));
            painter.drawPath(path);
        }
    } else if (stroke.tool == QLatin1String("arrowCorner")) {
        // arrowCorner bends through elbowMid, so hx/hy follow the
        // second leg rather than the overall a-to-b vector.
        const Point a = pts.first();
        const Point b = pts.last();
        const Point m = elbowMid(a, b);
        const double headLen = std::max(14.0, width * 5);
        const double dx = b.x - m.x, dy = b.y - m.y;
        const double len = std::hypot(dx, dy);
        const double inv = len > 0 ? 1.0 : 0.0;
        const double hx = len > 0 ? dx / len : (b.x >= a.x ? 1.0 : -1.0);
        const double hy = len > 0 ? dy / len : 0.0;
        (void)inv;
        const Point tipBase{b.x - hx * headLen * 0.85, b.y - hy * headLen * 0.85};
        QPainterPath path;
        path.moveTo(toPoint(a));
        path.lineTo(toPoint(m));
        path.lineTo(toPoint(tipBase));
        painter.drawPath(path);
        const auto head = arrowHead(m, b, headLen);
        QPainterPath headPath;
        headPath.moveTo(toPoint(b));
        headPath.lineTo(head.first);
        headPath.lineTo(head.second);
        headPath.closeSubpath();
        painter.setPen(Qt::NoPen);
        painter.drawPath(headPath);
        painter.setPen(pen);
    } else if (stroke.tool == QLatin1String("rect")) {
        pen.setJoinStyle(Qt::MiterJoin);
        painter.setPen(pen);
        painter.setBrush(Qt::NoBrush);
        painter.drawRect(normRect(stroke));
    } else if (stroke.tool == QLatin1String("ellipse")) {
        painter.setBrush(Qt::NoBrush);
        painter.drawEllipse(normRect(stroke));
    } else if (stroke.tool == QLatin1String("text")) {
        const double fs = stroke.fontSize > 0 ? stroke.fontSize : 24;
        QFont font(family);
        font.setPixelSize(int(std::round(fs)));
        painter.setFont(font);
        painter.setPen(color);
        const QFontMetrics metrics(font);
        const QStringList lines = stroke.text.split(QLatin1Char('\n'));
        for (qsizetype i = 0; i < lines.size(); ++i) {
            const QPointF pos(pts.first().x,
                              pts.first().y + metrics.ascent() + i * fs * 1.2);
            painter.drawText(pos, lines[i]);
        }
    }
}

QVector<Stroke> parseStrokes(const QJsonArray &array)
{
    QVector<Stroke> strokes;
    for (const QJsonValue &value : array) {
        const QJsonObject obj = value.toObject();
        Stroke stroke;
        stroke.tool = obj.value(QStringLiteral("tool")).toString();
        stroke.color = obj.value(QStringLiteral("color")).toString();
        stroke.width = obj.value(QStringLiteral("width")).toDouble(3);
        stroke.fontSize = obj.value(QStringLiteral("fontSize")).toDouble(24);
        stroke.text = obj.value(QStringLiteral("text")).toString();
        for (const QJsonValue &pt : obj.value(QStringLiteral("points")).toArray()) {
            const QJsonArray pair = pt.toArray();
            if (pair.size() == 2)
                stroke.points.append({pair.at(0).toDouble(), pair.at(1).toDouble()});
        }
        strokes.append(stroke);
    }
    return strokes;
}

// --- annotation layer rasterization (QtGui's one remaining job) ---

bool renderAnnotate(const QJsonObject &request, QString *error)
{
    const QJsonArray bbox = request.value(QStringLiteral("bbox")).toArray();
    const QString outPath = request.value(QStringLiteral("outPath")).toString();
    if (bbox.size() != 4 || outPath.isEmpty()) {
        *error = QStringLiteral("bad-annotate-request");
        return false;
    }
    const int bx = bbox.at(0).toInt();
    const int by = bbox.at(1).toInt();
    const int bw = qMax(1, bbox.at(2).toInt());
    const int bh = qMax(1, bbox.at(3).toInt());
    QImage layer(bw, bh, QImage::Format_ARGB32);
    layer.fill(Qt::transparent);
    QPainter painter(&layer);
    painter.setRenderHint(QPainter::Antialiasing, true);
    painter.translate(-bx, -by);
    const QString family = request.value(QStringLiteral("fontFamily")).toString();
    for (const Stroke &stroke : parseStrokes(request.value(QStringLiteral("strokes")).toArray()))
        paintStroke(painter, stroke, family);
    painter.end();
    QImageWriter writer(outPath);
    writer.setFormat("PNG");
    if (!writer.write(layer)) {
        *error = QStringLiteral("encode-failed:%1").arg(writer.errorString());
        return false;
    }
    return true;
}

// --- libvips composition ---

QRect mapDocRectToExport(const QRectF &docRect, double docW, double docH,
                         int exportW, int exportH, int rotation)
{
    auto mapPoint = [&](QPointF p) {
        const double dx = p.x() - docW / 2.0;
        const double dy = p.y() - docH / 2.0;
        QPointF r;
        switch (((rotation % 360) + 360) % 360) {
        case 90: r = {-dy, dx}; break;
        case 180: r = {-dx, -dy}; break;
        case 270: r = {dy, -dx}; break;
        default: r = {dx, dy}; break;
        }
        return QPointF(r.x() + exportW / 2.0, r.y() + exportH / 2.0);
    };
    const QPointF corners[4] = {
        mapPoint(docRect.topLeft()), mapPoint({docRect.right(), docRect.top()}),
        mapPoint(docRect.bottomLeft()), mapPoint(docRect.bottomRight())};
    double minX = corners[0].x(), maxX = corners[0].x();
    double minY = corners[0].y(), maxY = corners[0].y();
    for (const QPointF &c : corners) {
        minX = std::min(minX, c.x()); maxX = std::max(maxX, c.x());
        minY = std::min(minY, c.y()); maxY = std::max(maxY, c.y());
    }
    return QRect(int(std::floor(minX)), int(std::floor(minY)),
                 int(std::ceil(maxX) - std::floor(minX)),
                 int(std::ceil(maxY) - std::floor(minY)));
}

bool compositeRegion(vb::image::Image &base, const vb::image::Image &overlayIn,
                     const QRect &exportRect, QString *error)
{
    vb::image::Image region;
    if (!vb::image::extractArea(base, exportRect.x(), exportRect.y(),
                                 exportRect.width(), exportRect.height(), &region, error))
        return false;
    vb::image::Image overlayStorage;
    const vb::image::Image *overlay = &overlayIn;
    if (overlayIn.bands() != region.bands()) {
        if (overlayIn.bands() < region.bands()) {
            if (!vb::image::addAlpha(overlayIn, &overlayStorage, error))
                return false;
        } else {
            if (!vb::image::extractBands(overlayIn, 0, region.bands(), &overlayStorage, error))
                return false;
        }
        overlay = &overlayStorage;
    }
    vb::image::Image composited;
    if (!vb::image::compositeOver(region, *overlay, &composited, error))
        return false;
    vb::image::Image out;
    if (!vb::image::insertRegion(base, composited, exportRect.x(), exportRect.y(),
                                  &out, error))
        return false;
    // The inserted result must support the next region's random access.
    vb::image::Image cached;
    if (!vb::image::tilecache(out, &cached, error))
        return false;
    base = std::move(cached);
    return true;
}

bool composePlan(const QJsonObject &doc, QString *error)
{
    using namespace vb::image;
    const QString sourcePath = doc.value(QStringLiteral("sourcePath")).toString();
    const int exportW = doc.value(QStringLiteral("exportW")).toInt();
    const int exportH = doc.value(QStringLiteral("exportH")).toInt();
    const double docW = doc.value(QStringLiteral("docW")).toDouble();
    const double docH = doc.value(QStringLiteral("docH")).toDouble();
    const int cropX = int(std::round(doc.value(QStringLiteral("cropX")).toDouble()));
    const int cropY = int(std::round(doc.value(QStringLiteral("cropY")).toDouble()));
    const int srcW = doc.value(QStringLiteral("srcW")).toInt();
    const int srcH = doc.value(QStringLiteral("srcH")).toInt();
    const int rotation = doc.value(QStringLiteral("rotation")).toInt();
    const int turns = (((rotation / 90) % 4) + 4) % 4;
    const QJsonObject grade = doc.value(QStringLiteral("grade")).toObject();

    if (exportW <= 0 || exportH <= 0 || docW <= 0 || docH <= 0 || srcW <= 0 || srcH <= 0) {
        *error = QStringLiteral("bad-document");
        return false;
    }

    Image base;
    // Multi-op pipelines insert regions at arbitrary heights; the tile
    // cache below usually absorbs that, but a RANDOM-access source is
    // the fallback that keeps sequential loaders from being rewound.
    const bool multiOp = doc.value(QStringLiteral("ops")).toArray().size() > 1;
    if (!load(sourcePath, rotation % 180 != 0 || multiOp, &base, error)) {
        *error = QStringLiteral("source-unreadable:%1").arg(*error);
        return false;
    }
    Image cropped;
    const int cw = qMin(int(docW), srcW - cropX);
    const int ch = qMin(int(docH), srcH - cropY);
    if (cw <= 0 || ch <= 0 || cropX < 0 || cropY < 0) {
        *error = QStringLiteral("bad-crop");
        return false;
    }
    if (!extractArea(base, cropX, cropY, cw, ch, &cropped, error))
        return false;
    base = std::move(cropped);
    if (turns != 0) {
        Image rotated;
        if (!rotate90(base, turns, &rotated, error))
            return false;
        base = std::move(rotated);
    }
    {
        // Region inserts/composites below need random access; the tile
        // cache gives it over a sequential source without rewinding.
        Image cached;
        if (!tilecache(base, &cached, error))
            return false;
        base = std::move(cached);
    }

    // Annotation layers carry alpha; give the base an alpha band when a
    // layer op will composite over it (insert requires matching bands).
    // Stripped again before JPEG encoding below.
    bool needsAlpha = false;
    for (const QJsonValue &opValue : doc.value(QStringLiteral("ops")).toArray())
        if (opValue.toObject().value(QStringLiteral("op")) == QLatin1String("layer"))
            needsAlpha = true;
    if (needsAlpha && base.bands() == 3) {
        Image withAlpha;
        if (!vb::image::addAlpha(base, &withAlpha, error))
            return false;
        base = std::move(withAlpha);
    }

    const QString platePath = doc.value(QStringLiteral("platePath")).toString();
    Image plate;
    bool havePlate = false;
    double plateK = 1.0;
    if (!platePath.isEmpty()) {
        if (!load(platePath, turns % 2 != 0, &plate, error)) {
            *error = QStringLiteral("plate-unavailable:%1").arg(*error);
            return false;
        }
        havePlate = true;
        plateK = plate.width() / double(srcW);
    }

    const int radiusDoc = qMax(2, int(std::round(
        32.0 * std::max(1.0, std::max(docW, docH) / 2048.0))));

    for (const QJsonValue &opValue : doc.value(QStringLiteral("ops")).toArray()) {
        const QJsonObject op = opValue.toObject();
        const QString kind = op.value(QStringLiteral("op")).toString();
        const QJsonArray rectArr = op.value(QStringLiteral("rect")).toArray();
        if (rectArr.size() != 4)
            continue;
        const QRectF docRect(rectArr.at(0).toDouble(), rectArr.at(1).toDouble(),
                             qMax(1.0, rectArr.at(2).toDouble()),
                             qMax(1.0, rectArr.at(3).toDouble()));
        const QRect exportRect = mapDocRectToExport(docRect, docW, docH,
                                                    exportW, exportH, rotation);
        if (exportRect.width() <= 0 || exportRect.height() <= 0)
            continue;
        const QRect clipped = exportRect.intersected(QRect(0, 0, exportW, exportH));
        if (clipped.isEmpty())
            continue;

        if (kind == QLatin1String("layer")) {
            Image layer;
            // A quarter-turn transpose of the layer needs random access
            // on the (small, bbox-sized) layer file.
            if (!load(op.value(QStringLiteral("file")).toString(), turns % 2 != 0,
                      &layer, error))
                return false;
            if (turns % 2 != 0) {
                Image rotated;
                if (!rotate90(layer, turns, &rotated, error))
                    return false;
                layer = std::move(rotated);
            }
            if (layer.width() != exportRect.width() || layer.height() != exportRect.height()) {
                Image resized;
                if (!resizeTo(layer, exportRect.width(), exportRect.height(), &resized, error))
                    return false;
                layer = std::move(resized);
            }
            if (!compositeRegion(base, layer, clipped, error))
                return false;
        } else if (kind == QLatin1String("plate")) {
            if (!havePlate) {
                *error = QStringLiteral("plate-unavailable");
                return false;
            }
            const int px = int(std::round((docRect.x() + cropX) * plateK));
            const int py = int(std::round((docRect.y() + cropY) * plateK));
            const int pw = qMax(1, int(std::round(docRect.width() * plateK)));
            const int ph = qMax(1, int(std::round(docRect.height() * plateK)));
            Image region;
            if (!extractArea(plate, qBound(0, px, plate.width() - 1),
                             qBound(0, py, plate.height() - 1),
                             qMin(pw, plate.width() - qBound(0, px, plate.width() - 1)),
                             qMin(ph, plate.height() - qBound(0, py, plate.height() - 1)),
                             &region, error))
                return false;
            Image resized;
            if (!resizeTo(region, int(docRect.width()), int(docRect.height()), &resized, error))
                return false;
            region = std::move(resized);
            if (turns % 2 != 0) {
                Image rotated;
                if (!rotate90(region, turns, &rotated, error))
                    return false;
                region = std::move(rotated);
            }
            if (!compositeRegion(base, region, clipped, error))
                return false;
        } else if (kind == QLatin1String("blur")) {
            const QRect readRect(
                qMax(0, clipped.x() - radiusDoc), qMax(0, clipped.y() - radiusDoc),
                qMin(exportW, clipped.right() + 1 + radiusDoc) - qMax(0, clipped.x() - radiusDoc),
                qMin(exportH, clipped.bottom() + 1 + radiusDoc) - qMax(0, clipped.y() - radiusDoc));
            Image region;
            if (!extractArea(base, readRect.x(), readRect.y(), readRect.width(),
                             readRect.height(), &region, error))
                return false;
            const double scale = std::min(1.0, 96.0 / std::max(readRect.width(), readRect.height()));
            if (scale < 1.0) {
                Image small;
                if (!resizeTo(region, qMax(1, int(std::round(readRect.width() * scale))),
                              qMax(1, int(std::round(readRect.height() * scale))), &small, error))
                    return false;
                region = std::move(small);
            }
            Image blurred;
            const double sigma = qMax(0.6, radiusDoc * scale * 0.75);
            if (!gaussBlur(region, sigma, &blurred, error))
                return false;
            if (scale < 1.0) {
                Image back;
                if (!resizeTo(blurred, readRect.width(), readRect.height(), &back, error))
                    return false;
                blurred = std::move(back);
            }
            Image center;
            if (!extractArea(blurred, clipped.x() - readRect.x(), clipped.y() - readRect.y(),
                             clipped.width(), clipped.height(), &center, error))
                return false;
            if (!compositeRegion(base, center, clipped, error))
                return false;
        }
    }

    Image graded;
    if (!applyGrade(base,
                    grade.value(QStringLiteral("brightness")).toDouble(),
                    grade.value(QStringLiteral("contrast")).toDouble(),
                    grade.value(QStringLiteral("saturation")).toDouble(),
                    &graded, error))
        return false;
    const QString outTemp = doc.value(QStringLiteral("outTemp")).toString();
    const QString outFormat = doc.value(QStringLiteral("outFormat")).toString();
    if ((outFormat == QLatin1String("JPG") || outFormat == QLatin1String("JPEG"))
        && graded.bands() > 3) {
        Image rgb;
        if (!vb::image::extractBands(graded, 0, 3, &rgb, error))
            return false;
        graded = std::move(rgb);
    }
    return save(graded, outTemp, outFormat,
                doc.value(QStringLiteral("quality")).toInt(92), error);
}

// Owner-private runtime dir (the same resolution as the control
// socket): staging files created there by QTemporaryFile are O_EXCL
// with a random name and 0600, never a predictable /tmp name.
QString runtimeDir()
{
    QString runtime = qEnvironmentVariable("VIBRANIUM_RUNTIME");
    if (runtime.isEmpty()) {
        const QString base = qEnvironmentVariable("XDG_RUNTIME_DIR");
        runtime = base.isEmpty() ? QDir::tempPath()
                                 : base + QStringLiteral("/vibranium");
    }
    QDir().mkpath(runtime);
    return runtime;
}

QByteArray readFileBytes(const QString &path)
{
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly))
        return {};
    return file.readAll();
}

} // namespace

int runImageWorker(int argc, char **argv)
{
    const bool probe = argc > 2 && std::strcmp(argv[2], "--probe") == 0;
    QGuiApplication app(argc, argv);
    // QtGui maps platform/theme stacks eagerly; claim the ceiling after
    // construction (also covers the vips pipeline's own allocations).
    if (!vb::worker::prepareWorkerProcess(4096ull * 1024 * 1024, 10))
        return 1;

    return vb::worker::serveRequests(
        [](const QByteArray &line) -> QByteArray {
            const QJsonObject request = QJsonDocument::fromJson(line).object();
            const QString kind = request.value(QStringLiteral("kind")).toString();
            QString error;
            if (kind == QLatin1String("annotate")) {
                return renderAnnotate(request, &error)
                    ? QByteArrayLiteral("OK")
                    : QByteArrayLiteral("ERR:") + error.toUtf8();
            }
            if (kind == QLatin1String("compose")) {
                return composePlan(request, &error)
                    ? QByteArrayLiteral("OK")
                    : QByteArrayLiteral("ERR:") + error.toUtf8();
            }
            if (kind == QLatin1String("info")) {
                vb::image::Info info;
                if (!vb::image::probe(request.value(QStringLiteral("path")).toString(),
                                       &info, &error))
                    return QByteArrayLiteral("ERR:") + error.toUtf8();
                const QJsonObject document{
                    {QStringLiteral("width"), info.width},
                    {QStringLiteral("height"), info.height},
                    {QStringLiteral("bands"), info.bands},
                    {QStringLiteral("pages"), info.pages},
                    {QStringLiteral("format"), info.format},
                    {QStringLiteral("interpretation"), info.interpretation},
                    {QStringLiteral("hasAlpha"), info.hasAlpha},
                    {QStringLiteral("needsStretch"), info.needsHistogramStretch},
                    {QStringLiteral("displayLo"), info.displayLo},
                    {QStringLiteral("displayHi"), info.displayHi}};
                return QJsonDocument(document).toJson(QJsonDocument::Compact);
            }
            if (kind == QLatin1String("thumb") || kind == QLatin1String("preview")
                || kind == QLatin1String("tile")) {
                const QString path = request.value(QStringLiteral("path")).toString();
                // QTemporaryFile: an O_EXCL-created, randomly named file
                // in the runtime dir per job, so concurrent imagery
                // lanes (preview/thumb/two tile workers) never share a
                // temp path. Its destructor removes the file.
                QTemporaryFile tmp(QDir(runtimeDir()).filePath(
                    QStringLiteral("vb-img-XXXXXX.tmp")));
                if (!tmp.open()) {
                    error = QStringLiteral("temp-unavailable:%1")
                                .arg(tmp.errorString());
                    return QByteArrayLiteral("ERR:") + error.toUtf8();
                }
                const QString tmpPath = tmp.fileName();
                bool ok = false;
                // The lane's single probe rides along in every request;
                // the worker must not re-probe per job (on huge
                // stretch sources the band sample costs seconds).
                vb::image::Info known;
                known.needsHistogramStretch = request.value(QStringLiteral("needsStretch")).toBool();
                known.displayLo = request.value(QStringLiteral("displayLo")).toDouble();
                known.displayHi = request.value(QStringLiteral("displayHi")).toDouble();
                known.width = request.value(QStringLiteral("width")).toInt();
                known.height = request.value(QStringLiteral("height")).toInt();
                if (kind == QLatin1String("thumb")) {
                    ok = vb::image::thumbnail(path, request.value(QStringLiteral("edge")).toInt(256),
                                              tmpPath, 90, &error, &known);
                } else if (kind == QLatin1String("preview")) {
                    ok = vb::image::preview(path, known,
                                            request.value(QStringLiteral("boxW")).toInt(1280),
                                            request.value(QStringLiteral("boxH")).toInt(1280),
                                            tmpPath, &error);
                } else {
                    vb::image::TileRequest tile;
                    tile.scale = request.value(QStringLiteral("scale")).toDouble(1.0);
                    tile.x = request.value(QStringLiteral("x")).toInt();
                    tile.y = request.value(QStringLiteral("y")).toInt();
                    tile.w = request.value(QStringLiteral("w")).toInt();
                    tile.h = request.value(QStringLiteral("h")).toInt();
                    // tilePng needs source dims for clamping; the lane
                    // probe supplies them, with a worker probe only as
                    // a fallback for a dims-less request.
                    vb::image::Info full = known;
                    if (full.width <= 0 || full.height <= 0) {
                        if (!vb::image::probe(path, &full, &error))
                            full = known;
                        else {
                            full.needsHistogramStretch = known.needsHistogramStretch;
                            full.displayLo = known.displayLo;
                            full.displayHi = known.displayHi;
                        }
                    }
                    ok = vb::image::tilePng(path, full, tile, tmpPath, &error);
                }
                if (!ok)
                    return QByteArrayLiteral("ERR:") + error.toUtf8();
                return readFileBytes(tmpPath);
            }
            return QByteArrayLiteral("ERR:unknown-kind");
        },
        vb::image::available(), probe, 32 * 1024 * 1024);
}
