#include "domains/misc/cursor.h"

#include "core/env.h"
#include "core/fs.h"
#include "core/hyprland_ipc.h"
#include "core/text.h"

#include <algorithm>
#include <cstdint>
#include <cstdlib>
#include <dbus/dbus.h>
#include <gio/gio.h>
#include <set>

namespace vb::cursor {
namespace {

uint32_t readU32(const std::string &data, std::size_t offset)
{
    return static_cast<uint32_t>(static_cast<unsigned char>(data[offset]))
        | (static_cast<uint32_t>(static_cast<unsigned char>(data[offset + 1])) << 8)
        | (static_cast<uint32_t>(static_cast<unsigned char>(data[offset + 2])) << 16)
        | (static_cast<uint32_t>(static_cast<unsigned char>(data[offset + 3])) << 24);
}

// Little-endian TOC entries of type 0xfffd0002 (Xcursor image chunks);
// the subtype is the nominal size.
std::vector<int> xcursorSizes(const std::string &path)
{
    std::vector<int> sizes;
    const std::string data = fs::readFile(path);
    if (data.size() < 16 || data.compare(0, 4, "Xcur") != 0)
        return sizes;
    const uint32_t ntoc = readU32(data, 12);
    for (uint32_t i = 0; i < ntoc; i++) {
        const std::size_t entry = 16 + static_cast<std::size_t>(i) * 12;
        if (entry + 12 > data.size())
            break;
        const uint32_t type = readU32(data, entry);
        const int subtype = static_cast<int>(readU32(data, entry + 4));
        if (type == 0xfffd0002u && std::find(sizes.begin(), sizes.end(), subtype) == sizes.end())
            sizes.push_back(subtype);
    }
    std::sort(sizes.begin(), sizes.end());
    return sizes;
}

// First Name= in the exact [Icon Theme] section of cursor.theme, else
// index.theme; the folder name otherwise.
std::string displayName(const std::string &themeDir, const std::string &folder)
{
    std::string nameFile;
    if (fs::exists(themeDir + "/cursor.theme"))
        nameFile = themeDir + "/cursor.theme";
    else if (fs::exists(themeDir + "/index.theme"))
        nameFile = themeDir + "/index.theme";
    if (nameFile.empty())
        return folder;
    bool inSection = false;
    for (const std::string &line : text::split(fs::readFile(nameFile), '\n')) {
        if (line == "[Icon Theme]") {
            inSection = true;
        } else if (!line.empty() && line[0] == '[') {
            inSection = false;
        } else if (inSection && line.starts_with("Name=")) {
            const std::string name = line.substr(5);
            return name.empty() ? folder : name;
        }
    }
    return folder;
}

bool keyLine(const std::string &line, const std::string &key)
{
    return line.starts_with(key) && text::trimmed(std::string_view(line).substr(key.size())).starts_with("=");
}

std::vector<std::string> linesWithoutTrailingEmpty(const std::string &content)
{
    std::vector<std::string> lines = text::split(content, '\n');
    if (!lines.empty() && lines.back().empty())
        lines.pop_back();
    return lines;
}

// Replace every key line, else insert after the section header, else
// append the section; a missing file gets just the section and key.
bool iniUpsert(const std::string &file, const std::string &section, const std::string &key,
               const std::string &value)
{
    bool exists = false;
    const std::string content = fs::readFile(file, &exists);
    const std::string entry = key + "=" + value;
    if (!exists)
        return fs::writeAtomic(file, "[" + section + "]\n" + entry + "\n");
    std::vector<std::string> lines = linesWithoutTrailingEmpty(content);
    const std::string header = "[" + section + "]";
    bool hasKey = false;
    bool hasSection = false;
    for (const std::string &line : lines) {
        hasKey = hasKey || keyLine(line, key);
        hasSection = hasSection || line.starts_with(header);
    }
    if (hasKey) {
        for (std::string &line : lines) {
            if (keyLine(line, key))
                line = entry;
        }
    } else if (hasSection) {
        std::vector<std::string> out;
        for (const std::string &line : lines) {
            out.push_back(line);
            if (line.starts_with(header))
                out.push_back(entry);
        }
        lines = std::move(out);
    } else {
        lines.push_back(header);
        lines.push_back(entry);
    }
    return fs::writeAtomic(file, text::join(lines, "\n") + "\n");
}

void applyGtk2(const std::string &home, const std::string &theme, const std::string &sizeText)
{
    const std::string path = home + "/.gtkrc-2.0";
    if (!fs::exists(path))
        return;
    const std::string content = fs::readFile(path);
    std::vector<std::string> lines = linesWithoutTrailingEmpty(content);
    bool hasName = false;
    for (const std::string &line : lines)
        hasName = hasName || keyLine(line, "gtk-cursor-theme-name");
    if (hasName) {
        for (std::string &line : lines) {
            if (keyLine(line, "gtk-cursor-theme-name"))
                line = "gtk-cursor-theme-name=\"" + theme + "\"";
            else if (keyLine(line, "gtk-cursor-theme-size"))
                line = "gtk-cursor-theme-size=" + sizeText;
        }
        fs::writeAtomic(path, text::join(lines, "\n") + "\n");
    } else {
        fs::writeAtomic(path, content + "gtk-cursor-theme-name=\"" + theme + "\"\ngtk-cursor-theme-size=" + sizeText
                                  + "\n");
    }
}

void applyXresources(const std::string &home, const std::string &theme, const std::string &sizeText)
{
    const std::string path = home + "/.Xresources";
    bool exists = false;
    const std::string content = fs::readFile(path, &exists);
    std::vector<std::string> kept;
    if (exists) {
        for (const std::string &line : text::split(content, '\n')) {
            if (line.starts_with("Xcursor.theme") || line.starts_with("Xcursor.size"))
                continue;
            kept.push_back(line);
        }
        while (!kept.empty() && kept.back().empty())
            kept.pop_back();
    }
    kept.push_back("Xcursor.theme: " + theme);
    kept.push_back("Xcursor.size: " + sizeText);
    fs::writeAtomic(path, text::join(kept, "\n") + "\n");
}

void applyGSettings(const std::string &theme, int size)
{
    GSettingsSchemaSource *source = g_settings_schema_source_get_default();
    if (source == nullptr)
        return;
    GSettingsSchema *schema = g_settings_schema_source_lookup(source, "org.gnome.desktop.interface", TRUE);
    if (schema == nullptr)
        return;
    const bool hasTheme = g_settings_schema_has_key(schema, "cursor-theme");
    const bool hasSize = g_settings_schema_has_key(schema, "cursor-size");
    if (hasTheme || hasSize) {
        GSettings *settings = g_settings_new_full(schema, nullptr, nullptr);
        if (hasTheme)
            g_settings_set_string(settings, "cursor-theme", theme.c_str());
        if (hasSize)
            g_settings_set_int(settings, "cursor-size", size);
        g_settings_sync();
        g_object_unref(settings);
    }
    g_settings_schema_unref(schema);
}

void appendStringArray(DBusMessageIter *iter, const std::vector<std::string> &values)
{
    DBusMessageIter array;
    dbus_message_iter_open_container(iter, DBUS_TYPE_ARRAY, "s", &array);
    for (const std::string &value : values) {
        const char *cstr = value.c_str();
        dbus_message_iter_append_basic(&array, DBUS_TYPE_STRING, &cstr);
    }
    dbus_message_iter_close_container(iter, &array);
}

void appendEnvironmentDict(DBusMessageIter *iter, const std::vector<std::string> &variables)
{
    DBusMessageIter array;
    dbus_message_iter_open_container(iter, DBUS_TYPE_ARRAY, "{ss}", &array);
    for (const std::string &variable : variables) {
        const std::size_t eq = variable.find('=');
        const std::string key = variable.substr(0, eq);
        const std::string value = eq == std::string::npos ? std::string() : variable.substr(eq + 1);
        const char *keyCstr = key.c_str();
        const char *valueCstr = value.c_str();
        DBusMessageIter entry;
        dbus_message_iter_open_container(&array, DBUS_TYPE_DICT_ENTRY, nullptr, &entry);
        dbus_message_iter_append_basic(&entry, DBUS_TYPE_STRING, &keyCstr);
        dbus_message_iter_append_basic(&entry, DBUS_TYPE_STRING, &valueCstr);
        dbus_message_iter_close_container(&array, &entry);
    }
    dbus_message_iter_close_container(iter, &array);
}

void applySessionEnvironment(const std::vector<std::string> &variables)
{
    DBusError error;
    dbus_error_init(&error);
    DBusConnection *conn = dbus_bus_get_private(DBUS_BUS_SESSION, &error);
    if (conn == nullptr) {
        dbus_error_free(&error);
        return;
    }
    dbus_connection_set_exit_on_disconnect(conn, FALSE);

    const auto sendCall = [&](DBusMessage *message) {
        if (message == nullptr)
            return;
        DBusError callError;
        dbus_error_init(&callError);
        DBusMessage *reply = dbus_connection_send_with_reply_and_block(conn, message, 2000, &callError);
        if (reply != nullptr)
            dbus_message_unref(reply);
        else
            dbus_error_free(&callError);
        dbus_message_unref(message);
    };

    // D-Bus activation environment (the --systemd helper updated both).
    DBusMessage *activate = dbus_message_new_method_call(
        "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus", "UpdateActivationEnvironment");
    if (activate != nullptr) {
        DBusMessageIter it;
        dbus_message_iter_init_append(activate, &it);
        appendEnvironmentDict(&it, variables);
        sendCall(activate);
    }

    DBusMessage *setEnv = dbus_message_new_method_call(
        "org.freedesktop.systemd1", "/org/freedesktop/systemd1", "org.freedesktop.systemd1.Manager",
        "SetEnvironment");
    if (setEnv != nullptr) {
        DBusMessageIter it;
        dbus_message_iter_init_append(setEnv, &it);
        appendStringArray(&it, variables);
        sendCall(setEnv);
    }

    dbus_connection_close(conn);
    dbus_connection_unref(conn);
}

} // namespace

std::vector<std::string> defaultSearchDirs()
{
    const std::string home = env::home();
    return {"/usr/share/icons", env::xdg("XDG_DATA_HOME", "/.local/share") + "/icons", home + "/.icons"};
}

std::vector<ThemeInfo> discover(const std::vector<std::string> &searchDirs)
{
    std::map<std::string, ThemeInfo> byFolder;
    for (std::string base : searchDirs) {
        while (base.size() > 1 && base.back() == '/')
            base.pop_back();
        if (!fs::isDir(base))
            continue;
        for (const std::string &folder : fs::list(base, fs::Dirs)) {
            const std::string themeDir = base + "/" + folder;
            const std::string cursorsDir = themeDir + "/cursors";
            if (!fs::isDir(cursorsDir))
                continue;
            ThemeInfo info;
            info.folder = folder;
            info.display = displayName(themeDir, folder);
            for (const std::string &file : fs::list(cursorsDir, fs::Files)) {
                if (fs::isFile(cursorsDir + "/" + file)) {
                    info.sizes = xcursorSizes(cursorsDir + "/" + file);
                    break;
                }
            }
            byFolder[folder] = std::move(info);
        }
    }
    std::vector<ThemeInfo> out;
    out.reserve(byFolder.size());
    for (auto &[folder, info] : byFolder)
        out.push_back(std::move(info));
    return out;
}

const ThemeInfo *find(const std::vector<ThemeInfo> &themes, const std::string &folder)
{
    for (const ThemeInfo &info : themes) {
        if (info.folder == folder)
            return &info;
    }
    return nullptr;
}

int nearestSize(const std::vector<int> &sizes, int wanted)
{
    int best = sizes.front();
    int bestDiff = std::abs(best - wanted);
    for (const int size : sizes) {
        const int diff = std::abs(size - wanted);
        if (diff < bestDiff || (diff == bestDiff && size < best)) {
            best = size;
            bestDiff = diff;
        }
    }
    return best;
}

std::map<std::string, std::string> parseGtkIni(const std::string &content)
{
    std::map<std::string, std::string> out;
    for (const std::string &line : text::split(content, '\n')) {
        if (line.empty() || line[0] == ' ' || line[0] == '\t' || line[0] == '#')
            continue;
        const std::size_t eq = line.find('=');
        if (eq == std::string::npos)
            continue;
        const std::string key = text::trimmed(std::string_view(line).substr(0, eq));
        if (key.empty() || text::contains(key, ' ') || out.contains(key))
            continue;
        std::string value = text::trimmed(std::string_view(line).substr(eq + 1));
        if (value.size() >= 2 && value.front() == '"' && value.back() == '"')
            value = value.substr(1, value.size() - 2);
        out[key] = value;
    }
    return out;
}

std::string gtkThemeOf(const std::map<std::string, std::string> &ini)
{
    const auto it = ini.find("gtk-cursor-theme-name");
    return it == ini.end() ? std::string() : text::trimmed(it->second);
}

bool gtkSizeOf(const std::map<std::string, std::string> &ini, int *out)
{
    const auto it = ini.find("gtk-cursor-theme-size");
    return text::parseIntPrefix(it == ini.end() ? std::string() : it->second, out);
}

bool applySystem(const std::string &theme, int size)
{
    const std::string home = env::home();
    const std::string dataHome = env::xdg("XDG_DATA_HOME", "/.local/share");
    const std::string configHome = env::xdg("XDG_CONFIG_HOME", "/.config");
    const std::string sizeText = std::to_string(size);

    // Lookup order here is user-first, unlike discovery's later-wins.
    std::string themeDir;
    for (const std::string &base : {dataHome + "/icons", home + "/.icons", std::string("/usr/share/icons")}) {
        if (fs::isDir(base + "/" + theme + "/cursors")) {
            themeDir = base + "/" + theme;
            break;
        }
    }
    if (themeDir.empty()) {
        env::log("cursor theme not found for apply: " + theme);
        return false;
    }

    iniUpsert(dataHome + "/icons/default/index.theme", "Icon Theme", "Inherits", theme);
    applyGtk2(home, theme, sizeText);
    for (const std::string &ini : {configHome + "/gtk-3.0/settings.ini", configHome + "/gtk-4.0/settings.ini"}) {
        iniUpsert(ini, "Settings", "gtk-cursor-theme-name", theme);
        iniUpsert(ini, "Settings", "gtk-cursor-theme-size", sizeText);
    }
    applyXresources(home, theme, sizeText);
    (void)hyprland_ipc::request("setcursor " + theme + " " + sizeText);
    applyGSettings(theme, size);
    ::setenv("XCURSOR_THEME", theme.c_str(), 1);
    ::setenv("XCURSOR_SIZE", sizeText.c_str(), 1);
    applySessionEnvironment({"XCURSOR_THEME=" + theme, "XCURSOR_SIZE=" + sizeText});
    return true;
}

} // namespace vb::cursor
