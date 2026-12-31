#pragma once

// Internal MuPDF/Qt helpers shared by the DocumentViewerDoc translation units.
// The public engine contract stays in documentviewerdoc.h; these helpers bridge
// MuPDF's fitz/PDF coordinate space and Qt/QML values and are never exposed to
// DocumentViewerBridge. All functions are pure with respect to document state.

#include <QByteArray>
#include <QColor>
#include <QImage>
#include <QVariant>
#include <QVariantList>
#include <QVariantMap>

#include <vector>

extern "C" {
#include <mupdf/fitz.h>
#include <mupdf/pdf.h>
}

namespace vb::documentviewer::detail {

struct FreeTextRender
{
    QImage image;
    double pointSize = 12.0;
};

// Error and metadata decoding (documentviewerpdf.cpp).
QString caughtMessage(fz_context *ctx);
QString decodeXmlEntities(const QString &input);
QString lookupMeta(fz_context *ctx, fz_document *doc, const char *key);

// Fitz/PDF geometry and colour conversions (documentviewerpdf.cpp).
QVariantList rectList(const fz_rect &r);
QVariantList pointList(const fz_point &p);
fz_quad makeQuad(fz_point ul, fz_point ur, fz_point ll, fz_point lr);
QVariantList quadList(const fz_quad &q);
fz_rect normRect(fz_rect r);
QColor colorFromPdf(fz_context *ctx, pdf_annot *annot);
void colorToPdf(const QColor &color, int *n, float out[4]);
bool quadFromVariant(const QVariant &value, fz_quad *out);
fz_quad normalizeQuad(const fz_quad &q, const fz_rect &bound);
fz_rect pdfRectToFitz(fz_rect r, const fz_matrix &inv, const fz_rect &bound);

// Annotation appearance and QML-facing conversion (documentviewerpdf.cpp).
std::vector<fz_rect> mergedQuadRects(fz_context *ctx, pdf_annot *annot, const fz_rect &origin);
void subtractCoveredRect(const fz_rect &r, const fz_rect &cover, std::vector<fz_rect> *out);
fz_rect annotationQuadBounds(fz_context *ctx, pdf_annot *annot);
void syncMarkupRectToQuads(fz_context *ctx, pdf_annot *annot);
void setSharpHighlightAppearance(fz_context *ctx, pdf_annot *annot);
void setTextMarkupAppearance(fz_context *ctx, pdf_annot *annot, enum pdf_annot_type type);
void refreshAnnotationAppearance(fz_context *ctx, pdf_annot *annot);
QString annotTypeName(fz_context *ctx, enum pdf_annot_type t);
pdf_annot *nthAnnotation(fz_context *ctx, pdf_page *page, int index, bool *found);
pdf_annot *nthWidget(fz_context *ctx, pdf_page *page, int index, bool *found);
QString widgetTypeName(enum pdf_widget_type t);
QVariantList collectOutline(fz_context *ctx, fz_document *doc, fz_outline *node);
QVariantMap annotToVariant(fz_context *ctx, pdf_annot *a, const fz_rect &bound);
QVariantMap widgetToVariant(fz_context *ctx, pdf_annot *w, const fz_rect &bound,
                            const fz_matrix &inv);

// PDF page-tree mutation helpers (documentviewerpdf.cpp).
int pagesSubtreeCount(fz_context *ctx, pdf_obj *node);
bool isPagesNode(fz_context *ctx, pdf_obj *node);
void insertPageIntoSubtree(fz_context *ctx, pdf_obj *node, int k, pdf_obj *pageObj);

// Custom shape geometry and appearance (documentviewerdoc_shapes.cpp).
void setCustomShapeAppearance(fz_context *ctx, pdf_annot *annot, const QString &shape,
                              bool fill, const float col[3], float lineWidth);
bool isCustomShape(const QString &shape);
bool readCustomShape(fz_context *ctx, pdf_annot *annot, QString *shape, bool *fill);
void refreshCustomShapeAppearance(fz_context *ctx, pdf_annot *annot);

// Shared image shadow geometry (documentviewerimage.cpp).
constexpr double kImageShadowPad = 0.12;
constexpr double kImageShadowRectScale = 1.0 + 2.0 * kImageShadowPad;
constexpr double kImageShadowContentScale = 1.0 / kImageShadowRectScale;

// Image, stamp and free-text appearance helpers (documentviewerimage.cpp).
QImage renderTypedSignatureImage(double w, double h, const QString &text,
                                 const QString &fontStyle, const QColor &color);
fz_image *imageToFz(fz_context *ctx, const QImage &src);
QByteArray encodePng(const QImage &src);
void boxBlurAlpha(QImage &img, int radius, double opacityScale);
QImage imageWithDropShadow(const QImage &source);
QImage imageFromStampObject(fz_context *ctx, pdf_document *doc, pdf_annot *annot);
void storeOriginalImage(fz_context *ctx, pdf_document *doc, pdf_obj *annotObj, const QImage &img);
QImage loadOriginalImage(fz_context *ctx, pdf_obj *annotObj);
FreeTextRender renderFreeTextImage(double w, double h, const QString &text, const QColor &color);
QColor freeTextColor(fz_context *ctx, pdf_annot *annot);
void applyFreeTextAppearance(fz_context *ctx, pdf_annot *annot, const QString &text,
                             const QColor &color);

} // namespace vb::documentviewer::detail
