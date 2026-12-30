#include "documentviewerdoc.h"
#include "documentviewerpdf.h"
#include "documentviewerselection.h"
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

