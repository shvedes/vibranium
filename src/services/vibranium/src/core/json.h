#pragma once

// One JSON value type for the whole daemon.
//
// Objects keep insertion order (reassigning a key keeps its first
// position, as in JS), numbers are IEEE doubles with ECMAScript
// semantics, strings are UTF-8. Two serializer families sit on top:
//
//   stringify()      JSON.stringify(v, null, indent) - insertion
//                    order, ECMAScript Number::toString. Used for
//                    settings.json, whose bytes must match the JS
//                    SettingsLib composition.
//   dump()/dumpPretty()
//                    the wire/publication format: keys sorted by code
//                    point, 4-space pretty form with the Qt QJsonDocument
//                    layout (empty containers span two lines, documents
//                    end in "}\n"). Every reply line, socket frame,
//                    D-Bus body and pub file uses it so readers see the
//                    same bytes the Qt daemon wrote.

#include <cstdint>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace vb::json {

class Value {
public:
    enum class Type : uint8_t { Null, Bool, Number, String, Array, Object };
    using Member = std::pair<std::string, Value>;

    Value() = default;
    Value(std::nullptr_t) {}
    Value(bool v)
        : type_(Type::Bool)
        , bool_(v)
    {
    }
    Value(int v)
        : type_(Type::Number)
        , number_(v)
    {
    }
    Value(unsigned v)
        : type_(Type::Number)
        , number_(v)
    {
    }
    Value(long v)
        : type_(Type::Number)
        , number_(static_cast<double>(v))
    {
    }
    Value(unsigned long v)
        : type_(Type::Number)
        , number_(static_cast<double>(v))
    {
    }
    Value(long long v)
        : type_(Type::Number)
        , number_(static_cast<double>(v))
    {
    }
    Value(unsigned long long v)
        : type_(Type::Number)
        , number_(static_cast<double>(v))
    {
    }
    Value(double v)
        : type_(Type::Number)
        , number_(v)
    {
    }
    Value(const char *v)
        : type_(Type::String)
        , str_(v)
    {
    }
    Value(std::string v)
        : type_(Type::String)
        , str_(std::move(v))
    {
    }
    Value(std::string_view v)
        : type_(Type::String)
        , str_(v)
    {
    }

    static Value array(std::vector<Value> items = {})
    {
        Value out;
        out.type_ = Type::Array;
        out.array_ = std::move(items);
        return out;
    }
    static Value object()
    {
        Value out;
        out.type_ = Type::Object;
        return out;
    }
    static Value stringArray(const std::vector<std::string> &items);

    Type type() const { return type_; }
    bool isNull() const { return type_ == Type::Null; }
    bool isBool() const { return type_ == Type::Bool; }
    bool isNumber() const { return type_ == Type::Number; }
    bool isString() const { return type_ == Type::String; }
    bool isArray() const { return type_ == Type::Array; }
    bool isObject() const { return type_ == Type::Object; }

    // Raw accessors (caller checked the type).
    bool boolean() const { return bool_; }
    double number() const { return number_; }
    const std::string &str() const { return str_; }
    std::string &str() { return str_; }
    const std::vector<Value> &items() const { return array_; }
    std::vector<Value> &items() { return array_; }
    const std::vector<Member> &members() const { return object_; }
    std::vector<Member> &members() { return object_; }

    // QJsonValue-style conversions: the fallback answers whenever the
    // type does not match.
    bool toBool(bool fallback = false) const { return type_ == Type::Bool ? bool_ : fallback; }
    double toNumber(double fallback = 0) const { return type_ == Type::Number ? number_ : fallback; }
    // Integral numbers within int range only (QJsonValue::toInt).
    int toInt(int fallback = 0) const;
    // Revision-style read: non-negative numbers truncate, decimal
    // strings parse, anything else is 0 (QVariant::toULongLong).
    uint64_t toUint64() const;
    const std::string &toString() const;
    std::string toString(std::string_view fallback) const;

    // Object access. find() is null for a missing key or non-object;
    // operator[] answers a shared null value instead.
    const Value *find(std::string_view key) const;
    Value *find(std::string_view key);
    bool contains(std::string_view key) const { return find(key) != nullptr; }
    const Value &operator[](std::string_view key) const;
    // JS assignment: replace in place when present, append otherwise.
    // Turns a non-object into an empty object first.
    Value &set(std::string_view key, Value value);
    bool remove(std::string_view key);

    // Array append (turns a non-array into an empty array first).
    void push(Value value);
    std::size_t size() const;
    bool empty() const { return size() == 0; }

private:
    Type type_ = Type::Null;
    bool bool_ = false;
    double number_ = 0;
    std::string str_;
    std::vector<Value> array_;
    std::vector<Member> object_;
};

// Strict RFC 8259 parse of one value (any type at the top level).
// Lone \u surrogates encode as WTF-8 so they round-trip.
bool parse(std::string_view text, Value *out, std::string *error = nullptr);

// JSON.stringify: indent < 0 is compact, else `indent` spaces.
std::string stringify(const Value &value, int indent = -1);
// Wire format, compact, sorted keys.
std::string dump(const Value &value);
// Wire format, pretty, sorted keys, ends in a newline.
std::string dumpPretty(const Value &value);
// ECMAScript Number::toString for a double ("null" for NaN/inf).
std::string numberToString(double value);
// Appends a JSON string literal (mandatory escapes only).
void appendQuoted(std::string &out, std::string_view text);

// Structural equality: object members compare by key regardless of
// order (QJsonObject semantics), numbers by value.
bool equal(const Value &a, const Value &b);
// The SettingsLib valuesEqual rule: scalars by value, containers by
// their insertion-ordered stringify.
bool sameJs(const Value &a, const Value &b);

} // namespace vb::json
