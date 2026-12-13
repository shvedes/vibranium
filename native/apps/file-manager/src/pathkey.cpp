#include "pathkey.h"

#include <QByteArrayList>

namespace {

constexpr char alphabet[] =
    "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";

int symbolOf(char glyph)
{
    if (glyph >= 'A' && glyph <= 'Z')
        return glyph - 'A';
    if (glyph >= 'a' && glyph <= 'z')
        return glyph - 'a' + 26;
    if (glyph >= '0' && glyph <= '9')
        return glyph - '0' + 52;
    if (glyph == '-')
        return 62;
    if (glyph == '_')
        return 63;
    return -1;
}

QByteArray encodeBase64Url(const QByteArray &bytes)
{
    QByteArray out;
    out.reserve((bytes.size() * 4 + 2) / 3);
    quint32 buffer = 0;
    int bits = 0;
    for (const char byte : bytes) {
        buffer = (buffer << 8) | quint8(byte);
        bits += 8;
        while (bits >= 6) {
            bits -= 6;
            out += alphabet[(buffer >> bits) & 0x3f];
        }
    }
    if (bits > 0)
        out += alphabet[(buffer << (6 - bits)) & 0x3f];
    return out;
}

bool decodeBase64Url(const QByteArray &text, QByteArray *bytes)
{
    if (text.isEmpty() || text.size() % 4 == 1)
        return false;
    bytes->clear();
    bytes->reserve(text.size() * 3 / 4);
    quint32 buffer = 0;
    int bits = 0;
    for (const char glyph : text) {
        const int symbol = symbolOf(glyph);
        if (symbol < 0)
            return false;
        buffer = (buffer << 6) | quint32(symbol);
        bits += 6;
        if (bits >= 8) {
            bits -= 8;
            *bytes += char((buffer >> bits) & 0xff);
        }
    }
    // Trailing bits must be zero so one byte string has exactly one key.
    if (bits > 0 && (buffer & ((1u << bits) - 1)) != 0)
        return false;
    return true;
}

bool hasDotComponent(const QByteArray &path)
{
    const QByteArrayList parts = path.split('/');
    for (const QByteArray &part : parts) {
        if (part == "." || part == "..")
            return true;
    }
    return false;
}

} // namespace

QByteArray pathKeyOf(const QByteArray &rawPath)
{
    return encodeBase64Url(rawPath);
}

bool decodePathKey(const QByteArray &key, QByteArray *rawPath)
{
    QByteArray decoded;
    if (!decodeBase64Url(key, &decoded))
        return false;
    if (pathKeyOf(decoded) != key)
        return false;
    if (decoded.isEmpty() || !decoded.startsWith('/') || decoded.contains('\0'))
        return false;
    if (decoded.size() > 1 && decoded.endsWith('/'))
        return false;
    if (decoded.contains("//") || hasDotComponent(decoded))
        return false;
    *rawPath = std::move(decoded);
    return true;
}

QString displayPathText(const QByteArray &rawPath)
{
    return QString::fromUtf8(rawPath);
}

QString displayNameText(const QByteArray &rawName)
{
    return QString::fromUtf8(rawName);
}

bool isCanonicalNameText(const QByteArray &rawName)
{
    if (rawName.isEmpty() || rawName.contains('\0'))
        return false;
    const QString text = QString::fromUtf8(rawName);
    if (text.contains(QChar::ReplacementCharacter))
        return false;
    return text.toUtf8() == rawName;
}

bool cleanRawPath(const QByteArray &raw, QByteArray *out)
{
    if (raw.isEmpty() || !raw.startsWith('/') || raw.contains('\0'))
        return false;
    QByteArrayList parts;
    for (const QByteArray &part : raw.split('/')) {
        if (part.isEmpty() || part == ".")
            continue;
        if (part == "..") {
            if (!parts.isEmpty())
                parts.removeLast();
            continue;
        }
        parts.append(part);
    }
    QByteArray cleaned;
    cleaned.reserve(raw.size());
    for (const QByteArray &part : parts) {
        cleaned += '/';
        cleaned += part;
    }
    if (cleaned.isEmpty())
        cleaned = "/";
    *out = std::move(cleaned);
    return true;
}

QByteArray joinRawPath(const QByteArray &folder, const QByteArray &name)
{
    if (folder == "/")
        return folder + name;
    return folder + '/' + name;
}

QByteArray parentRawPath(const QByteArray &path)
{
    if (path == "/")
        return path;
    const int slash = path.lastIndexOf('/');
    return slash <= 0 ? QByteArrayLiteral("/") : path.left(slash);
}

QByteArray nameRawPath(const QByteArray &path)
{
    if (path == "/")
        return path;
    return path.mid(path.lastIndexOf('/') + 1);
}

QByteArray encodeTrashPath(const QByteArray &raw)
{
    static const char hex[] = "0123456789ABCDEF";
    QByteArray out;
    out.reserve(raw.size() + 16);
    for (const char byte : raw) {
        const auto value = quint8(byte);
        if ((value >= 'A' && value <= 'Z') || (value >= 'a' && value <= 'z')
            || (value >= '0' && value <= '9') || value == '/' || value == '-'
            || value == '_' || value == '.' || value == '~') {
            out += char(value);
            continue;
        }
        const char escaped[] = {'%', hex[value >> 4], hex[value & 0xF]};
        out.append(escaped, sizeof(escaped));
    }
    return out;
}

QByteArray fileUriOf(const QByteArray &rawPath)
{
    static const char hex[] = "0123456789ABCDEF";
    QByteArray uri = QByteArrayLiteral("file://");
    uri.reserve(rawPath.size() + 16);
    for (const char byte : rawPath) {
        const auto value = quint8(byte);
        if ((value >= 'A' && value <= 'Z') || (value >= 'a' && value <= 'z')
            || (value >= '0' && value <= '9') || value == '/' || value == '-'
            || value == '_' || value == '.' || value == '~') {
            uri += char(value);
            continue;
        }
        const char escaped[] = {'%', hex[value >> 4], hex[value & 0xF]};
        uri.append(escaped, sizeof(escaped));
    }
    return uri;
}

bool decodeTrashPath(const QByteArray &encoded, QByteArray *raw)
{
    QByteArray out;
    out.reserve(encoded.size());
    const auto digit = [](char glyph) -> int {
        if (glyph >= '0' && glyph <= '9')
            return glyph - '0';
        if (glyph >= 'A' && glyph <= 'F')
            return glyph - 'A' + 10;
        if (glyph >= 'a' && glyph <= 'f')
            return glyph - 'a' + 10;
        return -1;
    };
    for (int index = 0, step = 1; index < encoded.size(); index += step) {
        step = 1;
        if (encoded.at(index) != '%') {
            out += encoded.at(index);
            continue;
        }
        if (index + 2 >= encoded.size())
            return false;
        const int high = digit(encoded.at(index + 1));
        const int low = digit(encoded.at(index + 2));
        if (high < 0 || low < 0)
            return false;
        out += char((high << 4) | low);
        step = 3;
    }
    if (out.isEmpty() || out.contains('\0'))
        return false;
    *raw = std::move(out);
    return true;
}
