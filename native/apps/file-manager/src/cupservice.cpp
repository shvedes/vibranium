#include "cupservice.h"
#include "diagnostics.h"

#include "cancel.h"
#include "filestat.h"
#include "requestidentity.h"

#include <QDateTime>
#include <QDeadlineTimer>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QHash>
#include <QJsonObject>
#include <QMimeDatabase>
#include <QMimeType>
#include <QRegularExpression>
#include <QUrl>
#include <QVector>

#include <algorithm>
#include <cstring>
#include <fcntl.h>
#include <iterator>
#include <limits>
#include <memory>
#include <unistd.h>

#ifdef HAVE_CUPS_API
#include <cups/cups.h>
#include <cups/ipp.h>
#include <dlfcn.h>
#endif

namespace {

QString unavailableMessage()
{
#ifdef HAVE_CUPS_API
    return QStringLiteral("libcups.so.2 is not available");
#else
    return QStringLiteral("This build was created without CUPS");
#endif
}

Reply failed(const QString &code, const QString &message)
{
    return Reply::fail(code, message);
}

QJsonObject unavailableResult()
{
    return {
        {QStringLiteral("available"), false},
        // Reached only when the runtime library could not be loaded (or this
        // build has no CUPS support), so the client library is not usable.
        {QStringLiteral("library"), false},
        {QStringLiteral("server"), false},
        {QStringLiteral("compiled"), CupsService::compiled()},
        {QStringLiteral("version"), QString()},
        {QStringLiteral("serverName"), QString()},
        {QStringLiteral("defaultPrinter"), QString()},
        {QStringLiteral("printers"), QJsonArray()},
        {QStringLiteral("printable"), false},
        {QStringLiteral("printAs"), false},
        {QStringLiteral("unsupported"), QJsonArray()},
        {QStringLiteral("unsupportedForDefault"), QJsonArray()},
        {QStringLiteral("error"), unavailableMessage()},
    };
}

Reply availabilityReply()
{
    return Reply::ok(unavailableResult());
}

} // namespace

#ifdef HAVE_CUPS_API

namespace {

// Every libcups symbol this module uses is resolved at runtime. Linking the
// library directly would turn the optional printing capability into a
// load-time requirement for the whole application.
struct CupsApi {
    void *library = nullptr;
    bool ready = false;

    decltype(&::cupsServer) server = nullptr;
    decltype(&::cupsUser) user = nullptr;
    decltype(&::cupsLastError) lastError = nullptr;
    decltype(&::cupsLastErrorString) lastErrorString = nullptr;
    decltype(&::ippPort) port = nullptr;
    decltype(&::httpConnect2) connect2 = nullptr;
    decltype(&::httpClose) close = nullptr;
    decltype(&::httpSetTimeout) setHttpTimeout = nullptr;
    decltype(&::cupsGetDefault2) getDefault = nullptr;
    decltype(&::cupsCreateJob) createJob = nullptr;
    decltype(&::cupsStartDocument) startDocument = nullptr;
    decltype(&::cupsWriteRequestData) writeRequestData = nullptr;
    decltype(&::cupsFinishDocument) finishDocument = nullptr;
    decltype(&::cupsAddOption) addOption = nullptr;
    decltype(&::cupsFreeOptions) freeOptions = nullptr;
    decltype(&::cupsCancelJob2) cancelJob = nullptr;
    decltype(&::cupsDoRequest) doRequest = nullptr;
    decltype(&::ippNewRequest) newRequest = nullptr;
    decltype(&::ippAddString) addString = nullptr;
    decltype(&::ippAddStrings) addStrings = nullptr;
    decltype(&::ippDelete) deleteRequest = nullptr;
    decltype(&::ippGetName) getName = nullptr;
    decltype(&::ippGetValueTag) getValueTag = nullptr;
    decltype(&::ippGetCount) getCount = nullptr;
    decltype(&::ippGetString) getString = nullptr;
    decltype(&::ippGetInteger) getInteger = nullptr;
    decltype(&::ippGetBoolean) getBoolean = nullptr;
    decltype(&::ippGetRange) getRange = nullptr;
    decltype(&::ippGetResolution) getResolution = nullptr;
    decltype(&::ippFirstAttribute) firstAttribute = nullptr;
    decltype(&::ippNextAttribute) nextAttribute = nullptr;
    decltype(&::ippGetCollection) getCollection = nullptr;
    decltype(&::ippGetStatusCode) getStatusCode = nullptr;
    decltype(&::ippGetGroupTag) getGroupTag = nullptr;
};

template<typename Slot>
bool resolve(void *library, const char *name, Slot &slot)
{
    slot = reinterpret_cast<Slot>(dlsym(library, name));
    return slot != nullptr;
}

CupsApi &cupsApi()
{
    static CupsApi api = [] {
        CupsApi loaded;
        // The versioned soname is what a distribution installs; the
        // unversioned name is only a development symlink and is not required.
        loaded.library = dlopen("libcups.so.2", RTLD_NOW | RTLD_LOCAL);
        if (!loaded.library)
            loaded.library = dlopen("libcups.so", RTLD_NOW | RTLD_LOCAL);
        if (!loaded.library)
            return loaded;
        bool ok = true;
        ok &= resolve(loaded.library, "cupsServer", loaded.server);
        ok &= resolve(loaded.library, "cupsUser", loaded.user);
        ok &= resolve(loaded.library, "cupsLastError", loaded.lastError);
        ok &= resolve(loaded.library, "cupsLastErrorString", loaded.lastErrorString);
        ok &= resolve(loaded.library, "ippPort", loaded.port);
        ok &= resolve(loaded.library, "httpConnect2", loaded.connect2);
        ok &= resolve(loaded.library, "httpClose", loaded.close);
        ok &= resolve(loaded.library, "httpSetTimeout", loaded.setHttpTimeout);
        ok &= resolve(loaded.library, "cupsGetDefault2", loaded.getDefault);
        ok &= resolve(loaded.library, "cupsCreateJob", loaded.createJob);
        ok &= resolve(loaded.library, "cupsStartDocument", loaded.startDocument);
        ok &= resolve(loaded.library, "cupsWriteRequestData", loaded.writeRequestData);
        ok &= resolve(loaded.library, "cupsFinishDocument", loaded.finishDocument);
        ok &= resolve(loaded.library, "cupsAddOption", loaded.addOption);
        ok &= resolve(loaded.library, "cupsFreeOptions", loaded.freeOptions);
        ok &= resolve(loaded.library, "cupsCancelJob2", loaded.cancelJob);
        ok &= resolve(loaded.library, "cupsDoRequest", loaded.doRequest);
        ok &= resolve(loaded.library, "ippNewRequest", loaded.newRequest);
        ok &= resolve(loaded.library, "ippAddString", loaded.addString);
        ok &= resolve(loaded.library, "ippAddStrings", loaded.addStrings);
        ok &= resolve(loaded.library, "ippDelete", loaded.deleteRequest);
        ok &= resolve(loaded.library, "ippGetName", loaded.getName);
        ok &= resolve(loaded.library, "ippGetValueTag", loaded.getValueTag);
        ok &= resolve(loaded.library, "ippGetCount", loaded.getCount);
        ok &= resolve(loaded.library, "ippGetString", loaded.getString);
        ok &= resolve(loaded.library, "ippGetInteger", loaded.getInteger);
        ok &= resolve(loaded.library, "ippGetBoolean", loaded.getBoolean);
        ok &= resolve(loaded.library, "ippGetRange", loaded.getRange);
        ok &= resolve(loaded.library, "ippGetResolution", loaded.getResolution);
        ok &= resolve(loaded.library, "ippFirstAttribute", loaded.firstAttribute);
        ok &= resolve(loaded.library, "ippNextAttribute", loaded.nextAttribute);
        ok &= resolve(loaded.library, "ippGetCollection", loaded.getCollection);
        ok &= resolve(loaded.library, "ippGetStatusCode", loaded.getStatusCode);
        ok &= resolve(loaded.library, "ippGetGroupTag", loaded.getGroupTag);
        loaded.ready = ok;
        if (!ok) {
            dlclose(loaded.library);
            loaded.library = nullptr;
        }
        return loaded;
    }();
    return api;
}

// libcups exports no version query; the version compiled into the client is
// the one the resolved ABI was declared against.
QString cupsLibraryVersion()
{
    return QStringLiteral("%1.%2.%3")
        .arg(CUPS_VERSION_MAJOR)
        .arg(CUPS_VERSION_MINOR)
        .arg(CUPS_VERSION_PATCH);
}

QString lastError()
{
    CupsApi &api = cupsApi();
    if (!api.ready)
        return unavailableMessage();
    const char *text = api.lastErrorString();
    if (text && *text)
        return QString::fromUtf8(text);
    return QStringLiteral("CUPS request failed");
}

bool ippIsError(ipp_status_t status)
{
    return int(status) >= int(IPP_STATUS_ERROR_BAD_REQUEST);
}

QString percentName(const QString &name)
{
    return QString::fromUtf8(QUrl::toPercentEncoding(name));
}

QString serverAuthority()
{
    CupsApi &api = cupsApi();
    const char *server = api.ready ? api.server() : nullptr;
    QString host = server ? QString::fromUtf8(server) : QStringLiteral("localhost");
    if (host.isEmpty())
        host = QStringLiteral("localhost");
    const int port = api.ready ? api.port() : 631;
    // CUPS_SERVER accepts host, host:port and socket paths. cupsServer()
    // already strips an explicit port, which ippPort() reports separately.
    if (port > 0 && port != 631)
        host += QLatin1Char(':') + QString::number(port);
    return host;
}

QString printerUri(const QString &name)
{
    return QStringLiteral("ipp://%1/printers/%2").arg(serverAuthority(), percentName(name));
}

QString rootUri()
{
    return QStringLiteral("ipp://%1/").arg(serverAuthority());
}

QString requestingUser()
{
    CupsApi &api = cupsApi();
    const char *user = api.ready ? api.user() : nullptr;
    const QString value = user ? QString::fromUtf8(user).trimmed() : QString();
    return value.isEmpty() ? QStringLiteral("vibranium") : value;
}

struct Values {
    QStringList words;
    QVector<int> numbers;
    int lower = 0;
    int upper = 0;
    bool present = false;
};

using Attrs = QHash<QString, Values>;
using Collections = QHash<QString, QVector<QJsonObject>>;

QString firstWord(const Attrs &attrs, const QString &name);
QStringList words(const Attrs &attrs, const QString &name);
bool boolValue(const Attrs &attrs, const QString &name, bool fallback);
QStringList dedupe(const QStringList &values);

QJsonObject collectionJson(ipp_t *collection)
{
    CupsApi &api = cupsApi();
    QJsonObject out;
    if (!collection)
        return out;
    for (ipp_attribute_t *attribute = api.firstAttribute(collection); attribute;
         attribute = api.nextAttribute(collection)) {
        const char *rawName = api.getName(attribute);
        if (!rawName)
            continue;
        const QString name = QString::fromLatin1(rawName);
        const ipp_tag_t tag = api.getValueTag(attribute);
        const int count = api.getCount(attribute);
        QJsonArray values;
        for (int i = 0; i < count; ++i) {
            if (tag == IPP_TAG_BEGIN_COLLECTION) {
                ipp_t *nested = api.getCollection(attribute, i);
                if (nested)
                    values.append(collectionJson(nested));
                continue;
            }
            if (tag == IPP_TAG_INTEGER || tag == IPP_TAG_ENUM) {
                values.append(api.getInteger(attribute, i));
                continue;
            }
            if (tag == IPP_TAG_BOOLEAN) {
                values.append(api.getBoolean(attribute, i) != 0);
                continue;
            }
            if (tag == IPP_TAG_RANGE) {
                int upper = 0;
                const int lower = api.getRange(attribute, i, &upper);
                values.append(QStringLiteral("%1-%2").arg(lower).arg(upper));
                continue;
            }
            const char *text = api.getString(attribute, i, nullptr);
            if (text)
                values.append(QString::fromUtf8(text));
        }
        if (values.size() == 1)
            out.insert(name, values.first());
        else if (values.size() > 1)
            out.insert(name, values);
    }
    return out;
}

ipp_t *printerAttributesRequest(const QString &printer)
{
    CupsApi &api = cupsApi();
    if (!api.ready)
        return nullptr;
    api.lastError();
    ipp_t *request = api.newRequest(IPP_OP_GET_PRINTER_ATTRIBUTES);
    if (!request)
        return nullptr;
    const QByteArray uri = printerUri(printer).toUtf8();
    const QByteArray user = requestingUser().toUtf8();
    api.addString(request, IPP_TAG_OPERATION, IPP_TAG_CHARSET, "attributes-charset", nullptr,
                  "utf-8");
    api.addString(request, IPP_TAG_OPERATION, IPP_TAG_LANGUAGE,
                  "attributes-natural-language", nullptr, "en");
    api.addString(request, IPP_TAG_OPERATION, IPP_TAG_URI, "printer-uri", nullptr, uri.constData());
    api.addString(request, IPP_TAG_OPERATION, IPP_TAG_NAME, "requesting-user-name", nullptr,
                  user.constData());

    static const char *const requested[] = {
        "printer-name",
        "printer-info",
        "printer-location",
        "printer-make-and-model",
        "printer-state",
        "printer-state-reasons",
        "printer-state-message",
        "printer-is-accepting-jobs",
        "printer-uri-supported",
        "document-format-supported",
        "document-format-default",
        "copies-supported",
        "copies-default",
        "media-supported",
        "media-default",
        "media-ready",
        "media-type-supported",
        "media-type-default",
        "media-source-supported",
        "media-source-default",
        "media-col-default",
        "media-col-database",
        "sides-supported",
        "sides-default",
        "print-color-mode-supported",
        "print-color-mode-default",
        "printer-resolution-supported",
        "printer-resolution-default",
        "print-quality-supported",
        "print-quality-default",
        "orientation-requested-supported",
        "orientation-requested-default",
        "number-up-supported",
        "number-up-default",
        "page-ranges-supported",
        "multiple-document-handling-supported",
        "multiple-document-handling-default",
        "finishings-supported",
        "finishings-default",
        "job-creation-attributes-supported",
    };
    // A 1setOf attribute carries its values in one attribute. One
    // requested-attributes attribute per name makes CUPS read only the first
    // one, which silently narrows the whole capability model.
    api.addStrings(request, IPP_TAG_OPERATION, IPP_TAG_KEYWORD, "requested-attributes",
                   int(std::size(requested)), nullptr, requested);
    return request;
}

void appendPrinterAttribute(ipp_attribute_t *attribute, Attrs *attrs, Collections *collections)
{
    CupsApi &api = cupsApi();
    const char *rawName = api.getName(attribute);
    if (!rawName)
        return;
    const QString name = QString::fromLatin1(rawName);
    const ipp_tag_t tag = api.getValueTag(attribute);
    const int count = api.getCount(attribute);
    if (tag == IPP_TAG_BEGIN_COLLECTION) {
        QVector<QJsonObject> entries;
        for (int i = 0; i < count; ++i) {
            ipp_t *collection = api.getCollection(attribute, i);
            if (collection)
                entries.append(collectionJson(collection));
        }
        if (!entries.isEmpty())
            (*collections)[name] += entries;
        return;
    }
    // A 1setOf may arrive as one multi-valued attribute or as repeated
    // attributes with the same name. Merge both encodings.
    Values &values = (*attrs)[name];
    values.present = true;
    for (int i = 0; i < count; ++i) {
        if (tag == IPP_TAG_INTEGER || tag == IPP_TAG_ENUM) {
            const int value = api.getInteger(attribute, i);
            values.numbers.append(value);
            values.words.append(QString::number(value));
        } else if (tag == IPP_TAG_BOOLEAN) {
            const int value = api.getBoolean(attribute, i);
            values.numbers.append(value);
            values.words.append(value != 0 ? QStringLiteral("true")
                                           : QStringLiteral("false"));
        } else if (tag == IPP_TAG_RANGE) {
            int upper = 0;
            const int lower = api.getRange(attribute, i, &upper);
            values.lower = lower;
            values.upper = upper;
            values.words.append(QStringLiteral("%1-%2").arg(lower).arg(upper));
        } else if (tag == IPP_TAG_RESOLUTION) {
            int yres = 0;
            ipp_res_t units = IPP_RES_PER_INCH;
            const int xres = api.getResolution(attribute, i, &yres, &units);
            const QString suffix = units == IPP_RES_PER_CM ? QStringLiteral("dpcm")
                                                           : QStringLiteral("dpi");
            const QString value = xres == yres
                ? QStringLiteral("%1%2").arg(xres).arg(suffix)
                : QStringLiteral("%1x%2%3").arg(xres).arg(yres).arg(suffix);
            values.words.append(value);
        } else {
            const char *text = api.getString(attribute, i, nullptr);
            if (text)
                values.words.append(QString::fromUtf8(text));
        }
    }
}

void readPrinterAttributes(ipp_t *response, Attrs *attrs, Collections *collections)
{
    CupsApi &api = cupsApi();
    for (ipp_attribute_t *attribute = api.firstAttribute(response); attribute;
         attribute = api.nextAttribute(response)) {
        if (api.getGroupTag(attribute) != IPP_TAG_PRINTER)
            continue;
        appendPrinterAttribute(attribute, attrs, collections);
    }
}

struct PrinterRow {
    QString name;
    QString info;
    QString location;
    QString model;
    QString rawState;
    QStringList reasons;
    QStringList formats;
    bool accepting = false;
    bool isDefault = false;
};

ipp_t *printersRequest()
{
    CupsApi &api = cupsApi();
    if (!api.ready)
        return nullptr;
    api.lastError();
    // CUPS servers expose CUPS-Get-Printers (0x4002), not the newer
    // standard Get-Printers operation (0x004F). Using the standard value makes
    // a real server answer "operation not supported" and hides every queue.
    ipp_t *request = api.newRequest(IPP_OP_CUPS_GET_PRINTERS);
    if (!request)
        return nullptr;
    const QByteArray uri = rootUri().toUtf8();
    const QByteArray user = requestingUser().toUtf8();
    api.addString(request, IPP_TAG_OPERATION, IPP_TAG_CHARSET, "attributes-charset", nullptr,
                  "utf-8");
    api.addString(request, IPP_TAG_OPERATION, IPP_TAG_LANGUAGE,
                  "attributes-natural-language", nullptr, "en");
    api.addString(request, IPP_TAG_OPERATION, IPP_TAG_URI, "printer-uri", nullptr, uri.constData());
    api.addString(request, IPP_TAG_OPERATION, IPP_TAG_NAME, "requesting-user-name", nullptr,
                  user.constData());
    static const char *const requested[] = {
        "printer-name",
        "printer-info",
        "printer-location",
        "printer-make-and-model",
        "printer-state",
        "printer-state-reasons",
        "printer-is-accepting-jobs",
        "printer-uri-supported",
        "document-format-supported",
    };
    api.addStrings(request, IPP_TAG_OPERATION, IPP_TAG_KEYWORD, "requested-attributes",
                   int(std::size(requested)), nullptr, requested);
    return request;
}

void readPrinterRows(ipp_t *response, QVector<PrinterRow> *rows)
{
    CupsApi &api = cupsApi();
    Attrs attrs;
    Collections collections;
    const auto flush = [&] {
        const QString name = firstWord(attrs, QStringLiteral("printer-name"));
        if (!name.isEmpty()) {
            PrinterRow row;
            row.name = name;
            row.info = firstWord(attrs, QStringLiteral("printer-info"));
            row.location = firstWord(attrs, QStringLiteral("printer-location"));
            row.model = firstWord(attrs, QStringLiteral("printer-make-and-model"));
            row.rawState = firstWord(attrs, QStringLiteral("printer-state"));
            row.accepting = boolValue(attrs, QStringLiteral("printer-is-accepting-jobs"), false);
            const QStringList reasons = words(attrs, QStringLiteral("printer-state-reasons"));
            for (const QString &reason : reasons) {
                if (reason != QLatin1String("none") && !row.reasons.contains(reason))
                    row.reasons << reason;
            }
            row.formats = dedupe(words(attrs, QStringLiteral("document-format-supported")));
            // A queue without a state cannot receive a document. CUPS also
            // lists stale DNS-SD aliases this way; never offer them.
            if (!row.rawState.isEmpty())
                rows->append(row);
        }
        attrs.clear();
        collections.clear();
    };
    for (ipp_attribute_t *attribute = api.firstAttribute(response); attribute;
         attribute = api.nextAttribute(response)) {
        const ipp_tag_t group = api.getGroupTag(attribute);
        if (group == IPP_TAG_ZERO) {
            flush();
            continue;
        }
        if (group != IPP_TAG_PRINTER)
            continue;
        const char *rawName = api.getName(attribute);
        if (rawName && std::strcmp(rawName, "printer-name") == 0
            && attrs.contains(QStringLiteral("printer-name"))) {
            flush();
        }
        appendPrinterAttribute(attribute, &attrs, &collections);
    }
    flush();
}

QString firstWord(const Attrs &attrs, const QString &name)
{
    const Values value = attrs.value(name);
    return value.words.isEmpty() ? QString() : value.words.first();
}

QStringList words(const Attrs &attrs, const QString &name)
{
    return attrs.value(name).words;
}

int intValue(const Attrs &attrs, const QString &name, int fallback)
{
    const Values value = attrs.value(name);
    if (!value.numbers.isEmpty())
        return value.numbers.first();
    bool ok = false;
    const int parsed = value.words.isEmpty() ? 0 : value.words.first().toInt(&ok);
    return ok ? parsed : fallback;
}

bool boolValue(const Attrs &attrs, const QString &name, bool fallback)
{
    const QString value = firstWord(attrs, name);
    if (value == QLatin1String("true"))
        return true;
    if (value == QLatin1String("false"))
        return false;
    return fallback;
}

QString humanize(const QString &keyword)
{
    QString text = keyword;
    text.replace(QLatin1Char('_'), QLatin1Char(' '));
    text.replace(QLatin1Char('-'), QLatin1Char(' '));
    text = text.simplified();
    bool capitalize = true;
    for (int i = 0; i < text.size(); ++i) {
        if (capitalize && text.at(i).isLetter()) {
            text[i] = text.at(i).toUpper();
            capitalize = false;
        } else if (text.at(i) == QLatin1Char(' ')) {
            capitalize = true;
        }
    }
    return text;
}

QString mediaLabel(const QString &id)
{
    QString prefix;
    QString body = id;
    static const struct {
        const char *key;
        const char *label;
    } regions[] = {
        {"iso", "ISO "}, {"na", "US "}, {"jis", "JIS "},
        {"om", "OM "}, {"prc", "PRC "}, {"custom", "Custom "},
    };
    for (const auto &region : regions) {
        const QString key = QString::fromLatin1(region.key);
        if (body == key) {
            body.clear();
            prefix = QString::fromLatin1(region.label).trimmed();
            break;
        }
        if (body.startsWith(key + QLatin1Char('_'))) {
            body = body.mid(key.size() + 1);
            prefix = QString::fromLatin1(region.label);
            break;
        }
    }
    QString dimensions;
    static const QRegularExpression dims(
        QStringLiteral("^(.*?)[ _](\\d+(?:\\.\\d+)?x\\d+(?:\\.\\d+)?(?:mm|in|cm))$"));
    const QRegularExpressionMatch match = dims.match(body);
    if (match.hasMatch()) {
        body = match.captured(1);
        dimensions = match.captured(2);
    }
    const QString label = prefix + humanize(body);
    if (!dimensions.isEmpty())
        return QStringLiteral("%1 (%2)").arg(label.trimmed(), dimensions);
    return label.trimmed();
}

QJsonObject mediaSizeMm(const QString &id)
{
    static const QRegularExpression pattern(
        QStringLiteral("(\\d+(?:\\.\\d+)?)x(\\d+(?:\\.\\d+)?)(mm|in|cm)"));
    const QRegularExpressionMatch match = pattern.match(id);
    if (!match.hasMatch())
        return {};
    const double first = match.captured(1).toDouble();
    const double second = match.captured(2).toDouble();
    const QString unit = match.captured(3);
    const double factor = unit == QLatin1String("in") ? 25.4
        : unit == QLatin1String("cm") ? 10.0 : 1.0;
    return QJsonObject{
        {QStringLiteral("width"), qRound(first * factor * 100.0) / 100.0},
        {QStringLiteral("height"), qRound(second * factor * 100.0) / 100.0},
    };
}

QString sidesLabel(const QString &value)
{
    if (value == QLatin1String("one-sided"))
        return QStringLiteral("One-sided");
    if (value == QLatin1String("two-sided-long-edge"))
        return QStringLiteral("Two-sided (long edge)");
    if (value == QLatin1String("two-sided-short-edge"))
        return QStringLiteral("Two-sided (short edge)");
    return humanize(value);
}

QString colorLabel(const QString &value)
{
    if (value == QLatin1String("color"))
        return QStringLiteral("Color");
    if (value == QLatin1String("monochrome"))
        return QStringLiteral("Monochrome");
    if (value == QLatin1String("auto"))
        return QStringLiteral("Automatic");
    if (value == QLatin1String("auto-monochrome"))
        return QStringLiteral("Automatic monochrome");
    if (value == QLatin1String("process-monochrome"))
        return QStringLiteral("Process monochrome");
    return humanize(value);
}

QString orientationLabel(const QString &value)
{
    if (value == QLatin1String("3"))
        return QStringLiteral("Portrait");
    if (value == QLatin1String("4"))
        return QStringLiteral("Landscape");
    if (value == QLatin1String("5"))
        return QStringLiteral("Reverse landscape");
    if (value == QLatin1String("6"))
        return QStringLiteral("Reverse portrait");
    return humanize(value);
}

QString qualityLabel(const QString &value)
{
    if (value == QLatin1String("3"))
        return QStringLiteral("Draft");
    if (value == QLatin1String("4"))
        return QStringLiteral("Normal");
    if (value == QLatin1String("5"))
        return QStringLiteral("High");
    return humanize(value);
}

QString sourceLabel(const QString &value)
{
    if (value == QLatin1String("auto"))
        return QStringLiteral("Automatic");
    if (value == QLatin1String("main"))
        return QStringLiteral("Main tray");
    if (value == QLatin1String("manual"))
        return QStringLiteral("Manual feed");
    if (value == QLatin1String("by-pass-tray"))
        return QStringLiteral("Bypass tray");
    if (value == QLatin1String("large-capacity"))
        return QStringLiteral("Large capacity");
    return humanize(value);
}

QString finishingLabel(const QString &value)
{
    if (value == QLatin1String("3"))
        return QStringLiteral("None");
    if (value == QLatin1String("4"))
        return QStringLiteral("Staple");
    if (value == QLatin1String("5"))
        return QStringLiteral("Punch");
    if (value == QLatin1String("6"))
        return QStringLiteral("Cover");
    if (value == QLatin1String("7"))
        return QStringLiteral("Bind");
    if (value == QLatin1String("8"))
        return QStringLiteral("Saddle stitch");
    if (value == QLatin1String("9"))
        return QStringLiteral("Edge stitch");
    if (value == QLatin1String("20"))
        return QStringLiteral("Staple (top left)");
    return QStringLiteral("Finishing %1").arg(value);
}

QString resolutionLabel(const QString &value)
{
    QString text = value;
    if (text.endsWith(QLatin1String("dpi")))
        text.chop(3);
    else if (text.endsWith(QLatin1String("dpcm")))
        text.chop(4);
    text.replace(QLatin1Char('x'), QLatin1Char(' '));
    text = text.simplified();
    return text + (value.endsWith(QLatin1String("dpcm")) ? QStringLiteral(" dpcm")
                                                          : QStringLiteral(" dpi"));
}

QStringList dedupe(const QStringList &values)
{
    QStringList out;
    for (const QString &value : values) {
        if (!value.isEmpty() && !out.contains(value))
            out << value;
    }
    return out;
}

QJsonObject choiceOption(const QStringList &ids, const QStringList &labels,
                         const QString &fallback)
{
    QJsonArray values;
    QStringList clean = dedupe(ids);
    for (const QString &id : clean) {
        const int at = ids.indexOf(id);
        const QString label = at >= 0 && at < labels.size() ? labels.at(at) : humanize(id);
        values.append(QJsonObject{{QStringLiteral("id"), id},
                                  {QStringLiteral("label"), label}});
    }
    QString def = fallback;
    if (!clean.contains(def))
        def = clean.isEmpty() ? QString() : clean.first();
    return QJsonObject{{QStringLiteral("values"), values},
                       {QStringLiteral("default"), def}};
}

QJsonObject numericOption(int minimum, int maximum, int fallback,
                          const QJsonArray &values = {})
{
    return QJsonObject{{QStringLiteral("min"), minimum},
                       {QStringLiteral("max"), maximum},
                       {QStringLiteral("default"), fallback},
                       {QStringLiteral("values"), values}};
}

QString stateLabel(const QString &raw)
{
    if (raw == QLatin1String("3"))
        return QStringLiteral("idle");
    if (raw == QLatin1String("4"))
        return QStringLiteral("processing");
    if (raw == QLatin1String("5"))
        return QStringLiteral("stopped");
    return raw.isEmpty() ? QStringLiteral("unknown") : raw;
}

QString jobStateLabel(int state)
{
    switch (state) {
    case IPP_JOB_PENDING:
        return QStringLiteral("pending");
    case IPP_JOB_HELD:
        return QStringLiteral("held");
    case IPP_JOB_PROCESSING:
        return QStringLiteral("printing");
    case IPP_JOB_STOPPED:
        return QStringLiteral("stopped");
    case IPP_JOB_CANCELED:
        return QStringLiteral("canceled");
    case IPP_JOB_ABORTED:
        return QStringLiteral("aborted");
    case IPP_JOB_COMPLETED:
        return QStringLiteral("completed");
    default:
        return QStringLiteral("unknown");
    }
}

bool activeJobState(int state)
{
    return state == IPP_JOB_PENDING || state == IPP_JOB_HELD
        || state == IPP_JOB_PROCESSING || state == IPP_JOB_STOPPED;
}

QString singleOrFirst(const QJsonValue &value)
{
    if (value.isArray()) {
        const QJsonArray array = value.toArray();
        return array.isEmpty() ? QString() : array.first().toVariant().toString();
    }
    return value.toVariant().toString();
}

struct Selection {
    QStringList paths;       // display text, for notices and JSON
    QVector<QByteArray> rawPaths; // aligned with paths when usable
    QStringList mimes;
    QStringList invalid;
    bool usable = false;
};

Selection resolveSelection(const QJsonArray &paths)
{
    Selection selection;
    QMimeDatabase database;
    for (const QJsonValue &entry : paths) {
        QByteArray raw;
        QString display;
        if (!decodeRequestPath(entry, &raw, &display)) {
            selection.invalid << requestPathText(entry);
            continue;
        }
        FileStat facts;
        // Remote URIs, device nodes and folders have no document format that
        // this queue contract can prepare. They are reported, never skipped.
        if (!statPath(raw, false, &facts, nullptr) || !facts.isRegular()) {
            selection.invalid << display;
            continue;
        }
        QString mime = requestPathMime(entry);
        if (mime.isEmpty()) {
            const QMimeType type = database.mimeTypeForFile(display,
                                                            QMimeDatabase::MatchDefault);
            mime = type.name();
        }
        if (mime.isEmpty() || mime == QLatin1String("application/octet-stream")) {
            selection.invalid << display;
            continue;
        }
        selection.paths << display;
        selection.rawPaths << raw;
        selection.mimes << mime;
    }
    selection.usable = !selection.paths.isEmpty() && selection.invalid.isEmpty()
        && selection.mimes.size() == selection.paths.size()
        && selection.rawPaths.size() == selection.paths.size();
    return selection;
}

bool formatSupported(const QStringList &formats, const QString &mime)
{
    if (formats.isEmpty() || mime.isEmpty())
        return false;
    for (const QString &format : formats) {
        // A raw queue accepts the document unchanged. CUPS itself reports
        // this; the application does not guess that a filter exists.
        if (format == QLatin1String("application/octet-stream")
            || format == QLatin1String("application/vnd.cups-raw"))
            return true;
        if (format.compare(mime, Qt::CaseInsensitive) == 0)
            return true;
        if (format.endsWith(QLatin1String("/*"))
            && mime.startsWith(format.left(format.size() - 1), Qt::CaseInsensitive))
            return true;
    }
    return false;
}

bool allSupported(const QStringList &formats, const QStringList &mimes)
{
    if (mimes.isEmpty())
        return false;
    for (const QString &mime : mimes) {
        if (!formatSupported(formats, mime))
            return false;
    }
    return true;
}

QString optionString(const QJsonValue &value)
{
    if (value.isBool())
        return value.toBool() ? QStringLiteral("true") : QStringLiteral("false");
    if (value.isDouble())
        return QString::number(qRound(value.toDouble()));
    return value.toString();
}

} // namespace

namespace {

// libcups reports a socket timeout on its own schedule. The timeout callback
// runs on the Print lane, so it can check the job's cancellation flag and the
// monotonic request deadline without locks. Returning 1 keeps waiting and
// returning 0 aborts the read or write with IPP_TIMEOUT.
constexpr double kIoTickSeconds = 0.25;
constexpr qint64 kDiscoveryTtlMs = 2000;
constexpr qint64 kAttributesTtlMs = 10000;
constexpr int kIoBudgetMs = 1500;
constexpr int kSubmitBudgetMs = 20000;
constexpr int kCancelBudgetMs = 750;

struct Failure {
    QString code;
    QString message;
    bool ok() const { return code.isEmpty(); }
};

struct TimeoutState {
    QDeadlineTimer *deadline = nullptr;
    const CancelToken *cancel = nullptr;
};

int timeoutCallback(http_t *, void *data)
{
    const auto *state = static_cast<const TimeoutState *>(data);
    if (state->cancel && state->cancel->cancelled())
        return 0;
    if (state->deadline && state->deadline->hasExpired())
        return 0;
    return 1;
}

} // namespace

struct CupsService::Impl {
    struct CachedPrinter {
        QStringList formats;
        QString signature;
        qint64 checkedAt = 0;
        Attrs attrs;
        Collections collections;
        qint64 attrsAt = 0;
        bool hasAttributes = false;
    };

    struct Discovery {
        QVector<PrinterRow> rows;
        QString defaultPrinter;
        QString serverKey;
        qint64 at = 0;
        bool valid = false;
    };

    ~Impl() { close(); }

    // Owned by the Print lane only. A request reuses this connection until a
    // transport failure closes it; the next request reconnects against the
    // current CUPS_SERVER without restarting the backend.
    http_t *http = nullptr;
    QString httpKey;
    QHash<QString, CachedPrinter> printers;
    Discovery discovery;

    QString serverKey() const
    {
        CupsApi &api = cupsApi();
        return QString::fromUtf8(api.ready ? api.server() : "localhost")
            + QLatin1Char(':') + QString::number(api.ready ? api.port() : 631);
    }

    void close()
    {
        if (http) {
            cupsApi().close(http);
            http = nullptr;
        }
        httpKey.clear();
    }

    void invalidate()
    {
        close();
        discovery.valid = false;
        printers.clear();
    }

    QString lastErrorText() const
    {
        CupsApi &api = cupsApi();
        if (!api.ready)
            return unavailableMessage();
        const char *text = api.lastErrorString();
        if (text && *text)
            return QString::fromUtf8(text);
        return QStringLiteral("CUPS request failed");
    }

    Failure failureFor(const TimeoutState &state, const QString &cancelMessage,
                       const QString &fallbackCode = QStringLiteral("unavailable")) const
    {
        if (state.cancel && state.cancel->cancelled())
            return {QStringLiteral("cancelled"), cancelMessage};
        if (state.deadline && state.deadline->hasExpired())
            return {QStringLiteral("timeout"),
                    QStringLiteral("The printer service did not answer in time")};
        if (cupsApi().lastError() == IPP_TIMEOUT)
            return {QStringLiteral("timeout"),
                    QStringLiteral("The printer service did not answer in time")};
        return {fallbackCode, lastErrorText()};
    }

    http_t *connection(QDeadlineTimer &deadline, const CancelToken &cancel,
                       const QString &cancelMessage, Failure *failure)
    {
        CupsApi &api = cupsApi();
        const QString key = serverKey();
        if (http && httpKey == key)
            return http;
        close();

        if (cancel.cancelled()) {
            *failure = {QStringLiteral("cancelled"), cancelMessage};
            return nullptr;
        }
        const qint64 remaining = deadline.remainingTime();
        if (remaining <= 0) {
            *failure = {QStringLiteral("timeout"),
                        QStringLiteral("The printer service did not answer in time")};
            return nullptr;
        }
        const char *server = api.server();
        if (!server || !*server) {
            *failure = {QStringLiteral("unavailable"),
                        QStringLiteral("No CUPS server is configured")};
            return nullptr;
        }
        const int connectMs = int(qBound<qint64>(qint64{1}, remaining, qint64{1500}));
        http = api.connect2(server, api.port(), nullptr, AF_UNSPEC,
                            HTTP_ENCRYPTION_IF_REQUESTED, 1, connectMs,
                            cancel.cupsCancel());
        if (!http) {
            const TimeoutState state{&deadline, &cancel};
            *failure = failureFor(state, cancelMessage);
            return nullptr;
        }
        httpKey = key;
        return http;
    }

    ipp_t *perform(ipp_t *request, const char *resource, QDeadlineTimer &deadline,
                   const CancelToken &cancel, const QString &cancelMessage,
                   const QString &fallbackCode, Failure *failure)
    {
        CupsApi &api = cupsApi();
        if (!request) {
            *failure = {fallbackCode, QStringLiteral("Could not create a CUPS request")};
            return nullptr;
        }
        if (cancel.cancelled()) {
            api.deleteRequest(request);
            *failure = {QStringLiteral("cancelled"), cancelMessage};
            return nullptr;
        }
        if (deadline.hasExpired()) {
            api.deleteRequest(request);
            *failure = {QStringLiteral("timeout"),
                        QStringLiteral("The printer service did not answer in time")};
            return nullptr;
        }
        http_t *conn = connection(deadline, cancel, cancelMessage, failure);
        if (!conn) {
            api.deleteRequest(request);
            return nullptr;
        }

        TimeoutState state{&deadline, &cancel};
        api.setHttpTimeout(conn, kIoTickSeconds, timeoutCallback, &state);
        ipp_t *response = api.doRequest(conn, request, resource);
        if (!response) {
            const Failure classified = failureFor(state, cancelMessage, fallbackCode);
            // The connection state is unknown after a partial response. Drop
            // it so the next request reconnects from scratch.
            close();
            *failure = classified;
            return nullptr;
        }
        const ipp_status_t status = api.getStatusCode(response);
        if (ippIsError(status)) {
            Failure classified;
            if (status == IPP_STATUS_ERROR_NOT_FOUND)
                classified = {QStringLiteral("not-found"),
                              QStringLiteral("The printer is no longer available")};
            else if (status == IPP_STATUS_ERROR_FORBIDDEN)
                classified = {QStringLiteral("not-authorized"), lastErrorText()};
            else
                classified = {fallbackCode, lastErrorText()};
            api.deleteRequest(response);
            *failure = classified;
            return nullptr;
        }
        return response;
    }

    bool discover(QDeadlineTimer &deadline, const CancelToken &cancel,
                  const QString &cancelMessage, Discovery *out, Failure *failure)
    {
        const QString key = serverKey();
        const qint64 now = QDateTime::currentMSecsSinceEpoch();
        if (discovery.valid && discovery.serverKey == key
            && now - discovery.at < kDiscoveryTtlMs) {
            *out = discovery;
            return true;
        }

        Discovery fresh;
        ipp_t *response = perform(printersRequest(), "/", deadline, cancel, cancelMessage,
                                  QStringLiteral("unavailable"), failure);
        if (!response) {
            discovery.valid = false;
            return false;
        }
        readPrinterRows(response, &fresh.rows);
        CupsApi &api = cupsApi();
        api.deleteRequest(response);

        // Get-Default shares the same explicit connection and timeout state.
        // A failure here leaves the queue list usable; it only omits the
        // default marker.
        if (!fresh.rows.isEmpty() && http) {
            TimeoutState state{&deadline, &cancel};
            api.setHttpTimeout(http, kIoTickSeconds, timeoutCallback, &state);
            api.lastError();
            const char *name = api.getDefault(http);
            if (name && *name)
                fresh.defaultPrinter = QString::fromUtf8(name);
        }
        for (PrinterRow &row : fresh.rows)
            row.isDefault = row.name == fresh.defaultPrinter;

        fresh.serverKey = key;
        fresh.at = now;
        fresh.valid = true;
        discovery = fresh;
        *out = fresh;
        return true;
    }

    bool fetchPrinterAttributes(const QString &printer, QDeadlineTimer &deadline,
                                const CancelToken &cancel, Attrs *attrs,
                                Collections *collections, Failure *failure)
    {
        ipp_t *response = perform(printerAttributesRequest(printer), "/", deadline, cancel,
                                  QStringLiteral("The capability read was cancelled"),
                                  QStringLiteral("unavailable"), failure);
        if (!response)
            return false;
        readPrinterAttributes(response, attrs, collections);
        cupsApi().deleteRequest(response);
        return true;
    }

    // Cancelling after a submission failure uses a fresh short-lived
    // connection. A job may already have been accepted, so the caller must
    // report an unconfirmed cancellation as uncertain instead of success.
    bool cancelQueuedJob(const QString &printer, int jobId)
    {
        close();
        QDeadlineTimer deadline(kCancelBudgetMs);
        CancelToken none;
        Failure failure;
        http_t *conn = connection(deadline, none, QStringLiteral("The job cancellation failed"),
                                  &failure);
        if (!conn)
            return false;
        TimeoutState state{&deadline, &none};
        CupsApi &api = cupsApi();
        api.setHttpTimeout(conn, kIoTickSeconds, timeoutCallback, &state);
        api.lastError();
        const ipp_status_t status = api.cancelJob(
            conn, printer.toUtf8().constData(), jobId, 0);
        // CUPS can return IPP_OK after its HTTP read timed out, with
        // cupsLastError() still zero. Only an unexpired deadline proves the
        // scheduler answered.
        const bool confirmed = status == IPP_STATUS_OK && !deadline.hasExpired();
        close();
        return confirmed;
    }
};

#else

struct CupsService::Impl {};

#endif

CupsService::CupsService() : _impl(std::make_unique<Impl>()) {}

CupsService::~CupsService() = default;

bool CupsService::compiled()
{
#ifdef HAVE_CUPS_API
    return true;
#else
    return false;
#endif
}

#ifdef HAVE_CUPS_API

Reply CupsService::status(const QJsonObject &request, const CancelToken &cancel)
{
    if (cancel.cancelled())
        return failed(QStringLiteral("cancelled"), QStringLiteral("The printer read was cancelled"));
    CupsApi &api = cupsApi();
    if (!api.ready)
        return availabilityReply();

    QDeadlineTimer deadline(kIoBudgetMs);
    Impl::Discovery discovery;
    Failure failure;
    if (!_impl->discover(deadline, cancel, QStringLiteral("The printer read was cancelled"),
                         &discovery, &failure)) {
        if (failure.code == QLatin1String("cancelled")
            || failure.code == QLatin1String("timeout")) {
            return failed(failure.code, failure.message);
        }
        // An unreachable server is a valid snapshot with no usable queues,
        // not a transport error: the context menu must simply omit printing.
        QJsonObject result = unavailableResult();
        result.insert(QStringLiteral("available"), false);
        result.insert(QStringLiteral("library"), true);
        result.insert(QStringLiteral("server"), false);
        result.insert(QStringLiteral("version"), cupsLibraryVersion());
        result.insert(QStringLiteral("serverName"), QString::fromUtf8(api.server()));
        result.insert(QStringLiteral("error"), failure.message);
        return Reply::ok(result);
    }

    QJsonArray printers;
    QJsonArray unsupported;
    bool printAs = false;
    bool printable = false;
    QStringList defaultFormats;
    bool defaultAccepting = false;
    const Selection selection = resolveSelection(request.value(QStringLiteral("paths")).toArray());
    const qint64 now = QDateTime::currentMSecsSinceEpoch();

    for (const PrinterRow &row : discovery.rows) {
        if (cancel.cancelled())
            return failed(QStringLiteral("cancelled"),
                          QStringLiteral("The printer read was cancelled"));
        Impl::CachedPrinter &cached = _impl->printers[row.name];
        const QString signature = row.rawState + QLatin1Char('|')
            + row.reasons.join(QLatin1Char(',')) + QLatin1Char('|')
            + (row.accepting ? QStringLiteral("1") : QStringLiteral("0"))
            + QLatin1Char('|') + row.model;
        if (cached.signature != signature) {
            cached.signature = signature;
            // The queue changed, so capability attributes and formats fetched
            // under the previous state must not seed the next dialog. If the
            // new Get-Printers row omits formats, the fallback below refetches
            // them instead of reusing stale ones.
            cached.hasAttributes = false;
            cached.formats.clear();
        }
        if (!row.formats.isEmpty())
            cached.formats = row.formats;
        cached.checkedAt = now;
        QStringList formats = cached.formats;
        // Some CUPS versions omit document-format-supported from a
        // Get-Printers response even when it is requested. Fetch it once for
        // that queue instead of hiding every print entry.
        if (formats.isEmpty() && deadline.remainingTime() > 0) {
            Attrs attrs;
            Collections collections;
            Failure attributeFailure;
            if (_impl->fetchPrinterAttributes(row.name, deadline, cancel, &attrs, &collections,
                                              &attributeFailure)) {
                formats = dedupe(words(attrs, QStringLiteral("document-format-supported")));
                cached.formats = formats;
                cached.attrs = attrs;
                cached.collections = collections;
                cached.attrsAt = now;
                cached.hasAttributes = true;
            } else if (attributeFailure.code == QLatin1String("timeout")
                       || attributeFailure.code == QLatin1String("cancelled")) {
                return failed(attributeFailure.code, attributeFailure.message);
            }
        }
        if (row.name == discovery.defaultPrinter) {
            defaultFormats = formats;
            defaultAccepting = row.accepting;
        }
        if (row.accepting && selection.usable && allSupported(formats, selection.mimes))
            printAs = true;
        printers.append(QJsonObject{
            {QStringLiteral("name"), row.name},
            {QStringLiteral("displayName"), row.info.isEmpty()
                 ? (row.model.isEmpty() ? row.name : row.model) : row.info},
            {QStringLiteral("info"), row.info},
            {QStringLiteral("location"), row.location},
            {QStringLiteral("model"), row.model},
            {QStringLiteral("state"), stateLabel(row.rawState)},
            {QStringLiteral("reasons"), QJsonArray::fromStringList(row.reasons)},
            {QStringLiteral("accepting"), row.accepting},
            {QStringLiteral("default"), row.name == discovery.defaultPrinter},
            {QStringLiteral("formats"), QJsonArray::fromStringList(formats)},
        });
    }
    if (selection.usable && !discovery.defaultPrinter.isEmpty())
        printable = defaultAccepting && allSupported(defaultFormats, selection.mimes);
    for (const QString &path : selection.invalid)
        unsupported.append(path);
    if (selection.usable && !printable) {
        for (const QString &path : selection.paths)
            unsupported.append(path);
    }

    QJsonObject result{
        {QStringLiteral("available"), true},
        {QStringLiteral("compiled"), true},
        {QStringLiteral("library"), true},
        {QStringLiteral("server"), true},
        {QStringLiteral("version"), cupsLibraryVersion()},
        {QStringLiteral("serverName"), QString::fromUtf8(api.server())},
        {QStringLiteral("defaultPrinter"), discovery.defaultPrinter},
        {QStringLiteral("printers"), printers},
        {QStringLiteral("mimeTypes"), QJsonArray::fromStringList(selection.mimes)},
        {QStringLiteral("printable"), selection.usable && printable},
        {QStringLiteral("printAs"), selection.usable && printAs},
        {QStringLiteral("unsupported"), unsupported},
        {QStringLiteral("unsupportedForDefault"),
         selection.usable && !printable
             ? QJsonArray::fromStringList(selection.paths) : QJsonArray()},
        {QStringLiteral("error"), QString()},
    };
    return Reply::ok(result);
}

Reply CupsService::capabilities(const QJsonObject &request, const CancelToken &cancel)
{
    if (cancel.cancelled())
        return failed(QStringLiteral("cancelled"),
                      QStringLiteral("The capability read was cancelled"));
    CupsApi &api = cupsApi();
    if (!api.ready)
        return availabilityReply();

    QString printer = request.value(QStringLiteral("printer")).toString();
    QDeadlineTimer deadline(kIoBudgetMs);
    if (printer.isEmpty()) {
        Impl::Discovery discovery;
        Failure failure;
        if (!_impl->discover(deadline, cancel,
                             QStringLiteral("The capability read was cancelled"),
                             &discovery, &failure)) {
            return failed(failure.code, failure.message);
        }
        printer = discovery.defaultPrinter;
    }
    if (printer.isEmpty())
        return failed(QStringLiteral("not-found"),
                      QStringLiteral("No default printer is configured"));

    Attrs attrs;
    Collections collections;
    Impl::CachedPrinter &cached = _impl->printers[printer];
    const qint64 now = QDateTime::currentMSecsSinceEpoch();
    if (!cached.hasAttributes || now - cached.attrsAt > kAttributesTtlMs) {
        Failure failure;
        if (!_impl->fetchPrinterAttributes(printer, deadline, cancel, &attrs, &collections,
                                           &failure)) {
            return failed(failure.code, failure.message);
        }
        cached.attrs = attrs;
        cached.collections = collections;
        cached.attrsAt = now;
        cached.hasAttributes = true;
    } else {
        // Consecutive dialog opens reuse the last Get-Printer-Attributes
        // response; the queue's capability set is stable for the cache window.
        attrs = cached.attrs;
        collections = cached.collections;
    }
    if (cancel.cancelled())
        return failed(QStringLiteral("cancelled"),
                      QStringLiteral("The capability read was cancelled"));

    const QStringList formats = dedupe(words(attrs, QStringLiteral("document-format-supported")));
    cached.formats = formats;
    cached.checkedAt = QDateTime::currentMSecsSinceEpoch();

    // The attributes the queue says it accepts are the gate for options that
    // have no `*-supported` list of their own.
    const QStringList jobAttributes = words(
        attrs, QStringLiteral("job-creation-attributes-supported"));
    const bool pdfPipeline = formats.contains(QStringLiteral("application/pdf"))
        || formats.contains(QStringLiteral("application/postscript"));

    QJsonObject options;
    QJsonObject values;

    const int copiesDefault = qMax(1, intValue(attrs, QStringLiteral("copies-default"), 1));
    const Values copiesSupported = attrs.value(QStringLiteral("copies-supported"));
    int copiesMin = 1;
    int copiesMax = 999;
    if (copiesSupported.upper > 0) {
        copiesMin = qMax(1, copiesSupported.lower);
        copiesMax = qMax(copiesMin, copiesSupported.upper);
    } else if (!copiesSupported.numbers.isEmpty()) {
        copiesMax = qMax(1, *std::max_element(copiesSupported.numbers.begin(),
                                              copiesSupported.numbers.end()));
    }
    options.insert(QStringLiteral("copies"),
                   numericOption(copiesMin, copiesMax, qBound(copiesMin, copiesDefault, copiesMax)));
    values.insert(QStringLiteral("copies"), qBound(copiesMin, copiesDefault, copiesMax));

    const QStringList mediaIds = dedupe(words(attrs, QStringLiteral("media-supported")));
    if (!mediaIds.isEmpty()) {
        QStringList labels;
        labels.reserve(mediaIds.size());
        for (const QString &id : mediaIds)
            labels << mediaLabel(id);
        options.insert(QStringLiteral("media"),
                       choiceOption(mediaIds, labels,
                                    firstWord(attrs, QStringLiteral("media-default"))));
        values.insert(QStringLiteral("media"), optionString(
            options.value(QStringLiteral("media")).toObject()
                .value(QStringLiteral("default"))));
    }

    const QStringList typeIds = dedupe(words(attrs, QStringLiteral("media-type-supported")));
    if (!typeIds.isEmpty()) {
        QStringList labels;
        for (const QString &id : typeIds)
            labels << humanize(id);
        options.insert(QStringLiteral("mediaType"),
                       choiceOption(typeIds, labels,
                                    firstWord(attrs, QStringLiteral("media-type-default"))));
        values.insert(QStringLiteral("mediaType"), optionString(
            options.value(QStringLiteral("mediaType")).toObject()
                .value(QStringLiteral("default"))));
    }

    const QStringList sourceIds = dedupe(words(attrs, QStringLiteral("media-source-supported")));
    if (!sourceIds.isEmpty()) {
        QStringList labels;
        for (const QString &id : sourceIds)
            labels << sourceLabel(id);
        options.insert(QStringLiteral("source"),
                       choiceOption(sourceIds, labels,
                                    firstWord(attrs, QStringLiteral("media-source-default"))));
        values.insert(QStringLiteral("source"), optionString(
            options.value(QStringLiteral("source")).toObject()
                .value(QStringLiteral("default"))));
    }

    const QStringList sidesIds = dedupe(words(attrs, QStringLiteral("sides-supported")));
    if (!sidesIds.isEmpty()) {
        QStringList labels;
        for (const QString &id : sidesIds)
            labels << sidesLabel(id);
        options.insert(QStringLiteral("sides"),
                       choiceOption(sidesIds, labels,
                                    firstWord(attrs, QStringLiteral("sides-default"))));
        values.insert(QStringLiteral("sides"), optionString(
            options.value(QStringLiteral("sides")).toObject()
                .value(QStringLiteral("default"))));
    }

    // CUPS exposes color control only when the queue advertises the IPP
    // attribute. A PPD-only ColorModel option has no equivalent document
    // contract here, so it is deliberately not guessed.
    const QStringList colorIds = dedupe(words(attrs, QStringLiteral("print-color-mode-supported")));
    if (!colorIds.isEmpty()) {
        QStringList labels;
        for (const QString &id : colorIds)
            labels << colorLabel(id);
        options.insert(QStringLiteral("color"),
                       choiceOption(colorIds, labels,
                                    firstWord(attrs, QStringLiteral("print-color-mode-default"))));
        values.insert(QStringLiteral("color"), optionString(
            options.value(QStringLiteral("color")).toObject()
                .value(QStringLiteral("default"))));
    }

    const QStringList qualityIds = dedupe(words(attrs, QStringLiteral("print-quality-supported")));
    if (!qualityIds.isEmpty()) {
        QStringList labels;
        for (const QString &id : qualityIds)
            labels << qualityLabel(id);
        options.insert(QStringLiteral("quality"),
                       choiceOption(qualityIds, labels,
                                    firstWord(attrs, QStringLiteral("print-quality-default"))));
        values.insert(QStringLiteral("quality"), optionString(
            options.value(QStringLiteral("quality")).toObject()
                .value(QStringLiteral("default"))));
    }

    const QStringList resolutions = dedupe(words(attrs, QStringLiteral("printer-resolution-supported")));
    if (!resolutions.isEmpty()) {
        QStringList labels;
        for (const QString &id : resolutions)
            labels << resolutionLabel(id);
        options.insert(QStringLiteral("resolution"),
                       choiceOption(resolutions, labels,
                                    firstWord(attrs, QStringLiteral("printer-resolution-default"))));
        values.insert(QStringLiteral("resolution"), optionString(
            options.value(QStringLiteral("resolution")).toObject()
                .value(QStringLiteral("default"))));
    }

    const Values orientationSupported = attrs.value(
        QStringLiteral("orientation-requested-supported"));
    QStringList orientationIds = dedupe(orientationSupported.words);
    if (orientationIds.isEmpty()
        && jobAttributes.contains(QStringLiteral("orientation-requested"))) {
        // IPP defines portrait and landscape for every printer; the reverse
        // variants are optional and are only offered when the queue lists
        // them explicitly.
        orientationIds << QStringLiteral("3") << QStringLiteral("4");
    }
    if (!orientationIds.isEmpty()) {
        QStringList labels;
        for (const QString &id : orientationIds)
            labels << orientationLabel(id);
        options.insert(QStringLiteral("orientation"),
                       choiceOption(orientationIds, labels,
                                    firstWord(attrs, QStringLiteral("orientation-requested-default"))));
        values.insert(QStringLiteral("orientation"), optionString(
            options.value(QStringLiteral("orientation")).toObject()
                .value(QStringLiteral("default"))));
    }

    const Values numberUp = attrs.value(QStringLiteral("number-up-supported"));
    QStringList pagesPerSheet;
    if (!numberUp.numbers.isEmpty()) {
        for (int value : numberUp.numbers) {
            if (value > 0)
                pagesPerSheet << QString::number(value);
        }
    } else if (numberUp.upper > 0) {
        static const int candidates[] = {1, 2, 4, 6, 9, 12, 16};
        for (const int value : candidates) {
            if (value >= numberUp.lower && value <= numberUp.upper)
                pagesPerSheet << QString::number(value);
        }
    }
    if (!pagesPerSheet.isEmpty() && pagesPerSheet.size() > 1) {
        QStringList labels;
        for (const QString &id : pagesPerSheet)
            labels << (id == QLatin1String("1") ? QStringLiteral("1 page")
                                                : QStringLiteral("%1 pages").arg(id));
        const QString fallback = firstWord(attrs, QStringLiteral("number-up-default"));
        options.insert(QStringLiteral("pagesPerSheet"),
                       choiceOption(pagesPerSheet, labels,
                                    fallback.isEmpty() ? QStringLiteral("1") : fallback));
        values.insert(QStringLiteral("pagesPerSheet"), optionString(
            options.value(QStringLiteral("pagesPerSheet")).toObject()
                .value(QStringLiteral("default"))));
    }

    const QStringList handling = dedupe(
        words(attrs, QStringLiteral("multiple-document-handling-supported")));
    const bool collateSupported = jobAttributes.contains(
        QStringLiteral("multiple-document-handling"))
        || (handling.contains(QStringLiteral("separate-documents-collated-copies"))
            && handling.contains(QStringLiteral("separate-documents-uncollated-copies")));
    if (collateSupported) {
        const QString handlingDefault = firstWord(
            attrs, QStringLiteral("multiple-document-handling-default"));
        const bool collate = handlingDefault != QLatin1String(
            "separate-documents-uncollated-copies");
        options.insert(QStringLiteral("collate"),
                       QJsonObject{{QStringLiteral("default"), collate}});
        values.insert(QStringLiteral("collate"), collate);
    }

    if (jobAttributes.contains(QStringLiteral("page-ranges"))
        || boolValue(attrs, QStringLiteral("page-ranges-supported"), false)) {
        options.insert(QStringLiteral("pageRanges"),
                       QJsonObject{{QStringLiteral("default"), QString()}});
        values.insert(QStringLiteral("pageRanges"), QString());
    }

    // IPP print-scaling is the standard form of fit-to-page. It is offered
    // only when the queue lists it as a settable job attribute.
    if (pdfPipeline && jobAttributes.contains(QStringLiteral("print-scaling"))) {
        const QStringList scalingIds{QStringLiteral("auto"), QStringLiteral("auto-fit"),
                                     QStringLiteral("fit"), QStringLiteral("fill"),
                                     QStringLiteral("none")};
        const QStringList scalingLabels{QStringLiteral("Automatic"),
                                        QStringLiteral("Fit to page (borders kept)"),
                                        QStringLiteral("Fit to page"),
                                        QStringLiteral("Fill page"),
                                        QStringLiteral("Actual size")};
        options.insert(QStringLiteral("printScaling"),
                       choiceOption(scalingIds, scalingLabels, QStringLiteral("auto")));
        values.insert(QStringLiteral("printScaling"), QStringLiteral("auto"));
    }

    const Values finishingSupported = attrs.value(QStringLiteral("finishings-supported"));
    QStringList finishings;
    for (int value : finishingSupported.numbers) {
        if (value != 3)
            finishings << QString::number(value);
    }
    if (!finishings.isEmpty()) {
        QStringList labels;
        for (const QString &id : finishings)
            labels << finishingLabel(id);
        const QString fallback = QString::number(
            intValue(attrs, QStringLiteral("finishings-default"), 3));
        options.insert(QStringLiteral("finishings"),
                       choiceOption(finishings, labels, fallback));
        values.insert(QStringLiteral("finishings"), optionString(
            options.value(QStringLiteral("finishings")).toObject()
                .value(QStringLiteral("default"))));
    }

    // media-col-database pairs a media size with the sources and types the
    // queue accepts for it. CUPS usually omits media-key, so the media keyword
    // is matched by its dimension suffix, converted to hundredths of a
    // millimetre (the unit of media-size). Entries with a range dimension are
    // custom bounds and never identify a concrete media.
    QJsonObject sourcesByMedia;
    QJsonObject typesByMedia;
    const auto dimensionsOfMedia = [](const QString &id) {
        const QJsonObject size = mediaSizeMm(id);
        if (size.isEmpty())
            return QString();
        return QStringLiteral("%1x%2")
            .arg(qRound(size.value(QStringLiteral("width")).toDouble() * 100.0))
            .arg(qRound(size.value(QStringLiteral("height")).toDouble() * 100.0));
    };
    QHash<QString, QString> mediaByDimensions;
    for (const QString &id : mediaIds) {
        const QString key = dimensionsOfMedia(id);
        if (!key.isEmpty())
            mediaByDimensions.insert(key, id);
    }
    const QVector<QJsonObject> mediaDatabase = collections.value(
        QStringLiteral("media-col-database"));
    for (const QJsonObject &entry : mediaDatabase) {
        QString key = singleOrFirst(entry.value(QStringLiteral("media-key")));
        if (key.isEmpty()) {
            const QJsonObject size = entry.value(QStringLiteral("media-size")).toObject();
            const QJsonValue x = size.value(QStringLiteral("x-dimension"));
            const QJsonValue y = size.value(QStringLiteral("y-dimension"));
            if (x.isDouble() && y.isDouble()) {
                const QString dimensions = QStringLiteral("%1x%2")
                    .arg(x.toInt()).arg(y.toInt());
                key = mediaByDimensions.value(dimensions);
            }
        }
        if (key.isEmpty())
            continue;
        const QString source = singleOrFirst(entry.value(QStringLiteral("media-source")));
        const QString type = singleOrFirst(entry.value(QStringLiteral("media-type")));
        if (!source.isEmpty()) {
            QJsonArray list = sourcesByMedia.value(key).toArray();
            if (!list.contains(source))
                list.append(source);
            sourcesByMedia.insert(key, list);
        }
        if (!type.isEmpty()) {
            QJsonArray list = typesByMedia.value(key).toArray();
            if (!list.contains(type))
                list.append(type);
            typesByMedia.insert(key, list);
        }
    }

    // Some queues expose their source list only through media-col-database.
    // The source control is still real, so derive it from the same entries
    // instead of hiding it. The default media's own source leads the list.
    if (!options.contains(QStringLiteral("source"))) {
        QStringList sourceIds;
        for (auto it = sourcesByMedia.constBegin(); it != sourcesByMedia.constEnd(); ++it) {
            for (const QJsonValue &entry : it.value().toArray()) {
                const QString id = entry.toString();
                if (!id.isEmpty() && !sourceIds.contains(id))
                    sourceIds << id;
            }
        }
        if (!sourceIds.isEmpty()) {
            QString fallback;
            const QVector<QJsonObject> defaultCols = collections.value(
                QStringLiteral("media-col-default"));
            if (!defaultCols.isEmpty())
                fallback = singleOrFirst(defaultCols.first().value(QStringLiteral("media-source")));
            if (fallback.isEmpty()) {
                const QJsonArray forMedia = sourcesByMedia.value(
                    firstWord(attrs, QStringLiteral("media-default"))).toArray();
                if (!forMedia.isEmpty())
                    fallback = forMedia.first().toString();
            }
            if (!fallback.isEmpty() && sourceIds.removeOne(fallback))
                sourceIds.prepend(fallback);
            QStringList labels;
            for (const QString &id : sourceIds)
                labels << sourceLabel(id);
            options.insert(QStringLiteral("source"),
                           choiceOption(sourceIds, labels, fallback));
            values.insert(QStringLiteral("source"), optionString(
                options.value(QStringLiteral("source")).toObject()
                    .value(QStringLiteral("default"))));
        }
    }

    QJsonObject constraints{
        {QStringLiteral("sourcesByMedia"), sourcesByMedia},
        {QStringLiteral("typesByMedia"), typesByMedia},
    };

    // Stored values are application preferences, never printer defaults. Each
    // one is checked against the current capability list and silently falls
    // back to the printer default when it no longer applies.
    const QJsonObject stored = request.value(QStringLiteral("stored")).toObject();
    const auto applyStoredString = [&](const QString &key) {
        const         QJsonObject option = options.value(key).toObject();
        if (!option.contains(QStringLiteral("values")))
            return;
        const QString candidate = stored.value(key).toString();
        if (candidate.isEmpty())
            return;
        const QJsonArray supported = option.value(QStringLiteral("values")).toArray();
        for (const QJsonValue &entry : supported) {
            if (entry.toObject().value(QStringLiteral("id")).toString() == candidate) {
                values.insert(key, candidate);
                return;
            }
        }
    };
    applyStoredString(QStringLiteral("media"));
    applyStoredString(QStringLiteral("mediaType"));
    applyStoredString(QStringLiteral("source"));
    applyStoredString(QStringLiteral("sides"));
    applyStoredString(QStringLiteral("color"));
    applyStoredString(QStringLiteral("quality"));
    applyStoredString(QStringLiteral("resolution"));
    applyStoredString(QStringLiteral("orientation"));
    applyStoredString(QStringLiteral("pagesPerSheet"));
    applyStoredString(QStringLiteral("printScaling"));
    applyStoredString(QStringLiteral("finishings"));

    if (options.contains(QStringLiteral("copies"))) {
        const QJsonObject option = options.value(QStringLiteral("copies")).toObject();
        const int minimum = option.value(QStringLiteral("min")).toInt(1);
        const int maximum = option.value(QStringLiteral("max")).toInt(999);
        const int fallback = option.value(QStringLiteral("default")).toInt(1);
        const int candidate = stored.value(QStringLiteral("copies")).toInt(fallback);
        values.insert(QStringLiteral("copies"),
                      qBound(minimum, candidate > 0 ? candidate : fallback, maximum));
    }
    if (options.contains(QStringLiteral("collate"))) {
        const bool fallback = options.value(QStringLiteral("collate")).toObject()
            .value(QStringLiteral("default")).toBool(false);
        values.insert(QStringLiteral("collate"),
                      stored.contains(QStringLiteral("collate"))
                          ? stored.value(QStringLiteral("collate")).toBool(fallback) : fallback);
    }

    const Selection selection = resolveSelection(request.value(QStringLiteral("paths")).toArray());
    QJsonArray unsupported;
    for (const QString &path : selection.invalid)
        unsupported.append(path);
    bool printable = selection.usable;
    if (selection.usable) {
        for (const QString &mime : selection.mimes) {
            if (!formatSupported(formats, mime)) {
                printable = false;
                for (const QString &path : selection.paths) {
                    if (!unsupported.contains(path))
                        unsupported.append(path);
                }
                break;
            }
        }
    }

    // Dimensions in millimetres for every concrete media keyword. The print
    // dialog uses the selected paper's ratio for its schematic preview; the
    // backend keeps parsing the IPP suffix so QML never has to.
    QJsonObject mediaSizes;
    for (const QString &id : mediaIds) {
        const QJsonObject size = mediaSizeMm(id);
        if (!size.isEmpty())
            mediaSizes.insert(id, size);
    }

    QJsonObject result{
        {QStringLiteral("available"), true},
        {QStringLiteral("server"), true},
        {QStringLiteral("printer"), printer},
        {QStringLiteral("displayName"), firstWord(attrs, QStringLiteral("printer-info")).isEmpty()
             ? printer : firstWord(attrs, QStringLiteral("printer-info"))},
        {QStringLiteral("model"), firstWord(attrs, QStringLiteral("printer-make-and-model"))},
        {QStringLiteral("location"), firstWord(attrs, QStringLiteral("printer-location"))},
        {QStringLiteral("state"), stateLabel(firstWord(attrs, QStringLiteral("printer-state")))},
        {QStringLiteral("reasons"), QJsonArray::fromStringList(
             words(attrs, QStringLiteral("printer-state-reasons")))},
        {QStringLiteral("accepting"),
         boolValue(attrs, QStringLiteral("printer-is-accepting-jobs"), false)},
        {QStringLiteral("formats"), QJsonArray::fromStringList(formats)},
        {QStringLiteral("mimeTypes"), QJsonArray::fromStringList(selection.mimes)},
        {QStringLiteral("options"), options},
        {QStringLiteral("values"), values},
        {QStringLiteral("mediaSizes"), mediaSizes},
        {QStringLiteral("constraints"), constraints},
        {QStringLiteral("printable"), printable},
        {QStringLiteral("unsupported"), unsupported},
    };
    return Reply::ok(result);
}

Reply CupsService::submit(const QJsonObject &request, const CancelToken &cancel)
{
    if (cancel.cancelled())
        return failed(QStringLiteral("cancelled"), QStringLiteral("The print job was cancelled"));
    CupsApi &api = cupsApi();
    if (!api.ready)
        return failed(QStringLiteral("unavailable"), unavailableMessage());
    const QString printer = request.value(QStringLiteral("printer")).toString();
    if (printer.isEmpty())
        return failed(QStringLiteral("not-found"),
                      QStringLiteral("No default printer is configured"));
    const Selection selection = resolveSelection(request.value(QStringLiteral("paths")).toArray());
    if (selection.paths.isEmpty())
        return failed(QStringLiteral("invalid-argument"),
                      QStringLiteral("No documents were selected"));
    if (!selection.invalid.isEmpty())
        return failed(QStringLiteral("unsupported"),
                      QStringLiteral("These items are not printable documents: %1")
                          .arg(selection.invalid.join(QStringLiteral(", "))));

    QDeadlineTimer deadline(kSubmitBudgetMs);
    Impl::CachedPrinter &cached = _impl->printers[printer];
    const qint64 now = QDateTime::currentMSecsSinceEpoch();
    QStringList formats;
    if (!cached.formats.isEmpty() && now - cached.checkedAt <= kAttributesTtlMs) {
        formats = cached.formats;
    } else {
        Attrs attrs;
        Collections collections;
        Failure failure;
        if (!_impl->fetchPrinterAttributes(printer, deadline, cancel, &attrs, &collections,
                                           &failure)) {
            return failed(failure.code, failure.message);
        }
        formats = dedupe(words(attrs, QStringLiteral("document-format-supported")));
        cached.formats = formats;
        cached.checkedAt = now;
    }
    if (formats.isEmpty())
        return failed(QStringLiteral("unsupported"),
                      QStringLiteral("The printer did not report any supported document formats"));
    for (const QString &mime : selection.mimes) {
        if (!formatSupported(formats, mime))
            return failed(QStringLiteral("unsupported"),
                          QStringLiteral("The printer cannot accept %1 documents").arg(mime));
    }
    if (cancel.cancelled())
        return failed(QStringLiteral("cancelled"), QStringLiteral("The print job was cancelled"));

    // The request carries only options the caller explicitly chose. The
    // regular Print action therefore submits with the queue's own defaults,
    // while Print as... sends the values shown in its dialog.
    const QJsonObject options = request.value(QStringLiteral("options")).toObject();
    // Dialog choices are JSON strings, while the regular Print action sends
    // nothing at all. Read both encodings without turning "4" into a zero.
    const auto integerOption = [&options](const QString &key) {
        const QJsonValue value = options.value(key);
        if (value.isDouble())
            return value.toInt();
        bool ok = false;
        const int number = value.toString().toInt(&ok);
        return ok ? number : 0;
    };
    QStringList optionArgs;
    const auto addOption = [&](const QString &name, const QString &value) {
        if (!value.isEmpty())
            optionArgs << name << value;
    };
    addOption(QStringLiteral("media"), options.value(QStringLiteral("media")).toString());
    addOption(QStringLiteral("media-type"), options.value(QStringLiteral("mediaType")).toString());
    addOption(QStringLiteral("media-source"), options.value(QStringLiteral("source")).toString());
    addOption(QStringLiteral("sides"), options.value(QStringLiteral("sides")).toString());
    addOption(QStringLiteral("print-color-mode"), options.value(QStringLiteral("color")).toString());
    addOption(QStringLiteral("printer-resolution"),
              options.value(QStringLiteral("resolution")).toString());
    addOption(QStringLiteral("page-ranges"), options.value(QStringLiteral("pageRanges")).toString());

    const int copies = integerOption(QStringLiteral("copies"));
    if (copies > 0)
        addOption(QStringLiteral("copies"), QString::number(copies));
    const int orientation = integerOption(QStringLiteral("orientation"));
    if (orientation > 0)
        addOption(QStringLiteral("orientation-requested"), QString::number(orientation));
    const int quality = integerOption(QStringLiteral("quality"));
    if (quality > 0)
        addOption(QStringLiteral("print-quality"), QString::number(quality));
    const int numberUp = integerOption(QStringLiteral("pagesPerSheet"));
    if (numberUp > 0)
        addOption(QStringLiteral("number-up"), QString::number(numberUp));
    addOption(QStringLiteral("print-scaling"),
              options.value(QStringLiteral("printScaling")).toString());
    const int finishing = integerOption(QStringLiteral("finishings"));
    if (finishing > 0)
        addOption(QStringLiteral("finishings"), QString::number(finishing));
    if (options.contains(QStringLiteral("collate"))) {
        addOption(QStringLiteral("multiple-document-handling"),
                  options.value(QStringLiteral("collate")).toBool(true)
                      ? QStringLiteral("separate-documents-collated-copies")
                      : QStringLiteral("separate-documents-uncollated-copies"));
    }
    const QString pageRanges = options.value(QStringLiteral("pageRanges")).toString().trimmed();
    if (!pageRanges.isEmpty()) {
        static const QRegularExpression ranges(
            QStringLiteral("^\\s*\\d+(\\s*-\\s*\\d+)?(\\s*,\\s*\\d+(\\s*-\\s*\\d+)?)*\\s*$"));
        bool valid = ranges.match(pageRanges).hasMatch();
        for (const QString &part : pageRanges.split(QLatin1Char(','))) {
            const QStringList bounds = part.trimmed().split(QLatin1Char('-'));
            if (bounds.isEmpty() || bounds.size() > 2) {
                valid = false;
                break;
            }
            bool firstOk = false;
            const int first = bounds.first().toInt(&firstOk);
            if (!firstOk || first < 1) {
                valid = false;
                break;
            }
            if (bounds.size() == 2) {
                bool lastOk = false;
                const int last = bounds.at(1).trimmed().toInt(&lastOk);
                if (!lastOk || last < first) {
                    valid = false;
                    break;
                }
            }
        }
        if (!valid) {
            return failed(QStringLiteral("invalid-argument"),
                          QStringLiteral("The page range is not valid"));
        }
    }

    Failure transportFailure;
    http_t *conn = _impl->connection(deadline, cancel,
                                     QStringLiteral("The print job was cancelled"),
                                     &transportFailure);
    if (!conn)
        return failed(transportFailure.code, transportFailure.message);
    TimeoutState state{&deadline, &cancel};
    api.setHttpTimeout(conn, kIoTickSeconds, timeoutCallback, &state);

    cups_option_t *cupsOptions = nullptr;
    int optionCount = 0;
    for (int i = 0; i + 1 < optionArgs.size(); i += 2) {
        optionCount = api.addOption(optionArgs.at(i).toUtf8().constData(),
                                    optionArgs.at(i + 1).toUtf8().constData(),
                                    optionCount, &cupsOptions);
    }

    QString title = request.value(QStringLiteral("title")).toString().trimmed();
    if (title.isEmpty())
        title = displayNameText(nameRawPath(selection.rawPaths.first()));
    if (selection.paths.size() > 1)
        title = QStringLiteral("%1 (+%2)").arg(title).arg(selection.paths.size() - 1);
    title = title.left(80);

    api.lastError();
    const QByteArray printerName = printer.toUtf8();
    const int jobId = api.createJob(conn, printerName.constData(), title.toUtf8().constData(),
                                     optionCount, cupsOptions);
    if (cupsOptions)
        api.freeOptions(optionCount, cupsOptions);
    if (jobId == 0) {
        _impl->close();
        // Create-Job may have reached the scheduler even though no response
        // came back. Nothing here can prove the job does not exist, so a
        // timeout is reported as uncertain and never as a cancellation.
        if (cancel.cancelled() || deadline.hasExpired()) {
            return failed(QStringLiteral("print-failed"),
                          QStringLiteral("The printer did not confirm the job; "
                                         "it may still have been accepted"));
        }
        TimeoutState failureState{&deadline, &cancel};
        const Failure classified = _impl->failureFor(
            failureState, QStringLiteral("The print job was cancelled"),
            QStringLiteral("print-failed"));
        return failed(classified.code, classified.message);
    }

    // A cancellation or deadline after Create-Job is only reported as a
    // confirmed cancellation when Cancel-Job itself succeeds. Otherwise the
    // job may already be queued, so the reply says so and is never retried.
    const auto abortQueued = [&] {
        return _impl->cancelQueuedJob(printer, jobId);
    };
    const auto interrupted = [&](const QString &detail) {
        const bool confirmed = abortQueued();
        return failed(QStringLiteral("print-failed"),
                      confirmed ? detail
                                : detail + QStringLiteral("; the job may still print"));
    };
    const auto cancelled = [&] {
        const bool confirmed = abortQueued();
        return failed(confirmed ? QStringLiteral("cancelled")
                                : QStringLiteral("print-failed"),
                      confirmed ? QStringLiteral("The print job was cancelled")
                                : QStringLiteral("The print job was interrupted; "
                                                 "it may still print"));
    };
    for (int index = 0; index < selection.paths.size(); ++index) {
        if (cancel.cancelled())
            return cancelled();
        if (deadline.hasExpired())
            return interrupted(QStringLiteral("The printer did not answer in time"));
        const QByteArray &raw = selection.rawPaths.at(index);
        const int fd = ::open(raw.constData(), O_RDONLY | O_CLOEXEC);
        QFile file;
        if (fd < 0 || !file.open(fd, QIODevice::ReadOnly, QFileDevice::AutoCloseHandle)) {
            if (fd >= 0)
                ::close(fd);
            return interrupted(QStringLiteral("Could not read %1")
                                   .arg(displayNameText(nameRawPath(raw))));
        }
        const QByteArray document = nameRawPath(raw);
        const QByteArray format = selection.mimes.at(index).toUtf8();
        const bool last = index == selection.paths.size() - 1;
        const http_status_t started = api.startDocument(
            conn, printerName.constData(), jobId, document.constData(), format.constData(),
            last ? 1 : 0);
        if (started != HTTP_STATUS_CONTINUE && started != HTTP_STATUS_OK
            && started != HTTP_STATUS_CREATED) {
            if (cancel.cancelled())
                return cancelled();
            if (deadline.hasExpired())
                return interrupted(QStringLiteral("The printer did not answer in time"));
            return interrupted(lastError());
        }
        QByteArray buffer(64 * 1024, Qt::Uninitialized);
        while (!file.atEnd()) {
            if (cancel.cancelled())
                return cancelled();
            if (deadline.hasExpired())
                return interrupted(QStringLiteral("The printer did not answer in time"));
            const qint64 read = file.read(buffer.data(), buffer.size());
            if (read < 0) {
                return interrupted(QStringLiteral("Could not read %1")
                                       .arg(displayNameText(nameRawPath(raw))));
            }
            if (read == 0)
                break;
            if (api.writeRequestData(conn, buffer.constData(), size_t(read)) < 0) {
                if (cancel.cancelled())
                    return cancelled();
                if (deadline.hasExpired())
                    return interrupted(QStringLiteral("The printer did not answer in time"));
                return interrupted(lastError());
            }
        }
        const ipp_status_t finished = api.finishDocument(conn, printerName.constData());
        const bool expired = deadline.hasExpired();
        // CUPS 2.4 returns IPP_OK from cupsFinishDocument when its HTTP read
        // times out, and cupsLastError() is zero as well. The expired
        // monotonic deadline is the only reliable signal; never report that
        // as an accepted document.
        if (ippIsError(finished) || expired) {
            if (cancel.cancelled())
                return cancelled();
            if (expired)
                return interrupted(QStringLiteral("The printer did not answer in time"));
            return interrupted(lastError());
        }
    }

    return Reply::ok(QJsonObject{
        {QStringLiteral("jobId"), jobId},
        {QStringLiteral("printer"), printer},
        {QStringLiteral("documents"), selection.paths.size()},
        {QStringLiteral("state"), QStringLiteral("pending")},
        {QStringLiteral("title"), title},
    });
}

Reply CupsService::jobs(const QJsonObject &request, const CancelToken &cancel)
{
    if (cancel.cancelled())
        return failed(QStringLiteral("cancelled"), QStringLiteral("The job read was cancelled"));
    CupsApi &api = cupsApi();
    if (!api.ready)
        return availabilityReply();
    const QString printer = request.value(QStringLiteral("printer")).toString();

    ipp_t *jobRequest = api.newRequest(IPP_OP_GET_JOBS);
    if (!jobRequest)
        return failed(QStringLiteral("unavailable"), QStringLiteral("Could not create a CUPS request"));
    const QByteArray uri = printerUri(printer).toUtf8();
    const QByteArray user = requestingUser().toUtf8();
    api.addString(jobRequest, IPP_TAG_OPERATION, IPP_TAG_URI, "printer-uri", nullptr, uri.constData());
    api.addString(jobRequest, IPP_TAG_OPERATION, IPP_TAG_NAME, "requesting-user-name", nullptr,
                  user.constData());
    api.addString(jobRequest, IPP_TAG_OPERATION, IPP_TAG_KEYWORD, "which-jobs", nullptr, "all");
    static const char *const requested[] = {
        "job-id", "job-state", "job-state-reasons", "job-name", "job-printer-uri",
        "job-originating-user-name", "job-media-sheets-completed",
        "job-impressions-completed", "job-k-octets", "time-at-creation",
        "time-at-completed", "job-printer-state-message",
    };
    api.addStrings(jobRequest, IPP_TAG_OPERATION, IPP_TAG_KEYWORD, "requested-attributes",
                   int(std::size(requested)), nullptr, requested);
    QDeadlineTimer deadline(kIoBudgetMs);
    Failure failure;
    ipp_t *response = _impl->perform(jobRequest, "/", deadline, cancel,
                                     QStringLiteral("The job read was cancelled"),
                                     QStringLiteral("unavailable"), &failure);
    if (!response)
        return failed(failure.code, failure.message);

    struct JobRow {
        int id = 0;
        int state = 0;
        QString name;
        QString user;
        QString printer;
        QString message;
        QStringList reasons;
        int sheets = -1;
        int impressions = -1;
        int kilobytes = -1;
        qint64 created = 0;
        qint64 completed = 0;
    };
    QVector<JobRow> rows;
    JobRow current;
    const auto flush = [&] {
        if (current.id > 0)
            rows.append(current);
        current = JobRow();
    };
    for (ipp_attribute_t *attribute = api.firstAttribute(response); attribute;
         attribute = api.nextAttribute(response)) {
        const ipp_tag_t group = api.getGroupTag(attribute);
        // CUPS separates job attribute groups with a zero tag, whose
        // attribute has no name. It must be seen before the name check or
        // every job after the first would absorb the previous row's values.
        if (group == IPP_TAG_ZERO) {
            flush();
            continue;
        }
        const char *rawName = api.getName(attribute);
        if (!rawName)
            continue;
        const QString name = QString::fromLatin1(rawName);
        // Jobs whose name, user or URI precede job-id must keep those values,
        // so only a group boundary (or a following job-id) may end a row.
        if (group == IPP_TAG_JOB && name == QLatin1String("job-id")) {
            if (current.id > 0)
                flush();
            current.id = api.getInteger(attribute, 0);
            continue;
        }
        if (group != IPP_TAG_JOB)
            continue;
        // Attributes are not guaranteed to follow job-id within the group.
        // The row is accumulated as it arrives and flushed by the next
        // job-id, so a title or user that precedes the id is not dropped.
        const ipp_tag_t tag = api.getValueTag(attribute);
        if (name == QLatin1String("job-state")) {
            current.state = api.getInteger(attribute, 0);
        } else if (name == QLatin1String("job-state-reasons")) {
            for (int i = 0; i < api.getCount(attribute); ++i) {
                const char *text = api.getString(attribute, i, nullptr);
                if (text && QString::fromUtf8(text) != QLatin1String("none"))
                    current.reasons << QString::fromUtf8(text);
            }
        } else if (name == QLatin1String("job-name")) {
            const char *text = api.getString(attribute, 0, nullptr);
            if (text)
                current.name = QString::fromUtf8(text);
        } else if (name == QLatin1String("job-originating-user-name")) {
            const char *text = api.getString(attribute, 0, nullptr);
            if (text)
                current.user = QString::fromUtf8(text);
        } else if (name == QLatin1String("job-printer-uri")) {
            const char *text = api.getString(attribute, 0, nullptr);
            if (text) {
                QString value = QString::fromUtf8(text);
                current.printer = value.section(QLatin1Char('/'), -1);
                if (current.printer.isEmpty())
                    current.printer = printer;
            }
        } else if (name == QLatin1String("job-printer-state-message")) {
            const char *text = api.getString(attribute, 0, nullptr);
            if (text)
                current.message = QString::fromUtf8(text);
        } else if (name == QLatin1String("job-media-sheets-completed")) {
            current.sheets = api.getInteger(attribute, 0);
        } else if (name == QLatin1String("job-impressions-completed")) {
            current.impressions = api.getInteger(attribute, 0);
        } else if (name == QLatin1String("job-k-octets")) {
            current.kilobytes = api.getInteger(attribute, 0);
        } else if (name == QLatin1String("time-at-creation")) {
            current.created = api.getInteger(attribute, 0);
        } else if (name == QLatin1String("time-at-completed")) {
            current.completed = api.getInteger(attribute, 0);
        }
        Q_UNUSED(tag)
    }
    flush();
    api.deleteRequest(response);

    const qint64 now = QDateTime::currentSecsSinceEpoch();
    std::sort(rows.begin(), rows.end(), [](const JobRow &a, const JobRow &b) {
        const bool aActive = activeJobState(a.state);
        const bool bActive = activeJobState(b.state);
        if (aActive != bActive)
            return aActive;
        return a.id > b.id;
    });

    QJsonArray list;
    int added = 0;
    for (const JobRow &row : rows) {
        if (cancel.cancelled())
            return failed(QStringLiteral("cancelled"),
                          QStringLiteral("The job read was cancelled"));
        const bool active = activeJobState(row.state);
        if (!active && row.completed > 0 && now - row.completed > 3600)
            continue;
        if (added++ >= 40)
            break;
        list.append(QJsonObject{
            {QStringLiteral("id"), row.id},
            {QStringLiteral("title"), row.name.isEmpty()
                 ? QStringLiteral("Job %1").arg(row.id) : row.name},
            {QStringLiteral("user"), row.user},
            {QStringLiteral("printer"), row.printer},
            {QStringLiteral("state"), jobStateLabel(row.state)},
            {QStringLiteral("stateNumber"), row.state},
            {QStringLiteral("active"), active},
            {QStringLiteral("reasons"), QJsonArray::fromStringList(row.reasons)},
            {QStringLiteral("message"), row.message},
            {QStringLiteral("sheets"), row.sheets},
            {QStringLiteral("impressions"), row.impressions},
            {QStringLiteral("kilobytes"), row.kilobytes},
            {QStringLiteral("created"), double(row.created)},
            {QStringLiteral("completed"), double(row.completed)},
        });
    }
    return Reply::ok(QJsonObject{
        {QStringLiteral("printer"), printer},
        {QStringLiteral("jobs"), list},
    });
}

Reply CupsService::cancelJob(const QJsonObject &request, const CancelToken &cancel)
{
    if (cancel.cancelled())
        return failed(QStringLiteral("cancelled"),
                      QStringLiteral("The job cancellation was cancelled"));
    CupsApi &api = cupsApi();
    if (!api.ready)
        return failed(QStringLiteral("unavailable"), unavailableMessage());
    const QString printer = request.value(QStringLiteral("printer")).toString();
    const int jobId = request.value(QStringLiteral("job")).toInt(0);
    if (printer.isEmpty() || jobId <= 0)
        return failed(QStringLiteral("invalid-argument"),
                      QStringLiteral("A printer and job id are required"));

    QDeadlineTimer deadline(kIoBudgetMs);
    Failure failure;
    http_t *conn = _impl->connection(deadline, cancel,
                                     QStringLiteral("The job cancellation was cancelled"),
                                     &failure);
    if (!conn)
        return failed(failure.code, failure.message);
    TimeoutState state{&deadline, &cancel};
    api.setHttpTimeout(conn, kIoTickSeconds, timeoutCallback, &state);
    api.lastError();
    const ipp_status_t status = api.cancelJob(conn, printer.toUtf8().constData(), jobId, 0);
    // CUPS can return IPP_OK after its HTTP read timed out. Only an unexpired
    // deadline proves the scheduler answered, so check it before success.
    if (status == IPP_STATUS_OK && !deadline.hasExpired())
        return Reply::ok(QJsonObject{{QStringLiteral("cancelled"), true},
                                     {QStringLiteral("jobId"), jobId}});
    // A timed-out or cancelled Cancel-Job leaves the connection state unknown;
    // drop it so the next request starts from a fresh one.
    _impl->close();
    if (cancel.cancelled())
        return failed(QStringLiteral("cancelled"),
                      QStringLiteral("The job cancellation was cancelled"));
    if (deadline.hasExpired())
        return failed(QStringLiteral("timeout"),
                      QStringLiteral("The printer service did not answer in time"));
    QString code = QStringLiteral("print-failed");
    if (status == IPP_STATUS_ERROR_FORBIDDEN)
        code = QStringLiteral("not-authorized");
    else if (status == IPP_STATUS_ERROR_NOT_FOUND)
        code = QStringLiteral("not-found");
    else if (status == IPP_STATUS_ERROR_NOT_POSSIBLE)
        code = QStringLiteral("not-possible");
    return failed(code, _impl->lastErrorText());
}

namespace {

Diagnostics::Check printingCheck(const QString &id, const QString &description)
{
    Diagnostics::Check check;
    check.id = id;
    check.category = QStringLiteral("printing");
    check.description = description;
    check.optional = true;
    return check;
}

QJsonArray unavailableChecks()
{
    const bool compiled = CupsService::compiled();

    Diagnostics::Check cups = printingCheck(QStringLiteral("cups"),
                                            QStringLiteral("In-process print submission"));
    cups.state = QStringLiteral("missing");
    cups.cause = QStringLiteral("missing-dependency");
    cups.message = QStringLiteral("CUPS client library is unavailable.");
    cups.details = {compiled ? QStringLiteral("libcups.so.2 was not found at runtime.")
                             : QStringLiteral("The File Manager was built without CUPS development files.")};
    cups.impact = QStringLiteral("Printing, print preview and printer discovery are unavailable.");
    cups.resolution = compiled ? QStringLiteral("Install cups and restart the File Manager.")
                               : QStringLiteral("Install cups and rebuild the File Manager.");

    Diagnostics::Check server = printingCheck(QStringLiteral("cupsd"),
                                              QStringLiteral("Local printing service"));
    server.state = QStringLiteral("blocked");
    server.cause = QStringLiteral("dependency");
    server.message = QStringLiteral(
        "The CUPS server was not checked because the client library is unavailable.");
    server.details = {QStringLiteral("Requires cups.")};
    server.impact = QStringLiteral("Printer discovery unavailable.");

    Diagnostics::Check destination = printingCheck(QStringLiteral("cups-default"),
                                                   QStringLiteral("Default printer configuration"));
    destination.state = QStringLiteral("blocked");
    destination.cause = QStringLiteral("dependency");
    destination.message = QStringLiteral(
        "The default printer was not checked because the client library is unavailable.");
    destination.details = {QStringLiteral("Requires cups.")};
    destination.impact = QStringLiteral("No default print destination.");

    return {cups.json(), server.json(), destination.json()};
}

} // namespace

QJsonArray CupsService::diagnostic()
{
    CupsApi &api = cupsApi();
    if (!api.ready)
        return unavailableChecks();

    // Diagnostics are cache-free and run on the Inventory lane. A local
    // Impl keeps this probe away from the Print lane's connection and caches.
    Impl probe;
    CancelToken cancel;
    QDeadlineTimer deadline(1200);
    Impl::Discovery discovery;
    Failure failure;
    const bool serverUp = probe.discover(deadline, cancel, QString(), &discovery, &failure);
    const QString defaultPrinter = serverUp ? discovery.defaultPrinter : QString();
    const QString server = QString::fromUtf8(api.server());
    const QString where = server.isEmpty() ? QStringLiteral("localhost") : server;

    Diagnostics::Check cups = printingCheck(QStringLiteral("cups"),
                                            QStringLiteral("In-process print submission"));
    cups.state = QStringLiteral("healthy");
    cups.version = cupsLibraryVersion();
    cups.message = QStringLiteral("CUPS library loaded successfully.");
    cups.details = {QStringLiteral("Print submission API available.")};

    Diagnostics::Check daemon = printingCheck(QStringLiteral("cupsd"),
                                              QStringLiteral("Local printing service"));
    if (serverUp) {
        daemon.state = QStringLiteral("healthy");
        daemon.message = QStringLiteral("Local printing service is reachable.");
        daemon.details = {QStringLiteral("Server: %1").arg(where)};
    } else {
        daemon.state = QStringLiteral("degraded");
        daemon.cause = QStringLiteral("service-unreachable");
        daemon.message = QStringLiteral("CUPS server is unreachable.");
        daemon.details = {QStringLiteral("Server: %1").arg(where)};
        if (!failure.message.isEmpty())
            daemon.details.append(failure.message);
        daemon.impact = QStringLiteral("Printer discovery and job submission are unavailable.");
        daemon.resolution = QStringLiteral(
            "Start the CUPS service and retry: systemctl start cups.service");
    }

    Diagnostics::Check destination = printingCheck(QStringLiteral("cups-default"),
                                                   QStringLiteral("Default printer configuration"));
    if (!serverUp) {
        destination.state = QStringLiteral("blocked");
        destination.cause = QStringLiteral("dependency");
        destination.message = QStringLiteral(
            "The default printer was not checked because the CUPS server is unreachable.");
        destination.details = {QStringLiteral("Requires cupsd.")};
        destination.impact = QStringLiteral("No default print destination.");
        destination.resolution = QStringLiteral("Start the CUPS service and retry.");
    } else if (defaultPrinter.isEmpty()) {
        destination.state = QStringLiteral("degraded");
        destination.cause = QStringLiteral("missing-configuration");
        destination.message = QStringLiteral("No default printer is configured.");
        destination.details = {QStringLiteral("CUPS reports no default destination.")};
        destination.impact = QStringLiteral("Printing requires choosing a destination each time.");
        destination.resolution = QStringLiteral(
            "Set a default printer in CUPS or in the Print dialog.");
    } else {
        destination.state = QStringLiteral("healthy");
        destination.message = QStringLiteral("Default printer configured.");
        destination.details = {QStringLiteral("%1 · Default printer").arg(defaultPrinter)};
    }
    return {cups.json(), daemon.json(), destination.json()};
}

#else // !HAVE_CUPS_API

QJsonArray CupsService::diagnostic()
{
    Diagnostics::Check cups;
    cups.id = QStringLiteral("cups");
    cups.category = QStringLiteral("printing");
    cups.description = QStringLiteral("In-process print submission");
    cups.optional = true;
    cups.state = QStringLiteral("missing");
    cups.cause = QStringLiteral("missing-dependency");
    cups.message = QStringLiteral("CUPS client library is unavailable.");
    cups.details = {QStringLiteral("The File Manager was built without CUPS development files.")};
    cups.impact = QStringLiteral("Printing, print preview and printer discovery are unavailable.");
    cups.resolution = QStringLiteral("Install cups and rebuild the File Manager.");

    Diagnostics::Check server;
    server.id = QStringLiteral("cupsd");
    server.category = QStringLiteral("printing");
    server.description = QStringLiteral("Local printing service");
    server.optional = true;
    server.state = QStringLiteral("blocked");
    server.cause = QStringLiteral("dependency");
    server.message = QStringLiteral(
        "The CUPS server was not checked because the client library is unavailable.");
    server.details = {QStringLiteral("Requires cups.")};
    server.impact = QStringLiteral("Printer discovery unavailable.");

    Diagnostics::Check destination;
    destination.id = QStringLiteral("cups-default");
    destination.category = QStringLiteral("printing");
    destination.description = QStringLiteral("Default printer configuration");
    destination.optional = true;
    destination.state = QStringLiteral("blocked");
    destination.cause = QStringLiteral("dependency");
    destination.message = QStringLiteral(
        "The default printer was not checked because the client library is unavailable.");
    destination.details = {QStringLiteral("Requires cups.")};
    destination.impact = QStringLiteral("No default print destination.");

    return {cups.json(), server.json(), destination.json()};
}

Reply CupsService::status(const QJsonObject &, const CancelToken &)
{
    return availabilityReply();
}

Reply CupsService::capabilities(const QJsonObject &, const CancelToken &)
{
    return availabilityReply();
}

Reply CupsService::submit(const QJsonObject &, const CancelToken &)
{
    return failed(QStringLiteral("unavailable"), unavailableMessage());
}

Reply CupsService::jobs(const QJsonObject &, const CancelToken &)
{
    return availabilityReply();
}

Reply CupsService::cancelJob(const QJsonObject &, const CancelToken &)
{
    return failed(QStringLiteral("unavailable"), unavailableMessage());
}

#endif // HAVE_CUPS_API
