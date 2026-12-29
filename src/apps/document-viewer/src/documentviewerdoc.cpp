#include "documentviewerdoc.h"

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

namespace {

QString caughtMessage(fz_context *ctx)
{
    const char *msg = fz_caught_message(ctx);
    return msg ? QString::fromUtf8(msg) : QStringLiteral("Unknown PDF error");
}

QString decodeXmlEntities(const QString &input)
{
    QString s = input;
    s.replace(QStringLiteral("&lt;"), QStringLiteral("<"));
    s.replace(QStringLiteral("&gt;"), QStringLiteral(">"));
    s.replace(QStringLiteral("&quot;"), QStringLiteral("\""));
    s.replace(QStringLiteral("&apos;"), QStringLiteral("'"));
    int pos = 0;
    while ((pos = s.indexOf(QStringLiteral("&#"), pos)) >= 0) {
        const int semi = s.indexOf(QLatin1Char(';'), pos + 2);
        if (semi < 0 || semi - pos > 10)
            break;
        const QString body = s.mid(pos + 2, semi - pos - 2);
        bool ok = false;
        uint parsed = 0;
        if (body.startsWith(QLatin1Char('x'), Qt::CaseInsensitive))
            parsed = body.mid(1).toUInt(&ok, 16);
        else
            parsed = body.toUInt(&ok, 10);
        const char32_t code = char32_t(parsed);
        if (!ok || code == 0 || code > 0x10ffff) {
            pos += 2;
            continue;
        }
        s.replace(pos, semi - pos + 1, QString::fromUcs4(&code, 1));
        pos += 1;
    }
    s.replace(QStringLiteral("&amp;"), QStringLiteral("&"));
    return s;
}

QString lookupMeta(fz_context *ctx, fz_document *doc, const char *key)
{
    char buf[4096];
    buf[0] = 0;
    int n = fz_lookup_metadata(ctx, doc, key, buf, sizeof(buf));
    if (n < 0)
        return QString();
    size_t len = strnlen(buf, sizeof(buf) - 1);
    return decodeXmlEntities(QString::fromUtf8(buf, int(len)));
}

QVariantList rectList(const fz_rect &r)
{
    return QVariantList{r.x0, r.y0, r.x1, r.y1};
}

QVariantList pointList(const fz_point &p)
{
    return QVariantList{p.x, p.y};
}

fz_quad makeQuad(fz_point ul, fz_point ur, fz_point ll, fz_point lr)
{
    return fz_make_quad(ul.x, ul.y, ur.x, ur.y, ll.x, ll.y, lr.x, lr.y);
}

QVariantList quadList(const fz_quad &q)
{
    return QVariantList{pointList(q.ul), pointList(q.ur), pointList(q.ll), pointList(q.lr)};
}

fz_rect normRect(fz_rect r)
{
    return fz_make_rect(qMin(r.x0, r.x1), qMin(r.y0, r.y1), qMax(r.x0, r.x1), qMax(r.y0, r.y1));
}

QColor colorFromPdf(fz_context *ctx, pdf_annot *annot)
{
    int n = 0;
    float c[4] = {0, 0, 0, 0};
    pdf_annot_color(ctx, annot, &n, c);
    auto clamp01 = [](float v) { return qBound(0.0f, v, 1.0f); };
    if (n == 1)
        return QColor::fromRgbF(clamp01(c[0]), clamp01(c[0]), clamp01(c[0]));
    if (n == 4) {
        float k = c[3];
        return QColor::fromRgbF(clamp01((1 - c[0]) * (1 - k)), clamp01((1 - c[1]) * (1 - k)),
                                clamp01((1 - c[2]) * (1 - k)));
    }
    if (n >= 3)
        return QColor::fromRgbF(clamp01(c[0]), clamp01(c[1]), clamp01(c[2]));
    return QColor(0, 0, 0);
}

void colorToPdf(const QColor &color, int *n, float out[4])
{
    QColor c = color.isValid() ? color : QColor(0, 0, 0);
    *n = 3;
    out[0] = float(c.redF());
    out[1] = float(c.greenF());
    out[2] = float(c.blueF());
    out[3] = 0;
}

// Highlight annotations otherwise get a rounded appearance from MuPDF's
// default writer. Draw the selected text rectangles ourselves so each end
// stays square, matching the text selection quads.
static std::vector<fz_rect> mergedQuadRects(fz_context *ctx, pdf_annot *annot,
                                            const fz_rect &origin)
{
    std::vector<fz_rect> out;
    const int n = pdf_annot_quad_point_count(ctx, annot);
    for (int i = 0; i < n; ++i) {
        const fz_quad q = pdf_annot_quad_point(ctx, annot, i);
        const fz_point pts[4] = {q.ul, q.ur, q.ll, q.lr};
        float x0 = 1e30f, x1 = -1e30f, y0 = 1e30f, y1 = -1e30f;
        for (int k = 0; k < 4; ++k) {
            x0 = qMin(x0, pts[k].x - origin.x0);
            x1 = qMax(x1, pts[k].x - origin.x0);
            y0 = qMin(y0, pts[k].y - origin.y0);
            y1 = qMax(y1, pts[k].y - origin.y0);
        }
        if (x1 - x0 < 0.5f || y1 - y0 < 0.5f)
            continue;
        fz_rect r = fz_make_rect(x0, y0, x1, y1);
        // Merge overlapping or touching quads on the same text line so a
        // multi-word markup is painted once instead of stacking alpha at the
        // seams.
        bool merged = true;
        while (merged) {
            merged = false;
            for (size_t j = 0; j < out.size(); ++j) {
                const fz_rect e = out[j];
                const float overlap = qMin(e.y1, r.y1) - qMax(e.y0, r.y0);
                const float minH = qMin(e.y1 - e.y0, r.y1 - r.y0);
                if (overlap > minH * 0.5f && r.x0 <= e.x1 + 1.0f && r.x1 >= e.x0 - 1.0f) {
                    r = fz_make_rect(qMin(e.x0, r.x0), qMin(e.y0, r.y0),
                                     qMax(e.x1, r.x1), qMax(e.y1, r.y1));
                    out.erase(out.begin() + long(j));
                    merged = true;
                    break;
                }
            }
        }
        out.push_back(r);
    }
    return out;
}

static void subtractCoveredRect(const fz_rect &r, const fz_rect &cover,
                                std::vector<fz_rect> *out)
{
    if (cover.x0 >= r.x1 || cover.x1 <= r.x0 || cover.y0 >= r.y1 || cover.y1 <= r.y0) {
        out->push_back(r);
        return;
    }
    if (cover.y0 > r.y0)
        out->push_back(fz_make_rect(r.x0, r.y0, r.x1, cover.y0));
    if (cover.y1 < r.y1)
        out->push_back(fz_make_rect(r.x0, cover.y1, r.x1, r.y1));
    const float my0 = qMax(r.y0, cover.y0);
    const float my1 = qMin(r.y1, cover.y1);
    if (cover.x0 > r.x0 && my1 > my0)
        out->push_back(fz_make_rect(r.x0, my0, cover.x0, my1));
    if (cover.x1 < r.x1 && my1 > my0)
        out->push_back(fz_make_rect(cover.x1, my0, r.x1, my1));
}

static fz_rect annotationQuadBounds(fz_context *ctx, pdf_annot *annot)
{
    const int n = pdf_annot_quad_point_count(ctx, annot);
    fz_rect r = fz_empty_rect;
    for (int i = 0; i < n; ++i) {
        const fz_quad q = pdf_annot_quad_point(ctx, annot, i);
        const fz_point pts[4] = {q.ul, q.ur, q.ll, q.lr};
        for (int k = 0; k < 4; ++k) {
            if (i == 0 && k == 0)
                r = fz_make_rect(pts[k].x, pts[k].y, pts[k].x, pts[k].y);
            else
                r = fz_make_rect(qMin(r.x0, pts[k].x), qMin(r.y0, pts[k].y),
                                 qMax(r.x1, pts[k].x), qMax(r.y1, pts[k].y));
        }
    }
    return r;
}

// The custom appearance is built for the exact glyph quad bounds. MuPDF's
// default update pads the annotation /Rect, which makes viewers stretch the
// appearance into that padding and visually bleed into spaces and adjacent
// punctuation. Keep /Rect equal to the raw QuadPoints bounds.
static void syncMarkupRectToQuads(fz_context *ctx, pdf_annot *annot)
{
    pdf_obj *ao = pdf_annot_obj(ctx, annot);
    pdf_obj *qp = pdf_dict_get(ctx, ao, PDF_NAME(QuadPoints));
    if (!pdf_is_array(ctx, qp))
        return;
    const int n = pdf_array_len(ctx, qp);
    if (n < 8)
        return;
    fz_rect r = fz_empty_rect;
    for (int i = 0; i + 1 < n; i += 2) {
        const float x = pdf_array_get_real(ctx, qp, i);
        const float y = pdf_array_get_real(ctx, qp, i + 1);
        if (i == 0)
            r = fz_make_rect(x, y, x, y);
        else
            r = fz_make_rect(qMin(r.x0, x), qMin(r.y0, y), qMax(r.x1, x), qMax(r.y1, y));
    }
    pdf_dict_put_rect(ctx, ao, PDF_NAME(Rect), normRect(r));
    pdf_dirty_annot(ctx, annot);
}

static void setSharpHighlightAppearance(fz_context *ctx, pdf_annot *annot)
{
    const fz_rect r = annotationQuadBounds(ctx, annot);
    const float w = r.x1 - r.x0;
    const float h = r.y1 - r.y0;
    if (w <= 0 || h <= 0)
        return;
    fz_display_list *list = fz_new_display_list(ctx, fz_make_rect(0, 0, w, h));
    fz_device *dev = nullptr;
    fz_path *path = nullptr;
    fz_var(dev);
    fz_var(path);
    fz_try(ctx)
    {
        dev = fz_new_list_device(ctx, list);
        path = fz_new_path(ctx);
        const std::vector<fz_rect> rects = mergedQuadRects(ctx, annot, r);
        for (const fz_rect &rr : rects) {
            fz_rectto(ctx, path, rr.x0, rr.y0, rr.x1, rr.y1);
        }
        const QColor c = colorFromPdf(ctx, annot);
        float col[3] = {float(c.redF()), float(c.greenF()), float(c.blueF())};
        const float alpha = qBound(0.05f, pdf_annot_opacity(ctx, annot), 1.0f);
        fz_fill_path(ctx, dev, path, 0, fz_identity, fz_device_rgb(ctx), col, alpha,
                     fz_default_color_params);
        fz_close_device(ctx, dev);
    }
    fz_always(ctx)
    {
        if (dev)
            fz_drop_device(ctx, dev);
        if (path)
            fz_drop_path(ctx, path);
    }
    fz_catch(ctx)
    {
        fz_drop_display_list(ctx, list);
        fz_rethrow(ctx);
    }
    pdf_set_annot_appearance_from_display_list(ctx, annot, nullptr, nullptr, fz_identity, list);
    syncMarkupRectToQuads(ctx, annot);
    fz_drop_display_list(ctx, list);
}

// Draw underline, strikeout and squiggly markups ourselves so the live QML
// preview and the released annotation use the same line weight, offsets and
// wave shape.
static void setTextMarkupAppearance(fz_context *ctx, pdf_annot *annot,
                                    enum pdf_annot_type type)
{
    const fz_rect r = annotationQuadBounds(ctx, annot);
    const float w = r.x1 - r.x0;
    const float h = r.y1 - r.y0;
    if (w <= 0 || h <= 0)
        return;
    fz_display_list *list = fz_new_display_list(ctx, fz_make_rect(0, 0, w, h));
    fz_device *dev = nullptr;
    fz_path *path = nullptr;
    fz_var(dev);
    fz_var(path);
    fz_try(ctx)
    {
        dev = fz_new_list_device(ctx, list);
        path = fz_new_path(ctx);
        const std::vector<fz_rect> rects = mergedQuadRects(ctx, annot, r);
        for (const fz_rect &rr : rects) {
            const float x0 = rr.x0, x1 = rr.x1, y0 = rr.y0, y1 = rr.y1;
            if (x1 - x0 < 0.5f)
                continue;
            if (type == PDF_ANNOT_SQUIGGLY) {
                const float step = 3.4f;
                const float half = step * 0.5f;
                const float amp = 1.1f;
                const float base = y1 - 1.1f;
                bool started = false;
                for (float x = x0; x <= x1 + half; x += half) {
                    const float px = qMin(x, x1);
                    const float yy = base + std::sin(((px - x0) / step) * 3.14159265358979323846f) * amp;
                    if (!started) {
                        fz_moveto(ctx, path, px, yy);
                        started = true;
                    } else {
                        fz_lineto(ctx, path, px, yy);
                    }
                    if (px >= x1)
                        break;
                }
            } else {
                const float yy = type == PDF_ANNOT_STRIKE_OUT ? (y0 + y1) * 0.5f
                                                              : y1 - 1.1f;
                fz_moveto(ctx, path, x0, yy);
                fz_lineto(ctx, path, x1, yy);
            }
        }
        const QColor c = colorFromPdf(ctx, annot);
        float col[3] = {float(c.redF()), float(c.greenF()), float(c.blueF())};
        const float alpha = qBound(0.05f, pdf_annot_opacity(ctx, annot), 1.0f);
        fz_stroke_state st = fz_default_stroke_state;
        st.linewidth = 1.0f;
        fz_stroke_path(ctx, dev, path, &st, fz_identity, fz_device_rgb(ctx), col, alpha,
                       fz_default_color_params);
        fz_close_device(ctx, dev);
    }
    fz_always(ctx)
    {
        if (dev)
            fz_drop_device(ctx, dev);
        if (path)
            fz_drop_path(ctx, path);
    }
    fz_catch(ctx)
    {
        fz_drop_display_list(ctx, list);
        fz_rethrow(ctx);
    }
    pdf_set_annot_appearance_from_display_list(ctx, annot, nullptr, nullptr, fz_identity, list);
    syncMarkupRectToQuads(ctx, annot);
    fz_drop_display_list(ctx, list);
}

static void refreshAnnotationAppearance(fz_context *ctx, pdf_annot *annot)
{
    const enum pdf_annot_type t = pdf_annot_type(ctx, annot);
    if (t == PDF_ANNOT_HIGHLIGHT) {
        setSharpHighlightAppearance(ctx, annot);
    } else if (t == PDF_ANNOT_UNDERLINE || t == PDF_ANNOT_STRIKE_OUT
               || t == PDF_ANNOT_SQUIGGLY) {
        setTextMarkupAppearance(ctx, annot, t);
    }
}

QString annotTypeName(fz_context *ctx, enum pdf_annot_type t)
{
    switch (t) {
    case PDF_ANNOT_TEXT:
        return QStringLiteral("note");
    case PDF_ANNOT_FREE_TEXT:
        return QStringLiteral("freetext");
    case PDF_ANNOT_HIGHLIGHT:
        return QStringLiteral("highlight");
    case PDF_ANNOT_UNDERLINE:
        return QStringLiteral("underline");
    case PDF_ANNOT_STRIKE_OUT:
        return QStringLiteral("strikeout");
    case PDF_ANNOT_SQUIGGLY:
        return QStringLiteral("squiggly");
    case PDF_ANNOT_INK:
        return QStringLiteral("ink");
    case PDF_ANNOT_LINE:
        return QStringLiteral("line");
    case PDF_ANNOT_SQUARE:
        return QStringLiteral("square");
    case PDF_ANNOT_CIRCLE:
        return QStringLiteral("circle");
    case PDF_ANNOT_STAMP:
        return QStringLiteral("stamp");
    case PDF_ANNOT_REDACT:
        return QStringLiteral("redact");
    default: {
        const char *s = pdf_string_from_annot_type(ctx, t);
        return s ? QString::fromLatin1(s).toLower() : QStringLiteral("annotation");
    }
    }
}

bool quadFromVariant(const QVariant &value, fz_quad *out)
{
    QVariantList l = value.toList();
    if (l.size() == 8 && !l.at(0).canConvert<QVariantList>()) {
        fz_point p[4];
        for (int i = 0; i < 4; ++i)
            p[i] = fz_make_point(float(l.at(i * 2).toDouble()), float(l.at(i * 2 + 1).toDouble()));
        *out = makeQuad(p[0], p[1], p[2], p[3]);
        return true;
    }
    if (l.size() == 4) {
        fz_point p[4];
        for (int i = 0; i < 4; ++i) {
            QVariantList pt = l.at(i).toList();
            if (pt.size() < 2)
                return false;
            p[i] = fz_make_point(float(pt.at(0).toDouble()), float(pt.at(1).toDouble()));
        }
        *out = makeQuad(p[0], p[1], p[2], p[3]);
        return true;
    }
    return false;
}

fz_quad normalizeQuad(const fz_quad &q, const fz_rect &bound)
{
    fz_quad out = q;
    out.ul.x -= bound.x0;
    out.ul.y -= bound.y0;
    out.ur.x -= bound.x0;
    out.ur.y -= bound.y0;
    out.ll.x -= bound.x0;
    out.ll.y -= bound.y0;
    out.lr.x -= bound.x0;
    out.lr.y -= bound.y0;
    return out;
}

fz_rect pdfRectToFitz(fz_rect r, const fz_matrix &inv, const fz_rect &bound)
{
    fz_rect out = fz_transform_rect(r, inv);
    out.x0 -= bound.x0;
    out.y0 -= bound.y0;
    out.x1 -= bound.x0;
    out.y1 -= bound.y0;
    return normRect(out);
}

pdf_annot *nthAnnotation(fz_context *ctx, pdf_page *page, int index, bool *found)
{
    int i = 0;
    for (pdf_annot *a = pdf_first_annot(ctx, page); a; a = pdf_next_annot(ctx, a)) {
        int t = int(pdf_annot_type(ctx, a));
        if (t == PDF_ANNOT_WIDGET || t == PDF_ANNOT_LINK)
            continue;
        if (i == index) {
            if (found)
                *found = true;
            return a;
        }
        ++i;
    }
    if (found)
        *found = false;
    return nullptr;
}

pdf_annot *nthWidget(fz_context *ctx, pdf_page *page, int index, bool *found)
{
    int i = 0;
    for (pdf_annot *w = pdf_first_widget(ctx, page); w; w = pdf_next_widget(ctx, w)) {
        if (i == index) {
            if (found)
                *found = true;
            return w;
        }
        ++i;
    }
    if (found)
        *found = false;
    return nullptr;
}

QString widgetTypeName(enum pdf_widget_type t)
{
    switch (t) {
    case PDF_WIDGET_TYPE_TEXT:
        return QStringLiteral("text");
    case PDF_WIDGET_TYPE_CHECKBOX:
        return QStringLiteral("checkbox");
    case PDF_WIDGET_TYPE_COMBOBOX:
        return QStringLiteral("combo");
    case PDF_WIDGET_TYPE_LISTBOX:
        return QStringLiteral("list");
    case PDF_WIDGET_TYPE_RADIOBUTTON:
        return QStringLiteral("radio");
    case PDF_WIDGET_TYPE_SIGNATURE:
        return QStringLiteral("signature");
    case PDF_WIDGET_TYPE_BUTTON:
        return QStringLiteral("button");
    default:
        return QStringLiteral("unknown");
    }
}

QVariantList collectOutline(fz_context *ctx, fz_document *doc, fz_outline *node)
{
    QVariantList items;
    for (fz_outline *o = node; o; o = o->next) {
        QVariantMap m;
        m.insert(QStringLiteral("title"), o->title ? decodeXmlEntities(QString::fromUtf8(o->title)) : QString());
        m.insert(QStringLiteral("uri"), o->uri ? QString::fromUtf8(o->uri) : QString());
        int pageNumber = o->page.page;
        if (doc) {
            fz_try(ctx) { pageNumber = fz_page_number_from_location(ctx, doc, o->page); }
            fz_catch(ctx) { pageNumber = o->page.page; }
        }
        m.insert(QStringLiteral("page"), pageNumber);
        m.insert(QStringLiteral("open"), bool(o->is_open));
        m.insert(QStringLiteral("flags"), int(o->flags));
        m.insert(QStringLiteral("color"), QColor(int(o->r), int(o->g), int(o->b)));
        m.insert(QStringLiteral("children"), collectOutline(ctx, doc, o->down));
        items.append(m);
    }
    return items;
}

QVariantMap annotToVariant(fz_context *ctx, pdf_annot *a, const fz_rect &bound)
{
    // Convert one MuPDF annotation into the QML-facing map. Geometry is
    // translated into the page's bound coordinate space and normalized;
    // type-specific fields (appearance, contents, colours, vertices) are
    // included only for annotation kinds that own them.
    QVariantMap m;
    enum pdf_annot_type t = pdf_annot_type(ctx, a);
    m.insert(QStringLiteral("type"), annotTypeName(ctx, t));
    fz_rect display = pdf_bound_annot(ctx, a);
    display.x0 -= bound.x0;
    display.y0 -= bound.y0;
    display.x1 -= bound.x0;
    display.y1 -= bound.y0;
    display = normRect(display);
    m.insert(QStringLiteral("rect"), rectList(display));
    if (t == PDF_ANNOT_FREE_TEXT) {
        const char *font = "Helv";
        float fsize = 12.0f;
        int fn = 0;
        float fc[4] = {0, 0, 0, 0};
        pdf_annot_default_appearance(ctx, a, &font, &fsize, &fn, fc);
        QColor fc2(0, 0, 0);
        auto cl = [](float v) { return qBound(0.0f, v, 1.0f); };
        if (fn >= 3)
            fc2 = QColor::fromRgbF(cl(fc[0]), cl(fc[1]), cl(fc[2]));
        else if (fn == 1)
            fc2 = QColor::fromRgbF(cl(fc[0]), cl(fc[0]), cl(fc[0]));
        m.insert(QStringLiteral("color"), fc2);
    } else {
        m.insert(QStringLiteral("color"), colorFromPdf(ctx, a));
    }
    m.insert(QStringLiteral("opacity"), double(pdf_annot_opacity(ctx, a)));
    double borderW = 1.0;
    if (pdf_annot_has_border(ctx, a))
        borderW = double(pdf_annot_border_width(ctx, a));
    m.insert(QStringLiteral("width"), borderW);
    const char *contents = pdf_annot_contents(ctx, a);
    QString text = contents ? QString::fromUtf8(contents) : QString();
    m.insert(QStringLiteral("text"), text);
    const char *author = pdf_annot_author(ctx, a);
    m.insert(QStringLiteral("author"), author ? QString::fromUtf8(author) : QString());
    if (pdf_annot_has_icon_name(ctx, a)) {
        const char *icon = pdf_annot_icon_name(ctx, a);
        m.insert(QStringLiteral("icon"), icon ? QString::fromUtf8(icon) : QString());
    }

    if (t == PDF_ANNOT_TEXT) {
        m.insert(QStringLiteral("icon"), QStringLiteral("Note"));
    }
    if (t == PDF_ANNOT_SQUARE) {
        pdf_obj *vb = pdf_dict_gets(ctx, pdf_annot_obj(ctx, a), "VbShape");
        if (vb && pdf_is_string(ctx, vb)) {
            const QString raw = QString::fromUtf8(pdf_to_text_string(ctx, vb));
            const QString name = raw.section(QLatin1Char('|'), 0, 0);
            if (!name.isEmpty())
                m.insert(QStringLiteral("shape"), name);
        }
    }

    int quadCount = 0;
    if (t == PDF_ANNOT_HIGHLIGHT || t == PDF_ANNOT_UNDERLINE || t == PDF_ANNOT_STRIKE_OUT ||
        t == PDF_ANNOT_SQUIGGLY || t == PDF_ANNOT_REDACT) {
        quadCount = pdf_annot_quad_point_count(ctx, a);
        QVariantList quads;
        for (int i = 0; i < quadCount; ++i) {
            fz_quad q = pdf_annot_quad_point(ctx, a, i);
            q.ul.x -= bound.x0; q.ul.y -= bound.y0;
            q.ur.x -= bound.x0; q.ur.y -= bound.y0;
            q.ll.x -= bound.x0; q.ll.y -= bound.y0;
            q.lr.x -= bound.x0; q.lr.y -= bound.y0;
            quads.append(QVariant(quadList(q)));
        }
        m.insert(QStringLiteral("quads"), quads);
    }

    if (t == PDF_ANNOT_INK && pdf_annot_ink_list_count(ctx, a) > 0) {
        QVariantList strokes;
        int sn = pdf_annot_ink_list_count(ctx, a);
        for (int s = 0; s < sn; ++s) {
            int pn = pdf_annot_ink_list_stroke_count(ctx, a, s);
            QVariantList stroke;
            for (int p = 0; p < pn; ++p) {
                fz_point pt = pdf_annot_ink_list_stroke_vertex(ctx, a, s, p);
                pt.x -= bound.x0;
                pt.y -= bound.y0;
                stroke.append(QVariant(pointList(pt)));
            }
            strokes.append(QVariant(stroke));
        }
        m.insert(QStringLiteral("strokes"), strokes);
    }

    if (t == PDF_ANNOT_LINE) {
        fz_point p0 = fz_make_point(0, 0), p1 = fz_make_point(0, 0);
        pdf_annot_line(ctx, a, &p0, &p1);
        p0.x -= bound.x0; p0.y -= bound.y0;
        p1.x -= bound.x0; p1.y -= bound.y0;
        m.insert(QStringLiteral("line"), QVariantList{p0.x, p0.y, p1.x, p1.y});
    }
    if (t == PDF_ANNOT_STAMP || t == PDF_ANNOT_INK) {
        pdf_obj *sigFlag = pdf_dict_gets(ctx, pdf_annot_obj(ctx, a), "VbSignature");
        if (sigFlag && pdf_is_string(ctx, sigFlag)) {
            const QString kind = QString::fromUtf8(pdf_to_text_string(ctx, sigFlag));
            m.insert(QStringLiteral("signature"), true);
            m.insert(QStringLiteral("signatureKind"), kind);
        }
    }
    if (t == PDF_ANNOT_STAMP) {
        pdf_obj *obj = pdf_annot_obj(ctx, a);
        pdf_obj *stampFlag = pdf_dict_gets(ctx, obj, "VbImageStamp");
        if (stampFlag && pdf_is_string(ctx, stampFlag)) {
            m.insert(QStringLiteral("imageStamp"), true);
            pdf_obj *aspectObj = pdf_dict_gets(ctx, obj, "VbImageAspect");
            if (aspectObj && pdf_is_number(ctx, aspectObj))
                m.insert(QStringLiteral("imageAspect"), double(pdf_to_real(ctx, aspectObj)));
            pdf_obj *stretchObj = pdf_dict_gets(ctx, obj, "VbImageStretch");
            const QString stretch = stretchObj && pdf_is_string(ctx, stretchObj)
                ? QString::fromUtf8(pdf_to_text_string(ctx, stretchObj)) : QStringLiteral("0");
            m.insert(QStringLiteral("imageStretch"), stretch == QStringLiteral("1"));
            pdf_obj *shadowObj = pdf_dict_gets(ctx, obj, "VbImageShadow");
            const QString shadow = shadowObj && pdf_is_string(ctx, shadowObj)
                ? QString::fromUtf8(pdf_to_text_string(ctx, shadowObj)) : QStringLiteral("0");
            m.insert(QStringLiteral("imageShadow"), shadow == QStringLiteral("1"));
        }
    }
    return m;
}

QVariantMap widgetToVariant(fz_context *ctx, pdf_annot *w, const fz_rect &bound, const fz_matrix &inv)
{
    QVariantMap m;
    enum pdf_widget_type t = pdf_widget_type(ctx, w);
    m.insert(QStringLiteral("type"), widgetTypeName(t));
    fz_rect r = pdf_bound_widget(ctx, w);
    // pdf_bound_widget reports display (fitz) coordinates.
    r.x0 -= bound.x0;
    r.y0 -= bound.y0;
    r.x1 -= bound.x0;
    r.y1 -= bound.y0;
    if (fz_is_empty_rect(r)) {
        pdf_obj *rectObj = pdf_dict_get(ctx, pdf_annot_obj(ctx, w), PDF_NAME(Rect));
        if (pdf_is_array(ctx, rectObj))
            r = pdfRectToFitz(pdf_to_rect(ctx, rectObj), inv, bound);
    }
    m.insert(QStringLiteral("rect"), rectList(normRect(r)));

    pdf_obj *fieldObj = pdf_annot_obj(ctx, w);
    char *nameUtf8 = pdf_load_field_name(ctx, fieldObj);
    QString name = nameUtf8 ? QString::fromUtf8(nameUtf8) : QString();
    if (nameUtf8)
        fz_free(ctx, nameUtf8);
    m.insert(QStringLiteral("name"), name);

    const char *val = pdf_annot_field_value(ctx, w);
    QString value = val ? QString::fromUtf8(val) : QString();
    m.insert(QStringLiteral("value"), value);
    bool checked = t == PDF_WIDGET_TYPE_CHECKBOX || t == PDF_WIDGET_TYPE_RADIOBUTTON
                       ? (!value.isEmpty() && value != QStringLiteral("Off") &&
                          value != QStringLiteral("0"))
                       : false;
    m.insert(QStringLiteral("checked"), checked);
    m.insert(QStringLiteral("readonly"),
             bool(pdf_annot_field_flags(ctx, w) & PDF_FIELD_IS_READ_ONLY));
    m.insert(QStringLiteral("multiline"),
             bool(pdf_annot_field_flags(ctx, w) & PDF_TX_FIELD_IS_MULTILINE));
    if (t == PDF_WIDGET_TYPE_COMBOBOX || t == PDF_WIDGET_TYPE_LISTBOX) {
        QVariantList options;
        int count = pdf_choice_widget_options(ctx, w, 0, nullptr);
        if (count > 0) {
            std::vector<const char *> raw(size_t(count), nullptr);
            pdf_choice_widget_options(ctx, w, 0, raw.data());
            for (int i = 0; i < count; ++i)
                options.append(raw[size_t(i)] ? QString::fromUtf8(raw[size_t(i)]) : QString());
        }
        m.insert(QStringLiteral("options"), options);
    }
    return m;
}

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

constexpr double kImageShadowPad = 0.12;
constexpr double kImageShadowRectScale = 1.0 + 2.0 * kImageShadowPad;
constexpr double kImageShadowContentScale = 1.0 / kImageShadowRectScale;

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

struct FreeTextRender
{
    QImage image;
    double pointSize = 12.0;
};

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

int pagesSubtreeCount(fz_context *ctx, pdf_obj *node)
{
    int count = pdf_dict_get_int(ctx, node, PDF_NAME(Count));
    if (count > 0)
        return count;
    pdf_obj *kids = pdf_dict_get(ctx, node, PDF_NAME(Kids));
    int n = pdf_array_len(ctx, kids);
    if (n == 0)
        return 0;
    count = 0;
    for (int i = 0; i < n; ++i) {
        pdf_obj *kid = pdf_array_get(ctx, kids, i);
        const char *type = pdf_to_name(ctx, pdf_dict_get(ctx, kid, PDF_NAME(Type)));
        if ((type && std::strcmp(type, "Pages") == 0) || pdf_dict_get(ctx, kid, PDF_NAME(Kids)))
            count += pagesSubtreeCount(ctx, kid);
        else
            count += 1;
    }
    return count;
}

bool isPagesNode(fz_context *ctx, pdf_obj *node)
{
    const char *type = pdf_to_name(ctx, pdf_dict_get(ctx, node, PDF_NAME(Type)));
    if (type && std::strcmp(type, "Pages") == 0)
        return true;
    return pdf_dict_get(ctx, node, PDF_NAME(Kids)) != nullptr;
}

void insertPageIntoSubtree(fz_context *ctx, pdf_obj *node, int k, pdf_obj *pageObj)
{
    pdf_obj *kids = pdf_dict_get(ctx, node, PDF_NAME(Kids));
    if (!pdf_is_array(ctx, kids))
        fz_throw(ctx, FZ_ERROR_FORMAT, "Page tree node has no kids");
    int n = pdf_array_len(ctx, kids);
    int base = 0;
    for (int i = 0; i < n; ++i) {
        if (k == base) {
            pdf_array_insert(ctx, kids, pageObj, i);
            pdf_dict_put(ctx, pageObj, PDF_NAME(Parent), node);
            pdf_dict_put(ctx, node, PDF_NAME(Kids), kids);
            pdf_dict_put_int(ctx, node, PDF_NAME(Count), pdf_dict_get_int(ctx, node, PDF_NAME(Count)) + 1);
            return;
        }
        pdf_obj *kid = pdf_array_get(ctx, kids, i);
        if (isPagesNode(ctx, kid)) {
            int c = pagesSubtreeCount(ctx, kid);
            if (k < base + c) {
                insertPageIntoSubtree(ctx, kid, k - base, pageObj);
                pdf_dict_put(ctx, node, PDF_NAME(Kids), kids);
                pdf_dict_put_int(ctx, node, PDF_NAME(Count), pdf_dict_get_int(ctx, node, PDF_NAME(Count)) + 1);
                return;
            }
            base += c;
        } else {
            base += 1;
        }
    }
    // Append at the very end of this node.
    pdf_array_insert(ctx, kids, pageObj, n);
    pdf_dict_put(ctx, pageObj, PDF_NAME(Parent), node);
    pdf_dict_put(ctx, node, PDF_NAME(Kids), kids);
    pdf_dict_put_int(ctx, node, PDF_NAME(Count), pdf_dict_get_int(ctx, node, PDF_NAME(Count)) + 1);
}

} // namespace

#ifdef VB_DOCUMENT_VIEWER_HAVE_OPENSSL

QString opensslErrorText()
{
    const unsigned long e = ERR_get_error();
    if (e == 0)
        return QStringLiteral("OpenSSL error");
    char buf[256];
    ERR_error_string_n(e, buf, sizeof(buf));
    return QString::fromUtf8(buf);
}

struct SigningKeyMaterial {
    X509 *cert = nullptr;
    EVP_PKEY *key = nullptr;
    STACK_OF(X509) *chain = nullptr;
};

void freeSigningKeyMaterial(SigningKeyMaterial *m)
{
    if (!m)
        return;
    if (m->chain)
        sk_X509_pop_free(m->chain, X509_free);
    if (m->key)
        EVP_PKEY_free(m->key);
    if (m->cert)
        X509_free(m->cert);
    m->chain = nullptr;
    m->key = nullptr;
    m->cert = nullptr;
}

QString certAttribute(X509 *cert, int nid)
{
    if (!cert)
        return QString();
    const X509_NAME *name = X509_get_subject_name(cert);
    if (!name)
        return QString();
    const int index = X509_NAME_get_index_by_NID(name, nid, -1);
    if (index < 0)
        return QString();
    const X509_NAME_ENTRY *entry = X509_NAME_get_entry(name, index);
    if (!entry)
        return QString();
    const ASN1_STRING *data = X509_NAME_ENTRY_get_data(entry);
    if (!data)
        return QString();
    unsigned char *utf8 = nullptr;
    const int len = ASN1_STRING_to_UTF8(&utf8, data);
    QString out;
    if (len > 0 && utf8)
        out = QString::fromUtf8(reinterpret_cast<const char *>(utf8), len);
    if (utf8)
        OPENSSL_free(utf8);
    return out;
}

QString certDisplayName(X509 *cert)
{
    const QString cn = certAttribute(cert, NID_commonName);
    const QString org = certAttribute(cert, NID_organizationName);
    const QString email = certAttribute(cert, NID_pkcs9_emailAddress);
    if (!cn.isEmpty() && !org.isEmpty())
        return cn + QStringLiteral(" (") + org + QStringLiteral(")");
    if (!cn.isEmpty())
        return cn;
    if (!email.isEmpty())
        return email;
    if (!org.isEmpty())
        return org;
    return QStringLiteral("Certificate");
}

int signerPassCallback(char *buf, int size, int rwflag, void *userdata)
{
    Q_UNUSED(rwflag);
    const QByteArray *pass = static_cast<const QByteArray *>(userdata);
    if (!pass || pass->size() >= size)
        return -1;
    memcpy(buf, pass->constData(), size_t(pass->size()));
    buf[pass->size()] = 0;
    return int(pass->size());
}

bool loadSigningKey(const QString &certPath, const QString &keyPath,
                    const QString &password, SigningKeyMaterial *out, QString *error)
{
    *out = SigningKeyMaterial{};
    ERR_clear_error();
    const QString cp = certPath.trimmed();
    if (cp.isEmpty()) {
        if (error) *error = QStringLiteral("Choose a certificate file");
        return false;
    }
    QFile cf(cp);
    if (!cf.open(QIODevice::ReadOnly)) {
        if (error) *error = QStringLiteral("Could not read certificate file");
        return false;
    }
    const QByteArray certData = cf.readAll();
    cf.close();
    if (certData.isEmpty()) {
        if (error) *error = QStringLiteral("Certificate file is empty");
        return false;
    }
    const QString lower = cp.toLower();
    const bool isP12 = lower.endsWith(QStringLiteral(".p12")) || lower.endsWith(QStringLiteral(".pfx"));
    const QByteArray passUtf8 = password.toUtf8();
    if (isP12) {
        BIO *bio = BIO_new_mem_buf(certData.constData(), certData.size());
        PKCS12 *p12 = bio ? d2i_PKCS12_bio(bio, nullptr) : nullptr;
        if (bio) BIO_free(bio);
        if (!p12) {
            if (error) *error = QStringLiteral("Could not read PKCS#12 certificate: %1").arg(opensslErrorText());
            return false;
        }
        const int ok = PKCS12_parse(p12, passUtf8.constData(), &out->key, &out->cert, &out->chain);
        PKCS12_free(p12);
        if (!ok || !out->cert || !out->key) {
            freeSigningKeyMaterial(out);
            if (error) *error = QStringLiteral("Could not unlock PKCS#12 certificate (check the password)");
            return false;
        }
    } else {
        BIO *bio = BIO_new_mem_buf(certData.constData(), certData.size());
        out->cert = bio ? PEM_read_bio_X509(bio, nullptr, nullptr, nullptr) : nullptr;
        if (bio) BIO_free(bio);
        if (!out->cert) {
            ERR_clear_error();
            bio = BIO_new_mem_buf(certData.constData(), certData.size());
            out->cert = bio ? d2i_X509_bio(bio, nullptr) : nullptr;
            if (bio) BIO_free(bio);
        }
        if (!out->cert) {
            freeSigningKeyMaterial(out);
            if (error) *error = QStringLiteral("Could not read X.509 certificate");
            return false;
        }
        const QString kp = keyPath.trimmed().isEmpty() ? cp : keyPath.trimmed();
        QFile kf(kp);
        if (!kf.open(QIODevice::ReadOnly)) {
            freeSigningKeyMaterial(out);
            if (error) *error = QStringLiteral("Could not read private key file");
            return false;
        }
        const QByteArray keyData = kf.readAll();
        kf.close();
        if (keyData.isEmpty()) {
            freeSigningKeyMaterial(out);
            if (error) *error = QStringLiteral("Private key file is empty");
            return false;
        }
        BIO *kbio = BIO_new_mem_buf(keyData.constData(), keyData.size());
        out->key = kbio ? PEM_read_bio_PrivateKey(kbio, nullptr, signerPassCallback,
                                                   const_cast<QByteArray *>(&passUtf8))
                        : nullptr;
        if (kbio) BIO_free(kbio);
        if (!out->key) {
            ERR_clear_error();
            kbio = BIO_new_mem_buf(keyData.constData(), keyData.size());
            out->key = kbio ? d2i_PrivateKey_bio(kbio, nullptr) : nullptr;
            if (kbio) BIO_free(kbio);
        }
        if (!out->key) {
            freeSigningKeyMaterial(out);
            if (error) *error = QStringLiteral("Could not unlock private key (check the password)");
            return false;
        }
    }
    if (X509_check_private_key(out->cert, out->key) != 1) {
        ERR_clear_error();
        freeSigningKeyMaterial(out);
        if (error) *error = QStringLiteral("Private key does not match the certificate");
        return false;
    }
    return true;
}

QByteArray readFzStream(fz_context *ctx, fz_stream *in)
{
    QByteArray out;
    if (!in)
        return out;
    unsigned char buf[8192];
    for (;;) {
        const size_t n = fz_read(ctx, in, buf, sizeof(buf));
        if (n == 0)
            break;
        out.append(reinterpret_cast<const char *>(buf), int(n));
    }
    return out;
}

struct OpenSslSigner {
    pdf_pkcs7_signer base{};
    int refs = 1;
    X509 *cert = nullptr;
    EVP_PKEY *key = nullptr;
    STACK_OF(X509) *chain = nullptr;
    QByteArray displayName;
};

pdf_pkcs7_signer *signerKeep(fz_context *ctx, pdf_pkcs7_signer *s)
{
    Q_UNUSED(ctx);
    auto *o = reinterpret_cast<OpenSslSigner *>(s);
    o->refs++;
    return s;
}

void signerDrop(fz_context *ctx, pdf_pkcs7_signer *s)
{
    Q_UNUSED(ctx);
    auto *o = reinterpret_cast<OpenSslSigner *>(s);
    if (--o->refs > 0)
        return;
    if (o->chain) sk_X509_pop_free(o->chain, X509_free);
    if (o->key) EVP_PKEY_free(o->key);
    if (o->cert) X509_free(o->cert);
    delete o;
}

pdf_pkcs7_distinguished_name *makeDistinguishedName(fz_context *ctx, X509 *cert,
                                                    const QByteArray &fallbackName)
{
    auto *dn = static_cast<pdf_pkcs7_distinguished_name *>(
        fz_malloc(ctx, sizeof(pdf_pkcs7_distinguished_name)));
    memset(dn, 0, sizeof(*dn));
    auto setField = [&](char **slot, const QString &value) {
        if (!value.isEmpty())
            *slot = fz_strdup(ctx, value.toUtf8().constData());
    };
    setField(&dn->cn, certAttribute(cert, NID_commonName));
    if (!dn->cn)
        setField(&dn->cn, QString::fromUtf8(fallbackName));
    setField(&dn->o, certAttribute(cert, NID_organizationName));
    setField(&dn->ou, certAttribute(cert, NID_organizationalUnitName));
    setField(&dn->email, certAttribute(cert, NID_pkcs9_emailAddress));
    setField(&dn->c, certAttribute(cert, NID_countryName));
    return dn;
}

pdf_pkcs7_distinguished_name *signerGetName(fz_context *ctx, pdf_pkcs7_signer *s)
{
    auto *o = reinterpret_cast<OpenSslSigner *>(s);
    return makeDistinguishedName(ctx, o->cert, o->displayName);
}

size_t signerMaxDigestSize(fz_context *ctx, pdf_pkcs7_signer *s)
{
    Q_UNUSED(ctx);
    Q_UNUSED(s);
    return 16384;
}

int signerCreateDigest(fz_context *ctx, pdf_pkcs7_signer *s, fz_stream *in,
                       unsigned char *digest, size_t digestLen)
{
    auto *o = reinterpret_cast<OpenSslSigner *>(s);
    const QByteArray data = readFzStream(ctx, in);
    ERR_clear_error();
    BIO *bio = nullptr;
    if (data.isEmpty())
        bio = BIO_new(BIO_s_mem());
    else
        bio = BIO_new_mem_buf(data.constData(), data.size());
    PKCS7 *p7 = bio ? PKCS7_sign(o->cert, o->key, o->chain, bio,
                                PKCS7_BINARY | PKCS7_DETACHED) : nullptr;
    if (bio) BIO_free(bio);
    if (!p7)
        return 0;
    unsigned char *der = nullptr;
    const int len = i2d_PKCS7(p7, &der);
    PKCS7_free(p7);
    if (len <= 0 || !der || size_t(len) > digestLen) {
        if (der) OPENSSL_free(der);
        return 0;
    }
    memcpy(digest, der, size_t(len));
    OPENSSL_free(der);
    return len;
}

OpenSslSigner *newOpenSslSigner(const SigningKeyMaterial &material, const QString &displayName)
{
    auto *s = new OpenSslSigner();
    s->base.keep = signerKeep;
    s->base.drop = signerDrop;
    s->base.get_signing_name = signerGetName;
    s->base.max_digest_size = signerMaxDigestSize;
    s->base.create_digest = signerCreateDigest;
    s->cert = material.cert;
    s->key = material.key;
    s->chain = material.chain;
    s->displayName = displayName.toUtf8();
    return s;
}

struct OpenSslVerifier {
    pdf_pkcs7_verifier base{};
};

void verifierDrop(fz_context *ctx, pdf_pkcs7_verifier *v)
{
    Q_UNUSED(ctx);
    delete reinterpret_cast<OpenSslVerifier *>(v);
}

pdf_signature_error verifierCheckCertificate(fz_context *ctx, pdf_pkcs7_verifier *v,
                                             unsigned char *sig, size_t len)
{
    Q_UNUSED(ctx);
    Q_UNUSED(v);
    const unsigned char *p = sig;
    PKCS7 *p7 = d2i_PKCS7(nullptr, &p, long(len));
    if (!p7)
        return PDF_SIGNATURE_ERROR_UNKNOWN;
    STACK_OF(X509) *signers = PKCS7_get0_signers(p7, nullptr, 0);
    const bool hasSigner = signers && sk_X509_num(signers) > 0;
    if (signers) sk_X509_free(signers);
    PKCS7_free(p7);
    return hasSigner ? PDF_SIGNATURE_ERROR_OKAY : PDF_SIGNATURE_ERROR_NO_CERTIFICATE;
}

pdf_signature_error verifierCheckDigest(fz_context *ctx, pdf_pkcs7_verifier *v,
                                        fz_stream *in, unsigned char *sig, size_t len)
{
    Q_UNUSED(v);
    const unsigned char *p = sig;
    PKCS7 *p7 = d2i_PKCS7(nullptr, &p, long(len));
    if (!p7)
        return PDF_SIGNATURE_ERROR_UNKNOWN;
    const QByteArray data = readFzStream(ctx, in);
    BIO *bio = data.isEmpty() ? BIO_new(BIO_s_mem())
                              : BIO_new_mem_buf(data.constData(), data.size());
    const int ok = bio ? PKCS7_verify(p7, nullptr, nullptr, bio, nullptr,
                                     PKCS7_NOVERIFY | PKCS7_BINARY)
                       : 0;
    if (bio) BIO_free(bio);
    PKCS7_free(p7);
    ERR_clear_error();
    return ok == 1 ? PDF_SIGNATURE_ERROR_OKAY : PDF_SIGNATURE_ERROR_DIGEST_FAILURE;
}

pdf_pkcs7_distinguished_name *verifierGetSignatory(fz_context *ctx, pdf_pkcs7_verifier *v,
                                                   unsigned char *sig, size_t len)
{
    Q_UNUSED(v);
    const unsigned char *p = sig;
    PKCS7 *p7 = d2i_PKCS7(nullptr, &p, long(len));
    if (!p7)
        return nullptr;
    STACK_OF(X509) *signers = PKCS7_get0_signers(p7, nullptr, 0);
    pdf_pkcs7_distinguished_name *dn = nullptr;
    if (signers && sk_X509_num(signers) > 0)
        dn = makeDistinguishedName(ctx, sk_X509_value(signers, 0), QByteArray("Signer"));
    if (signers) sk_X509_free(signers);
    PKCS7_free(p7);
    return dn;
}

#endif // VB_DOCUMENT_VIEWER_HAVE_OPENSSL

bool DocumentViewerDoc::openPathInto(const QString &path, const QString &password, bool *needsPassword,
                          QString *error, fz_document **outFzDoc, pdf_document **outDocumentViewerDoc)
{
    if (needsPassword)
        *needsPassword = false;
    error_.clear();
    if (error)
        error->clear();
    if (!ctx_) {
        error_ = QStringLiteral("MuPDF context unavailable");
        if (error)
            *error = error_;
        return false;
    }
    // Open the candidate alongside the current document so a failed open
    // (wrong password, malformed file) leaves the current document intact.
    // fz_open_document dispatches to every format MuPDF supports: PDF, XPS,
    // EPUB, FB2, CBZ, SVG, images and more.
    fz_document *d = nullptr;
    fz_var(d);
    bool needPw = false;
    bool ok = false;
    fz_try(ctx_)
    {
        QByteArray encoded = QFile::encodeName(path);
        d = fz_open_document(ctx_, encoded.constData());
        if (!d)
            fz_throw(ctx_, FZ_ERROR_FORMAT, "Could not open document");
        if (fz_needs_password(ctx_, d)) {
            if (!password.isEmpty()
                && fz_authenticate_password(ctx_, d, password.toUtf8().constData())) {
                ok = true;
            } else {
                needPw = true;
                ok = false;
            }
        } else {
            ok = true;
        }
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        if (d) {
            fz_drop_document(ctx_, d);
            d = nullptr;
        }
    }
    if (needPw) {
        if (d)
            fz_drop_document(ctx_, d);
        if (needsPassword)
            *needsPassword = true;
        return false;
    }
    if (!ok || !d) {
        if (error)
            *error = error_;
        return false;
    }
    pdf_document *pd = nullptr;
    fz_try(ctx_) { pd = pdf_specifics(ctx_, d); }
    fz_catch(ctx_) { pd = nullptr; }
    *outFzDoc = d;
    *outDocumentViewerDoc = pd;
    return true;
}

bool DocumentViewerDoc::openFile(const QString &path, const QString &password, bool *needsPassword, QString *error)
{
    invalidateTextCache();
    fz_document *d = nullptr;
    pdf_document *pd = nullptr;
    if (!openPathInto(path, password, needsPassword, error, &d, &pd))
        return false;
    if (fzDoc_)
        fz_drop_document(ctx_, fzDoc_);
    fzDoc_ = d;
    doc_ = pd;
    path_ = path;
    password_ = password;
    pendingDigitalSignature_ = false;
    return true;
}

bool DocumentViewerDoc::createBlankDocument(QString *error)
{
    invalidateTextCache();
    error_.clear();
    if (error)
        error->clear();
    if (!ctx_) {
        error_ = QStringLiteral("MuPDF context unavailable");
        if (error)
            *error = error_;
        return false;
    }
    pdf_document *d = nullptr;
    pdf_obj *page = nullptr;
    fz_var(d);
    fz_var(page);
    bool ok = false;
    fz_try(ctx_)
    {
        d = pdf_create_document(ctx_);
        fz_rect mediabox = fz_make_rect(0, 0, 595, 842);
        page = pdf_add_page(ctx_, d, mediabox, 0, nullptr, nullptr);
        pdf_insert_page(ctx_, d, -1, page);
        ok = true;
    }
    fz_always(ctx_)
    {
        if (page)
            pdf_drop_obj(ctx_, page);
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        if (d) {
            pdf_drop_document(ctx_, d);
            d = nullptr;
        }
        ok = false;
    }
    if (!ok) {
        if (error)
            *error = error_;
        return false;
    }
    if (fzDoc_)
        fz_drop_document(ctx_, fzDoc_);
    fzDoc_ = (fz_document *)d;
    doc_ = d;
    path_.clear();
    password_.clear();
    pendingDigitalSignature_ = false;
    return true;
}

void DocumentViewerDoc::close()
{
    invalidateTextCache();
    if (fzDoc_ && ctx_) {
        fz_drop_document(ctx_, fzDoc_);
        fzDoc_ = nullptr;
        doc_ = nullptr;
    }
    path_.clear();
    password_.clear();
    pendingDigitalSignature_ = false;
}

bool DocumentViewerDoc::checkEditable(QString *error)
{
    error_.clear();
    if (error)
        error->clear();
    if (!doc_) {
        error_ = QStringLiteral("No document open");
        if (error)
            *error = error_;
        return false;
    }
    return true;
}

bool DocumentViewerDoc::beginEdit(QString *error)
{
    invalidateTextCache();
    return checkEditable(error);
}

int DocumentViewerDoc::pageCount()
{
    error_.clear();
    if (!fzDoc_)
        return 0;
    int count = 0;
    fz_try(ctx_)
    {
        count = doc_ ? pdf_count_pages(ctx_, doc_) : fz_count_pages(ctx_, fzDoc_);
    }
    fz_catch(ctx_) { error_ = caughtMessage(ctx_); }
    return count;
}

QVector<DocumentViewerPageSize> DocumentViewerDoc::pageSizes()
{
    error_.clear();
    QVector<DocumentViewerPageSize> out;
    if (!fzDoc_)
        return out;
    int n = 0;
    fz_try(ctx_)
    {
        n = doc_ ? pdf_count_pages(ctx_, doc_) : fz_count_pages(ctx_, fzDoc_);
    }
    fz_catch(ctx_) { error_ = caughtMessage(ctx_); return out; }
    out.reserve(n);
    for (int i = 0; i < n; ++i) {
        DocumentViewerPageSize size;
        fz_try(ctx_)
        {
            if (doc_) {
                pdf_page *pg = pdf_load_page(ctx_, doc_, i);
                if (pg) {
                    fz_rect b = pdf_bound_page(ctx_, pg, FZ_CROP_BOX);
                    size.width = b.x1 - b.x0;
                    size.height = b.y1 - b.y0;
                    pdf_drop_page(ctx_, pg);
                }
            } else {
                fz_page *pg = fz_load_page(ctx_, fzDoc_, i);
                if (pg) {
                    fz_rect b = fz_bound_page(ctx_, pg);
                    size.width = b.x1 - b.x0;
                    size.height = b.y1 - b.y0;
                    fz_drop_page(ctx_, pg);
                }
            }
        }
        fz_catch(ctx_)
        {
            (void)ctx_;
            // Leave default size for unreadable pages so page count stays stable.
        }
        out.append(size);
    }
    return out;
}

QVariantMap DocumentViewerDoc::metadata()
{
    error_.clear();
    QVariantMap m;
    if (!fzDoc_)
        return m;
    fz_try(ctx_)
    {
        fz_document *d = fzDoc_;
        m.insert(QStringLiteral("isPdf"), doc_ != nullptr);
        m.insert(QStringLiteral("format"), lookupMeta(ctx_, d, "format"));
        m.insert(QStringLiteral("encryption"), lookupMeta(ctx_, d, "encryption"));
        m.insert(QStringLiteral("title"), lookupMeta(ctx_, d, "info:Title"));
        m.insert(QStringLiteral("author"), lookupMeta(ctx_, d, "info:Author"));
        m.insert(QStringLiteral("subject"), lookupMeta(ctx_, d, "info:Subject"));
        m.insert(QStringLiteral("keywords"), lookupMeta(ctx_, d, "info:Keywords"));
        m.insert(QStringLiteral("creator"), lookupMeta(ctx_, d, "info:Creator"));
        m.insert(QStringLiteral("producer"), lookupMeta(ctx_, d, "info:Producer"));
        m.insert(QStringLiteral("creationDate"), lookupMeta(ctx_, d, "info:CreationDate"));
        m.insert(QStringLiteral("modDate"), lookupMeta(ctx_, d, "info:ModDate"));
        m.insert(QStringLiteral("pageCount"), doc_ ? pdf_count_pages(ctx_, doc_) : fz_count_pages(ctx_, d));
        m.insert(QStringLiteral("canEdit"), doc_ && bool(pdf_has_permission(ctx_, doc_, FZ_PERMISSION_EDIT)));
        m.insert(QStringLiteral("canAnnotate"), doc_ && bool(pdf_has_permission(ctx_, doc_, FZ_PERMISSION_ANNOTATE)));
        m.insert(QStringLiteral("canForm"), doc_ && bool(pdf_has_permission(ctx_, doc_, FZ_PERMISSION_FORM)));
    }
    fz_catch(ctx_) { error_ = caughtMessage(ctx_); }
    return m;
}

bool DocumentViewerDoc::setMetadata(const QVariantMap &fields, QString *error)
{
    if (!checkEditable(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_obj *trailer = pdf_trailer(ctx_, doc_);
        pdf_obj *info = pdf_dict_get(ctx_, trailer, PDF_NAME(Info));
        if (!info) {
            info = pdf_dict_put_dict(ctx_, trailer, PDF_NAME(Info), 8);
        }
        auto setStr = [&](pdf_obj *key, const char *field) {
            if (!fields.contains(QString::fromLatin1(field)))
                return;
            pdf_dict_put_text_string(ctx_, info, key, fields.value(QString::fromLatin1(field)).toString().toUtf8().constData());
        };
        setStr(PDF_NAME(Title), "title");
        setStr(PDF_NAME(Author), "author");
        setStr(PDF_NAME(Subject), "subject");
        setStr(PDF_NAME(Keywords), "keywords");
        setStr(PDF_NAME(Creator), "creator");
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

QVariantList DocumentViewerDoc::outline(QString *error)
{
    error_.clear();
    QVariantList result;
    if (!fzDoc_)
        return result;
    fz_outline *root = nullptr;
    fz_var(root);
    fz_try(ctx_)
    {
        root = fz_load_outline(ctx_, fzDoc_);
        result = collectOutline(ctx_, fzDoc_, root);
    }
    fz_always(ctx_) { fz_drop_outline(ctx_, root); }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        if (error)
            *error = error_;
        result.clear();
    }
    return result;
}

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

static int countStextChars(fz_stext_page *st)
{
    int chars = 0;
    if (!st)
        return 0;
    for (fz_stext_block *b = st->first_block; b; b = b->next) {
        if (b->type != FZ_STEXT_BLOCK_TEXT)
            continue;
        for (fz_stext_line *l = b->u.t.first_line; l; l = l->next) {
            for (fz_stext_char *c = l->first_char; c; c = c->next) {
                if (c->c > 32)
                    ++chars;
            }
        }
    }
    return chars;
}

struct OcrLanguageData {
    QStringList searched;
    QStringList dirs;
    QStringList languages;
    QHash<QString, QString> languageDirs;
    QString defaultLanguage;
    QString envPrefix;
};

static void addTessdataCandidate(QStringList *candidates, const QString &dir)
{
    if (dir.isEmpty())
        return;
    const QString clean = QDir::cleanPath(dir);
    if (!candidates->contains(clean))
        candidates->append(clean);
}

// System Tesseract language data only: no language files are bundled in the
// repository or the application bundle. Arch packages install them into
// /usr/share/tessdata; TESSDATA_PREFIX and the XDG data directories are also
// honored so local and per-user installations work.
static OcrLanguageData collectOcrLanguages()
{
    OcrLanguageData data;
    QStringList candidates;
    const QByteArray env = qgetenv("TESSDATA_PREFIX");
    if (!env.isEmpty()) {
        data.envPrefix = QFile::decodeName(env);
        addTessdataCandidate(&candidates, data.envPrefix);
        addTessdataCandidate(&candidates, QDir(data.envPrefix).filePath(QStringLiteral("tessdata")));
    }
    const QString userData = QStandardPaths::writableLocation(QStandardPaths::GenericDataLocation);
    if (!userData.isEmpty())
        addTessdataCandidate(&candidates, QDir(userData).filePath(QStringLiteral("tessdata")));
    const QStringList dataDirs = QStandardPaths::standardLocations(QStandardPaths::GenericDataLocation);
    for (const QString &dataDir : dataDirs)
        addTessdataCandidate(&candidates, QDir(dataDir).filePath(QStringLiteral("tessdata")));
    addTessdataCandidate(&candidates, QStringLiteral("/usr/local/share/tessdata"));
    addTessdataCandidate(&candidates, QStringLiteral("/usr/share/tessdata"));
    data.searched = candidates;

    const QString suffix = QStringLiteral(".traineddata");
    for (const QString &dir : candidates) {
        const QDir qdir(dir);
        if (!qdir.exists())
            continue;
        const QStringList files = qdir.entryList(QStringList() << QStringLiteral("*.traineddata"),
                                                 QDir::Files | QDir::Readable, QDir::Name);
        bool contributed = false;
        for (const QString &file : files) {
            const QString code = file.left(file.size() - suffix.size());
            if (code.isEmpty() || code == QLatin1String("osd") || code == QLatin1String("equ"))
                continue;
            if (!data.languageDirs.contains(code)) {
                data.languageDirs.insert(code, dir);
                data.languages.append(code);
                contributed = true;
            }
        }
        if (contributed && !data.dirs.contains(dir))
            data.dirs.append(dir);
    }
    data.languages.sort();
    if (data.languageDirs.contains(QStringLiteral("eng")))
        data.defaultLanguage = QStringLiteral("eng");
    else if (!data.languages.isEmpty())
        data.defaultLanguage = data.languages.first();
    return data;
}

QVariantMap DocumentViewerDoc::ocrInfo()
{
    const OcrLanguageData data = collectOcrLanguages();
    QVariantMap info;
    info.insert(QStringLiteral("available"), !data.languages.isEmpty());
    info.insert(QStringLiteral("languages"), data.languages);
    info.insert(QStringLiteral("defaultLanguage"), data.defaultLanguage);
    info.insert(QStringLiteral("dirs"), data.dirs);
    info.insert(QStringLiteral("searched"), data.searched);
    info.insert(QStringLiteral("envPrefix"), data.envPrefix);
    return info;
}

QVariantMap DocumentViewerDoc::ocrDiagnostics()
{
    const OcrLanguageData data = collectOcrLanguages();
    const bool available = !data.languages.isEmpty();

    QVariantMap check;
    check.insert(QStringLiteral("id"), QStringLiteral("ocr-language-data"));
    check.insert(QStringLiteral("category"), QStringLiteral("ocr"));
    check.insert(QStringLiteral("description"), QStringLiteral("Tesseract OCR language data"));
    check.insert(QStringLiteral("optional"), true);
    QVariantList details;
    QString impact;
    QString resolution;
    if (available) {
        check.insert(QStringLiteral("state"), QStringLiteral("healthy"));
        check.insert(QStringLiteral("cause"), QString());
        check.insert(QStringLiteral("message"), QStringLiteral("OCR language data is available."));
        details.append(QStringLiteral("Installed languages: %1")
                           .arg(data.languages.join(QStringLiteral(", "))));
        if (!data.dirs.isEmpty()) {
            details.append(data.dirs.size() == 1
                    ? QStringLiteral("Data directory: %1").arg(data.dirs.first())
                    : QStringLiteral("Data directories: %1")
                          .arg(data.dirs.join(QStringLiteral(", "))));
        }
        if (!data.envPrefix.isEmpty())
            details.append(QStringLiteral("TESSDATA_PREFIX: %1").arg(data.envPrefix));
    } else {
        check.insert(QStringLiteral("state"), QStringLiteral("missing"));
        check.insert(QStringLiteral("cause"), QStringLiteral("missing-dependency"));
        check.insert(QStringLiteral("message"), QStringLiteral("No OCR language data is installed."));
        details.append(QStringLiteral("Looked in: %1")
                           .arg(data.searched.join(QStringLiteral(", "))));
        impact = QStringLiteral("Recognize text (OCR) is unavailable. Text selection in PDFs "
                                "that already have a text layer still works.");
        resolution = QStringLiteral("Install an OCR language package from the Arch repositories, "
                                    "for example tesseract-data-eng, then choose Recheck.");
    }
    check.insert(QStringLiteral("details"), details);
    if (!impact.isEmpty())
        check.insert(QStringLiteral("impact"), impact);
    if (!resolution.isEmpty())
        check.insert(QStringLiteral("resolution"), resolution);

    QVariantList checks;
    checks.append(check);
    QVariantMap group;
    group.insert(QStringLiteral("id"), QStringLiteral("ocr"));
    group.insert(QStringLiteral("title"), QStringLiteral("OCR"));
    group.insert(QStringLiteral("checks"), checks);
    QVariantList groups;
    groups.append(group);

    QVariantMap counts;
    counts.insert(available ? QStringLiteral("healthy") : QStringLiteral("missing"), 1);
    QVariantMap summary;
    summary.insert(QStringLiteral("state"), available ? QStringLiteral("healthy")
                                                      : QStringLiteral("degraded"));
    summary.insert(QStringLiteral("total"), 1);
    summary.insert(QStringLiteral("counts"), counts);

    QVariantMap out;
    out.insert(QStringLiteral("available"), available);
    out.insert(QStringLiteral("languages"), data.languages);
    out.insert(QStringLiteral("defaultLanguage"), data.defaultLanguage);
    out.insert(QStringLiteral("dirs"), data.dirs);
    out.insert(QStringLiteral("searched"), data.searched);
    out.insert(QStringLiteral("groups"), groups);
    out.insert(QStringLiteral("summary"), summary);
    return out;
}

void *DocumentViewerDoc::ensureTextPage(int page, double *x0, double *y0, QString *error)
{
    if (!fzDoc_ || !ctx_) {
        error_ = QStringLiteral("No document open");
        if (error)
            *error = error_;
        return nullptr;
    }
    // Pages recognized on request are served from the OCR cache so later
    // selection and search reuse them without rerunning OCR.
    const auto ocrIt = ocrPages_.constFind(page);
    if (ocrIt != ocrPages_.constEnd() && ocrIt.value()) {
        // ocrPages_ owns fz_stext_page pointers.
        if (textCache_ || (selectionCache_ && textCachePage_ != page))
            resetPageTextCache();
        textCachePage_ = page;
        const QPair<double, double> origin = ocrOrigins_.value(page, qMakePair(0.0, 0.0));
        textCacheX0_ = origin.first;
        textCacheY0_ = origin.second;
        if (x0)
            *x0 = textCacheX0_;
        if (y0)
            *y0 = textCacheY0_;
        return ocrIt.value();
    }
    if (textCache_ && textCachePage_ == page) {
        if (x0)
            *x0 = textCacheX0_;
        if (y0)
            *y0 = textCacheY0_;
        return textCache_;
    }
    fz_page *pg = nullptr;
    pdf_page *ppg = nullptr;
    fz_stext_page *st = nullptr;
    fz_rect bound = fz_empty_rect;
    fz_var(pg);
    fz_var(ppg);
    fz_var(st);
    QString textError;
    bool failed = false;
    fz_try(ctx_)
    {
        if (doc_) {
            ppg = pdf_load_page(ctx_, doc_, page);
            pg = (fz_page *)ppg;
            if (!pg)
                fz_throw(ctx_, FZ_ERROR_FORMAT, "Page %d not found", page);
            bound = pdf_bound_page(ctx_, ppg, FZ_CROP_BOX);
        } else {
            pg = fz_load_page(ctx_, fzDoc_, page);
            if (!pg)
                fz_throw(ctx_, FZ_ERROR_FORMAT, "Page %d not found", page);
            bound = normRect(fz_bound_page(ctx_, pg));
        }
        st = fz_new_stext_page_from_page(ctx_, pg, nullptr);
        if (!st)
            fz_throw(ctx_, FZ_ERROR_FORMAT, "Could not read page text");
    }
    fz_always(ctx_)
    {
        if (ppg)
            pdf_drop_page(ctx_, ppg);
        else if (pg)
            fz_drop_page(ctx_, pg);
    }
    fz_catch(ctx_)
    {
        textError = caughtMessage(ctx_);
        failed = true;
        if (st) {
            fz_drop_stext_page(ctx_, st);
            st = nullptr;
        }
    }
    if (failed) {
        error_ = textError;
        if (error)
            *error = error_;
        return nullptr;
    }
    resetPageTextCache();
    textCache_ = st;
    textCachePage_ = page;
    textCacheX0_ = bound.x0;
    textCacheY0_ = bound.y0;
    if (x0)
        *x0 = bound.x0;
    if (y0)
        *y0 = bound.y0;
    return textCache_;
}

bool DocumentViewerDoc::ocrPage(int page, QString *error)
{
    return ocrPage(page, QString(), error);
}

bool DocumentViewerDoc::ocrPage(int page, const QString &language, QString *error)
{
    error_.clear();
    if (error)
        error->clear();
    if (!fzDoc_ || !ctx_) {
        error_ = QStringLiteral("No document open");
        if (error)
            *error = error_;
        return false;
    }
    const OcrLanguageData installed = collectOcrLanguages();
    if (installed.languages.isEmpty()) {
        error_ = QStringLiteral("No OCR language data is installed. Install an OCR language "
                                "package such as tesseract-data-eng.");
        if (error)
            *error = error_;
        return false;
    }
    QString code = language.trimmed();
    if (code.isEmpty() || !installed.languageDirs.contains(code))
        code = installed.defaultLanguage;
    const QString tessDir = installed.languageDirs.value(code);
    const QByteArray langBytes = code.toUtf8();
    const QByteArray dirBytes = QFile::encodeName(tessDir);
    fz_page *pg = nullptr;
    pdf_page *ppg = nullptr;
    fz_stext_page *ocrOut = nullptr;
    fz_stext_page *plain = nullptr;
    fz_device *sd = nullptr;
    fz_device *od = nullptr;
    fz_rect bound = fz_empty_rect;
    fz_var(pg);
    fz_var(ppg);
    fz_var(ocrOut);
    fz_var(plain);
    fz_var(sd);
    fz_var(od);
    bool ok = false;
    QString ocrError;
    fz_try(ctx_)
    {
        if (doc_) {
            ppg = pdf_load_page(ctx_, doc_, page);
            pg = (fz_page *)ppg;
            if (!pg)
                fz_throw(ctx_, FZ_ERROR_FORMAT, "Page %d not found", page);
            bound = pdf_bound_page(ctx_, ppg, FZ_CROP_BOX);
        } else {
            pg = fz_load_page(ctx_, fzDoc_, page);
            if (!pg)
                fz_throw(ctx_, FZ_ERROR_FORMAT, "Page %d not found", page);
            bound = normRect(fz_bound_page(ctx_, pg));
        }
        ocrOut = fz_new_stext_page(ctx_, bound);
        fz_stext_options opts = {};
        sd = fz_new_stext_device(ctx_, ocrOut, &opts);
        od = fz_new_ocr_device(ctx_, sd, fz_identity, bound, 0, langBytes.constData(),
                               dirBytes.constData(), nullptr, nullptr);
        if (!od)
            fz_throw(ctx_, FZ_ERROR_FORMAT, "OCR engine is unavailable");
        fz_run_page(ctx_, pg, od, fz_identity, nullptr);
        fz_close_device(ctx_, od);
        fz_drop_device(ctx_, od);
        od = nullptr;
        fz_close_device(ctx_, sd);
        fz_drop_device(ctx_, sd);
        sd = nullptr;
        plain = fz_new_stext_page_from_page(ctx_, pg, nullptr);
        const int ocrChars = countStextChars(ocrOut);
        const int plainChars = plain ? countStextChars(plain) : 0;
        if (ocrChars == 0)
            fz_throw(ctx_, FZ_ERROR_FORMAT, "No text recognized");
        if (ocrChars > plainChars || plainChars == 0) {
            fz_stext_page *old = static_cast<fz_stext_page *>(ocrPages_.value(page, nullptr));
            ocrPages_.insert(page, ocrOut);
            ocrOrigins_.insert(page, qMakePair(double(bound.x0), double(bound.y0)));
            ocrOut = nullptr; // owned by ocrPages_
            if (old)
                fz_drop_stext_page(ctx_, old);
        }
        ok = true;
    }
    fz_always(ctx_)
    {
        if (od)
            fz_drop_device(ctx_, od);
        if (sd)
            fz_drop_device(ctx_, sd);
        if (ocrOut)
            fz_drop_stext_page(ctx_, ocrOut);
        if (plain)
            fz_drop_stext_page(ctx_, plain);
        if (ppg)
            pdf_drop_page(ctx_, ppg);
        else if (pg)
            fz_drop_page(ctx_, pg);
    }
    fz_catch(ctx_)
    {
        ocrError = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok) {
        error_ = ocrError;
        if (error)
            *error = error_;
        return false;
    }
    // Drop the transient page text cache so selection and search pick up the
    // recognized text on their next call.
    resetPageTextCache();
    return true;
}

static bool selectionWordChar(int c)
{
    if (c <= 0)
        return false;
    if (c > 0xFFFF)
        return true;
    const QChar ch = QChar(ushort(c));
    return ch.isLetterOrNumber() || c == '_' || c == '\'';
}

static QString selectionCharText(int c)
{
    if (c <= 0)
        return QString();
    if (c <= 0xFFFF)
        return QString(QChar(ushort(c)));
    const char32_t cp = char32_t(c);
    return QString::fromUcs4(&cp, 1);
}

// Geometry-based text selection over the page's structured text. Endpoints
// are placed by line and horizontal character boundary instead of MuPDF's
// distance snapping, so dragging between lines in one column never jumps to
// another line or column.
struct SelectionText {
    struct Item {
        int c = 0;
        fz_rect box = fz_empty_rect;
        fz_rect nbox = fz_empty_rect;
        int line = 0;
    };
    struct Line {
        int start = 0;
        int count = 0;
        fz_rect box = fz_empty_rect;
        int column = -1;
    };
    std::vector<Item> chars;
    std::vector<Line> lines;

    void build(fz_stext_page *st, const fz_rect &bound)
    {
        chars.clear();
        lines.clear();
        if (!st)
            return;
        struct RawLine {
            std::vector<Item> items;
            fz_rect box = fz_empty_rect;
        };
        std::vector<RawLine> raw;
        for (fz_stext_block *b = st->first_block; b; b = b->next) {
            if (b->type != FZ_STEXT_BLOCK_TEXT)
                continue;
            for (fz_stext_line *l = b->u.t.first_line; l; l = l->next) {
                RawLine rl;
                for (fz_stext_char *ch = l->first_char; ch; ch = ch->next) {
                    fz_rect r = fz_rect_from_quad(ch->quad);
                    r = fz_make_rect(qMin(r.x0, r.x1), qMin(r.y0, r.y1),
                                     qMax(r.x0, r.x1), qMax(r.y0, r.y1));
                    Item it;
                    it.c = ch->c;
                    it.box = r;
                    // Tighten markup/selection height around the baseline and
                    // font size rather than the full ascender-to-descender
                    // line box, so highlights on adjacent lines stay separate
                    // and hug the visible text.
                    fz_rect tight = r;
                    if (ch->size > 0.5f && r.y1 - r.y0 > r.x1 - r.x0) {
                        const float base = ch->origin.y;
                        if (base > r.y0 && base < r.y1) {
                            const float top = base - 0.85f * ch->size;
                            const float bot = base + 0.28f * ch->size;
                            if (top < bot) {
                                tight.y0 = qMax(r.y0, top);
                                tight.y1 = qMin(r.y1, bot);
                            }
                        }
                    }
                    it.nbox = fz_make_rect(tight.x0 - bound.x0, tight.y0 - bound.y0,
                                           tight.x1 - bound.x0, tight.y1 - bound.y0);
                    rl.items.push_back(it);
                    if (rl.items.size() == 1)
                        rl.box = r;
                    else
                        rl.box = fz_make_rect(qMin(rl.box.x0, r.x0), qMin(rl.box.y0, r.y0),
                                              qMax(rl.box.x1, r.x1), qMax(rl.box.y1, r.y1));
                }
                if (!rl.items.empty())
                    raw.push_back(std::move(rl));
            }
        }
        if (raw.empty())
            return;

        // Find a wide vertical gutter to tell two-column pages apart. A
        // visual-order rebuild keeps selection inside the column the drag
        // started in instead of jumping through the document's content order.
        struct Span { float x0; float x1; };
        std::vector<Span> spans;
        float minRawX0 = 1e30f;
        float maxRawX1 = -1e30f;
        for (const RawLine &rl : raw) {
            minRawX0 = qMin(minRawX0, rl.box.x0);
            maxRawX1 = qMax(maxRawX1, rl.box.x1);
        }
        const float contentW = qMax(1.0f, maxRawX1 - minRawX0);
        // Ignore full-width headings and running headers when looking for a
        // column gutter: a column line stays below roughly half the content
        // width plus the gutter, while a spanning line crosses both columns.
        for (const RawLine &rl : raw) {
            const float rw = rl.box.x1 - rl.box.x0;
            if (rw > 1.0f && rw <= contentW * 0.58f)
                spans.push_back({rl.box.x0, rl.box.x1});
        }
        float split = -1.0f;
        float bestGap = 0.0f;
        if (spans.size() >= 4) {
            std::sort(spans.begin(), spans.end(), [](const Span &a, const Span &b) {
                return a.x0 < b.x0;
            });
            float curEnd = spans.front().x1;
            for (size_t i = 1; i < spans.size(); ++i) {
                if (spans[i].x0 > curEnd + 1.0f) {
                    const float gap = spans[i].x0 - curEnd;
                    if (gap > bestGap) {
                        bestGap = gap;
                        split = (curEnd + spans[i].x0) * 0.5f;
                    }
                }
                curEnd = qMax(curEnd, spans[i].x1);
            }
        }
        int leftCount = 0;
        int rightCount = 0;
        if (split > 0.0f) {
            for (const RawLine &rl : raw) {
                if (rl.box.x1 <= split + 2.0f)
                    ++leftCount;
                else if (rl.box.x0 >= split - 2.0f)
                    ++rightCount;
            }
        }
        const bool twoColumn = split > 0.0f && bestGap >= 24.0f
            && leftCount >= 2 && rightCount >= 2;
        std::vector<size_t> order;
        order.reserve(raw.size());
        if (!twoColumn) {
            for (size_t i = 0; i < raw.size(); ++i)
                order.push_back(i);
            std::sort(order.begin(), order.end(), [&](size_t a, size_t b) {
                const float ay = raw[a].box.y0, by = raw[b].box.y0;
                if (qAbs(ay - by) > 0.5f)
                    return ay < by;
                return raw[a].box.x0 < raw[b].box.x0;
            });
        } else {
            struct Band { float y0; float y1; std::vector<size_t> items; };
            std::vector<size_t> left, right, spanning;
            for (size_t i = 0; i < raw.size(); ++i) {
                const fz_rect &b = raw[i].box;
                if (b.x0 < split - 2.0f && b.x1 > split + 2.0f)
                    spanning.push_back(i);
                else if (b.x1 <= split + 2.0f)
                    left.push_back(i);
                else
                    right.push_back(i);
            }
            auto byY = [&](size_t a, size_t b) {
                const float ay = raw[a].box.y0, by = raw[b].box.y0;
                if (qAbs(ay - by) > 0.5f)
                    return ay < by;
                return raw[a].box.x0 < raw[b].box.x0;
            };
            auto byY2 = [&](size_t a, size_t b) {
                const float ay = (raw[a].box.y0 + raw[a].box.y1) * 0.5f;
                const float by = (raw[b].box.y0 + raw[b].box.y1) * 0.5f;
                if (qAbs(ay - by) > 0.5f)
                    return ay < by;
                return raw[a].box.x0 < raw[b].box.x0;
            };
            std::sort(spanning.begin(), spanning.end(), byY);
            std::sort(left.begin(), left.end(), byY2);
            std::sort(right.begin(), right.end(), byY2);
            float top = -1e30f;
            size_t leftAt = 0, rightAt = 0;
            for (size_t si = 0; si < spanning.size(); ++si) {
                const float edge = raw[spanning[si]].box.y0;
                while (leftAt < left.size() && raw[left[leftAt]].box.y0 < edge)
                    order.push_back(left[leftAt++]);
                while (rightAt < right.size() && raw[right[rightAt]].box.y0 < edge)
                    order.push_back(right[rightAt++]);
                const float spanBottom = raw[spanning[si]].box.y1;
                order.push_back(spanning[si]);
                top = spanBottom;
                Q_UNUSED(top);
            }
            while (leftAt < left.size())
                order.push_back(left[leftAt++]);
            while (rightAt < right.size())
                order.push_back(right[rightAt++]);
            // Bands before a spanning line may have mixed tall lines with a
            // top above the divider; the pass above is already stable because
            // lines are sorted by their vertical centre.
        }
        int lineIndex = 0;
        for (size_t idx : order) {
            const RawLine &rl = raw[idx];
            Line ln;
            ln.start = int(chars.size());
            ln.count = int(rl.items.size());
            ln.box = rl.box;
            if (twoColumn) {
                if (rl.box.x0 < split - 2.0f && rl.box.x1 > split + 2.0f)
                    ln.column = -1;
                else if (rl.box.x1 <= split + 2.0f)
                    ln.column = 0;
                else
                    ln.column = 1;
            }
            for (Item it : rl.items) {
                it.line = lineIndex;
                chars.push_back(it);
            }
            lines.push_back(ln);
            ++lineIndex;
        }
    }

    int lineAt(fz_point p) const
    {
        if (lines.empty())
            return -1;
        float minDy = 1e30f;
        for (const Line &ln : lines) {
            float dy = 0.f;
            if (p.y < ln.box.y0)
                dy = ln.box.y0 - p.y;
            else if (p.y > ln.box.y1)
                dy = p.y - ln.box.y1;
            if (dy < minDy)
                minDy = dy;
        }
        int best = -1;
        float bestDx = 1e30f;
        float bestCenter = 1e30f;
        const float tol = 1.0f;
        for (int i = 0; i < int(lines.size()); ++i) {
            const Line &ln = lines[size_t(i)];
            float dy = 0.f;
            if (p.y < ln.box.y0)
                dy = ln.box.y0 - p.y;
            else if (p.y > ln.box.y1)
                dy = p.y - ln.box.y1;
            if (dy > minDy + tol)
                continue;
            // The horizontal distance separates parallel columns whose lines
            // share the same vertical band.
            float dx = 0.f;
            if (p.x < ln.box.x0)
                dx = ln.box.x0 - p.x;
            else if (p.x > ln.box.x1)
                dx = p.x - ln.box.x1;
            const float cy = (ln.box.y0 + ln.box.y1) * 0.5f;
            const float dc = qAbs(p.y - cy);
            if (dx < bestDx - 0.01f || (qAbs(dx - bestDx) <= 0.01f && dc < bestCenter)) {
                best = i;
                bestDx = dx;
                bestCenter = dc;
            }
        }
        return best < 0 ? int(lines.size()) - 1 : best;
    }

    // Index of the character cell containing x, clamped to the line. Drag
    // endpoints use the actual character under the pointer so selecting from
    // one letter to another includes exactly those characters.
    int charIndexInLine(int li, float x) const
    {
        if (li < 0 || li >= int(lines.size()))
            return 0;
        const Line &ln = lines[size_t(li)];
        if (ln.count <= 0)
            return 0;
        int best = 0;
        float bestDist = 1e30f;
        for (int i = 0; i < ln.count; ++i) {
            const Item &it = chars[size_t(ln.start + i)];
            if (x >= it.box.x0 && x <= it.box.x1)
                return i;
            const float dx = x < it.box.x0 ? it.box.x0 - x : x - it.box.x1;
            if (dx < bestDist) {
                bestDist = dx;
                best = i;
            }
        }
        return best;
    }

    static bool gapChar(int c)
    {
        return c <= 32 || (c <= 0xFFFF && QChar(ushort(c)).isSpace());
    }

    void selectRange(int lo, int hi, QVariantList *quads, QVariantList *rects,
                     QString *text) const
    {
        const int n = int(chars.size());
        lo = qBound(0, lo, n);
        hi = qBound(lo, hi, n);
        int i = lo;
        while (i < hi) {
            const int line = chars[size_t(i)].line;
            int j = i;
            fz_rect run = fz_empty_rect;
            bool hasRun = false;
            auto flushRun = [&]() {
                if (!hasRun)
                    return;
                const fz_quad q = makeQuad(fz_make_point(run.x0, run.y0), fz_make_point(run.x1, run.y0),
                                           fz_make_point(run.x0, run.y1), fz_make_point(run.x1, run.y1));
                if (quads)
                    quads->append(QVariant(quadList(q)));
                if (rects)
                    rects->append(QVariant(rectList(run)));
                hasRun = false;
                run = fz_empty_rect;
            };
            for (; j < hi && chars[size_t(j)].line == line; ++j) {
                const Item &it = chars[size_t(j)];
                if (text)
                    text->append(selectionCharText(it.c));
                if (gapChar(it.c))
                {
                    flushRun();
                    continue;
                }
                const fz_rect &b = it.nbox;
                if (hasRun) {
                    const float h = qMax(1.0f, run.y1 - run.y0);
                    const float gap = b.x0 - run.x1;
                    // A gap without a space character (some PDFs position words
                    // by advance only) also ends a highlight run.
                    if (gap > qMax(1.5f, h * 0.22f))
                        flushRun();
                }
                if (!hasRun) {
                    run = b;
                    hasRun = true;
                } else {
                    run = fz_make_rect(qMin(run.x0, b.x0), qMin(run.y0, b.y0),
                                       qMax(run.x1, b.x1), qMax(run.y1, b.y1));
                }
            }
            flushRun();
            if (j < hi && text)
                text->append(QLatin1Char('\n'));
            i = j;
        }
    }

    QVariantMap between(fz_point a, fz_point b) const
    {
        QVariantMap result;
        if (chars.empty())
            return result;
        int la = lineAt(a);
        int lb = lineAt(b);
        if (la < 0 || lb < 0)
            return result;
        // A drag across the gutter stays in the column where it started
        // instead of sweeping through the opposite column. The endpoint is
        // projected onto the nearest line of that column.
        bool crossClamped = false;
        if (lines[size_t(la)].column >= 0 && lines[size_t(lb)].column >= 0
            && lines[size_t(la)].column != lines[size_t(lb)].column) {
            const int col = lines[size_t(la)].column;
            int best = la;
            float bestDy = 1e30f;
            for (int i = 0; i < int(lines.size()); ++i) {
                if (lines[size_t(i)].column != col)
                    continue;
                const float cy = (lines[size_t(i)].box.y0 + lines[size_t(i)].box.y1) * 0.5f;
                const float dy = qAbs(cy - b.y);
                if (dy < bestDy) {
                    bestDy = dy;
                    best = i;
                }
            }
            lb = best;
            crossClamped = true;
        }
        int ca = lines[size_t(la)].start + charIndexInLine(la, a.x);
        int cb;
        if (crossClamped) {
            const Line &lnb = lines[size_t(lb)];
            const int off = b.y >= a.y ? qMax(0, lnb.count - 1) : 0;
            cb = lnb.start + off;
        } else {
            cb = lines[size_t(lb)].start + charIndexInLine(lb, b.x);
        }
        const int lo = qMin(ca, cb);
        const int hi = qMax(ca, cb) + 1;
        QString text;
        QVariantList ql;
        QVariantList rl;
        selectRange(lo, hi, &ql, &rl, &text);
        result.insert(QStringLiteral("text"), text);
        result.insert(QStringLiteral("quads"), ql);
        result.insert(QStringLiteral("rects"), rl);
        return result;
    }

    QVariantMap word(fz_point p) const
    {
        QVariantMap result;
        if (chars.empty())
            return result;
        const int li = lineAt(p);
        if (li < 0)
            return result;
        const Line &ln = lines[size_t(li)];
        if (ln.count <= 0)
            return result;
        int idx = ln.start + charIndexInLine(li, p.x);
        if (!selectionWordChar(chars[size_t(idx)].c)) {
            int prev = idx;
            while (prev >= ln.start && !selectionWordChar(chars[size_t(prev)].c))
                --prev;
            int next = idx;
            while (next < ln.start + ln.count && !selectionWordChar(chars[size_t(next)].c))
                ++next;
            const bool hasPrev = prev >= ln.start;
            const bool hasNext = next < ln.start + ln.count;
            if (hasPrev && hasNext) {
                const float dPrev = qAbs(p.x - chars[size_t(prev)].box.x1);
                const float dNext = qAbs(chars[size_t(next)].box.x0 - p.x);
                idx = dPrev <= dNext ? prev : next;
            } else if (hasPrev) {
                idx = prev;
            } else if (hasNext) {
                idx = next;
            }
        }
        int start = idx;
        int end = idx + 1;
        if (selectionWordChar(chars[size_t(idx)].c)) {
            while (start > ln.start && selectionWordChar(chars[size_t(start - 1)].c))
                --start;
            while (end < ln.start + ln.count && selectionWordChar(chars[size_t(end)].c))
                ++end;
        }
        QString text;
        QVariantList ql;
        QVariantList rl;
        selectRange(start, qMin(end, start + ln.count), &ql, &rl, &text);
        result.insert(QStringLiteral("text"), text);
        result.insert(QStringLiteral("quads"), ql);
        result.insert(QStringLiteral("rects"), rl);
        return result;
    }
};

DocumentViewerDoc::DocumentViewerDoc()
{
    ctx_ = fz_new_context(nullptr, nullptr, FZ_STORE_DEFAULT);
    if (ctx_)
        fz_register_document_handlers(ctx_);
}

DocumentViewerDoc::~DocumentViewerDoc()
{
    close();
    if (ctx_)
        fz_drop_context(ctx_);
    ctx_ = nullptr;
}

void DocumentViewerDoc::resetPageTextCache()
{
    selectionCache_.reset();
    if (textCache_ && ctx_)
        fz_drop_stext_page(ctx_, static_cast<fz_stext_page *>(textCache_));
    textCache_ = nullptr;
    textCachePage_ = -1;
    textCacheX0_ = 0;
    textCacheY0_ = 0;
}

void DocumentViewerDoc::invalidateTextCache()
{
    resetPageTextCache();
    for (auto it = ocrPages_.begin(); it != ocrPages_.end(); ++it) {
        if (it.value() && ctx_)
            fz_drop_stext_page(ctx_, static_cast<fz_stext_page *>(it.value()));
    }
    ocrPages_.clear();
    ocrOrigins_.clear();
}

SelectionText *DocumentViewerDoc::selectionForPage(int page, double *x0, double *y0, QString *error)
{
    fz_stext_page *st = static_cast<fz_stext_page *>(ensureTextPage(page, x0, y0, error));
    if (!st)
        return nullptr;
    if (!selectionCache_) {
        selectionCache_ = std::make_unique<SelectionText>();
        const fz_rect bound = fz_make_rect(float(*x0), float(*y0), float(*x0), float(*y0));
        selectionCache_->build(st, bound);
    }
    return selectionCache_.get();
}

QVariantMap DocumentViewerDoc::selectText(int page, double ax, double ay, double bx, double by, QString *error)
{
    error_.clear();
    if (error)
        error->clear();
    QVariantMap result;
    if (!fzDoc_)
        return result;
    double x0 = 0;
    double y0 = 0;
    SelectionText *model = selectionForPage(page, &x0, &y0, error);
    if (!model)
        return result;
    fz_point a = fz_make_point(float(ax + x0), float(ay + y0));
    fz_point b = fz_make_point(float(bx + x0), float(by + y0));
    return model->between(a, b);
}

QVariantMap DocumentViewerDoc::selectWord(int page, double x, double y, QString *error)
{
    error_.clear();
    if (error)
        error->clear();
    QVariantMap result;
    if (!fzDoc_)
        return result;
    double x0 = 0;
    double y0 = 0;
    SelectionText *model = selectionForPage(page, &x0, &y0, error);
    if (!model)
        return result;
    fz_point p = fz_make_point(float(x + x0), float(y + y0));
    return model->word(p);
}

namespace {

struct SearchHitState {
    fz_rect bound = fz_empty_rect;
    int page = 0;
    int total = 0;
    int maxMatches = 2000;
    bool truncated = false;
    bool cancelled = false;
    const std::function<bool()> *cancelledFn = nullptr;
    QVariantList pageMatches;
};

int searchHitCallback(fz_context *ctx, void *opaque, int numQuads, fz_quad *hitBbox)
{
    Q_UNUSED(ctx);
    SearchHitState *state = static_cast<SearchHitState *>(opaque);
    for (int i = 0; i < numQuads; ++i) {
        if (state->cancelledFn && *state->cancelledFn && (*state->cancelledFn)()) {
            state->cancelled = true;
            return 1;
        }
        if (state->total >= state->maxMatches) {
            state->truncated = true;
            return 1;
        }
        fz_quad q = normalizeQuad(hitBbox[i], state->bound);
        fz_rect r = fz_rect_from_quad(q);
        QVariantMap m;
        m.insert(QStringLiteral("page"), state->page);
        m.insert(QStringLiteral("quads"), QVariantList{quadList(q)});
        m.insert(QStringLiteral("rects"), QVariantList{rectList(normRect(r))});
        state->pageMatches.append(m);
        ++state->total;
    }
    return 0;
}

} // namespace

QVariantList DocumentViewerDoc::search(const QString &query, int *matchCount, bool *truncated,
                            const std::function<bool()> &cancelled, QString *error,
                            const std::function<void(const QVariantList &batch, int total)> &onBatch)
{
    error_.clear();
    if (error)
        error->clear();
    if (matchCount)
        *matchCount = 0;
    if (truncated)
        *truncated = false;
    QVariantList matches;
    if (!fzDoc_ || query.trimmed().isEmpty())
        return matches;
    QByteArray needle = query.toUtf8();
    int total = 0;
    bool wasTruncated = false;
    bool wasCancelled = false;
    int pages = 0;
    fz_try(ctx_)
    {
        pages = doc_ ? pdf_count_pages(ctx_, doc_) : fz_count_pages(ctx_, fzDoc_);
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        if (error)
            *error = error_;
        return matches;
    }
    const int maxMatches = 2000;
    for (int p = 0; p < pages; ++p) {
        if (cancelled && cancelled()) {
            wasCancelled = true;
            break;
        }
        if (total >= maxMatches) {
            wasTruncated = true;
            break;
        }
        SearchHitState state;
        state.page = p;
        state.total = total;
        state.maxMatches = maxMatches;
        state.cancelledFn = &cancelled;
        fz_try(ctx_)
        {
            double tx0 = 0, ty0 = 0;
            QString textErr;
            fz_stext_page *st = static_cast<fz_stext_page *>(ensureTextPage(p, &tx0, &ty0, &textErr));
            if (!st)
                fz_throw(ctx_, FZ_ERROR_FORMAT, "%s", textErr.toUtf8().constData());
            state.bound = fz_make_rect(float(tx0), float(ty0), 0, 0);
            // The callback API reports every hit with no fixed per-page cap
            // and lets cancellation stop in the middle of a page.
            fz_search_stext_page_cb(ctx_, st, needle.constData(), searchHitCallback, &state);
        }
        fz_catch(ctx_)
        {
            total = state.total;
            if (!state.pageMatches.isEmpty()) {
                for (const QVariant &v : state.pageMatches)
                    matches.append(v);
                if (onBatch)
                    onBatch(state.pageMatches, total);
            }
            error_ = caughtMessage(ctx_);
            if (error)
                *error = error_;
            if (matchCount)
                *matchCount = total;
            if (truncated)
                *truncated = wasTruncated || state.truncated;
            Q_UNUSED(wasCancelled);
            return matches;
        }
        total = state.total;
        if (state.truncated)
            wasTruncated = true;
        if (state.cancelled)
            wasCancelled = true;
        if (!state.pageMatches.isEmpty()) {
            for (const QVariant &v : state.pageMatches)
                matches.append(v);
            if (onBatch)
                onBatch(state.pageMatches, total);
        }
        if (state.cancelled || state.truncated)
            break;
    }
    if (matchCount)
        *matchCount = total;
    if (truncated)
        *truncated = wasTruncated;
    Q_UNUSED(wasCancelled);
    return matches;
}

int DocumentViewerDoc::annotationCount(int page) const
{
    if (!doc_ || !ctx_)
        return 0;
    int n = 0;
    fz_try(ctx_)
    {
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        if (pg) {
            for (pdf_annot *a = pdf_first_annot(ctx_, pg); a; a = pdf_next_annot(ctx_, a))
                ++n;
            pdf_drop_page(ctx_, pg);
        }
    }
    fz_catch(ctx_)
    {
        return 0;
    }
    return n;
}

bool DocumentViewerDoc::addMarkup(int page, const QString &type, const QVariantList &quads,
                       const QColor &color, double opacity, QString *error)
{
    if (!beginEdit(error))
        return false;
    enum pdf_annot_type at = PDF_ANNOT_HIGHLIGHT;
    if (type == QStringLiteral("underline"))
        at = PDF_ANNOT_UNDERLINE;
    else if (type == QStringLiteral("strikeout"))
        at = PDF_ANNOT_STRIKE_OUT;
    else if (type == QStringLiteral("squiggly"))
        at = PDF_ANNOT_SQUIGGLY;
    if (quads.isEmpty()) {
        error_ = QStringLiteral("No selection to mark");
        if (error)
            *error = error_;
        return false;
    }
    lastMutationSkipped_ = false;
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        fz_rect bound = pdf_bound_page(ctx_, pg, FZ_CROP_BOX);
        std::vector<fz_rect> wanted;
        wanted.reserve(size_t(quads.size()));
        for (const QVariant &v : quads) {
            fz_quad q;
            if (!quadFromVariant(v, &q))
                continue;
            fz_point pts[4] = {q.ul, q.ur, q.ll, q.lr};
            for (int k = 0; k < 4; ++k) {
                pts[k].x += bound.x0;
                pts[k].y += bound.y0;
            }
            const fz_quad tq = makeQuad(pts[0], pts[1], pts[2], pts[3]);
            wanted.push_back(normRect(fz_rect_from_quad(tq)));
        }
        if (wanted.empty()) {
            pdf_drop_page(ctx_, pg);
            fz_throw(ctx_, FZ_ERROR_ARGUMENT, "No valid quads");
        }
        // Markup is applied once over any character: trim away rectangles
        // already covered by a markup of this type on the page. Adjacent
        // clicks then meet at a shared edge instead of stacking opacity.
        std::vector<fz_rect> existing;
        for (pdf_annot *a = pdf_first_annot(ctx_, pg); a; a = pdf_next_annot(ctx_, a)) {
            if (pdf_annot_type(ctx_, a) != at)
                continue;
            const int qn = pdf_annot_quad_point_count(ctx_, a);
            for (int i = 0; i < qn; ++i)
                existing.push_back(normRect(fz_rect_from_quad(pdf_annot_quad_point(ctx_, a, i))));
        }
        for (const fz_rect &cover : existing) {
            if (wanted.empty())
                break;
            std::vector<fz_rect> next;
            for (const fz_rect &r : wanted)
                subtractCoveredRect(r, cover, &next);
            wanted.swap(next);
        }
        std::vector<fz_quad> pq;
        pq.reserve(wanted.size());
        for (const fz_rect &r : wanted) {
            if (r.x1 - r.x0 < 0.5f || r.y1 - r.y0 < 0.5f)
                continue;
            pq.push_back(makeQuad(fz_make_point(r.x0, r.y0), fz_make_point(r.x1, r.y0),
                                  fz_make_point(r.x0, r.y1), fz_make_point(r.x1, r.y1)));
        }
        if (pq.empty()) {
            lastMutationSkipped_ = true;
            ok = true;
        } else {
            int cn = 0;
            float col[4];
            colorToPdf(color, &cn, col);
            const float op = float(qBound(0.05, opacity, 1.0));
            // Join a nearby same-style markup annotation instead of stacking a
            // second translucent overlay. One annotation draws all quads in a
            // single fill, so adjacent words never darken where they meet.
            pdf_annot *join = nullptr;
            for (pdf_annot *a = pdf_first_annot(ctx_, pg); a; a = pdf_next_annot(ctx_, a)) {
                if (pdf_annot_type(ctx_, a) != at)
                    continue;
                if (qAbs(pdf_annot_opacity(ctx_, a) - op) > 0.01f)
                    continue;
                const QColor ac = colorFromPdf(ctx_, a);
                if (qAbs(ac.redF() - color.redF()) > 0.01
                    || qAbs(ac.greenF() - color.greenF()) > 0.01
                    || qAbs(ac.blueF() - color.blueF()) > 0.01)
                    continue;
                const int qn = pdf_annot_quad_point_count(ctx_, a);
                bool near = false;
                for (int i = 0; i < qn && !near; ++i) {
                    const fz_rect er = normRect(fz_rect_from_quad(pdf_annot_quad_point(ctx_, a, i)));
                    for (const fz_rect &nr : wanted) {
                        const float overlap = qMin(er.y1, nr.y1) - qMax(er.y0, nr.y0);
                        const float minH = qMin(er.y1 - er.y0, nr.y1 - nr.y0);
                        if (overlap > minH * 0.5f
                            && nr.x0 <= er.x1 + 8.0f && nr.x1 >= er.x0 - 8.0f) {
                            near = true;
                            break;
                        }
                    }
                }
                if (near) {
                    join = a;
                    break;
                }
            }
            if (join) {
                std::vector<fz_quad> all;
                const int qn = pdf_annot_quad_point_count(ctx_, join);
                all.reserve(size_t(qn) + pq.size());
                for (int i = 0; i < qn; ++i)
                    all.push_back(pdf_annot_quad_point(ctx_, join, i));
                for (const fz_quad &q : pq)
                    all.push_back(q);
                fz_try(ctx_)
                {
                    pdf_set_annot_quad_points(ctx_, join, int(all.size()), all.data());
                    pdf_set_annot_modification_date(ctx_, join, int64_t(QDateTime::currentSecsSinceEpoch()));
                    pdf_update_annot(ctx_, join);
                    refreshAnnotationAppearance(ctx_, join);
                }
                fz_catch(ctx_) { pdf_drop_page(ctx_, pg); fz_rethrow(ctx_); }
            } else {
                pdf_annot *annot = pdf_create_annot(ctx_, pg, at);
                fz_var(annot);
                fz_try(ctx_)
                {
                    pdf_set_annot_quad_points(ctx_, annot, int(pq.size()), pq.data());
                    pdf_set_annot_color(ctx_, annot, cn, col);
                    pdf_set_annot_opacity(ctx_, annot, op);
                    if (at == PDF_ANNOT_UNDERLINE || at == PDF_ANNOT_STRIKE_OUT || at == PDF_ANNOT_SQUIGGLY) {
                        // Text markup annotations have no /BS entry that MuPDF's
                        // setter accepts, but their appearance generator reads the
                        // width from /BS /W and /Border, so write both directly.
                        pdf_obj *annotObj = pdf_annot_obj(ctx_, annot);
                        pdf_obj *bs = pdf_new_dict(ctx_, doc_, 2);
                        pdf_dict_put_drop(ctx_, bs, PDF_NAME(W), pdf_new_real(ctx_, 1.0f));
                        pdf_dict_puts_drop(ctx_, annotObj, "BS", bs);
                        pdf_obj *border = pdf_new_array(ctx_, doc_, 3);
                        pdf_array_push(ctx_, border, pdf_new_int(ctx_, 0));
                        pdf_array_push(ctx_, border, pdf_new_int(ctx_, 0));
                        pdf_array_push(ctx_, border, pdf_new_real(ctx_, 1.0f));
                        pdf_dict_puts_drop(ctx_, annotObj, "Border", border);
                    }
                    pdf_set_annot_modification_date(ctx_, annot, int64_t(QDateTime::currentSecsSinceEpoch()));
                    pdf_update_annot(ctx_, annot);
                    refreshAnnotationAppearance(ctx_, annot);
                }
                fz_always(ctx_) { pdf_drop_annot(ctx_, annot); }
                fz_catch(ctx_) { pdf_drop_page(ctx_, pg); fz_rethrow(ctx_); }
                ok = true;
            }
            if (join)
                ok = true;
        }
        pdf_drop_page(ctx_, pg);
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::addInk(int page, const QVariantList &strokes, const QColor &color,
                    double width, double opacity, QString *error, bool signature)
{
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        fz_rect bound = pdf_bound_page(ctx_, pg, FZ_CROP_BOX);
        std::vector<int> counts;
        std::vector<fz_point> pts;
        for (const QVariant &sv : strokes) {
            QVariantList stroke = sv.toList();
            int start = int(pts.size());
            for (const QVariant &pv : stroke) {
                QVariantList p = pv.toList();
                if (p.size() < 2)
                    continue;
                fz_point pt = fz_make_point(float(p.at(0).toDouble() + bound.x0),
                                            float(p.at(1).toDouble() + bound.y0));
                pts.push_back(pt);
            }
            int added = int(pts.size()) - start;
            if (added > 0)
                counts.push_back(added);
            else
                pts.resize(size_t(start));
        }
        if (counts.empty()) {
            pdf_drop_page(ctx_, pg);
            fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Empty ink stroke");
        }
        pdf_annot *annot = pdf_create_annot(ctx_, pg, PDF_ANNOT_INK);
        fz_var(annot);
        fz_try(ctx_)
        {
            pdf_set_annot_ink_list(ctx_, annot, int(counts.size()), counts.data(), pts.data());
            int cn = 0;
            float col[4];
            colorToPdf(color, &cn, col);
            pdf_set_annot_color(ctx_, annot, cn, col);
            pdf_set_annot_border_width(ctx_, annot, float(qBound(0.2, width, 80.0)));
            pdf_set_annot_opacity(ctx_, annot, float(qBound(0.05, opacity, 1.0)));
            if (signature)
                pdf_dict_puts_drop(ctx_, pdf_annot_obj(ctx_, annot), "VbSignature",
                                   pdf_new_text_string(ctx_, "drawn"));
            pdf_update_annot(ctx_, annot);
        }
        fz_always(ctx_) { pdf_drop_annot(ctx_, annot); }
        fz_catch(ctx_) { pdf_drop_page(ctx_, pg); fz_rethrow(ctx_); }
        pdf_drop_page(ctx_, pg);
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::addFreeText(int page, double x, double y, double w, double h,
                         const QString &text, double fontSize, const QColor &color, QString *error)
{
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        fz_rect bound = pdf_bound_page(ctx_, pg, FZ_CROP_BOX);
        fz_rect fitz = fz_make_rect(float(qMin(x, x + w) + bound.x0), float(qMin(y, y + h) + bound.y0),
                                    float(qMax(x, x + w) + bound.x0), float(qMax(y, y + h) + bound.y0));
        pdf_annot *annot = pdf_create_annot(ctx_, pg, PDF_ANNOT_FREE_TEXT);
        fz_var(annot);
        fz_try(ctx_)
        {
            Q_UNUSED(fontSize);
            pdf_set_annot_rect(ctx_, annot, fitz);
            pdf_set_annot_contents(ctx_, annot, text.toUtf8().constData());
            pdf_set_annot_border_width(ctx_, annot, 0.0f);
            pdf_set_annot_opacity(ctx_, annot, 1.0f);
            pdf_set_annot_quadding(ctx_, annot, 0);
            applyFreeTextAppearance(ctx_, annot, text, color);
        }
        fz_always(ctx_) { pdf_drop_annot(ctx_, annot); }
        fz_catch(ctx_) { pdf_drop_page(ctx_, pg); fz_rethrow(ctx_); }
        pdf_drop_page(ctx_, pg);
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::addNote(int page, double x, double y, const QString &text, const QColor &color, QString *error)
{
    return addNote(page, x, y, text, color, QString(), error);
}

bool DocumentViewerDoc::addNote(int page, double x, double y, const QString &text, const QColor &color,
                     const QString &author, QString *error)
{
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        fz_rect bound = pdf_bound_page(ctx_, pg, FZ_CROP_BOX);
        fz_rect fitz = fz_make_rect(float(x + bound.x0), float(y + bound.y0),
                                    float(x + 22 + bound.x0), float(y + 22 + bound.y0));
        pdf_annot *annot = pdf_create_annot(ctx_, pg, PDF_ANNOT_TEXT);
        fz_var(annot);
        fz_try(ctx_)
        {
            pdf_set_annot_rect(ctx_, annot, fitz);
            pdf_set_annot_contents(ctx_, annot, text.toUtf8().constData());
            if (!author.trimmed().isEmpty())
                pdf_set_annot_author(ctx_, annot, author.toUtf8().constData());
            pdf_set_annot_icon_name(ctx_, annot, "Note");
            int cn = 0;
            float col[4];
            colorToPdf(color, &cn, col);
            pdf_set_annot_color(ctx_, annot, cn, col);
            pdf_set_annot_opacity(ctx_, annot, 1.0f);
            pdf_update_annot(ctx_, annot);
        }
        fz_always(ctx_) { pdf_drop_annot(ctx_, annot); }
        fz_catch(ctx_) { pdf_drop_page(ctx_, pg); fz_rethrow(ctx_); }
        pdf_drop_page(ctx_, pg);
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

static void shapeEllipse(fz_context *ctx, fz_path *path, float cx, float cy, float rx, float ry)
{
    const float k = 0.5522847498307936f;
    fz_moveto(ctx, path, cx + rx, cy);
    fz_curveto(ctx, path, cx + rx, cy + ry * k, cx + rx * k, cy + ry, cx, cy + ry);
    fz_curveto(ctx, path, cx - rx * k, cy + ry, cx - rx, cy + ry * k, cx - rx, cy);
    fz_curveto(ctx, path, cx - rx, cy - ry * k, cx - rx * k, cy - ry, cx, cy - ry);
    fz_curveto(ctx, path, cx + rx * k, cy - ry, cx + rx, cy - ry * k, cx + rx, cy);
    fz_closepath(ctx, path);
}

static void shapePolygon(fz_context *ctx, fz_path *path, float cx, float cy, float rx, float ry, int sides)
{
    const int n = qMax(3, sides);
    for (int i = 0; i < n; ++i) {
        const float a = -3.14159265358979323846f / 2.0f + i * 2.0f * 3.14159265358979323846f / float(n);
        const float x = cx + std::cos(a) * rx;
        const float y = cy + std::sin(a) * ry;
        if (i == 0)
            fz_moveto(ctx, path, x, y);
        else
            fz_lineto(ctx, path, x, y);
    }
    fz_closepath(ctx, path);
}

static void shapeStar(fz_context *ctx, fz_path *path, float cx, float cy, float outer, float inner, int points)
{
    const int n = qMax(3, points);
    for (int i = 0; i < n * 2; ++i) {
        const float r = (i % 2 == 0) ? outer : inner;
        const float a = -3.14159265358979323846f / 2.0f + i * 3.14159265358979323846f / float(n);
        const float x = cx + std::cos(a) * r;
        const float y = cy + std::sin(a) * r;
        if (i == 0)
            fz_moveto(ctx, path, x, y);
        else
            fz_lineto(ctx, path, x, y);
    }
    fz_closepath(ctx, path);
}

static void buildShapePath(fz_context *ctx, fz_path *path, const QString &geo, float w, float h)
{
    // Populate a MuPDF path for a shape annotation. The geometry name
    // selects rectangle/ellipse/triangle/diamond/polygon variants; paths
    // are built in the annotation's local bounds and closed for filling.
    const float cx = w * 0.5f;
    const float cy = h * 0.5f;
    if (geo == QStringLiteral("ellipse") || geo == QStringLiteral("oval") || geo == QStringLiteral("circle")) {
        shapeEllipse(ctx, path, cx, cy, w * 0.5f, h * 0.5f);
    } else if (geo == QStringLiteral("triangle")) {
        fz_moveto(ctx, path, cx, 0);
        fz_lineto(ctx, path, w, h);
        fz_lineto(ctx, path, 0, h);
        fz_closepath(ctx, path);
    } else if (geo == QStringLiteral("diamond") || geo == QStringLiteral("rhombus")) {
        fz_moveto(ctx, path, cx, 0);
        fz_lineto(ctx, path, w, cy);
        fz_lineto(ctx, path, cx, h);
        fz_lineto(ctx, path, 0, cy);
        fz_closepath(ctx, path);
    } else if (geo == QStringLiteral("pentagon")) {
        shapePolygon(ctx, path, cx, cy, w * 0.5f, h * 0.5f, 5);
    } else if (geo == QStringLiteral("hexagon")) {
        shapePolygon(ctx, path, cx, cy, w * 0.5f, h * 0.5f, 6);
    } else if (geo == QStringLiteral("octagon")) {
        shapePolygon(ctx, path, cx, cy, w * 0.5f, h * 0.5f, 8);
    } else if (geo == QStringLiteral("star")) {
        shapeStar(ctx, path, cx, cy, qMin(w, h) * 0.5f, qMin(w, h) / 4.5f, 5);
    } else if (geo == QStringLiteral("trapezoid")) {
        fz_moveto(ctx, path, w * 0.18f, 0);
        fz_lineto(ctx, path, w * 0.82f, 0);
        fz_lineto(ctx, path, w, h);
        fz_lineto(ctx, path, 0, h);
        fz_closepath(ctx, path);
    } else if (geo == QStringLiteral("cloud")) {
        fz_moveto(ctx, path, w * 0.18f, h * 0.62f);
        fz_curveto(ctx, path, w * 0.02f, h * 0.6f, w * 0.02f, h * 0.36f, w * 0.2f, h * 0.34f);
        fz_curveto(ctx, path, w * 0.2f, h * 0.14f, w * 0.46f, h * 0.1f, w * 0.55f, h * 0.24f);
        fz_curveto(ctx, path, w * 0.68f, h * 0.12f, w * 0.9f, h * 0.22f, w * 0.88f, h * 0.4f);
        fz_curveto(ctx, path, w * 1.02f, h * 0.45f, w * 1.0f, h * 0.66f, w * 0.82f, h * 0.7f);
        fz_curveto(ctx, path, w * 0.8f, h * 0.9f, w * 0.5f, h * 0.94f, w * 0.42f, h * 0.78f);
        fz_curveto(ctx, path, w * 0.28f, h * 0.88f, w * 0.12f, h * 0.8f, w * 0.18f, h * 0.62f);
        fz_closepath(ctx, path);
    } else if (geo == QStringLiteral("x-box")) {
        fz_rectto(ctx, path, 0, 0, w, h);
        fz_moveto(ctx, path, w * 0.18f, h * 0.18f);
        fz_lineto(ctx, path, w * 0.82f, h * 0.82f);
        fz_moveto(ctx, path, w * 0.82f, h * 0.18f);
        fz_lineto(ctx, path, w * 0.18f, h * 0.82f);
    } else if (geo == QStringLiteral("check-box")) {
        fz_rectto(ctx, path, 0, 0, w, h);
        fz_moveto(ctx, path, w * 0.18f, h * 0.52f);
        fz_lineto(ctx, path, w * 0.42f, h * 0.76f);
        fz_lineto(ctx, path, w * 0.84f, h * 0.22f);
    } else if (geo == QStringLiteral("arrow-left") || geo == QStringLiteral("arrow-right")
               || geo == QStringLiteral("arrow-up") || geo == QStringLiteral("arrow-down")) {
        const float shaft = 0.3f;
        if (geo == QStringLiteral("arrow-left")) {
            fz_moveto(ctx, path, 0, cy);
            fz_lineto(ctx, path, w * 0.38f, 0);
            fz_lineto(ctx, path, w * 0.38f, h * shaft);
            fz_lineto(ctx, path, w, h * shaft);
            fz_lineto(ctx, path, w, h * (1 - shaft));
            fz_lineto(ctx, path, w * 0.38f, h * (1 - shaft));
            fz_lineto(ctx, path, w * 0.38f, h);
            fz_closepath(ctx, path);
        } else if (geo == QStringLiteral("arrow-right")) {
            fz_moveto(ctx, path, w, cy);
            fz_lineto(ctx, path, w * 0.62f, 0);
            fz_lineto(ctx, path, w * 0.62f, h * shaft);
            fz_lineto(ctx, path, 0, h * shaft);
            fz_lineto(ctx, path, 0, h * (1 - shaft));
            fz_lineto(ctx, path, w * 0.62f, h * (1 - shaft));
            fz_lineto(ctx, path, w * 0.62f, h);
            fz_closepath(ctx, path);
        } else if (geo == QStringLiteral("arrow-up")) {
            fz_moveto(ctx, path, cx, 0);
            fz_lineto(ctx, path, w, h * 0.38f);
            fz_lineto(ctx, path, w * (1 - shaft), h * 0.38f);
            fz_lineto(ctx, path, w * (1 - shaft), h);
            fz_lineto(ctx, path, w * shaft, h);
            fz_lineto(ctx, path, w * shaft, h * 0.38f);
            fz_lineto(ctx, path, 0, h * 0.38f);
            fz_closepath(ctx, path);
        } else {
            fz_moveto(ctx, path, cx, h);
            fz_lineto(ctx, path, w, h * 0.62f);
            fz_lineto(ctx, path, w * (1 - shaft), h * 0.62f);
            fz_lineto(ctx, path, w * (1 - shaft), 0);
            fz_lineto(ctx, path, w * shaft, 0);
            fz_lineto(ctx, path, w * shaft, h * 0.62f);
            fz_lineto(ctx, path, 0, h * 0.62f);
            fz_closepath(ctx, path);
        }
    } else if (geo == QStringLiteral("heart")) {
        fz_moveto(ctx, path, cx, h * 0.9f);
        fz_curveto(ctx, path, w * 0.05f, h * 0.55f, w * 0.05f, h * 0.1f, w * 0.28f, h * 0.1f);
        fz_curveto(ctx, path, w * 0.42f, h * 0.1f, cx, h * 0.3f, cx, h * 0.3f);
        fz_curveto(ctx, path, cx, h * 0.3f, w * 0.58f, h * 0.1f, w * 0.72f, h * 0.1f);
        fz_curveto(ctx, path, w * 0.95f, h * 0.1f, w * 0.95f, h * 0.55f, cx, h * 0.9f);
        fz_closepath(ctx, path);
    } else if (geo == QStringLiteral("cross")) {
        const float a = 0.34f, b = 0.66f;
        fz_moveto(ctx, path, w * a, 0);
        fz_lineto(ctx, path, w * b, 0);
        fz_lineto(ctx, path, w * b, h * a);
        fz_lineto(ctx, path, w, h * a);
        fz_lineto(ctx, path, w, h * b);
        fz_lineto(ctx, path, w * b, h * b);
        fz_lineto(ctx, path, w * b, h);
        fz_lineto(ctx, path, w * a, h);
        fz_lineto(ctx, path, w * a, h * b);
        fz_lineto(ctx, path, 0, h * b);
        fz_lineto(ctx, path, 0, h * a);
        fz_lineto(ctx, path, w * a, h * a);
        fz_closepath(ctx, path);
    } else {
        fz_rectto(ctx, path, 0, 0, w, h);
    }
}

static void setCustomShapeAppearance(fz_context *ctx, pdf_annot *annot, const QString &shape,
                                     bool fill, const float col[3], float lineWidth)
{
    const fz_rect r = pdf_annot_rect(ctx, annot);
    const float w = r.x1 - r.x0;
    const float h = r.y1 - r.y0;
    if (w <= 0 || h <= 0)
        return;
    fz_display_list *list = fz_new_display_list(ctx, fz_make_rect(0, 0, w, h));
    fz_device *dev = nullptr;
    fz_path *path = nullptr;
    fz_var(dev);
    fz_var(path);
    fz_try(ctx)
    {
        dev = fz_new_list_device(ctx, list);
        path = fz_new_path(ctx);
        buildShapePath(ctx, path, shape, w, h);
        if (fill) {
            float fc[3] = {col[0] * 0.35f + 0.65f, col[1] * 0.35f + 0.65f, col[2] * 0.35f + 0.65f};
            fz_fill_path(ctx, dev, path, 0, fz_identity, fz_device_rgb(ctx), fc, 1.0f,
                         fz_default_color_params);
        }
        fz_stroke_state st = fz_default_stroke_state;
        st.linewidth = qMax(0.3f, lineWidth);
        fz_stroke_path(ctx, dev, path, &st, fz_identity, fz_device_rgb(ctx), col, 1.0f,
                       fz_default_color_params);
        fz_close_device(ctx, dev);
    }
    fz_always(ctx)
    {
        if (dev)
            fz_drop_device(ctx, dev);
        if (path)
            fz_drop_path(ctx, path);
    }
    fz_catch(ctx)
    {
        fz_drop_display_list(ctx, list);
        fz_rethrow(ctx);
    }
    pdf_set_annot_appearance_from_display_list(ctx, annot, nullptr, nullptr, fz_identity, list);
    fz_drop_display_list(ctx, list);
}

static bool isCustomShape(const QString &shape)
{
    return shape != QStringLiteral("line") && shape != QStringLiteral("arrow")
        && shape != QStringLiteral("rect") && shape != QStringLiteral("rectangle")
        && shape != QStringLiteral("ellipse") && shape != QStringLiteral("circle")
        && shape != QStringLiteral("oval");
}

// Custom shapes (star, triangle, ...) are square annotations tagged with
// "VbShape" = "<name>|<fill>". Several mutation paths need to re-read that
// tag and rebuild the appearance, so keep the parsing in one place.
static bool readCustomShape(fz_context *ctx, pdf_annot *annot, QString *shape, bool *fill)
{
    if (pdf_annot_type(ctx, annot) != PDF_ANNOT_SQUARE)
        return false;
    pdf_obj *vb = pdf_dict_gets(ctx, pdf_annot_obj(ctx, annot), "VbShape");
    if (!vb || !pdf_is_string(ctx, vb))
        return false;
    const QString raw = QString::fromUtf8(pdf_to_text_string(ctx, vb));
    *shape = raw.section(QLatin1Char('|'), 0, 0);
    *fill = raw.section(QLatin1Char('|'), 1, 1) == QStringLiteral("1");
    return !shape->isEmpty();
}

static void refreshCustomShapeAppearance(fz_context *ctx, pdf_annot *annot)
{
    QString shape;
    bool fill = false;
    if (!readCustomShape(ctx, annot, &shape, &fill))
        return;
    const QColor c = colorFromPdf(ctx, annot);
    float col[3] = {float(c.redF()), float(c.greenF()), float(c.blueF())};
    setCustomShapeAppearance(ctx, annot, shape, fill, col,
        float(qBound(0.3, double(pdf_annot_border_width(ctx, annot)), 80.0)));
}

bool DocumentViewerDoc::addShape(int page, const QString &shape, double x0, double y0, double x1, double y1,
                      const QColor &stroke, double angleDeg, double lineWidth, double opacity,
                      bool fill, QString *error)
{
    Q_UNUSED(angleDeg);
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        fz_rect bound = pdf_bound_page(ctx_, pg, FZ_CROP_BOX);
        int cn = 0;
        float col[4];
        colorToPdf(stroke, &cn, col);
        pdf_annot *annot = nullptr;
        fz_var(annot);
        if (shape == QStringLiteral("line") || shape == QStringLiteral("arrow")) {
            annot = pdf_create_annot(ctx_, pg, PDF_ANNOT_LINE);
            fz_try(ctx_)
            {
                fz_point a = fz_make_point(float(x0 + bound.x0), float(y0 + bound.y0));
                fz_point b = fz_make_point(float(x1 + bound.x0), float(y1 + bound.y0));
                pdf_set_annot_line(ctx_, annot, a, b);
                if (shape == QStringLiteral("arrow"))
                    pdf_set_annot_line_ending_styles(ctx_, annot, PDF_ANNOT_LE_NONE, PDF_ANNOT_LE_CLOSED_ARROW);
                else
                    pdf_set_annot_line_ending_styles(ctx_, annot, PDF_ANNOT_LE_NONE, PDF_ANNOT_LE_NONE);
                pdf_set_annot_color(ctx_, annot, cn, col);
                if (shape == QStringLiteral("arrow"))
                    pdf_set_annot_interior_color(ctx_, annot, cn, col);
                pdf_set_annot_border_width(ctx_, annot, float(qBound(0.3, lineWidth, 80.0)));
                pdf_set_annot_opacity(ctx_, annot, float(qBound(0.05, opacity, 1.0)));
                pdf_update_annot(ctx_, annot);
            }
            fz_always(ctx_) { pdf_drop_annot(ctx_, annot); }
            fz_catch(ctx_) { pdf_drop_page(ctx_, pg); fz_rethrow(ctx_); }
        } else if (isCustomShape(shape)) {
            annot = pdf_create_annot(ctx_, pg, PDF_ANNOT_SQUARE);
            fz_rect fitz = fz_make_rect(float(qMin(x0, x1) + bound.x0), float(qMin(y0, y1) + bound.y0),
                                        float(qMax(x0, x1) + bound.x0), float(qMax(y0, y1) + bound.y0));
            fz_try(ctx_)
            {
                pdf_set_annot_rect(ctx_, annot, fitz);
                pdf_set_annot_color(ctx_, annot, cn, col);
                const float lw = float(qBound(0.3, lineWidth, 80.0));
                pdf_set_annot_border_width(ctx_, annot, lw);
                pdf_set_annot_opacity(ctx_, annot, float(qBound(0.05, opacity, 1.0)));
                const QString meta = shape + (fill ? QStringLiteral("|1") : QStringLiteral("|0"));
                pdf_dict_puts_drop(ctx_, pdf_annot_obj(ctx_, annot), "VbShape",
                                   pdf_new_text_string(ctx_, meta.toUtf8().constData()));
                pdf_update_annot(ctx_, annot);
                setCustomShapeAppearance(ctx_, annot, shape, fill, col, lw);
            }
            fz_always(ctx_) { pdf_drop_annot(ctx_, annot); }
            fz_catch(ctx_) { pdf_drop_page(ctx_, pg); fz_rethrow(ctx_); }
        } else {
            enum pdf_annot_type at = shape == QStringLiteral("ellipse") || shape == QStringLiteral("circle")
                                          || shape == QStringLiteral("oval")
                                          ? PDF_ANNOT_CIRCLE
                                          : PDF_ANNOT_SQUARE;
            annot = pdf_create_annot(ctx_, pg, at);
            fz_rect fitz = fz_make_rect(float(qMin(x0, x1) + bound.x0), float(qMin(y0, y1) + bound.y0),
                                        float(qMax(x0, x1) + bound.x0), float(qMax(y0, y1) + bound.y0));
            fz_try(ctx_)
            {
                pdf_set_annot_rect(ctx_, annot, fitz);
                pdf_set_annot_color(ctx_, annot, cn, col);
                pdf_set_annot_border_width(ctx_, annot, float(qBound(0.3, lineWidth, 80.0)));
                pdf_set_annot_opacity(ctx_, annot, float(qBound(0.05, opacity, 1.0)));
                if (fill) {
                    // Use a light tinted interior so stroke text remains readable.
                    float tint[3] = {col[0] * 0.35f + 0.65f, col[1] * 0.35f + 0.65f, col[2] * 0.35f + 0.65f};
                    pdf_set_annot_interior_color(ctx_, annot, 3, tint);
                }
                pdf_update_annot(ctx_, annot);
            }
            fz_always(ctx_) { pdf_drop_annot(ctx_, annot); }
            fz_catch(ctx_) { pdf_drop_page(ctx_, pg); fz_rethrow(ctx_); }
        }
        pdf_drop_page(ctx_, pg);
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::addImageStamp(int page, double x, double y, double w, double h,
                           const QString &imagePath, QString *error)
{
    if (!beginEdit(error))
        return false;
    QImage img(imagePath);
    if (img.isNull()) {
        error_ = QStringLiteral("Could not load image: %1").arg(imagePath);
        if (error)
            *error = error_;
        return false;
    }
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        fz_rect bound = pdf_bound_page(ctx_, pg, FZ_CROP_BOX);
        const double srcAspect = double(img.width()) / qMax(1, img.height());
        double bx0 = qMin(x, x + w);
        double by0 = qMin(y, y + h);
        double bw = qAbs(w);
        double bh = qAbs(h);
        if (bw > 0 && bh > 0) {
            if (bw / bh > srcAspect)
                bw = bh * srcAspect;
            else
                bh = bw / srcAspect;
        }
        const double bcx = (qMin(x, x + w) + qMax(x, x + w)) * 0.5;
        const double bcy = (qMin(y, y + h) + qMax(y, y + h)) * 0.5;
        const double rectW = bw * kImageShadowRectScale;
        const double rectH = bh * kImageShadowRectScale;
        bx0 = bcx - rectW * 0.5;
        by0 = bcy - rectH * 0.5;
        fz_rect fitz = fz_make_rect(float(bx0 + bound.x0), float(by0 + bound.y0),
                                    float(bx0 + rectW + bound.x0), float(by0 + rectH + bound.y0));
        fz_image *img2 = nullptr;
        pdf_annot *annot = nullptr;
        fz_var(img2);
        fz_var(annot);
        fz_try(ctx_)
        {
            const QImage shadowed = imageWithDropShadow(img);
            img2 = imageToFz(ctx_, shadowed);
            if (!img2)
                fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Invalid stamp image");
            annot = pdf_create_annot(ctx_, pg, PDF_ANNOT_STAMP);
            pdf_set_annot_rect(ctx_, annot, fitz);
            pdf_set_annot_stamp_image(ctx_, annot, img2);
            pdf_set_annot_opacity(ctx_, annot, 1.0f);
            pdf_obj *annotObj = pdf_annot_obj(ctx_, annot);
            pdf_dict_puts_drop(ctx_, annotObj, "VbImageStamp", pdf_new_text_string(ctx_, "1"));
            pdf_dict_puts_drop(ctx_, annotObj, "VbImageAspect", pdf_new_real(ctx_, float(srcAspect)));
            pdf_dict_puts_drop(ctx_, annotObj, "VbImageStretch", pdf_new_text_string(ctx_, "0"));
            pdf_dict_puts_drop(ctx_, annotObj, "VbImageShadow", pdf_new_text_string(ctx_, "1"));
            QImage storedImg = img;
            if (storedImg.width() > 1200 || storedImg.height() > 1200)
                storedImg = storedImg.scaled(1200, 1200, Qt::KeepAspectRatio,
                                             Qt::SmoothTransformation);
            storeOriginalImage(ctx_, doc_, annotObj, storedImg);
            pdf_update_annot(ctx_, annot);
        }
        fz_always(ctx_)
        {
            if (annot)
                pdf_drop_annot(ctx_, annot);
            if (img2)
                fz_drop_image(ctx_, img2);
        }
        fz_catch(ctx_)
        {
            pdf_drop_page(ctx_, pg);
            fz_rethrow(ctx_);
        }
        pdf_drop_page(ctx_, pg);
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::addTypedSignature(int page, double x, double y, double w, double h,
                               const QString &text, const QString &fontStyle,
                               const QColor &color, QString *error)
{
    invalidateTextCache();
    QImage img = renderTypedSignatureImage(w, h, text, fontStyle, color);
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        fz_rect bound = pdf_bound_page(ctx_, pg, FZ_CROP_BOX);
        fz_rect fitz = fz_make_rect(float(qMin(x, x + w) + bound.x0), float(qMin(y, y + h) + bound.y0),
                                    float(qMax(x, x + w) + bound.x0), float(qMax(y, y + h) + bound.y0));
        fz_image *img2 = nullptr;
        pdf_annot *annot = nullptr;
        fz_var(img2);
        fz_var(annot);
        fz_try(ctx_)
        {
            img2 = imageToFz(ctx_, img);
            if (!img2)
                fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Could not render signature");
            annot = pdf_create_annot(ctx_, pg, PDF_ANNOT_STAMP);
            pdf_set_annot_rect(ctx_, annot, fitz);
            pdf_set_annot_stamp_image(ctx_, annot, img2);
            pdf_set_annot_opacity(ctx_, annot, 1.0f);
            pdf_dict_puts_drop(ctx_, pdf_annot_obj(ctx_, annot), "VbSignature",
                               pdf_new_text_string(ctx_, "typed"));
            pdf_update_annot(ctx_, annot);
        }
        fz_always(ctx_)
        {
            if (annot)
                pdf_drop_annot(ctx_, annot);
            if (img2)
                fz_drop_image(ctx_, img2);
        }
        fz_catch(ctx_)
        {
            pdf_drop_page(ctx_, pg);
            fz_rethrow(ctx_);
        }
        pdf_drop_page(ctx_, pg);
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::validateSigningKey(const QString &certPath, const QString &keyPath,
                                const QString &password, QString *subject, QString *error)
{
    error_.clear();
    if (error)
        error->clear();
    if (subject)
        subject->clear();
#ifdef VB_DOCUMENT_VIEWER_HAVE_OPENSSL
    SigningKeyMaterial material;
    QString loadError;
    if (!loadSigningKey(certPath, keyPath, password, &material, &loadError)) {
        error_ = loadError;
        if (error)
            *error = error_;
        return false;
    }
    if (subject) {
        QString label = certDisplayName(material.cert);
        const QString email = certAttribute(material.cert, NID_pkcs9_emailAddress);
        if (!email.isEmpty())
            label += QStringLiteral(" <") + email + QStringLiteral(">");
        *subject = label;
    }
    freeSigningKeyMaterial(&material);
    return true;
#else
    Q_UNUSED(certPath);
    Q_UNUSED(keyPath);
    Q_UNUSED(password);
    error_ = QStringLiteral("OpenSSL support is not available in this build");
    if (error)
        *error = error_;
    return false;
#endif
}

bool DocumentViewerDoc::addDigitalSignature(int page, double x, double y, double w, double h,
                                 const QString &certPath, const QString &keyPath,
                                 const QString &password, const QString &reason,
                                 const QString &location, QString *error)
{
    invalidateTextCache();
    error_.clear();
    if (error)
        error->clear();
    if (!fzDoc_) {
        error_ = QStringLiteral("No document open");
        if (error) *error = error_;
        return false;
    }
    if (!doc_) {
        error_ = QStringLiteral("Digital signatures are only available in PDF documents");
        if (error) *error = error_;
        return false;
    }
#ifndef VB_DOCUMENT_VIEWER_HAVE_OPENSSL
    Q_UNUSED(page); Q_UNUSED(x); Q_UNUSED(y); Q_UNUSED(w); Q_UNUSED(h);
    Q_UNUSED(certPath); Q_UNUSED(keyPath); Q_UNUSED(password);
    Q_UNUSED(reason); Q_UNUSED(location);
    error_ = QStringLiteral("OpenSSL support is not available in this build");
    if (error) *error = error_;
    return false;
#else
    SigningKeyMaterial material;
    QString loadError;
    if (!loadSigningKey(certPath, keyPath, password, &material, &loadError)) {
        error_ = loadError;
        if (error) *error = error_;
        return false;
    }
    const QString ownerName = certDisplayName(material.cert);
    OpenSslSigner *signer = newOpenSslSigner(material, ownerName);
    // newOpenSslSigner takes ownership of the OpenSSL handles.
    material = SigningKeyMaterial{};
    const QByteArray fieldName = QStringLiteral("VibraniumSignature%1")
        .arg(QDateTime::currentMSecsSinceEpoch()).toUtf8();
    const QByteArray reasonUtf8 = reason.trimmed().toUtf8();
    const QByteArray locationUtf8 = location.trimmed().toUtf8();
    bool ok = false;
    pdf_page *pg = nullptr;
    pdf_annot *widget = nullptr;
    pdf_obj *sigDict = nullptr;
    char *digestBuf = nullptr;
    char *nameStr = nullptr;
    char *infoStr = nullptr;
    pdf_pkcs7_distinguished_name *dn = nullptr;
    fz_display_list *dlist = nullptr;
    fz_var(pg);
    fz_var(widget);
    fz_var(sigDict);
    fz_var(digestBuf);
    fz_var(nameStr);
    fz_var(infoStr);
    fz_var(dn);
    fz_var(dlist);
    fz_try(ctx_)
    {
        pg = pdf_load_page(ctx_, doc_, page);
        if (!pg)
            fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Page index out of range");
        fz_rect bound = pdf_bound_page(ctx_, pg, FZ_CROP_BOX);
        const double pw = qMax(1.0, double(bound.x1 - bound.x0));
        const double ph = qMax(1.0, double(bound.y1 - bound.y0));
        double sw = qMax(8.0, qAbs(w));
        double sh = qMax(8.0, qAbs(h));
        sw = qMin(sw, pw);
        sh = qMin(sh, ph);
        const double sx = qBound(0.0, qMin(x, x + w), pw - sw);
        const double sy = qBound(0.0, qMin(y, y + h), ph - sh);
        const fz_rect rect = fz_make_rect(float(sx + bound.x0), float(sy + bound.y0),
                                          float(sx + sw + bound.x0), float(sy + sh + bound.y0));
        widget = pdf_create_signature_widget(ctx_, pg, const_cast<char *>(fieldName.constData()));
        if (!widget)
            fz_throw(ctx_, FZ_ERROR_GENERIC, "Could not create signature field");
        pdf_set_annot_rect(ctx_, widget, rect);

        const int64_t now = QDateTime::currentSecsSinceEpoch();
        dn = signer->base.get_signing_name(ctx_, &signer->base);
        const char *cn = (dn && dn->cn && *dn->cn) ? dn->cn : "Signature";
        nameStr = fz_strdup(ctx_, cn);
        infoStr = pdf_signature_info(ctx_, nameStr, dn,
                                      reasonUtf8.isEmpty() ? nullptr : reasonUtf8.constData(),
                                      locationUtf8.isEmpty() ? nullptr : locationUtf8.constData(),
                                      now, 1);
        if (!infoStr)
            infoStr = fz_strdup(ctx_, nameStr);
        dlist = pdf_signature_appearance_signed(ctx_, pdf_annot_rect(ctx_, widget),
                                                 pdf_annot_language(ctx_, (pdf_annot *)widget),
                                                 nullptr, nullptr, infoStr, 0);
        if (dlist)
            pdf_set_annot_appearance_from_display_list(ctx_, widget, "N", nullptr,
                                                       fz_identity, dlist);

        // Build the signature dictionary ourselves (instead of calling
        // pdf_sign_signature) so Reason, Location and Name are stored in the
        // value dictionary before the signature is registered for saving.
        // Any change after pdf_xref_store_unsaved_signature() opens a new
        // incremental section and breaks the signature byte range.
        pdf_obj *fieldObj = pdf_annot_obj(ctx_, widget);
        const int vnum = pdf_create_object(ctx_, doc_);
        pdf_obj *indv = pdf_new_indirect(ctx_, doc_, vnum, 0);
        pdf_dict_put_drop(ctx_, fieldObj, PDF_NAME(V), indv);
        sigDict = pdf_new_dict(ctx_, doc_, 12);
        pdf_update_object(ctx_, doc_, vnum, sigDict);
        pdf_dict_put_array(ctx_, sigDict, PDF_NAME(ByteRange), 4);
        const size_t maxDigest = signer->base.max_digest_size(ctx_, &signer->base);
        digestBuf = static_cast<char *>(fz_calloc(ctx_, maxDigest, 1));
        pdf_dict_put_string(ctx_, sigDict, PDF_NAME(Contents), digestBuf, maxDigest);
        pdf_dict_put(ctx_, sigDict, PDF_NAME(Filter), PDF_NAME(Adobe_PPKLite));
        pdf_dict_put(ctx_, sigDict, PDF_NAME(SubFilter), PDF_NAME(adbe_pkcs7_detached));
        pdf_dict_put(ctx_, sigDict, PDF_NAME(Type), PDF_NAME(Sig));
        pdf_dict_put_date(ctx_, sigDict, PDF_NAME(M), now);
        const QByteArray nameUtf8 = ownerName.toUtf8();
        if (!nameUtf8.isEmpty())
            pdf_dict_put_text_string(ctx_, sigDict, PDF_NAME(Name), nameUtf8.constData());
        if (!reasonUtf8.isEmpty())
            pdf_dict_put_text_string(ctx_, sigDict, PDF_NAME(Reason), reasonUtf8.constData());
        if (!locationUtf8.isEmpty())
            pdf_dict_put_text_string(ctx_, sigDict, PDF_NAME(Location), locationUtf8.constData());
        pdf_obj *refs = pdf_dict_put_array(ctx_, sigDict, PDF_NAME(Reference), 1);
        pdf_obj *ref = pdf_array_put_dict(ctx_, refs, 0, 4);
        pdf_dict_put(ctx_, ref, PDF_NAME(Data),
                     pdf_dict_get(ctx_, pdf_trailer(ctx_, doc_), PDF_NAME(Root)));
        pdf_dict_put(ctx_, ref, PDF_NAME(TransformMethod), PDF_NAME(FieldMDP));
        pdf_dict_put(ctx_, ref, PDF_NAME(Type), PDF_NAME(SigRef));
        pdf_obj *tp = pdf_dict_put_dict(ctx_, ref, PDF_NAME(TransformParams), 4);
        pdf_dict_put(ctx_, tp, PDF_NAME(Action), PDF_NAME(Include));
        pdf_dict_put(ctx_, tp, PDF_NAME(Type), PDF_NAME(TransformParams));
        pdf_dict_put(ctx_, tp, PDF_NAME(V), PDF_NAME(1_2));

        pdf_obj *form = pdf_dict_getp(ctx_, pdf_trailer(ctx_, doc_), "Root/AcroForm");
        if (!form) {
            pdf_obj *root = pdf_dict_get(ctx_, pdf_trailer(ctx_, doc_), PDF_NAME(Root));
            form = pdf_dict_put_dict(ctx_, root, PDF_NAME(AcroForm), 1);
        }
        const int sigFlags = pdf_to_int(ctx_, pdf_dict_get(ctx_, form, PDF_NAME(SigFlags)));
        if ((sigFlags & 3) != 3)
            pdf_dict_put_int(ctx_, form, PDF_NAME(SigFlags), sigFlags | 3);

        pdf_xref_store_unsaved_signature(ctx_, doc_, fieldObj, &signer->base);
        ok = true;
        pendingDigitalSignature_ = true;
    }
    fz_always(ctx_)
    {
        if (dlist)
            fz_drop_display_list(ctx_, dlist);
        if (dn)
            pdf_signature_drop_distinguished_name(ctx_, dn);
        if (nameStr)
            fz_free(ctx_, nameStr);
        if (infoStr)
            fz_free(ctx_, infoStr);
        if (digestBuf)
            fz_free(ctx_, digestBuf);
        if (sigDict)
            pdf_drop_obj(ctx_, sigDict);
        if (widget)
            pdf_drop_annot(ctx_, widget);
        if (pg)
            pdf_drop_page(ctx_, pg);
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    // The document kept its own signer reference when the signature was
    // stored; release ours. If signing failed this frees the key material.
    pdf_drop_signer(ctx_, &signer->base);
    if (!ok && error)
        *error = error_;
    return ok;
#endif
}

QVariantList DocumentViewerDoc::signatures(QString *error)
{
    // Inspect all PDF signature fields and return the verified status,
    // signer, timestamp and coverage summary for each one. Verification is
    // best effort and only available for PDF documents with OpenSSL; errors
    // are kept on the document and copied to the optional error string.
    error_.clear();
    if (error)
        error->clear();
    QVariantList out;
    if (!fzDoc_) {
        error_ = QStringLiteral("No document open");
        if (error) *error = error_;
        return out;
    }
    if (!doc_) {
        error_ = QStringLiteral("Signatures are only available in PDF documents");
        if (error) *error = error_;
        return out;
    }
#ifdef VB_DOCUMENT_VIEWER_HAVE_OPENSSL
    OpenSslVerifier verifier;
    verifier.base.drop = verifierDrop;
    verifier.base.check_certificate = verifierCheckCertificate;
    verifier.base.check_digest = verifierCheckDigest;
    verifier.base.get_signatory = verifierGetSignatory;
#endif
    fz_try(ctx_)
    {
        const int pages = pdf_count_pages(ctx_, doc_);
        for (int p = 0; p < pages; ++p) {
            pdf_page *pg = pdf_load_page(ctx_, doc_, p);
            if (!pg)
                continue;
            fz_try(ctx_)
            {
                for (pdf_annot *w = pdf_first_widget(ctx_, pg); w; w = pdf_next_widget(ctx_, w)) {
                    if (pdf_widget_type(ctx_, w) != PDF_WIDGET_TYPE_SIGNATURE)
                        continue;
                    pdf_obj *field = pdf_annot_obj(ctx_, w);
                    const bool isSigned = pdf_signature_is_signed(ctx_, doc_, field) != 0;
                    QVariantMap m;
                    m.insert(QStringLiteral("page"), p);
                    m.insert(QStringLiteral("signed"), isSigned);
                    const char *fieldText = pdf_dict_get_text_string_opt(ctx_, field, PDF_NAME(T));
                    m.insert(QStringLiteral("field"), fieldText ? QString::fromUtf8(fieldText) : QString());
                    QString signerName, reason, location, date;
                    pdf_obj *sig = pdf_dict_get(ctx_, field, PDF_NAME(V));
                    if (isSigned && sig && pdf_is_dict(ctx_, sig)) {
                        const char *n = pdf_dict_get_text_string_opt(ctx_, sig, PDF_NAME(Name));
                        const char *r = pdf_dict_get_text_string_opt(ctx_, sig, PDF_NAME(Reason));
                        const char *l = pdf_dict_get_text_string_opt(ctx_, sig, PDF_NAME(Location));
                        const char *d = pdf_dict_get_text_string_opt(ctx_, sig, PDF_NAME(M));
                        signerName = n ? QString::fromUtf8(n) : QString();
                        reason = r ? QString::fromUtf8(r) : QString();
                        location = l ? QString::fromUtf8(l) : QString();
                        date = d ? QString::fromUtf8(d) : QString();
                    }
#ifdef VB_DOCUMENT_VIEWER_HAVE_OPENSSL
                    if (isSigned && signerName.isEmpty()) {
                        pdf_pkcs7_distinguished_name *dn =
                            pdf_signature_get_widget_signatory(ctx_, &verifier.base, w);
                        if (dn) {
                            if (dn->cn && *dn->cn) signerName = QString::fromUtf8(dn->cn);
                            else if (dn->o && *dn->o) signerName = QString::fromUtf8(dn->o);
                            pdf_signature_drop_distinguished_name(ctx_, dn);
                        }
                    }
#endif
                    m.insert(QStringLiteral("name"), signerName);
                    m.insert(QStringLiteral("reason"), reason);
                    m.insert(QStringLiteral("location"), location);
                    m.insert(QStringLiteral("date"), date);
                    bool valid = false;
                    QString status;
#ifdef VB_DOCUMENT_VIEWER_HAVE_OPENSSL
                    if (isSigned) {
                        const pdf_signature_error err = pdf_check_widget_digest(ctx_, &verifier.base, w);
                        valid = err == PDF_SIGNATURE_ERROR_OKAY;
                        const char *desc = pdf_signature_error_description(err);
                        status = desc ? QString::fromUtf8(desc) : QStringLiteral("Signature check failed");
                    } else {
                        status = QStringLiteral("Unsigned");
                    }
#else
                    status = isSigned ? QStringLiteral("Signed (verification unavailable)")
                                      : QStringLiteral("Unsigned");
#endif
                    m.insert(QStringLiteral("valid"), valid);
                    m.insert(QStringLiteral("status"), status);
                    out.append(m);
                }
            }
            fz_always(ctx_) { pdf_drop_page(ctx_, pg); }
            fz_catch(ctx_) { fz_rethrow(ctx_); }
        }
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        if (error)
            *error = error_;
        out.clear();
    }
    return out;
}

bool DocumentViewerDoc::addRedaction(int page, double x0, double y0, double x1, double y1, QString *error)
{
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        fz_rect bound = pdf_bound_page(ctx_, pg, FZ_CROP_BOX);
        fz_rect fitz = fz_make_rect(float(qMin(x0, x1) + bound.x0), float(qMin(y0, y1) + bound.y0),
                                    float(qMax(x0, x1) + bound.x0), float(qMax(y0, y1) + bound.y0));
        fz_quad quad = fz_quad_from_rect(fitz);
        pdf_annot *annot = pdf_create_annot(ctx_, pg, PDF_ANNOT_REDACT);
        fz_var(annot);
        fz_try(ctx_)
        {
            pdf_set_annot_quad_points(ctx_, annot, 1, &quad);
            float black[3] = {0, 0, 0};
            pdf_set_annot_color(ctx_, annot, 3, black);
            pdf_update_annot(ctx_, annot);
        }
        fz_always(ctx_) { pdf_drop_annot(ctx_, annot); }
        fz_catch(ctx_)
        {
            pdf_drop_page(ctx_, pg);
            fz_rethrow(ctx_);
        }
        pdf_drop_page(ctx_, pg);
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::applyRedactions(int page, QString *error)
{
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        const int firstPage = page < 0 ? 0 : page;
        const int lastPage = page < 0 ? pdf_count_pages(ctx_, doc_) : page + 1;
        pdf_page *pg = nullptr;
        fz_var(pg);
        for (int p = firstPage; p < lastPage; ++p) {
            pg = pdf_load_page(ctx_, doc_, p);
            fz_try(ctx_)
            {
                for (int guard = 0; guard < 10000; ++guard) {
                    pdf_annot *target = nullptr;
                    for (pdf_annot *a = pdf_first_annot(ctx_, pg); a; a = pdf_next_annot(ctx_, a)) {
                        if (pdf_annot_type(ctx_, a) == PDF_ANNOT_REDACT) {
                            target = a;
                            break;
                        }
                    }
                    if (!target)
                        break;
                    pdf_redact_options opts = {};
                    opts.text = PDF_REDACT_TEXT_REMOVE;
                    opts.image_method = PDF_REDACT_IMAGE_PIXELS;
                    opts.line_art = PDF_REDACT_LINE_ART_REMOVE_IF_TOUCHED;
                    opts.black_boxes = 1;
                    pdf_apply_redaction(ctx_, target, &opts);
                }
            }
            fz_always(ctx_)
            {
                if (pg)
                    pdf_drop_page(ctx_, pg);
                pg = nullptr;
            }
            fz_catch(ctx_)
            {
                fz_rethrow(ctx_);
            }
        }
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::discardRedactions(QString *error)
{
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        const int pages = pdf_count_pages(ctx_, doc_);
        for (int page = 0; page < pages; ++page) {
            pdf_page *pg = pdf_load_page(ctx_, doc_, page);
            fz_try(ctx_)
            {
                for (int guard = 0; guard < 10000; ++guard) {
                    pdf_annot *target = nullptr;
                    for (pdf_annot *a = pdf_first_annot(ctx_, pg); a; a = pdf_next_annot(ctx_, a)) {
                        if (pdf_annot_type(ctx_, a) == PDF_ANNOT_REDACT) {
                            target = a;
                            break;
                        }
                    }
                    if (!target)
                        break;
                    pdf_delete_annot(ctx_, pg, target);
                }
            }
            fz_always(ctx_)
            {
                pdf_drop_page(ctx_, pg);
            }
            fz_catch(ctx_)
            {
                fz_rethrow(ctx_);
            }
        }
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

static void translateAnnotation(fz_context *ctx, pdf_annot *annot, float fdx, float fdy)
{
    enum pdf_annot_type t = pdf_annot_type(ctx, annot);
    int quadCount = (t == PDF_ANNOT_HIGHLIGHT || t == PDF_ANNOT_UNDERLINE ||
                     t == PDF_ANNOT_STRIKE_OUT || t == PDF_ANNOT_SQUIGGLY ||
                     t == PDF_ANNOT_REDACT)
                        ? pdf_annot_quad_point_count(ctx, annot)
                        : 0;
    if (quadCount > 0) {
        std::vector<fz_quad> quads;
        quads.resize(static_cast<size_t>(quadCount));
        for (int i = 0; i < quadCount; ++i) {
            fz_quad q = pdf_annot_quad_point(ctx, annot, i);
            fz_point pts[4] = {q.ul, q.ur, q.ll, q.lr};
            for (int k = 0; k < 4; ++k) {
                pts[k].x += fdx;
                pts[k].y += fdy;
            }
            quads[size_t(i)] = makeQuad(pts[0], pts[1], pts[2], pts[3]);
        }
        pdf_set_annot_quad_points(ctx, annot, quadCount, quads.data());
    }
    if (t == PDF_ANNOT_INK && pdf_annot_ink_list_count(ctx, annot) > 0) {
        int sn = pdf_annot_ink_list_count(ctx, annot);
        std::vector<int> counts;
        std::vector<fz_point> pts;
        for (int s = 0; s < sn; ++s) {
            int pn = pdf_annot_ink_list_stroke_count(ctx, annot, s);
            for (int p = 0; p < pn; ++p) {
                fz_point pt = pdf_annot_ink_list_stroke_vertex(ctx, annot, s, p);
                pt.x += fdx;
                pt.y += fdy;
                pts.push_back(pt);
            }
            counts.push_back(pn);
        }
        pdf_set_annot_ink_list(ctx, annot, sn, counts.data(), pts.data());
    }
    if (t == PDF_ANNOT_LINE) {
        fz_point a = fz_make_point(0, 0), b = fz_make_point(0, 0);
        pdf_annot_line(ctx, annot, &a, &b);
        a.x += fdx;
        a.y += fdy;
        b.x += fdx;
        b.y += fdy;
        pdf_set_annot_line(ctx, annot, a, b);
    }
    if (t == PDF_ANNOT_FREE_TEXT || t == PDF_ANNOT_TEXT || t == PDF_ANNOT_SQUARE ||
        t == PDF_ANNOT_CIRCLE || t == PDF_ANNOT_STAMP) {
        fz_rect old = pdf_annot_rect(ctx, annot);
        fz_rect moved = old;
        moved.x0 += fdx;
        moved.y0 += fdy;
        moved.x1 += fdx;
        moved.y1 += fdy;
        pdf_set_annot_rect(ctx, annot, moved);
    }
    pdf_set_annot_modification_date(ctx, annot, int64_t(QDateTime::currentSecsSinceEpoch()));
    pdf_update_annot(ctx, annot);
    refreshCustomShapeAppearance(ctx, annot);
    refreshAnnotationAppearance(ctx, annot);
}

bool DocumentViewerDoc::moveAnnotation(int page, int index, double dx, double dy, QString *error)
{
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        bool found = false;
        pdf_annot *annot = nthAnnotation(ctx_, pg, index, &found);
        if (!found || !annot) {
            pdf_drop_page(ctx_, pg);
            fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Annotation index out of range");
        }
        fz_try(ctx_)
        {
            translateAnnotation(ctx_, annot, float(dx), float(dy));
        }
        fz_catch(ctx_)
        {
            pdf_drop_page(ctx_, pg);
            fz_rethrow(ctx_);
        }
        pdf_drop_page(ctx_, pg);
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::moveAnnotationToPage(int page, int index, int toPage, double x, double y,
                                  QString *error)
{
    if (!beginEdit(error))
        return false;
    if (page == toPage) {
        // Same page: caller gives the new fitz top-left; compute the delta from
        // the annotation's current bounds.
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        fz_rect bound = pdf_bound_page(ctx_, pg, FZ_CROP_BOX);
        bool found = false;
        pdf_annot *annot = nthAnnotation(ctx_, pg, index, &found);
        if (!found || !annot) {
            pdf_drop_page(ctx_, pg);
            error_ = QStringLiteral("Annotation index out of range");
            if (error)
                *error = error_;
            return false;
        }
        fz_rect display = pdf_bound_annot(ctx_, annot);
        display.x0 -= bound.x0;
        display.y0 -= bound.y0;
        const double dx = x - display.x0;
        const double dy = y - display.y0;
        pdf_drop_page(ctx_, pg);
        return moveAnnotation(page, index, dx, dy, error);
    }
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_page *srcPg = pdf_load_page(ctx_, doc_, page);
        pdf_page *dstPg = nullptr;
        fz_var(dstPg);
        fz_try(ctx_)
        {
            fz_rect bound = pdf_bound_page(ctx_, srcPg, FZ_CROP_BOX);
            bool found = false;
            pdf_annot *annot = nthAnnotation(ctx_, srcPg, index, &found);
            if (!found || !annot)
                fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Annotation index out of range");
            fz_rect display = pdf_bound_annot(ctx_, annot);
            display.x0 -= bound.x0;
            display.y0 -= bound.y0;
            const float dx = float(x - display.x0);
            const float dy = float(y - display.y0);
            translateAnnotation(ctx_, annot, dx, dy);

            pdf_obj *annotObj = pdf_annot_obj(ctx_, annot);
            pdf_keep_obj(ctx_, annotObj);
            fz_try(ctx_)
            {
                pdf_obj *srcPageObj = pdf_lookup_page_obj(ctx_, doc_, page);
                pdf_obj *srcAnnots = pdf_dict_get(ctx_, srcPageObj, PDF_NAME(Annots));
                const int at = pdf_array_find(ctx_, srcAnnots, annotObj);
                if (at >= 0)
                    pdf_array_delete(ctx_, srcAnnots, at);
                pdf_obj *dstPageObj = pdf_lookup_page_obj(ctx_, doc_, toPage);
                pdf_obj *dstAnnots = pdf_dict_get(ctx_, dstPageObj, PDF_NAME(Annots));
                if (!pdf_is_array(ctx_, dstAnnots))
                    dstAnnots = pdf_dict_put_array(ctx_, dstPageObj, PDF_NAME(Annots), 0);
                pdf_array_push(ctx_, dstAnnots, annotObj);
                pdf_dict_put(ctx_, annotObj, PDF_NAME(P), dstPageObj);
                dstPg = pdf_load_page(ctx_, doc_, toPage);
                if (dstPg) {
                    bool dstFound = false;
                    pdf_annot *moved = nthAnnotation(ctx_, dstPg,
                        int(pdf_array_len(ctx_, dstAnnots)) - 1, &dstFound);
                    if (dstFound && moved) {
                        pdf_update_annot(ctx_, moved);
                        refreshCustomShapeAppearance(ctx_, moved);
                    }
                }
            }
            fz_always(ctx_) { pdf_drop_obj(ctx_, annotObj); }
            fz_catch(ctx_) { fz_rethrow(ctx_); }
        }
        fz_always(ctx_)
        {
            if (dstPg)
                pdf_drop_page(ctx_, dstPg);
            pdf_drop_page(ctx_, srcPg);
        }
        fz_catch(ctx_) { fz_rethrow(ctx_); }
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::deleteAnnotation(int page, int index, QString *error)
{
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        bool found = false;
        pdf_annot *annot = nthAnnotation(ctx_, pg, index, &found);
        if (!found || !annot) {
            pdf_drop_page(ctx_, pg);
            fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Annotation index out of range");
        }
        pdf_delete_annot(ctx_, pg, annot);
        pdf_drop_page(ctx_, pg);
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::setAnnotationContents(int page, int index, const QString &text, QString *error)
{
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        bool found = false;
        pdf_annot *annot = nthAnnotation(ctx_, pg, index, &found);
        if (!found || !annot) {
            pdf_drop_page(ctx_, pg);
            fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Annotation index out of range");
        }
        pdf_set_annot_contents(ctx_, annot, text.toUtf8().constData());
        if (pdf_annot_type(ctx_, annot) == PDF_ANNOT_FREE_TEXT) {
            const QColor c = freeTextColor(ctx_, annot);
            applyFreeTextAppearance(ctx_, annot, text, c);
        } else {
            pdf_update_annot(ctx_, annot);
        }
        pdf_drop_page(ctx_, pg);
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::setAnnotationDetails(int page, int index, const QString &text, const QString &author,
                                  QString *error)
{
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        bool found = false;
        pdf_annot *annot = nthAnnotation(ctx_, pg, index, &found);
        if (!found || !annot) {
            pdf_drop_page(ctx_, pg);
            fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Annotation index out of range");
        }
        pdf_set_annot_contents(ctx_, annot, text.toUtf8().constData());
        if (author.trimmed().isEmpty())
            pdf_dict_del(ctx_, pdf_annot_obj(ctx_, annot), PDF_NAME(T));
        else
            pdf_set_annot_author(ctx_, annot, author.toUtf8().constData());
                    pdf_set_annot_modification_date(ctx_, annot, int64_t(QDateTime::currentSecsSinceEpoch()));
        if (pdf_annot_type(ctx_, annot) == PDF_ANNOT_FREE_TEXT) {
            const char *raw = pdf_annot_contents(ctx_, annot);
            const QColor c = freeTextColor(ctx_, annot);
            applyFreeTextAppearance(ctx_, annot, raw ? QString::fromUtf8(raw) : QString(), c);
        } else {
            pdf_update_annot(ctx_, annot);
        }
        pdf_drop_page(ctx_, pg);
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::setAnnotationColor(int page, int index, const QColor &color, QString *error)
{
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        bool found = false;
        pdf_annot *annot = nthAnnotation(ctx_, pg, index, &found);
        if (!found || !annot) {
            pdf_drop_page(ctx_, pg);
            fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Annotation index out of range");
        }
        int cn = 0;
        float col[4];
        colorToPdf(color, &cn, col);
        pdf_obj *annotObj = pdf_annot_obj(ctx_, annot);
        QString customShape;
        bool customFill = false;
        if (readCustomShape(ctx_, annot, &customShape, &customFill)) {
            pdf_set_annot_color(ctx_, annot, cn, col);
            const float lw = float(qBound(0.3, double(pdf_annot_border_width(ctx_, annot)), 80.0));
            pdf_update_annot(ctx_, annot);
            float c3[3] = {col[0], col[1], col[2]};
            setCustomShapeAppearance(ctx_, annot, customShape, customFill, c3, lw);
        } else if (pdf_annot_type(ctx_, annot) == PDF_ANNOT_FREE_TEXT) {
            const char *font = "Helv";
            float fsize = 12.0f;
            int oldN = 0;
            float oldC[4] = {0, 0, 0, 0};
            pdf_annot_default_appearance(ctx_, annot, &font, &fsize, &oldN, oldC);
            Q_UNUSED(font);
            Q_UNUSED(fsize);
            Q_UNUSED(oldN);
            Q_UNUSED(oldC);
            const char *raw = pdf_annot_contents(ctx_, annot);
            Q_UNUSED(cn);
            Q_UNUSED(col);
            applyFreeTextAppearance(ctx_, annot, raw ? QString::fromUtf8(raw) : QString(), color);
            pdf_dict_del(ctx_, annotObj, PDF_NAME(C));
        } else {
            pdf_set_annot_color(ctx_, annot, cn, col);
            pdf_update_annot(ctx_, annot);
            refreshAnnotationAppearance(ctx_, annot);
        }
        pdf_drop_page(ctx_, pg);
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::resizeAnnotation(int page, int index, double x0, double y0, double x1, double y1,
                              bool proportional, QString *error)
{
    // Resize an existing annotation to the supplied rectangle. The edit is
    // recorded on the document's undo/revision state and MuPDF's annotation
    // appearance is rebuilt so the change is visible immediately. When
    // proportional is set, the original aspect ratio is preserved around
    // the rectangle's centre.
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        fz_rect bound = pdf_bound_page(ctx_, pg, FZ_CROP_BOX);
        bool found = false;
        pdf_annot *annot = nthAnnotation(ctx_, pg, index, &found);
        if (!found || !annot) {
            pdf_drop_page(ctx_, pg);
            fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Annotation index out of range");
        }
        enum pdf_annot_type t = pdf_annot_type(ctx_, annot);
        fz_rect old = pdf_bound_annot(ctx_, annot);
        old.x0 -= bound.x0;
        old.y0 -= bound.y0;
        old.x1 -= bound.x0;
        old.y1 -= bound.y0;
        old = normRect(old);
        double ox0 = old.x0, oy0 = old.y0, ox1 = old.x1, oy1 = old.y1;
        if (ox1 - ox0 < 1.0) ox1 = ox0 + 1.0;
        if (oy1 - oy0 < 1.0) oy1 = oy0 + 1.0;
        double nx0 = qMin(x0, x1), ny0 = qMin(y0, y1);
        double nx1 = qMax(x0, x1), ny1 = qMax(y0, y1);
        if (nx1 - nx0 < 3.0) nx1 = nx0 + 3.0;
        if (ny1 - ny0 < 3.0) ny1 = ny0 + 3.0;

        bool imageStamp = false;
        bool stretch = false;
        double imageAspect = 0.0;
        pdf_obj *annotObj = pdf_annot_obj(ctx_, annot);
        if (t == PDF_ANNOT_STAMP) {
            pdf_obj *stampFlag = pdf_dict_gets(ctx_, annotObj, "VbImageStamp");
            if (stampFlag && pdf_is_string(ctx_, stampFlag)) {
                imageStamp = true;
                pdf_obj *aspectObj = pdf_dict_gets(ctx_, annotObj, "VbImageAspect");
                if (aspectObj && pdf_is_number(ctx_, aspectObj))
                    imageAspect = double(pdf_to_real(ctx_, aspectObj));
                pdf_obj *stretchObj = pdf_dict_gets(ctx_, annotObj, "VbImageStretch");
                stretch = stretchObj && pdf_is_string(ctx_, stretchObj)
                    && QString::fromUtf8(pdf_to_text_string(ctx_, stretchObj)) == QStringLiteral("1");
            }
        }
        bool signature = false;
        pdf_obj *sigFlag = pdf_dict_gets(ctx_, annotObj, "VbSignature");
        if (sigFlag && pdf_is_string(ctx_, sigFlag))
            signature = true;
        const double pageW = qMax(1.0, double(bound.x1 - bound.x0));
        const double pageH = qMax(1.0, double(bound.y1 - bound.y0));
        nx0 = qBound(0.0, nx0, pageW);
        nx1 = qBound(0.0, nx1, pageW);
        ny0 = qBound(0.0, ny0, pageH);
        ny1 = qBound(0.0, ny1, pageH);
        if (nx1 - nx0 < 3.0) {
            nx0 = qBound(0.0, nx0, pageW - 3.0);
            nx1 = nx0 + 3.0;
        }
        if (ny1 - ny0 < 3.0) {
            ny0 = qBound(0.0, ny0, pageH - 3.0);
            ny1 = ny0 + 3.0;
        }
        if (imageAspect <= 0.01)
            imageAspect = (ox1 - ox0) / qMax(1.0, oy1 - oy0);
        const double oldAspect = (ox1 - ox0) / qMax(1.0, oy1 - oy0);
        const bool lockAspect = (imageStamp && !stretch) || signature
            || (proportional && !imageStamp);
        const double aspect = (imageStamp && !stretch) ? imageAspect
            : (signature ? oldAspect : imageAspect);
        if (lockAspect) {
            double tw = nx1 - nx0;
            double th = ny1 - ny0;
            if (proportional || imageStamp || signature) {
                if (tw / qMax(1.0, th) > aspect)
                    tw = th * aspect;
                else
                    th = tw / aspect;
                const double maxW = pageW;
                const double maxH = pageH;
                if (tw > maxW) { tw = maxW; th = tw / aspect; }
                if (th > maxH) { th = maxH; tw = th * aspect; }
                const double cx = qBound(tw * 0.5, (nx0 + nx1) * 0.5, pageW - tw * 0.5);
                const double cy = qBound(th * 0.5, (ny0 + ny1) * 0.5, pageH - th * 0.5);
                nx0 = cx - tw * 0.5;
                nx1 = cx + tw * 0.5;
                ny0 = cy - th * 0.5;
                ny1 = cy + th * 0.5;
            }
        }
        const double sx = (nx1 - nx0) / qMax(1.0, ox1 - ox0);
        const double sy = (ny1 - ny0) / qMax(1.0, oy1 - oy0);
        const double oldPx0 = ox0 + bound.x0, oldPy0 = oy0 + bound.y0;
        const double newPx0 = nx0 + bound.x0, newPy0 = ny0 + bound.y0;
        const double newPx1 = nx1 + bound.x0, newPy1 = ny1 + bound.y0;
        std::function<double(double)> tx = [&](double x) { return newPx0 + (x - oldPx0) * sx; };
        std::function<double(double)> ty = [&](double y) { return newPy0 + (y - oldPy0) * sy; };
        // MuPDF pads the Ink annotation bounds around its points. Scale the
        // points so the final bounds match the requested rectangle exactly,
        // otherwise the fixed padding distorts the outer aspect ratio.
        if (t == PDF_ANNOT_INK) {
            const int sn = pdf_annot_ink_list_count(ctx_, annot);
            bool have = false;
            double px0 = 0, py0 = 0, px1 = 0, py1 = 0;
            for (int si = 0; si < sn; ++si) {
                const int pn = pdf_annot_ink_list_stroke_count(ctx_, annot, si);
                for (int pi = 0; pi < pn; ++pi) {
                    const fz_point pt = pdf_annot_ink_list_stroke_vertex(ctx_, annot, si, pi);
                    const double rx = double(pt.x - bound.x0), ry = double(pt.y - bound.y0);
                    if (!have) { px0 = px1 = rx; py0 = py1 = ry; have = true; }
                    else { px0 = qMin(px0, rx); px1 = qMax(px1, rx); py0 = qMin(py0, ry); py1 = qMax(py1, ry); }
                }
            }
            if (have && px1 - px0 > 0.01 && py1 - py0 > 0.01) {
                const double padL = qMax(0.0, px0 - ox0);
                const double padR = qMax(0.0, ox1 - px1);
                const double padT = qMax(0.0, py0 - oy0);
                const double padB = qMax(0.0, oy1 - py1);
                const double npx0 = nx0 + padL;
                const double npx1 = qMax(npx0 + 0.5, nx1 - padR);
                const double npy0 = ny0 + padT;
                const double npy1 = qMax(npy0 + 0.5, ny1 - padB);
                const double npsx = (npx1 - npx0) / (px1 - px0);
                const double npsy = (npy1 - npy0) / (py1 - py0);
                const double opx0 = px0 + bound.x0, opy0 = py0 + bound.y0;
                const double cpx0 = npx0 + bound.x0, cpy0 = npy0 + bound.y0;
                tx = [cpx0, opx0, npsx](double x) { return cpx0 + (x - opx0) * npsx; };
                ty = [cpy0, opy0, npsy](double y) { return cpy0 + (y - opy0) * npsy; };
            }
        }
        const fz_rect newRect = fz_make_rect(float(newPx0), float(newPy0), float(newPx1), float(newPy1));

        fz_try(ctx_)
        {
            if (t == PDF_ANNOT_HIGHLIGHT || t == PDF_ANNOT_UNDERLINE ||
                t == PDF_ANNOT_STRIKE_OUT || t == PDF_ANNOT_SQUIGGLY ||
                t == PDF_ANNOT_REDACT) {
                const int n = pdf_annot_quad_point_count(ctx_, annot);
                std::vector<fz_quad> quads;
                quads.reserve(size_t(qMax(0, n)));
                for (int i = 0; i < n; ++i) {
                    fz_quad q = pdf_annot_quad_point(ctx_, annot, i);
                    fz_point pts[4] = {q.ul, q.ur, q.ll, q.lr};
                    for (int k = 0; k < 4; ++k) {
                        pts[k].x = float(tx(pts[k].x));
                        pts[k].y = float(ty(pts[k].y));
                    }
                    quads.push_back(makeQuad(pts[0], pts[1], pts[2], pts[3]));
                }
                if (!quads.empty())
                    pdf_set_annot_quad_points(ctx_, annot, int(quads.size()), quads.data());
            } else if (t == PDF_ANNOT_INK) {
                const int sn = pdf_annot_ink_list_count(ctx_, annot);
                std::vector<int> counts;
                std::vector<fz_point> pts;
                for (int s = 0; s < sn; ++s) {
                    const int pn = pdf_annot_ink_list_stroke_count(ctx_, annot, s);
                    for (int p = 0; p < pn; ++p) {
                        fz_point pt = pdf_annot_ink_list_stroke_vertex(ctx_, annot, s, p);
                        pt.x = float(tx(pt.x));
                        pt.y = float(ty(pt.y));
                        pts.push_back(pt);
                    }
                    counts.push_back(pn);
                }
                if (!pts.empty())
                    pdf_set_annot_ink_list(ctx_, annot, int(counts.size()), counts.data(), pts.data());
            } else if (t == PDF_ANNOT_LINE) {
                fz_point a = fz_make_point(0, 0), b = fz_make_point(0, 0);
                pdf_annot_line(ctx_, annot, &a, &b);
                a.x = float(tx(a.x));
                a.y = float(ty(a.y));
                b.x = float(tx(b.x));
                b.y = float(ty(b.y));
                pdf_set_annot_line(ctx_, annot, a, b);
            } else if (t == PDF_ANNOT_FREE_TEXT) {
                Q_UNUSED(proportional);
                pdf_set_annot_rect(ctx_, annot, newRect);
            } else if (t == PDF_ANNOT_SQUARE || t == PDF_ANNOT_CIRCLE ||
                       t == PDF_ANNOT_STAMP || t == PDF_ANNOT_TEXT) {
                pdf_set_annot_rect(ctx_, annot, newRect);
            }
            pdf_set_annot_modification_date(ctx_, annot, int64_t(QDateTime::currentSecsSinceEpoch()));
            pdf_update_annot(ctx_, annot);
            refreshAnnotationAppearance(ctx_, annot);
            if (t == PDF_ANNOT_FREE_TEXT) {
                const char *raw = pdf_annot_contents(ctx_, annot);
                const QColor c = freeTextColor(ctx_, annot);
                applyFreeTextAppearance(ctx_, annot, raw ? QString::fromUtf8(raw) : QString(), c);
            }
            if (t == PDF_ANNOT_SQUARE)
                refreshCustomShapeAppearance(ctx_, annot);
        }
        fz_catch(ctx_)
        {
            pdf_drop_page(ctx_, pg);
            fz_rethrow(ctx_);
        }
        pdf_drop_page(ctx_, pg);
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::setImageShadow(int page, int index, bool shadow, QString *error)
{
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        fz_rect bound = pdf_bound_page(ctx_, pg, FZ_CROP_BOX);
        Q_UNUSED(bound);
        bool found = false;
        pdf_annot *annot = nthAnnotation(ctx_, pg, index, &found);
        if (!found || !annot || pdf_annot_type(ctx_, annot) != PDF_ANNOT_STAMP) {
            pdf_drop_page(ctx_, pg);
            fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Annotation is not an image stamp");
        }
        bool isImage = false;
        if (annot) {
            pdf_obj *obj = pdf_annot_obj(ctx_, annot);
            pdf_obj *flag = pdf_dict_gets(ctx_, obj, "VbImageStamp");
            isImage = flag && pdf_is_string(ctx_, flag);
        }
        if (!isImage) {
            pdf_drop_page(ctx_, pg);
            fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Annotation is not an imported image");
        }
        fz_try(ctx_)
        {
            pdf_obj *obj = pdf_annot_obj(ctx_, annot);
            pdf_obj *shadowObj = pdf_dict_gets(ctx_, obj, "VbImageShadow");
            const bool current = shadowObj && pdf_is_string(ctx_, shadowObj)
                && QString::fromUtf8(pdf_to_text_string(ctx_, shadowObj)) == QStringLiteral("1");
            if (current != shadow) {
                QImage original = loadOriginalImage(ctx_, obj);
                if (original.isNull()) {
                    original = imageFromStampObject(ctx_, doc_, annot);
                    if (!original.isNull())
                        storeOriginalImage(ctx_, doc_, obj, original);
                }
                if (original.isNull())
                    fz_throw(ctx_, FZ_ERROR_GENERIC, "Could not recover the original image");
                const QImage target = shadow ? imageWithDropShadow(original) : original;
                fz_image *img2 = nullptr;
                fz_var(img2);
                fz_try(ctx_)
                {
                    img2 = imageToFz(ctx_, target);
                    if (!img2)
                        fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Invalid stamp image");
                    pdf_set_annot_stamp_image(ctx_, annot, img2);
                }
                fz_always(ctx_)
                {
                    if (img2)
                        fz_drop_image(ctx_, img2);
                }
                fz_catch(ctx_)
                {
                    fz_rethrow(ctx_);
                }
                // The shadow image carries proportional transparent padding;
                // scale the annotation rect so the visible image keeps its size.
                fz_rect r = pdf_annot_rect(ctx_, annot);
                const double scale = shadow ? kImageShadowRectScale
                                            : kImageShadowContentScale;
                const double cx = (r.x0 + r.x1) * 0.5;
                const double cy = (r.y0 + r.y1) * 0.5;
                const double hw = (r.x1 - r.x0) * 0.5 * scale;
                const double hh = (r.y1 - r.y0) * 0.5 * scale;
                pdf_set_annot_rect(ctx_, annot,
                    fz_make_rect(float(cx - hw), float(cy - hh),
                                 float(cx + hw), float(cy + hh)));
                pdf_dict_puts_drop(ctx_, obj, "VbImageShadow",
                                   pdf_new_text_string(ctx_, shadow ? "1" : "0"));
                pdf_set_annot_modification_date(ctx_, annot,
                                                int64_t(QDateTime::currentSecsSinceEpoch()));
                pdf_update_annot(ctx_, annot);
            }
            ok = true;
        }
        fz_catch(ctx_)
        {
            pdf_drop_page(ctx_, pg);
            fz_rethrow(ctx_);
        }
        pdf_drop_page(ctx_, pg);
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::setImageStampMode(int page, int index, bool stretch, QString *error)
{
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        fz_rect bound = pdf_bound_page(ctx_, pg, FZ_CROP_BOX);
        bool found = false;
        pdf_annot *annot = nthAnnotation(ctx_, pg, index, &found);
        if (!found || !annot || pdf_annot_type(ctx_, annot) != PDF_ANNOT_STAMP) {
            pdf_drop_page(ctx_, pg);
            fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Annotation is not an image stamp");
        }
        bool isImage = false;
        double aspect = 0.0;
        if (annot) {
            pdf_obj *obj = pdf_annot_obj(ctx_, annot);
            pdf_obj *flag = pdf_dict_gets(ctx_, obj, "VbImageStamp");
            isImage = flag && pdf_is_string(ctx_, flag);
            pdf_obj *aspectObj = pdf_dict_gets(ctx_, obj, "VbImageAspect");
            if (aspectObj && pdf_is_number(ctx_, aspectObj))
                aspect = double(pdf_to_real(ctx_, aspectObj));
        }
        if (!isImage) {
            pdf_drop_page(ctx_, pg);
            fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Annotation is not an imported image");
        }
        fz_try(ctx_)
        {
            pdf_obj *obj = pdf_annot_obj(ctx_, annot);
            pdf_dict_puts_drop(ctx_, obj, "VbImageStretch",
                               pdf_new_text_string(ctx_, stretch ? "1" : "0"));
            if (!stretch) {
                fz_rect r = pdf_annot_rect(ctx_, annot);
                fz_rect disp = r;
                disp.x0 -= bound.x0; disp.y0 -= bound.y0;
                disp.x1 -= bound.x0; disp.y1 -= bound.y0;
                disp = normRect(disp);
                if (aspect <= 0.01)
                    aspect = (disp.x1 - disp.x0) / qMax(1.0, disp.y1 - disp.y0);
                double w = disp.x1 - disp.x0;
                double h = disp.y1 - disp.y0;
                if (w / qMax(1.0, h) > aspect)
                    w = h * aspect;
                else
                    h = w / aspect;
                const double cx = (disp.x0 + disp.x1) * 0.5;
                const double cy = (disp.y0 + disp.y1) * 0.5;
                pdf_set_annot_rect(ctx_, annot,
                    fz_make_rect(float(cx - w * 0.5 + bound.x0), float(cy - h * 0.5 + bound.y0),
                                 float(cx + w * 0.5 + bound.x0), float(cy + h * 0.5 + bound.y0)));
            }
            pdf_set_annot_modification_date(ctx_, annot, int64_t(QDateTime::currentSecsSinceEpoch()));
            pdf_update_annot(ctx_, annot);
        }
        fz_catch(ctx_)
        {
            pdf_drop_page(ctx_, pg);
            fz_rethrow(ctx_);
        }
        pdf_drop_page(ctx_, pg);
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::rotatePage(int page, int delta, QString *error)
{
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        int count = pdf_count_pages(ctx_, doc_);
        if (page < 0 || page >= count)
            fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Page index out of range");
        pdf_obj *pageObj = pdf_lookup_page_obj(ctx_, doc_, page);
        int current = pdf_dict_get_inheritable_int(ctx_, pageObj, PDF_NAME(Rotate));
        int next = ((current + delta) % 360 + 360) % 360;
        pdf_dict_put_int(ctx_, pageObj, PDF_NAME(Rotate), next);
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::insertBlankPage(int at, QString *error)
{
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        int count = pdf_count_pages(ctx_, doc_);
        int insertAt = qBound(0, at, count);
        fz_rect box = fz_make_rect(0, 0, 595, 842);
        if (count > 0) {
            int probe = insertAt < count ? insertAt : count - 1;
            pdf_page *pg = pdf_load_page(ctx_, doc_, probe);
            if (pg) {
                // Use the page's unrotated media box so inserted pages match size.
                pdf_obj *pageObj = pdf_lookup_page_obj(ctx_, doc_, probe);
                pdf_obj *mb = pdf_dict_get_inheritable(ctx_, pageObj, PDF_NAME(MediaBox));
                if (pdf_is_array(ctx_, mb))
                    box = pdf_to_rect(ctx_, mb);
                pdf_drop_page(ctx_, pg);
            }
        }
        fz_buffer *empty = fz_new_buffer_from_copied_data(ctx_, reinterpret_cast<const unsigned char *>(""), 0);
        fz_var(empty);
        pdf_obj *pageObj = nullptr;
        fz_var(pageObj);
        fz_try(ctx_)
        {
            pageObj = pdf_add_page(ctx_, doc_, box, 0, nullptr, empty);
            pdf_insert_page(ctx_, doc_, insertAt, pageObj);
        }
        fz_always(ctx_)
        {
            if (pageObj)
                pdf_drop_obj(ctx_, pageObj);
            if (empty)
                fz_drop_buffer(ctx_, empty);
        }
        fz_catch(ctx_) { fz_rethrow(ctx_); }
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::deletePage(int page, QString *error)
{
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        int count = pdf_count_pages(ctx_, doc_);
        if (count <= 1)
            fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Cannot delete the only page");
        if (page < 0 || page >= count)
            fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Page index out of range");
        pdf_delete_page(ctx_, doc_, page);
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::movePage(int page, int to, QString *error)
{
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        int count = pdf_count_pages(ctx_, doc_);
        if (page < 0 || page >= count || to < 0 || to >= count)
            fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Page index out of range");
        if (page == to) {
            ok = true;
        } else {
            pdf_set_page_tree_cache(ctx_, doc_, 0);
            pdf_obj *root = pdf_dict_get(ctx_, pdf_trailer(ctx_, doc_), PDF_NAME(Root));
            pdf_obj *pagesRoot = pdf_dict_get(ctx_, root, PDF_NAME(Pages));
            if (!pagesRoot)
                fz_throw(ctx_, FZ_ERROR_FORMAT, "Document has no page tree");

            pdf_obj *parent = nullptr;
            int indexInParent = 0;
            pdf_obj *pageObj = pdf_lookup_page_loc(ctx_, doc_, page, &parent, &indexInParent);
            if (!pageObj || !parent)
                fz_throw(ctx_, FZ_ERROR_FORMAT, "Could not locate page");
            // Materialise inherited page attributes onto the page before moving it.
            pdf_obj *keys[] = {PDF_NAME(MediaBox), PDF_NAME(CropBox), PDF_NAME(Resources),
                               PDF_NAME(Rotate)};
            for (pdf_obj *key : keys) {
                pdf_obj *val = pdf_dict_get_inheritable(ctx_, pageObj, key);
                if (val)
                    pdf_dict_put(ctx_, pageObj, key, val);
            }
            pdf_keep_obj(ctx_, pageObj);
            pdf_obj *kids = pdf_dict_get(ctx_, parent, PDF_NAME(Kids));
            int kidCount = pdf_array_len(ctx_, kids);
            if (indexInParent < 0 || indexInParent >= kidCount) {
                int foundIdx = -1;
                for (int i = 0; i < kidCount; ++i) {
                    if (pdf_objcmp_resolve(ctx_, pdf_array_get(ctx_, kids, i), pageObj) == 0) {
                        foundIdx = i;
                        break;
                    }
                }
                indexInParent = foundIdx;
            }
            if (indexInParent < 0) {
                pdf_drop_obj(ctx_, pageObj);
                fz_throw(ctx_, FZ_ERROR_FORMAT, "Could not locate page in parent");
            }
            pdf_array_delete(ctx_, kids, indexInParent);
            pdf_dict_put(ctx_, parent, PDF_NAME(Kids), kids);
            for (pdf_obj *node = parent; node; node = pdf_dict_get(ctx_, node, PDF_NAME(Parent))) {
                int c = pdf_dict_get_int(ctx_, node, PDF_NAME(Count));
                pdf_dict_put_int(ctx_, node, PDF_NAME(Count), qMax(0, c - 1));
            }
            insertPageIntoSubtree(ctx_, pagesRoot, to, pageObj);
            pdf_drop_obj(ctx_, pageObj);
            pdf_set_page_tree_cache(ctx_, doc_, 1);
            ok = true;
        }
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        if (doc_)
            pdf_set_page_tree_cache(ctx_, doc_, 1);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::setWidgetValue(int page, int index, const QString &value, QString *error)
{
    if (!beginEdit(error))
        return false;
    bool ok = false;
    fz_try(ctx_)
    {
        pdf_page *pg = pdf_load_page(ctx_, doc_, page);
        bool found = false;
        pdf_annot *w = nthWidget(ctx_, pg, index, &found);
        if (!found || !w) {
            pdf_drop_page(ctx_, pg);
            fz_throw(ctx_, FZ_ERROR_ARGUMENT, "Form field index out of range");
        }
        enum pdf_widget_type t = pdf_widget_type(ctx_, w);
        fz_try(ctx_)
        {
            if (t == PDF_WIDGET_TYPE_CHECKBOX || t == PDF_WIDGET_TYPE_RADIOBUTTON) {
                const char *cur = pdf_annot_field_value(ctx_, w);
                QString curVal = cur ? QString::fromUtf8(cur) : QString();
                bool isOn = !curVal.isEmpty() && curVal != QStringLiteral("Off") && curVal != QStringLiteral("0");
                if (t == PDF_WIDGET_TYPE_RADIOBUTTON) {
                    if (!isOn)
                        pdf_toggle_widget(ctx_, w);
                } else {
                    bool wantOn;
                    if (value == QStringLiteral("__toggle__") || value.isEmpty())
                        wantOn = !isOn;
                    else
                        wantOn = value == QStringLiteral("1") || value == QStringLiteral("true") ||
                                 value == QStringLiteral("on") || value == QStringLiteral("Yes");
                    if (wantOn != isOn)
                        pdf_toggle_widget(ctx_, w);
                }
            } else {
                pdf_set_annot_field_value(ctx_, doc_, w, value.toUtf8().constData(), 0);
            }
            pdf_update_widget(ctx_, w);
        }
        fz_catch(ctx_)
        {
            pdf_drop_page(ctx_, pg);
            fz_rethrow(ctx_);
        }
        pdf_drop_page(ctx_, pg);
        ok = true;
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

QByteArray DocumentViewerDoc::snapshot(QString *error)
{
    if (!beginEdit(error))
        return QByteArray();
    QByteArray outBytes;
    // pdf_write_snapshot() only writes the changes since the previous
    // snapshot on top of the backing file, so successive snapshots are not
    // standalone. Undo, redo and tab switches restore each snapshot on its
    // own, so always write the whole current document.
    fz_buffer *buf = nullptr;
    fz_output *out = nullptr;
    fz_var(buf);
    fz_var(out);
    fz_try(ctx_)
    {
        buf = fz_new_buffer(ctx_, 4096);
        out = fz_new_output_with_buffer(ctx_, buf);
        pdf_write_options opts = pdf_default_write_options;
        opts.do_incremental = 0;
        // Snapshots are transient undo/session copies: garbage collect and
        // renumber so they stay standalone, but skip stream de-duplication
        // (do_garbage = 3), which roughly doubles serialisation time on large
        // documents without changing the restored content.
        opts.do_garbage = 2;
        opts.do_compress = 1;
        opts.do_compress_images = 1;
        opts.do_compress_fonts = 1;
        opts.do_linear = 0;
        pdf_write_document(ctx_, doc_, out, &opts);
        fz_close_output(ctx_, out);
        fz_drop_output(ctx_, out);
        out = nullptr;
        unsigned char *data = nullptr;
        size_t len = fz_buffer_storage(ctx_, buf, &data);
        outBytes = QByteArray(reinterpret_cast<const char *>(data), int(len));
    }
    fz_always(ctx_)
    {
        if (out)
            fz_drop_output(ctx_, out);
        if (buf)
            fz_drop_buffer(ctx_, buf);
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        outBytes.clear();
    }
    if (outBytes.isEmpty() && error)
        *error = error_;
    return outBytes;
}

bool DocumentViewerDoc::restoreSnapshot(const QByteArray &bytes, QString *error)
{
    invalidateTextCache();
    if (error)
        error->clear();
    bool ok = false;
    if (!doc_ && bytes.isEmpty()) {
        error_ = QStringLiteral("No snapshot data");
        if (error)
            *error = error_;
        return false;
    }
    // restore is only meaningful while a document is open; snapshot data is
    // still accepted when the document is closed.
    fz_buffer *buf = nullptr;
    fz_document *newDoc = nullptr;
    fz_var(buf);
    fz_var(newDoc);
    fz_try(ctx_)
    {
        buf = fz_new_buffer_from_copied_data(ctx_, reinterpret_cast<const unsigned char *>(bytes.constData()),
                                             size_t(bytes.size()));
        newDoc = fz_open_document_with_buffer(ctx_, "application/pdf", buf);
        if (!newDoc)
            fz_throw(ctx_, FZ_ERROR_FORMAT, "Could not restore snapshot");
        pdf_document *pd = pdf_specifics(ctx_, newDoc);
        if (!pd)
            fz_throw(ctx_, FZ_ERROR_FORMAT, "Snapshot is not a PDF document");
        // Drop the old document only after the new one is alive.
        if (fzDoc_)
            fz_drop_document(ctx_, fzDoc_);
        fzDoc_ = newDoc;
        doc_ = pd;
        newDoc = nullptr; // owned by fzDoc_
        ok = true;
    }
    fz_always(ctx_)
    {
        if (newDoc)
            fz_drop_document(ctx_, newDoc);
        if (buf)
            fz_drop_buffer(ctx_, buf);
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok && error)
        *error = error_;
    return ok;
}

bool DocumentViewerDoc::saveTo(const QString &targetPath, QString *error)
{
    error_.clear();
    if (error)
        error->clear();
    if (!doc_) {
        error_ = fzDoc_ ? QStringLiteral("Saving is only available for PDF documents")
                        : QStringLiteral("No document open");
        if (error)
            *error = error_;
        return false;
    }
    QString absTarget = targetPath;
    QFileInfo fi(absTarget);
    QDir().mkpath(fi.absolutePath());
    QString tmpPath = fi.absolutePath() + QStringLiteral("/.") + fi.fileName() + QStringLiteral(".vbsave-XXXXXX");
    QTemporaryFile tmp(tmpPath);
    tmp.setAutoRemove(false);
    if (!tmp.open()) {
        error_ = QStringLiteral("Could not create temporary save file");
        if (error)
            *error = error_;
        return false;
    }
    QString tmpName = tmp.fileName();
    tmp.close();

    bool ok = false;
    fz_output *out = nullptr;
    fz_var(out);
    fz_try(ctx_)
    {
        // Signature byte ranges must stay valid: append an incremental
        // update when the document is signed or has pending signatures.
        const bool signedDoc = pendingDigitalSignature_ || pdf_count_signatures(ctx_, doc_) > 0;
        pdf_write_options opts = pdf_default_write_options;
        opts.do_incremental = signedDoc ? 1 : 0;
        opts.do_garbage = signedDoc ? 0 : 3;
        opts.do_compress = 1;
        opts.do_compress_images = 1;
        opts.do_compress_fonts = 1;
        opts.do_linear = 0;
        out = fz_new_output_with_path(ctx_, QFile::encodeName(tmpName).constData(), 0);
        pdf_write_document(ctx_, doc_, out, &opts);
        fz_close_output(ctx_, out);
        fz_drop_output(ctx_, out);
        out = nullptr;
        ok = true;
    }
    fz_always(ctx_)
    {
        if (out)
            fz_drop_output(ctx_, out);
    }
    fz_catch(ctx_)
    {
        error_ = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok) {
        QFile::remove(tmpName);
        if (error)
            *error = error_;
        return false;
    }
    // Flush the finished temp file before it replaces the target.
    const QByteArray tmpEncoded = QFile::encodeName(tmpName);
    const int fd = ::open(tmpEncoded.constData(), O_RDONLY);
    if (fd < 0) {
        const int openErr = errno;
        QFile::remove(tmpName);
        error_ = QStringLiteral("Could not flush temporary save file: %1")
            .arg(QString::fromLocal8Bit(std::strerror(openErr)));
        if (error)
            *error = error_;
        return false;
    }
    const int syncResult = ::fsync(fd);
    const int syncErr = errno;
    ::close(fd);
    if (syncResult != 0) {
        QFile::remove(tmpName);
        error_ = QStringLiteral("Could not flush temporary save file: %1")
            .arg(QString::fromLocal8Bit(std::strerror(syncErr)));
        if (error)
            *error = error_;
        return false;
    }
    // rename() replaces the target atomically on the same filesystem; the
    // old target is never removed first.
    if (::rename(tmpEncoded.constData(), QFile::encodeName(targetPath).constData()) != 0) {
        const int renameErr = errno;
        QFile::remove(tmpName);
        error_ = QStringLiteral("Could not replace %1: %2")
            .arg(targetPath, QString::fromLocal8Bit(std::strerror(renameErr)));
        if (error)
            *error = error_;
        return false;
    }
    // Open the saved file into fresh objects before letting go of the
    // current document, so a failed reopen leaves the old document usable.
    fz_document *newDoc = nullptr;
    pdf_document *newPdf = nullptr;
    bool needPw = false;
    QString openErr;
    if (!openPathInto(targetPath, password_, &needPw, &openErr, &newDoc, &newPdf)) {
        error_ = openErr.isEmpty() ? QStringLiteral("Could not reopen saved document") : openErr;
        if (error)
            *error = error_;
        return false;
    }
    if (fzDoc_)
        fz_drop_document(ctx_, fzDoc_);
    fzDoc_ = newDoc;
    doc_ = newPdf;
    path_ = targetPath;
    pendingDigitalSignature_ = false;
    invalidateTextCache();
    return true;
}

bool DocumentViewerDoc::exportPageImage(int page, const QString &path, double zoom, int viewRotation,
                             bool invert, const QString &format, QString *error)
{
    if (zoom <= 0)
        zoom = 1.0;
    QString err;
    int pw = 0;
    // Render with a sensible pixel width derived from page size and zoom.
    {
        if (!fzDoc_) {
            error_ = QStringLiteral("No document open");
            if (error)
                *error = error_;
            return false;
        }
        // Determine rotated page width at 72 dpi.
        int count = pageCount();
        if (page < 0 || page >= count) {
            error_ = QStringLiteral("Page index out of range");
            if (error)
                *error = error_;
            return false;
        }
        double w = 595;
        fz_try(ctx_)
        {
            if (doc_) {
                pdf_page *pg = pdf_load_page(ctx_, doc_, page);
                if (pg) {
                    fz_rect b = pdf_bound_page(ctx_, pg, FZ_CROP_BOX);
                    w = b.x1 - b.x0;
                    pdf_drop_page(ctx_, pg);
                }
            } else {
                fz_page *pg = fz_load_page(ctx_, fzDoc_, page);
                if (pg) {
                    fz_rect b = fz_bound_page(ctx_, pg);
                    w = b.x1 - b.x0;
                    fz_drop_page(ctx_, pg);
                }
            }
        }
        fz_catch(ctx_) { (void)ctx_; }
        int rot = ((viewRotation % 360) + 360) % 360;
        if (rot == 90 || rot == 270) {
            // bound width already includes doc rotation; viewRotation additionally swaps.
            pw = int(qRound(w * zoom));
            // Note: renderPage derives total scale from rotated width; swapping is handled below.
        } else {
            pw = int(qRound(w * zoom));
        }
        pw = qMax(32, pw);
    }
    QVariantMap ov;
    QImage img = renderPage(page, pw, viewRotation, invert, &ov, &err);
    if (img.isNull()) {
        error_ = err.isEmpty() ? QStringLiteral("Could not render page") : err;
        if (error)
            *error = error_;
        return false;
    }
    QByteArray fmt = format.toUtf8().toUpper();
    if (fmt == "JPG")
        fmt = "JPEG";
    int quality = 92;
    if (!img.save(path, fmt.constData(), quality)) {
        error_ = QStringLiteral("Could not write %1").arg(path);
        if (error)
            *error = error_;
        return false;
    }
    return true;
}
