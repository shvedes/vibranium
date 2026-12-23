#include "domains/hypr/hypreditor.h"

#include "core/text.h"

#include <charconv>
#include <cmath>
#include <cstdlib>
#include <limits>
#include <optional>

namespace vb::hypreditor {
namespace {

using Lines = std::vector<std::string>;
using Path = std::vector<std::string>;

struct LuaValue {
    enum class Kind { Bool, Number, String } kind = Kind::String;
    bool boolean = false;
    double number = 0;
    std::string str;
};

struct Bounds {
    bool valid = false;
    int start = 0;
    int end = 0;
    int depth = 0;
};

struct Root {
    bool error = false;
    std::string errorText;
    int start = 0;
    int end = 0;
};

const std::string &at(const Lines &lines, int i)
{
    return lines[static_cast<std::size_t>(i)];
}

std::string unescapeLuaString(const std::string &s)
{
    std::string out;
    for (std::size_t i = 0; i < s.size();) {
        if (s[i] == '\\' && i + 1 < s.size() && (s[i + 1] == '\\' || s[i + 1] == '"')) {
            out += s[i + 1];
            i += 2;
            continue;
        }
        out += s[i];
        i++;
    }
    return out;
}

std::string escapeLuaString(const std::string &s)
{
    return text::replaceAll(text::replaceAll(s, "\\", "\\\\"), "\"", "\\\"");
}

Lines readLines(const std::string &content)
{
    if (content.empty())
        return Lines();
    std::string body = content;
    if (body.back() == '\n')
        body.pop_back();
    return text::split(body, '\n');
}

std::string writeLines(const Lines &lines)
{
    if (lines.empty())
        return std::string();
    return text::join(lines, "\n") + "\n";
}

bool startsWith(const std::string &s, std::string_view prefix)
{
    return s.starts_with(prefix);
}

std::string detectIndentUnit(const Lines &lines)
{
    std::string minIndent;
    for (const std::string &line : lines) {
        const std::string stripped = text::trimmedLeft(line);
        if (stripped.empty() || startsWith(stripped, "--") || stripped == line)
            continue;
        const std::string lead = text::leadingSpace(line);
        if (!lead.empty() && (minIndent.empty() || lead.size() < minIndent.size()))
            minIndent = lead;
    }
    return minIndent.empty() ? std::string("    ") : minIndent;
}

std::string inferChildIndent(const Lines &lines, int secStart, int secEnd, const std::string &unit)
{
    int depth = 0;
    for (int i = secStart + 1; i < secEnd; i++) {
        const std::string stripped = text::trimmedLeft(at(lines, i));
        if (stripped.empty() || startsWith(stripped, "--")) {
            continue; // blank and comment lines say nothing about indentation
        } else if (stripped[0] == '}') {
            depth -= 1;
        } else {
            if (depth == 0)
                return text::leadingSpace(at(lines, i));
            if (text::contains(stripped, '{'))
                depth += 1;
        }
    }
    return text::leadingSpace(at(lines, secStart)) + unit;
}

bool isWordChar(char c)
{
    return text::isWordish(c) || c == '_';
}

std::string luaKeyFmt(const std::string &key)
{
    bool ident = !key.empty() && (text::isAsciiAlpha(key[0]) || static_cast<unsigned char>(key[0]) >= 0x80 || key[0] == '_');
    if (ident) {
        for (const char c : key) {
            if (!isWordChar(c)) {
                ident = false;
                break;
            }
        }
    }
    if (ident)
        return key;
    return "[\"" + escapeLuaString(key) + "\"]";
}

std::optional<std::string> serializeValue(const json::Value &value)
{
    if (value.isBool())
        return std::string(value.boolean() ? "true" : "false");
    if (value.isNumber())
        return json::numberToString(value.number());
    if (value.isString())
        return "\"" + escapeLuaString(value.str()) + "\"";
    return std::nullopt;
}

bool isDigit(char c)
{
    return text::isAsciiDigit(c);
}

// JS Number(string): strict decimal/exponent, hex, Infinity; "" is 0.
std::optional<double> jsNumber(const std::string &raw)
{
    const std::string s = text::trimmed(raw);
    if (s.empty())
        return 0.0;
    if (s == "Infinity" || s == "+Infinity")
        return std::numeric_limits<double>::infinity();
    if (s == "-Infinity")
        return -std::numeric_limits<double>::infinity();
    if (startsWith(s, "0x") || startsWith(s, "0X")) {
        long long parsed = 0;
        const char *begin = s.data() + 2;
        const char *end = s.data() + s.size();
        const auto res = std::from_chars(begin, end, parsed, 16);
        if (res.ec != std::errc() || res.ptr != end || begin == end)
            return std::nullopt;
        return static_cast<double>(parsed);
    }
    std::size_t i = 0;
    if (i < s.size() && (s[i] == '+' || s[i] == '-'))
        i++;
    bool anyDigit = false;
    while (i < s.size() && isDigit(s[i])) {
        i++;
        anyDigit = true;
    }
    if (i < s.size() && s[i] == '.') {
        i++;
        while (i < s.size() && isDigit(s[i])) {
            i++;
            anyDigit = true;
        }
    }
    if (!anyDigit)
        return std::nullopt;
    if (i < s.size() && (s[i] == 'e' || s[i] == 'E')) {
        i++;
        if (i < s.size() && (s[i] == '+' || s[i] == '-'))
            i++;
        bool expDigits = false;
        while (i < s.size() && isDigit(s[i])) {
            i++;
            expDigits = true;
        }
        if (!expDigits)
            return std::nullopt;
    }
    if (i != s.size())
        return std::nullopt;
    return std::strtod(s.c_str(), nullptr);
}

// /^-?[0-9]+(\.[0-9]+)?$/
bool decimalShape(const std::string &s)
{
    std::size_t i = 0;
    if (i < s.size() && s[i] == '-')
        i++;
    bool intDigits = false;
    while (i < s.size() && isDigit(s[i])) {
        i++;
        intDigits = true;
    }
    if (!intDigits)
        return false;
    if (i < s.size() && s[i] == '.') {
        i++;
        bool frac = false;
        while (i < s.size() && isDigit(s[i])) {
            i++;
            frac = true;
        }
        if (!frac)
            return false;
    }
    return i == s.size();
}

LuaValue parseTypedValue(const std::string &raw)
{
    LuaValue out;
    std::string s = text::trimmed(raw);
    if (!s.empty() && s.back() == ',')
        s = text::trimmed(s.substr(0, s.size() - 1));
    if (s == "true" || s == "false") {
        out.kind = LuaValue::Kind::Bool;
        out.boolean = s == "true";
        return out;
    }
    if (s.size() >= 2 && ((s.front() == '"' && s.back() == '"') || (s.front() == '\'' && s.back() == '\''))) {
        out.kind = LuaValue::Kind::String;
        out.str = unescapeLuaString(s.substr(1, s.size() - 2));
        return out;
    }
    const std::optional<double> asNumber = jsNumber(s);
    if (asNumber.has_value() && !s.empty()) {
        std::string replaced = text::trimmed(s);
        const std::size_t comma = replaced.find(',');
        if (comma != std::string::npos)
            replaced[comma] = '.';
        if (decimalShape(replaced)) {
            out.kind = LuaValue::Kind::Number;
            out.number = *asNumber;
            return out;
        }
    }
    if (decimalShape(text::trimmed(s))) {
        if (const std::optional<double> again = jsNumber(s)) {
            out.kind = LuaValue::Kind::Number;
            out.number = *again;
            return out;
        }
    }
    out.kind = LuaValue::Kind::String;
    out.str = s;
    return out;
}

std::optional<std::string> parseBracketKey(const std::string &token)
{
    const std::string s = text::trimmed(token);
    if (s.empty() || s[0] != '[')
        return std::nullopt;
    const std::size_t end = s.find(']');
    if (end == std::string::npos)
        return std::nullopt;
    const std::string inner = text::trimmed(s.substr(1, end - 1));
    if (inner.size() >= 2
        && ((inner.front() == '"' && inner.back() == '"') || (inner.front() == '\'' && inner.back() == '\'')))
        return inner.substr(1, inner.size() - 2);
    return std::nullopt;
}

std::optional<std::string> sectionName(const std::string &stripped)
{
    if (!stripped.empty() && stripped[0] == '[') {
        const std::size_t bracketEnd = stripped.find(']');
        if (bracketEnd == std::string::npos)
            return std::nullopt;
        const std::optional<std::string> name = parseBracketKey(stripped.substr(0, bracketEnd + 1));
        if (!name)
            return std::nullopt;
        const std::string rest = text::trimmedLeft(stripped.substr(bracketEnd + 1));
        if (rest.empty() || rest[0] != '=')
            return std::nullopt;
        const std::string afterEq = text::trimmedLeft(rest.substr(1));
        if (!afterEq.empty() && afterEq[0] == '{')
            return name;
        return std::nullopt;
    }
    std::size_t i = 0;
    while (i < stripped.size() && (isWordChar(stripped[i]) || stripped[i] == '-'))
        i++;
    if (i == 0)
        return std::nullopt;
    const std::string name = stripped.substr(0, i);
    const std::string rest = text::trimmedLeft(stripped.substr(i));
    if (rest.empty() || rest[0] != '=')
        return std::nullopt;
    const std::string after = text::trimmedLeft(rest.substr(1));
    if (!after.empty() && after[0] == '{')
        return name;
    return std::nullopt;
}

bool wordKey(const std::string &key)
{
    if (key.empty())
        return false;
    for (const char c : key) {
        if (!(isWordChar(c) || c == '-'))
            return false;
    }
    return true;
}

std::optional<std::string> optionKey(const std::string &stripped)
{
    if (!stripped.empty() && stripped[0] == '[') {
        if (stripped.find('=') == std::string::npos)
            return std::nullopt;
        const std::size_t bracketEnd = stripped.find(']');
        if (bracketEnd == std::string::npos)
            return std::nullopt;
        const std::optional<std::string> name = parseBracketKey(stripped.substr(0, bracketEnd + 1));
        if (!name)
            return std::nullopt;
        const std::string rest = text::trimmedLeft(stripped.substr(bracketEnd + 1));
        if (rest.empty() || rest[0] != '=')
            return std::nullopt;
        const std::string afterEq = text::trimmed(rest.substr(1));
        if (!startsWith(afterEq, "{"))
            return name;
        return std::nullopt;
    }
    const std::size_t eq = stripped.find('=');
    if (eq == std::string::npos)
        return std::nullopt;
    const std::string key = text::trimmed(stripped.substr(0, eq));
    if (wordKey(key)) {
        const std::string afterEq = text::trimmed(stripped.substr(eq + 1));
        if (afterEq.empty() || afterEq[0] != '{')
            return key;
    }
    return std::nullopt;
}

LuaValue optionValueTyped(const std::string &stripped)
{
    std::string raw;
    if (!stripped.empty() && stripped[0] == '[') {
        const std::size_t bracketEnd = stripped.find(']');
        const std::string rest = bracketEnd != std::string::npos ? stripped.substr(bracketEnd + 1) : std::string();
        const std::size_t eq = rest.find('=');
        raw = eq != std::string::npos ? rest.substr(eq + 1) : std::string();
    } else {
        const std::size_t eq = stripped.find('=');
        raw = eq != std::string::npos ? stripped.substr(eq + 1) : std::string();
    }
    return parseTypedValue(raw);
}

int resolveOccurrence(int count, int occurrence)
{
    if (count == 0)
        return -1;
    const int idx = occurrence > 0 ? occurrence : count + occurrence + 1;
    if (idx < 1 || idx > count)
        return -1;
    return idx - 1;
}

int braceDelta(const std::string &inner)
{
    return text::count(inner, '{') - text::count(inner, '}');
}

std::vector<Bounds> findTopLevelCalls(const Lines &lines, std::string_view prefix)
{
    std::vector<Bounds> results;
    const int n = static_cast<int>(lines.size());
    int i = 0;
    while (i < n) {
        const std::string stripped = text::trimmedLeft(at(lines, i));
        if (startsWith(stripped, prefix)) {
            Bounds bounds;
            bounds.valid = true;
            bounds.start = i;
            int braceDepth = 1;
            int j = i + 1;
            while (j < n && braceDepth > 0) {
                const std::string inner = text::trimmedLeft(at(lines, j));
                if (!startsWith(inner, "--"))
                    braceDepth += braceDelta(inner);
                j += 1;
            }
            bounds.end = j - 1;
            results.push_back(bounds);
            i = j;
        } else {
            i += 1;
        }
    }
    return results;
}

std::vector<Bounds> findAllSectionBounds(const Lines &lines, const Path &path, int startLine, int endLine)
{
    std::vector<Bounds> results;
    Path currentPath;
    int i = startLine;
    const int n = static_cast<int>(lines.size());
    while (i <= endLine && i < n) {
        const std::string stripped = text::trimmedLeft(at(lines, i));
        if (stripped.empty() || startsWith(stripped, "--")) {
            i += 1;
        } else if (stripped[0] == '}') {
            if (!currentPath.empty())
                currentPath.pop_back();
            i += 1;
        } else if (const std::optional<std::string> name = sectionName(stripped)) {
            currentPath.push_back(*name);
            if (currentPath == path) {
                const int depth = static_cast<int>(currentPath.size()) - 1;
                int braceDepth = 1;
                int j = i + 1;
                while (j <= endLine && j < n && braceDepth > 0) {
                    const std::string inner = text::trimmedLeft(at(lines, j));
                    if (!startsWith(inner, "--"))
                        braceDepth += braceDelta(inner);
                    j += 1;
                }
                Bounds bounds;
                bounds.valid = true;
                bounds.start = i;
                bounds.end = j - 1;
                bounds.depth = depth;
                results.push_back(bounds);
                currentPath.pop_back();
                i = j;
            } else {
                i += 1;
            }
        } else {
            i += 1;
        }
    }
    return results;
}

Bounds findSectionBounds(const Lines &lines, const Path &path, int startLine, int endLine, int occurrence)
{
    const std::vector<Bounds> all = findAllSectionBounds(lines, path, startLine, endLine);
    const int idx = resolveOccurrence(static_cast<int>(all.size()), occurrence);
    if (idx < 0)
        return Bounds();
    return all[static_cast<std::size_t>(idx)];
}

int findOptionInSection(const Lines &lines, int secStart, int secEnd, const std::string &name)
{
    int depth = 0;
    for (int i = secStart + 1; i < secEnd; i++) {
        const std::string stripped = text::trimmedLeft(at(lines, i));
        if (stripped.empty() || startsWith(stripped, "--"))
            continue;
        if (text::contains(stripped, '{')) {
            depth += text::count(stripped, '{');
        } else if (text::contains(stripped, '}')) {
            depth -= text::count(stripped, '}');
        } else if (depth == 0) {
            const std::optional<std::string> key = optionKey(stripped);
            if (key && *key == name)
                return i;
        }
    }
    return -1;
}

struct Opts {
    std::string scope = "config";
    std::string output;
    bool hasOutput = false;
    int occurrence = 1;
};

Opts parseOpts(const json::Value &opts)
{
    Opts out;
    const json::Value &scopeValue = opts["scope"];
    if (scopeValue.isString() && !scopeValue.str().empty())
        out.scope = scopeValue.str();
    if (const json::Value *outputValue = opts.find("output"); outputValue != nullptr && !outputValue->isNull()) {
        out.output = outputValue->toString();
        out.hasOutput = true;
    }
    const json::Value &occurrenceValue = opts["occurrence"];
    if (occurrenceValue.isNumber()) {
        const int occ = static_cast<int>(occurrenceValue.number());
        out.occurrence = occ != 0 ? occ : 1;
    }
    return out;
}

void insertAt(Lines *lines, int pos, std::string line)
{
    lines->insert(lines->begin() + pos, std::move(line));
}

Root getScopeRoot(Lines *lines, const Opts &opts, int occurrence, const std::string &unit, bool create)
{
    Root root;
    if (opts.scope == "config") {
        const std::vector<Bounds> calls = findTopLevelCalls(*lines, "hl.config({");
        if (calls.empty()) {
            if (!create) {
                root.error = true;
                root.errorText = "not found";
                return root;
            }
            const int n = static_cast<int>(lines->size());
            lines->push_back("hl.config({");
            lines->push_back("})");
            root.start = n;
            root.end = n + 1;
            return root;
        }
        root.start = calls.back().start;
        root.end = calls.back().end;
        return root;
    }
    if (opts.scope == "monitor") {
        const std::vector<Bounds> calls = findTopLevelCalls(*lines, "hl.monitor({");
        std::vector<Bounds> matches;
        for (const Bounds &call : calls) {
            const int optionLine = findOptionInSection(*lines, call.start, call.end, "output");
            if (optionLine >= 0) {
                const LuaValue value = optionValueTyped(text::trimmedLeft(at(*lines, optionLine)));
                if (value.kind == LuaValue::Kind::String && value.str == opts.output)
                    matches.push_back(call);
            }
        }
        if (matches.empty()) {
            if (!create) {
                root.error = true;
                root.errorText = "not found";
                return root;
            }
            const int n = static_cast<int>(lines->size());
            lines->push_back("hl.monitor({");
            lines->push_back(unit + "output = \"" + escapeLuaString(opts.output) + "\",");
            lines->push_back("})");
            root.start = n;
            root.end = n + 2;
            return root;
        }
        const int idx = resolveOccurrence(static_cast<int>(matches.size()), occurrence);
        if (idx < 0) {
            root.error = true;
            root.errorText = "not found";
            return root;
        }
        root.start = matches[static_cast<std::size_t>(idx)].start;
        root.end = matches[static_cast<std::size_t>(idx)].end;
        return root;
    }
    root.error = true;
    root.errorText = "invalid scope";
    return root;
}

Bounds rootBounds(const Root &root)
{
    Bounds b;
    b.valid = true;
    b.start = root.start;
    b.end = root.end;
    return b;
}

Bounds findExistingPrefix(const Lines &lines, const Bounds &root, const Path &path, int occurrence)
{
    for (int d = static_cast<int>(path.size()); d >= 1; d--) {
        const int occ = d == static_cast<int>(path.size()) ? occurrence : 1;
        const Path prefix(path.begin(), path.begin() + d);
        Bounds bounds = findSectionBounds(lines, prefix, root.start, root.end, occ);
        if (bounds.valid) {
            bounds.depth = d;
            return bounds;
        }
    }
    Bounds fallback = root;
    fallback.depth = 0;
    return fallback;
}

Bounds resolveSection(Lines *lines, Root *root, const Path &path, int occurrence, const std::string &unit)
{
    if (path.empty())
        return rootBounds(*root);
    const Bounds hit = findExistingPrefix(*lines, rootBounds(*root), path, occurrence);
    if (hit.depth == static_cast<int>(path.size()))
        return hit;
    const int depth = hit.depth;
    const int insertPos = hit.end;
    const std::string baseIndent = inferChildIndent(*lines, hit.start, hit.end, unit);
    Lines toInsert;
    if (insertPos - 1 >= 0) {
        const std::string prev = text::trimmed(at(*lines, insertPos - 1));
        if (prev == "}," || prev == "}")
            toInsert.emplace_back();
    }
    for (int i = depth; i < static_cast<int>(path.size()); i++)
        toInsert.push_back(baseIndent + text::repeat(unit, i - depth) + luaKeyFmt(path[static_cast<std::size_t>(i)])
                           + " = {");
    const int levels = static_cast<int>(path.size()) - depth;
    for (int i = levels - 1; i >= 0; i--)
        toInsert.push_back(baseIndent + text::repeat(unit, i) + "},");
    const int blank = !toInsert.empty() && toInsert[0].empty() ? 1 : 0;
    const int targetStart = insertPos + blank + (levels - 1);
    for (int k = static_cast<int>(toInsert.size()) - 1; k >= 0; k--)
        insertAt(lines, insertPos, toInsert[static_cast<std::size_t>(k)]);
    root->end += static_cast<int>(toInsert.size());
    Bounds bounds;
    bounds.valid = true;
    bounds.start = targetStart;
    bounds.end = targetStart + 1;
    return bounds;
}

void writeScalarOption(Lines *lines, Root *root, const Path &sectionPath, const std::string &optionName,
                       const std::string &luaValue, int occurrence, const std::string &unit)
{
    const std::string optKey = luaKeyFmt(optionName);
    const std::string assignment = optKey + " = " + luaValue + ",";
    if (sectionPath.empty()) {
        for (int i = root->start + 1; i < root->end; i++) {
            const std::string stripped = text::trimmedLeft(at(*lines, i));
            if (stripped.empty() || startsWith(stripped, "--"))
                continue;
            const std::optional<std::string> key = optionKey(stripped);
            if (key && *key == optionName) {
                (*lines)[static_cast<std::size_t>(i)] = text::leadingSpace(at(*lines, i)) + assignment;
                return;
            }
        }
        const std::string childIndent = inferChildIndent(*lines, root->start, root->end, unit);
        insertAt(lines, root->start + 1, childIndent + assignment);
        root->end += 1;
        return;
    }
    const Bounds hit = findExistingPrefix(*lines, rootBounds(*root), sectionPath, occurrence);
    if (hit.depth == static_cast<int>(sectionPath.size())) {
        const int optLine = findOptionInSection(*lines, hit.start, hit.end, optionName);
        if (optLine >= 0) {
            (*lines)[static_cast<std::size_t>(optLine)] = text::leadingSpace(at(*lines, optLine)) + assignment;
        } else {
            const std::string optIndent = inferChildIndent(*lines, hit.start, hit.end, unit);
            insertAt(lines, hit.end, optIndent + assignment);
            root->end += 1;
        }
        return;
    }
    const int depth = hit.depth;
    const int insertPos = hit.end;
    const std::string baseIndent = inferChildIndent(*lines, hit.start, hit.end, unit);
    Lines toInsert;
    if (insertPos - 1 >= 0) {
        const std::string prev = text::trimmed(at(*lines, insertPos - 1));
        if (prev == "}," || prev == "}")
            toInsert.emplace_back();
    }
    for (int i = depth; i < static_cast<int>(sectionPath.size()); i++)
        toInsert.push_back(baseIndent + text::repeat(unit, i - depth)
                           + luaKeyFmt(sectionPath[static_cast<std::size_t>(i)]) + " = {");
    const int lvl = static_cast<int>(sectionPath.size()) - depth;
    toInsert.push_back(baseIndent + text::repeat(unit, lvl) + assignment);
    for (int i = lvl - 1; i >= 0; i--)
        toInsert.push_back(baseIndent + text::repeat(unit, i) + "},");
    for (int k = static_cast<int>(toInsert.size()) - 1; k >= 0; k--)
        insertAt(lines, insertPos, toInsert[static_cast<std::size_t>(k)]);
    root->end += static_cast<int>(toInsert.size());
}

Result fail(const std::string &error)
{
    Result result;
    result.error = error;
    return result;
}

std::string checkOpts(const Opts &opts)
{
    if (opts.scope != "config" && opts.scope != "monitor")
        return "invalid scope";
    if (opts.scope == "monitor" && !opts.hasOutput)
        return "opts.output is required when scope is 'monitor'";
    return std::string();
}

} // namespace

json::Value Result::toJson() const
{
    switch (kind) {
    case Kind::Bool: return json::Value(boolean);
    case Kind::Number: return json::Value(number);
    case Kind::String: return json::Value(str);
    case Kind::None: return json::Value();
    }
    return json::Value();
}

Result getContent(const std::string &content, const std::vector<std::string> &path, const json::Value &optsJson)
{
    const Opts opts = parseOpts(optsJson);
    if (const std::string problem = checkOpts(opts); !problem.empty())
        return fail(problem);
    if (path.empty())
        return fail("path must include an option name");
    const Lines lines = readLines(content);
    const std::string unit = detectIndentUnit(lines);
    Lines scratch = lines;
    const Root root = getScopeRoot(&scratch, opts, opts.occurrence, unit, false);
    if (root.error)
        return fail(root.errorText);
    const Path sectionPath(path.begin(), path.end() - 1);
    const std::string &optionName = path.back();
    const Bounds section = sectionPath.empty()
        ? rootBounds(root)
        : findSectionBounds(lines, sectionPath, root.start, root.end, opts.occurrence);
    if (!section.valid)
        return fail("not found");
    const int optLine = findOptionInSection(lines, section.start, section.end, optionName);
    if (optLine < 0)
        return fail("not found");
    const LuaValue value = optionValueTyped(text::trimmedLeft(at(lines, optLine)));
    Result result;
    result.ok = true;
    result.kind = value.kind == LuaValue::Kind::Bool ? Result::Kind::Bool
        : value.kind == LuaValue::Kind::Number      ? Result::Kind::Number
                                                    : Result::Kind::String;
    result.boolean = value.boolean;
    result.number = value.number;
    result.str = value.str;
    return result;
}

Result editContent(const std::string &content, const std::vector<std::string> &path, const json::Value &value,
                   const json::Value &optsJson)
{
    const Opts opts = parseOpts(optsJson);
    if (const std::string problem = checkOpts(opts); !problem.empty())
        return fail(problem);
    const bool isBatch = value.isObject();
    if (isBatch) {
        for (const auto &[key, item] : value.members()) {
            (void)key;
            if (item.isObject() || item.isArray())
                return fail("nested table values not supported");
            if (item.isString() && item.str().empty())
                return fail("empty value");
            if (!item.isBool() && !item.isNumber() && !item.isString())
                return fail("unsupported value type");
        }
    } else {
        if (!value.isBool() && !value.isNumber() && !value.isString())
            return fail("unsupported value type");
        if (value.isString() && value.str().empty())
            return fail("empty value");
    }
    Lines lines = readLines(content);
    const std::string unit = detectIndentUnit(lines);
    if (isBatch) {
        Root root = getScopeRoot(&lines, opts, opts.occurrence, unit, true);
        if (root.error)
            return fail(root.errorText);
        const Bounds section = resolveSection(&lines, &root, path, opts.occurrence, unit);
        if (!section.valid)
            return fail("section not found");
        std::vector<std::pair<std::string, std::string>> toInsert;
        for (const auto &[key, item] : value.members()) {
            const std::string serialized = *serializeValue(item);
            const int optLine = findOptionInSection(lines, section.start, section.end, key);
            if (optLine >= 0)
                lines[static_cast<std::size_t>(optLine)] =
                    text::leadingSpace(at(lines, optLine)) + luaKeyFmt(key) + " = " + serialized + ",";
            else
                toInsert.emplace_back(key, serialized);
        }
        if (!toInsert.empty()) {
            const std::string indent = inferChildIndent(lines, section.start, section.end, unit);
            if (path.empty()) {
                for (const auto &[key, serialized] : toInsert)
                    insertAt(&lines, section.start + 1, indent + luaKeyFmt(key) + " = " + serialized + ",");
            } else {
                for (int k = static_cast<int>(toInsert.size()) - 1; k >= 0; k--) {
                    const auto &[key, serialized] = toInsert[static_cast<std::size_t>(k)];
                    insertAt(&lines, section.end, indent + luaKeyFmt(key) + " = " + serialized + ",");
                }
            }
            root.end += static_cast<int>(toInsert.size());
        }
        Result result;
        result.ok = true;
        result.content = writeLines(lines);
        return result;
    }
    if (path.empty())
        return fail("path must include an option name");
    const Path sectionPath(path.begin(), path.end() - 1);
    const std::string serialized = *serializeValue(value);
    Root root = getScopeRoot(&lines, opts, opts.occurrence, unit, true);
    if (root.error)
        return fail(root.errorText);
    writeScalarOption(&lines, &root, sectionPath, path.back(), serialized, opts.occurrence, unit);
    Result result;
    result.ok = true;
    result.content = writeLines(lines);
    return result;
}

} // namespace vb::hypreditor
