#include "core/env.h"

#include <charconv>
#include <cstdio>
#include <cstdlib>
#include <ctime>
#include <pwd.h>
#include <sys/random.h>
#include <unistd.h>

namespace vb::env {
namespace {

std::string g_program = "vibranium";

} // namespace

std::string get(const char *name)
{
    const char *value = std::getenv(name);
    return value != nullptr ? std::string(value) : std::string();
}

std::string first(std::initializer_list<const char *> names)
{
    for (const char *name : names) {
        std::string value = get(name);
        if (!value.empty())
            return value;
    }
    return std::string();
}

bool isSet(const char *name)
{
    return std::getenv(name) != nullptr;
}

int64_t getInt(std::initializer_list<const char *> names, int64_t fallback)
{
    for (const char *name : names) {
        const std::string text = get(name);
        if (text.empty())
            continue;
        int64_t value = 0;
        const auto res = std::from_chars(text.data(), text.data() + text.size(), value);
        if (res.ec == std::errc() && res.ptr == text.data() + text.size())
            return value;
    }
    return fallback;
}

std::string home()
{
    std::string value = get("HOME");
    if (!value.empty())
        return value;
    if (const passwd *pw = ::getpwuid(::getuid()); pw != nullptr && pw->pw_dir != nullptr)
        return pw->pw_dir;
    return "/";
}

std::string xdg(const char *name, const char *homeTail)
{
    std::string value = get(name);
    if (!value.empty())
        return value;
    return home() + homeTail;
}

int64_t nowMs()
{
    timespec ts {};
    ::clock_gettime(CLOCK_REALTIME, &ts);
    return static_cast<int64_t>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}

void sleepMs(int ms)
{
    if (ms <= 0)
        return;
    timespec ts {};
    ts.tv_sec = ms / 1000;
    ts.tv_nsec = static_cast<long>(ms % 1000) * 1000000L;
    while (::nanosleep(&ts, &ts) != 0) {
    }
}

std::string uuid()
{
    unsigned char bytes[16];
    if (::getrandom(bytes, sizeof(bytes), 0) != static_cast<ssize_t>(sizeof(bytes))) {
        uint64_t seed = static_cast<uint64_t>(nowMs()) ^ (static_cast<uint64_t>(::getpid()) << 32);
        for (unsigned char &b : bytes) {
            seed = seed * 6364136223846793005ULL + 1442695040888963407ULL;
            b = static_cast<unsigned char>(seed >> 56);
        }
    }
    bytes[6] = static_cast<unsigned char>((bytes[6] & 0x0F) | 0x40);
    bytes[8] = static_cast<unsigned char>((bytes[8] & 0x3F) | 0x80);
    static const char hex[] = "0123456789abcdef";
    std::string out;
    out.reserve(36);
    for (int i = 0; i < 16; i++) {
        if (i == 4 || i == 6 || i == 8 || i == 10)
            out += '-';
        out += hex[bytes[i] >> 4];
        out += hex[bytes[i] & 0xF];
    }
    return out;
}

void setProgramName(const char *argv0)
{
    std::string p = argv0 != nullptr ? argv0 : "";
    const std::size_t slash = p.rfind('/');
    if (slash != std::string::npos)
        p = p.substr(slash + 1);
    g_program = p.empty() ? "vibranium" : p;
}

const std::string &programName()
{
    return g_program;
}

void log(const std::string &text)
{
    std::fprintf(stderr, "%s: %s\n", g_program.c_str(), text.c_str());
    std::fflush(stderr);
}

void debug(const std::string &text)
{
    static const bool enabled = isSet("VB_VIBRANIUM_DEBUG");
    if (!enabled)
        return;
    std::fprintf(stderr, "%s-debug: %s\n", g_program.c_str(), text.c_str());
    std::fflush(stderr);
}

} // namespace vb::env
