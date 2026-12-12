#include "mediainfo.h"

#include <QFileInfo>
#include <QString>

#ifdef HAVE_MEDIAINFO
#include <MediaInfo/MediaInfo.h>

#include <cstring>
#include <string>
#endif

namespace {

#ifdef HAVE_MEDIAINFO

MediaInfoLib::String mediaString(const char *ascii)
{
#if defined(UNICODE) || defined(_UNICODE)
    return std::wstring(ascii, ascii + std::strlen(ascii));
#else
    return std::string(ascii);
#endif
}

MediaInfoLib::String mediaPath(const QString &path)
{
#if defined(UNICODE) || defined(_UNICODE)
    return path.toStdWString();
#else
    return path.toStdString();
#endif
}

QString fromMediaInfo(const MediaInfoLib::String &text)
{
#if defined(UNICODE) || defined(_UNICODE)
    return QString::fromWCharArray(text.c_str(), int(text.size()));
#else
    return QString::fromStdString(text);
#endif
}

QString field(MediaInfoLib::MediaInfo &info, MediaInfoLib::stream_t stream,
              const char *name)
{
    return fromMediaInfo(info.Get(stream, 0, mediaString(name))).trimmed();
}

double numberField(MediaInfoLib::MediaInfo &info, MediaInfoLib::stream_t stream,
                   const char *name)
{
    bool ok = false;
    const double value = field(info, stream, name).toDouble(&ok);
    return ok ? value : 0;
}

// MediaInfo's date tags are often full dates (2019-05-17). The preview shows
// a year, so take the leading four digits only when they are a real year.
QString yearField(MediaInfoLib::MediaInfo &info)
{
    QString value = field(info, MediaInfoLib::Stream_General, "Year");
    if (value.isEmpty())
        value = field(info, MediaInfoLib::Stream_General, "Recorded_Date");
    if (value.isEmpty())
        value = field(info, MediaInfoLib::Stream_General, "Released_Date");
    int digits = 0;
    while (digits < value.size() && digits < 4 && value.at(digits).isDigit())
        ++digits;
    if (digits == 4 && (value.size() == 4 || !value.at(4).isDigit()))
        return value.left(4);
    return value;
}

#endif

} // namespace

bool mediaInfoAvailable()
{
#ifdef HAVE_MEDIAINFO
    return true;
#else
    return false;
#endif
}

bool mediaFactsForPath(const QString &path, MediaFacts *facts)
{
    if (facts == nullptr || path.isEmpty())
        return false;
    *facts = MediaFacts{};
#ifdef HAVE_MEDIAINFO
    // Never let a FIFO, socket or device node stall the metadata lane.
    if (!QFileInfo(path).isFile())
        return false;
    MediaInfoLib::MediaInfo info;
    // The preview only needs the header-level technical facts. This keeps a
    // large container from being fully scanned just to select a row.
    info.Option(mediaString("ParseSpeed"), mediaString("0.5"));
    info.Option(mediaString("File_TestContinuousFileNames"), mediaString("0"));
    if (info.Open(mediaPath(path)) == 0)
        return false;

    facts->container = field(info, MediaInfoLib::Stream_General, "Format");
    facts->format = facts->container;
    const QString imageFormat = field(info, MediaInfoLib::Stream_Image, "Format");
    facts->video = field(info, MediaInfoLib::Stream_Video, "Format");
    facts->audio = field(info, MediaInfoLib::Stream_Audio, "Format");
    facts->artist = field(info, MediaInfoLib::Stream_General, "Performer");
    facts->title = field(info, MediaInfoLib::Stream_General, "Title");
    facts->album = field(info, MediaInfoLib::Stream_General, "Album");
    facts->year = yearField(info);
    facts->description = field(info, MediaInfoLib::Stream_General, "Description");
    if (!facts->video.isEmpty())
        facts->kind = QStringLiteral("video");
    else if (!facts->audio.isEmpty())
        facts->kind = QStringLiteral("audio");
    if (facts->format.isEmpty()) {
        if (!imageFormat.isEmpty())
            facts->format = imageFormat;
        else if (!facts->video.isEmpty())
            facts->format = facts->video;
        else if (!facts->audio.isEmpty())
            facts->format = facts->audio;
    }

    double duration = numberField(info, MediaInfoLib::Stream_General, "Duration");
    if (duration <= 0) duration = numberField(info, MediaInfoLib::Stream_Video, "Duration");
    if (duration <= 0) duration = numberField(info, MediaInfoLib::Stream_Audio, "Duration");
    // MediaInfoLib's numeric Duration is milliseconds (the CLI JSON output
    // renders it in seconds), so keep it as-is here.
    facts->durationMs = qRound64(duration);

    int width = qRound(numberField(info, MediaInfoLib::Stream_Video, "Width"));
    int height = qRound(numberField(info, MediaInfoLib::Stream_Video, "Height"));
    if (width <= 0 || height <= 0) {
        width = qRound(numberField(info, MediaInfoLib::Stream_Image, "Width"));
        height = qRound(numberField(info, MediaInfoLib::Stream_Image, "Height"));
    }
    facts->width = width > 0 ? width : 0;
    facts->height = height > 0 ? height : 0;
    // An audio file with cover art has width/height too; the audio decision
    // above already owns that case. Only an otherwise unclassified file with
    // image evidence becomes an image.
    if (facts->kind.isEmpty()
        && (!imageFormat.isEmpty() || (facts->width > 0 && facts->height > 0)))
        facts->kind = QStringLiteral("image");

    facts->channels = qRound(numberField(info, MediaInfoLib::Stream_Audio, "Channels"));
    facts->sampleRate = qRound(numberField(info, MediaInfoLib::Stream_Audio, "SamplingRate"));
    facts->frameRate = numberField(info, MediaInfoLib::Stream_Video, "FrameRate");
    // The video stream's own bitrate is the bandwidth; OverallBitRate above
    // stays the file-wide Bitrate row.
    facts->streamBitRate = qRound64(numberField(info, MediaInfoLib::Stream_Video, "BitRate"));

    double bitRate = numberField(info, MediaInfoLib::Stream_General, "OverallBitRate");
    if (bitRate <= 0) bitRate = numberField(info, MediaInfoLib::Stream_Video, "BitRate");
    if (bitRate <= 0) bitRate = numberField(info, MediaInfoLib::Stream_Audio, "BitRate");
    facts->bitRate = qRound64(bitRate);

    if (facts->container.isEmpty() && facts->format.isEmpty()
        && facts->video.isEmpty() && facts->audio.isEmpty()
        && facts->kind.isEmpty() && facts->artist.isEmpty() && facts->title.isEmpty()
        && facts->album.isEmpty() && facts->year.isEmpty()
        && facts->description.isEmpty() && facts->durationMs <= 0 && facts->width <= 0
        && facts->bitRate <= 0 && facts->streamBitRate <= 0)
        return false;
    facts->valid = true;
    return true;
#else
    Q_UNUSED(path)
    return false;
#endif
}
