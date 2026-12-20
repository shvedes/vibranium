#include "domains/misc/fonts.h"

#include "core/text.h"

#include <algorithm>
#include <cstdlib>
#include <fontconfig/fontconfig.h>
#include <set>
#include <tuple>

namespace vb::fonts {
namespace {

std::string firstOfList(const char *raw)
{
    const std::string s = raw != nullptr ? raw : "";
    const std::size_t comma = s.find(',');
    return text::trimmed(comma == std::string::npos ? s : s.substr(0, comma));
}

bool isBlank(char c)
{
    return c == ' ' || c == '\t';
}

} // namespace

std::vector<Face> scan()
{
    std::vector<Face> faces;
    // An empty pattern with no object set lists every font with all
    // properties.
    FcConfig *config = FcInitLoadConfigAndFonts();
    if (config == nullptr)
        return faces;
    FcPattern *pattern = FcPatternCreate();
    if (pattern == nullptr) {
        FcConfigDestroy(config);
        return faces;
    }
    FcFontSet *set = FcFontList(config, pattern, nullptr);
    std::set<std::tuple<std::string, std::string, int>> seen;
    if (set != nullptr && set->fonts != nullptr) {
        for (int i = 0; i < set->nfont; i++) {
            FcChar8 *familyRaw = nullptr;
            if (FcPatternGetString(set->fonts[i], "family", 0, &familyRaw) != FcResultMatch || familyRaw == nullptr)
                continue;
            const std::string family = firstOfList(reinterpret_cast<const char *>(familyRaw));
            if (family.empty())
                continue;
            FcChar8 *styleRaw = nullptr;
            std::string style;
            if (FcPatternGetString(set->fonts[i], "style", 0, &styleRaw) == FcResultMatch && styleRaw != nullptr)
                style = firstOfList(reinterpret_cast<const char *>(styleRaw));
            if (style.empty())
                style = "Regular";
            int spacing = 0;
            if (FcPatternGetInteger(set->fonts[i], "spacing", 0, &spacing) != FcResultMatch)
                spacing = 0;
            if (seen.emplace(family, style, spacing).second)
                faces.push_back(Face{family, style, spacing});
        }
    }
    if (set != nullptr)
        FcFontSetDestroy(set);
    FcPatternDestroy(pattern);
    FcConfigDestroy(config);
    std::sort(faces.begin(), faces.end(), [](const Face &a, const Face &b) {
        return std::tie(a.family, a.style, a.spacing) < std::tie(b.family, b.style, b.spacing);
    });
    return faces;
}

std::string gtkFontName(const std::string &iniText)
{
    static const std::string kKey = "gtk-font-name";
    for (const std::string &line : text::split(iniText, '\n')) {
        const std::size_t keyAt = line.find(kKey);
        if (keyAt == std::string::npos)
            continue;
        std::size_t i = keyAt + kKey.size();
        while (i < line.size() && isBlank(line[i]))
            i++;
        if (i >= line.size() || line[i] != '=')
            continue;
        i++;
        while (i < line.size() && isBlank(line[i]))
            i++;
        std::string value = text::trimmed(std::string_view(line).substr(i));
        if (!value.empty() && (value.front() == '\'' || value.front() == '"'))
            value.erase(0, 1);
        if (!value.empty() && (value.back() == '\'' || value.back() == '"'))
            value.pop_back();
        value = text::trimmed(value);
        if (!value.empty())
            return value;
    }
    return std::string();
}

void parseFontString(const std::string &raw, std::string *family, int *pointSize)
{
    const std::string value = text::trimmed(raw);
    std::string fam = value;
    int size = 11;
    std::size_t split = std::string::npos;
    for (std::size_t i = value.size(); i > 0; i--) {
        const char c = value[i - 1];
        if (c == ' ' || (c >= 0x09 && c <= 0x0D)) {
            split = i - 1;
            break;
        }
    }
    if (split != std::string::npos && split > 0) {
        const std::string tailText = text::trimmed(std::string_view(value).substr(split + 1));
        // The JS pattern takes digits with an optional fraction only.
        bool numeric = !tailText.empty();
        for (const char c : tailText) {
            if (!(text::isAsciiDigit(c) || c == '.'))
                numeric = false;
        }
        char *end = nullptr;
        const double parsed = numeric ? std::strtod(tailText.c_str(), &end) : 0;
        const bool ok = numeric && end != nullptr && *end == '\0';
        if (ok && parsed > 0) {
            fam = text::trimmed(std::string_view(value).substr(0, split));
            size = static_cast<int>(parsed + 0.5);
            if (size <= 0)
                size = 11;
        }
    }
    *family = fam;
    *pointSize = size;
}

} // namespace vb::fonts
