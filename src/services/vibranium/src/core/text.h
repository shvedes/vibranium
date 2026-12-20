#pragma once

// String helpers with the semantics the ported algorithms rely on.
// Strings are UTF-8; whitespace and code-unit rules decode code points
// explicitly so trims and hashes agree with the JS/Qt originals for
// non-ASCII input. Case mapping and digit/letter classes are ASCII
// (non-ASCII bytes count as letters), which covers every catalog key,
// theme folder and Lua identifier the daemon handles.

#include <cstdint>
#include <string>
#include <string_view>
#include <vector>

namespace vb::text {

// Unicode White_Space as QChar::isSpace sees it.
bool isSpaceCodePoint(uint32_t cp);
// Trim Unicode whitespace from both ends (QString::trimmed).
std::string trimmed(std::string_view s);
std::string trimmedLeft(std::string_view s);
// The leading whitespace run itself.
std::string leadingSpace(std::string_view s);
// JS String.prototype.trim (adds U+FEFF to the whitespace set).
std::string trimmedJs(std::string_view s);

inline bool isAsciiDigit(char c) { return c >= '0' && c <= '9'; }
inline bool isAsciiAlpha(char c) { return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z'); }
// Letter/number with non-ASCII bytes counted as letters.
inline bool isWordish(char c)
{
    return isAsciiAlpha(c) || isAsciiDigit(c) || static_cast<unsigned char>(c) >= 0x80;
}

std::string toLower(std::string_view s);
std::string toUpper(std::string_view s);

// QString::split: "a\n" -> {"a", ""}; "" -> {""}.
std::vector<std::string> split(std::string_view s, char sep);
std::string join(const std::vector<std::string> &parts, std::string_view sep);
std::string replaceAll(std::string_view s, std::string_view from, std::string_view to);
std::string repeat(std::string_view s, int count);
bool contains(std::string_view s, std::string_view needle);
bool contains(std::string_view s, char needle);
int count(std::string_view s, char needle);

// JS parseInt prefix: optional sign then leading digits.
bool parseIntPrefix(std::string_view s, int *out);
// Plain decimal "123" -> true (no sign, no spaces).
bool parseUnsigned(std::string_view s, uint64_t *out);

// UTF-16 code units of a UTF-8 string (JS string length/iteration).
std::vector<char16_t> utf16Units(std::string_view s);
// FNV-1a 32-bit over UTF-16 code units, 8 lowercase hex digits.
std::string fnvHash8(std::string_view s);

// Shell-style whole-string glob (* and ? only).
bool globMatch(std::string_view pattern, std::string_view text);

std::string hex(const unsigned char *data, std::size_t len);

} // namespace vb::text
