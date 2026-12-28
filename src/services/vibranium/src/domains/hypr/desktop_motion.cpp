#include "domains/hypr/desktop_motion.h"

#include "core/fs.h"
#include "core/text.h"

#include <cstdlib>
#include <gio/gio.h>

namespace vb::motion {
namespace {

bool keyLine(const std::string &line, const std::string &key)
{
    const std::string trimmed = text::trimmed(line);
    return trimmed.starts_with(key)
        && text::trimmed(std::string_view(trimmed).substr(key.size())).starts_with("=");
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
// Same shape as cursor.cpp's iniUpsert, preserving unrelated keys and comments.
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
        hasSection = hasSection || text::trimmed(line).starts_with(header);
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
            if (text::trimmed(line).starts_with(header))
                out.push_back(entry);
        }
        lines = std::move(out);
    } else {
        lines.push_back(header);
        lines.push_back(entry);
    }
    return fs::writeAtomic(file, text::join(lines, "\n") + "\n");
}

std::string iniGet(const std::string &file, const std::string &section, const std::string &key)
{
    const std::string header = "[" + section + "]";
    bool inSection = false;
    for (const std::string &rawLine : text::split(fs::readFile(file), '\n')) {
        const std::string line = text::trimmed(rawLine);
        if (line.starts_with("[") && line.ends_with("]")) {
            inSection = line == header;
            continue;
        }
        if (!inSection)
            continue;
        if (keyLine(line, key)) {
            const std::size_t eq = line.find('=');
            std::string value = text::trimmed(line.substr(eq + 1));
            if (value.size() >= 2 && value.front() == '"' && value.back() == '"')
                value = value.substr(1, value.size() - 2);
            return value;
        }
    }
    return {};
}

bool isZeroNumber(const std::string &value)
{
    if (value.empty())
        return false;
    char *end = nullptr;
    const double parsed = std::strtod(value.c_str(), &end);
    return end != value.c_str() && *end == '\0' && parsed == 0.0;
}

void applyGtk(const Paths &paths, bool enabled)
{
    const std::string onOff = enabled ? "1" : "0";
    (void)iniUpsert(paths.gtk3SettingsIni, "Settings", "gtk-enable-animations", onOff);
    if (iniUpsert(paths.gtk4SettingsIni, "Settings", "gtk-enable-animations", onOff)) {
        (void)iniUpsert(paths.gtk4SettingsIni, "Settings", "gtk-interface-reduced-motion",
                        enabled ? "no-preference" : "reduce");
    }
}

void applyKde(const Paths &paths, bool enabled)
{
    if (!enabled) {
        (void)iniUpsert(paths.kdeglobalsFile, "KDE", "AnimationDurationFactor", "0");
        return;
    }
    // Only undo our own "instant" value; a user's custom speed stays.
    if (isZeroNumber(iniGet(paths.kdeglobalsFile, "KDE", "AnimationDurationFactor")))
        (void)iniUpsert(paths.kdeglobalsFile, "KDE", "AnimationDurationFactor", "1");
}

void applyGSettings(bool enabled)
{
    GSettingsSchemaSource *source = g_settings_schema_source_get_default();
    if (source == nullptr)
        return;

    GSettingsSchema *iface = g_settings_schema_source_lookup(source, "org.gnome.desktop.interface", TRUE);
    if (iface != nullptr) {
        if (g_settings_schema_has_key(iface, "enable-animations")) {
            GSettings *settings = g_settings_new_full(iface, nullptr, nullptr);
            (void)g_settings_set_boolean(settings, "enable-animations", enabled ? TRUE : FALSE);
            g_object_unref(settings);
        }
        g_settings_schema_unref(iface);
    }

    GSettingsSchema *a11y = g_settings_schema_source_lookup(source, "org.gnome.desktop.a11y.interface", TRUE);
    if (a11y != nullptr) {
        if (g_settings_schema_has_key(a11y, "reduced-motion")) {
            GSettings *settings = g_settings_new_full(a11y, nullptr, nullptr);
            GVariant *value = g_variant_ref_sink(g_variant_new_string(enabled ? "no-preference" : "reduce"));
            (void)g_settings_set_value(settings, "reduced-motion", value);
            g_variant_unref(value);
            g_object_unref(settings);
        }
        g_settings_schema_unref(a11y);
    }
    g_settings_sync();
}

} // namespace

void syncDesktopMotion(const Paths &paths, bool enabled)
{
    applyGtk(paths, enabled);
    applyKde(paths, enabled);
    applyGSettings(enabled);
}

} // namespace vb::motion
