#pragma once

// C entry points exported by libvb-document-viewer-engine.so. The main
// executable resolves them with QLibrary so it does not link libmupdf and can
// still start (and report the missing MuPDF package) when MuPDF is absent.

class QObject;
class QQmlEngine;

extern "C" {
QObject *vb_document_viewer_create_bridge(const char *statePath, const char *sessionPath);
void vb_document_viewer_attach(QObject *bridge, QQmlEngine *engine);
void vb_document_viewer_set_root(QObject *bridge, QObject *root);
void vb_document_viewer_destroy_bridge(QObject *bridge);
}
