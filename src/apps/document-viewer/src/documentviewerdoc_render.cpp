#include "documentviewerdoc.h"
#include "documentviewerpdf.h"
#include "documentviewersigning.h"

#include <QBuffer>
#include <QDateTime>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QFont>
#include <QFontMetricsF>
#include <QPainter>
#include <QPen>
#include <QPolygonF>
#include <QStandardPaths>
#include <QTemporaryFile>
#include <QtMath>
#include <algorithm>
#include <cerrno>
#include <cmath>
#include <cstring>
#include <fcntl.h>
#include <functional>
#include <unistd.h>
#include <vector>

extern "C" {
#include <mupdf/fitz.h>
#include <mupdf/pdf.h>
}

#ifdef VB_DOCUMENT_VIEWER_HAVE_OPENSSL
#include <openssl/bio.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/pkcs12.h>
#include <openssl/pkcs7.h>
#include <openssl/x509.h>
#endif

using namespace vb::documentviewer::detail;
#ifdef VB_DOCUMENT_VIEWER_HAVE_OPENSSL
using namespace vb::documentviewer::signing;
#endif


namespace {

struct PageRenderGeometry {
    fz_matrix ctm;
    int pixelWidth = 1;
    int pixelHeight = 1;
};

PageRenderGeometry pageRenderGeometry(const fz_rect &bound, int width, int rotation)
{
    const double bw = bound.x1 - bound.x0;
    const double bh = bound.y1 - bound.y0;
    const double rotW = (rotation == 90 || rotation == 270) ? bh : bw;
    const double rotH = (rotation == 90 || rotation == 270) ? bw : bh;
    double scale = double(width) / qMax(1.0, rotW);
    const double maxPixels = 28.0 * 1024.0 * 1024.0;
    const double totalPixels = (rotW * scale) * (rotH * scale);
    if (totalPixels > maxPixels)
        scale *= qSqrt(maxPixels / totalPixels);
    PageRenderGeometry g;
    const float resolution = float(72.0 * scale);
    g.ctm = fz_transform_page(bound, resolution, float(rotation));
    const fz_rect outb = fz_transform_rect(bound, g.ctm);
    g.pixelWidth = qMax(1, int(qCeil(outb.x1 - outb.x0)));
    g.pixelHeight = qMax(1, int(qCeil(outb.y1 - outb.y0)));
    return g;
}

QImage pixmapToQImage(fz_context *ctx, fz_pixmap *pix, bool invert)
{
    const int n = fz_pixmap_components(ctx, pix);
    const int stride = fz_pixmap_stride(ctx, pix);
    const int actualW = fz_pixmap_width(ctx, pix);
    const int actualH = fz_pixmap_height(ctx, pix);
    const unsigned char *samples = fz_pixmap_samples(ctx, pix);
    QImage img(actualW, actualH, QImage::Format_RGB32);
    unsigned int lut[256];
    for (int i = 0; i < 256; ++i)
        lut[i] = invert ? unsigned(255 - i) : unsigned(i);
    for (int y = 0; y < actualH; ++y) {
        QRgb *row = reinterpret_cast<QRgb *>(img.scanLine(y));
        const unsigned char *line = samples + y * stride;
        for (int x = 0; x < actualW; ++x) {
            const unsigned r = lut[line[x * n + 0]];
            const unsigned g = lut[line[x * n + 1]];
            const unsigned b = lut[line[x * n + 2]];
            row[x] = qRgb(int(r), int(g), int(b));
        }
    }
    return img;
}

QVariantList pageLinkOverlays(fz_context *ctx, fz_document *doc, fz_page *pg,
                              const fz_rect &bound)
{
    QVariantList links;
    fz_link *firstLink = fz_load_links(ctx, pg);
    for (fz_link *l = firstLink; l; l = l->next) {
        QVariantMap lm;
        fz_rect lr = l->rect;
        lr.x0 -= bound.x0;
        lr.y0 -= bound.y0;
        lr.x1 -= bound.x0;
        lr.y1 -= bound.y0;
        lm.insert(QStringLiteral("rect"), rectList(normRect(lr)));
        const char *rawUri = l->uri ? l->uri : "";
        lm.insert(QStringLiteral("uri"), QString::fromUtf8(rawUri));
        int targetPage = -1;
        float tx = 0, ty = 0;
        if (!fz_is_external_link(ctx, rawUri)) {
            const fz_location loc = fz_resolve_link(ctx, doc, rawUri, &tx, &ty);
            targetPage = fz_page_number_from_location(ctx, doc, loc);
        }
        lm.insert(QStringLiteral("page"), targetPage);
        lm.insert(QStringLiteral("x"), double(tx));
        lm.insert(QStringLiteral("y"), double(ty));
        links.append(lm);
    }
    fz_drop_link(ctx, firstLink);
    return links;
}

} // namespace

QImage DocumentViewerDoc::renderPage(int page, int pixelWidth, int viewRotation, bool invert,
                          QVariantMap *overlays, QString *error)
{
    // Render a page at the requested pixel width and view rotation.
    // Page bounds determine the rotated aspect ratio; text/image/form
    // overlays are optionally collected for the QML editor while pixels
    // are drawn into an ARGB image. Errors are reported through error_ and
    // the optional out-parameter.
    error_.clear();
    if (error)
        error->clear();
    if (!fzDoc_) {
        error_ = QStringLiteral("No document open");
        if (error)
            *error = error_;
        return QImage();
    }

    const int dpiRotation = ((viewRotation % 360) + 360) % 360;
    const int rotation = (dpiRotation / 90 % 4) * 90;
    const int width = qBound(32, pixelWidth, 10000);

    QImage result;
    QVariantMap ov;

    // Non-PDF formats: render through the generic fz_page interface. They
    // have no PDF annotations or widgets, but links, outline, text and search
    // work the same way.
    if (!doc_) {
        fz_page *gpg = nullptr;
        fz_pixmap *pix = nullptr;
        fz_device *dev = nullptr;
        fz_var(gpg);
        fz_var(pix);
        fz_var(dev);
        fz_try(ctx_)
        {
            gpg = fz_load_page(ctx_, fzDoc_, page);
            if (!gpg)
                fz_throw(ctx_, FZ_ERROR_FORMAT, "Page %d not found", page);
            fz_rect bound = normRect(fz_bound_page(ctx_, gpg));
            double bw = bound.x1 - bound.x0;
            double bh = bound.y1 - bound.y0;
            if (bw <= 0 || bh <= 0) {
                bw = 595;
                bh = 842;
                bound = fz_make_rect(0, 0, float(bw), float(bh));
            }
            ov.insert(QStringLiteral("size"), QVariantList{qMax(0.0, bw), qMax(0.0, bh)});
            ov.insert(QStringLiteral("rotation"), rotation);
            ov.insert(QStringLiteral("links"), pageLinkOverlays(ctx_, fzDoc_, gpg, bound));
            ov.insert(QStringLiteral("annots"), QVariantList{});
            ov.insert(QStringLiteral("widgets"), QVariantList{});

            const PageRenderGeometry geo = pageRenderGeometry(bound, width, rotation);
            pix = fz_new_pixmap_with_bbox(ctx_, fz_device_rgb(ctx_),
                                          fz_make_irect(0, 0, geo.pixelWidth, geo.pixelHeight),
                                          nullptr, 0);
            fz_clear_pixmap_with_value(ctx_, pix, 0xff);
            dev = fz_new_draw_device(ctx_, fz_identity, pix);
            fz_cookie cookie = {};
            fz_run_page(ctx_, gpg, dev, geo.ctm, &cookie);
            fz_close_device(ctx_, dev);
            fz_drop_device(ctx_, dev);
            dev = nullptr;
            result = pixmapToQImage(ctx_, pix, invert);
            if (overlays)
                *overlays = ov;
        }
        fz_always(ctx_)
        {
            if (dev)
                fz_drop_device(ctx_, dev);
            if (pix)
                fz_drop_pixmap(ctx_, pix);
            if (gpg)
                fz_drop_page(ctx_, gpg);
        }
        fz_catch(ctx_)
        {
            error_ = caughtMessage(ctx_);
            if (error)
                *error = error_;
            result = QImage();
        }
        return result;
    }

    pdf_page *pg = nullptr;
    fz_pixmap *pix = nullptr;
    fz_device *dev = nullptr;
    fz_var(pg);
    fz_var(pix);
    fz_var(dev);

    fz_try(ctx_)
    {
        pg = pdf_load_page(ctx_, doc_, page);
        if (!pg)
            fz_throw(ctx_, FZ_ERROR_FORMAT, "Page %d not found", page);
        fz_rect bound = pdf_bound_page(ctx_, pg, FZ_CROP_BOX);
        fz_rect mediabox;
        fz_matrix ctm;
        pdf_page_transform(ctx_, pg, &mediabox, &ctm);
        fz_matrix inv = fz_invert_matrix(ctm);

        double bw = bound.x1 - bound.x0;
        double bh = bound.y1 - bound.y0;
        if (bw <= 0 || bh <= 0) {
            bw = 595;
            bh = 842;
            bound = fz_make_rect(0, 0, float(bw), float(bh));
        }

        ov.insert(QStringLiteral("size"), QVariantList{qMax(0.0, bw), qMax(0.0, bh)});
        ov.insert(QStringLiteral("rotation"), rotation);
        ov.insert(QStringLiteral("links"),
                  pageLinkOverlays(ctx_, (fz_document *)doc_, (fz_page *)pg, bound));

        QVariantList annots;
        for (pdf_annot *a = pdf_first_annot(ctx_, pg); a; a = pdf_next_annot(ctx_, a)) {
            enum pdf_annot_type t = pdf_annot_type(ctx_, a);
            if (t == PDF_ANNOT_WIDGET || t == PDF_ANNOT_LINK)
                continue;
            annots.append(QVariant(annotToVariant(ctx_, a, bound)));
        }
        ov.insert(QStringLiteral("annots"), annots);

        QVariantList widgets;
        for (pdf_annot *w = pdf_first_widget(ctx_, pg); w; w = pdf_next_widget(ctx_, w))
            widgets.append(widgetToVariant(ctx_, w, bound, inv));
        ov.insert(QStringLiteral("widgets"), widgets);

        const PageRenderGeometry geo = pageRenderGeometry(bound, width, rotation);
        pix = fz_new_pixmap_with_bbox(ctx_, fz_device_rgb(ctx_),
                                      fz_make_irect(0, 0, geo.pixelWidth, geo.pixelHeight),
                                      nullptr, 0);
        fz_clear_pixmap_with_value(ctx_, pix, 0xff);
        dev = fz_new_draw_device(ctx_, fz_identity, pix);
        fz_cookie cookie = {};
        pdf_run_page(ctx_, pg, dev, geo.ctm, &cookie);
        fz_close_device(ctx_, dev);
        fz_drop_device(ctx_, dev);
        dev = nullptr;
        result = pixmapToQImage(ctx_, pix, invert);
        if (overlays)
            *overlays = ov;
    }
    fz_always(ctx_)
    {
        if (dev)
            fz_drop_device(ctx_, dev);
        if (pix)
            fz_drop_pixmap(ctx_, pix);
        if (pg)
            pdf_drop_page(ctx_, pg);
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        if (error)
            *error = error_;
        result = QImage();
    }
    return result;
}

