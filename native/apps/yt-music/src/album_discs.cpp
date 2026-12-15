#include "album_discs.h"

#include <QHash>
#include <QJsonArray>
#include <QRegularExpression>

namespace vb::ytmusic::discs {
namespace {

// Lucene phrase: escape the characters that end or escape a phrase.
QString phrase(const QString &text)
{
    QString out = text;
    out.replace(QLatin1Char('\\'), QStringLiteral("\\\\"));
    out.replace(QLatin1Char('"'), QStringLiteral("\\\""));
    return QLatin1Char('"') + out + QLatin1Char('"');
}

QString stripBrackets(const QString &text)
{
    static const QRegularExpression brackets(QStringLiteral("\\s*[\\(\\[][^\\)\\]]*[\\)\\]]"));
    QString out = text;
    out.remove(brackets);
    return out.trimmed();
}

QString creditName(const QJsonArray &credit)
{
    QString out;
    for (const QJsonValue &value : credit) {
        const QJsonObject part = value.toObject();
        out += part.value(QStringLiteral("name")).toString();
        out += part.value(QStringLiteral("joinphrase")).toString();
    }
    return out;
}

} // namespace

QString normalize(const QString &text)
{
    QString folded = stripBrackets(text).normalized(QString::NormalizationForm_KD);
    QString out;
    out.reserve(folded.size());
    for (const QChar c : std::as_const(folded)) {
        if (c.category() == QChar::Mark_NonSpacing)
            continue;
        if (c == QLatin1Char('&')) {
            out += QStringLiteral(" and ");
        } else if (c == QLatin1Char('+')) {
            out += c; // "3+" and "3" are different releases
        } else if (c.isLetterOrNumber()) {
            out += c.toLower();
        } else {
            out += QLatin1Char(' ');
        }
    }
    out = out.simplified();
    if (out.startsWith(QLatin1String("the ")))
        out = out.mid(4);
    return out;
}

QUrl releaseSearchUrl(const QString &base, const QString &title, const QString &artist)
{
    QUrl url(base + QStringLiteral("/release"));
    const QString lucene = QStringLiteral("release:%1 AND artist:%2")
                               .arg(phrase(stripBrackets(title)), phrase(stripBrackets(artist)));
    // Fully percent-encoded by hand: QUrlQuery leaves "+" literal, and
    // the server reads a literal "+" as a space ("F*CK LOVE 3+" then
    // finds nothing).
    url.setQuery(QStringLiteral("query=") + QString::fromLatin1(QUrl::toPercentEncoding(lucene))
                     + QStringLiteral("&fmt=json&limit=50"),
                 QUrl::StrictMode);
    return url;
}

QList<int> pickLayout(const QJsonObject &releaseSearch, const QString &title,
                      const QString &artist, int trackCount)
{
    const QString wantTitle = normalize(title);
    const QString wantArtist = normalize(artist);
    if (wantTitle.isEmpty() || wantArtist.isEmpty() || trackCount < 2)
        return {};

    QHash<QString, int> votes; // "13,13" -> releases with that split
    QHash<QString, QList<int>> splits;
    for (const QJsonValue &value : releaseSearch.value(QStringLiteral("releases")).toArray()) {
        const QJsonObject release = value.toObject();
        if (normalize(release.value(QStringLiteral("title")).toString()) != wantTitle)
            continue;
        const QJsonArray credit = release.value(QStringLiteral("artist-credit")).toArray();
        const QString firstArtist = credit.isEmpty() ? QString()
            : credit.first().toObject().value(QStringLiteral("name")).toString();
        if (normalize(creditName(credit)) != wantArtist && normalize(firstArtist) != wantArtist)
            continue;
        QList<int> split;
        int total = 0;
        bool valid = true;
        for (const QJsonValue &m : release.value(QStringLiteral("media")).toArray()) {
            const int count = m.toObject().value(QStringLiteral("track-count")).toInt();
            if (count <= 0) {
                valid = false;
                break;
            }
            split.append(count);
            total += count;
        }
        if (!valid || split.isEmpty() || total != trackCount)
            continue;
        QStringList key;
        for (int n : std::as_const(split))
            key.append(QString::number(n));
        const QString k = key.join(QLatin1Char(','));
        ++votes[k];
        splits.insert(k, split);
    }

    int matches = 0;
    for (auto it = votes.cbegin(); it != votes.cend(); ++it)
        matches += it.value();
    QString best;
    int bestVotes = 0;
    for (auto it = votes.cbegin(); it != votes.cend(); ++it) {
        if (it.value() > bestVotes || (it.value() == bestVotes && it.key() < best)) {
            best = it.key();
            bestVotes = it.value();
        }
    }
    // Two agreeing editions, or the only edition there is (digital-only
    // releases usually have exactly one MusicBrainz release).
    if (best.isEmpty() || splits.value(best).size() < 2 || (bestVotes < 2 && matches != 1))
        return {};
    for (auto it = votes.cbegin(); it != votes.cend(); ++it) {
        if (it.key() != best && splits.value(it.key()).size() >= 2 && it.value() * 2 > bestVotes)
            return {}; // another multi-disc split is too close to call
    }
    return splits.value(best);
}

} // namespace vb::ytmusic::discs
