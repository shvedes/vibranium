#include "domains/theme/template.h"

#include "core/fs.h"

#include <algorithm>
#include <cerrno>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <string_view>
#include <sys/stat.h>
#include <unistd.h>

namespace vb::theme {
namespace {

constexpr const char *kSelf = "vb-theme-set-templates";

const std::string kHexDigits = "0123456789abcdef";

bool isAsciiSpace(char c)
{
    return c == ' ' || (c >= '\t' && c <= '\r');
}

bool startsWith(const std::string &text, std::string_view prefix)
{
    return text.size() >= prefix.size() && text.compare(0, prefix.size(), prefix) == 0;
}

bool endsWith(const std::string &text, std::string_view suffix)
{
    return text.size() >= suffix.size()
        && text.compare(text.size() - suffix.size(), suffix.size(), suffix) == 0;
}

std::string trimAscii(std::string_view text)
{
    std::size_t begin = 0;
    std::size_t end = text.size();
    while (begin < end && isAsciiSpace(text[begin]))
        begin++;
    while (end > begin && isAsciiSpace(text[end - 1]))
        end--;
    return std::string(text.substr(begin, end - begin));
}

std::string asciiUpper(std::string_view text)
{
    std::string out(text);
    for (char &c : out) {
        if (c >= 'a' && c <= 'z')
            c = static_cast<char>(c - 'a' + 'A');
    }
    return out;
}

std::string asciiLower(std::string_view text)
{
    std::string out(text);
    for (char &c : out) {
        if (c >= 'A' && c <= 'Z')
            c = static_cast<char>(c - 'A' + 'a');
    }
    return out;
}

// awk's int(): truncation toward zero. Every value the engine passes here is
// small and finite.
long long awkInt(double value)
{
    return static_cast<long long>(std::trunc(value));
}

double clamp(double value, double lo, double hi)
{
    return value < lo ? lo : (value > hi ? hi : value);
}

// awk's `string + 0`: parse the numeric prefix, 0 when there is none.
double awkNumber(const std::string &text)
{
    if (text.empty())
        return 0.0;
    char *end = nullptr;
    errno = 0;
    const double value = std::strtod(text.c_str(), &end);
    return end == text.c_str() ? 0.0 : value;
}

// awk's `%` operator is fmod with truncation toward zero; std::fmod matches.
double awkMod(double a, double b)
{
    return std::fmod(a, b);
}

double wrapHue(double hue)
{
    return awkMod(awkMod(hue, 360.0) + 360.0, 360.0);
}

void warn(const std::string &message)
{
    std::fprintf(stderr, "[%s] Warn %s\n", kSelf, message.c_str());
}

std::string stripAlphaSign(const std::string &value)
{
    if (!value.empty() && (value[0] == '+' || value[0] == '-')) {
        warn("alpha= does not support relative +/- values, sign ignored.");
        return value.substr(1);
    }
    return value;
}

bool rejectSignedDimPop(const std::string &opName, const std::string &value)
{
    if (!value.empty() && (value[0] == '+' || value[0] == '-')) {
        warn(opName + "= does not support a signed operand, operation ignored.");
        return true;
    }
    return false;
}

int hexDigit(char c)
{
    if (c >= '0' && c <= '9')
        return c - '0';
    if (c >= 'a' && c <= 'f')
        return c - 'a' + 10;
    if (c >= 'A' && c <= 'F')
        return c - 'A' + 10;
    return 0;
}

class Renderer {
public:
    explicit Renderer(const Substitutions &subs)
        : subs_(subs)
    {
        for (int i = 0; i <= 255; i++) {
            std::string pair;
            pair += kHexDigits[static_cast<std::size_t>(i / 16)];
            pair += kHexDigits[static_cast<std::size_t>(i % 16)];
            hex2_.push_back(std::move(pair));
        }
        precompute();
    }

    bool isLight() const { return isLight_; }

    std::string resolveToken(const std::string &innerExpr)
    {
        const auto memoIt = memo_.find(innerExpr);
        if (memoIt != memo_.end())
            return memoIt->second;

        // A token is "name", or "name|op=value|op=value". Tokens without ops were
        // resolved up front.
        const std::size_t pipePos = innerExpr.find('|');
        if (pipePos == std::string::npos) {
            const auto resolvedIt = resolved_.find(innerExpr);
            if (resolvedIt == resolved_.end())
                return std::string();
            return resolvedIt->second;
        }

        const std::string basePart = innerExpr.substr(0, pipePos);
        const std::string opsStr = innerExpr.substr(pipePos + 1);

        // A suffix on the name picks the output format, unless the full name is
        // itself a color.
        std::string fmt = "hex";
        std::string hexVariant = "plain";
        std::string scalarCh;
        std::string baseKey = basePart;

        if (!subs_.contains(baseKey)) {
            bool matched = true;
            if (endsWith(baseKey, "_strip")) {
                baseKey.resize(baseKey.size() - 6);
                hexVariant = "strip";
            } else if (endsWith(baseKey, "_upper")) {
                baseKey.resize(baseKey.size() - 6);
                hexVariant = "upper";
            } else if (endsWith(baseKey, "_lower")) {
                baseKey.resize(baseKey.size() - 6);
                hexVariant = "lower";
            } else if (endsWith(baseKey, "_0x")) {
                baseKey.resize(baseKey.size() - 3);
                hexVariant = "0x";
            } else if (endsWith(baseKey, "_rgb")) {
                baseKey.resize(baseKey.size() - 4);
                fmt = "rgb";
            } else if (endsWith(baseKey, "_hsl")) {
                baseKey.resize(baseKey.size() - 4);
                fmt = "hsl";
            } else if (endsWith(baseKey, "_hwb")) {
                baseKey.resize(baseKey.size() - 4);
                fmt = "hwb";
            } else if (endsWith(baseKey, "_r")) {
                baseKey.resize(baseKey.size() - 2);
                fmt = "scalar";
                scalarCh = "r";
            } else if (endsWith(baseKey, "_g")) {
                baseKey.resize(baseKey.size() - 2);
                fmt = "scalar";
                scalarCh = "g";
            } else if (endsWith(baseKey, "_b")) {
                baseKey.resize(baseKey.size() - 2);
                fmt = "scalar";
                scalarCh = "b";
            } else if (endsWith(baseKey, "_h")) {
                baseKey.resize(baseKey.size() - 2);
                fmt = "scalar";
                scalarCh = "h";
            } else if (endsWith(baseKey, "_s")) {
                baseKey.resize(baseKey.size() - 2);
                fmt = "scalar";
                scalarCh = "s";
            } else if (endsWith(baseKey, "_l")) {
                baseKey.resize(baseKey.size() - 2);
                fmt = "scalar";
                scalarCh = "l";
            } else if (endsWith(baseKey, "_w")) {
                baseKey.resize(baseKey.size() - 2);
                fmt = "scalar";
                scalarCh = "w";
            } else {
                matched = false;
            }
            if (!matched)
                return std::string();
        }

        const auto subsIt = subs_.find(baseKey);
        if (subsIt == subs_.end())
            return std::string();
        const std::string rawVal = subsIt->second;

        // Values that are not hex colors cannot be converted.
        if (!startsWith(rawVal, "#") && fmt != "hex")
            return std::string();

        if (!startsWith(rawVal, "#") && opsStr.empty()) {
            if (hexVariant == "upper") {
                const std::string out = asciiUpper(rawVal);
                memo_[innerExpr] = out;
                return out;
            }
            if (hexVariant == "lower") {
                const std::string out = asciiLower(rawVal);
                memo_[innerExpr] = out;
                return out;
            }
            if (hexVariant == "strip") {
                std::string out = rawVal;
                if (startsWith(out, "#"))
                    out.erase(0, 1);
                memo_[innerExpr] = out;
                return out;
            }
            memo_[innerExpr] = rawVal;
            return rawVal;
        }

        // haveRgb is false while the value is plain text. overridden means that a
        // light= or dark= color replaced it, so its cached HSL no longer applies.
        bool overridden = false;
        bool haveRgb = false;
        std::string opaqueVal;
        bool hexModified = false;
        bool hasAlpha = false;
        std::string alphaStr;

        int r = 0;
        int g = 0;
        int b = 0;
        double h = 0.0;
        double s = 0.0;
        double l = 0.0;
        double w = 0.0;
        double bk = 0.0;
        double scalarVal = 0.0;
        bool hslDone = false;

        if (!startsWith(rawVal, "#")) {
            haveRgb = false;
            opaqueVal = rawVal;
        } else {
            const auto cacheIt = pr_.find(baseKey);
            if (cacheIt != pr_.end()) {
                r = cacheIt->second;
                g = pg_.at(baseKey);
                b = pb_.at(baseKey);
            } else {
                parseHexInto(rawVal, &r, &g, &b);
            }
            haveRgb = true;
            opaqueVal.clear();
        }

        if (fmt == "hsl" || fmt == "hwb") {
            h = ph_.at(baseKey);
            s = ps_.at(baseKey);
            l = pl_.at(baseKey);
            w = pw_.at(baseKey);
            bk = pbk_.at(baseKey);
            hslDone = true;
        }

        if (fmt == "scalar") {
            if (scalarCh == "r") {
                scalarVal = static_cast<double>(r);
            } else if (scalarCh == "g") {
                scalarVal = static_cast<double>(g);
            } else if (scalarCh == "b") {
                scalarVal = static_cast<double>(b);
            } else {
                h = ph_.at(baseKey);
                s = ps_.at(baseKey);
                l = pl_.at(baseKey);
                w = pw_.at(baseKey);
                bk = pbk_.at(baseKey);
                hslDone = true;
                if (scalarCh == "h")
                    scalarVal = h;
                else if (scalarCh == "s")
                    scalarVal = s;
                else if (scalarCh == "l")
                    scalarVal = l;
                else if (scalarCh == "w")
                    scalarVal = w;
            }
        }

        const auto loadHsl = [&]() {
            if (overridden) {
                rgbToHsl(r, g, b, &h, &s, &l, &w, &bk);
            } else {
                h = ph_.at(baseKey);
                s = ps_.at(baseKey);
                l = pl_.at(baseKey);
                w = pw_.at(baseKey);
                bk = pbk_.at(baseKey);
            }
            hslDone = true;
        };

        if (!opsStr.empty()) {
            const auto applyOp = [&](const std::string &rawOp) {
                const std::string op = trimAscii(rawOp);
                const std::size_t eqPos = op.find('=');
                if (eqPos == std::string::npos)
                    return;
                const std::string opName = op.substr(0, eqPos);
                const std::string opValStr = op.substr(eqPos + 1);
                double opVal = awkNumber(opValStr);
                const bool signedOperand = !opValStr.empty() && (opValStr[0] == '+' || opValStr[0] == '-');

                if (fmt == "hex") {
                    // light= and dark= replace the value in that mode only.
                    if (opName == "light" || opName == "dark") {
                        const bool fires = (opName == "light") ? isLight_ : !isLight_;
                        if (fires) {
                            if (startsWith(opValStr, "#")) {
                                parseHexInto(opValStr, &r, &g, &b);
                                haveRgb = true;
                                overridden = true;
                                hslDone = false;
                                hexModified = true;
                            } else {
                                haveRgb = false;
                                opaqueVal = opValStr;
                                hexModified = false;
                                hasAlpha = false;
                            }
                        }
                    } else if (!haveRgb) {
                        return;
                    } else if (opName == "alpha") {
                        opVal = awkNumber(stripAlphaSign(opValStr));
                        const long long alpha = awkInt(clamp(opVal, 0.0, 1.0) * 255.0 + 0.5);
                        alphaStr = hex2_.at(static_cast<std::size_t>(alpha));
                        hasAlpha = true;
                    } else if (opName == "lightness") {
                        if (!hslDone)
                            loadHsl();
                        if (signedOperand)
                            l = clamp(l + opVal * 100.0, 0, 100);
                        else
                            l = clamp(opVal * 100.0, 0, 100);
                        hslToRgb(h, s, l, &r, &g, &b);
                        hexModified = true;
                    } else if (opName == "dim" || opName == "pop") {
                        if (rejectSignedDimPop(opName, opValStr))
                            return;
                        if (!hslDone)
                            loadHsl();
                        // dim moves toward the background, pop moves away from it.
                        const int deltaSign = (opName == "dim") ? (isLight_ ? 1 : -1) : (isLight_ ? -1 : 1);
                        l = clamp(l + deltaSign * opVal * 100.0, 0, 100);
                        hslToRgb(h, s, l, &r, &g, &b);
                        hexModified = true;
                    }
                } else if (fmt == "rgb") {
                    if (opName == "alpha") {
                        opVal = awkNumber(stripAlphaSign(opValStr));
                        alphaStr = formatAwkNumber(clamp(opVal, 0.0, 1.0));
                        hasAlpha = true;
                    } else if (opName == "red") {
                        r = static_cast<int>(clamp(static_cast<double>(r) + opVal, 0, 255));
                        hslDone = false;
                    } else if (opName == "green") {
                        g = static_cast<int>(clamp(static_cast<double>(g) + opVal, 0, 255));
                        hslDone = false;
                    } else if (opName == "blue") {
                        b = static_cast<int>(clamp(static_cast<double>(b) + opVal, 0, 255));
                        hslDone = false;
                    } else if (opName == "lightness") {
                        if (!hslDone)
                            loadHsl();
                        if (signedOperand)
                            l = clamp(l + opVal * 100.0, 0, 100);
                        else
                            l = clamp(opVal * 100.0, 0, 100);
                        hslToRgb(h, s, l, &r, &g, &b);
                    } else if (opName == "dim" || opName == "pop") {
                        if (rejectSignedDimPop(opName, opValStr))
                            return;
                        if (!hslDone)
                            loadHsl();
                        const int deltaSign = (opName == "dim") ? (isLight_ ? 1 : -1) : (isLight_ ? -1 : 1);
                        l = clamp(l + deltaSign * opVal * 100.0, 0, 100);
                        hslToRgb(h, s, l, &r, &g, &b);
                    }
                } else if (fmt == "hsl") {
                    if (opName == "lighten") {
                        l = clamp(l + opVal, 0, 100);
                    } else if (opName == "darken") {
                        l = clamp(l - opVal, 0, 100);
                    } else if (opName == "saturate") {
                        s = clamp(s + opVal, 0, 100);
                    } else if (opName == "desaturate") {
                        s = clamp(s - opVal, 0, 100);
                    } else if (opName == "hue") {
                        h = wrapHue(h + opVal);
                    } else if (opName == "dim" || opName == "pop") {
                        if (rejectSignedDimPop(opName, opValStr))
                            return;
                        const int deltaSign = (opName == "dim") ? (isLight_ ? 1 : -1) : (isLight_ ? -1 : 1);
                        l = clamp(l + deltaSign * opVal, 0, 100);
                    }
                } else if (fmt == "hwb") {
                    if (opName == "whiten") {
                        w = clamp(w + opVal, 0, 100);
                    } else if (opName == "blacken") {
                        bk = clamp(bk + opVal, 0, 100);
                    } else if (opName == "hue") {
                        h = wrapHue(h + opVal);
                    } else if (opName == "dim" || opName == "pop") {
                        if (rejectSignedDimPop(opName, opValStr))
                            return;
                        loadHsl();
                        const int deltaSign = (opName == "dim") ? (isLight_ ? 1 : -1) : (isLight_ ? -1 : 1);
                        l = clamp(l + deltaSign * opVal * 100.0, 0, 100);
                        hslToRgb(h, s, l, &r, &g, &b);
                        // Going through RGB can lose the hue of a gray, so keep it.
                        const double rampedHue = h;
                        rgbToHsl(r, g, b, &h, &s, &l, &w, &bk);
                        h = rampedHue;
                    }
                } else if (fmt == "scalar" && (opName == "dim" || opName == "pop")) {
                    if (rejectSignedDimPop(opName, opValStr))
                        return;
                    loadHsl();
                    const int deltaSign = (opName == "dim") ? (isLight_ ? 1 : -1) : (isLight_ ? -1 : 1);
                    l = clamp(l + deltaSign * opVal * 100.0, 0, 100);
                    if (scalarCh == "h") {
                        scalarVal = h;
                    } else if (scalarCh == "s") {
                        scalarVal = s;
                    } else if (scalarCh == "l") {
                        scalarVal = l;
                    } else {
                        hslToRgb(h, s, l, &r, &g, &b);
                        rgbToHsl(r, g, b, &h, &s, &l, &w, &bk);
                        if (scalarCh == "r")
                            scalarVal = static_cast<double>(r);
                        else if (scalarCh == "g")
                            scalarVal = static_cast<double>(g);
                        else if (scalarCh == "b")
                            scalarVal = static_cast<double>(b);
                        else
                            scalarVal = w;
                    }
                } else if (fmt == "scalar" && opName == "lightness") {
                    const double scalarLo = (scalarCh == "r" || scalarCh == "g" || scalarCh == "b") ? 0.0 : 0.0;
                    const double scalarHi = (scalarCh == "r" || scalarCh == "g" || scalarCh == "b") ? 255.0 : 100.0;
                    if (signedOperand) {
                        if (scalarCh == "h")
                            scalarVal = wrapHue(scalarVal + opVal * 360.0);
                        else
                            scalarVal = clamp(scalarVal + opVal * (scalarHi - scalarLo), scalarLo, scalarHi);
                    } else {
                        if (scalarCh == "h")
                            scalarVal = wrapHue(opVal * 360.0);
                        else
                            scalarVal = clamp(opVal * (scalarHi - scalarLo), scalarLo, scalarHi);
                    }
                }
            };

            std::size_t start = 0;
            while (start <= opsStr.size()) {
                const std::size_t pipe = opsStr.find('|', start);
                const std::string rawOp =
                    pipe == std::string::npos ? opsStr.substr(start) : opsStr.substr(start, pipe - start);
                applyOp(rawOp);
                if (pipe == std::string::npos)
                    break;
                start = pipe + 1;
            }
        }

        if (fmt == "hex" && !haveRgb) {
            if (hexVariant == "upper") {
                const std::string out = asciiUpper(opaqueVal);
                memo_[innerExpr] = out;
                return out;
            }
            if (hexVariant == "lower") {
                const std::string out = asciiLower(opaqueVal);
                memo_[innerExpr] = out;
                return out;
            }
            if (hexVariant == "strip") {
                std::string out = opaqueVal;
                if (startsWith(out, "#"))
                    out.erase(0, 1);
                memo_[innerExpr] = out;
                return out;
            }
            memo_[innerExpr] = opaqueVal;
            return opaqueVal;
        }

        if (fmt == "hex") {
            std::string rebuilt;
            if (hexModified) {
                rebuilt = hex2_.at(static_cast<std::size_t>(r)) + hex2_.at(static_cast<std::size_t>(g))
                    + hex2_.at(static_cast<std::size_t>(b));
            } else {
                rebuilt = rawVal.substr(1);
                // A new alpha replaces the one in the source color.
                if (hasAlpha && rebuilt.size() == 8)
                    rebuilt = rebuilt.substr(0, 6);
            }
            if (hasAlpha)
                rebuilt += alphaStr;

            if (hexVariant == "strip") {
                memo_[innerExpr] = rebuilt;
                return rebuilt;
            }
            if (hexVariant == "upper") {
                const std::string out = "#" + asciiUpper(rebuilt);
                memo_[innerExpr] = out;
                return out;
            }
            if (hexVariant == "lower") {
                const std::string out = "#" + asciiLower(rebuilt);
                memo_[innerExpr] = out;
                return out;
            }
            if (hexVariant == "0x") {
                const std::string out = "0x" + rebuilt;
                memo_[innerExpr] = out;
                return out;
            }
            const std::string out = "#" + rebuilt;
            memo_[innerExpr] = out;
            return out;
        }

        if (fmt == "rgb") {
            std::string out = std::to_string(r) + "," + std::to_string(g) + "," + std::to_string(b);
            if (hasAlpha)
                out += "," + alphaStr;
            memo_[innerExpr] = out;
            return out;
        }

        if (fmt == "hsl") {
            const std::string out = std::to_string(awkInt(h + 0.5)) + "," + std::to_string(awkInt(s + 0.5)) + ","
                + std::to_string(awkInt(l + 0.5));
            memo_[innerExpr] = out;
            return out;
        }
        if (fmt == "hwb") {
            const std::string out = std::to_string(awkInt(h + 0.5)) + "," + std::to_string(awkInt(w + 0.5)) + "%,"
                + std::to_string(awkInt(bk + 0.5)) + "%";
            memo_[innerExpr] = out;
            return out;
        }
        if (fmt == "scalar") {
            const std::string out = std::to_string(awkInt(scalarVal + 0.5));
            memo_[innerExpr] = out;
            return out;
        }
        return std::string();
    }

    std::string processLine(const std::string &line)
    {
        std::string result;
        std::string rest = line;
        for (;;) {
            const std::size_t openPos = rest.find("{{");
            if (openPos == std::string::npos) {
                result += rest;
                break;
            }
            result += rest.substr(0, openPos);
            rest = rest.substr(openPos);
            const std::size_t closePos = rest.find("}}");
            if (closePos == std::string::npos) {
                result += rest;
                break;
            }
            const std::string inner = trimAscii(std::string_view(rest).substr(2, closePos - 2));
            const std::string resolved = resolveToken(inner);
            if (!resolved.empty())
                result += resolved;
            else
                result += rest.substr(0, closePos + 2);
            rest = rest.substr(closePos + 2);
        }
        return result;
    }

private:
    void parseHexInto(const std::string &value, int *r, int *g, int *b) const
    {
        const std::string hex = value.substr(1);
        const auto at = [&](std::size_t i) {
            return i < hex.size() ? hexDigit(hex[i]) : 0;
        };
        *r = at(0) * 16 + at(1);
        *g = at(2) * 16 + at(3);
        *b = at(4) * 16 + at(5);
    }

    static void rgbToHsl(int r, int g, int b, double *h, double *s, double *l, double *w, double *bk)
    {
        const double rn = static_cast<double>(r) / 255.0;
        const double gn = static_cast<double>(g) / 255.0;
        const double bn = static_cast<double>(b) / 255.0;
        double cmax = 0.0;
        char maxCh = 'r';
        if (rn >= gn && rn >= bn) {
            cmax = rn;
            maxCh = 'r';
        } else if (gn >= bn) {
            cmax = gn;
            maxCh = 'g';
        } else {
            cmax = bn;
            maxCh = 'b';
        }
        const double cmin = (rn <= gn && rn <= bn) ? rn : (gn <= bn ? gn : bn);
        const double delta = cmax - cmin;
        const double lv = (cmax + cmin) / 2.0;
        *w = cmin * 100.0;
        *bk = (1.0 - cmax) * 100.0;
        if (delta < 0.000001) {
            *h = 0.0;
            *s = 0.0;
            *l = lv * 100.0;
            return;
        }
        double abs2l1 = 2.0 * lv - 1.0;
        if (abs2l1 < 0)
            abs2l1 = -abs2l1;
        *s = (delta / (1.0 - abs2l1)) * 100.0;
        if (maxCh == 'r')
            *h = 60.0 * awkMod((gn - bn) / delta, 6.0);
        else if (maxCh == 'g')
            *h = 60.0 * ((bn - rn) / delta + 2.0);
        else
            *h = 60.0 * ((rn - gn) / delta + 4.0);
        if (*h < 0)
            *h += 360.0;
        *l = lv * 100.0;
    }

    static void hslToRgb(double h, double s, double l, int *r, int *g, int *b)
    {
        const double sn = s / 100.0;
        const double ln = l / 100.0;
        h = wrapHue(h);
        double abs2l1 = 2.0 * ln - 1.0;
        if (abs2l1 < 0)
            abs2l1 = -abs2l1;
        const double C = (1.0 - abs2l1) * sn;
        const double Hp = h / 60.0;
        const double hmod2 = awkMod(Hp, 2.0);
        double abshm1 = hmod2 - 1.0;
        if (abshm1 < 0)
            abshm1 = -abshm1;
        const double X = C * (1.0 - abshm1);
        double r1 = 0.0;
        double g1 = 0.0;
        double b1 = 0.0;
        if (Hp < 1) {
            r1 = C;
            g1 = X;
            b1 = 0;
        } else if (Hp < 2) {
            r1 = X;
            g1 = C;
            b1 = 0;
        } else if (Hp < 3) {
            r1 = 0;
            g1 = C;
            b1 = X;
        } else if (Hp < 4) {
            r1 = 0;
            g1 = X;
            b1 = C;
        } else if (Hp < 5) {
            r1 = X;
            g1 = 0;
            b1 = C;
        } else {
            r1 = C;
            g1 = 0;
            b1 = X;
        }
        const double m = ln - C / 2.0;
        *r = static_cast<int>(std::trunc((r1 + m) * 255.0 + 0.5));
        *g = static_cast<int>(std::trunc((g1 + m) * 255.0 + 0.5));
        *b = static_cast<int>(std::trunc((b1 + m) * 255.0 + 0.5));
    }

    void precompute()
    {
        isLight_ = subs_.contains("is_light") && subs_.at("is_light") == "true";
        for (const auto &[key, val] : subs_) {
            if (!startsWith(val, "#")) {
                resolved_[key] = val;
                resolved_[key + "_strip"] = val;
                resolved_[key + "_upper"] = asciiUpper(val);
                resolved_[key + "_lower"] = asciiLower(val);
                continue;
            }
            const std::string stripped = val.substr(1);
            resolved_[key] = val;
            resolved_[key + "_strip"] = stripped;
            resolved_[key + "_upper"] = "#" + asciiUpper(stripped);
            resolved_[key + "_lower"] = "#" + asciiLower(stripped);
            resolved_[key + "_0x"] = "0x" + stripped;

            int r = 0;
            int g = 0;
            int b = 0;
            parseHexInto(val, &r, &g, &b);
            pr_[key] = r;
            pg_[key] = g;
            pb_[key] = b;
            resolved_[key + "_r"] = std::to_string(r);
            resolved_[key + "_g"] = std::to_string(g);
            resolved_[key + "_b"] = std::to_string(b);
            resolved_[key + "_rgb"] = std::to_string(r) + "," + std::to_string(g) + "," + std::to_string(b);

            double h = 0.0;
            double s = 0.0;
            double l = 0.0;
            double w = 0.0;
            double bk = 0.0;
            rgbToHsl(r, g, b, &h, &s, &l, &w, &bk);
            ph_[key] = h;
            ps_[key] = s;
            pl_[key] = l;
            pw_[key] = w;
            pbk_[key] = bk;
            const long long ph = awkInt(h + 0.5);
            const long long ps = awkInt(s + 0.5);
            const long long pl = awkInt(l + 0.5);
            const long long pw = awkInt(w + 0.5);
            const long long pbk = awkInt(bk + 0.5);
            resolved_[key + "_h"] = std::to_string(ph);
            resolved_[key + "_s"] = std::to_string(ps);
            resolved_[key + "_l"] = std::to_string(pl);
            resolved_[key + "_hsl"] = std::to_string(ph) + "," + std::to_string(ps) + "," + std::to_string(pl);
            resolved_[key + "_w"] = std::to_string(pw);
            resolved_[key + "_hwb"] =
                std::to_string(ph) + "," + std::to_string(pw) + "%," + std::to_string(pbk) + "%";
        }
        for (const auto &[key, val] : subs_)
            resolved_[key] = val;
    }

    Substitutions subs_;
    bool isLight_ = false;
    std::map<std::string, std::string> resolved_;
    std::map<std::string, std::string> memo_;
    std::map<std::string, int> pr_;
    std::map<std::string, int> pg_;
    std::map<std::string, int> pb_;
    std::map<std::string, double> ph_;
    std::map<std::string, double> ps_;
    std::map<std::string, double> pl_;
    std::map<std::string, double> pw_;
    std::map<std::string, double> pbk_;
    std::vector<std::string> hex2_;
};

std::vector<std::string> awkRecords(const std::string &content)
{
    std::vector<std::string> records;
    std::size_t pos = 0;
    while (pos < content.size()) {
        const std::size_t nl = content.find('\n', pos);
        if (nl == std::string::npos) {
            records.push_back(content.substr(pos));
            break;
        }
        records.push_back(content.substr(pos, nl - pos));
        pos = nl + 1;
    }
    return records;
}

bool writeAll(int fd, std::string_view bytes)
{
    while (!bytes.empty()) {
        const ssize_t n = ::write(fd, bytes.data(), bytes.size());
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return false;
        }
        bytes.remove_prefix(static_cast<std::size_t>(n));
    }
    return true;
}

enum class Directive { None, Light, Else, End };

Directive directiveKind(const std::string &line)
{
    const std::string trimmed = trimAscii(line);
    if (trimmed.size() < 4 || !startsWith(trimmed, "{{") || !endsWith(trimmed, "}}"))
        return Directive::None;
    const std::string inner = trimAscii(std::string_view(trimmed).substr(2, trimmed.size() - 4));
    if (inner == "#light")
        return Directive::Light;
    if (inner == "#else")
        return Directive::Else;
    if (inner == "#end")
        return Directive::End;
    return Directive::None;
}

} // namespace

std::string formatAwkNumber(double value)
{
    char buf[64];
    std::snprintf(buf, sizeof(buf), "%.6g", value);
    return std::string(buf);
}

bool renderTemplates(const Substitutions &subs, const std::vector<TemplateJob> &jobs, std::string *error)
{
    Renderer renderer(subs);
    bool blockActive = false;
    bool blockTaking = true;
    std::string blockFile;
    std::map<std::string, int> outputFds;

    const auto closeOutputs = [&]() {
        for (const auto &[path, fd] : outputFds) {
            (void)path;
            if (fd >= 0)
                ::close(fd);
        }
        outputFds.clear();
    };
    const auto fail = [&](const std::string &message) {
        closeOutputs();
        if (error != nullptr)
            *error = message;
        return false;
    };

    for (const TemplateJob &job : jobs) {
        bool exists = false;
        const std::string content = fs::readFile(job.templatePath, &exists);
        if (!exists || !fs::isFile(job.templatePath))
            return fail("cannot read template: " + job.templatePath);
        if (job.outputPath.empty())
            return fail("template has no output path: " + job.templatePath);

        const std::vector<std::string> records = awkRecords(content);
        for (std::size_t lineIndex = 0; lineIndex < records.size(); lineIndex++) {
            const std::string &line = records[lineIndex];
            if (lineIndex == 0) {
                if (blockActive) {
                    warn("unterminated {{ #light }} block in " + blockFile
                         + " (missing {{ #end }}); resetting before rendering " + job.templatePath);
                    blockActive = false;
                    blockTaking = true;
                }
            }

            const Directive directive = directiveKind(line);
            bool skipLine = false;
            if (directive == Directive::Light) {
                if (blockActive) {
                    warn("nested {{ #light }} block, not supported (opened earlier in " + blockFile
                         + "), leaving this line as literal text");
                } else {
                    blockActive = true;
                    blockTaking = renderer.isLight();
                    blockFile = job.templatePath;
                    skipLine = true;
                }
            } else if (directive == Directive::Else) {
                if (!blockActive) {
                    warn("stray {{ #else }} with no open {{ #light }}, leaving as literal text");
                } else {
                    blockTaking = !blockTaking;
                    skipLine = true;
                }
            } else if (directive == Directive::End) {
                if (!blockActive) {
                    warn("stray {{ #end }} with no open {{ #light }}, leaving as literal text");
                } else {
                    blockActive = false;
                    blockTaking = true;
                    skipLine = true;
                }
            }
            if (skipLine)
                continue;
            if (blockActive && !blockTaking)
                continue;

            const std::string out = renderer.processLine(line);
            int fd = -1;
            const auto fdIt = outputFds.find(job.outputPath);
            if (fdIt == outputFds.end()) {
                fd = ::open(job.outputPath.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0666);
                if (fd < 0)
                    return fail("cannot open output " + job.outputPath + ": " + std::strerror(errno));
                outputFds[job.outputPath] = fd;
            } else {
                fd = fdIt->second;
            }
            std::string bytes = out;
            bytes.push_back('\n');
            if (!writeAll(fd, bytes))
                return fail("cannot write output " + job.outputPath + ": " + std::strerror(errno));
        }
    }
    closeOutputs();
    return true;
}

bool renderTemplateFiles(const std::string &subsFile, const std::string &outmapFile,
                         const std::vector<std::string> &templatePaths, std::string *error)
{
    const auto readPairs = [&](const std::string &path, const std::string &kind,
                               std::map<std::string, std::string> *pairs) {
        bool exists = false;
        const std::string content = fs::readFile(path, &exists);
        if (!exists || !fs::isFile(path)) {
            if (error != nullptr)
                *error = "cannot read " + kind + ": " + path;
            return false;
        }
        for (const std::string &line : awkRecords(content)) {
            const std::size_t sep = line.find('\x01');
            if (sep == std::string::npos)
                continue;
            (*pairs)[line.substr(0, sep)] = line.substr(sep + 1);
        }
        return true;
    };

    Substitutions subs;
    std::map<std::string, std::string> outmap;
    if (!readPairs(subsFile, "subs file", &subs))
        return false;
    if (!readPairs(outmapFile, "outmap file", &outmap))
        return false;

    std::vector<TemplateJob> jobs;
    jobs.reserve(templatePaths.size());
    for (const std::string &templatePath : templatePaths) {
        const auto it = outmap.find(templatePath);
        if (it == outmap.end()) {
            if (error != nullptr)
                *error = "template has no output path: " + templatePath;
            return false;
        }
        jobs.push_back(TemplateJob{templatePath, it->second});
    }
    return renderTemplates(subs, jobs, error);
}

} // namespace vb::theme
