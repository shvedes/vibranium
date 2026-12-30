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

