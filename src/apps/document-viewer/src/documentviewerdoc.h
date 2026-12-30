#pragma once

// MuPDF document wrapper owned by the document worker thread. Every public method
// is one fz_try/fz_catch transaction: MuPDF throws longjmp errors, so this
// class converts them to a QString error and never lets one escape.
//
// Coordinates handed to QML ("fitz space") are points at 72 dpi, top-left
// origin, with the document page rotation applied. Annotation geometry is
// stored in PDF space; this class converts at the boundary.

#include <QByteArray>
#include <QColor>
#include <QHash>
#include <QImage>
#include <QPair>
#include <QString>
#include <QVariantList>
#include <QVariantMap>
#include <QVector>

#include <functional>
#include <memory>

struct SelectionText;

struct DocumentViewerPageSize {
    double width = 595.0;
    double height = 842.0;
};

class DocumentViewerDoc {
public:
    DocumentViewerDoc();
    ~DocumentViewerDoc();

    DocumentViewerDoc(const DocumentViewerDoc &) = delete;
    DocumentViewerDoc &operator=(const DocumentViewerDoc &) = delete;

    bool isOpen() const { return fzDoc_ != nullptr; }
    bool isPdf() const { return doc_ != nullptr; }
    QString filePath() const { return path_; }
    QString lastError() const { return error_; }

    // Opens a document. When encrypted and the password is missing or wrong,
    // returns false with *needsPassword = true and an empty error.
    bool openFile(const QString &path, const QString &password, bool *needsPassword, QString *error);
    bool createBlankDocument(QString *error);
    void close();

    int pageCount();
    int annotationCount(int page) const;
    QVector<DocumentViewerPageSize> pageSizes();
    QVariantMap metadata();
    bool setMetadata(const QVariantMap &fields, QString *error);
    QVariantList outline(QString *error);

    // Render a page at pixelWidth logical pixels wide (after view rotation).
    // viewRotation is clockwise degrees (0/90/180/270). overlays receives
    // links, annotations, forms and the canonical (unrotated) page size.
    QImage renderPage(int page, int pixelWidth, int viewRotation, bool invert,
                      QVariantMap *overlays, QString *error);

    // Selection between two points in fitz space. Endpoints snap to glyph
    // boundaries so the selection covers real text, not a drawn rectangle.
    QVariantMap selectText(int page, double ax, double ay, double bx, double by, QString *error);
    // Select the word under a point in fitz space.
    QVariantMap selectWord(int page, double x, double y, QString *error);

    // Whole-document search. Each entry is {page, rects, quads}. The cancel
    // callback is polled between pages and inside each page's hit loop. When
    // onBatch is set it receives each page's matches and the running total as
    // soon as that page finishes.
    QVariantList search(const QString &query, int *matchCount, bool *truncated,
                        const std::function<bool()> &cancelled, QString *error,
                        const std::function<void(const QVariantList &batch, int total)> &onBatch = {});

    // Explicit OCR for one page. Runs Tesseract once, caches the resulting
    // text page, and returns false when OCR fails or finds no text. Language
    // data comes from system tessdata directories; an empty or missing
    // language falls back to English when installed, else the first language.
    bool ocrPage(int page, QString *error);
    bool ocrPage(int page, const QString &language, QString *error);
    // Installed system OCR language data and the Settings diagnostics report.
    static QVariantMap ocrInfo();
    static QVariantMap ocrDiagnostics();

    // Annotation editing. Geometry arguments are in fitz space.
    bool addMarkup(int page, const QString &type, const QVariantList &quads,
                   const QColor &color, double opacity, QString *error);
    bool addInk(int page, const QVariantList &strokes, const QColor &color,
                double width, double opacity, QString *error, bool signature = false);
    bool addFreeText(int page, double x, double y, double w, double h,
                     const QString &text, double fontSize, const QColor &color, QString *error);
    bool addNote(int page, double x, double y, const QString &text, const QColor &color, QString *error);
    bool addNote(int page, double x, double y, const QString &text, const QColor &color,
                 const QString &author, QString *error);
    bool addShape(int page, const QString &shape, double x0, double y0, double x1, double y1,
                  const QColor &stroke, double angleDeg, double lineWidth, double opacity,
                  bool fill, QString *error);
    bool addImageStamp(int page, double x, double y, double w, double h,
                       const QString &imagePath, QString *error);
    bool addTypedSignature(int page, double x, double y, double w, double h,
                           const QString &text, const QString &fontStyle,
                           const QColor &color, QString *error);
    // Standard PDF cryptographic signature (PKCS#7/CMS with an X.509
    // certificate from a PKCS#12 or PEM file). Optional OpenSSL backend.
    bool validateSigningKey(const QString &certPath, const QString &keyPath,
                            const QString &password, QString *subject, QString *error);
    bool addDigitalSignature(int page, double x, double y, double w, double h,
                             const QString &certPath, const QString &keyPath,
                             const QString &password, const QString &reason,
                             const QString &location, QString *error);
    QVariantList signatures(QString *error);
    bool addRedaction(int page, double x0, double y0, double x1, double y1, QString *error);
    bool applyRedactions(int page, QString *error);
    bool discardRedactions(QString *error);
    bool moveAnnotation(int page, int index, double dx, double dy, QString *error);
    bool moveAnnotationToPage(int page, int index, int toPage, double x, double y,
                              QString *error);
    bool deleteAnnotation(int page, int index, QString *error);
    bool setAnnotationContents(int page, int index, const QString &text, QString *error);
    bool setAnnotationDetails(int page, int index, const QString &text, const QString &author,
                              QString *error);
    bool setAnnotationColor(int page, int index, const QColor &color, QString *error);
    bool resizeAnnotation(int page, int index, double x0, double y0, double x1, double y1,
                          bool proportional, QString *error);
    bool setImageStampMode(int page, int index, bool stretch, QString *error);
    bool setImageShadow(int page, int index, bool shadow, QString *error);

    // Page operations.
    bool rotatePage(int page, int delta, QString *error);
    bool insertBlankPage(int at, QString *error);
    bool deletePage(int page, QString *error);
    bool movePage(int page, int to, QString *error);

    // Form widget editing.
    bool setWidgetValue(int page, int index, const QString &value, QString *error);

    // Undo/redo snapshots.
    QByteArray snapshot(QString *error);
    bool restoreSnapshot(const QByteArray &bytes, QString *error);

    // Save/export.
    bool saveTo(const QString &targetPath, QString *error);
    bool exportPageImage(int page, const QString &path, double zoom, int viewRotation,
                         bool invert, const QString &format, QString *error);

    // True when the last mutation found nothing to change (for example a
    // markup over an already-marked character). Bridges use it to skip undo
    // history and the dirty flag.
    bool lastMutationSkipped() const { return lastMutationSkipped_; }

private:
    bool checkEditable(QString *error);
    bool beginEdit(QString *error);
    bool openPathInto(const QString &path, const QString &password, bool *needsPassword,
                      QString *error, struct fz_document **outFzDoc,
                      struct pdf_document **outDocumentViewerDoc);
    void *ensureTextPage(int page, double *x0, double *y0, QString *error);
    SelectionText *selectionForPage(int page, double *x0, double *y0, QString *error);
    void resetPageTextCache();
    void invalidateTextCache();

    struct fz_context *ctx_ = nullptr;
    // fzDoc_ owns the document for every format. For PDF documents doc_ is
    // the pdf_document view into it (not separately owned).
    struct fz_document *fzDoc_ = nullptr;
    struct pdf_document *doc_ = nullptr;
    void *textCache_ = nullptr;
    int textCachePage_ = -1;
    double textCacheX0_ = 0;
    double textCacheY0_ = 0;
    std::unique_ptr<SelectionText> selectionCache_;
    QHash<int, void *> ocrPages_; // owns fz_stext_page pointers
    QHash<int, QPair<double, double>> ocrOrigins_;
    QString path_;
    QString password_;
    bool pendingDigitalSignature_ = false;
    QString error_;
    bool lastMutationSkipped_ = false;
};
