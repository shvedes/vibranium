#pragma once

// Optional OpenSSL PKCS#7/CMS signing and verification helpers for
// DocumentViewerDoc. Compiled only when VB_DOCUMENT_VIEWER_HAVE_OPENSSL is
// defined; without OpenSSL the app still supports typed and drawn signatures.

#include "documentviewerpdf.h"

#ifdef VB_DOCUMENT_VIEWER_HAVE_OPENSSL

#include <QByteArray>
#include <QString>

extern "C" {
#include <mupdf/fitz.h>
#include <mupdf/pdf.h>
#include <openssl/evp.h>
#include <openssl/x509.h>
}

namespace vb::documentviewer::signing {

struct SigningKeyMaterial {
    X509 *cert = nullptr;
    EVP_PKEY *key = nullptr;
    STACK_OF(X509) *chain = nullptr;
};

struct OpenSslSigner {
    pdf_pkcs7_signer base{};
    int refs = 1;
    X509 *cert = nullptr;
    EVP_PKEY *key = nullptr;
    STACK_OF(X509) *chain = nullptr;
    QByteArray displayName;
};

struct OpenSslVerifier {
    pdf_pkcs7_verifier base{};
};

QString opensslErrorText();
void freeSigningKeyMaterial(SigningKeyMaterial *m);
QString certAttribute(X509 *cert, int nid);
QString certDisplayName(X509 *cert);
bool loadSigningKey(const QString &certPath, const QString &keyPath,
                    const QString &password, SigningKeyMaterial *out, QString *error);
QByteArray readFzStream(fz_context *ctx, fz_stream *in);
OpenSslSigner *newOpenSslSigner(const SigningKeyMaterial &material, const QString &displayName);

void verifierDrop(fz_context *ctx, pdf_pkcs7_verifier *v);
pdf_signature_error verifierCheckCertificate(fz_context *ctx, pdf_pkcs7_verifier *v,
                                             unsigned char *sig, size_t len);
pdf_signature_error verifierCheckDigest(fz_context *ctx, pdf_pkcs7_verifier *v,
                                        fz_stream *in, unsigned char *sig, size_t len);
pdf_pkcs7_distinguished_name *verifierGetSignatory(fz_context *ctx, pdf_pkcs7_verifier *v,
                                                   unsigned char *sig, size_t len);

} // namespace vb::documentviewer::signing

#endif // VB_DOCUMENT_VIEWER_HAVE_OPENSSL
