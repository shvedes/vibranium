#include "texteditorbackendbridge.h"

#include <QJSValue>

namespace vb::texteditorapp {

TextEditorBackendBridge *TextEditorBackendBridge::create(QQmlEngine *,
                                                         QJSEngine *)
{
    return new TextEditorBackendBridge;
}

double TextEditorBackendBridge::setHistoryPath(const QString &path)
{
    return request(QStringLiteral("setHistoryPath"),
                   QVariantMap{{QStringLiteral("path"), path}},
                   QJSValue(), QJSValue(), QJSValue(), QJSValue());
}

double TextEditorBackendBridge::setUndoLimit(int limit, const QString &docId,
                                               const QJSValue &onOk)
{
    QVariantMap args{{QStringLiteral("limit"), limit}};
    if (!docId.isEmpty())
        args.insert(QStringLiteral("doc"), docId);
    return request(QStringLiteral("setUndoLimit"), args, onOk,
                   QJSValue(), QJSValue(), QJSValue());
}

double TextEditorBackendBridge::setAutoSave(bool enabled)
{
    return request(QStringLiteral("setAutoSave"),
                   QVariantMap{{QStringLiteral("enabled"), enabled},
                               {QStringLiteral("intervalMs"), 15000}},
                   QJSValue(), QJSValue(), QJSValue(), QJSValue());
}

double TextEditorBackendBridge::blobBegin(const QString &docId, const QString &kind,
                                            int length, const QString &path)
{
    return request(QStringLiteral("blobBegin"),
                   QVariantMap{{QStringLiteral("doc"), docId},
                               {QStringLiteral("kind"), kind},
                               {QStringLiteral("length"), length},
                               {QStringLiteral("path"), path}},
                   QJSValue(), QJSValue(), QJSValue(), QJSValue());
}

double TextEditorBackendBridge::blobChunk(const QString &docId, const QString &kind,
                                            const QString &text)
{
    return request(QStringLiteral("blobChunk"),
                   QVariantMap{{QStringLiteral("doc"), docId},
                               {QStringLiteral("kind"), kind},
                               {QStringLiteral("text"), text}},
                   QJSValue(), QJSValue(), QJSValue(), QJSValue());
}

double TextEditorBackendBridge::blobEnd(const QString &docId, const QString &kind,
                                          bool clean, const QJSValue &onOk,
                                          const QJSValue &onFail)
{
    return request(QStringLiteral("blobEnd"),
                   QVariantMap{{QStringLiteral("doc"), docId},
                               {QStringLiteral("kind"), kind},
                               {QStringLiteral("clean"), clean}},
                   onOk, onFail, QJSValue(), QJSValue());
}

double TextEditorBackendBridge::createDoc(const QString &docId, const QString &path,
                                            const QJSValue &onOk,
                                            const QJSValue &onFail)
{
    return request(QStringLiteral("createDoc"),
                   QVariantMap{{QStringLiteral("doc"), docId},
                               {QStringLiteral("path"), path}},
                   onOk, onFail, QJSValue(), QJSValue());
}

double TextEditorBackendBridge::openDoc(const QString &docId, const QString &path,
                                          const QJSValue &onOk,
                                          const QJSValue &onFail)
{
    return request(QStringLiteral("open"),
                   QVariantMap{{QStringLiteral("doc"), docId},
                               {QStringLiteral("path"), path}},
                   onOk, onFail, QJSValue(), QJSValue());
}

double TextEditorBackendBridge::editDoc(const QString &docId, qint64 baseSeq,
                                          int start, int end,
                                          const QString &removed,
                                          const QString &text,
                                          int cursorBefore, int cursorAfter,
                                          bool standalone, const QJSValue &onOk,
                                          const QJSValue &onFail)
{
    return request(QStringLiteral("edit"),
                   QVariantMap{{QStringLiteral("doc"), docId},
                               {QStringLiteral("baseSeq"), baseSeq},
                               {QStringLiteral("start"), start},
                               {QStringLiteral("end"), end},
                               {QStringLiteral("removed"), removed},
                               {QStringLiteral("text"), text},
                               {QStringLiteral("cursorBefore"), cursorBefore},
                               {QStringLiteral("cursorAfter"), cursorAfter},
                               {QStringLiteral("standalone"), standalone}},
                   onOk, onFail, QJSValue(), QJSValue());
}

double TextEditorBackendBridge::vimKey(const QString &docId, const QString &key,
                                         int cursor, bool hasCursor,
                                         int viewTopLine, int viewBottomLine,
                                         const QJSValue &onOk,
                                         const QJSValue &onFail)
{
    QVariantMap args{{QStringLiteral("doc"), docId},
                     {QStringLiteral("key"), key},
                     {QStringLiteral("viewTopLine"), viewTopLine},
                     {QStringLiteral("viewBottomLine"), viewBottomLine}};
    if (hasCursor)
        args.insert(QStringLiteral("cursor"), cursor);
    return request(QStringLiteral("vimKey"), args, onOk, onFail,
                   QJSValue(), QJSValue());
}

double TextEditorBackendBridge::vimPaste(const QString &docId, const QString &text,
                                          int cursor, bool hasCursor,
                                          const QJSValue &onOk,
                                          const QJSValue &onFail)
{
    QVariantMap args{{QStringLiteral("doc"), docId},
                     {QStringLiteral("text"), text}};
    if (hasCursor)
        args.insert(QStringLiteral("cursor"), cursor);
    return request(QStringLiteral("vimPaste"), args, onOk, onFail,
                   QJSValue(), QJSValue());
}

double TextEditorBackendBridge::vimGet(const QString &docId, int cursor,
                                        bool hasCursor, const QJSValue &onOk,
                                        const QJSValue &onFail)
{
    QVariantMap args{{QStringLiteral("doc"), docId}};
    if (hasCursor)
        args.insert(QStringLiteral("cursor"), cursor);
    return request(QStringLiteral("vimGet"), args, onOk, onFail,
                   QJSValue(), QJSValue());
}

double TextEditorBackendBridge::vimSetEnabled(const QString &docId, bool enabled,
                                               const QVariant &cursor,
                                               const QJSValue &onOk,
                                               const QJSValue &onFail)
{
    QVariantMap args{{QStringLiteral("doc"), docId},
                     {QStringLiteral("enabled"), enabled}};
    if (cursor.isValid() && !cursor.isNull())
        args.insert(QStringLiteral("cursor"), cursor);
    return request(QStringLiteral("vimSetEnabled"), args, onOk, onFail,
                   QJSValue(), QJSValue());
}

double TextEditorBackendBridge::historyStep(const QString &docId, int count,
                                              bool towardsRedo,
                                              const QJSValue &onOk,
                                              const QJSValue &onFail)
{
    return request(towardsRedo ? QStringLiteral("redo") : QStringLiteral("undo"),
                   QVariantMap{{QStringLiteral("doc"), docId},
                               {QStringLiteral("count"), count}},
                   onOk, onFail, QJSValue(), QJSValue());
}

double TextEditorBackendBridge::replaceAll(const QString &docId,
                                             const QString &query,
                                             const QString &replacement,
                                             bool matchCase, int cursor,
                                             const QJSValue &onOk,
                                             const QJSValue &onFail)
{
    return request(QStringLiteral("replaceAll"),
                   QVariantMap{{QStringLiteral("doc"), docId},
                               {QStringLiteral("query"), query},
                               {QStringLiteral("replacement"), replacement},
                               {QStringLiteral("matchCase"), matchCase},
                               {QStringLiteral("cursor"), cursor}},
                   onOk, onFail, QJSValue(), QJSValue());
}

double TextEditorBackendBridge::analyse(const QString &docId, int revision,
                                          bool count, bool diff,
                                          const QString &format,
                                          const QJSValue &onOk,
                                          const QJSValue &onFail)
{
    return request(QStringLiteral("analyse"),
                   QVariantMap{{QStringLiteral("doc"), docId},
                               {QStringLiteral("revision"), revision},
                               {QStringLiteral("count"), count},
                               {QStringLiteral("diff"), diff},
                               {QStringLiteral("format"), format}},
                   onOk, onFail, QJSValue(), QJSValue());
}

double TextEditorBackendBridge::findAll(const QString &docId,
                                          const QString &query, bool matchCase,
                                          int limit, int revision,
                                          const QJSValue &onOk,
                                          const QJSValue &onFail)
{
    return request(QStringLiteral("findAll"),
                   QVariantMap{{QStringLiteral("doc"), docId},
                               {QStringLiteral("query"), query},
                               {QStringLiteral("matchCase"), matchCase},
                               {QStringLiteral("limit"), limit},
                               {QStringLiteral("revision"), revision}},
                   onOk, onFail, QJSValue(), QJSValue());
}

double TextEditorBackendBridge::getRange(const QString &docId, int start, int end,
                                           const QJSValue &onOk,
                                           const QJSValue &onFail)
{
    return request(QStringLiteral("getRange"),
                   QVariantMap{{QStringLiteral("doc"), docId},
                               {QStringLiteral("start"), start},
                               {QStringLiteral("end"), end}},
                   onOk, onFail, QJSValue(), QJSValue());
}

double TextEditorBackendBridge::saveDoc(const QString &docId, const QString &path,
                                          bool force, const QJSValue &onOk,
                                          const QJSValue &onFail)
{
    return request(QStringLiteral("save"),
                   QVariantMap{{QStringLiteral("doc"), docId},
                               {QStringLiteral("path"), path},
                               {QStringLiteral("force"), force}},
                   onOk, onFail, QJSValue(), QJSValue());
}

double TextEditorBackendBridge::flushHistory(const QString &docId,
                                               const QJSValue &onOk,
                                               const QJSValue &onFail)
{
    return request(QStringLiteral("flushHistory"),
                   QVariantMap{{QStringLiteral("doc"), docId}},
                   onOk, onFail, QJSValue(), QJSValue());
}

double TextEditorBackendBridge::conflictResolve(const QString &docId,
                                                  const QString &action,
                                                  const QString &path,
                                                  const QJSValue &onOk,
                                                  const QJSValue &onFail)
{
    QVariantMap args{{QStringLiteral("doc"), docId},
                     {QStringLiteral("action"), action}};
    if (!path.isEmpty())
        args.insert(QStringLiteral("path"), path);
    return request(QStringLiteral("conflictResolve"), args, onOk, onFail,
                   QJSValue(), QJSValue());
}

double TextEditorBackendBridge::reportPosition(const QString &docId, int line)
{
    return request(QStringLiteral("setPosition"),
                   QVariantMap{{QStringLiteral("doc"), docId},
                               {QStringLiteral("line"), line}},
                   QJSValue(), QJSValue(), QJSValue(), QJSValue());
}

double TextEditorBackendBridge::dropDoc(const QString &docId)
{
    return request(QStringLiteral("drop"),
                   QVariantMap{{QStringLiteral("doc"), docId}},
                   QJSValue(), QJSValue(), QJSValue(), QJSValue());
}

} // namespace vb::texteditorapp
