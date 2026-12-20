#pragma once

// Minimal JSON emission shared by the store (D-Bus List rows), the
// shell stream and the probe engine. Output only: the service never
// parses JSON it did not write itself, except the file_paths_json
// column (store.cpp).

#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <string_view>

namespace cb {

// Appends `data` as a quoted JSON string. Well-formed UTF-8 passes
// through; a malformed byte becomes U+FFFD, so the output always
// parses no matter what a capture or a file head carried.
inline void jsonEscapeInto(std::string &out, const char *data, std::size_t len)
{
    out.push_back('"');
    std::size_t i = 0;
    while (i < len) {
        const unsigned char c = static_cast<unsigned char>(data[i]);
        switch (c) {
        case '"': out += "\\\""; i++; continue;
        case '\\': out += "\\\\"; i++; continue;
        case '\b': out += "\\b"; i++; continue;
        case '\f': out += "\\f"; i++; continue;
        case '\n': out += "\\n"; i++; continue;
        case '\r': out += "\\r"; i++; continue;
        case '\t': out += "\\t"; i++; continue;
        default: break;
        }
        if (c < 0x20 || c == 0x7f) {
            char buf[8];
            std::snprintf(buf, sizeof(buf), "\\u%04x", c);
            out += buf;
            i++;
            continue;
        }
        if (c < 0x80) {
            // Plain ASCII runs are the common case: copy them in one go.
            std::size_t j = i + 1;
            while (j < len) {
                const unsigned char d = static_cast<unsigned char>(data[j]);
                if (d < 0x20 || d >= 0x7f || d == '"' || d == '\\')
                    break;
                j++;
            }
            out.append(data + i, j - i);
            i = j;
            continue;
        }
        std::size_t need = 0;
        if ((c & 0xE0) == 0xC0 && c >= 0xC2)
            need = 2;
        else if ((c & 0xF0) == 0xE0)
            need = 3;
        else if ((c & 0xF8) == 0xF0 && c <= 0xF4)
            need = 4;
        bool ok = need > 0 && i + need <= len;
        for (std::size_t k = 1; ok && k < need; k++)
            ok = (static_cast<unsigned char>(data[i + k]) & 0xC0) == 0x80;
        if (ok && need == 3) {
            // Reject overlongs and UTF-16 surrogates.
            const unsigned char c1 = static_cast<unsigned char>(data[i + 1]);
            ok = !(c == 0xE0 && c1 < 0xA0) && !(c == 0xED && c1 >= 0xA0);
        } else if (ok && need == 4) {
            const unsigned char c1 = static_cast<unsigned char>(data[i + 1]);
            ok = !(c == 0xF0 && c1 < 0x90) && !(c == 0xF4 && c1 >= 0x90);
        }
        if (ok) {
            out.append(data + i, need);
            i += need;
        } else {
            out += "\\ufffd";
            i++;
        }
    }
    out.push_back('"');
}

inline void jsonEscapeInto(std::string &out, std::string_view s) { jsonEscapeInto(out, s.data(), s.size()); }

// Flat object body writer: emits `"k":v` pairs separated by commas.
// The caller owns the surrounding braces.
struct JsonWriter {
    std::string out;
    bool first = true;
    void raw(const std::string &fragment)
    {
        if (!first)
            out.push_back(',');
        first = false;
        out += fragment;
    }
    // Fragment written as the value of the key just emitted.
    void rawValue(std::string_view fragment) { out += fragment; }
    void key(const char *name)
    {
        if (!first)
            out.push_back(',');
        first = false;
        jsonEscapeInto(out, name, std::strlen(name));
        out.push_back(':');
    }
    void str(const char *name, const char *data, std::size_t len)
    {
        key(name);
        jsonEscapeInto(out, data, len);
    }
    void str(const char *name, std::string_view v) { str(name, v.data(), v.size()); }
    void str(const char *name, const std::string &v) { str(name, v.data(), v.size()); }
    void str(const char *name, const char *v) { str(name, v, std::strlen(v)); }
    void boolean(const char *name, bool v)
    {
        key(name);
        out += v ? "true" : "false";
    }
    void num(const char *name, int64_t v)
    {
        key(name);
        out += std::to_string(v);
    }
    void nullVal(const char *name)
    {
        key(name);
        out += "null";
    }
    std::string object() const { return "{" + out + "}"; }
};

// Longest prefix of `s` no longer than `cap` bytes that does not end
// inside a UTF-8 sequence.
inline std::size_t utf8Floor(const char *s, std::size_t len, std::size_t cap)
{
    if (len <= cap)
        return len;
    std::size_t n = cap;
    // Step back over continuation bytes to the lead byte, then drop the
    // lead when its sequence would cross the cap.
    std::size_t back = 0;
    while (n > 0 && back < 4 && (static_cast<unsigned char>(s[n - 1]) & 0xC0) == 0x80) {
        n--;
        back++;
    }
    if (n == 0)
        return 0;
    const unsigned char lead = static_cast<unsigned char>(s[n - 1]);
    std::size_t need = 1;
    if ((lead & 0xE0) == 0xC0)
        need = 2;
    else if ((lead & 0xF0) == 0xE0)
        need = 3;
    else if ((lead & 0xF8) == 0xF0)
        need = 4;
    if (lead >= 0x80 && need > back + 1)
        return n - 1;
    return n + back;
}

} // namespace cb
