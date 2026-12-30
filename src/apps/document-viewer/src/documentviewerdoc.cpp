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
#ifdef VB_DOCUMENT_VIEWER_HAVE_OPENSSL
using namespace vb::documentviewer::signing;
#endif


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

