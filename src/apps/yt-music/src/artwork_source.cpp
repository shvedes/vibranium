// Artwork identity: pure URL normalization for the artwork cache key
// (see ArtworkSource in artwork.h). Kept separate from artwork.cpp so it
// is unit-testable without the image library.

#include "artwork.h"

#include <QUrl>

namespace vb::ytmusic {
namespace {

constexpr int kSmallClassMaxEdge = 320;

bool googleImageHost(const QString &host)
{
    return host.endsWith(QLatin1String(".googleusercontent.com")) || host.endsWith(QLatin1String(".ggpht.com"));
}

} // namespace

ArtworkSource artworkSource(const QString &url, int tierEdge)
{
    ArtworkSource source;
    source.large = tierEdge > kSmallClassMaxEdge;
    const QString sizeClass = source.large ? QStringLiteral("|L") : QStringLiteral("|S");
    const QUrl parsed(url, QUrl::StrictMode);
    const QString host = parsed.host().toLower();
    if (googleImageHost(host) && parsed.query().isEmpty()) {
        // ".../<image id>=w120-h120-l90-rj" -> ".../<image id>"; the same
        // path is served by yt3.ggpht.com and yt3.googleusercontent.com.
        QString path = parsed.path();
        const qsizetype eq = path.lastIndexOf(QLatin1Char('='));
        if (eq > path.lastIndexOf(QLatin1Char('/')))
            path.truncate(eq);
        source.identity = QStringLiteral("gimg:") + path + sizeClass;
        // Aspect-preserving fit (no crop flag), JPEG, standard sizes.
        source.fetchUrl = parsed.scheme() + QStringLiteral("://") + host + path
            + (source.large ? QStringLiteral("=w1200-h1200-l90-rj") : QStringLiteral("=w320-h320-l90-rj"));
        return source;
    }
    if (host == QLatin1String("i.ytimg.com") || host.endsWith(QLatin1String(".ytimg.com"))) {
        // /vi/<video>/<variant>.jpg and /pl_c/<playlist>/<name>.jpg: the
        // query (crop/size + signature) changes per response; the path
        // names the image.
        source.identity = QStringLiteral("ytimg:") + parsed.path() + sizeClass;
        source.fetchUrl = url;
        return source;
    }
    source.identity = url;
    source.fetchUrl = url;
    return source;
}

} // namespace vb::ytmusic
