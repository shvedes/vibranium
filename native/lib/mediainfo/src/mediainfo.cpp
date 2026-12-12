#include <vb/mediainfo/mediainfo.h>

#include <QFileInfo>
#include <QString>

#ifdef HAVE_MEDIAINFO
#include <MediaInfo/MediaInfo.h>

#include <cstring>
#include <string>
#endif

namespace vb::mediainfo {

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

bool available()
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
    facts->albumArtist = field(info, MediaInfoLib::Stream_General, "Album_Performer");
    facts->composer = field(info, MediaInfoLib::Stream_General, "Composer");
    facts->genre = field(info, MediaInfoLib::Stream_General, "Genre");
    // The General "Track" field is the track name; the number lives in
    // Track_Position/Track_Total.
    {
        const QString position = field(info, MediaInfoLib::Stream_General, "Track_Position");
        const QString total = field(info, MediaInfoLib::Stream_General, "Track_Total");
        facts->track = position != total && !total.isEmpty()
            ? position + QLatin1Char('/') + total : position;
    }
    facts->disc = field(info, MediaInfoLib::Stream_General, "Part");
    if (facts->disc.isEmpty()) {
        const QString position = field(info, MediaInfoLib::Stream_General, "Part_Position");
        const QString total = field(info, MediaInfoLib::Stream_General, "Part_Total");
        facts->disc = position != total && !total.isEmpty()
            ? position + QLatin1Char('/') + total : position;
    }
    facts->encoder = field(info, MediaInfoLib::Stream_General, "EncodedBy");
    if (facts->encoder.isEmpty())
        facts->encoder = field(info, MediaInfoLib::Stream_General, "WritingApplication");
    facts->comment = field(info, MediaInfoLib::Stream_General, "Comment");
    facts->copyright = field(info, MediaInfoLib::Stream_General, "Copyright");
    facts->channelLayout = field(info, MediaInfoLib::Stream_Audio, "ChannelLayout");
    facts->codecProfile = field(info, MediaInfoLib::Stream_Video, "Profile");
    facts->scanType = field(info, MediaInfoLib::Stream_Video, "ScanType");
    facts->hdrFormat = field(info, MediaInfoLib::Stream_Video, "HDR_Format");
    facts->colorPrimaries = field(info, MediaInfoLib::Stream_Video, "ColorPrimaries");
    facts->colorTransfer = field(info, MediaInfoLib::Stream_Video, "TransferCharacteristics");
    facts->colorSpace = field(info, MediaInfoLib::Stream_Image, "ColorSpace");
    if (facts->colorSpace.isEmpty())
        facts->colorSpace = field(info, MediaInfoLib::Stream_Video, "ColorSpace");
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
    facts->audioBitDepth = qRound(numberField(info, MediaInfoLib::Stream_Audio, "BitDepth"));
    facts->videoBitDepth = qRound(numberField(info, MediaInfoLib::Stream_Video, "BitDepth"));
    facts->imageBitDepth = qRound(numberField(info, MediaInfoLib::Stream_Image, "BitDepth"));
    facts->frameRate = numberField(info, MediaInfoLib::Stream_Video, "FrameRate");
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

bool mediaInfoFullJson(const QString &path, QByteArray *json, qsizetype maxBytes)
{
    if (json == nullptr || path.isEmpty())
        return false;
    json->clear();
#ifdef HAVE_MEDIAINFO
    if (!QFileInfo(path).isFile())
        return false;
    MediaInfoLib::MediaInfo info;
    // The library spelling of the CLI's `--Full --Output=JSON`: complete
    // field set, JSON Inform template. This is the detailed dump, so no
    // ParseSpeed reduction — the caller asks for it explicitly, off the
    // playback path.
    info.Option(mediaString("Complete"), mediaString("1"));
    info.Option(mediaString("Inform"), mediaString("JSON"));
    info.Option(mediaString("File_TestContinuousFileNames"), mediaString("0"));
    if (info.Open(mediaPath(path)) == 0)
        return false;
    const QByteArray document = fromMediaInfo(info.Inform()).toUtf8();
    if (document.isEmpty() || document.size() > maxBytes)
        return false;
    *json = document;
    return true;
#else
    Q_UNUSED(maxBytes)
    return false;
#endif
}

} // namespace vb::mediainfo
