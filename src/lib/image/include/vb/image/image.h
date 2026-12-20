#pragma once

#include <QByteArray>
#include <QString>
#include <QStringList>
#include <QRect>

#include <memory>

struct _VipsImage;

namespace vb::image {

// Shared libvips image engine: header probing, shrink-on-load
// thumbnails, display previews, region tiles, and the streaming
// composition primitives the Media Player export pipeline is built from.
// All consumers link this library (libvips is a declared dependency).

struct Info {
    int width = 0;
    int height = 0;
    int bands = 0;
    int pages = 1;
    QString format; // vips format name: "uchar", "ushort", "float",...
    QString interpretation; // "srgb", "rgb16", "b-w", "grey16",...
    bool hasAlpha = false;
    bool needsHistogramStretch = false; // 16-bit/float non-sRGB sources
    double displayLo = 0;
    double displayHi = 255;
};

bool available();

// Process-wide libvips limits. Call before the first image operation; later
// calls update the live limits as well. `cacheMiB == 0` disables the
// operation cache, and concurrency is clamped to at least one thread.
void configure(int concurrency, int cacheMiB);

// Header probe. For 8-bit sources this is header-only; wider/floating
// sources also compute a display range (1st–99th percentile) from a
// middle-band float sample — cost proportional to the band, never a
// whole-image decode. Callers cache the result and pass it back via
// thumbnail/preview/tilePng so it is computed once per file.
bool probe(const QString &path, Info *info, QString *error);

// Thumbnail fitting inside edge×edge (autorot applied), saved to
// outPath (format by suffix:.jpg/.png). 8-bit sources take the
// loader's shrink-on-load path; wider/floating sources resize
// without a format cast and stretch with the probe's display range.
// `knownInfo`, when it carries dimensions, is the caller's probe
// result and skips re-probing.
bool thumbnail(const QString &path, int edge, const QString &outPath,
               int quality, QString *error, const Info *knownInfo = nullptr);

// Display preview fitting inside boxW×boxH, converted to 8-bit sRGB
// (with histogram stretch when the source needs it), saved to outPath.
bool preview(const QString &path, const Info &info, int boxW, int boxH,
             const QString &outPath, QString *error);

// Bounded in-memory PNG thumbnail for the File Manager cache. The source is
// opened by raw bytes, native raster loaders only; images above 96 MP or
// 32768 px on a side are rejected before decoding. The encoded PNG is
// limited to maxBytes (0 means no extra limit beyond the codec).
bool thumbnailPng(const QByteArray &path, int edge, int maxBytes,
                  QByteArray *out, QString *error);

// One tile: source region (levelX, levelY, levelW, levelH) in level
// coordinates (level = source scaled by `scale`), decoded at that
// resolution, converted for display, saved as PNG to outPath.
struct TileRequest {
    double scale = 1.0;
    int x = 0, y = 0, w = 0, h = 0;
};
bool tilePng(const QString &path, const Info &info, const TileRequest &tile,
             const QString &outPath, QString *error);

// RAII VipsImage used by the export pipeline.
class Image {
public:
    Image() = default;
    ~Image();
    Image(const Image &) = delete;
    Image &operator=(const Image &) = delete;
    Image(Image &&other) noexcept;
    Image &operator=(Image &&other) noexcept;

    _VipsImage *handle() const { return _image; }
    int width() const;
    int height() const;
    int bands() const;

private:
    friend bool load(const QString &, bool randomAccess, Image *, QString *);
    friend bool extractArea(const Image &, int, int, int, int, Image *, QString *);
    friend bool resizeTo(const Image &, int, int, Image *, QString *);
    friend bool rotate90(const Image &, int quarterTurnsCw, Image *, QString *);
    friend bool compositeOver(const Image &, const Image &, Image *, QString *);
    friend bool insertRegion(const Image &, const Image &, int, int, Image *, QString *);
    friend bool gaussBlur(const Image &, double sigma, Image *, QString *);
    friend bool tilecache(const Image &, Image *, QString *);
    friend bool addAlpha(const Image &, Image *, QString *);
    friend bool extractBands(const Image &, int, int, Image *, QString *);
    friend bool applyGrade(const Image &, double b, double c, double s, Image *, QString *);
    friend bool save(const Image &, const QString &, const QString &, int, QString *);
    _VipsImage *take();
    _VipsImage *_image = nullptr;
};

bool load(const QString &path, bool randomAccess, Image *out, QString *error);
bool extractArea(const Image &in, int x, int y, int w, int h, Image *out, QString *error);
bool resizeTo(const Image &in, int w, int h, Image *out, QString *error);
bool rotate90(const Image &in, int quarterTurnsCw, Image *out, QString *error);
bool compositeOver(const Image &base, const Image &over, Image *out, QString *error);
bool insertRegion(const Image &base, const Image &sub, int x, int y, Image *out, QString *error);
bool gaussBlur(const Image &in, double sigma, Image *out, QString *error);
bool addAlpha(const Image &in, Image *out, QString *error);
// Wrap in a tile cache so sequential sources support random-access
// consumers (insert/composite) without rewinding the loader.
bool tilecache(const Image &in, Image *out, QString *error);
bool extractBands(const Image &in, int first, int count, Image *out, QString *error);
bool applyGrade(const Image &in, double brightness, double contrast, double saturation,
                Image *out, QString *error);
bool save(const Image &in, const QString &outPath, const QString &format,
          int quality, QString *error);
// Savers this libvips build actually has (e.g. "PNG", "JPG", "WEBP").
QStringList supportedSaveFormats();

} // namespace vb::image
