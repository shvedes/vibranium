#pragma once

#include <vb/ipc/result.h>

#include <QJsonObject>
#include <QString>
#include <QVariantMap>
#include <QtGlobal>

#include <optional>
#include <variant>

// Typed values for the metadata command family (probe, probeFull, statPath).
// The external JSON protocol converts at its boundary with fromJson(); the
// in-process bridge converts QML's QVariantMap directly with fromVariant().
using BackendError = vb::BackendError;

struct ProbeRequest {
    QString path;
    bool full = false; // probeFull when true
};

struct StatRequest {
    QString path;
};

using MetaRequest = std::variant<ProbeRequest, StatRequest>;

struct ProbeResult {
    QString path;
    bool cached = false;
    double durationMs = 0.0;
    bool hasVideo = false;
    bool hasAudio = false;
    bool hasArtwork = false;
    double frameRate = 0.0;
    int width = 0;
    int height = 0;
    std::optional<QString> title;
    std::optional<QString> artist;
    std::optional<QString> album;
    std::optional<QString> lyrics;
};

struct ProbeFullResult {
    QString path;
    QString json;
};

struct StatResult {
    QString path;
    bool exists = false;
    bool isDir = false;
    bool isFile = false;
    qint64 size = 0;
};

// Success payloads plus the typed error envelope; DispatcherTransport's
// typedReply carries one terminal value of this type.
using MetaResult = std::variant<ProbeResult, ProbeFullResult, StatResult, BackendError>;

std::optional<MetaRequest> fromJson(const QString &cmd, const QJsonObject &request);
std::optional<MetaRequest> fromVariant(const QString &cmd, const QVariantMap &args);
QJsonObject metaResultToJsonObject(const MetaResult &result);

// Typed values for the imagery command family (imageInfo, imageThumb,
// imagePreview, imageTile). Requests keep the raw numeric fields that the
// JSON boundary converts with QJsonValue; the lane applies the clamps and
// buckets exactly as before. ImageInfoResult mirrors the libvips probe
// object, and ImageFileResult is the {path, cached} reply of the file-
// producing commands.
struct ImageInfoRequest {
    QString path;
};

struct ImageThumbRequest {
    QString path;
    int edge = 256;
};

struct ImagePreviewRequest {
    QString path;
    int maxW = 1280;
    int maxH = 1280;
};

struct ImageTileRequest {
    QString path;
    double scale = 1.0;
    int x = 0;
    int y = 0;
    int w = 0;
    int h = 0;
};

using ImageRequest = std::variant<ImageInfoRequest, ImageThumbRequest,
                                  ImagePreviewRequest, ImageTileRequest>;

struct ImageInfoResult {
    QString path;
    int width = 0;
    int height = 0;
    int bands = 0;
    int pages = 0;
    QString format;
    QString interpretation;
    bool hasAlpha = false;
    bool needsStretch = false;
    double displayLo = 0.0;
    double displayHi = 0.0;
};

struct ImageFileResult {
    QString path;
    bool cached = false;
};

using ImageResult = std::variant<ImageInfoResult, ImageFileResult, BackendError>;

std::optional<ImageRequest> imageFromJson(const QString &cmd, const QJsonObject &request);
std::optional<ImageRequest> imageFromVariant(const QString &cmd, const QVariantMap &args);
QJsonObject imageResultToJsonObject(const ImageResult &result);

// Typed values for the playback-state family (mprisPublish request and the
// mprisCommand event). The snapshot keeps the same field conversions as the
// old QVariantMap path; hasStatus records key presence so a snapshot without
// a status key stays a no-op exactly as before.
struct MprisSnapshot {
    bool hasStatus = false;
    QString status;
    QString source;
    qint64 duration = 0;
    qint64 position = 0;
    QString title;
    QString artist;
    QString artwork;
    double volume = 0.0;
    double rate = 0.0;
    double minRate = 0.0;
    double maxRate = 0.0;
    bool next = false;
    bool previous = false;
    bool seekable = false;
};

struct MprisRequest {
    MprisSnapshot snapshot;
};

struct MprisPublishResult {};

using MprisResult = std::variant<MprisPublishResult, BackendError>;

struct MprisCommandEvent {
    QString action;
    double value = 0.0;
};

MprisRequest mprisFromJson(const QJsonObject &request);
MprisRequest mprisFromVariant(const QVariantMap &args);
QJsonObject mprisResultToJsonObject(const MprisResult &result);
QJsonObject mprisCommandEventToJsonObject(const MprisCommandEvent &event);
