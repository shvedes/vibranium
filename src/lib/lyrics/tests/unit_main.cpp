#include <vb/lyrics/lyrics.h>

#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>

#include <cmath>
#include <iostream>

static int failures = 0;
static int checks = 0;

#define CHECK(cond, msg)                                                                                              \
    do {                                                                                                              \
        ++checks;                                                                                                     \
        if (!(cond)) {                                                                                                \
            ++failures;                                                                                               \
            std::cerr << "FAIL: " << msg << " (" << __FILE__ << ":" << __LINE__ << ")\n";                             \
        }                                                                                                             \
    } while (0)

static bool near(double a, double b)
{
    return std::fabs(a - b) < 0.001;
}

static void testLyricsPure()
{
    const QList<vb::lyrics::Line> lines = vb::lyrics::parseLrc(QStringLiteral(
        "[offset:-500]\n[ar:Someone]\n[00:01.00][00:10.00]Repeated line\n"
        "[00:02.50]<00:02.60>Word timed\n[00:03.00]\nplain row\n"));
    CHECK(lines.size() == 3, "lrc line count");
    if (lines.size() == 3) {
        CHECK(near(lines.at(0).t, 0.5), "lrc offset applied");
        CHECK(lines.at(0).x == QLatin1String("Repeated line"), "lrc words");
        CHECK(near(lines.at(1).t, 2.0), "lrc second stamp");
        CHECK(lines.at(1).x == QLatin1String("Word timed"), "lrc word stamps stripped");
    }
    // Global offset: a late [offset:] shifts earlier lines too.
    const QList<vb::lyrics::Line> lateOffset = vb::lyrics::parseLrc(QStringLiteral(
        "[00:02.00]early line\n[offset:-1000]\n[00:05.00]late line\n"));
    CHECK(lateOffset.size() == 2 && near(lateOffset.at(0).t, 1.0) && near(lateOffset.at(1).t, 4.0),
          "lrc offset applies globally regardless of position");

    const QStringList plain = vb::lyrics::parsePlain(QStringLiteral(" one \n\ntwo\n"));
    CHECK(plain == QStringList({QStringLiteral("one"), QStringLiteral("two")}), "plain lines");

    const QStringList spotify = vb::lyrics::parsePlain(QStringLiteral(
        "[ti:nee-nah] / [ar:21 Savage] / [by:Spotiflac] / / I took a ballerina down / "
        "She rode out in a coupe / Averaging two K a show"));
    CHECK(spotify.size() == 3, "spotify slash-joined lines split");
    if (spotify.size() == 3) {
        CHECK(spotify.at(0) == QLatin1String("I took a ballerina down"), "spotify headers dropped");
        CHECK(spotify.at(2) == QLatin1String("Averaging two K a show"), "spotify last line");
    }
    const QStringList headed = vb::lyrics::parsePlain(QStringLiteral(
        "[ti:Song]\n[ar:Artist]\n[Verse]\nfirst line /\nsecond line"));
    CHECK(headed.size() == 3 && headed.at(0) == QLatin1String("[Verse]"),
          "header rows dropped, section row kept");
    CHECK(headed.size() == 3 && headed.at(1) == QLatin1String("first line"),
          "trailing slash separator trimmed");

    const auto classified = vb::lyrics::classify(QStringLiteral("just\nwords"));
    CHECK(classified.has_value() && !classified->synced, "classify plain");
    CHECK(!vb::lyrics::classify(QStringLiteral("  \n")).has_value(), "classify empty");

    const QJsonArray payload = QJsonDocument::fromJson(
                                   QStringLiteral("[{\"syncedLyrics\":\"[00:01.00]Synced\",\"plainLyrics\":\"Plain\","
                                                  "\"duration\":200},{\"plainLyrics\":\"Only plain\",\"duration\":10}]")
                                       .toUtf8())
                                   .array();
    const auto picked = vb::lyrics::fromLrcLibPayload(payload, 200);
    CHECK(picked.has_value() && picked->synced, "lrclib prefers synced");
    const auto pickedShort = vb::lyrics::fromLrcLibPayload(payload, 11);
    CHECK(pickedShort.has_value(), "lrclib picks something");

    QJsonObject tags;
    tags.insert(QStringLiteral("UNSYNCEDLYRICS"), QStringLiteral("embedded words"));
    CHECK(vb::lyrics::embeddedFromTags(tags) == QLatin1String("embedded words"), "embedded tag scan");
}

int main()
{
    testLyricsPure();
    std::cout << "lyrics-unit: " << checks << " checks, " << failures << " failures\n";
    return failures == 0 ? 0 : 1;
}
