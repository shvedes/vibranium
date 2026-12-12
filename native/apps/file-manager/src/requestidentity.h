#pragma once

#include "pathkey.h"

#include <QJsonObject>
#include <QJsonValue>
#include <QString>

// One local path identity as it appears in a request.
//
// Arrays accept either a display string or {path, pathKey}. A scalar path
// normally uses the sibling *Key field instead. `pathKey` is authoritative
// whenever it is present; a malformed key fails instead of falling back to
// the display text. Display strings are accepted only when every component is
// canonical UTF-8, so two entries that render identically can never be
// resolved by guessing one of them.
inline bool decodeRequestPath(const QJsonValue &value, QByteArray *raw,
                              QString *display = nullptr)
{
    QString text;
    if (value.isObject()) {
        const QJsonObject object = value.toObject();
        if (object.contains(QStringLiteral("pathKey"))) {
            // A supplied key is authoritative even when it is null or the
            // wrong type. Falling through would silently select the display
            // path instead, which is exactly the identity mix-up this
            // contract exists to prevent.
            const QJsonValue key = object.value(QStringLiteral("pathKey"));
            if (!key.isString()
                || !decodePathKey(key.toString().toLatin1(), raw))
                return false;
            if (display)
                *display = displayPathText(*raw);
            return true;
        }
        text = object.value(QStringLiteral("path")).toString();
    } else if (value.isString()) {
        text = value.toString();
    } else {
        return false;
    }
    if (text.isEmpty() || !text.startsWith(QLatin1Char('/'))
        || text.contains(QChar::Null) || !text.isValidUtf16()
        || text.contains(QChar::ReplacementCharacter))
        return false;
    const QByteArray candidate = text.toUtf8();
    if (candidate == "/") {
        *raw = candidate;
        if (display)
            *display = text;
        return true;
    }
    if (candidate.contains("//") || candidate.endsWith('/'))
        return false;
    for (const QByteArray &part : candidate.mid(1).split('/')) {
        if (part.isEmpty() || part == "." || part == "..")
            return false;
    }
    *raw = candidate;
    if (display)
        *display = text;
    return true;
}

inline QString requestPathText(const QJsonValue &value)
{
    if (value.isObject()) {
        const QJsonObject object = value.toObject();
        const QJsonValue key = object.value(QStringLiteral("pathKey"));
        if (!key.isUndefined()) {
            QByteArray raw;
            return key.isString() && decodePathKey(key.toString().toLatin1(), &raw)
                ? displayPathText(raw) : QString();
        }
        return object.value(QStringLiteral("path")).toString();
    }
    return value.toString();
}

// The same scalar identity must select both the worker lane and the handler.
inline QString requestFieldText(const QJsonObject &request, const QString &field)
{
    const auto key = request.value(field + QStringLiteral("Key"));
    if (key.isUndefined())
        return requestPathText(request.value(field));
    QByteArray path;
    return key.isString() && decodePathKey(key.toString().toLatin1(), &path)
        ? displayPathText(path) : QString();
}

inline QString requestPathMime(const QJsonValue &value)
{
    if (!value.isObject())
        return QString();
    const QString mime = value.toObject().value(QStringLiteral("mime")).toString();
    return mime.contains(QLatin1Char('/')) ? mime : QString();
}
