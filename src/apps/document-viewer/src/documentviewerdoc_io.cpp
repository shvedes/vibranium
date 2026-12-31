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
