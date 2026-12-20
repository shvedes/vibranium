#pragma once

// A small backtracking matcher for the JS RegExp subset catalog
// `pattern` fields use: literals, `.`, classes `[...]` with ranges and
// negation, escapes \d \D \w \W \s \S \b \B and escaped punctuation,
// groups `(...)` / `(?:...)`, alternation, quantifiers * + ? {n}
// {n,} {n,m} (greedy or lazy) and the ^ $ anchors. Patterns using
// anything else (lookaround, backreferences, flags) fail to compile;
// callers treat an uncompilable pattern as no constraint, as the
// SettingsLib consumers did for invalid expressions.
//
// Matching is over bytes: `.` and negated classes consume one whole
// UTF-8 code point, class ranges and literals are byte-exact.

#include <memory>
#include <optional>
#include <string>
#include <string_view>

namespace vb {

class Regex {
public:
    static std::optional<Regex> compile(std::string_view pattern);
    // RegExp.prototype.test: an unanchored search.
    bool search(std::string_view text) const;

    struct Node;

private:
    std::shared_ptr<const Node> root_;
};

} // namespace vb
