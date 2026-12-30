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

