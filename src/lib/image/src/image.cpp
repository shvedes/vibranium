#include <vb/image/image.h>

#undef signals
#include <vips/vips.h>

#include <QFileInfo>

#include <algorithm>
#include <cmath>
#include <cstring>
#include <mutex>
#include <set>

namespace vb::image {

namespace {

struct Limits {
    std::mutex mutex;
    bool configured = false;
    int concurrency = 4;
    int cacheMiB = 64;
};

Limits &limits()
{
    static Limits value;
    return value;
}

void applyLimits(int concurrency, int cacheMiB)
{
    vips_concurrency_set(std::max(1, concurrency));
    vips_cache_set_max(cacheMiB > 0 ? 20 : 0);
    vips_cache_set_max_mem(size_t(std::max(0, cacheMiB)) * 1024 * 1024);
}

bool initOnce()
{
    static bool ok = [] {
        // Match the File Manager's old codec path: keep libvips module
        // warnings (for example optional openslide/poppler modules) out of
        // the host application's stderr without changing libvips behaviour.
        g_log_set_handler("VIPS",
                          GLogLevelFlags(G_LOG_LEVEL_WARNING | G_LOG_LEVEL_MESSAGE |
                                         G_LOG_LEVEL_INFO | G_LOG_LEVEL_DEBUG),
                          [](const gchar *, GLogLevelFlags, const gchar *, gpointer) {},
                          nullptr);
        if (vips_init("vb-image") != 0)
            return false;
        // Bounded internal caches: compose pipelines chain many
        // operations; an unbounded cache would retain whole intermediates
        // of hundred-megapixel images.
        int cacheMiB = 64;
        int concurrency = 4;
        {
            std::lock_guard lock(limits().mutex);
            if (limits().configured) {
                cacheMiB = limits().cacheMiB;
                concurrency = limits().concurrency;
            }
        }
        applyLimits(concurrency, cacheMiB);
        return true;
    }();
    return ok;
}

QString takeError()
{
    const char *buffer = vips_error_buffer();
    QString out = buffer ? QString::fromUtf8(buffer) : QStringLiteral("libvips error");
    vips_error_clear();
    return out;
}

void setError(QString *error, const QString &text)
{
    if (error)
        *error = text;
}

bool failOp(QString *error, const char *what)
{
    setError(error, QStringLiteral("%1: %2").arg(QString::fromLatin1(what), takeError()));
    return false;
}

double formatMax(VipsBandFormat format)
{
    switch (format) {
    case VIPS_FORMAT_UCHAR: return 255.0;
    case VIPS_FORMAT_USHORT: return 65535.0;
    case VIPS_FORMAT_FLOAT:
    case VIPS_FORMAT_DOUBLE: return 1.0;
    default: return 255.0;
    }
}

bool wantsStretch(VipsBandFormat format, VipsInterpretation interpretation)
{
    // 8-bit sRGB/classic images are already display-referred. Everything
    // wider or floating point (16-bit TIFF/PNG, FITS, EXR) carries scene
    // intensity that needs a display range before it can be an 8-bit
    // texture.
    if (format == VIPS_FORMAT_UCHAR)
        return false;
    (void)interpretation;
    return true;
}

// Convert any loaded image to display-ready 8-bit sRGB. `in` is consumed
// by reference only (a new image is produced); caller unrefs both.
bool toDisplay(VipsImage *in, const Info &info, VipsImage **out, QString *error)
{
    VipsImage *work = in;
    bool ownWork = false;
    auto releaseWork = [&] {
        if (ownWork && work != in)
            g_object_unref(work);
    };

    if (info.needsHistogramStretch) {
        VipsImage *floatImage = nullptr;
        if (vips_cast(in, &floatImage, VIPS_FORMAT_FLOAT, nullptr) != 0)
            return failOp(error, "cast");
        const double lo = info.displayLo;
        const double hi = info.displayHi;
        const double scale = (hi > lo) ? 255.0 / (hi - lo) : 0.0;
        double a[1] = {scale};
        double b[1] = {-lo * scale};
        VipsImage *scaled = nullptr;
        const int rc = (vips_image_get_bands(in) >= 1)
            ? vips_linear(floatImage, &scaled, a, b, 1, nullptr)
            : -1;
        g_object_unref(floatImage);
        if (rc != 0)
            return failOp(error, "stretch");
        // Stretch in display space: tag as sRGB so colourspace below is a
        // no-op rather than a second gamma conversion.
        VipsImage *tagged = nullptr;
        if (vips_copy(scaled, &tagged, "interpretation", VIPS_INTERPRETATION_sRGB, nullptr) != 0) {
            g_object_unref(scaled);
            return failOp(error, "tag");
        }
        g_object_unref(scaled);
        work = tagged;
        ownWork = true;
    }

    VipsImage *ucharImage = nullptr;
    if (vips_image_get_format(work) != VIPS_FORMAT_UCHAR) {
        if (vips_cast(work, &ucharImage, VIPS_FORMAT_UCHAR, nullptr) != 0) {
            releaseWork();
            return failOp(error, "cast-uchar");
        }
        if (ownWork)
            g_object_unref(work);
        work = ucharImage;
        ownWork = true;
    }

    VipsImage *srgb = nullptr;
    if (vips_colourspace_issupported(work)) {
        if (vips_colourspace(work, &srgb, VIPS_INTERPRETATION_sRGB, nullptr) != 0) {
            releaseWork();
            return failOp(error, "colourspace");
        }
    } else {
        srgb = work;
        g_object_ref(srgb);
    }
    releaseWork();
    *out = srgb;
    return true;
}

bool saveByFormat(VipsImage *image, const QString &outPath, const QString &format,
                  int quality, QString *error)
{
    const QByteArray out = QFileInfo(outPath).absoluteFilePath().toUtf8();
    int rc = -1;
    if (format == QLatin1String("PNG"))
        rc = vips_pngsave(image, out.constData(), "compression", 6, nullptr);
    else if (format == QLatin1String("JPG") || format == QLatin1String("JPEG"))
        rc = vips_jpegsave(image, out.constData(), "Q", quality, nullptr);
    else if (format == QLatin1String("WEBP"))
        rc = vips_webpsave(image, out.constData(), "Q", quality, nullptr);
    else if (format == QLatin1String("TIFF"))
        rc = vips_tiffsave(image, out.constData(), "tile", TRUE, "tile_width", 512,
                           "tile_height", 512, "compression", "jpeg", "Q", quality, nullptr);
    else if (format == QLatin1String("GIF"))
        rc = vips_gifsave(image, out.constData(), nullptr);
    else if (format == QLatin1String("EXR") || format == QLatin1String("FITS"))
        rc = vips_image_write_to_file(image, out.constData(), nullptr);

    else
        rc = -2;
    if (rc == -2) {
        setError(error, QStringLiteral("unsupported-format:%1").arg(format));
        return false;
    }
    if (rc != 0)
        return failOp(error, "save");
    return true;
}

} // namespace

bool available()
{
    return initOnce();
}

void configure(int concurrency, int cacheMiB)
{
    {
        std::lock_guard lock(limits().mutex);
        limits().configured = true;
        limits().concurrency = std::max(1, concurrency);
        limits().cacheMiB = std::max(0, cacheMiB);
    }
    if (initOnce())
        applyLimits(std::max(1, concurrency), std::max(0, cacheMiB));
}

bool probe(const QString &path, Info *info, QString *error)
{
    if (!initOnce()) {
        setError(error, QStringLiteral("libvips unavailable"));
        return false;
    }
    // Random access first: the stretch sample below extracts a middle
    // band, and with sequential access the loader reads and discards
    // every row above it (measured 12s on a 3.2-gigapixel FITS, inside
    // a hair of the probe deadline; seekable loaders — FITS, TIFF,
    // EXR — jump straight to the band). Loaders that cannot seek fail
    // the open and fall back to sequential, where the band still
    // streams. Random access can mmap the source in some loaders;
    // that failure lands here too and takes the same fallback.
    VipsImage *image = vips_image_new_from_file(
        path.toUtf8().constData(), "access", VIPS_ACCESS_RANDOM, nullptr);
    if (!image) {
        vips_error_clear();
        image = vips_image_new_from_file(
            path.toUtf8().constData(), "access", VIPS_ACCESS_SEQUENTIAL, nullptr);
    }
    if (!image)
        return failOp(error, "open");
    info->width = vips_image_get_width(image);
    info->height = vips_image_get_height(image);
    info->bands = vips_image_get_bands(image);
    info->pages = vips_image_get_n_pages(image);
    const VipsBandFormat format = vips_image_get_format(image);
    const VipsInterpretation interpretation = vips_image_get_interpretation(image);
    info->format = QString::fromUtf8(vips_enum_nick(VIPS_TYPE_BAND_FORMAT, format));
    info->interpretation =
        QString::fromUtf8(vips_enum_nick(VIPS_TYPE_INTERPRETATION, interpretation));
    info->hasAlpha = info->bands >= 4
        && interpretation != VIPS_INTERPRETATION_CMYK;
    info->needsHistogramStretch = wantsStretch(format, interpretation);
    info->displayLo = 0;
    info->displayHi = formatMax(format);

    if (info->needsHistogramStretch) {
        // Percentile range from a band sample of the source read as
        // floats (vips_thumbnail would cast to uchar and lose the
        // source range this stretch is computed from). A horizontal
        // band through the middle samples the full width at a cost
        // proportional to the band, not the image — never a
        // whole-image decode, which on gigapixel sources blew the
        // probe deadline and took the thumbnails/tiles gated behind
        // this probe with it.
        VipsImage *thumb = nullptr;
        const int bandH = std::min(info->height, 1024);
        const int bandY = std::max(0, (info->height - bandH) / 2);
        const double factor = std::max(info->width, bandH) > 512
            ? 512.0 / std::max(info->width, bandH)
            : 1.0;
        VipsImage *band = nullptr;
        const bool bandOk = vips_extract_area(
            image, &band, 0, bandY, info->width, bandH, nullptr) == 0;
        if (bandOk && factor < 1.0) {
            const int rc = vips_resize(band, &thumb, factor, nullptr);
            g_object_unref(band);
            if (rc != 0)
                vips_error_clear();
        } else if (bandOk) {
            thumb = band;
        }
        if (thumb) {
            VipsImage *grey = nullptr;
            VipsImage *floatThumb = nullptr;
            if (vips_extract_band(thumb, &grey, 0, nullptr) == 0
                && vips_cast(grey, &floatThumb, VIPS_FORMAT_FLOAT, nullptr) == 0) {
                gsize bytes = 0;
                void *data = vips_image_write_to_memory(floatThumb, &bytes);
                if (data && bytes >= sizeof(float) * 16) {
                    const float *values = static_cast<const float *>(data);
                    const size_t count = bytes / sizeof(float);
                    std::vector<float> sorted(values, values + count);
                    const size_t loIndex = size_t(count * 0.01);
                    const size_t hiIndex = size_t(count * 0.99);
                    std::nth_element(sorted.begin(), sorted.begin() + loIndex, sorted.end());
                    info->displayLo = sorted[loIndex];
                    std::nth_element(sorted.begin(), sorted.begin() + hiIndex, sorted.end());
                    info->displayHi = sorted[hiIndex];
                    if (!(info->displayHi > info->displayLo)) {
                        info->displayHi = info->displayLo + 1;
                    }
                }
                g_free(data);
            }
            if (grey) g_object_unref(grey);
            if (floatThumb) g_object_unref(floatThumb);
            g_object_unref(thumb);
        } else {
            vips_error_clear();
        }
    }
    g_object_unref(image);
    return true;
}

bool thumbnail(const QString &path, int edge, const QString &outPath, int quality,
               QString *error, const Info *knownInfo)
{
    if (!initOnce())
        return false;
    // The source probe decides the path. 8-bit sources keep the
    // file-form thumbnail: shrink-on-load inside the loader (JPEG DCT
    // scaling, TIFF reduced images) instead of decoding the full image
    // and resizing in memory — measured 1.5–2.3× faster wall time on
    // 100+ MP JPEGs, and EXIF autorotation is applied internally.
    //
    // Wider/floating sources must NOT go through vips_thumbnail: it
    // always casts its output to uchar, clamping signed-short and
    // float ranges (FITS, EXR) to white and high-byte-scaling ushort
    // (16-bit TIFF/PNG) before the display stretch can see the scene
    // values (measured: 4000x3000 short FITS thumbnails came out
    // uniformly 255). Those load sequentially and resize without a
    // format cast; the resize is a streaming pass, so memory stays
    // bounded however large the source is. The display range is the
    // probe's, the documented source of the percentiles.
    Info src;
    if (knownInfo && knownInfo->width > 0 && knownInfo->height > 0)
        src = *knownInfo;
    else if (!probe(path, &src, error))
        return false;
    VipsImage *thumb = nullptr;
    if (src.needsHistogramStretch) {
        VipsImage *image = vips_image_new_from_file(
            path.toUtf8().constData(), "access", VIPS_ACCESS_SEQUENTIAL, nullptr);
        if (!image)
            return failOp(error, "open");
        VipsImage *rotated = nullptr;
        if (vips_autorot(image, &rotated, nullptr) == 0) {
            g_object_unref(image);
            image = rotated;
        } else {
            vips_error_clear();
        }
        const double factor = src.width > 0 && src.height > 0
            ? std::min(1.0, std::min(double(edge) / src.width,
                                    double(edge) / src.height))
            : 1.0;
        if (factor < 1.0) {
            if (vips_resize(image, &thumb, factor, nullptr) != 0) {
                g_object_unref(image);
                return failOp(error, "resize");
            }
            g_object_unref(image);
        } else {
            thumb = image;
        }
    } else if (vips_thumbnail(path.toUtf8().constData(), &thumb, edge, "height", edge,
                              "size", VIPS_SIZE_DOWN,
                              "fail_on", VIPS_FAIL_ON_ERROR, nullptr) != 0) {
        return failOp(error, "thumbnail");
    }
    Info info;
    info.width = vips_image_get_width(thumb);
    info.height = vips_image_get_height(thumb);
    info.bands = vips_image_get_bands(thumb);
    info.format = QStringLiteral("uchar");
    info.needsHistogramStretch = src.needsHistogramStretch;
    if (info.needsHistogramStretch) {
        info.displayLo = src.displayLo;
        info.displayHi = src.displayHi;
    }
    VipsImage *display = nullptr;
    const bool ok = toDisplay(thumb, info, &display, error);
    g_object_unref(thumb);
    if (!ok)
        return false;
    const QString suffix = QFileInfo(outPath).completeSuffix().toLower();
    const QString format = suffix == QLatin1String("png") ? QStringLiteral("PNG")
        : suffix == QLatin1String("webp") ? QStringLiteral("WEBP")
                                          : QStringLiteral("JPG");
    const bool saved = saveByFormat(display, outPath, format, quality, error);
    g_object_unref(display);
    return saved;
}

bool preview(const QString &path, const Info &info, int boxW, int boxH,
             const QString &outPath, QString *error)
{
    return thumbnail(path, std::max(boxW, boxH), outPath, 90, error, &info);
}

bool thumbnailPng(const QByteArray &path, int edge, int maxBytes,
                  QByteArray *out, QString *error)
{
    if (out == nullptr)
        return false;
    out->clear();
    if (!initOnce()) {
        setError(error, QStringLiteral("libvips unavailable"));
        return false;
    }
    using ImagePtr = std::unique_ptr<VipsImage, decltype(&g_object_unref)>;
    const std::unique_ptr<VipsSource, decltype(&g_object_unref)> input(
        vips_source_new_from_file(path.constData()), &g_object_unref);
    if (!input)
        return failOp(error, "open");
    const char *loader = vips_foreign_find_load_source(input.get());
    if (!loader)
        return failOp(error, "loader");
    // Native raster loaders only: document, vector and generic ImageMagick
    // loaders expand external resources and have different page semantics.
    if (std::strstr(loader, "Svg") || std::strstr(loader, "Pdf")
        || std::strstr(loader, "Magick")) {
        vips_error_clear();
        return false;
    }
    ImagePtr header(vips_image_new_from_source(
        input.get(), "", "access", VIPS_ACCESS_SEQUENTIAL, nullptr),
        &g_object_unref);
    if (!header)
        return failOp(error, "header");
    const int width = vips_image_get_width(header.get());
    const int height = vips_image_get_height(header.get());
    if (qint64(width) * height > 96'000'000 || width > 32'768 || height > 32'768) {
        vips_error_clear();
        return false;
    }
    header.reset();
    VipsImage *result = nullptr;
    if (vips_source_rewind(input.get()) != 0
        || vips_thumbnail_source(input.get(), &result, edge, "height", edge,
                                 "size", VIPS_SIZE_DOWN, "fail_on", VIPS_FAIL_ON_ERROR,
                                 nullptr) != 0)
        return failOp(error, "thumbnail");
    ImagePtr thumbnail(result, &g_object_unref);
    void *encoded = nullptr;
    size_t bytes = 0;
    if (vips_pngsave_buffer(thumbnail.get(), &encoded, &bytes, "compression", 3,
                            "strip", TRUE, nullptr) != 0)
        return failOp(error, "pngsave");
    if (encoded == nullptr)
        return false;
    if ((maxBytes > 0 && bytes > size_t(maxBytes))) {
        g_free(encoded);
        return false;
    }
    *out = QByteArray(static_cast<const char *>(encoded), qsizetype(bytes));
    g_free(encoded);
    return true;
}



bool tilePng(const QString &path, const Info &info, const TileRequest &tile,
             const QString &outPath, QString *error)
{
    if (!initOnce())
        return false;
    const double scale = tile.scale > 0 ? tile.scale : 1.0;
    const int srcX = qBound(0, int(tile.x / scale), info.width - 1);
    const int srcY = qBound(0, int(tile.y / scale), info.height - 1);
    const int srcW = qBound(1, int(std::ceil(tile.w / scale)), info.width - srcX);
    const int srcH = qBound(1, int(std::ceil(tile.h / scale)), info.height - srcY);

    // Random access first (same rationale as probe): a tile deep in
    // a huge seekable source must seek to its rows, not stream through
    // everything above them. Sequential fallback for loaders that
    // cannot seek or cannot mmap under the worker's address cap.
    VipsImage *image = vips_image_new_from_file(
        path.toUtf8().constData(), "access", VIPS_ACCESS_RANDOM, nullptr);
    if (!image) {
        vips_error_clear();
        image = vips_image_new_from_file(
            path.toUtf8().constData(), "access", VIPS_ACCESS_SEQUENTIAL, nullptr);
    }
    if (!image)
        return failOp(error, "open");
    VipsImage *region = nullptr;
    if (vips_extract_area(image, &region, srcX, srcY, srcW, srcH, nullptr) != 0) {
        g_object_unref(image);
        return failOp(error, "extract");
    }
    g_object_unref(image);
    VipsImage *work = region;
    bool ownWork = false;
    if (scale != 1.0) {
        VipsImage *resized = nullptr;
        const double sx = double(tile.w) / srcW;
        const double sy = double(tile.h) / srcH;
        if (vips_resize(region, &resized, sx, "vscale", sy, nullptr) != 0) {
            g_object_unref(region);
            return failOp(error, "resize");
        }
        g_object_unref(region);
        work = resized;
        ownWork = true;
        (void)ownWork;
    }
    VipsImage *display = nullptr;
    const bool ok = toDisplay(work, info, &display, error);
    g_object_unref(work);
    if (!ok)
        return false;
    const bool saved = saveByFormat(display, outPath, QStringLiteral("PNG"), 90, error);
    g_object_unref(display);
    return saved;
}

// --- Image RAII + primitives ---

Image::~Image()
{
    if (_image)
        g_object_unref(_image);
}

Image::Image(Image &&other) noexcept : _image(other._image)
{
    other._image = nullptr;
}

Image &Image::operator=(Image &&other) noexcept
{
    if (this != &other) {
        if (_image)
            g_object_unref(_image);
        _image = other._image;
        other._image = nullptr;
    }
    return *this;
}

int Image::width() const { return _image ? vips_image_get_width(_image) : 0; }
int Image::height() const { return _image ? vips_image_get_height(_image) : 0; }
int Image::bands() const { return _image ? vips_image_get_bands(_image) : 0; }

_VipsImage *Image::take()
{
    _VipsImage *out = _image;
    _image = nullptr;
    return out;
}

bool load(const QString &path, bool randomAccess, Image *out, QString *error)
{
    if (!initOnce())
        return false;
    VipsImage *image = vips_image_new_from_file(
        path.toUtf8().constData(), "access",
        randomAccess ? VIPS_ACCESS_RANDOM : VIPS_ACCESS_SEQUENTIAL, nullptr);
    if (!image)
        return failOp(error, "open");
    out->_image = image;
    return true;
}

bool extractArea(const Image &in, int x, int y, int w, int h, Image *out, QString *error)
{
    VipsImage *result = nullptr;
    if (vips_extract_area(in.handle(), &result, x, y, w, h,
                          nullptr) != 0)
        return failOp(error, "extract");
    out->_image = result;
    return true;
}

bool resizeTo(const Image &in, int w, int h, Image *out, QString *error)
{
    const double sx = in.width() > 0 ? double(w) / in.width() : 1.0;
    const double sy = in.height() > 0 ? double(h) / in.height() : 1.0;
    VipsImage *result = nullptr;
    if (vips_resize(in.handle(), &result, sx, "vscale", sy,
                    nullptr) != 0)
        return failOp(error, "resize");
    out->_image = result;
    return true;
}

bool rotate90(const Image &in, int quarterTurnsCw, Image *out, QString *error)
{
    const int turns = ((quarterTurnsCw % 4) + 4) % 4;
    VipsImage *result = in.handle();
    g_object_ref(result);
    for (int i = 0; i < turns; ++i) {
        VipsImage *next = nullptr;
        if (vips_rot(result, &next, VIPS_ANGLE_D90, nullptr) != 0) {
            g_object_unref(result);
            return failOp(error, "rotate");
        }
        g_object_unref(result);
        result = next;
    }
    out->_image = result;
    return true;
}

bool compositeOver(const Image &base, const Image &over, Image *out, QString *error)
{
    VipsImage *result = nullptr;
    if (vips_composite2(base.handle(), over.handle(), &result,
                        VIPS_BLEND_MODE_OVER, nullptr) != 0)
        return failOp(error, "composite");
    out->_image = result;
    return true;
}

bool insertRegion(const Image &base, const Image &sub, int x, int y, Image *out,
                  QString *error)
{
    VipsImage *result = nullptr;
    if (vips_insert(base.handle(),
                    sub.handle(), &result, x, y,
                    "expand", FALSE, nullptr) != 0)
        return failOp(error, "insert");
    out->_image = result;
    return true;
}

bool gaussBlur(const Image &in, double sigma, Image *out, QString *error)
{
    VipsImage *result = nullptr;
    if (vips_gaussblur(in.handle(), &result, sigma,
                       nullptr) != 0)
        return failOp(error, "gaussblur");
    out->_image = result;
    return true;
}

bool tilecache(const Image &in, Image *out, QString *error)
{
    VipsImage *result = nullptr;
    if (vips_tilecache(in.handle(), &result, "tile_width", 512, "tile_height", 512,
                       "max_tiles", 8192,
                       "access", VIPS_ACCESS_RANDOM, nullptr) != 0)
        return failOp(error, "tilecache");
    out->_image = result;
    return true;
}

bool addAlpha(const Image &in, Image *out, QString *error)
{
    VipsImage *result = nullptr;
    if (vips_addalpha(static_cast<VipsImage *>(in.handle()),
                      &result, nullptr) != 0)
        return failOp(error, "addalpha");
    out->_image = result;
    return true;
}

bool extractBands(const Image &in, int first, int count, Image *out, QString *error)
{
    VipsImage *result = nullptr;
    if (vips_extract_band(static_cast<VipsImage *>(in.handle()), &result, first,
                          "n", count, nullptr) != 0)
        return failOp(error, "extract-band");
    out->_image = result;
    return true;
}

bool applyGrade(const Image &in, double brightness, double contrast, double saturation,
                Image *out, QString *error)
{
    if (brightness == 0 && contrast == 0 && saturation == 0) {
        out->_image = in.handle();
        g_object_ref(out->_image);
        return true;
    }
    VipsImage *src = in.handle();
    const int bands = vips_image_get_bands(src);
    const VipsBandFormat format = vips_image_get_format(src);
    const double maxval = formatMax(format);
    const double kC = 1.0 + contrast;
    const double kS = 1.0 + saturation;
    const double L0 = 0.299, L1 = 0.587, L2 = 0.114;
    const double off = (brightness - 0.5 * contrast) * maxval;

    VipsImage *floatImage = nullptr;
    if (vips_cast(src, &floatImage, VIPS_FORMAT_FLOAT, nullptr) != 0)
        return failOp(error, "grade-cast");

    VipsImage *graded = nullptr;
    int rc = -1;
    if (bands >= 3) {
        // Full bands×bands matrix: grade RGB, identity elsewhere (alpha
        // and extra bands pass through), identity offset off-alpha.
        std::vector<double> matrix(size_t(bands) * bands, 0.0);
        const double m[9] = {kC * (kS + (1 - kS) * L0), kC * (1 - kS) * L1, kC * (1 - kS) * L2,
                             kC * (1 - kS) * L0, kC * (kS + (1 - kS) * L1), kC * (1 - kS) * L2,
                             kC * (1 - kS) * L0, kC * (1 - kS) * L1, kC * (kS + (1 - kS) * L2)};
        for (int i = 0; i < 3; ++i)
            for (int j = 0; j < 3; ++j)
                matrix[size_t(i) * bands + j] = m[i * 3 + j];
        for (int i = 3; i < bands; ++i)
            matrix[size_t(i) * bands + i] = 1.0;
        VipsImage *mat = vips_image_new_matrix_from_array(
            bands, bands, matrix.data(), int(matrix.size()));
        if (!mat) {
            g_object_unref(floatImage);
            return failOp(error, "grade-matrix");
        }
        rc = vips_recomb(floatImage, &graded, mat, nullptr);
        g_object_unref(mat);
        if (rc == 0) {
            std::vector<double> a(bands, 1.0), b(bands, 0.0);
            for (int i = 0; i < 3; ++i) {
                a[i] = 1.0; // matrix already carries kC
                b[i] = off;
            }
            VipsImage *tmp = graded;
            rc = vips_linear(tmp, &graded, a.data(), b.data(), bands, nullptr);
            g_object_unref(tmp);
        }
    } else {
        double a[1] = {kC};
        double b[1] = {off};
        rc = vips_linear(floatImage, &graded, a, b, 1, nullptr);
    }
    g_object_unref(floatImage);
    if (rc != 0)
        return failOp(error, "grade");

    VipsImage *back = nullptr;
    if (vips_cast(graded, &back, format, nullptr) != 0) {
        g_object_unref(graded);
        return failOp(error, "grade-cast-back");
    }
    g_object_unref(graded);
    out->_image = back;
    return true;
}

bool save(const Image &in, const QString &outPath, const QString &format, int quality,
          QString *error)
{
    return saveByFormat(in.handle(), outPath, format, quality,
                        error);
}

QStringList supportedSaveFormats()
{
    if (!initOnce())
        return {};
    const std::pair<const char *, const char *> candidates[] = {
        {"PNG", "pngsave"}, {"JPG", "jpegsave"}, {"WEBP", "webpsave"},
        {"TIFF", "tiffsave"}, {"GIF", "gifsave"}, {"EXR", "exrsave"},
        {"FITS", "fitssave"}, {"JXL", "jxlsave"},
    };
    QStringList out;
    for (const auto &candidate : candidates) {
        if (vips_class_find("VipsForeignSave", candidate.second) != nullptr)
            out.append(QString::fromLatin1(candidate.first));
    }
    return out;
}

} // namespace vb::image
