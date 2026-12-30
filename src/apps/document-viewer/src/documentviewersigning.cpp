#include "documentviewersigning.h"

#ifdef VB_DOCUMENT_VIEWER_HAVE_OPENSSL

#include <QFile>
#include <QFileInfo>

#include <openssl/bio.h>
#include <openssl/err.h>
#include <openssl/evp.h>
#include <openssl/pem.h>
#include <openssl/pkcs12.h>
#include <openssl/pkcs7.h>
#include <openssl/x509.h>

namespace vb::documentviewer::signing {

QString opensslErrorText()
{
    const unsigned long e = ERR_get_error();
    if (e == 0)
        return QStringLiteral("OpenSSL error");
    char buf[256];
    ERR_error_string_n(e, buf, sizeof(buf));
    return QString::fromUtf8(buf);
}

void freeSigningKeyMaterial(SigningKeyMaterial *m)
{
    if (!m)
        return;
    if (m->chain)
        sk_X509_pop_free(m->chain, X509_free);
    if (m->key)
        EVP_PKEY_free(m->key);
    if (m->cert)
        X509_free(m->cert);
    m->chain = nullptr;
    m->key = nullptr;
    m->cert = nullptr;
}

QString certAttribute(X509 *cert, int nid)
{
    if (!cert)
        return QString();
    const X509_NAME *name = X509_get_subject_name(cert);
    if (!name)
        return QString();
    const int index = X509_NAME_get_index_by_NID(name, nid, -1);
    if (index < 0)
        return QString();
    const X509_NAME_ENTRY *entry = X509_NAME_get_entry(name, index);
    if (!entry)
        return QString();
    const ASN1_STRING *data = X509_NAME_ENTRY_get_data(entry);
    if (!data)
        return QString();
    unsigned char *utf8 = nullptr;
    const int len = ASN1_STRING_to_UTF8(&utf8, data);
    QString out;
    if (len > 0 && utf8)
        out = QString::fromUtf8(reinterpret_cast<const char *>(utf8), len);
    if (utf8)
        OPENSSL_free(utf8);
    return out;
}

QString certDisplayName(X509 *cert)
{
    const QString cn = certAttribute(cert, NID_commonName);
    const QString org = certAttribute(cert, NID_organizationName);
    const QString email = certAttribute(cert, NID_pkcs9_emailAddress);
    if (!cn.isEmpty() && !org.isEmpty())
        return cn + QStringLiteral(" (") + org + QStringLiteral(")");
    if (!cn.isEmpty())
        return cn;
    if (!email.isEmpty())
        return email;
    if (!org.isEmpty())
        return org;
    return QStringLiteral("Certificate");
}

int signerPassCallback(char *buf, int size, int rwflag, void *userdata)
{
    Q_UNUSED(rwflag);
    const QByteArray *pass = static_cast<const QByteArray *>(userdata);
    if (!pass || pass->size() >= size)
        return -1;
    memcpy(buf, pass->constData(), size_t(pass->size()));
    buf[pass->size()] = 0;
    return int(pass->size());
}

bool loadSigningKey(const QString &certPath, const QString &keyPath,
                    const QString &password, SigningKeyMaterial *out, QString *error)
{
    *out = SigningKeyMaterial{};
    ERR_clear_error();
    const QString cp = certPath.trimmed();
    if (cp.isEmpty()) {
        if (error) *error = QStringLiteral("Choose a certificate file");
        return false;
    }
    QFile cf(cp);
    if (!cf.open(QIODevice::ReadOnly)) {
        if (error) *error = QStringLiteral("Could not read certificate file");
        return false;
    }
    const QByteArray certData = cf.readAll();
    cf.close();
    if (certData.isEmpty()) {
        if (error) *error = QStringLiteral("Certificate file is empty");
        return false;
    }
    const QString lower = cp.toLower();
    const bool isP12 = lower.endsWith(QStringLiteral(".p12")) || lower.endsWith(QStringLiteral(".pfx"));
    const QByteArray passUtf8 = password.toUtf8();
    if (isP12) {
        BIO *bio = BIO_new_mem_buf(certData.constData(), certData.size());
        PKCS12 *p12 = bio ? d2i_PKCS12_bio(bio, nullptr) : nullptr;
        if (bio) BIO_free(bio);
        if (!p12) {
            if (error) *error = QStringLiteral("Could not read PKCS#12 certificate: %1").arg(opensslErrorText());
            return false;
        }
        const int ok = PKCS12_parse(p12, passUtf8.constData(), &out->key, &out->cert, &out->chain);
        PKCS12_free(p12);
        if (!ok || !out->cert || !out->key) {
            freeSigningKeyMaterial(out);
            if (error) *error = QStringLiteral("Could not unlock PKCS#12 certificate (check the password)");
            return false;
        }
    } else {
        BIO *bio = BIO_new_mem_buf(certData.constData(), certData.size());
        out->cert = bio ? PEM_read_bio_X509(bio, nullptr, nullptr, nullptr) : nullptr;
        if (bio) BIO_free(bio);
        if (!out->cert) {
            ERR_clear_error();
            bio = BIO_new_mem_buf(certData.constData(), certData.size());
            out->cert = bio ? d2i_X509_bio(bio, nullptr) : nullptr;
            if (bio) BIO_free(bio);
        }
        if (!out->cert) {
            freeSigningKeyMaterial(out);
            if (error) *error = QStringLiteral("Could not read X.509 certificate");
            return false;
        }
        const QString kp = keyPath.trimmed().isEmpty() ? cp : keyPath.trimmed();
        QFile kf(kp);
        if (!kf.open(QIODevice::ReadOnly)) {
            freeSigningKeyMaterial(out);
            if (error) *error = QStringLiteral("Could not read private key file");
            return false;
        }
        const QByteArray keyData = kf.readAll();
        kf.close();
        if (keyData.isEmpty()) {
            freeSigningKeyMaterial(out);
            if (error) *error = QStringLiteral("Private key file is empty");
            return false;
        }
        BIO *kbio = BIO_new_mem_buf(keyData.constData(), keyData.size());
        out->key = kbio ? PEM_read_bio_PrivateKey(kbio, nullptr, signerPassCallback,
                                                   const_cast<QByteArray *>(&passUtf8))
                        : nullptr;
        if (kbio) BIO_free(kbio);
        if (!out->key) {
            ERR_clear_error();
            kbio = BIO_new_mem_buf(keyData.constData(), keyData.size());
            out->key = kbio ? d2i_PrivateKey_bio(kbio, nullptr) : nullptr;
            if (kbio) BIO_free(kbio);
        }
        if (!out->key) {
            freeSigningKeyMaterial(out);
            if (error) *error = QStringLiteral("Could not unlock private key (check the password)");
            return false;
        }
    }
    if (X509_check_private_key(out->cert, out->key) != 1) {
        ERR_clear_error();
        freeSigningKeyMaterial(out);
        if (error) *error = QStringLiteral("Private key does not match the certificate");
        return false;
    }
    return true;
}

QByteArray readFzStream(fz_context *ctx, fz_stream *in)
{
    QByteArray out;
    if (!in)
        return out;
    unsigned char buf[8192];
    for (;;) {
        const size_t n = fz_read(ctx, in, buf, sizeof(buf));
        if (n == 0)
            break;
        out.append(reinterpret_cast<const char *>(buf), int(n));
    }
    return out;
}

pdf_pkcs7_signer *signerKeep(fz_context *ctx, pdf_pkcs7_signer *s)
{
    Q_UNUSED(ctx);
    auto *o = reinterpret_cast<OpenSslSigner *>(s);
    o->refs++;
    return s;
}

void signerDrop(fz_context *ctx, pdf_pkcs7_signer *s)
{
    Q_UNUSED(ctx);
    auto *o = reinterpret_cast<OpenSslSigner *>(s);
    if (--o->refs > 0)
        return;
    if (o->chain) sk_X509_pop_free(o->chain, X509_free);
    if (o->key) EVP_PKEY_free(o->key);
    if (o->cert) X509_free(o->cert);
    delete o;
}

pdf_pkcs7_distinguished_name *makeDistinguishedName(fz_context *ctx, X509 *cert,
                                                    const QByteArray &fallbackName)
{
    auto *dn = static_cast<pdf_pkcs7_distinguished_name *>(
        fz_malloc(ctx, sizeof(pdf_pkcs7_distinguished_name)));
    memset(dn, 0, sizeof(*dn));
    auto setField = [&](char **slot, const QString &value) {
        if (!value.isEmpty())
            *slot = fz_strdup(ctx, value.toUtf8().constData());
    };
    setField(&dn->cn, certAttribute(cert, NID_commonName));
    if (!dn->cn)
        setField(&dn->cn, QString::fromUtf8(fallbackName));
    setField(&dn->o, certAttribute(cert, NID_organizationName));
    setField(&dn->ou, certAttribute(cert, NID_organizationalUnitName));
    setField(&dn->email, certAttribute(cert, NID_pkcs9_emailAddress));
    setField(&dn->c, certAttribute(cert, NID_countryName));
    return dn;
}

pdf_pkcs7_distinguished_name *signerGetName(fz_context *ctx, pdf_pkcs7_signer *s)
{
    auto *o = reinterpret_cast<OpenSslSigner *>(s);
    return makeDistinguishedName(ctx, o->cert, o->displayName);
}

size_t signerMaxDigestSize(fz_context *ctx, pdf_pkcs7_signer *s)
{
    Q_UNUSED(ctx);
    Q_UNUSED(s);
    return 16384;
}

int signerCreateDigest(fz_context *ctx, pdf_pkcs7_signer *s, fz_stream *in,
                       unsigned char *digest, size_t digestLen)
{
    auto *o = reinterpret_cast<OpenSslSigner *>(s);
    const QByteArray data = readFzStream(ctx, in);
    ERR_clear_error();
    BIO *bio = nullptr;
    if (data.isEmpty())
        bio = BIO_new(BIO_s_mem());
    else
        bio = BIO_new_mem_buf(data.constData(), data.size());
    PKCS7 *p7 = bio ? PKCS7_sign(o->cert, o->key, o->chain, bio,
                                PKCS7_BINARY | PKCS7_DETACHED) : nullptr;
    if (bio) BIO_free(bio);
    if (!p7)
        return 0;
    unsigned char *der = nullptr;
    const int len = i2d_PKCS7(p7, &der);
    PKCS7_free(p7);
    if (len <= 0 || !der || size_t(len) > digestLen) {
        if (der) OPENSSL_free(der);
        return 0;
    }
    memcpy(digest, der, size_t(len));
    OPENSSL_free(der);
    return len;
}

OpenSslSigner *newOpenSslSigner(const SigningKeyMaterial &material, const QString &displayName)
{
    auto *s = new OpenSslSigner();
    s->base.keep = signerKeep;
    s->base.drop = signerDrop;
    s->base.get_signing_name = signerGetName;
    s->base.max_digest_size = signerMaxDigestSize;
    s->base.create_digest = signerCreateDigest;
    s->cert = material.cert;
    s->key = material.key;
    s->chain = material.chain;
    s->displayName = displayName.toUtf8();
    return s;
}

void verifierDrop(fz_context *ctx, pdf_pkcs7_verifier *v)
{
    Q_UNUSED(ctx);
    delete reinterpret_cast<OpenSslVerifier *>(v);
}

pdf_signature_error verifierCheckCertificate(fz_context *ctx, pdf_pkcs7_verifier *v,
                                             unsigned char *sig, size_t len)
{
    Q_UNUSED(ctx);
    Q_UNUSED(v);
    const unsigned char *p = sig;
    PKCS7 *p7 = d2i_PKCS7(nullptr, &p, long(len));
    if (!p7)
        return PDF_SIGNATURE_ERROR_UNKNOWN;
    STACK_OF(X509) *signers = PKCS7_get0_signers(p7, nullptr, 0);
    const bool hasSigner = signers && sk_X509_num(signers) > 0;
    if (signers) sk_X509_free(signers);
    PKCS7_free(p7);
    return hasSigner ? PDF_SIGNATURE_ERROR_OKAY : PDF_SIGNATURE_ERROR_NO_CERTIFICATE;
}

pdf_signature_error verifierCheckDigest(fz_context *ctx, pdf_pkcs7_verifier *v,
                                        fz_stream *in, unsigned char *sig, size_t len)
{
    Q_UNUSED(v);
    const unsigned char *p = sig;
    PKCS7 *p7 = d2i_PKCS7(nullptr, &p, long(len));
    if (!p7)
        return PDF_SIGNATURE_ERROR_UNKNOWN;
    const QByteArray data = readFzStream(ctx, in);
    BIO *bio = data.isEmpty() ? BIO_new(BIO_s_mem())
                              : BIO_new_mem_buf(data.constData(), data.size());
    const int ok = bio ? PKCS7_verify(p7, nullptr, nullptr, bio, nullptr,
                                     PKCS7_NOVERIFY | PKCS7_BINARY)
                       : 0;
    if (bio) BIO_free(bio);
    PKCS7_free(p7);
    ERR_clear_error();
    return ok == 1 ? PDF_SIGNATURE_ERROR_OKAY : PDF_SIGNATURE_ERROR_DIGEST_FAILURE;
}

pdf_pkcs7_distinguished_name *verifierGetSignatory(fz_context *ctx, pdf_pkcs7_verifier *v,
                                                   unsigned char *sig, size_t len)
{
    Q_UNUSED(v);
    const unsigned char *p = sig;
    PKCS7 *p7 = d2i_PKCS7(nullptr, &p, long(len));
    if (!p7)
        return nullptr;
    STACK_OF(X509) *signers = PKCS7_get0_signers(p7, nullptr, 0);
    pdf_pkcs7_distinguished_name *dn = nullptr;
    if (signers && sk_X509_num(signers) > 0)
        dn = makeDistinguishedName(ctx, sk_X509_value(signers, 0), QByteArray("Signer"));
    if (signers) sk_X509_free(signers);
    PKCS7_free(p7);
    return dn;
}

} // namespace vb::documentviewer::signing

#endif // VB_DOCUMENT_VIEWER_HAVE_OPENSSL
