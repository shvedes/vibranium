#include "fileio.h"

#include <QByteArrayView>
#include <QCryptographicHash>
#include <QFile>
#include <QSaveFile>
#include <QStringDecoder>

#include <sys/stat.h>

#include <cerrno>
#include <cstring>
#include <utility>

namespace tefileio {

FileIdentity statIdentity(const QString &path)
{
    FileIdentity identity;
    struct stat st;
    if (::stat(path.toUtf8().constData(), &st) != 0)
        return identity;
    identity.valid = true;
    identity.device = quint64(st.st_dev);
    identity.inode = quint64(st.st_ino);
    identity.mtimeSec = qint64(st.st_mtime);
    identity.mtimeNsec = qint64(st.st_mtim.tv_nsec);
    identity.size = qint64(st.st_size);
    return identity;
}

namespace {

// Return false only for malformed input. The whole-file decoder supplies
// the established replacement text for that case, including a truncated
// sequence at EOF. The partial block document dies before that retry.
bool validUtf8Bytes(const QByteArray &bytes, qsizetype start)
{
    qsizetype i = start;
    while (i < bytes.size()) {
        const quint8 c = quint8(bytes.at(i));
        if (c < 0x80) {
            ++i;
            continue;
        }
        int extra = 0;
        quint32 cp = 0;
        quint32 minCp = 0;
        if ((c & 0xE0) == 0xC0) {
            extra = 1;
            cp = c & 0x1F;
            minCp = 0x80;
        } else if ((c & 0xF0) == 0xE0) {
            extra = 2;
            cp = c & 0x0F;
            minCp = 0x800;
        } else if ((c & 0xF8) == 0xF0) {
            extra = 3;
            cp = c & 0x07;
            minCp = 0x10000;
        } else {
            return false;
        }
        if (i + extra >= bytes.size())
            return false;
        for (int k = 1; k <= extra; ++k) {
            const quint8 cont = quint8(bytes.at(i + k));
            if ((cont & 0xC0) != 0x80)
                return false;
            cp = (cp << 6) | (cont & 0x3F);
        }
        if (cp < minCp || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF))
            return false;
        i += extra + 1;
    }
    return true;
}

// Keep a run count while all separators agree. Only mixed files need the
// per-line map, including the separators already seen in the uniform prefix.
class LoadedNewlines
{
public:
    void append(QString text, Document &document)
    {
        if (_pendingCr)
            text.prepend(QLatin1Char('\r'));
        _pendingCr = text.endsWith(QLatin1Char('\r'));
        if (_pendingCr)
            text.chop(1);
        if (!text.contains(QLatin1Char('\r'))) {
            record('L', text.count(QLatin1Char('\n')));
        } else {
            QChar *units = text.data();
            qsizetype written = 0;
            qsizetype next = 0;
            while (next < text.size()) {
                const QChar unit = units[next++];
                if (unit == QLatin1Char('\r')) {
                    const bool pair = next < text.size() && units[next] == QLatin1Char('\n');
                    record(pair ? 'W' : 'R');
                    if (pair)
                        ++next;
                    units[written++] = QLatin1Char('\n');
                } else {
                    if (unit == QLatin1Char('\n'))
                        record('L');
                    units[written++] = unit;
                }
            }
            text.truncate(written);
        }
        document.appendChunk(text);
    }

    void finish(Document &document, FileFormat &format)
    {
        if (_pendingCr) {
            record('R');
            document.appendChunk(QStringLiteral("\n"));
        }
        // The first CR-family separator breaks ties involving its style.
        // Otherwise the preference is LF, CRLF, CR.
        char dominant = 'L';
        for (const char code : {'W', 'R'}) {
            if (count(code) > count(dominant))
                dominant = code;
        }
        if (_firstCr && count(_firstCr) == count(dominant))
            dominant = _firstCr;
        format.dominantNewline = newlineText(dominant);
        format.mixedNewlines = !_endings.isEmpty();
        format.endings = std::move(_endings);
        format.tracked = true;
    }

private:
    qsizetype &count(char code)
    {
        if (code == 'W')
            return _crlf;
        return code == 'R' ? _cr : _lf;
    }

    void record(char code, qsizetype size = 1)
    {
        if (!size)
            return;
        if (code != 'L' && !_firstCr)
            _firstCr = code;
        if (!_first)
            _first = code;
        if (_endings.isEmpty() && code != _first)
            _endings.append(count(_first), _first);
        if (!_endings.isEmpty())
            _endings.append(size, code);
        count(code) += size;
    }

    QByteArray _endings;
    qsizetype _lf = 0;
    qsizetype _crlf = 0;
    qsizetype _cr = 0;
    char _first = 0;
    char _firstCr = 0;
    bool _pendingCr = false;
};

bool readTextChunks(QFile &file, QStringDecoder::Encoding encoding, qsizetype bomBytes,
                    ReadOutcome &outcome)
{
    if (bomBytes && !file.seek(bomBytes)) {
        outcome.error = file.errorString();
        return true;
    }

    Document document;
    document.beginBulk();
    LoadedNewlines newlines;
    QStringDecoder decoder(encoding);
    QByteArray buffer(128 * 1024, Qt::Uninitialized);
    qint64 bytesRead = bomBytes;
    const bool utf16 = encoding != QStringDecoder::Utf8;
    QChar trailingHighSurrogate;
    bool firstText = true;
    while (true) {
        const qint64 size = file.read(buffer.data(), buffer.size());
        if (size < 0) {
            outcome.error = file.errorString();
            return true;
        }
        if (!size)
            break;
        bytesRead += size;
        if (bytesRead > FileReadLimit) {
            outcome.error = QStringLiteral("The file is too large to open.");
            return true;
        }
        QString text = decoder(QByteArrayView(buffer.constData(), size));
        if (decoder.hasError())
            return false;
        if (utf16 && !text.isEmpty()) {
            // Qt carries partial bytes between chunks, but the result can
            // still end between the two code units of a surrogate pair.
            if (!trailingHighSurrogate.isNull())
                text.prepend(std::exchange(trailingHighSurrogate, QChar()));
            if (text.back().isHighSurrogate()) {
                trailingHighSurrogate = text.back();
                text.chop(1);
            }
            if (!text.isValidUtf16())
                return false;
        }
        if (firstText && !text.isEmpty()) {
            firstText = false;
            if (text.startsWith(QChar::ByteOrderMark))
                text.remove(0, 1);
        }
        newlines.append(std::move(text), document);
    }
    if (!trailingHighSurrogate.isNull())
        return false;
#if QT_VERSION >= QT_VERSION_CHECK(6, 11, 0)
    if (decoder.finalize().error != QStringDecoder::FinalizeResult::Error::NoError)
        return false;
#else
    // On older Qt, a separator flushes pending bytes. Discard the result
    // only if the converter produced exactly that separator.
    const QString end = decoder(encoding == QStringDecoder::Utf16BE ? QByteArrayView("\0\n", 2)
        : utf16 ? QByteArrayView("\n\0", 2) : QByteArrayView("\n", 1));
    if (decoder.hasError() || end != QLatin1String("\n"))
        return false;
#endif
    outcome.format.bom = bomBytes != 0;
    if (utf16)
        outcome.format.encoding = encoding == QStringDecoder::Utf16BE
            ? QStringLiteral("utf-16be") : QStringLiteral("utf-16le");
    newlines.finish(document, outcome.format);
    document.endBulk();
    outcome.md5 = document.digest();
    outcome.document = std::move(document);
    outcome.ok = true;
    return true;
}

} // namespace

QString md5HexOfBlocks(const QVector<QString> &blocks)
{
    // Streaming digest: feed the hash block by block (holding a trailing
    // high surrogate back for its pair) instead of materializing the
    // whole UTF-8 document first.
    QCryptographicHash hash(QCryptographicHash::Md5);
    QString pending;
    for (const QString &block : blocks) {
        QString part = pending + block;
        pending.clear();
        if (!part.isEmpty() && QChar::isHighSurrogate(part.back().unicode())) {
            pending = part.back();
            part.chop(1);
        }
        hash.addData(part.toUtf8());
    }
    if (!pending.isEmpty())
        hash.addData(pending.toUtf8());
    return QString::fromLatin1(hash.result().toHex());
}

char newlineCode(QStringView newline)
{
    if (newline == QLatin1String("\r\n"))
        return 'W';
    return newline == QLatin1String("\r") ? 'R' : 'L';
}

QLatin1String newlineText(char code)
{
    if (code == 'W')
        return QLatin1String("\r\n");
    return code == 'R' ? QLatin1String("\r") : QLatin1String("\n");
}

ReadOutcome readWholeFile(const QString &path)
{
    ReadOutcome outcome;
    outcome.identity = statIdentity(path);
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly)) {
        outcome.error = file.errorString();
        return outcome;
    }
    if (file.size() > FileReadLimit) {
        outcome.error = QStringLiteral("The file is too large to open.");
        return outcome;
    }
    if (!file.isSequential()) {
        const QByteArray header = file.peek(4);
        const bool littleEndian = header.startsWith("\xFF\xFE");
        const bool bigEndian = header.startsWith("\xFE\xFF");
        // Preserve the established decoder's treatment of UTF-32LE and
        // a second BOM that contradicts the first one's byte order.
        const bool special = header == QByteArrayView("\xFF\xFE\x00\x00", 4)
            || header == QByteArrayView("\xFF\xFE\xFE\xFF", 4)
            || header == QByteArrayView("\xFE\xFF\xFF\xFE", 4);
        if (!special) {
            const auto encoding = littleEndian ? QStringDecoder::Utf16LE
                : bigEndian ? QStringDecoder::Utf16BE : QStringDecoder::Utf8;
            const qsizetype bomBytes = littleEndian || bigEndian ? 2
                : header.startsWith("\xEF\xBB\xBF") ? 3 : 0;
            if (readTextChunks(file, encoding, bomBytes, outcome))
                return outcome;
            if (!file.seek(0)) {
                outcome.error = file.errorString();
                return outcome;
            }
        }
    }
    QByteArray bytes = file.readAll();
    if (file.error() != QFileDevice::NoError) {
        outcome.error = file.errorString();
        return outcome;
    }
    FileFormat format;
    QString decoded;
    const auto startsWithBytes = [&bytes](qsizetype at, const char *prefix, qsizetype n) {
        return bytes.size() >= at + n && std::memcmp(bytes.constData() + at, prefix, size_t(n)) == 0;
    };
    if (startsWithBytes(0, "\xFF\xFE\x00\x00", 4)) {
        format.encoding = QStringLiteral("utf-32le");
        format.bom = true;
        format.valid = false;
        decoded = QString::fromUtf8(bytes);
    } else if (startsWithBytes(0, "\xFF\xFE", 2) || startsWithBytes(0, "\xFE\xFF", 2)) {
        const bool le = startsWithBytes(0, "\xFF\xFE", 2);
        format.encoding = le ? QStringLiteral("utf-16le") : QStringLiteral("utf-16be");
        format.bom = true;
        QVector<char16_t> units;
        units.reserve(size_t((bytes.size() - 2) / 2));
        for (qsizetype at = 2; at + 1 < bytes.size(); at += 2) {
            const quint8 a = quint8(bytes.at(at));
            const quint8 b = quint8(bytes.at(at + 1));
            units.append(char16_t(le ? (a | (b << 8)) : ((a << 8) | b)));
        }
        format.valid = (bytes.size() - 2) % 2 == 0;
        for (qsizetype i = 0, step = 1; format.valid && i < units.size(); i += step) {
            step = 1;
            const char16_t u = units.at(i);
            if (QChar::isHighSurrogate(u)) {
                if (i + 1 >= units.size() || !QChar::isLowSurrogate(units.at(i + 1)))
                    format.valid = false;
                else
                    step = 2;
            } else if (QChar::isLowSurrogate(u)) {
                format.valid = false;
            }
        }
        decoded = QString::fromUtf16(units.constData(), qsizetype(units.size()));
    } else if (startsWithBytes(0, "\xEF\xBB\xBF", 3)) {
        format.bom = true;
        format.valid = validUtf8Bytes(bytes, 3);
        decoded = QString::fromUtf8(bytes.sliced(3));
    } else {
        format.valid = validUtf8Bytes(bytes, 0);
        decoded = QString::fromUtf8(bytes);
    }
    bytes.clear();
    if (decoded.startsWith(QChar::ByteOrderMark))
        decoded.remove(0, 1);
    Document &doc = outcome.document;
    doc.beginBulk();
    LoadedNewlines newlines;
    for (qsizetype at = 0; at < decoded.size(); at += 131072)
        newlines.append(decoded.sliced(at, std::min<qsizetype>(131072, decoded.size() - at)), doc);
    newlines.finish(doc, format);
    doc.endBulk();
    decoded.clear();
    // The permissive decoder can leave unmatched UTF-16 surrogates in
    // invalid documents. Use the encoded byte count for those files.
    if (!format.valid)
        doc.setBlocks(doc.blockTexts());
    outcome.format = std::move(format);
    outcome.md5 = doc.digest();
    outcome.ok = true;
    return outcome;
}

// Write the snapshot atomically in the document's own on-disk format:
// BOM and encoding as opened, each line terminated by its recorded
// newline spelling (the dominant style for lines without one). When
// `verifyBaseline` is valid, the target is re-statted immediately
// before the rename commits: an external change landing in that sliver
// still wins or loses by rename order, but the window is the time it
// takes to issue one rename syscall.
SaveOutcome writeSnapshotFile(const QString &path, const QVector<QString> &blocks,
                              const FileIdentity &verifyBaseline, bool verify,
                              const FileFormat &format)
{
    SaveOutcome outcome;
    QSaveFile file(path);
    file.setDirectWriteFallback(false);
    if (!file.open(QIODevice::WriteOnly)) {
        outcome.error = file.errorString();
        return outcome;
    }
    const bool utf16 = format.encoding.startsWith(QStringLiteral("utf-16"));
    const bool be = format.encoding == QLatin1String("utf-16be");
    qint64 total = 0;
    QString pending;
    // UTF-8 encoding carries a trailing high surrogate into the
    // next chunk (`pending`) instead of splitting a pair across
    // a chunk boundary into replacement characters.
    const auto encode = [&](const QString &text, QByteArray *out) {
        if (utf16) {
            out->reserve(text.size() * 2);
            for (const QChar ch : text) {
                const quint16 u = ch.unicode();
                if (be) {
                    out->append(char(u >> 8));
                    out->append(char(u & 0xFF));
                } else {
                    out->append(char(u & 0xFF));
                    out->append(char(u >> 8));
                }
            }
            return;
        }
        QString part = pending + text;
        pending.clear();
        if (!part.isEmpty() && QChar::isHighSurrogate(part.back().unicode())) {
            pending = part.back();
            part.chop(1);
        }
        *out += part.toUtf8();
    };
    const auto writeEncoded = [&](const QString &text) -> bool {
        QByteArray bytes;
        encode(text, &bytes);
        total += bytes.size();
        return file.write(bytes) == bytes.size();
    };
    if (format.bom) {
        QByteArray bom;
        if (utf16) {
            bom.append(char(be ? 0xFE : 0xFF));
            bom.append(char(be ? 0xFF : 0xFE));
        } else {
            bom = QByteArray("\xEF\xBB\xBF", 3);
        }
        total += bom.size();
        if (file.write(bom) != bom.size()) {
            outcome.error = file.errorString();
            file.cancelWriting();
            return outcome;
        }
    }
    // Rewrite separators in document-sized blocks. Even a single line can
    // span the whole file, so a line must never be the unit of buffering.
    const char dominant = newlineCode(format.dominantNewline);
    const bool direct = format.endings.isEmpty() && dominant == 'L';
    qsizetype endingIndex = 0;
    QString rewritten;
    bool ok = true;
    for (const QString &block : blocks) {
        qsizetype at = direct ? -1 : block.indexOf(QLatin1Char('\n'));
        if (at < 0) {
            ok = writeEncoded(block);
        } else {
            rewritten.resize(0);
            rewritten.reserve(block.size());
            const QStringView view(block);
            qsizetype from = 0;
            do {
                rewritten.append(view.sliced(from, at - from));
                const char code = endingIndex < format.endings.size()
                    ? format.endings.at(endingIndex) : dominant;
                rewritten.append(newlineText(code));
                ++endingIndex;
                from = at + 1;
                at = block.indexOf(QLatin1Char('\n'), from);
            } while (at >= 0);
            rewritten.append(view.sliced(from));
            ok = writeEncoded(rewritten);
        }
        if (!ok)
            break;
    }
    if (ok && !pending.isEmpty()) {
        const QByteArray bytes = pending.toUtf8();
        total += bytes.size();
        ok = file.write(bytes) == bytes.size();
    }
    if (!ok) {
        outcome.error = file.errorString();
        file.cancelWriting();
        return outcome;
    }
    if (verify) {
        const FileIdentity now = statIdentity(path);
        outcome.observed = now;
        if (now != verifyBaseline) {
            outcome.external = true;
            outcome.error = QStringLiteral("The file changed on disk.");
            file.cancelWriting();
            return outcome;
        }
    }
    if (!file.commit()) {
        outcome.error = file.errorString();
        return outcome;
    }
    outcome.bytes = total;
    outcome.identity = statIdentity(path);
    outcome.ok = true;
    return outcome;
}

} // namespace tefileio
