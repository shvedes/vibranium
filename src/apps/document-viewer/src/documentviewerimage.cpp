#include "documentviewerpdf.h"

#include <QBuffer>
#include <QFont>
#include <QFontMetricsF>
#include <QImage>
#include <QPainter>
#include <QPen>
#include <QPolygonF>
#include <QtMath>

#include <algorithm>
#include <cmath>

namespace vb::documentviewer::detail {

QImage renderTypedSignatureImage(double w, double h, const QString &text, const QString &fontStyle,
                                 const QColor &color)
{
    const int scale = 3;
    int iw = qBound(120, int(qCeil(w * scale)), 2400);
    int ih = qBound(48, int(qCeil(h * scale)), 800);
    QImage img(iw, ih, QImage::Format_ARGB32);
    img.fill(Qt::transparent);

    QString family = QStringLiteral("DejaVu Sans");
    QFont::Style style = QFont::StyleNormal;
    QFont::Weight weight = QFont::Normal;
    if (fontStyle == QStringLiteral("script")) {
        family = QStringLiteral("DejaVu Serif");
        style = QFont::StyleItalic;
    } else if (fontStyle == QStringLiteral("bold")) {
        weight = QFont::Bold;
    }
    QFont font(family);
    font.setStyle(style);
    font.setWeight(weight);

    QString shown = text.trimmed().isEmpty() ? QStringLiteral("Signature") : text;
    double availW = iw * 0.88;
    double availH = ih * 0.68;
    double pt = ih * 0.45;
    font.setPixelSize(qMax(10, int(pt)));
    QFontMetricsF fm(font);
    QRectF bounds = fm.boundingRect(shown);
    if (bounds.width() > 0 && bounds.height() > 0) {
        double fs = qMin(availW / bounds.width(), availH / bounds.height());
        pt *= qBound(0.15, fs, 4.0);
        font.setPixelSize(qMax(10, int(pt)));
        fm = QFontMetricsF(font);
        bounds = fm.boundingRect(shown);
    }

    QPainter p(&img);
    p.setRenderHint(QPainter::Antialiasing, true);
    p.setRenderHint(QPainter::TextAntialiasing, true);
    QColor c = color.isValid() ? color : QColor(20, 24, 40);
    p.setPen(c);
    p.setFont(font);
    QPointF origin((iw - bounds.width()) / 2.0 - bounds.left(), (ih - bounds.height()) / 2.0 - bounds.top());
    p.drawText(origin, shown);
    p.end();
    return img;
}

fz_image *imageToFz(fz_context *ctx, const QImage &src)
{
    QImage img = src;
    if (img.isNull())
        return nullptr;
    if (img.width() > 1200 || img.height() > 1200)
        img = img.scaled(1200, 1200, Qt::KeepAspectRatio, Qt::SmoothTransformation);
    img = img.convertToFormat(QImage::Format_ARGB32);
    int w = img.width();
    int h = img.height();
    fz_pixmap *pix = fz_new_pixmap_with_bbox(ctx, fz_device_rgb(ctx),
                                             fz_make_irect(0, 0, w, h), nullptr, 1);
    fz_clear_pixmap(ctx, pix);
    unsigned char *samples = fz_pixmap_samples(ctx, pix);
    int stride = fz_pixmap_stride(ctx, pix);
    for (int y = 0; y < h; ++y) {
        const QRgb *line = reinterpret_cast<const QRgb *>(img.constScanLine(y));
        unsigned char *dst = samples + y * stride;
        for (int x = 0; x < w; ++x) {
            QRgb p = line[x];
            int a = qAlpha(p);
            int r = qRed(p) * a / 255;
            int g = qGreen(p) * a / 255;
            int b = qBlue(p) * a / 255;
            dst[x * 4 + 0] = static_cast<unsigned char>(r);
            dst[x * 4 + 1] = static_cast<unsigned char>(g);
            dst[x * 4 + 2] = static_cast<unsigned char>(b);
            dst[x * 4 + 3] = static_cast<unsigned char>(a);
        }
    }
    fz_image *image = fz_new_image_from_pixmap(ctx, pix, nullptr);
    fz_drop_pixmap(ctx, pix);
    return image;
}

QByteArray encodePng(const QImage &src)
{
    QByteArray out;
    QBuffer buf(&out);
    if (!buf.open(QIODevice::WriteOnly))
        return QByteArray();
    if (!src.save(&buf, "PNG"))
        return QByteArray();
    return out;
}

void boxBlurAlpha(QImage &img, int radius, double opacityScale)
{
    if (radius <= 0 || img.isNull())
        return;
    const int w = img.width();
    const int h = img.height();
    if (w <= 0 || h <= 0)
        return;
    const int win = radius * 2 + 1;
    std::vector<unsigned char> src(size_t(w) * size_t(h));
    std::vector<unsigned char> tmp(size_t(w) * size_t(h));
    for (int y = 0; y < h; ++y) {
        const QRgb *line = reinterpret_cast<const QRgb *>(img.constScanLine(y));
        for (int x = 0; x < w; ++x)
            src[size_t(y) * size_t(w) + size_t(x)] = static_cast<unsigned char>(qAlpha(line[x]));
    }
    auto blurRows = [&](const std::vector<unsigned char> &in,
                        std::vector<unsigned char> &out) {
        for (int y = 0; y < h; ++y) {
            const unsigned char *row = &in[size_t(y) * size_t(w)];
            unsigned char *dst = &out[size_t(y) * size_t(w)];
            int sum = int(row[0]) * (radius + 1);
            for (int i = 1; i <= radius; ++i)
                sum += int(row[std::min(w - 1, i)]);
            for (int x = 0; x < w; ++x) {
                dst[x] = static_cast<unsigned char>(sum / win);
                sum -= int(row[std::max(0, x - radius)]);
                sum += int(row[std::min(w - 1, x + radius + 1)]);
            }
        }
    };
    auto blurCols = [&](const std::vector<unsigned char> &in,
                        std::vector<unsigned char> &out) {
        for (int x = 0; x < w; ++x) {
            auto at = [&](int y) { return int(in[size_t(y) * size_t(w) + size_t(x)]); };
            int sum = at(0) * (radius + 1);
            for (int i = 1; i <= radius; ++i)
                sum += at(std::min(h - 1, i));
            for (int y = 0; y < h; ++y) {
                out[size_t(y) * size_t(w) + size_t(x)] =
                    static_cast<unsigned char>(sum / win);
                sum -= at(std::max(0, y - radius));
                sum += at(std::min(h - 1, y + radius + 1));
            }
        }
    };
    for (int pass = 0; pass < 2; ++pass) {
        blurRows(src, tmp);
        blurCols(tmp, src);
    }
    for (int y = 0; y < h; ++y) {
        QRgb *line = reinterpret_cast<QRgb *>(img.scanLine(y));
        for (int x = 0; x < w; ++x) {
            const int a = qBound(0, int(src[size_t(y) * size_t(w) + size_t(x)]
                                        * opacityScale), 255);
            line[x] = qRgba(0, 0, 0, a);
        }
    }
}

QImage imageWithDropShadow(const QImage &source)
{
    const QImage src = source.convertToFormat(QImage::Format_ARGB32);
    if (src.isNull())
        return src;
    const int padX = std::max(3, qRound(src.width() * kImageShadowPad));
    const int padY = std::max(3, qRound(src.height() * kImageShadowPad));
    const int outW = src.width() + 2 * padX;
    const int outH = src.height() + 2 * padY;
    const int blur = std::max(2, qRound(std::min(padX, padY) * 0.55));
    QImage shadow(outW, outH, QImage::Format_ARGB32);
    shadow.fill(Qt::transparent);
    for (int y = 0; y < src.height(); ++y) {
        const QRgb *line = reinterpret_cast<const QRgb *>(src.constScanLine(y));
        const int dy = padY + y;
        if (dy < 0 || dy >= outH)
            continue;
        QRgb *dst = reinterpret_cast<QRgb *>(shadow.scanLine(dy));
        for (int x = 0; x < src.width(); ++x) {
            const int a = qAlpha(line[x]);
            if (a == 0)
                continue;
            const int dx = padX + x;
            if (dx >= 0 && dx < outW)
                dst[dx] = qRgba(0, 0, 0, a);
        }
    }
    boxBlurAlpha(shadow, blur, 0.38);
    QImage out(outW, outH, QImage::Format_ARGB32);
    out.fill(Qt::transparent);
    QPainter painter(&out);
    painter.drawImage(0, 0, shadow);
    painter.drawImage(padX, padY, src);
    painter.end();
    return out;
}

QImage imageFromStampObject(fz_context *ctx, pdf_document *doc, pdf_annot *annot)
{
    QImage out;
    pdf_obj *imgObj = pdf_annot_stamp_image_obj(ctx, annot);
    if (!imgObj)
        return out;
    fz_image *img = nullptr;
    fz_pixmap *pix = nullptr;
    fz_var(img);
    fz_var(pix);
    fz_try(ctx)
    {
        img = pdf_load_image(ctx, doc, imgObj);
        if (!img)
            fz_throw(ctx, FZ_ERROR_GENERIC, "Could not load stamp image");
        int w = 0, h = 0;
        pix = fz_get_pixmap_from_image(ctx, img, nullptr, nullptr, &w, &h);
        if (!pix)
            fz_throw(ctx, FZ_ERROR_GENERIC, "Could not decode stamp image");
        const int pw = pix->w, ph = pix->h;
        const int n = fz_pixmap_components(ctx, pix);
        const int stride = fz_pixmap_stride(ctx, pix);
        const unsigned char *samples = fz_pixmap_samples(ctx, pix);
        out = QImage(pw, ph, QImage::Format_ARGB32);
        for (int y = 0; y < ph; ++y) {
            const unsigned char *line = samples + y * stride;
            QRgb *dst = reinterpret_cast<QRgb *>(out.scanLine(y));
            for (int x = 0; x < pw; ++x) {
                const unsigned char *s = line + x * n;
                int r = 0, g = 0, b = 0, a = 255;
                if (n >= 4) {
                    a = s[3];
                    if (a > 0) {
                        r = std::min(255, int(s[0]) * 255 / a);
                        g = std::min(255, int(s[1]) * 255 / a);
                        b = std::min(255, int(s[2]) * 255 / a);
                    }
                } else if (n == 3) {
                    r = s[0]; g = s[1]; b = s[2];
                } else if (n == 2) {
                    r = g = b = s[0];
                    a = s[1];
                } else if (n == 1) {
                    r = g = b = s[0];
                }
                dst[x] = qRgba(r, g, b, a);
            }
        }
    }
    fz_always(ctx)
    {
        if (pix)
            fz_drop_pixmap(ctx, pix);
        if (img)
            fz_drop_image(ctx, img);
    }
    fz_catch(ctx)
    {
        out = QImage();
    }
    return out;
}

void storeOriginalImage(fz_context *ctx, pdf_document *doc, pdf_obj *annotObj,
                        const QImage &img)
{
    QByteArray png = encodePng(img);
    if (png.isEmpty())
        return;
    fz_buffer *buf = fz_new_buffer_from_copied_data(
        ctx, reinterpret_cast<const unsigned char *>(png.constData()), size_t(png.size()));
    pdf_obj *ref = nullptr;
    fz_var(buf);
    fz_var(ref);
    fz_try(ctx)
    {
        ref = pdf_add_stream(ctx, doc, buf, nullptr, 1);
        if (ref) {
            pdf_dict_puts(ctx, annotObj, "VbImageOriginal", ref);
            pdf_drop_obj(ctx, ref);
            ref = nullptr;
        }
    }
    fz_always(ctx)
    {
        if (ref)
            pdf_drop_obj(ctx, ref);
        if (buf)
            fz_drop_buffer(ctx, buf);
    }
    fz_catch(ctx)
    {
        (void)ctx;
        // Storing the source PNG is best effort; shadow compositing still
        // works for the current stamp image via the fallback extraction.
    }
}

QImage loadOriginalImage(fz_context *ctx, pdf_obj *annotObj)
{
    pdf_obj *ref = pdf_dict_gets(ctx, annotObj, "VbImageOriginal");
    if (!ref || !pdf_is_stream(ctx, ref))
        return QImage();
    fz_buffer *buf = nullptr;
    QImage out;
    fz_var(buf);
    fz_try(ctx)
    {
        buf = pdf_load_stream(ctx, ref);
        if (buf) {
            unsigned char *data = nullptr;
            const size_t len = fz_buffer_storage(ctx, buf, &data);
            if (len > 0 && data != nullptr) {
                out = QImage::fromData(
                    QByteArray(reinterpret_cast<const char *>(data), int(len)), "PNG");
            }
        }
    }
    fz_always(ctx)
    {
        if (buf)
            fz_drop_buffer(ctx, buf);
    }
    fz_catch(ctx)
    {
        out = QImage();
    }
    return out;
}

FreeTextRender renderFreeTextImage(double w, double h, const QString &text, const QColor &color)
{
    FreeTextRender out;
    const double boxW = qMax(1.0, w);
    const double boxH = qMax(1.0, h);
    const double scale = qBound(1.5, 1600.0 / qMax(boxW, boxH), 5.0);
    const int iw = qBound(4, int(qCeil(boxW * scale)), 2400);
    const int ih = qBound(4, int(qCeil(boxH * scale)), 2400);
    QImage img(iw, ih, QImage::Format_ARGB32);
    img.fill(Qt::transparent);
    out.image = img;
    if (text.trimmed().isEmpty()) {
        out.pointSize = qBound(4.0, 12.0, 144.0);
        return out;
    }
    const double inset = 2.0 * scale;
    const double availW = qMax(1.0, iw - 2.0 * inset);
    const double availH = qMax(1.0, ih - 2.0 * inset);
    QFont font(QStringLiteral("DejaVu Sans"));
    const int flags = int(Qt::AlignLeft | Qt::TextWordWrap);
    int lo = 1;
    int hi = qMax(2, int(qCeil(availH)));
    int best = 0;
    while (lo <= hi) {
        const int mid = (lo + hi) / 2;
        font.setPixelSize(mid);
        QFontMetricsF fm(font);
        const QRectF br = fm.boundingRect(QRectF(0.0, 0.0, availW, 1.0e6), flags, text);
        if (br.width() <= availW + 0.5 && br.height() <= availH + 0.5) {
            best = mid;
            lo = mid + 1;
        } else {
            hi = mid - 1;
        }
    }
    best = qMax(1, best);
    font.setPixelSize(best);
    out.pointSize = qBound(4.0, double(best) / scale, 144.0);
    QPainter p(&img);
    p.setRenderHint(QPainter::Antialiasing, true);
    p.setRenderHint(QPainter::TextAntialiasing, true);
    p.setPen(color.isValid() ? color : QColor(0, 0, 0));
    p.setFont(font);
    p.drawText(QRectF(inset, inset, availW, availH),
               int(Qt::AlignLeft | Qt::AlignVCenter | Qt::TextWordWrap), text);
    p.end();
    out.image = img;
    return out;
}

QColor freeTextColor(fz_context *ctx, pdf_annot *annot)
{
    const char *font = "Helv";
    float size = 12.0f;
    int n = 0;
    float c[4] = {0, 0, 0, 0};
    pdf_annot_default_appearance(ctx, annot, &font, &size, &n, c);
    auto clamp = [](float v) { return double(qBound(0.0f, v, 1.0f)); };
    if (n >= 3)
        return QColor::fromRgbF(clamp(c[0]), clamp(c[1]), clamp(c[2]));
    if (n == 1)
        return QColor::fromRgbF(clamp(c[0]), clamp(c[0]), clamp(c[0]));
    return QColor(0, 0, 0);
}

void applyFreeTextAppearance(fz_context *ctx, pdf_annot *annot, const QString &text, const QColor &color)
{
    const fz_rect r = pdf_annot_rect(ctx, annot);
    const double w = qMax(1.0, double(r.x1 - r.x0));
    const double h = qMax(1.0, double(r.y1 - r.y0));
    const FreeTextRender rendered = renderFreeTextImage(w, h, text, color);
    int cn = 0;
    float col[4];
    colorToPdf(color.isValid() ? color : QColor(0, 0, 0), &cn, col);
    pdf_set_annot_default_appearance(ctx, annot, "Helv", float(rendered.pointSize), cn, col);
    pdf_set_annot_opacity(ctx, annot, 1.0f);
    pdf_set_annot_quadding(ctx, annot, 0);
    pdf_update_annot(ctx, annot);
    fz_image *fzimg = imageToFz(ctx, rendered.image);
    if (!fzimg)
        return;
    fz_display_list *list = nullptr;
    fz_device *dev = nullptr;
    fz_var(list);
    fz_var(dev);
    fz_try(ctx)
    {
        list = fz_new_display_list(ctx, fz_make_rect(0, 0, float(w), float(h)));
        dev = fz_new_list_device(ctx, list);
        const fz_matrix ctm = fz_scale(float(w), float(h));
        fz_fill_image(ctx, dev, fzimg, ctm, 1.0f, fz_default_color_params);
        fz_close_device(ctx, dev);
    }
    fz_always(ctx)
    {
        if (dev)
            fz_drop_device(ctx, dev);
        fz_drop_image(ctx, fzimg);
    }
    fz_catch(ctx)
    {
        if (list)
            fz_drop_display_list(ctx, list);
        fz_rethrow(ctx);
    }
    pdf_set_annot_appearance_from_display_list(ctx, annot, nullptr, nullptr, fz_identity, list);
    fz_drop_display_list(ctx, list);
}


} // namespace vb::documentviewer::detail
