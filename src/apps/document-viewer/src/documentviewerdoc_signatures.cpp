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

