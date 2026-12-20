#include "vb/portalclient/vbchooser.h"

#include <QWindow>

namespace vb::portalclient {

QString parentHandleFor(QWindow *window)
{
    if (window == nullptr)
        return {};
    return window->property("vbForeignHandle").toString();
}

namespace {

Method methodFromName(const QString &mode)
{
    if (mode == QLatin1String("openMultiple") || mode == QLatin1String("OpenFileMultiple"))
        return Method::OpenMultiple;
    if (mode == QLatin1String("folder") || mode == QLatin1String("directory"))
        return Method::Folder;
    if (mode == QLatin1String("save") || mode == QLatin1String("SaveFile"))
        return Method::SaveFile;
    if (mode == QLatin1String("saveFiles") || mode == QLatin1String("SaveFiles")
        || mode == QLatin1String("saveMultiple"))
        return Method::SaveFiles;
    return Method::OpenFile;
}

QList<QPair<QString, QString>> parseChoiceOptions(const QVariant &value)
{
    QList<QPair<QString, QString>> out;
    if (value.userType() == QMetaType::QVariantMap) {
        const QVariantMap map = value.toMap();
        for (auto it = map.constBegin(); it != map.constEnd(); ++it)
            out.append({it.key(), it.value().toString()});
        return out;
    }
    const QVariantList list = value.toList();
    for (const QVariant &entry : list) {
        if (entry.userType() == QMetaType::QVariantMap) {
            const QVariantMap map = entry.toMap();
            out.append({map.value(QStringLiteral("id")).toString(),
                        map.value(QStringLiteral("label")).toString()});
        } else if (entry.userType() == QMetaType::QStringList) {
            const QStringList pair = entry.toStringList();
            if (pair.size() >= 2)
                out.append({pair.at(0), pair.at(1)});
        } else if (entry.userType() == QMetaType::QVariantList) {
            const QVariantList pair = entry.toList();
            if (pair.size() >= 2)
                out.append({pair.at(0).toString(), pair.at(1).toString()});
        }
    }
    return out;
}

Filter parseFilter(const QVariantMap &map)
{
    Filter filter;
    filter.name = map.value(QStringLiteral("name")).toString();
    const auto addPattern = [&filter](quint32 type, const QString &pattern) {
        if (!pattern.isEmpty())
            filter.patterns.append({type, pattern});
    };
    for (const QVariant &entry : map.value(QStringLiteral("patterns")).toList()) {
        if (entry.userType() == QMetaType::QString) {
            addPattern(0, entry.toString());
        } else if (entry.userType() == QMetaType::QVariantMap) {
            const QVariantMap pattern = entry.toMap();
            addPattern(quint32(pattern.value(QStringLiteral("type")).toUInt()),
                       pattern.value(QStringLiteral("pattern")).toString());
        }
    }
    for (const QVariant &entry : map.value(QStringLiteral("globs")).toList())
        addPattern(0, entry.toString());
    for (const QVariant &entry : map.value(QStringLiteral("mimes")).toList())
        addPattern(1, entry.toString());
    // A bare list of strings as the whole filter value is handled by
    // the caller; a name-only map keeps an empty pattern list,
    // which the portal reads as "all files".
    return filter;
}

} // namespace

VbChooser::VbChooser(QObject *parent)
    : QObject(parent)
{
    connect(&_client, &FileChooserClient::busyChanged, this, &VbChooser::busyChanged);
    connect(&_client, &FileChooserClient::availableChanged, this, &VbChooser::availableChanged);
    connect(&_client, &FileChooserClient::requestFinished, this,
            [this](quint64 requestId, const Result &result) {
                Q_EMIT finished(requestId, resultToMap(result));
            });
    _client.refreshAvailability();
}

void VbChooser::setParentWindowHandle(const QString &handle)
{
    if (_handle == handle)
        return;
    _handle = handle;
    Q_EMIT parentWindowHandleChanged();
}

void VbChooser::setParentWindow(QObject *window)
{
    if (_window == window)
        return;
    _window = window;
    Q_EMIT parentWindowChanged();
    if (window != nullptr) {
        const QString handle = parentHandleFor(qobject_cast<QWindow *>(window));
        if (!handle.isEmpty())
            setParentWindowHandle(handle);
    }
}

Options VbChooser::parseOptions(const QVariantMap &optionsMap) const
{
    Options options;
    options.title = optionsMap.value(QStringLiteral("title")).toString();
    options.acceptLabel = optionsMap.value(QStringLiteral("acceptLabel")).toString();
    options.currentName = optionsMap.value(QStringLiteral("currentName")).toString();
    options.currentFolder =
        optionsMap.value(QStringLiteral("currentFolder")).toString().toUtf8();
    options.currentFile = optionsMap.value(QStringLiteral("currentFile")).toString().toUtf8();
    options.multiple = optionsMap.value(QStringLiteral("multiple")).toBool();
    options.directory = optionsMap.value(QStringLiteral("directory")).toBool();
    options.modal = optionsMap.value(QStringLiteral("modal")).toBool();
    options.parentWindowHandle =
        optionsMap.value(QStringLiteral("parentWindowHandle"), _handle).toString();

    for (const QVariant &entry : optionsMap.value(QStringLiteral("filters")).toList()) {
        if (entry.userType() == QMetaType::QVariantMap)
            options.filters.append(parseFilter(entry.toMap()));
        else if (entry.userType() == QMetaType::QString)
            options.filters.append(Filter{entry.toString(), {{0, QStringLiteral("*")}}});
    }

    for (const QVariant &entry : optionsMap.value(QStringLiteral("choices")).toList()) {
        if (entry.userType() != QMetaType::QVariantMap)
            continue;
        const QVariantMap map = entry.toMap();
        Choice choice;
        choice.id = map.value(QStringLiteral("id")).toString();
        choice.label = map.value(QStringLiteral("label")).toString();
        choice.options = parseChoiceOptions(map.value(QStringLiteral("options")));
        choice.selected = map.value(QStringLiteral("selected")).toString();
        if (!choice.id.isEmpty())
            options.choices.append(choice);
    }
    return options;
}

QVariantMap VbChooser::resultToMap(const Result &result) const
{
    QVariantMap map;
    map.insert(QStringLiteral("response"), result.response);
    map.insert(QStringLiteral("uris"), result.uris);
    map.insert(QStringLiteral("paths"), result.paths);
    map.insert(QStringLiteral("writable"), result.writable);
    map.insert(QStringLiteral("choices"), result.choices);
    map.insert(QStringLiteral("error"), result.error);
    QVariantMap filter;
    if (result.hasFilter) {
        filter.insert(QStringLiteral("name"), result.filter.name);
        QVariantList patterns;
        for (const FilterPattern &pattern : result.filter.patterns) {
            QVariantMap entry;
            entry.insert(QStringLiteral("type"), int(pattern.type));
            entry.insert(QStringLiteral("pattern"), pattern.pattern);
            patterns.append(entry);
        }
        filter.insert(QStringLiteral("patterns"), patterns);
    }
    map.insert(QStringLiteral("filter"), filter);
    return map;
}

quint64 VbChooser::open(const QVariantMap &optionsMap)
{
    const Method method =
        methodFromName(optionsMap.value(QStringLiteral("mode")).toString());
    return _client.open(method, parseOptions(optionsMap));
}

void VbChooser::cancel(quint64 requestId)
{
    _client.cancel(requestId);
}

void VbChooser::refreshAvailability()
{
    _client.refreshAvailability();
}

} // namespace vb::portalclient
