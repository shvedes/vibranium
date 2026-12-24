#include "annotate.h"
#include "capture_direct.h"
#include "capture_portal.h"
#include "cli.h"
#include "clipboard_offer.h"
#include "common.h"
#include "deliver.h"
#include "shell_pick.h"
#include "temp_workspace.h"
#include "wayland_client.h"

#include <QCoreApplication>
#include <QFileInfo>
#include <QImage>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QJsonValue>
#include <QStringList>
#include <QThread>

#include <algorithm>
#include <cerrno>
#include <climits>
#include <cstdio>
#include <cstring>
#include <vector>
#include <unistd.h>

namespace vb {

namespace {

int timeoutMsFromOptions(const Options &options)
{
    const qint64 ms = static_cast<qint64>(options.timeoutSec) * 1000;
    return ms > INT_MAX ? INT_MAX : static_cast<int>(ms);
}

void printLine(const QString &line)
{
    const QByteArray utf8 = line.toUtf8();
    std::fwrite(utf8.constData(), 1, static_cast<size_t>(utf8.size()), stdout);
    std::fputc('\n', stdout);
    std::fflush(stdout);
}

// Delivery facts collected while delivering, so the human lines (default)
// and the --json success object report the same outcome.
struct DeliveryReport {
    QStringList paths;
    bool clipboard = false;
    bool annotated = false;
    // Non-empty when the delivered image is a downgrade of the requested
    // capture (currently only "window-as-region" from a shell window pick).
    QString degraded;
};

void printSuccessJson(const Options &options, const DeliveryReport &report)
{
    QJsonArray paths;
    for (const QString &path : report.paths)
        paths.push_back(path);

    QJsonObject object;
    object.insert(QStringLiteral("outcome"), QStringLiteral("success"));
    object.insert(QStringLiteral("verb"), options.fromStdin
        ? QStringLiteral("image") : targetName(options.target));
    object.insert(QStringLiteral("paths"), paths);
    object.insert(QStringLiteral("clipboard"), report.clipboard);
    // Kept in the output shape for callers written against the old holder;
    // clipboard handover now always goes through Clipboard1.OfferAndSelect.
    object.insert(QStringLiteral("clipboard_holder_pid"), QJsonValue::Null);
    object.insert(QStringLiteral("annotated"), report.annotated);
    if (!report.degraded.isEmpty())
        object.insert(QStringLiteral("degraded"), report.degraded);

    const QByteArray compact = QJsonDocument(object).toJson(QJsonDocument::Compact);
    printLine(QString::fromUtf8(compact));
}

// Reads the delivery-only stdin handoff: one line holding a PNG data URL
// or raw base64 PNG. The shell picker writes this line after it has already
// cropped the final image from its frozen frame.
bool readPngFromStdin(QByteArray *out, QString *detail)
{
    constexpr qsizetype kMaxBytes = 256 * 1024 * 1024;
    QByteArray line;
    char buffer[65536];
    while (true) {
        const ssize_t n = ::read(STDIN_FILENO, buffer, sizeof(buffer));
        if (n > 0) {
            line.append(buffer, static_cast<int>(n));
            if (line.size() > kMaxBytes) {
                *detail = QStringLiteral("stdin image exceeds the size limit");
                return false;
            }
            const int newline = line.indexOf('\n');
            if (newline >= 0) {
                line.truncate(newline);
                break;
            }
            continue;
        }
        if (n == 0)
            break;
        if (errno == EINTR)
            continue;
        *detail = QStringLiteral("cannot read stdin: %1")
                      .arg(QString::fromLocal8Bit(std::strerror(errno)));
        return false;
    }
    line = line.trimmed();
    if (line.isEmpty()) {
        *detail = QStringLiteral("stdin carried no PNG data");
        return false;
    }
    if (line.startsWith("data:")) {
        const int comma = line.indexOf(',');
        const QByteArray header = comma < 0 ? QByteArray() : line.left(comma);
        if (comma < 0 || !header.startsWith("data:image/png")
            || !header.endsWith(";base64")) {
            *detail = QStringLiteral("stdin data URL is not base64 PNG");
            return false;
        }
        line = line.mid(comma + 1);
    }
    const QByteArray decoded = QByteArray::fromBase64(line);
    if (decoded.isEmpty()) {
        *detail = QStringLiteral("stdin image is not valid base64");
        return false;
    }
    *out = decoded;
    return true;
}

bool effectiveSave(const Options &options)
{
    if (options.noSave)
        return false;
    if (options.wantSave)
        return true;
    // Default: save unless clipboard-only delivery was asked.
    return !options.clipboard;
}

// Calls the portal, applies the same region crop contract that direct capture
// uses, and translates portal outcomes into the CLI exit-code contract.
AppError captureViaPortal(const Options &options, QImage *out)
{
    PortalRequest request;
    if (options.target == Target::Window) {
        request.target = options.window == WindowMode::Pick ? PortalTarget::WindowPick
                                                             : PortalTarget::ActiveWindow;
        request.interactive = false;
    } else {
        request.target = PortalTarget::Screen;
        // Only an unfixed region selection is interactive on the portal
        // path; fixed captures are unattended. Output capture and a fixed
        // region are both non-interactive.
        request.interactive = options.target == Target::Region && !options.region.has_value();
    }

    const PortalOutcome portal = capturePortal(request, timeoutMsFromOptions(options));
    switch (portal.status) {
    case PortalOutcome::Status::Cancelled:
        return AppError::cancelled(portal.detail);
    case PortalOutcome::Status::Unsupported:
        return AppError::make(ExitCode::Unsupported, QStringLiteral("unsupported"), portal.detail);
    case PortalOutcome::Status::Failure:
        return AppError::make(ExitCode::CaptureFailure, QStringLiteral("portal"), portal.detail);
    case PortalOutcome::Status::Success:
        break;
    }

    QImage image = portal.image;
    if (options.region.has_value()) {
        QString detail;
        if (!cropImage(image, options.region->toQRect(), &image, &detail))
            return AppError::make(ExitCode::CaptureFailure, QStringLiteral("portal"), detail);
    }
    *out = std::move(image);
    return AppError::success();
}

AppError fallbackToPortal(const Options &options, const QString &directReason, QImage *out)
{
    AppError portal = captureViaPortal(options, out);
    if (portal.ok() || portal.code != ExitCode::Unsupported)
        return portal;
    return AppError::make(ExitCode::Unsupported, QStringLiteral("unsupported"),
                          QStringLiteral("direct capture unavailable (%1); %2").arg(directReason, portal.detail));
}

// Logical (post-transform, scale-divided) size of an output, mirroring
// capture_direct's region validation.
bool logicalOutputSize(const OutputInfo &output, int *width, int *height)
{
    if (output.modeWidth <= 0 || output.modeHeight <= 0)
        return false;
    const int scale = std::max(1, output.scale);
    int logicalWidth = output.modeWidth / scale;
    int logicalHeight = output.modeHeight / scale;
    if (output.transform == 1 || output.transform == 3 || output.transform == 5
        || output.transform == 7)
        std::swap(logicalWidth, logicalHeight);
    if (logicalWidth <= 0 || logicalHeight <= 0)
        return false;
    *width = logicalWidth;
    *height = logicalHeight;
    return true;
}

bool rectFitsOutput(const OutputInfo &output, const Rect &rect)
{
    int width = 0;
    int height = 0;
    if (!logicalOutputSize(output, &width, &height))
        return false;
    return rect.x >= 0 && rect.y >= 0
        && static_cast<qint64>(rect.x) + rect.w <= width
        && static_cast<qint64>(rect.y) + rect.h <= height;
}

// The window reply carries no output name and its rect is output-local
// logical coordinates, so the output is identified by fit: the output
// placed first in --outputs (the one the shell resolves its screen to,
// by name) wins when the rect fits it or its size is unknown, otherwise
// the first output whose logical size contains the rect. When several
// outputs fit, the first-listed choice is the disambiguation; the shell
// screen for that entry is matched by wl_output name.
OutputInfo *outputForWindowRect(const std::vector<OutputInfo *> &outputs,
                                OutputInfo *preferred, const Rect &rect)
{
    if (preferred) {
        int width = 0;
        int height = 0;
        if (!logicalOutputSize(*preferred, &width, &height) || rectFitsOutput(*preferred, rect))
            return preferred;
    }
    for (OutputInfo *output : outputs) {
        if (output && rectFitsOutput(*output, rect))
            return output;
    }
    return nullptr;
}

QString freezeFileName(const std::vector<OutputInfo *> &outputs, const OutputInfo *target)
{
    int index = 0;
    for (std::size_t i = 0; i < outputs.size(); ++i) {
        if (outputs[i] == target) {
            index = static_cast<int>(i);
            break;
        }
    }
    QString base = target ? target->displayName(index) : QStringLiteral("output-%1").arg(index);
    base.replace(QLatin1Char('/'), QLatin1Char('-'));
    if (base.isEmpty() || base == QStringLiteral(".") || base == QStringLiteral(".."))
        base = QStringLiteral("output-%1").arg(index);
    return QStringLiteral("full-%1.png").arg(base);
}

// Persists the cropped selection as the flow's crop.png before the
// in-memory image goes through delivery.
AppError writeFlowCrop(TempWorkspace &temp, const QImage &crop)
{
    QString error;
    const QByteArray pngBytes = encodePng(crop, &error);
    if (pngBytes.isEmpty())
        return AppError::make(ExitCode::CaptureFailure, QStringLiteral("capture"),
                              QStringLiteral("cannot encode crop: %1").arg(error));
    if (!writePrivateFile(temp.path(QStringLiteral("crop.png")), pngBytes, &error))
        return AppError::make(ExitCode::CaptureFailure, QStringLiteral("capture"),
                              QStringLiteral("cannot write crop.png: %1").arg(error));
    return AppError::success();
}

// Portal interactive fallback for a shell region pick that reported
// unavailable. A portal success/cancel/failure passes through unchanged;
// an unsupported portal keeps the shell reason in its detail.
AppError captureRegionViaPortalAfterShell(const Options &options, const QString &shellDetail,
                                          QImage *out)
{
    AppError portal = captureViaPortal(options, out);
    if (portal.ok() || portal.code != ExitCode::Unsupported)
        return portal;
    return AppError::make(ExitCode::Unsupported, QStringLiteral("unsupported"),
                          QStringLiteral("shell pick unavailable (%1); %2")
                              .arg(shellDetail, portal.detail));
}

// Interactive region via the shell freeze pick:
// direct-capture the target output in full, seed the shell selector with
// that frame, and crop the returned PNG-pixel rectangle out of the same
// frame. A shell-unavailable outcome (missing socket, failed connect or
// shell-side unavailable) falls back to the portal interactive selection
// exactly as before the shell pick existed; cancellation exits 1 with no
// delivery.
AppError captureInteractiveRegion(const Options &options, TempWorkspace &temp, QImage *out)
{
    WaylandClient client;
    QString waylandError;
    if (!client.connect(&waylandError) || !client.discover(&waylandError))
        return captureViaPortal(options, out);

    QString unavailable;
    if (!client.screencopyManager())
        unavailable = QStringLiteral("zwlr_screencopy_manager_v1 is not advertised");
    else if (!client.shm())
        unavailable = QStringLiteral("wl_shm is not advertised");
    else if (!client.firstOutput())
        unavailable = QStringLiteral("no wl_output is advertised");
    if (!unavailable.isEmpty())
        return fallbackToPortal(options, unavailable, out);

    QString outputError;
    OutputInfo *output = client.findOutput(options.output.value_or(QString()), &outputError);
    if (!output)
        return AppError::make(ExitCode::CaptureFailure, QStringLiteral("capture"), outputError);

    const DirectOutcome direct =
        captureDirect(client, *output, std::nullopt, timeoutMsFromOptions(options));
    if (direct.status == DirectStatus::Unsupported)
        return fallbackToPortal(options, direct.detail, out);
    if (direct.status != DirectStatus::Success)
        return AppError::make(ExitCode::CaptureFailure, QStringLiteral("capture"), direct.detail);

    const QString freezePath =
        QFileInfo(temp.path(freezeFileName(client.outputs(), output))).absoluteFilePath();
    QString encodeError;
    const QByteArray pngBytes = encodePng(direct.image, &encodeError);
    if (pngBytes.isEmpty())
        return AppError::make(ExitCode::CaptureFailure, QStringLiteral("capture"),
                              QStringLiteral("cannot encode freeze frame: %1").arg(encodeError));
    QString writeError;
    if (!writePrivateFile(freezePath, pngBytes, &writeError))
        return AppError::make(ExitCode::CaptureFailure, QStringLiteral("capture"),
                              QStringLiteral("cannot write freeze frame: %1").arg(writeError));

    QStringList words;
    words.push_back(QStringLiteral("--freeze=%1").arg(freezePath));
    words.push_back(QStringLiteral("--outputs=%1")
                        .arg(shellOutputsJson(client.outputs(), output)));
    words.push_back(QStringLiteral("--mode=region"));
    const ShellPickOutcome pick = runShellPick(words, timeoutMsFromOptions(options));
    switch (pick.status) {
    case ShellPickStatus::Cancelled:
        return AppError::cancelled(pick.detail);
    case ShellPickStatus::Unavailable:
        return captureRegionViaPortalAfterShell(options, pick.detail, out);
    case ShellPickStatus::Error:
        return AppError::make(ExitCode::CaptureFailure, QStringLiteral("pick"), pick.detail);
    case ShellPickStatus::Success:
        break;
    }
    if (!pick.hasRect)
        return AppError::make(ExitCode::CaptureFailure, QStringLiteral("pick"),
                              QStringLiteral("shell region pick returned no rectangle"));

    QImage crop;
    QString cropError;
    if (!cropImage(direct.image, pick.rect.toQRect(), &crop, &cropError))
        return AppError::make(ExitCode::CaptureFailure, QStringLiteral("pick"), cropError);
    const AppError written = writeFlowCrop(temp, crop);
    if (!written.ok())
        return written;
    *out = std::move(crop);
    return AppError::success();
}

// Interactive window pick via the shell:
// the shell selector returns the chosen window's output-local logical
// rect plus its toplevel address, but this component has no toplevel
// capture protocol, so the rect is captured from its output as a region
// and reported degraded:"window-as-region". A shell success therefore
// bypasses the portal v3 window-target gate entirely. A shell-absent
// outcome, and any state where the degraded capture itself is
// impossible, keeps the existing portal window path and gate.
AppError capturePickedWindow(const Options &options, TempWorkspace &temp,
                             DeliveryReport *report, QImage *out)
{
    WaylandClient client;
    QString waylandError;
    if (!client.connect(&waylandError) || !client.discover(&waylandError))
        return captureViaPortal(options, out);

    if (!client.screencopyManager() || !client.shm() || !client.firstOutput())
        return captureViaPortal(options, out);

    OutputInfo *preferred = client.firstOutput();
    QStringList words;
    words.push_back(QStringLiteral("--outputs=%1")
                        .arg(shellOutputsJson(client.outputs(), preferred)));
    words.push_back(QStringLiteral("--mode=window"));
    const ShellPickOutcome pick = runShellPick(words, timeoutMsFromOptions(options));
    switch (pick.status) {
    case ShellPickStatus::Cancelled:
        return AppError::cancelled(pick.detail);
    case ShellPickStatus::Unavailable:
        return captureViaPortal(options, out);
    case ShellPickStatus::Error:
        return AppError::make(ExitCode::CaptureFailure, QStringLiteral("pick"), pick.detail);
    case ShellPickStatus::Success:
        break;
    }
    if (!pick.hasRect)
        return AppError::make(ExitCode::CaptureFailure, QStringLiteral("pick"),
                              QStringLiteral("shell window pick returned no rectangle"));

    OutputInfo *chosen = outputForWindowRect(client.outputs(), preferred, pick.rect);
    if (!chosen)
        return AppError::make(ExitCode::CaptureFailure, QStringLiteral("pick"),
                              QStringLiteral("window rect %1x%2+%3+%4 does not fit any output")
                                  .arg(pick.rect.w)
                                  .arg(pick.rect.h)
                                  .arg(pick.rect.x)
                                  .arg(pick.rect.y));

    const DirectOutcome direct =
        captureDirect(client, *chosen, pick.rect, timeoutMsFromOptions(options));
    if (direct.status == DirectStatus::Unsupported)
        return AppError::make(ExitCode::Unsupported, QStringLiteral("unsupported"),
                              QStringLiteral("direct window-as-region capture unavailable "
                                             "after shell window pick: %1")
                                  .arg(direct.detail));
    if (direct.status != DirectStatus::Success)
        return AppError::make(ExitCode::CaptureFailure, QStringLiteral("capture"), direct.detail);

    const AppError written = writeFlowCrop(temp, direct.image);
    if (!written.ok())
        return written;
    if (report)
        report->degraded = QStringLiteral("window-as-region");
    *out = direct.image;
    return AppError::success();
}

AppError pushOne(const AppError &err, const QImage &image, std::vector<QImage> *out)
{
    if (!err.ok())
        return err;
    out->push_back(image);
    return AppError::success();
}

AppError acquireImages(const Options &options, TempWorkspace &temp, DeliveryReport *report,
                       std::vector<QImage> *out)
{
    if (options.fromStdin) {
        QByteArray encoded;
        QString inputError;
        if (!readPngFromStdin(&encoded, &inputError))
            return AppError::make(ExitCode::CaptureFailure, QStringLiteral("capture"), inputError);
        QImage image = QImage::fromData(encoded, "PNG");
        if (image.isNull())
            return AppError::make(ExitCode::CaptureFailure, QStringLiteral("capture"),
                                  QStringLiteral("stdin image is not a valid PNG"));
        out->push_back(std::move(image));
        return AppError::success();
    }

    // Window capture has no direct toplevel protocol here. An interactive
    // pick (--window=pick, unless --portal was forced) goes through the
    // shell selector as a degraded window-as-region capture; everything
    // else keeps the portal v3 window targets and gate.
    if (options.target == Target::Window) {
        QImage image;
        AppError err;
        if (!options.portal && options.window == WindowMode::Pick)
            err = capturePickedWindow(options, temp, report, &image);
        else
            err = captureViaPortal(options, &image);
        return pushOne(err, image, out);
    }

    if (options.portal && options.target == Target::All) {
        return AppError::make(ExitCode::Unsupported, QStringLiteral("unsupported"),
                              QStringLiteral("the portal Screenshot API cannot capture all outputs; "
                                             "direct screencopy is required"));
    }
    if (options.portal) {
        QImage image;
        return pushOne(captureViaPortal(options, &image), image, out);
    }

    if (options.target == Target::Region && !options.region.has_value()) {
        // Interactive selection: the shell
        // freeze pick over a directly captured full frame, with the portal
        // interactive mode as the shell-absent fallback.
        QImage image;
        return pushOne(captureInteractiveRegion(options, temp, &image), image, out);
    }

    WaylandClient client;
    QString waylandError;
    if (!client.connect(&waylandError) || !client.discover(&waylandError)) {
        if (options.target == Target::All)
            return AppError::make(ExitCode::Unsupported, QStringLiteral("unsupported"),
                                  QStringLiteral("direct capture unavailable (%1); the portal "
                                                 "cannot capture all outputs")
                                      .arg(waylandError));
        QImage image;
        return pushOne(fallbackToPortal(options, waylandError, &image), image, out);
    }

    QString unavailable;
    if (!client.screencopyManager())
        unavailable = QStringLiteral("zwlr_screencopy_manager_v1 is not advertised");
    else if (!client.shm())
        unavailable = QStringLiteral("wl_shm is not advertised");
    else if (!client.firstOutput())
        unavailable = QStringLiteral("no wl_output is advertised");

    if (!unavailable.isEmpty()) {
        if (options.target == Target::All)
            return AppError::make(ExitCode::Unsupported, QStringLiteral("unsupported"),
                                  QStringLiteral("direct capture unavailable (%1); the portal "
                                                 "cannot capture all outputs")
                                      .arg(unavailable));
        QImage image;
        return pushOne(fallbackToPortal(options, unavailable, &image), image, out);
    }

    if (options.target == Target::All) {
        // Every advertised output, in registry order. A failed output
        // aborts the flow before anything is delivered.
        for (OutputInfo *output : client.outputs()) {
            const DirectOutcome direct =
                captureDirect(client, *output, std::nullopt, timeoutMsFromOptions(options));
            if (direct.status == DirectStatus::Unsupported)
                return AppError::make(ExitCode::Unsupported, QStringLiteral("unsupported"),
                                      QStringLiteral("direct capture unavailable (%1); the portal "
                                                     "cannot capture all outputs")
                                          .arg(direct.detail));
            if (direct.status != DirectStatus::Success)
                return AppError::make(ExitCode::CaptureFailure, QStringLiteral("capture"),
                                      direct.detail);
            out->push_back(direct.image);
        }
        if (out->empty())
            return AppError::make(ExitCode::CaptureFailure, QStringLiteral("capture"),
                                  QStringLiteral("the compositor advertises no active wl_output"));
        return AppError::success();
    }

    QString outputError;
    OutputInfo *output = client.findOutput(options.output.value_or(QString()), &outputError);
    if (!output)
        return AppError::make(ExitCode::CaptureFailure, QStringLiteral("capture"), outputError);

    const std::optional<Rect> region = options.region;
    const DirectOutcome direct = captureDirect(client, *output, region, timeoutMsFromOptions(options));
    if (direct.status == DirectStatus::Success) {
        out->push_back(direct.image);
        return AppError::success();
    }
    if (direct.status == DirectStatus::Unsupported) {
        QImage image;
        return pushOne(fallbackToPortal(options, direct.detail, &image), image, out);
    }
    return AppError::make(ExitCode::CaptureFailure, QStringLiteral("capture"), direct.detail);
}

AppError deliverClipboard(const QByteArray &pngBytes, const Options &options,
                          DeliveryReport *report)
{
    // Clipboard1.OfferAndSelect stores the PNG from a pipe and makes it the
    // current selection before replying; no holder process or temp file.
    QString offerDetail;
    if (!tryOfferClipboard(pngBytes, &offerDetail)) {
        return AppError::make(ExitCode::DeliveryFailure, QStringLiteral("clipboard"),
                              offerDetail.isEmpty()
                                  ? QStringLiteral("clipboard service unavailable")
                                  : offerDetail);
    }
    if (report)
        report->clipboard = true;
    if (!options.json)
        printLine(QStringLiteral("clipboard-offer: ok"));
    return AppError::success();
}

AppError deliverImages(const Options &options, TempWorkspace &temp,
                       const std::vector<QImage> &images, DeliveryReport *report)
{
    const bool wantSave = effectiveSave(options);
    bool clipboardDone = false;
    for (const QImage &image : images) {
        QString encodeError;
        QByteArray pngBytes = encodePng(image, &encodeError);
        if (pngBytes.isEmpty())
            return AppError::make(ExitCode::DeliveryFailure, QStringLiteral("encode"), encodeError);

        if (options.annotate) {
            // Annotation1 D-Bus client. An unavailable Media Player
            // delivers the capture unannotated.
            const AnnotateOutcome annotated =
                runAnnotate(pngBytes, temp.path(QStringLiteral("annotate.png")));
            if (annotated.status == AnnotateOutcome::Status::Cancelled)
                return AppError::cancelled(annotated.detail);
            if (annotated.status == AnnotateOutcome::Status::Failed)
                return AppError::make(ExitCode::DeliveryFailure, QStringLiteral("annotate"),
                                      annotated.detail);
            if (annotated.status == AnnotateOutcome::Status::Saved) {
                pngBytes = annotated.pngBytes;
                if (report)
                    report->annotated = true;
            }
        }

        // The clipboard offer and annotation stay PNG; only the saved file
        // follows the configured file type.
        QByteArray saveBytes = pngBytes;
        const QString saveFormat = (options.fileType.trimmed().toLower() == QStringLiteral("jpeg")
                                    || options.fileType.trimmed().toLower() == QStringLiteral("jpg"))
                                       ? QStringLiteral("jpeg")
                                       : QStringLiteral("png");
        if (saveFormat == QStringLiteral("jpeg")) {
            QImage saveImage = QImage::fromData(pngBytes, "PNG");
            if (saveImage.isNull())
                return AppError::make(ExitCode::DeliveryFailure, QStringLiteral("encode"),
                                      QStringLiteral("cannot decode PNG for JPEG saving"));
            QString jpegError;
            saveBytes = encodeImage(saveImage, QStringLiteral("jpeg"), &jpegError);
            if (saveBytes.isEmpty())
                return AppError::make(ExitCode::DeliveryFailure, QStringLiteral("encode"), jpegError);
        }

        if (wantSave) {
            QString actualPath;
            QString saveError;
            if (!writeUniquePng(defaultScreenshotPath(saveFormat), saveBytes, &actualPath, &saveError))
                return AppError::make(ExitCode::DeliveryFailure, QStringLiteral("save"), saveError);
            if (report)
                report->paths.push_back(actualPath);
            if (!options.json)
                printLine(actualPath);
        }

        if (options.clipboard && !clipboardDone) {
            clipboardDone = true;
            const AppError delivered = deliverClipboard(pngBytes, options, report);
            if (!delivered.ok())
                return delivered;
        }
    }
    return AppError::success();
}

AppError runScreenshot(const Options &options, TempWorkspace &temp, DeliveryReport *report)
{
    if (options.delaySec > 0)
        QThread::msleep(static_cast<qulonglong>(options.delaySec) * 1000ULL);

    std::vector<QImage> images;
    const AppError capture = acquireImages(options, temp, report, &images);
    if (!capture.ok())
        return capture;
    for (const QImage &image : images) {
        if (image.isNull())
            return AppError::make(ExitCode::CaptureFailure, QStringLiteral("capture"),
                                  QStringLiteral("capture produced an empty image"));
    }
    return deliverImages(options, temp, images, report);
}

} // namespace

} // namespace vb

int main(int argc, char **argv)
{
    QCoreApplication app(argc, argv);
    QStringList args;
    args.reserve(argc > 1 ? argc - 1 : 0);
    for (int i = 1; i < argc; ++i)
        args.push_back(QString::fromLocal8Bit(argv[i]));

    // GNU-shaped parsing via vb::cli: --help/--version/--probe and usage
    // errors are terminal outcomes the library prints and codes (0 or 2).
    // A bare invocation is not an error: it selects the interactive
    // region default in optionsFromResult.
    std::vector<std::string> argvTail;
    argvTail.reserve(args.size());
    for (const QString &arg : args)
        argvTail.push_back(arg.toStdString());
    const vb::cli::Spec &spec = vb::screenshotCliSpec();
    const vb::cli::Outcome outcome = vb::cli::parse(spec, argvTail);
    if (const std::optional<int> code = vb::cli::emitIfTerminal(spec, outcome))
        return *code;

    vb::Options options;
    QString usageDetail;
    if (!vb::optionsFromResult(outcome.result, &options, &usageDetail))
        return vb::cli::printUsageError(spec, usageDetail.toStdString());

    vb::TempWorkspace temp;
    QString tempError;
    if (!temp.init(&tempError)) {
        const vb::AppError failure = vb::AppError::make(vb::ExitCode::CaptureFailure,
                                                        QStringLiteral("capture"), tempError);
        vb::printErrorLine(failure);
        return static_cast<int>(failure.code);
    }

    vb::DeliveryReport report;
    const vb::AppError result = vb::runScreenshot(options, temp, &report);
    temp.cleanup();
    if (!result.ok()) {
        vb::printErrorLine(result);
        return static_cast<int>(result.code);
    }
    if (options.json)
        vb::printSuccessJson(options, report);
    else if (!report.degraded.isEmpty())
        vb::printLine(QStringLiteral("degraded: %1").arg(report.degraded));
    return static_cast<int>(vb::ExitCode::Success);
}
