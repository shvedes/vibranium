#pragma once

// Font discovery and the effective UI font.

#include <string>
#include <vector>

namespace vb::fonts {

// One face as the FontPicker fc-list collapse sees it: the first
// element of the comma-separated family/style lists, an empty style
// read as Regular, the numeric fontconfig spacing (100 mono, 90 dual,
// 0 unknown; -1 marks a publication entry that carried no spacing).
struct Face {
    std::string family;
    std::string style;
    int spacing = 0;
};

// Linked fontconfig; empty when no configuration can be loaded.
// Deduplicated and sorted.
std::vector<Face> scan();

// SystemFont.applyIni: gtk-font-name anywhere on a line, one leading
// and one trailing quote of either kind stripped.
std::string gtkFontName(const std::string &iniText);

// SystemFont._parse: "<family> <size>", size rounded, 11 when absent.
void parseFontString(const std::string &raw, std::string *family, int *pointSize);

} // namespace vb::fonts
