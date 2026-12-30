#include "documentviewerpdf.h"

#include <QColor>
#include <QVariantList>
#include <QVariantMap>

#include <algorithm>
#include <cstring>
#include <vector>

namespace vb::documentviewer::detail {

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
std::vector<fz_rect> mergedQuadRects(fz_context *ctx, pdf_annot *annot,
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

void subtractCoveredRect(const fz_rect &r, const fz_rect &cover,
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

fz_rect annotationQuadBounds(fz_context *ctx, pdf_annot *annot)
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
void syncMarkupRectToQuads(fz_context *ctx, pdf_annot *annot)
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

void setSharpHighlightAppearance(fz_context *ctx, pdf_annot *annot)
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
void setTextMarkupAppearance(fz_context *ctx, pdf_annot *annot,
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

void refreshAnnotationAppearance(fz_context *ctx, pdf_annot *annot)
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

} // namespace vb::documentviewer::detail
