#include "common.h"

#include <QBuffer>
#include <QDateTime>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QImageWriter>
#include <QRegularExpression>
#include <QStandardPaths>
#include <QTransform>

#include <cerrno>
#include <chrono>
#include <climits>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <unistd.h>

namespace vb {

bool parseRegion(const QString &text, Rect *out, QString *error)
{
    static const QRegularExpression re(
        QStringLiteral("^([0-9]+)x([0-9]+)\\+([0-9]+)\\+([0-9]+)$"));
    const QRegularExpressionMatch match = re.match(text);
    if (!match.hasMatch()) {
        if (error)
            *error = QStringLiteral("region must have the form WxH+X+Y (for example 200x150+40+30)");
        return false;
    }
    bool okW = false, okH = false, okX = false, okY = false;
    const qlonglong w = match.captured(1).toLongLong(&okW);
    const qlonglong h = match.captured(2).toLongLong(&okH);
    const qlonglong x = match.captured(3).toLongLong(&okX);
    const qlonglong y = match.captured(4).toLongLong(&okY);
    if (!okW || !okH || !okX || !okY || w <= 0 || h <= 0 || w > INT_MAX || h > INT_MAX
        || x > INT_MAX || y > INT_MAX) {
        if (error)
            *error = QStringLiteral("region values are out of range");
        return false;
    }
    if (out)
        *out = Rect{static_cast<int>(x), static_cast<int>(y), static_cast<int>(w), static_cast<int>(h)};
    return true;
}

qint64 monotonicMs()
{
    using namespace std::chrono;
    return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

QString oneLine(QString text)
{
    text.replace(QLatin1Char('\r'), QLatin1Char(' '));
    text.replace(QLatin1Char('\n'), QLatin1Char(' '));
    text = text.simplified();
    return text;
}

QImage applyOutputTransform(const QImage &image, int transform)
{
    if (image.isNull() || transform <= 0 || transform > 7)
        return image;

    QImage result = image;
    if (transform >= 4) {
        QTransform flip;
        flip.scale(-1.0, 1.0);
        result = result.transformed(flip, Qt::FastTransformation);
        transform -= 4;
    }
    switch (transform) {
    case 1:
        result = result.transformed(QTransform().rotate(-90.0), Qt::FastTransformation);
        break;
    case 2:
        result = result.transformed(QTransform().rotate(180.0), Qt::FastTransformation);
        break;
    case 3:
        result = result.transformed(QTransform().rotate(-270.0), Qt::FastTransformation);
        break;
    default:
        break;
    }
    return result;
}

bool cropImage(const QImage &image, const QRect &rect, QImage *out, QString *error)
{
    if (image.isNull()) {
        if (error)
            *error = QStringLiteral("cannot crop an empty image");
        return false;
    }
    if (!rect.isValid() || rect.x() < 0 || rect.y() < 0 || rect.width() <= 0 || rect.height() <= 0
        || rect.x() + rect.width() > image.width() || rect.y() + rect.height() > image.height()) {
        if (error) {
            *error = QStringLiteral("region %1x%2+%3+%4 is outside the %5x%6 image")
                         .arg(rect.width())
                         .arg(rect.height())
                         .arg(rect.x())
                         .arg(rect.y())
                         .arg(image.width())
                         .arg(image.height());
        }
        return false;
    }
    if (out)
        *out = image.copy(rect);
    return true;
}

QByteArray encodePng(const QImage &image, QString *error)
{
    return encodeImage(image, QStringLiteral("png"), error);
}

QByteArray encodeImage(const QImage &image, const QString &format, QString *error)
{
    if (image.isNull()) {
        if (error)
            *error = QStringLiteral("cannot encode an empty image");
        return {};
    }
    const QString fmt = format.trimmed().toLower();
    const QByteArray qtFormat = (fmt == QStringLiteral("jpeg") || fmt == QStringLiteral("jpg"))
                                    ? QByteArray("jpg")
                                    : QByteArray("png");
    QByteArray bytes;
    QBuffer buffer(&bytes);
    if (!buffer.open(QIODevice::WriteOnly)) {
        if (error)
            *error = QStringLiteral("cannot open memory buffer for image encoding");
        return {};
    }
    QImageWriter writer(&buffer, qtFormat);
    if (!writer.canWrite()) {
        if (error)
            *error = QStringLiteral("Qt %1 writer is not available: %2")
                         .arg(QString::fromLatin1(qtFormat), writer.errorString());
        return {};
    }
    if (qtFormat == QByteArray("png"))
        writer.setCompression(6);
    if (!writer.write(image)) {
        if (error)
            *error = QStringLiteral("%1 encoding failed: %2")
                         .arg(QString::fromLatin1(qtFormat), writer.errorString());
        return {};
    }
    buffer.close();
    return bytes;
}

bool writePrivateFile(const QString &path, const QByteArray &bytes, QString *error)
{
    const QByteArray encoded = QFile::encodeName(path);
    const int fd = ::open(encoded.constData(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0) {
        if (error)
            *error = QStringLiteral("cannot create %1: %2").arg(path, QString::fromLocal8Bit(std::strerror(errno)));
        return false;
    }
    const char *cursor = bytes.constData();
    qsizetype remaining = bytes.size();
    bool ok = true;
    while (remaining > 0) {
        const ssize_t written = ::write(fd, cursor, static_cast<size_t>(remaining));
        if (written < 0) {
            if (errno == EINTR)
                continue;
            if (error)
                *error = QStringLiteral("cannot write %1: %2").arg(path, QString::fromLocal8Bit(std::strerror(errno)));
            ok = false;
            break;
        }
        cursor += written;
        remaining -= written;
    }
    if (::close(fd) != 0 && ok) {
        if (error)
            *error = QStringLiteral("cannot close %1: %2").arg(path, QString::fromLocal8Bit(std::strerror(errno)));
        ok = false;
    }
    if (!ok)
        ::unlink(encoded.constData());
    return ok;
}

QString defaultScreenshotPath(const QString &format)
{
    QString pictures = qEnvironmentVariable("XDG_PICTURES_DIR");
    if (pictures.isEmpty())
        pictures = QStandardPaths::writableLocation(QStandardPaths::PicturesLocation);
    if (pictures.isEmpty())
        pictures = QDir::homePath() + QStringLiteral("/Pictures");
    const QString suffix = (format.trimmed().toLower() == QStringLiteral("jpeg")
                            || format.trimmed().toLower() == QStringLiteral("jpg"))
                               ? QStringLiteral("jpg")
                               : QStringLiteral("png");
    // Same stem as ShotLib.fileStem in the shell: epoch milliseconds keep
    // names unique across sessions without a counter.
    const QString name = QStringLiteral("screenshot-%1.%2")
                             .arg(QDateTime::currentMSecsSinceEpoch())
                             .arg(suffix);
    return QDir(pictures).filePath(QStringLiteral("Screenshots/") + name);
}

void printErrorLine(const AppError &error)
{
    if (error.cls.isEmpty())
        return;
    const QByteArray cls = oneLine(error.cls).toUtf8();
    const QByteArray detail = oneLine(error.detail).toUtf8();
    std::fprintf(stderr, "error: %s: %s\n", cls.constData(), detail.constData());
    std::fflush(stderr);
}

} // namespace vb
