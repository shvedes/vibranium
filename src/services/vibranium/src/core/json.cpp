#include "core/json.h"

#include <algorithm>
#include <charconv>
#include <cmath>
#include <cstdlib>
#include <cstring>
#include <limits>

namespace vb::json {
namespace {

const Value kNull;
const std::string kEmpty;

void appendUtf8(std::string &out, uint32_t cp)
{
    if (cp < 0x80) {
        out += static_cast<char>(cp);
    } else if (cp < 0x800) {
        out += static_cast<char>(0xC0 | (cp >> 6));
        out += static_cast<char>(0x80 | (cp & 0x3F));
    } else if (cp < 0x10000) {
        out += static_cast<char>(0xE0 | (cp >> 12));
        out += static_cast<char>(0x80 | ((cp >> 6) & 0x3F));
        out += static_cast<char>(0x80 | (cp & 0x3F));
    } else {
        out += static_cast<char>(0xF0 | (cp >> 18));
        out += static_cast<char>(0x80 | ((cp >> 12) & 0x3F));
        out += static_cast<char>(0x80 | ((cp >> 6) & 0x3F));
        out += static_cast<char>(0x80 | (cp & 0x3F));
    }
}

struct Parser {
    std::string_view text;
    std::size_t pos = 0;
    std::string error;

    bool fail(const char *message)
    {
        if (error.empty())
            error = message;
        return false;
    }

    void skipSpaces()
    {
        while (pos < text.size()) {
            const char ch = text[pos];
            if (ch == ' ' || ch == '\t' || ch == '\n' || ch == '\r')
                pos++;
            else
                break;
        }
    }

    bool literal(std::string_view word)
    {
        if (text.substr(pos, word.size()) != word)
            return false;
        pos += word.size();
        return true;
    }

    bool hex4(uint32_t *out)
    {
        if (pos + 4 > text.size())
            return fail("bad unicode escape");
        uint32_t value = 0;
        for (int i = 0; i < 4; i++) {
            const char ch = text[pos + i];
            value <<= 4;
            if (ch >= '0' && ch <= '9')
                value += static_cast<uint32_t>(ch - '0');
            else if (ch >= 'a' && ch <= 'f')
                value += static_cast<uint32_t>(ch - 'a' + 10);
            else if (ch >= 'A' && ch <= 'F')
                value += static_cast<uint32_t>(ch - 'A' + 10);
            else
                return fail("bad unicode escape");
        }
        pos += 4;
        *out = value;
        return true;
    }

    bool string(std::string *out)
    {
        pos++; // opening quote
        std::string result;
        while (pos < text.size()) {
            const unsigned char ch = static_cast<unsigned char>(text[pos++]);
            if (ch == '"') {
                *out = std::move(result);
                return true;
            }
            if (ch == '\\') {
                if (pos >= text.size())
                    return fail("unterminated escape");
                const char esc = text[pos++];
                switch (esc) {
                case '"': result += '"'; break;
                case '\\': result += '\\'; break;
                case '/': result += '/'; break;
                case 'b': result += '\b'; break;
                case 'f': result += '\f'; break;
                case 'n': result += '\n'; break;
                case 'r': result += '\r'; break;
                case 't': result += '\t'; break;
                case 'u': {
                    uint32_t unit = 0;
                    if (!hex4(&unit))
                        return false;
                    // A high surrogate followed by an escaped low
                    // surrogate joins into one code point; a lone
                    // surrogate survives as WTF-8.
                    if (unit >= 0xD800 && unit <= 0xDBFF && pos + 6 <= text.size()
                        && text[pos] == '\\' && text[pos + 1] == 'u') {
                        const std::size_t save = pos;
                        pos += 2;
                        uint32_t low = 0;
                        if (hex4(&low) && low >= 0xDC00 && low <= 0xDFFF) {
                            appendUtf8(result, 0x10000 + ((unit - 0xD800) << 10) + (low - 0xDC00));
                            break;
                        }
                        error.clear();
                        pos = save;
                    }
                    appendUtf8(result, unit);
                    break;
                }
                default:
                    return fail("invalid escape");
                }
                continue;
            }
            if (ch < 0x20)
                return fail("control character in string");
            result += static_cast<char>(ch);
        }
        return fail("unterminated string");
    }

    static bool digit(char ch) { return ch >= '0' && ch <= '9'; }

    bool number(Value *out)
    {
        const std::size_t start = pos;
        if (pos < text.size() && text[pos] == '-')
            pos++;
        if (pos >= text.size())
            return fail("invalid number");
        if (text[pos] == '0') {
            pos++;
        } else if (text[pos] >= '1' && text[pos] <= '9') {
            while (pos < text.size() && digit(text[pos]))
                pos++;
        } else {
            return fail("invalid number");
        }
        if (pos < text.size() && text[pos] == '.') {
            pos++;
            if (pos >= text.size() || !digit(text[pos]))
                return fail("invalid number");
            while (pos < text.size() && digit(text[pos]))
                pos++;
        }
        if (pos < text.size() && (text[pos] == 'e' || text[pos] == 'E')) {
            pos++;
            if (pos < text.size() && (text[pos] == '+' || text[pos] == '-'))
                pos++;
            if (pos >= text.size() || !digit(text[pos]))
                return fail("invalid number");
            while (pos < text.size() && digit(text[pos]))
                pos++;
        }
        double value = 0;
        const auto res = std::from_chars(text.data() + start, text.data() + pos, value);
        if (res.ec == std::errc::result_out_of_range) {
            // from_chars leaves the value untouched on overflow; JS
            // reads overflow as +-Infinity and underflow as 0.
            const std::string token(text.substr(start, pos - start));
            value = std::strtod(token.c_str(), nullptr);
        } else if (res.ec != std::errc()) {
            return fail("invalid number");
        }
        *out = Value(value);
        return true;
    }

    bool value(Value *out, int depth)
    {
        if (depth > 512)
            return fail("nesting too deep");
        skipSpaces();
        if (pos >= text.size())
            return fail("unexpected end of input");
        const char ch = text[pos];
        if (ch == '{')
            return object(out, depth);
        if (ch == '[')
            return array(out, depth);
        if (ch == '"') {
            std::string s;
            if (!string(&s))
                return false;
            *out = Value(std::move(s));
            return true;
        }
        if (ch == 't') {
            if (!literal("true"))
                return fail("invalid literal");
            *out = Value(true);
            return true;
        }
        if (ch == 'f') {
            if (!literal("false"))
                return fail("invalid literal");
            *out = Value(false);
            return true;
        }
        if (ch == 'n') {
            if (!literal("null"))
                return fail("invalid literal");
            *out = Value();
            return true;
        }
        return number(out);
    }

    bool object(Value *out, int depth)
    {
        pos++;
        Value result = Value::object();
        skipSpaces();
        if (pos < text.size() && text[pos] == '}') {
            pos++;
            *out = std::move(result);
            return true;
        }
        for (;;) {
            skipSpaces();
            if (pos >= text.size() || text[pos] != '"')
                return fail("expected object key");
            std::string key;
            if (!string(&key))
                return false;
            skipSpaces();
            if (pos >= text.size() || text[pos] != ':')
                return fail("expected ':'");
            pos++;
            Value member;
            if (!value(&member, depth + 1))
                return false;
            result.set(key, std::move(member));
            skipSpaces();
            if (pos < text.size() && text[pos] == ',') {
                pos++;
                continue;
            }
            if (pos < text.size() && text[pos] == '}') {
                pos++;
                break;
            }
            return fail("expected ',' or '}'");
        }
        *out = std::move(result);
        return true;
    }

    bool array(Value *out, int depth)
    {
        pos++;
        Value result = Value::array();
        skipSpaces();
        if (pos < text.size() && text[pos] == ']') {
            pos++;
            *out = std::move(result);
            return true;
        }
        for (;;) {
            Value member;
            if (!value(&member, depth + 1))
                return false;
            result.items().push_back(std::move(member));
            skipSpaces();
            if (pos < text.size() && text[pos] == ',') {
                pos++;
                continue;
            }
            if (pos < text.size() && text[pos] == ']') {
                pos++;
                break;
            }
            return fail("expected ',' or ']'");
        }
        *out = std::move(result);
        return true;
    }
};

void writeJs(std::string &out, const Value &value, int indent, int depth)
{
    switch (value.type()) {
    case Value::Type::Null: out += "null"; return;
    case Value::Type::Bool: out += value.boolean() ? "true" : "false"; return;
    case Value::Type::Number: out += numberToString(value.number()); return;
    case Value::Type::String: appendQuoted(out, value.str()); return;
    case Value::Type::Array: {
        if (value.items().empty()) {
            out += "[]";
            return;
        }
        out += '[';
        bool first = true;
        for (const Value &item : value.items()) {
            if (!first)
                out += ',';
            first = false;
            if (indent >= 0) {
                out += '\n';
                out.append(static_cast<std::size_t>(indent * (depth + 1)), ' ');
            }
            writeJs(out, item, indent, depth + 1);
        }
        if (indent >= 0) {
            out += '\n';
            out.append(static_cast<std::size_t>(indent * depth), ' ');
        }
        out += ']';
        return;
    }
    case Value::Type::Object: {
        if (value.members().empty()) {
            out += "{}";
            return;
        }
        out += '{';
        bool first = true;
        for (const auto &[key, member] : value.members()) {
            if (!first)
                out += ',';
            first = false;
            if (indent >= 0) {
                out += '\n';
                out.append(static_cast<std::size_t>(indent * (depth + 1)), ' ');
            }
            appendQuoted(out, key);
            out += ':';
            if (indent >= 0)
                out += ' ';
            writeJs(out, member, indent, depth + 1);
        }
        if (indent >= 0) {
            out += '\n';
            out.append(static_cast<std::size_t>(indent * depth), ' ');
        }
        out += '}';
        return;
    }
    }
}

std::vector<const Value::Member *> sortedMembers(const Value &value)
{
    std::vector<const Value::Member *> out;
    out.reserve(value.members().size());
    for (const auto &member : value.members())
        out.push_back(&member);
    std::sort(out.begin(), out.end(),
              [](const Value::Member *a, const Value::Member *b) { return a->first < b->first; });
    return out;
}

// QJsonDocument writer layout: compact has no spaces; pretty indents
// 4 spaces per level, an empty container still opens a line, and only
// the outermost container ends with a newline.
void writeWire(std::string &out, const Value &value, bool pretty, int depth)
{
    switch (value.type()) {
    case Value::Type::Null: out += "null"; return;
    case Value::Type::Bool: out += value.boolean() ? "true" : "false"; return;
    case Value::Type::Number: out += numberToString(value.number()); return;
    case Value::Type::String: appendQuoted(out, value.str()); return;
    case Value::Type::Array: {
        out += pretty ? "[\n" : "[";
        const auto &items = value.items();
        for (std::size_t i = 0; i < items.size(); i++) {
            if (pretty)
                out.append(static_cast<std::size_t>(4 * (depth + 1)), ' ');
            writeWire(out, items[i], pretty, depth + 1);
            if (i + 1 < items.size())
                out += pretty ? ",\n" : ",";
            else if (pretty)
                out += '\n';
        }
        if (pretty)
            out.append(static_cast<std::size_t>(4 * depth), ' ');
        out += ']';
        return;
    }
    case Value::Type::Object: {
        out += pretty ? "{\n" : "{";
        const auto members = sortedMembers(value);
        for (std::size_t i = 0; i < members.size(); i++) {
            if (pretty)
                out.append(static_cast<std::size_t>(4 * (depth + 1)), ' ');
            appendQuoted(out, members[i]->first);
            out += pretty ? ": " : ":";
            writeWire(out, members[i]->second, pretty, depth + 1);
            if (i + 1 < members.size())
                out += pretty ? ",\n" : ",";
            else if (pretty)
                out += '\n';
        }
        if (pretty)
            out.append(static_cast<std::size_t>(4 * depth), ' ');
        out += '}';
        return;
    }
    }
}

} // namespace

Value Value::stringArray(const std::vector<std::string> &items)
{
    Value out = array();
    out.array_.reserve(items.size());
    for (const std::string &item : items)
        out.array_.emplace_back(item);
    return out;
}

int Value::toInt(int fallback) const
{
    if (type_ != Type::Number || !std::isfinite(number_) || std::floor(number_) != number_)
        return fallback;
    if (number_ < static_cast<double>(std::numeric_limits<int>::min())
        || number_ > static_cast<double>(std::numeric_limits<int>::max()))
        return fallback;
    return static_cast<int>(number_);
}

uint64_t Value::toUint64() const
{
    if (type_ == Type::Number) {
        if (!std::isfinite(number_) || number_ <= 0)
            return 0;
        if (number_ >= 18446744073709551616.0)
            return std::numeric_limits<uint64_t>::max();
        return static_cast<uint64_t>(number_);
    }
    if (type_ == Type::String) {
        uint64_t out = 0;
        const auto res = std::from_chars(str_.data(), str_.data() + str_.size(), out);
        return res.ec == std::errc() && res.ptr == str_.data() + str_.size() ? out : 0;
    }
    if (type_ == Type::Bool)
        return bool_ ? 1 : 0;
    return 0;
}

const std::string &Value::toString() const
{
    return type_ == Type::String ? str_ : kEmpty;
}

std::string Value::toString(std::string_view fallback) const
{
    return type_ == Type::String ? str_ : std::string(fallback);
}

const Value *Value::find(std::string_view key) const
{
    if (type_ != Type::Object)
        return nullptr;
    for (const auto &member : object_) {
        if (member.first == key)
            return &member.second;
    }
    return nullptr;
}

Value *Value::find(std::string_view key)
{
    if (type_ != Type::Object)
        return nullptr;
    for (auto &member : object_) {
        if (member.first == key)
            return &member.second;
    }
    return nullptr;
}

const Value &Value::operator[](std::string_view key) const
{
    const Value *found = find(key);
    return found != nullptr ? *found : kNull;
}

Value &Value::set(std::string_view key, Value value)
{
    if (type_ != Type::Object)
        *this = object();
    for (auto &member : object_) {
        if (member.first == key) {
            member.second = std::move(value);
            return member.second;
        }
    }
    object_.emplace_back(std::string(key), std::move(value));
    return object_.back().second;
}

bool Value::remove(std::string_view key)
{
    if (type_ != Type::Object)
        return false;
    for (auto it = object_.begin(); it != object_.end(); ++it) {
        if (it->first == key) {
            object_.erase(it);
            return true;
        }
    }
    return false;
}

void Value::push(Value value)
{
    if (type_ != Type::Array)
        *this = array();
    array_.push_back(std::move(value));
}

std::size_t Value::size() const
{
    if (type_ == Type::Array)
        return array_.size();
    if (type_ == Type::Object)
        return object_.size();
    return 0;
}

bool parse(std::string_view text, Value *out, std::string *error)
{
    Parser parser;
    parser.text = text;
    Value result;
    bool ok = parser.value(&result, 0);
    if (ok) {
        parser.skipSpaces();
        if (parser.pos != text.size()) {
            ok = false;
            parser.error = "trailing input";
        }
    }
    if (!ok) {
        if (error != nullptr)
            *error = parser.error;
        return false;
    }
    *out = std::move(result);
    return true;
}

void appendQuoted(std::string &out, std::string_view text)
{
    out += '"';
    for (const char c : text) {
        const unsigned char ch = static_cast<unsigned char>(c);
        switch (ch) {
        case '"': out += "\\\""; break;
        case '\\': out += "\\\\"; break;
        case '\b': out += "\\b"; break;
        case '\f': out += "\\f"; break;
        case '\n': out += "\\n"; break;
        case '\r': out += "\\r"; break;
        case '\t': out += "\\t"; break;
        default:
            if (ch < 0x20) {
                static const char hex[] = "0123456789abcdef";
                out += "\\u00";
                out += hex[ch >> 4];
                out += hex[ch & 0xF];
            } else {
                out += c;
            }
        }
    }
    out += '"';
}

std::string stringify(const Value &value, int indent)
{
    std::string out;
    writeJs(out, value, indent, 0);
    return out;
}

std::string dump(const Value &value)
{
    std::string out;
    writeWire(out, value, false, 0);
    return out;
}

std::string dumpPretty(const Value &value)
{
    std::string out;
    writeWire(out, value, true, 0);
    out += '\n';
    return out;
}

// ECMAScript Number::toString: std::to_chars supplies the shortest
// round-trip digit string (the same digits V8 derives); the ECMA-262
// rules then pick plain, fractional or exponent notation from the
// decimal point position n and digit count k.
std::string numberToString(double value)
{
    if (std::isnan(value) || std::isinf(value))
        return "null";
    if (value == 0)
        return "0";
    const bool negative = value < 0;
    const double magnitude = negative ? -value : value;

    char buffer[64];
    const auto converted =
        std::to_chars(buffer, buffer + sizeof(buffer), magnitude, std::chars_format::scientific);
    const std::string_view raw(buffer, static_cast<std::size_t>(converted.ptr - buffer));

    const std::size_t ePos = raw.find('e');
    const std::string_view mantissa = raw.substr(0, ePos);
    int explicitExp = 0;
    if (ePos != std::string_view::npos) {
        std::string_view expText = raw.substr(ePos + 1);
        if (!expText.empty() && expText[0] == '+')
            expText.remove_prefix(1);
        std::from_chars(expText.data(), expText.data() + expText.size(), explicitExp);
    }
    std::string digits;
    int exponent10 = explicitExp;
    const std::size_t dot = mantissa.find('.');
    if (dot != std::string_view::npos) {
        digits = std::string(mantissa.substr(0, dot)) + std::string(mantissa.substr(dot + 1));
        exponent10 -= static_cast<int>(mantissa.size() - dot - 1);
    } else {
        digits = std::string(mantissa);
    }
    std::size_t first = 0;
    while (first < digits.size() && digits[first] == '0')
        first++;
    digits.erase(0, first);
    while (digits.size() > 1 && digits.back() == '0') {
        digits.pop_back();
        exponent10++;
    }
    const int k = static_cast<int>(digits.size());
    const int n = exponent10 + k;

    std::string body;
    if (k <= n && n <= 21) {
        body = digits + std::string(static_cast<std::size_t>(n - k), '0');
    } else if (0 < n && n <= 21) {
        body = digits.substr(0, static_cast<std::size_t>(n)) + '.' + digits.substr(static_cast<std::size_t>(n));
    } else if (-6 < n && n <= 0) {
        body = "0." + std::string(static_cast<std::size_t>(-n), '0') + digits;
    } else {
        const int exp = n - 1;
        const std::string expText = std::to_string(exp < 0 ? -exp : exp);
        const char *sign = exp < 0 ? "-" : "+";
        if (k == 1)
            body = digits + 'e' + sign + expText;
        else
            body = digits.substr(0, 1) + '.' + digits.substr(1) + 'e' + sign + expText;
    }
    return negative ? "-" + body : body;
}

bool equal(const Value &a, const Value &b)
{
    if (a.type() != b.type())
        return false;
    switch (a.type()) {
    case Value::Type::Null: return true;
    case Value::Type::Bool: return a.boolean() == b.boolean();
    case Value::Type::Number: return a.number() == b.number();
    case Value::Type::String: return a.str() == b.str();
    case Value::Type::Array: {
        if (a.items().size() != b.items().size())
            return false;
        for (std::size_t i = 0; i < a.items().size(); i++) {
            if (!equal(a.items()[i], b.items()[i]))
                return false;
        }
        return true;
    }
    case Value::Type::Object: {
        if (a.members().size() != b.members().size())
            return false;
        for (const auto &[key, member] : a.members()) {
            const Value *other = b.find(key);
            if (other == nullptr || !equal(member, *other))
                return false;
        }
        return true;
    }
    }
    return false;
}

bool sameJs(const Value &a, const Value &b)
{
    if (a.type() != b.type())
        return false;
    switch (a.type()) {
    case Value::Type::Null: return true;
    case Value::Type::Bool: return a.boolean() == b.boolean();
    case Value::Type::Number: return a.number() == b.number();
    case Value::Type::String: return a.str() == b.str();
    case Value::Type::Array:
    case Value::Type::Object: return stringify(a) == stringify(b);
    }
    return false;
}

} // namespace vb::json
