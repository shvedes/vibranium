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


static int countStextChars(fz_stext_page *st)
{
    int chars = 0;
    if (!st)
        return 0;
    for (fz_stext_block *b = st->first_block; b; b = b->next) {
        if (b->type != FZ_STEXT_BLOCK_TEXT)
            continue;
        for (fz_stext_line *l = b->u.t.first_line; l; l = l->next) {
            for (fz_stext_char *c = l->first_char; c; c = c->next) {
                if (c->c > 32)
                    ++chars;
            }
        }
    }
    return chars;
}

struct OcrLanguageData {
    QStringList searched;
    QStringList dirs;
    QStringList languages;
    QHash<QString, QString> languageDirs;
    QString defaultLanguage;
    QString envPrefix;
};

static void addTessdataCandidate(QStringList *candidates, const QString &dir)
{
    if (dir.isEmpty())
        return;
    const QString clean = QDir::cleanPath(dir);
    if (!candidates->contains(clean))
        candidates->append(clean);
}

// System Tesseract language data only: no language files are bundled in the
// repository or the application bundle. Arch packages install them into
// /usr/share/tessdata; TESSDATA_PREFIX and the XDG data directories are also
// honored so local and per-user installations work.
static OcrLanguageData collectOcrLanguages()
{
    OcrLanguageData data;
    QStringList candidates;
    const QByteArray env = qgetenv("TESSDATA_PREFIX");
    if (!env.isEmpty()) {
        data.envPrefix = QFile::decodeName(env);
        addTessdataCandidate(&candidates, data.envPrefix);
        addTessdataCandidate(&candidates, QDir(data.envPrefix).filePath(QStringLiteral("tessdata")));
    }
    const QString userData = QStandardPaths::writableLocation(QStandardPaths::GenericDataLocation);
    if (!userData.isEmpty())
        addTessdataCandidate(&candidates, QDir(userData).filePath(QStringLiteral("tessdata")));
    const QStringList dataDirs = QStandardPaths::standardLocations(QStandardPaths::GenericDataLocation);
    for (const QString &dataDir : dataDirs)
        addTessdataCandidate(&candidates, QDir(dataDir).filePath(QStringLiteral("tessdata")));
    addTessdataCandidate(&candidates, QStringLiteral("/usr/local/share/tessdata"));
    addTessdataCandidate(&candidates, QStringLiteral("/usr/share/tessdata"));
    data.searched = candidates;

    const QString suffix = QStringLiteral(".traineddata");
    for (const QString &dir : candidates) {
        const QDir qdir(dir);
        if (!qdir.exists())
            continue;
        const QStringList files = qdir.entryList(QStringList() << QStringLiteral("*.traineddata"),
                                                 QDir::Files | QDir::Readable, QDir::Name);
        bool contributed = false;
        for (const QString &file : files) {
            const QString code = file.left(file.size() - suffix.size());
            if (code.isEmpty() || code == QLatin1String("osd") || code == QLatin1String("equ"))
                continue;
            if (!data.languageDirs.contains(code)) {
                data.languageDirs.insert(code, dir);
                data.languages.append(code);
                contributed = true;
            }
        }
        if (contributed && !data.dirs.contains(dir))
            data.dirs.append(dir);
    }
    data.languages.sort();
    if (data.languageDirs.contains(QStringLiteral("eng")))
        data.defaultLanguage = QStringLiteral("eng");
    else if (!data.languages.isEmpty())
        data.defaultLanguage = data.languages.first();
    return data;
}

QVariantMap DocumentViewerDoc::ocrInfo()
{
    const OcrLanguageData data = collectOcrLanguages();
    QVariantMap info;
    info.insert(QStringLiteral("available"), !data.languages.isEmpty());
    info.insert(QStringLiteral("languages"), data.languages);
    info.insert(QStringLiteral("defaultLanguage"), data.defaultLanguage);
    info.insert(QStringLiteral("dirs"), data.dirs);
    info.insert(QStringLiteral("searched"), data.searched);
    info.insert(QStringLiteral("envPrefix"), data.envPrefix);
    return info;
}

QVariantMap DocumentViewerDoc::ocrDiagnostics()
{
    const OcrLanguageData data = collectOcrLanguages();
    const bool available = !data.languages.isEmpty();

    QVariantMap check;
    check.insert(QStringLiteral("id"), QStringLiteral("ocr-language-data"));
    check.insert(QStringLiteral("category"), QStringLiteral("ocr"));
    check.insert(QStringLiteral("description"), QStringLiteral("Tesseract OCR language data"));
    check.insert(QStringLiteral("optional"), true);
    QVariantList details;
    QString impact;
    QString resolution;
    if (available) {
        check.insert(QStringLiteral("state"), QStringLiteral("healthy"));
        check.insert(QStringLiteral("cause"), QString());
        check.insert(QStringLiteral("message"), QStringLiteral("OCR language data is available."));
        details.append(QStringLiteral("Installed languages: %1")
                           .arg(data.languages.join(QStringLiteral(", "))));
        if (!data.dirs.isEmpty()) {
            details.append(data.dirs.size() == 1
                    ? QStringLiteral("Data directory: %1").arg(data.dirs.first())
                    : QStringLiteral("Data directories: %1")
                          .arg(data.dirs.join(QStringLiteral(", "))));
        }
        if (!data.envPrefix.isEmpty())
            details.append(QStringLiteral("TESSDATA_PREFIX: %1").arg(data.envPrefix));
    } else {
        check.insert(QStringLiteral("state"), QStringLiteral("missing"));
        check.insert(QStringLiteral("cause"), QStringLiteral("missing-dependency"));
        check.insert(QStringLiteral("message"), QStringLiteral("No OCR language data is installed."));
        details.append(QStringLiteral("Looked in: %1")
                           .arg(data.searched.join(QStringLiteral(", "))));
        impact = QStringLiteral("Recognize text (OCR) is unavailable. Text selection in PDFs "
                                "that already have a text layer still works.");
        resolution = QStringLiteral("Install an OCR language package from the Arch repositories, "
                                    "for example tesseract-data-eng, then choose Recheck.");
    }
    check.insert(QStringLiteral("details"), details);
    if (!impact.isEmpty())
        check.insert(QStringLiteral("impact"), impact);
    if (!resolution.isEmpty())
        check.insert(QStringLiteral("resolution"), resolution);

    QVariantList checks;
    checks.append(check);
    QVariantMap group;
    group.insert(QStringLiteral("id"), QStringLiteral("ocr"));
    group.insert(QStringLiteral("title"), QStringLiteral("OCR"));
    group.insert(QStringLiteral("checks"), checks);
    QVariantList groups;
    groups.append(group);

    QVariantMap counts;
    counts.insert(available ? QStringLiteral("healthy") : QStringLiteral("missing"), 1);
    QVariantMap summary;
    summary.insert(QStringLiteral("state"), available ? QStringLiteral("healthy")
                                                      : QStringLiteral("degraded"));
    summary.insert(QStringLiteral("total"), 1);
    summary.insert(QStringLiteral("counts"), counts);

    QVariantMap out;
    out.insert(QStringLiteral("available"), available);
    out.insert(QStringLiteral("languages"), data.languages);
    out.insert(QStringLiteral("defaultLanguage"), data.defaultLanguage);
    out.insert(QStringLiteral("dirs"), data.dirs);
    out.insert(QStringLiteral("searched"), data.searched);
    out.insert(QStringLiteral("groups"), groups);
    out.insert(QStringLiteral("summary"), summary);
    return out;
}

void *DocumentViewerDoc::ensureTextPage(int page, double *x0, double *y0, QString *error)
{
    if (!fzDoc_ || !ctx_) {
        error_ = QStringLiteral("No document open");
        if (error)
            *error = error_;
        return nullptr;
    }
    // Pages recognized on request are served from the OCR cache so later
    // selection and search reuse them without rerunning OCR.
    const auto ocrIt = ocrPages_.constFind(page);
    if (ocrIt != ocrPages_.constEnd() && ocrIt.value()) {
        // ocrPages_ owns fz_stext_page pointers.
        if (textCache_ || (selectionCache_ && textCachePage_ != page))
            resetPageTextCache();
        textCachePage_ = page;
        const QPair<double, double> origin = ocrOrigins_.value(page, qMakePair(0.0, 0.0));
        textCacheX0_ = origin.first;
        textCacheY0_ = origin.second;
        if (x0)
            *x0 = textCacheX0_;
        if (y0)
            *y0 = textCacheY0_;
        return ocrIt.value();
    }
    if (textCache_ && textCachePage_ == page) {
        if (x0)
            *x0 = textCacheX0_;
        if (y0)
            *y0 = textCacheY0_;
        return textCache_;
    }
    fz_page *pg = nullptr;
    pdf_page *ppg = nullptr;
    fz_stext_page *st = nullptr;
    fz_rect bound = fz_empty_rect;
    fz_var(pg);
    fz_var(ppg);
    fz_var(st);
    QString textError;
    bool failed = false;
    fz_try(ctx_)
    {
        if (doc_) {
            ppg = pdf_load_page(ctx_, doc_, page);
            pg = (fz_page *)ppg;
            if (!pg)
                fz_throw(ctx_, FZ_ERROR_FORMAT, "Page %d not found", page);
            bound = pdf_bound_page(ctx_, ppg, FZ_CROP_BOX);
        } else {
            pg = fz_load_page(ctx_, fzDoc_, page);
            if (!pg)
                fz_throw(ctx_, FZ_ERROR_FORMAT, "Page %d not found", page);
            bound = normRect(fz_bound_page(ctx_, pg));
        }
        st = fz_new_stext_page_from_page(ctx_, pg, nullptr);
        if (!st)
            fz_throw(ctx_, FZ_ERROR_FORMAT, "Could not read page text");
    }
    fz_always(ctx_)
    {
        if (ppg)
            pdf_drop_page(ctx_, ppg);
        else if (pg)
            fz_drop_page(ctx_, pg);
    }
    fz_catch(ctx_)
    {
        textError = caughtMessage(ctx_);
        failed = true;
        if (st) {
            fz_drop_stext_page(ctx_, st);
            st = nullptr;
        }
    }
    if (failed) {
        error_ = textError;
        if (error)
            *error = error_;
        return nullptr;
    }
    resetPageTextCache();
    textCache_ = st;
    textCachePage_ = page;
    textCacheX0_ = bound.x0;
    textCacheY0_ = bound.y0;
    if (x0)
        *x0 = bound.x0;
    if (y0)
        *y0 = bound.y0;
    return textCache_;
}

bool DocumentViewerDoc::ocrPage(int page, QString *error)
{
    return ocrPage(page, QString(), error);
}

bool DocumentViewerDoc::ocrPage(int page, const QString &language, QString *error)
{
    error_.clear();
    if (error)
        error->clear();
    if (!fzDoc_ || !ctx_) {
        error_ = QStringLiteral("No document open");
        if (error)
            *error = error_;
        return false;
    }
    const OcrLanguageData installed = collectOcrLanguages();
    if (installed.languages.isEmpty()) {
        error_ = QStringLiteral("No OCR language data is installed. Install an OCR language "
                                "package such as tesseract-data-eng.");
        if (error)
            *error = error_;
        return false;
    }
    QString code = language.trimmed();
    if (code.isEmpty() || !installed.languageDirs.contains(code))
        code = installed.defaultLanguage;
    const QString tessDir = installed.languageDirs.value(code);
    const QByteArray langBytes = code.toUtf8();
    const QByteArray dirBytes = QFile::encodeName(tessDir);
    fz_page *pg = nullptr;
    pdf_page *ppg = nullptr;
    fz_stext_page *ocrOut = nullptr;
    fz_stext_page *plain = nullptr;
    fz_device *sd = nullptr;
    fz_device *od = nullptr;
    fz_rect bound = fz_empty_rect;
    fz_var(pg);
    fz_var(ppg);
    fz_var(ocrOut);
    fz_var(plain);
    fz_var(sd);
    fz_var(od);
    bool ok = false;
    QString ocrError;
    fz_try(ctx_)
    {
        if (doc_) {
            ppg = pdf_load_page(ctx_, doc_, page);
            pg = (fz_page *)ppg;
            if (!pg)
                fz_throw(ctx_, FZ_ERROR_FORMAT, "Page %d not found", page);
            bound = pdf_bound_page(ctx_, ppg, FZ_CROP_BOX);
        } else {
            pg = fz_load_page(ctx_, fzDoc_, page);
            if (!pg)
                fz_throw(ctx_, FZ_ERROR_FORMAT, "Page %d not found", page);
            bound = normRect(fz_bound_page(ctx_, pg));
        }
        ocrOut = fz_new_stext_page(ctx_, bound);
        fz_stext_options opts = {};
        sd = fz_new_stext_device(ctx_, ocrOut, &opts);
        od = fz_new_ocr_device(ctx_, sd, fz_identity, bound, 0, langBytes.constData(),
                               dirBytes.constData(), nullptr, nullptr);
        if (!od)
            fz_throw(ctx_, FZ_ERROR_FORMAT, "OCR engine is unavailable");
        fz_run_page(ctx_, pg, od, fz_identity, nullptr);
        fz_close_device(ctx_, od);
        fz_drop_device(ctx_, od);
        od = nullptr;
        fz_close_device(ctx_, sd);
        fz_drop_device(ctx_, sd);
        sd = nullptr;
        plain = fz_new_stext_page_from_page(ctx_, pg, nullptr);
        const int ocrChars = countStextChars(ocrOut);
        const int plainChars = plain ? countStextChars(plain) : 0;
        if (ocrChars == 0)
            fz_throw(ctx_, FZ_ERROR_FORMAT, "No text recognized");
        if (ocrChars > plainChars || plainChars == 0) {
            fz_stext_page *old = static_cast<fz_stext_page *>(ocrPages_.value(page, nullptr));
            ocrPages_.insert(page, ocrOut);
            ocrOrigins_.insert(page, qMakePair(double(bound.x0), double(bound.y0)));
            ocrOut = nullptr; // owned by ocrPages_
            if (old)
                fz_drop_stext_page(ctx_, old);
        }
        ok = true;
    }
    fz_always(ctx_)
    {
        if (od)
            fz_drop_device(ctx_, od);
        if (sd)
            fz_drop_device(ctx_, sd);
        if (ocrOut)
            fz_drop_stext_page(ctx_, ocrOut);
        if (plain)
            fz_drop_stext_page(ctx_, plain);
        if (ppg)
            pdf_drop_page(ctx_, ppg);
        else if (pg)
            fz_drop_page(ctx_, pg);
    }
    fz_catch(ctx_)
    {
        ocrError = caughtMessage(ctx_);
        ok = false;
    }
    if (!ok) {
        error_ = ocrError;
        if (error)
            *error = error_;
        return false;
    }
    // Drop the transient page text cache so selection and search pick up the
    // recognized text on their next call.
    resetPageTextCache();
    return true;
}

