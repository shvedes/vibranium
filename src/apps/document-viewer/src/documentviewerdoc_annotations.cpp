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

