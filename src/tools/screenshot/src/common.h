#pragma once

#include <QByteArray>
#include <QImage>
#include <QRect>
#include <QString>

#include <utility>

namespace vb {

enum class ExitCode : int {
    Success = 0,
    Cancelled = 1,
    Unsupported = 2,
    CaptureFailure = 3,
    DeliveryFailure = 4,
};

struct AppError {
    ExitCode code = ExitCode::Success;
    QString cls;
    QString detail;

    bool ok() const { return code == ExitCode::Success; }

    static AppError success() { return {}; }
    static AppError cancelled(QString detail = QString())
    {
        return {ExitCode::Cancelled, QStringLiteral("cancelled"), std::move(detail)};
    }
    static AppError make(ExitCode code, QString cls, QString detail)
    {
        return {code, std::move(cls), std::move(detail)};
    }
};

struct Rect {
    int x = 0;
    int y = 0;
    int w = 0;
    int h = 0;

    bool valid() const { return w > 0 && h > 0 && x >= 0 && y >= 0; }
    QRect toQRect() const { return QRect(x, y, w, h); }
};

bool parseRegion(const QString &text, Rect *out, QString *error);
qint64 monotonicMs();
QString oneLine(QString text);

// Applies a wl_output.transform value to a buffer captured in output-buffer
// orientation. Flipped transforms mirror around the vertical axis first, then
// rotate counter-clockwise as the Wayland protocol defines.
QImage applyOutputTransform(const QImage &image, int transform);

bool cropImage(const QImage &image, const QRect &rect, QImage *out, QString *error);
QByteArray encodePng(const QImage &image, QString *error);
QByteArray encodeImage(const QImage &image, const QString &format, QString *error);
bool writePrivateFile(const QString &path, const QByteArray &bytes, QString *error);
QString defaultScreenshotPath(const QString &format = QStringLiteral("png"));
void printErrorLine(const AppError &error);

} // namespace vb
