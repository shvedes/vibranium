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


namespace vb::documentviewer::detail {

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

void setCustomShapeAppearance(fz_context *ctx, pdf_annot *annot, const QString &shape,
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

bool isCustomShape(const QString &shape)
{
    return shape != QStringLiteral("line") && shape != QStringLiteral("arrow")
        && shape != QStringLiteral("rect") && shape != QStringLiteral("rectangle")
        && shape != QStringLiteral("ellipse") && shape != QStringLiteral("circle")
        && shape != QStringLiteral("oval");
}

// Custom shapes (star, triangle, ...) are square annotations tagged with
// "VbShape" = "<name>|<fill>". Several mutation paths need to re-read that
// tag and rebuild the appearance, so keep the parsing in one place.
bool readCustomShape(fz_context *ctx, pdf_annot *annot, QString *shape, bool *fill)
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

void refreshCustomShapeAppearance(fz_context *ctx, pdf_annot *annot)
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

} // namespace vb::documentviewer::detail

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

