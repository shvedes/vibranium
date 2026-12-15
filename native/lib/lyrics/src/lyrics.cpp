#include <vb/lyrics/lyrics.h>

#include <QRegularExpression>

#include <algorithm>
#include <cmath>

namespace vb::lyrics {

namespace {

QList<Line> parseLrcImpl(const QString &text)
{
    static const QRegularExpression stamp(
        QStringLiteral(R"(\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\])"));
    static const QRegularExpression wordStamp(
        QStringLiteral(R"(<\d{1,3}:\d{1,2}(?:[.:]\d{1,3})?>)"));
    static const QRegularExpression offsetTag(
        QStringLiteral(R"(^\s*\[offset:\s*([+-]?\d+)\]\s*$)"),
        QRegularExpression::CaseInsensitiveOption);

    QList<Line> out;
    if (text.isEmpty())
        return out;
    const QStringList rows = text.split(QRegularExpression(QStringLiteral(R"(\r?\n)")));
    // Global offset semantics: an [offset:] tag shifts every stamp in the
    // file regardless of where it appears (last tag wins when repeated).
    double offset = 0;
    for (const QString &row : rows) {
        const QRegularExpressionMatch tag = offsetTag.match(row);
        if (tag.hasMatch())
            offset = double(tag.captured(1).toInt()) / 1000.0;
    }
    for (const QString &row : rows) {
        if (offsetTag.match(row).hasMatch())
            continue;
        QList<double> times;
        QRegularExpressionMatchIterator it = stamp.globalMatch(row);
        while (it.hasNext()) {
            const QRegularExpressionMatch match = it.next();
            double frac = 0;
            const QString fraction = match.captured(3);
            if (!fraction.isEmpty())
                frac = QStringLiteral("0.") .append(fraction).toDouble();
            times.append(match.captured(1).toDouble() * 60.0 + match.captured(2).toDouble() + frac);
        }
        if (times.isEmpty())
            continue;
        QString words = row;
        words.replace(stamp, QString());
        words.replace(wordStamp, QString());
        static const QRegularExpression spaces(QStringLiteral(R"([ \t]{2,})"));
        words.replace(spaces, QStringLiteral(" "));
        words = words.trimmed();
        if (words.isEmpty())
            continue;
        for (const double t : times)
            out.append(Line{std::max(0.0, t + offset), words});
    }
    // Stable: equal timestamps keep their file order (matches the shared
    // JavaScript rule, whose sort is stable).
    std::stable_sort(out.begin(), out.end(), [](const Line &a, const Line &b) { return a.t < b.t; });
    return out;
}

} // namespace

QList<Line> parseLrc(const QString &text)
{
    return parseLrcImpl(text);
}

QStringList parsePlain(const QString &text)
{
    QStringList out;
    if (text.isEmpty())
        return out;
    // Header rows carry metadata, not words ([ti:...], [ar:...], ...): the
    // Media Player drops them, and so do we. A "[Verse]" row is part of the
    // words and stays.
    static const QRegularExpression headerRow(
        QStringLiteral(R"(^\[(?:ti|ar|al|by|offset|re|ve|length):.*\]$)"),
        QRegularExpression::CaseInsensitiveOption);
    static const QRegularExpression lines(QStringLiteral(R"(\r?\n)"));
    for (const QString &row : text.split(lines)) {
        QString trimmed = row.trimmed();
        if (headerRow.match(trimmed).hasMatch())
            continue;
        // Spotify-style embeds join lines with " / " on one physical line
        // (headers included): "[ti:...] / [ar:...] / line / line". Split
        // only when the row clearly uses that convention (several
        // separators), so an ordinary lyric line containing " / " stays.
        if (trimmed.count(QStringLiteral(" / ")) >= 2) {
            const QStringList parts = trimmed.split(QStringLiteral(" / "));
            for (const QString &part : parts) {
                QString piece = part.trimmed();
                // A doubled separator (" / / ") leaves a leading slash on
                // the next piece; it is separator, not a word.
                while (piece.startsWith(QLatin1Char('/')))
                    piece = piece.mid(1).trimmed();
                while (piece.endsWith(QLatin1Char('/'))) {
                    piece.chop(1);
                    piece = piece.trimmed();
                }
                if (piece.isEmpty() || headerRow.match(piece).hasMatch())
                    continue;
                out.append(piece);
            }
            continue;
        }
        if (trimmed.endsWith(QLatin1Char('/')))
            trimmed.chop(1);
        trimmed = trimmed.trimmed();
        if (!trimmed.isEmpty())
            out.append(trimmed);
    }
    return out;
}

std::optional<Candidate> classify(const QString &text)
{
    QList<Line> synced = parseLrc(text);
    if (!synced.isEmpty())
        return Candidate{true, synced, 0};
    const QStringList plain = parsePlain(text);
    if (plain.isEmpty())
        return std::nullopt;
    Candidate candidate;
    candidate.synced = false;
    for (const QString &line : plain)
        candidate.lines.append(Line{0, line});
    return candidate;
}

std::optional<Candidate> pickBest(const QList<Candidate> &candidates, double lengthSec)
{
    std::optional<Candidate> best;
    double bestScore = 0;
    for (const Candidate &candidate : candidates) {
        if (candidate.lines.isEmpty())
            continue;
        double score = candidate.synced ? 6 : 1;
        const double duration = candidate.durationSec;
        if (lengthSec > 0 && duration > 0) {
            const double delta = std::fabs(duration - lengthSec);
            if (delta <= 2)
                score += 3;
            else if (delta <= 8)
                score += 1;
        }
        if (score <= bestScore)
            continue;
        bestScore = score;
        best = candidate;
    }
    return best;
}

std::optional<Candidate> fromLrcLibPayload(const QJsonArray &payload, double lengthSec)
{
    QList<Candidate> candidates;
    for (const QJsonValue &value : payload) {
        if (!value.isObject())
            continue;
        const QJsonObject record = value.toObject();
        Candidate candidate;
        candidate.durationSec = record.value(QStringLiteral("duration")).toDouble(0);
        const QString syncedText = record.value(QStringLiteral("syncedLyrics")).toString();
        candidate.lines = parseLrc(syncedText);
        candidate.synced = !candidate.lines.isEmpty();
        if (!candidate.synced) {
            for (const QString &line : parsePlain(record.value(QStringLiteral("plainLyrics")).toString()))
                candidate.lines.append(Line{0, line});
        }
        if (!candidate.lines.isEmpty())
            candidates.append(candidate);
    }
    return pickBest(candidates, lengthSec);
}

QJsonObject toJson(const Candidate &candidate, const QString &source)
{
    QJsonArray lines;
    QStringList plainTexts;
    for (const Line &line : candidate.lines) {
        lines.append(QJsonObject{{QStringLiteral("t"), line.t}, {QStringLiteral("x"), line.x}});
        plainTexts.append(line.x);
    }
    return QJsonObject{
        {QStringLiteral("source"), source},
        {QStringLiteral("synced"), candidate.synced},
        {QStringLiteral("lines"), lines},
        {QStringLiteral("text"), plainTexts.join(QLatin1Char('\n'))},
    };
}

QString toLrc(const Candidate &candidate, const QString &title, const QString &artist,
              const QString &album, double lengthSec)
{
    QString out;
    if (!candidate.synced) {
        for (const Line &line : candidate.lines)
            out += line.x + QLatin1Char('\n');
        return out;
    }
    const auto tag = [&out](const char *name, const QString &value) {
        QString clean = value;
        clean.remove(QLatin1Char('\n')).remove(QLatin1Char('\r')).remove(QLatin1Char(']'));
        if (!clean.trimmed().isEmpty())
            out += QStringLiteral("[%1:%2]\n").arg(QLatin1String(name), clean.trimmed());
    };
    tag("ti", title);
    tag("ar", artist);
    tag("al", album);
    if (lengthSec > 0) {
        const int total = int(std::lround(lengthSec));
        out += QStringLiteral("[length:%1:%2]\n").arg(total / 60).arg(total % 60, 2, 10, QLatin1Char('0'));
    }
    for (const Line &line : candidate.lines) {
        const qint64 cs = qMax<qint64>(0, std::llround(line.t * 100));
        out += QStringLiteral("[%1:%2.%3]%4\n")
                   .arg(cs / 6000, 2, 10, QLatin1Char('0'))
                   .arg((cs / 100) % 60, 2, 10, QLatin1Char('0'))
                   .arg(cs % 100, 2, 10, QLatin1Char('0'))
                   .arg(line.x);
    }
    return out;
}

QJsonObject noneJson(const QString &source)
{
    // Definitive absence is always source "none"; the mode that produced
    // it travels as "reason" so consumers can seed a negative cache entry
    // without guessing from mode spellings.
    return QJsonObject{
        {QStringLiteral("source"), QStringLiteral("none")},
        {QStringLiteral("reason"), source},
        {QStringLiteral("synced"), false},
        {QStringLiteral("lines"), QJsonArray{}},
        {QStringLiteral("text"), QString()},
    };
}

QString embeddedFromTags(const QJsonObject &tags)
{
    // Deterministic spellings first, then any lyric-bearing key.
    static const QStringList preferred = {
        QStringLiteral("lyrics"), QStringLiteral("unsyncedlyrics"),
        QStringLiteral("syncedlyrics"), QStringLiteral("lrc"),
    };
    for (const QString &key : preferred) {
        const QString value = tags.value(key).toString();
        if (!value.trimmed().isEmpty())
            return value;
    }
    QStringList keys = tags.keys();
    std::sort(keys.begin(), keys.end());
    for (const QString &key : keys) {
        if (!key.contains(QStringLiteral("lyric"), Qt::CaseInsensitive))
            continue;
        const QString value = tags.value(key).toString();
        if (!value.trimmed().isEmpty())
            return value;
    }
    return QString();
}

} // namespace vb::lyrics
