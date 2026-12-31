#pragma once

#include <QString>
#include <string>

// Small pure helpers shared by the Vim engine translation units (motions,
// key dispatch, command line). Kept header-only so each unit compiles
// independently without an extra object or exported symbols.

namespace vimdetail {

// JavaScript's \s set over one UTF-16 code unit, the same rule the word
// counter uses. Surrogate halves are ordinary non-space units here, exactly
// as charAt-based scanning treated them.
inline bool isSpaceUnit(char16_t code)
{
    if (code == 32 || (code >= 9 && code <= 13))
        return true;
    return code == 0x00A0 || code == 0x1680
        || (code >= 0x2000 && code <= 0x200A)
        || code == 0x2028 || code == 0x2029 || code == 0x202F
        || code == 0x205F || code == 0x3000 || code == 0xFEFF;
}

inline bool isWordUnit(char16_t code)
{
    return (code >= 'A' && code <= 'Z') || (code >= 'a' && code <= 'z')
        || (code >= '0' && code <= '9') || code == '_';
}

inline bool startsWithDigitCountKey(const QString &key)
{
    return key.size() == 1 && key.at(0) >= QLatin1Char('1') && key.at(0) <= QLatin1Char('9');
}

// "a\r\nb" / "a\rb" -> "a\nb", the editor's one spelling of a newline.
inline QString normalizeNewlines(const QString &text)
{
    QString out;
    out.reserve(text.size());
    for (int i = 0, step = 1; i < text.size(); i += step) {
        step = 1;
        const QChar ch = text.at(i);
        if (ch == QLatin1Char('\r')) {
            out += QLatin1Char('\n');
            if (i + 1 < text.size() && text.at(i + 1) == QLatin1Char('\n'))
                step = 2;
        } else {
            out += ch;
        }
    }
    return out;
}

inline std::wstring toWideText(const QString &text)
{
    static_assert(sizeof(wchar_t) == 4, "wide regex path assumes 32-bit wchar_t (Linux)");
    std::wstring out;
    out.reserve(size_t(text.size()));
    for (int i = 0; i < text.size();) {
        char32_t cp = text.at(i).unicode();
        if (QChar::isHighSurrogate(text.at(i).unicode()) && i + 1 < text.size()
            && QChar::isLowSurrogate(text.at(i + 1).unicode())) {
            cp = QChar::surrogateToUcs4(text.at(i), text.at(i + 1));
            i += 2;
        } else {
            ++i;
        }
        out.push_back(wchar_t(cp));
    }
    return out;
}

inline QString fromWideText(const std::wstring &text)
{
    return QString::fromUcs4(reinterpret_cast<const char32_t *>(text.data()),
                             qsizetype(text.size()));
}

} // namespace vimdetail
