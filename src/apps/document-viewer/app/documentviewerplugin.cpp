#include "documentviewerplugin.h"
#include "documentviewerbridge.h"

#include <QQmlEngine>
#include <QString>

// The MuPDF-linked half of Document Viewer. This shared library is loaded only
// after the executable starts, so a missing libmupdf cannot stop the process
// at the dynamic loader.

using vb::documentviewer::DocumentViewerBridge;
using vb::documentviewer::DocumentViewerImageProvider;

extern "C" QObject *vb_document_viewer_create_bridge(const char *statePath, const char *sessionPath)
{
    auto *bridge = new DocumentViewerBridge();
    bridge->setPaths(QString::fromLocal8Bit(statePath), QString::fromLocal8Bit(sessionPath));
    return bridge;
}

extern "C" void vb_document_viewer_attach(QObject *bridgeObject, QQmlEngine *engine)
{
    auto *bridge = qobject_cast<DocumentViewerBridge *>(bridgeObject);
    if (bridge == nullptr || engine == nullptr)
        return;
    engine->addImageProvider(QStringLiteral("documentviewer"),
                             new DocumentViewerImageProvider(bridge->imageCache()));
}

extern "C" void vb_document_viewer_set_root(QObject *bridgeObject, QObject *root)
{
    if (auto *bridge = qobject_cast<DocumentViewerBridge *>(bridgeObject))
        bridge->setRootObject(root);
}

extern "C" void vb_document_viewer_destroy_bridge(QObject *bridgeObject)
{
    delete qobject_cast<DocumentViewerBridge *>(bridgeObject);
}
