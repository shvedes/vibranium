#include "core/text.h"

#include <charconv>

namespace vb::text {
namespace {

// Decodes one code point starting at s[i]; malformed bytes decode as
// themselves so callers never stall.
uint32_t decodeAt(std::string_view s, std::size_t i, std::size_t *len)
{
    const unsigned char c0 = static_cast<unsigned char>(s[i]);
    if (c0 < 0x80) {
        *len = 1;
        return c0;
    }
    int extra = 0;
    uint32_t cp = 0;
    if ((c0 & 0xE0) == 0xC0) {
        extra = 1;
        cp = c0 & 0x1F;
    } else if ((c0 & 0xF0) == 0xE0) {
        extra = 2;
        cp = c0 & 0x0F;
    } else if ((c0 & 0xF8) == 0xF0) {
        extra = 3;
        cp = c0 & 0x07;
    } else {
        *len = 1;
        return c0;
    }
    if (i + static_cast<std::size_t>(extra) >= s.size()) {
        *len = 1;
        return c0;
    }
    for (int k = 1; k <= extra; k++) {
        const unsigned char c = static_cast<unsigned char>(s[i + static_cast<std::size_t>(k)]);
        if ((c & 0xC0) != 0x80) {
            *len = 1;
            return c0;
        }
        cp = (cp << 6) | (c & 0x3F);
    }
    *len = static_cast<std::size_t>(extra) + 1;
    return cp;
}

// Code point ending at s[end-1].
uint32_t decodeBefore(std::string_view s, std::size_t end, std::size_t *len)
{
    std::size_t start = end - 1;
    int back = 0;
    while (start > 0 && back < 3 && (static_cast<unsigned char>(s[start]) & 0xC0) == 0x80) {
        start--;
        back++;
    }
    std::size_t got = 0;
    const uint32_t cp = decodeAt(s, start, &got);
    if (start + got != end) {
        *len = 1;
        return static_cast<unsigned char>(s[end - 1]);
    }
    *len = got;
    return cp;
}

template <typename Pred>
std::string trimWith(std::string_view s, Pred isSpace, bool left, bool right)
{
    std::size_t begin = 0;
    std::size_t end = s.size();
    if (left) {
        while (begin < end) {
            std::size_t len = 0;
            const uint32_t cp = decodeAt(s, begin, &len);
            if (!isSpace(cp))
                break;
            begin += len;
        }
    }
    if (right) {
        while (end > begin) {
            std::size_t len = 0;
            const uint32_t cp = decodeBefore(s, end, &len);
            if (!isSpace(cp))
                break;
            end -= len;
        }
    }
    return std::string(s.substr(begin, end - begin));
}

} // namespace

bool isSpaceCodePoint(uint32_t cp)
{
    if (cp == 0x20 || (cp >= 0x09 && cp <= 0x0D))
        return true;
    if (cp < 0x85)
        return false;
    return cp == 0x85 || cp == 0xA0 || cp == 0x1680 || (cp >= 0x2000 && cp <= 0x200A) || cp == 0x2028
        || cp == 0x2029 || cp == 0x202F || cp == 0x205F || cp == 0x3000;
}

std::string trimmed(std::string_view s)
{
    return trimWith(s, isSpaceCodePoint, true, true);
}

std::string trimmedLeft(std::string_view s)
{
    return trimWith(s, isSpaceCodePoint, true, false);
}

std::string leadingSpace(std::string_view s)
{
    const std::string rest = trimmedLeft(s);
    return std::string(s.substr(0, s.size() - rest.size()));
}

std::string trimmedJs(std::string_view s)
{
    return trimWith(s, [](uint32_t cp) { return isSpaceCodePoint(cp) || cp == 0xFEFF; }, true, true);
}

std::string toLower(std::string_view s)
{
    std::string out(s);
    for (char &c : out) {
        if (c >= 'A' && c <= 'Z')
            c = static_cast<char>(c - 'A' + 'a');
    }
    return out;
}

std::string toUpper(std::string_view s)
{
    std::string out(s);
    for (char &c : out) {
        if (c >= 'a' && c <= 'z')
            c = static_cast<char>(c - 'a' + 'A');
    }
    return out;
}

std::vector<std::string> split(std::string_view s, char sep)
{
    std::vector<std::string> out;
    std::size_t start = 0;
    for (;;) {
        const std::size_t at = s.find(sep, start);
        if (at == std::string_view::npos) {
            out.emplace_back(s.substr(start));
            break;
        }
        out.emplace_back(s.substr(start, at - start));
        start = at + 1;
    }
    return out;
}

std::string join(const std::vector<std::string> &parts, std::string_view sep)
{
    std::string out;
    for (std::size_t i = 0; i < parts.size(); i++) {
        if (i > 0)
            out += sep;
        out += parts[i];
    }
    return out;
}

std::string replaceAll(std::string_view s, std::string_view from, std::string_view to)
{
    if (from.empty())
        return std::string(s);
    std::string out;
    std::size_t start = 0;
    for (;;) {
        const std::size_t at = s.find(from, start);
        if (at == std::string_view::npos) {
            out += s.substr(start);
            break;
        }
        out += s.substr(start, at - start);
        out += to;
        start = at + from.size();
    }
    return out;
}

std::string repeat(std::string_view s, int count)
{
    std::string out;
    for (int i = 0; i < count; i++)
        out += s;
    return out;
}

bool contains(std::string_view s, std::string_view needle)
{
    return s.find(needle) != std::string_view::npos;
}

bool contains(std::string_view s, char needle)
{
    return s.find(needle) != std::string_view::npos;
}

int count(std::string_view s, char needle)
{
    int n = 0;
    for (const char c : s) {
        if (c == needle)
            n++;
    }
    return n;
}

bool parseIntPrefix(std::string_view raw, int *out)
{
    const std::string s = trimmed(raw);
    std::size_t i = 0;
    bool negative = false;
    if (i < s.size() && (s[i] == '+' || s[i] == '-')) {
        negative = s[i] == '-';
        i++;
    }
    long value = 0;
    bool any = false;
    while (i < s.size() && isAsciiDigit(s[i])) {
        if (value < 100000000000L)
            value = value * 10 + (s[i] - '0');
        any = true;
        i++;
    }
    if (!any)
        return false;
    *out = negative ? -static_cast<int>(value) : static_cast<int>(value);
    return true;
}

bool parseUnsigned(std::string_view s, uint64_t *out)
{
    if (s.empty())
        return false;
    uint64_t value = 0;
    const auto res = std::from_chars(s.data(), s.data() + s.size(), value);
    if (res.ec != std::errc() || res.ptr != s.data() + s.size())
        return false;
    *out = value;
    return true;
}

std::vector<char16_t> utf16Units(std::string_view s)
{
    std::vector<char16_t> out;
    out.reserve(s.size());
    std::size_t i = 0;
    while (i < s.size()) {
        std::size_t len = 0;
        const uint32_t cp = decodeAt(s, i, &len);
        i += len;
        if (cp >= 0x10000) {
            const uint32_t v = cp - 0x10000;
            out.push_back(static_cast<char16_t>(0xD800 + (v >> 10)));
            out.push_back(static_cast<char16_t>(0xDC00 + (v & 0x3FF)));
        } else {
            out.push_back(static_cast<char16_t>(cp));
        }
    }
    return out;
}

std::string fnvHash8(std::string_view s)
{
    uint32_t hash = 0x811c9dc5u;
    for (const char16_t unit : utf16Units(s)) {
        hash ^= unit;
        hash *= 0x01000193u;
    }
    char buf[9];
    static const char digits[] = "0123456789abcdef";
    for (int i = 7; i >= 0; i--) {
        buf[i] = digits[hash & 0xF];
        hash >>= 4;
    }
    buf[8] = '\0';
    return std::string(buf, 8);
}

bool globMatch(std::string_view pattern, std::string_view text)
{
    std::size_t p = 0;
    std::size_t t = 0;
    std::size_t starP = std::string_view::npos;
    std::size_t starT = 0;
    while (t < text.size()) {
        if (p < pattern.size() && (pattern[p] == '?' || pattern[p] == text[t])) {
            p++;
            t++;
        } else if (p < pattern.size() && pattern[p] == '*') {
            starP = p++;
            starT = t;
        } else if (starP != std::string_view::npos) {
            p = starP + 1;
            t = ++starT;
        } else {
            return false;
        }
    }
    while (p < pattern.size() && pattern[p] == '*')
        p++;
    return p == pattern.size();
}

std::string hex(const unsigned char *data, std::size_t len)
{
    static const char digits[] = "0123456789abcdef";
    std::string out;
    out.reserve(len * 2);
    for (std::size_t i = 0; i < len; i++) {
        out += digits[data[i] >> 4];
        out += digits[data[i] & 0xF];
    }
    return out;
}

} // namespace vb::text
