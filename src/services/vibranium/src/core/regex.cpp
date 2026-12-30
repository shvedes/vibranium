#include "core/regex.h"

#include <algorithm>
#include <functional>
#include <utility>
#include <vector>

namespace vb {

struct Regex::Node {
    enum class Kind { Literal, Any, Set, Begin, End, WordBoundary, NotWordBoundary, Group };
    Kind kind = Kind::Literal;
    char literal = 0;
    bool negated = false;
    std::vector<std::pair<unsigned char, unsigned char>> ranges; // Set
    std::vector<std::vector<Node>> alternatives;                 // Group
    int min = 1;
    int max = 1; // -1: unbounded
    bool lazy = false;
};

namespace {

using Node = Regex::Node;
using Seq = std::vector<Node>;
using Cont = std::function<bool(std::size_t)>;

bool isWord(unsigned char c)
{
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_';
}

void addClassEscape(char e, Node *set)
{
    switch (e) {
    case 'd':
        set->ranges.push_back({'0', '9'});
        break;
    case 'w':
        set->ranges.insert(set->ranges.end(), {{'a', 'z'}, {'A', 'Z'}, {'0', '9'}, {'_', '_'}});
        break;
    case 's':
        set->ranges.insert(set->ranges.end(), {{' ', ' '}, {'\t', '\r'}});
        break;
    default:
        break;
    }
}

// Complement of a class escape, expressed as byte ranges.
void addNegatedClassEscape(char e, Node *set)
{
    Node positive;
    addClassEscape(e, &positive);
    int next = 0;
    bool addTail = true;
    std::vector<std::pair<unsigned char, unsigned char>> sorted = positive.ranges;
    std::sort(sorted.begin(), sorted.end());
    for (const auto &[lo, hi] : sorted) {
        if (lo > next)
            set->ranges.push_back({static_cast<unsigned char>(next), static_cast<unsigned char>(lo - 1)});
        if (hi == 0xFF) {
            addTail = false;
            break;
        }
        if (int(hi) + 1 > next)
            next = int(hi) + 1;
    }
    if (addTail)
        set->ranges.push_back({static_cast<unsigned char>(next), 0xFF});
}

char simpleEscape(char e)
{
    switch (e) {
    case 'n': return '\n';
    case 't': return '\t';
    case 'r': return '\r';
    case 'f': return '\f';
    case 'v': return '\v';
    case '0': return '\0';
    default: return e;
    }
}

bool isPunct(char e)
{
    return std::string_view("\\^$.|?*+()[]{}/-").find(e) != std::string_view::npos;
}

struct Parser {
    std::string_view p;
    std::size_t i = 0;
    bool ok = true;

    bool more() const { return i < p.size(); }

    std::vector<Seq> alternation()
    {
        std::vector<Seq> alts;
        alts.push_back(sequence());
        while (ok && more() && p[i] == '|') {
            i++;
            alts.push_back(sequence());
        }
        return alts;
    }

    Seq sequence()
    {
        Seq seq;
        while (ok && more() && p[i] != '|' && p[i] != ')') {
            Node atom;
            if (!parseAtom(&atom))
                return seq;
            parseQuantifier(&atom);
            seq.push_back(std::move(atom));
        }
        return seq;
    }

    bool parseAtom(Node *atom)
    {
        const char c = p[i++];
        switch (c) {
        case '^': atom->kind = Node::Kind::Begin; return true;
        case '$': atom->kind = Node::Kind::End; return true;
        case '.': atom->kind = Node::Kind::Any; return true;
        case '(': {
            if (i + 1 < p.size() && p[i] == '?') {
                if (p[i + 1] != ':') {
                    ok = false; // lookaround and named groups are unsupported
                    return false;
                }
                i += 2;
            }
            atom->kind = Node::Kind::Group;
            atom->alternatives = alternation();
            if (!more() || p[i] != ')') {
                ok = false;
                return false;
            }
            i++;
            return true;
        }
        case '[': return parseSet(atom);
        case '\\': {
            if (!more()) {
                ok = false;
                return false;
            }
            const char e = p[i++];
            if (e == 'd' || e == 'w' || e == 's') {
                atom->kind = Node::Kind::Set;
                addClassEscape(e, atom);
            } else if (e == 'D' || e == 'W' || e == 'S') {
                atom->kind = Node::Kind::Set;
                addNegatedClassEscape(static_cast<char>(e - 'A' + 'a'), atom);
            } else if (e == 'b') {
                atom->kind = Node::Kind::WordBoundary;
            } else if (e == 'B') {
                atom->kind = Node::Kind::NotWordBoundary;
            } else if (isPunct(e) || std::string_view("ntrfv0").find(e) != std::string_view::npos) {
                atom->kind = Node::Kind::Literal;
                atom->literal = simpleEscape(e);
            } else {
                ok = false; // backreferences, \p{...}, \u.... are unsupported
                return false;
            }
            return true;
        }
        case '*':
        case '+':
        case '?':
        case ')':
            ok = false;
            return false;
        default:
            atom->kind = Node::Kind::Literal;
            atom->literal = c;
            return true;
        }
    }

    bool parseSet(Node *atom)
    {
        atom->kind = Node::Kind::Set;
        if (more() && p[i] == '^') {
            atom->negated = true;
            i++;
        }
        bool first = true;
        while (more() && (p[i] != ']' || first)) {
            first = false;
            unsigned char lo = 0;
            if (p[i] == '\\' && i + 1 < p.size()) {
                const char e = p[i + 1];
                i += 2;
                if (e == 'd' || e == 'w' || e == 's') {
                    addClassEscape(e, atom);
                    continue;
                }
                if (e == 'D' || e == 'W' || e == 'S') {
                    addNegatedClassEscape(static_cast<char>(e - 'A' + 'a'), atom);
                    continue;
                }
                lo = static_cast<unsigned char>(simpleEscape(e));
            } else {
                lo = static_cast<unsigned char>(p[i++]);
            }
            unsigned char hi = lo;
            if (i + 1 < p.size() && p[i] == '-' && p[i + 1] != ']') {
                i++;
                if (p[i] == '\\' && i + 1 < p.size()) {
                    hi = static_cast<unsigned char>(simpleEscape(p[i + 1]));
                    i += 2;
                } else {
                    hi = static_cast<unsigned char>(p[i++]);
                }
                if (hi < lo) {
                    ok = false;
                    return false;
                }
            }
            atom->ranges.push_back({lo, hi});
        }
        if (!more()) {
            ok = false;
            return false;
        }
        i++; // ]
        return true;
    }

    bool parseInt(int *out)
    {
        const std::size_t start = i;
        int value = 0;
        while (more() && p[i] >= '0' && p[i] <= '9') {
            value = value * 10 + (p[i] - '0');
            if (value > 100000) {
                ok = false;
                return false;
            }
            i++;
        }
        *out = value;
        return i > start;
    }

    void parseQuantifier(Node *atom)
    {
        if (!more())
            return;
        const char c = p[i];
        if (c == '*' || c == '+' || c == '?') {
            atom->min = c == '+' ? 1 : 0;
            atom->max = c == '?' ? 1 : -1;
            i++;
        } else if (c == '{') {
            const std::size_t save = i;
            i++;
            int lo = 0;
            int hi = 0;
            if (!parseInt(&lo)) {
                // JS reads an unmatched '{' as a literal.
                i = save;
                return;
            }
            hi = lo;
            if (more() && p[i] == ',') {
                i++;
                hi = -1;
                if (more() && p[i] != '}')
                    parseInt(&hi);
            }
            if (!more() || p[i] != '}' || (hi >= 0 && hi < lo)) {
                ok = false;
                return;
            }
            i++;
            atom->min = lo;
            atom->max = hi;
        } else {
            return;
        }
        if (atom->kind == Node::Kind::Begin || atom->kind == Node::Kind::End) {
            ok = false;
            return;
        }
        if (more() && p[i] == '?') {
            atom->lazy = true;
            i++;
        }
    }
};

std::size_t codePointLength(std::string_view text, std::size_t pos)
{
    const unsigned char c = static_cast<unsigned char>(text[pos]);
    std::size_t len = c < 0x80 ? 1 : (c & 0xE0) == 0xC0 ? 2 : (c & 0xF0) == 0xE0 ? 3 : (c & 0xF8) == 0xF0 ? 4 : 1;
    return pos + len <= text.size() ? len : 1;
}

struct Matcher {
    std::string_view text;
    int budget = 1000000; // backtracking steps before giving up

    bool atWordBoundary(std::size_t pos) const
    {
        const bool before = pos > 0 && isWord(static_cast<unsigned char>(text[pos - 1]));
        const bool after = pos < text.size() && isWord(static_cast<unsigned char>(text[pos]));
        return before != after;
    }

    // One occurrence of node at pos; k receives the end position.
    bool once(const Node &node, std::size_t pos, const Cont &k)
    {
        if (--budget < 0)
            return false;
        switch (node.kind) {
        case Node::Kind::Literal:
            return pos < text.size() && text[pos] == node.literal && k(pos + 1);
        case Node::Kind::Any:
            return pos < text.size() && text[pos] != '\n' && text[pos] != '\r' && k(pos + codePointLength(text, pos));
        case Node::Kind::Set: {
            if (pos >= text.size())
                return false;
            const unsigned char c = static_cast<unsigned char>(text[pos]);
            bool in = false;
            for (const auto &[lo, hi] : node.ranges)
                in = in || (c >= lo && c <= hi);
            if (in == node.negated)
                return false;
            return k(pos + (node.negated ? codePointLength(text, pos) : 1));
        }
        case Node::Kind::Begin: return pos == 0 && k(pos);
        case Node::Kind::End: return pos == text.size() && k(pos);
        case Node::Kind::WordBoundary: return atWordBoundary(pos) && k(pos);
        case Node::Kind::NotWordBoundary: return !atWordBoundary(pos) && k(pos);
        case Node::Kind::Group:
            for (const Seq &alt : node.alternatives) {
                if (seq(alt, 0, pos, k))
                    return true;
            }
            return false;
        }
        return false;
    }

    bool repeat(const Node &node, int count, std::size_t pos, const Cont &k)
    {
        const bool canMore = node.max < 0 || count < node.max;
        const auto again = [&](std::size_t next) {
            // An empty iteration past the minimum cannot make progress.
            if (next == pos && count >= node.min)
                return false;
            return repeat(node, count + 1, next, k);
        };
        if (node.lazy) {
            if (count >= node.min && k(pos))
                return true;
            return canMore && once(node, pos, again);
        }
        if (canMore && once(node, pos, again))
            return true;
        return count >= node.min && k(pos);
    }

    bool seq(const Seq &nodes, std::size_t index, std::size_t pos, const Cont &k)
    {
        if (index == nodes.size())
            return k(pos);
        const Node &node = nodes[index];
        const Cont next = [&](std::size_t p) { return seq(nodes, index + 1, p, k); };
        if (node.min == 1 && node.max == 1)
            return once(node, pos, next);
        return repeat(node, 0, pos, next);
    }
};

} // namespace

std::optional<Regex> Regex::compile(std::string_view pattern)
{
    Parser parser;
    parser.p = pattern;
    auto root = std::make_shared<Node>();
    root->kind = Node::Kind::Group;
    root->alternatives = parser.alternation();
    if (!parser.ok || parser.more())
        return std::nullopt;
    Regex out;
    out.root_ = std::move(root);
    return out;
}

bool Regex::search(std::string_view text) const
{
    Matcher matcher;
    matcher.text = text;
    const Cont accept = [](std::size_t) { return true; };
    for (std::size_t start = 0; start <= text.size(); start++) {
        if (matcher.once(*root_, start, accept))
            return true;
        if (matcher.budget < 0)
            return false;
    }
    return false;
}

} // namespace vb
