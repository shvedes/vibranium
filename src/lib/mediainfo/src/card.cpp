#include <vb/mediainfo/card.h>

#include <sys/stat.h>

#include <cstring>
#include <string>
#include <string_view>

#ifdef HAVE_MEDIAINFO
#include <MediaInfo/MediaInfo.h>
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

MediaInfoLib::String mediaPath(const std::string &path)
{
#if defined(UNICODE) || defined(_UNICODE)
    std::wstring out;
    out.reserve(path.size());
    std::size_t i = 0;
    while (i < path.size()) {
        const unsigned char lead = static_cast<unsigned char>(path[i]);
        char32_t cp = 0xFFFD;
        std::size_t n = 1;
        if (lead < 0x80) {
            cp = lead;
        } else if ((lead & 0xE0) == 0xC0 && i + 1 < path.size()) {
            cp = ((lead & 0x1F) << 6) | (static_cast<unsigned char>(path[i + 1]) & 0x3F);
            n = 2;
        } else if ((lead & 0xF0) == 0xE0 && i + 2 < path.size()) {
            cp = ((lead & 0x0F) << 12)
                | ((static_cast<unsigned char>(path[i + 1]) & 0x3F) << 6)
                | (static_cast<unsigned char>(path[i + 2]) & 0x3F);
            n = 3;
        } else if ((lead & 0xF8) == 0xF0 && i + 3 < path.size()) {
            cp = ((lead & 0x07) << 18)
                | ((static_cast<unsigned char>(path[i + 1]) & 0x3F) << 12)
                | ((static_cast<unsigned char>(path[i + 2]) & 0x3F) << 6)
                | (static_cast<unsigned char>(path[i + 3]) & 0x3F);
            n = 4;
        }
        if (cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF))
            cp = 0xFFFD;
        out.push_back(static_cast<wchar_t>(cp));
        i += n;
    }
    return out;
#else
    return path;
#endif
}

void appendUtf8(std::string &out, char32_t cp)
{
    if (cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF))
        cp = 0xFFFD;
    if (cp < 0x80) {
        out.push_back(static_cast<char>(cp));
    } else if (cp < 0x800) {
        out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp < 0x10000) {
        out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else {
        out.push_back(static_cast<char>(0xF0 | (cp >> 18)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    }
}

std::string toUtf8(const MediaInfoLib::String &text)
{
#if defined(UNICODE) || defined(_UNICODE)
    std::string out;
    out.reserve(text.size());
    std::size_t next = 0;
    while (next < text.size()) {
        char32_t cp = static_cast<char32_t>(static_cast<unsigned long>(text[next++]));
        if (sizeof(wchar_t) == 2 && cp >= 0xD800 && cp <= 0xDBFF && next < text.size()) {
            const char32_t low = static_cast<char32_t>(static_cast<unsigned long>(text[next]));
            if (low >= 0xDC00 && low <= 0xDFFF) {
                cp = 0x10000 + ((cp - 0xD800) << 10) + (low - 0xDC00);
                next++;
            }
        }
        appendUtf8(out, cp);
    }
    return out;
#else
    return text;
#endif
}

#endif

} // namespace

bool mediaInfoTextDump(const std::string &path, std::string *dump, std::size_t maxBytes)
{
    if (dump == nullptr || path.empty())
        return false;
    dump->clear();
#ifdef HAVE_MEDIAINFO
    struct stat st {};
    if (::stat(path.c_str(), &st) != 0 || !S_ISREG(st.st_mode))
        return false;
    MediaInfoLib::MediaInfo info;
    info.Option(mediaString("ParseSpeed"), mediaString("0.5"));
    info.Option(mediaString("File_TestContinuousFileNames"), mediaString("0"));
    if (info.Open(mediaPath(path)) == 0)
        return false;
    std::string text = toUtf8(info.Inform());
    if (text.size() > maxBytes)
        text.resize(maxBytes);
    *dump = std::move(text);
    return true;
#else
    (void)maxBytes;
    return false;
#endif
}

} // namespace vb::mediainfo
