// Clipboard store implementation: SQLite rows, streamed payload
// blobs, classification, dedupe and history rules.

#include "store.h"

#include "json.h"
#include "probe.h"
#include "vb/paths/paths.h"

#include <dirent.h>
#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#include <algorithm>
#include <cctype>
#include <cerrno>
#include <cstdlib>
#include <cstring>
#include <ctime>
#include <set>

namespace cb {
namespace {

std::string trimAscii(const std::string &s)
{
    std::size_t b = 0;
    std::size_t e = s.size();
    auto ws = [](char c) { return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == '\v'; };
    while (b < e && ws(s[b]))
        b++;
    while (e > b && ws(s[e - 1]))
        e--;
    return s.substr(b, e - b);
}

std::string_view trimView(std::string_view s)
{
    auto ws = [](char c) { return c == ' ' || c == '\t' || c == '\r' || c == '\n' || c == '\f' || c == '\v'; };
    while (!s.empty() && ws(s.front()))
        s.remove_prefix(1);
    while (!s.empty() && ws(s.back()))
        s.remove_suffix(1);
    return s;
}

bool startsWith(const std::string &s, const char *prefix)
{
    const std::size_t n = std::strlen(prefix);
    return s.size() >= n && s.compare(0, n, prefix) == 0;
}

bool startsWithCI(const std::string &s, const char *prefix)
{
    const std::size_t n = std::strlen(prefix);
    if (s.size() < n)
        return false;
    for (std::size_t i = 0; i < n; i++) {
        if (std::tolower(static_cast<unsigned char>(s[i])) != std::tolower(static_cast<unsigned char>(prefix[i])))
            return false;
    }
    return true;
}

std::string lowerAsciiOf(const char *data, std::size_t len)
{
    std::string out(data, len);
    for (char &c : out)
        c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    return out;
}

bool ensureDir(const std::string &path)
{
    if (path.empty())
        return false;
    std::string cur;
    std::size_t i = 0;
    if (path[0] == '/') {
        cur = "/";
        i = 1;
    }
    while (i <= path.size()) {
        const std::size_t slash = path.find('/', i);
        const std::string part = path.substr(i, slash == std::string::npos ? slash : slash - i);
        if (!part.empty() && part != ".") {
            if (!cur.empty() && cur.back() != '/')
                cur.push_back('/');
            cur += part;
            if (::mkdir(cur.c_str(), 0700) != 0 && errno != EEXIST)
                return false;
        }
        if (slash == std::string::npos)
            break;
        i = slash + 1;
    }
    return ::chmod(path.c_str(), 0700) == 0;
}

bool pathExists(const std::string &p)
{
    struct stat st {};
    return ::stat(p.c_str(), &st) == 0;
}

bool isDirPath(const std::string &p)
{
    struct stat st {};
    return ::stat(p.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}

std::string homeDir()
{
    return vb::paths::home();
}

std::string homeTilde(const std::string &path)
{
    const std::string home = homeDir();
    if (home.empty() || home == "/")
        return path;
    if (path == home)
        return "~";
    if (startsWith(path, (home + "/").c_str()))
        return "~" + path.substr(home.size());
    return path;
}

std::vector<std::string> uriLines(std::string_view text)
{
    std::vector<std::string> out;
    std::size_t pos = 0;
    while (pos <= text.size()) {
        const std::size_t nl = text.find('\n', pos);
        const std::string_view line = text.substr(pos, nl == std::string_view::npos ? nl : nl - pos);
        std::string t(trimView(line));
        if (!t.empty() && t[0] != '#')
            out.push_back(std::move(t));
        if (nl == std::string_view::npos)
            break;
        pos = nl + 1;
    }
    return out;
}

bool isFileUri(const std::string &v) { return startsWithCI(v, "file://"); }

std::string percentDecode(const std::string &s)
{
    std::string out;
    out.reserve(s.size());
    auto hexVal = [](char c) -> int {
        if (c >= '0' && c <= '9')
            return c - '0';
        if (c >= 'a' && c <= 'f')
            return c - 'a' + 10;
        if (c >= 'A' && c <= 'F')
            return c - 'A' + 10;
        return -1;
    };
    std::size_t next = 0;
    while (next < s.size()) {
        const char c = s[next++];
        if (c == '%' && next + 1 < s.size() && hexVal(s[next]) >= 0 && hexVal(s[next + 1]) >= 0) {
            out.push_back(static_cast<char>(hexVal(s[next]) * 16 + hexVal(s[next + 1])));
            next += 2;
        } else {
            out.push_back(c);
        }
    }
    return out;
}

std::string fileUriPathOf(const std::string &uri)
{
    std::string p = uri.substr(7);
    if (startsWith(p, "localhost")) {
        const std::size_t slash = p.find('/');
        p = slash == std::string::npos ? std::string() : p.substr(slash);
    }
    return percentDecode(p);
}

std::vector<std::string> parseUriListPaths(std::string_view text)
{
    std::vector<std::string> out;
    for (std::string line : uriLines(text)) {
        if (isFileUri(line))
            line = fileUriPathOf(line);
        if (line.find("://") != std::string::npos && line.find("://") > 0)
            continue;
        if (line.empty() || line[0] != '/')
            continue;
        out.push_back(std::move(line));
    }
    return out;
}

bool isNetworkScheme(const std::string &scheme)
{
    static const std::set<std::string> schemes = {
        "ftp", "ftps", "sftp", "smb", "cifs", "nfs", "ssh", "scp",
        "rsync", "webdav", "dav", "davs", "afp", "s3", "nmb"};
    return schemes.count(toLowerAscii(scheme)) > 0;
}

bool isNetworkUri(const std::string &value)
{
    const std::string t = trimAscii(value);
    const std::size_t sep = t.find("://");
    if (sep == std::string::npos || sep == 0)
        return false;
    const std::string scheme = t.substr(0, sep);
    for (char c : scheme) {
        const unsigned char u = static_cast<unsigned char>(c);
        if (!(std::isalnum(u) || c == '+' || c == '-' || c == '.'))
            return false;
    }
    return isNetworkScheme(scheme);
}

std::vector<std::string> extractNetworkUris(std::string_view text)
{
    std::vector<std::string> out;
    for (const std::string &line : uriLines(text))
        if (isNetworkUri(line))
            out.push_back(line);
    return out;
}

std::string toFileUri(const std::string &path)
{
    static const std::string unescaped =
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()";
    std::string out;
    std::size_t pos = 0;
    while (pos <= path.size()) {
        const std::size_t slash = path.find('/', pos);
        const std::string part = path.substr(pos, slash == std::string::npos ? slash : slash - pos);
        if (!part.empty()) {
            out.push_back('/');
            for (unsigned char b : part) {
                if (unescaped.find(static_cast<char>(b)) != std::string::npos) {
                    out.push_back(static_cast<char>(b));
                } else {
                    char buf[4];
                    std::snprintf(buf, sizeof(buf), "%%%02X", b);
                    out += buf;
                }
            }
        }
        if (slash == std::string::npos)
            break;
        pos = slash + 1;
    }
    if (out.empty())
        return "file:///";
    return "file://" + out;
}

std::string leafExtLower(const std::string &path)
{
    const std::size_t slash = path.rfind('/');
    const std::size_t dot = path.rfind('.');
    if (dot == std::string::npos || (slash != std::string::npos && dot <= slash + 1))
        return "";
    return toLowerAscii(path.substr(dot + 1));
}

bool extIn(const std::string &path, const std::set<std::string> &exts)
{
    return exts.count(leafExtLower(path)) > 0;
}

bool isImageExtPath(const std::string &path)
{
    static const std::set<std::string> exts = {"png", "jpg", "jpeg", "webp", "gif", "bmp",
                                               "tiff", "tif", "svg", "avif", "heic", "heif"};
    return extIn(path, exts);
}

bool isArchiveExtPath(const std::string &path)
{
    static const std::set<std::string> exts = {"zip", "tar", "gz", "tgz", "bz2", "xz",
                                               "7z", "rar", "zst", "lz", "lzma"};
    return extIn(path, exts);
}

std::string mimeForImageExt(const std::string &path)
{
    const std::string ext = leafExtLower(path);
    if (ext == "jpg" || ext == "jpeg")
        return "image/jpeg";
    if (ext == "webp")
        return "image/webp";
    if (ext == "gif")
        return "image/gif";
    if (ext == "bmp")
        return "image/bmp";
    if (ext == "svg")
        return "image/svg+xml";
    if (ext == "tiff" || ext == "tif")
        return "image/tiff";
    if (ext == "avif")
        return "image/avif";
    if (ext == "heic")
        return "image/heic";
    if (ext == "heif")
        return "image/heif";
    return "image/png";
}

std::string textImagePath(const std::string &text)
{
    const std::string t = trimAscii(text);
    if (t.size() < 6 || t.size() > 4096)
        return "";
    for (unsigned char c : t)
        if (std::isspace(c))
            return "";
    if (!isImageExtPath(t))
        return "";
    std::string p = t;
    if (isFileUri(p)) {
        const std::vector<std::string> parsed = parseUriListPaths(p);
        if (parsed.size() != 1)
            return "";
        p = parsed[0];
    }
    if (!isImageExtPath(p))
        return "";
    if (startsWith(p, "~/"))
        p = homeDir() + p.substr(1);
    if (p.empty() || p[0] != '/')
        return "";
    return p;
}

bool isUrlText(const std::string &value)
{
    const std::string t = trimAscii(value);
    if (t.size() < 4 || isNetworkUri(t))
        return false;
    if (t.find(' ') != std::string::npos)
        return false;
    const std::string lower = toLowerAscii(t);
    return startsWith(lower, "http://") || startsWith(lower, "https://") || startsWith(lower, "www.");
}

const char *kHintBase = "x-kde-passwordmanagerhint";
const char *kMarkerBases[] = {"x-special/gnome-copied-files", "x-special/mate-copied-files",
                              "application/x-kde-cutselection"};

// RAII read view over one staged payload (mmap for files).
struct PayloadView {
    const unsigned char *data = nullptr;
    std::size_t size = 0;
    int fd = -1;
    void *map = nullptr;
    std::size_t mapLen = 0;
    ~PayloadView()
    {
        if (map != nullptr)
            ::munmap(map, mapLen);
        if (fd >= 0)
            ::close(fd);
    }
    PayloadView() = default;
    PayloadView(const PayloadView &) = delete;
    PayloadView &operator=(const PayloadView &) = delete;
    std::string_view text() const
    {
        return data != nullptr ? std::string_view(reinterpret_cast<const char *>(data), size)
                               : std::string_view();
    }
};

bool viewPayload(const PayloadIn &p, PayloadView *out)
{
    if (p.inMem) {
        out->data = reinterpret_cast<const unsigned char *>(p.mem.data());
        out->size = p.mem.size();
        return true;
    }
    const int fd = ::open(p.path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return false;
    struct stat st {};
    if (::fstat(fd, &st) != 0) {
        ::close(fd);
        return false;
    }
    out->fd = fd;
    out->size = static_cast<std::size_t>(st.st_size);
    if (out->size == 0) {
        out->data = reinterpret_cast<const unsigned char *>("");
        return true;
    }
    void *m = ::mmap(nullptr, out->size, PROT_READ, MAP_PRIVATE, fd, 0);
    if (m == MAP_FAILED)
        return false;
    out->map = m;
    out->mapLen = out->size;
    out->data = static_cast<const unsigned char *>(m);
    return true;
}

bool shaOfPayload(const PayloadIn &p, Sha1 *sha)
{
    if (p.inMem) {
        sha->update(p.mem.data(), p.mem.size());
        return true;
    }
    const int fd = ::open(p.path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return false;
    char buf[65536];
    ssize_t n;
    bool ok = true;
    while ((n = ::read(fd, buf, sizeof(buf))) > 0)
        sha->update(buf, static_cast<std::size_t>(n));
    if (n < 0 && errno != EINTR)
        ok = false;
    ::close(fd);
    return ok;
}


// Decodes the four hex digits after a \u escape at *at, joining a surrogate pair,
// and appends the character as UTF-8. Moves *at past what it consumed.
bool readUnicodeEscape(const std::string &json, std::size_t *at, std::string *out)
{
    std::size_t pos = *at;
    if (pos + 4 > json.size())
        return false;
    auto hex4 = [&](std::size_t from) -> uint32_t {
        uint32_t v = 0;
        for (int k = 0; k < 4; k++) {
            const char hch = json[from + static_cast<std::size_t>(k)];
            v <<= 4;
            if (hch >= '0' && hch <= '9')
                v |= static_cast<uint32_t>(hch - '0');
            else if (hch >= 'a' && hch <= 'f')
                v |= static_cast<uint32_t>(hch - 'a' + 10);
            else if (hch >= 'A' && hch <= 'F')
                v |= static_cast<uint32_t>(hch - 'A' + 10);
            else
                return 0;
        }
        return v;
    };
    uint32_t cp = hex4(pos);
    pos += 4;
    if (cp >= 0xD800 && cp <= 0xDBFF && pos + 6 <= json.size() && json[pos] == '\\' && json[pos + 1] == 'u') {
        const uint32_t lo = hex4(pos + 2);
        if (lo >= 0xDC00 && lo <= 0xDFFF) {
            cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
            pos += 6;
        }
    }
    if (cp < 0x80) {
        out->push_back(static_cast<char>(cp));
    } else if (cp < 0x800) {
        out->push_back(static_cast<char>(0xC0 | (cp >> 6)));
        out->push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp < 0x10000) {
        out->push_back(static_cast<char>(0xE0 | (cp >> 12)));
        out->push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out->push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else {
        out->push_back(static_cast<char>(0xF0 | (cp >> 18)));
        out->push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
        out->push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out->push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    }
    *at = pos;
    return true;
}

// Minimal JSON string-array reader for the file_paths_json column.
bool parseJsonStringArray(const std::string &json, std::vector<std::string> *out)
{
    out->clear();
    std::size_t i = 0;
    auto skipWs = [&]() {
        while (i < json.size() && (json[i] == ' ' || json[i] == '\t' || json[i] == '\n' || json[i] == '\r'))
            i++;
    };
    skipWs();
    if (i >= json.size() || json[i] != '[')
        return false;
    i++;
    skipWs();
    if (i < json.size() && json[i] == ']')
        return true;
    while (i < json.size()) {
        skipWs();
        if (i >= json.size() || json[i] != '"')
            return false;
        i++;
        std::string value;
        bool closed = false;
        while (i < json.size()) {
            const char c = json[i++];
            if (c == '"') {
                closed = true;
                break;
            }
            if (c != '\\') {
                value.push_back(c);
                continue;
            }
            if (i >= json.size())
                return false;
            const char e = json[i++];
            switch (e) {
            case '"': value.push_back('"'); break;
            case '\\': value.push_back('\\'); break;
            case '/': value.push_back('/'); break;
            case 'b': value.push_back('\b'); break;
            case 'f': value.push_back('\f'); break;
            case 'n': value.push_back('\n'); break;
            case 'r': value.push_back('\r'); break;
            case 't': value.push_back('\t'); break;
            case 'u':
                if (!readUnicodeEscape(json, &i, &value))
                    return false;
                break;
            default: return false;
            }
        }
        if (!closed)
            return false;
        out->push_back(std::move(value));
        skipWs();
        if (i < json.size() && json[i] == ',') {
            i++;
            continue;
        }
        if (i < json.size() && json[i] == ']')
            return true;
        return false;
    }
    return false;
}

std::string jsonStringArray(const std::vector<std::string> &values)
{
    std::string out = "[";
    bool first = true;
    for (const std::string &v : values) {
        if (!first)
            out.push_back(',');
        first = false;
        jsonEscapeInto(out, v.data(), v.size());
    }
    out.push_back(']');
    return out;
}

void wipeBytes(void *ptr, std::size_t len)
{
    if (ptr == nullptr || len == 0)
        return;
    volatile unsigned char *p = static_cast<volatile unsigned char *>(ptr);
    for (std::size_t i = 0; i < len; i++)
        p[i] = 0;
}

bool writeAllFd(int fd, const void *data, std::size_t len)
{
    const unsigned char *p = static_cast<const unsigned char *>(data);
    std::size_t done = 0;
    while (done < len) {
        const ssize_t n = ::write(fd, p + done, len - done);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return false;
        }
        if (n == 0)
            return false;
        done += static_cast<std::size_t>(n);
    }
    return true;
}

bool execSql(sqlite3 *db, const char *sql)
{
    char *err = nullptr;
    const int rc = sqlite3_exec(db, sql, nullptr, nullptr, &err);
    if (err != nullptr)
        sqlite3_free(err);
    return rc == SQLITE_OK;
}

} // namespace

// ---------------------------------------------------------------------------
// SHA-1

void Sha1::reset()
{
    h_[0] = 0x67452301;
    h_[1] = 0xEFCDAB89;
    h_[2] = 0x98BADCFE;
    h_[3] = 0x10325476;
    h_[4] = 0xC3D2E1F0;
    total_ = 0;
    blockLen_ = 0;
}

void Sha1::processBlock(const unsigned char *block)
{
    uint32_t w[80];
    for (int i = 0; i < 16; i++)
        w[i] = (static_cast<uint32_t>(block[i * 4]) << 24) | (static_cast<uint32_t>(block[i * 4 + 1]) << 16)
            | (static_cast<uint32_t>(block[i * 4 + 2]) << 8) | static_cast<uint32_t>(block[i * 4 + 3]);
    for (int i = 16; i < 80; i++) {
        const uint32_t v = w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16];
        w[i] = (v << 1) | (v >> 31);
    }
    uint32_t a = h_[0], b = h_[1], c = h_[2], d = h_[3], e = h_[4];
    for (int i = 0; i < 80; i++) {
        uint32_t f = 0;
        uint32_t k = 0;
        if (i < 20) {
            f = (b & c) | ((~b) & d);
            k = 0x5A827999;
        } else if (i < 40) {
            f = b ^ c ^ d;
            k = 0x6ED9EBA1;
        } else if (i < 60) {
            f = (b & c) | (b & d) | (c & d);
            k = 0x8F1BBCDC;
        } else {
            f = b ^ c ^ d;
            k = 0xCA62C1D6;
        }
        const uint32_t tmp = ((a << 5) | (a >> 27)) + f + e + k + w[i];
        e = d;
        d = c;
        c = (b << 30) | (b >> 2);
        b = a;
        a = tmp;
    }
    h_[0] += a;
    h_[1] += b;
    h_[2] += c;
    h_[3] += d;
    h_[4] += e;
}

void Sha1::update(const void *data, std::size_t len)
{
    const unsigned char *p = static_cast<const unsigned char *>(data);
    total_ += len;
    while (len > 0) {
        const std::size_t take = std::min(len, sizeof(block_) - blockLen_);
        std::memcpy(block_ + blockLen_, p, take);
        blockLen_ += take;
        p += take;
        len -= take;
        if (blockLen_ == sizeof(block_)) {
            processBlock(block_);
            blockLen_ = 0;
        }
    }
}

std::vector<unsigned char> Sha1::finish()
{
    const uint64_t bits = total_ * 8;
    unsigned char pad = 0x80;
    update(&pad, 1);
    // update() above changed total_; pad to the block boundary with the
    // length field taken from the saved bit count.
    pad = 0;
    while (blockLen_ != 56)
        update(&pad, 1);
    unsigned char lenBytes[8];
    for (int i = 0; i < 8; i++)
        lenBytes[i] = static_cast<unsigned char>(bits >> (56 - i * 8));
    // Append the length without disturbing the saved count further.
    for (unsigned char lb : lenBytes) {
        block_[blockLen_++] = lb;
        if (blockLen_ == sizeof(block_)) {
            processBlock(block_);
            blockLen_ = 0;
        }
    }
    std::vector<unsigned char> digest(20);
    for (int i = 0; i < 5; i++) {
        digest[i * 4] = static_cast<unsigned char>(h_[i] >> 24);
        digest[i * 4 + 1] = static_cast<unsigned char>(h_[i] >> 16);
        digest[i * 4 + 2] = static_cast<unsigned char>(h_[i] >> 8);
        digest[i * 4 + 3] = static_cast<unsigned char>(h_[i]);
    }
    reset();
    return digest;
}

std::string sha1Hex(const unsigned char *digest, std::size_t len)
{
    static const char *hex = "0123456789abcdef";
    std::string out;
    out.reserve(len * 2);
    for (std::size_t i = 0; i < len; i++) {
        out.push_back(hex[digest[i] >> 4]);
        out.push_back(hex[digest[i] & 0xF]);
    }
    return out;
}

std::string toLowerAscii(const std::string &text)
{
    return lowerAsciiOf(text.data(), text.size());
}

std::string mimeBase(const std::string &mime)
{
    const std::size_t semi = mime.find(';');
    const std::string base = semi == std::string::npos ? mime : mime.substr(0, semi);
    return toLowerAscii(trimAscii(base));
}

bool isMarkerMime(const std::string &mime)
{
    const std::string base = mimeBase(mime);
    for (const char *m : kMarkerBases)
        if (base == m)
            return true;
    return false;
}

bool isCredentialMime(const std::string &mime)
{
    const std::string m = toLowerAscii(mime);
    static const char *needles[] = {"password", "sensitive", "x-kde-pass", "keepassxc", "secret",
                                    "credential", "keepass", "1password", "bitwarden", "lastpass"};
    for (const char *n : needles)
        if (m.find(n) != std::string::npos)
            return true;
    return false;
}

// ---------------------------------------------------------------------------
// Secret

void Store::Secret::moveFrom(Secret &o) noexcept
{
    mapped = o.mapped;
    mappingLen = o.mappingLen;
    len = o.len;
    locked = o.locked;
    fallback = std::move(o.fallback);
    identity = std::move(o.identity);
    mime = std::move(o.mime);
    id = o.id;
    createdMs = o.createdMs;
    pinned = o.pinned;
    o.mapped = nullptr;
    o.mappingLen = 0;
    o.len = 0;
    o.locked = false;
}

void Store::Secret::setFrom(const unsigned char *data, std::size_t lenIn)
{
    clear();
    id = 0;
    if (lenIn == 0)
        return;
    const long page = ::sysconf(_SC_PAGESIZE);
    const std::size_t pageSize = page > 0 ? static_cast<std::size_t>(page) : 4096;
    mappingLen = ((lenIn + pageSize - 1) / pageSize) * pageSize;
    void *mappedPtr = ::mmap(nullptr, mappingLen, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (mappedPtr != MAP_FAILED && ::mlock(mappedPtr, mappingLen) == 0) {
        mapped = mappedPtr;
        locked = true;
        std::memcpy(mapped, data, lenIn);
        len = lenIn;
        return;
    }
    if (mappedPtr != MAP_FAILED)
        ::munmap(mappedPtr, mappingLen);
    mappingLen = 0;
    fallback.assign(data, data + lenIn);
    len = lenIn;
}

void Store::Secret::clear()
{
    if (mapped != nullptr) {
        wipeBytes(mapped, mappingLen);
        if (locked)
            ::munlock(mapped, mappingLen);
        ::munmap(mapped, mappingLen);
        mapped = nullptr;
    } else if (!fallback.empty()) {
        wipeBytes(fallback.data(), fallback.size());
    }
    fallback.clear();
    mappingLen = 0;
    len = 0;
    locked = false;
}

// ---------------------------------------------------------------------------
// Store lifecycle

Store::Store(std::string stateDir, std::string runtimeDir)
    : stateDir_(std::move(stateDir))
    , runtimeDir_(std::move(runtimeDir))
{
}

Store::~Store()
{
    wipeSecrets();
    for (auto &entry : stmtCache_)
        sqlite3_finalize(entry.second);
    stmtCache_.clear();
    if (db_ != nullptr)
        sqlite3_close(db_);
}

sqlite3_stmt *Store::cached(const char *sql) const
{
    for (auto &entry : stmtCache_) {
        if (entry.first == sql) {
            sqlite3_reset(entry.second);
            sqlite3_clear_bindings(entry.second);
            return entry.second;
        }
    }
    sqlite3_stmt *stmt = nullptr;
    if (sqlite3_prepare_v3(db_, sql, -1, SQLITE_PREPARE_PERSISTENT, &stmt, nullptr) != SQLITE_OK)
        return nullptr;
    stmtCache_.emplace_back(sql, stmt);
    return stmt;
}

namespace {

// Returns a cached statement to the idle state at scope exit so it
// holds no read transaction or page references between uses.
struct StmtLease {
    sqlite3_stmt *stmt;
    explicit StmtLease(sqlite3_stmt *s) : stmt(s) {}
    ~StmtLease()
    {
        if (stmt != nullptr)
            sqlite3_reset(stmt);
    }
    StmtLease(const StmtLease &) = delete;
    StmtLease &operator=(const StmtLease &) = delete;
};

} // namespace

bool Store::migrate()
{
    // Columns added after the first schema: probe verdicts the shell
    // used to compute itself.
    bool haveFolderCount = false;
    bool haveMissing = false;
    sqlite3_stmt *stmt = nullptr;
    if (sqlite3_prepare_v2(db_, "PRAGMA table_info(entries)", -1, &stmt, nullptr) != SQLITE_OK)
        return false;
    while (sqlite3_step(stmt) == SQLITE_ROW) {
        const unsigned char *name = sqlite3_column_text(stmt, 1);
        if (name == nullptr)
            continue;
        const std::string n(reinterpret_cast<const char *>(name));
        haveFolderCount = haveFolderCount || n == "folder_count";
        haveMissing = haveMissing || n == "missing";
    }
    sqlite3_finalize(stmt);
    if (!haveFolderCount && !execSql(db_, "ALTER TABLE entries ADD COLUMN folder_count INTEGER"))
        return false;
    if (!haveMissing && !execSql(db_, "ALTER TABLE entries ADD COLUMN missing INTEGER NOT NULL DEFAULT 0"))
        return false;
    // Dedupe is an indexed lookup on the identity digest, not a scan.
    return execSql(db_, "CREATE INDEX IF NOT EXISTS idx_entries_identity ON entries(identity)");
}

std::string Store::previewsDir() const { return runtimeDir_ + "/clipboard-previews"; }

bool Store::open()
{
    if (!ensureDir(stateDir_))
        return false;
    // The publication file is gone (the shell streams over the command
    // socket); sweep what an older build left in the runtime dir.
    ::unlink((runtimeDir_ + "/pub/clipboard.pub.json").c_str());
    ::unlink((runtimeDir_ + "/pub/clipboard.pub.json.tmp").c_str());
    ::rmdir((runtimeDir_ + "/pub").c_str());
    if (!ensureDir(runtimeDir_))
        return false;
    if (!ensureDir(previewsDir()))
        return false;

    sqlite3_soft_heap_limit64(16 * 1024 * 1024);

    const std::string dbPath = stateDir_ + "/clipboard.db";
    const int fd = ::open(dbPath.c_str(), O_RDWR | O_CREAT | O_CLOEXEC, 0600);
    if (fd < 0)
        return false;
    ::fchmod(fd, 0600);
    ::close(fd);
    if (sqlite3_open_v2(dbPath.c_str(), &db_, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nullptr) != SQLITE_OK)
        return false;
    ::chmod(dbPath.c_str(), 0600);

    if (!execSql(db_, "PRAGMA page_size=1024"))
        return false;
    // Deleted rows free pages but never shrink the file without vacuum,
    // and those free pages would still hold deleted clipboard bytes.
    // Incremental auto-vacuum (effective here for a fresh file; an older
    // one is converted below) plus secure_delete, which zeroes freed
    // content. Both fit a store whose rows are deleted all the time.
    if (!execSql(db_, "PRAGMA auto_vacuum=INCREMENTAL"))
        return false;
    if (!execSql(db_, "PRAGMA secure_delete=ON"))
        return false;
    if (!execSql(db_, "PRAGMA journal_mode=DELETE"))
        return false;
    if (!execSql(db_, "PRAGMA synchronous=NORMAL"))
        return false;
    if (!execSql(db_, "PRAGMA mmap_size=0"))
        return false;
    if (!execSql(db_, "PRAGMA cache_size=-64"))
        return false;
    if (!execSql(db_, "PRAGMA temp_store=FILE"))
        return false;
    if (!execSql(db_, "PRAGMA foreign_keys=ON"))
        return false;

    const bool fresh = !execSql(db_,
                                "CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL)");
    if (fresh)
        return false;
    const char *schema =
        "CREATE TABLE IF NOT EXISTS entries("
        "id INTEGER PRIMARY KEY, created_ms INTEGER NOT NULL, pinned INTEGER NOT NULL DEFAULT 0,"
        "kind TEXT NOT NULL, mime TEXT NOT NULL, preview TEXT, raw TEXT,"
        "file_paths_json TEXT NOT NULL DEFAULT '[]',"
        "image_w INTEGER NOT NULL DEFAULT 0, image_h INTEGER NOT NULL DEFAULT 0,"
        "file_size INTEGER, total_size INTEGER,"
        "folders_count INTEGER NOT NULL DEFAULT 0, all_folders INTEGER NOT NULL DEFAULT 0,"
        "git_json TEXT, file_meta_json TEXT, image_sha TEXT, identity BLOB NOT NULL);"
        "CREATE INDEX IF NOT EXISTS idx_entries_created ON entries(created_ms DESC, id DESC);"
        "CREATE TABLE IF NOT EXISTS payloads("
        "entry_id INTEGER NOT NULL REFERENCES entries(id) ON DELETE CASCADE,"
        "mime TEXT NOT NULL, data BLOB NOT NULL, PRIMARY KEY(entry_id, mime));";
    if (!execSql(db_, schema))
        return false;
    if (!migrate())
        return false;
    // A database created without auto-vacuum keeps that mode until a full
    // VACUUM rebuilds it: one-time conversion, which also drops whatever
    // free pages (and stale bytes in them) the old file carried.
    {
        int mode = 0;
        sqlite3_stmt *stmt = nullptr;
        if (sqlite3_prepare_v2(db_, "PRAGMA auto_vacuum", -1, &stmt, nullptr) == SQLITE_OK) {
            if (sqlite3_step(stmt) == SQLITE_ROW)
                mode = sqlite3_column_int(stmt, 0);
            sqlite3_finalize(stmt);
        }
        if (mode != 2 && !execSql(db_, "VACUUM"))
            return false;
    }

    uint32_t nextId = 1;
    if (!loadMeta(&nextId))
        return false;
    nextId_ = nextId;
    revision_ = 0;
    // Revision restarts at each open from the stored meta value when
    // present so a watcher never sees it go backwards across restarts.
    {
        sqlite3_stmt *stmt = nullptr;
        if (sqlite3_prepare_v2(db_, "SELECT value FROM meta WHERE key='revision'", -1, &stmt, nullptr) == SQLITE_OK) {
            if (sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_text(stmt, 0) != nullptr)
                revision_ = static_cast<uint32_t>(std::strtoul(reinterpret_cast<const char *>(sqlite3_column_text(stmt, 0)), nullptr, 10));
            sqlite3_finalize(stmt);
        }
    }
    materializePreviews();
    return true;
}

bool Store::loadMeta(uint32_t *nextId)
{
    sqlite3_stmt *stmt = nullptr;
    if (sqlite3_prepare_v2(db_, "SELECT key, value FROM meta", -1, &stmt, nullptr) != SQLITE_OK)
        return false;
    *nextId = 1;
    bool haveNext = false;
    while (sqlite3_step(stmt) == SQLITE_ROW) {
        const unsigned char *k = sqlite3_column_text(stmt, 0);
        const unsigned char *v = sqlite3_column_text(stmt, 1);
        if (k == nullptr || v == nullptr)
            continue;
        if (std::strcmp(reinterpret_cast<const char *>(k), "next_id") == 0) {
            *nextId = static_cast<uint32_t>(std::strtoul(reinterpret_cast<const char *>(v), nullptr, 10));
            haveNext = true;
        }
    }
    sqlite3_finalize(stmt);
    if (!haveNext) {
        // Derive from the rows so a hand-created database stays sane.
        sqlite3_stmt *mx = nullptr;
        if (sqlite3_prepare_v2(db_, "SELECT COALESCE(MAX(id),0) FROM entries", -1, &mx, nullptr) == SQLITE_OK) {
            if (sqlite3_step(mx) == SQLITE_ROW)
                *nextId = static_cast<uint32_t>(sqlite3_column_int64(mx, 0)) + 1;
            sqlite3_finalize(mx);
        }
        if (*nextId == 0)
            *nextId = 1;
    }
    return true;
}

bool Store::writeMetaTxn()
{
    sqlite3_stmt *stmt = nullptr;
    if (sqlite3_prepare_v2(db_, "INSERT INTO meta(key,value) VALUES('next_id',?) "
                                "ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                           -1, &stmt, nullptr) != SQLITE_OK)
        return false;
    sqlite3_bind_text(stmt, 1, std::to_string(nextId_).c_str(), -1, SQLITE_TRANSIENT);
    const bool ok1 = sqlite3_step(stmt) == SQLITE_DONE;
    sqlite3_finalize(stmt);
    if (!ok1)
        return false;
    if (sqlite3_prepare_v2(db_, "INSERT INTO meta(key,value) VALUES('revision',?) "
                                "ON CONFLICT(key) DO UPDATE SET value=excluded.value",
                           -1, &stmt, nullptr) != SQLITE_OK)
        return false;
    sqlite3_bind_text(stmt, 1, std::to_string(revision_).c_str(), -1, SQLITE_TRANSIENT);
    const bool ok2 = sqlite3_step(stmt) == SQLITE_DONE;
    sqlite3_finalize(stmt);
    return ok2;
}

std::string Store::imageExtFor(const std::string &mime) const
{
    std::string raw = mimeBase(mime);
    const std::size_t slash = raw.find('/');
    std::string subtype = slash == std::string::npos ? "png" : raw.substr(slash + 1);
    subtype = trimAscii(subtype);
    if (subtype == "svg+xml" || subtype == "svg")
        return "svg";
    if (subtype == "jpeg" || subtype == "jpg")
        return "jpeg";
    const std::size_t plus = subtype.find('+');
    std::string ext = plus == std::string::npos ? subtype : subtype.substr(0, plus);
    return ext.empty() ? "png" : ext;
}

std::string Store::previewFileFor(const Meta &m) const
{
    return previewsDir() + "/" + std::to_string(m.id) + "." + imageExtFor(m.mime);
}

bool Store::readMetaRow(sqlite3_stmt *stmt, Meta *out)
{
    out->id = static_cast<uint32_t>(sqlite3_column_int64(stmt, 0));
    out->createdMs = sqlite3_column_int64(stmt, 1);
    out->pinned = sqlite3_column_int(stmt, 2) != 0;
    const unsigned char *kind = sqlite3_column_text(stmt, 3);
    const unsigned char *mime = sqlite3_column_text(stmt, 4);
    out->kind = kind != nullptr ? reinterpret_cast<const char *>(kind) : "";
    out->mime = mime != nullptr ? reinterpret_cast<const char *>(mime) : "";
    const unsigned char *paths = sqlite3_column_text(stmt, 5);
    if (paths != nullptr)
        parseJsonStringArray(reinterpret_cast<const char *>(paths), &out->filePaths);
    out->imageW = sqlite3_column_int64(stmt, 6);
    out->imageH = sqlite3_column_int64(stmt, 7);
    if (sqlite3_column_type(stmt, 8) != SQLITE_NULL)
        out->fileSize = sqlite3_column_int64(stmt, 8);
    const unsigned char *sha = sqlite3_column_text(stmt, 9);
    out->imageSha = sha != nullptr ? reinterpret_cast<const char *>(sha) : "";
    out->hasImagePayload = sqlite3_column_int(stmt, 10) != 0;
    const void *identity = sqlite3_column_blob(stmt, 11);
    const int identityLen = sqlite3_column_bytes(stmt, 11);
    out->identity.clear();
    if (identity != nullptr && identityLen > 0) {
        const unsigned char *p = static_cast<const unsigned char *>(identity);
        out->identity.assign(p, p + identityLen);
    }
    return true;
}

#define CB_META_COLUMNS \
    "SELECT e.id, e.created_ms, e.pinned, e.kind, e.mime, e.file_paths_json, e.image_w, e.image_h," \
    " e.file_size, e.image_sha," \
    " EXISTS(SELECT 1 FROM payloads p WHERE p.entry_id=e.id AND p.mime=e.mime AND e.kind='image')," \
    " e.identity FROM entries e"
static const char *kMetaSelect = CB_META_COLUMNS;
static const char *kMetaById = CB_META_COLUMNS " WHERE e.id=?1";
static const char *kMetaByIdentity = CB_META_COLUMNS " WHERE e.identity=?1 AND e.kind=?2"
                                                     " ORDER BY e.created_ms DESC, e.id DESC";

bool Store::rowMeta(uint32_t id, Meta *out) const
{
    sqlite3_stmt *stmt = cached(kMetaById);
    if (stmt == nullptr)
        return false;
    StmtLease lease(stmt);
    sqlite3_bind_int64(stmt, 1, static_cast<sqlite3_int64>(id));
    return sqlite3_step(stmt) == SQLITE_ROW && readMetaRow(stmt, out);
}

bool Store::exists(uint32_t id) const
{
    if (isSecret(id))
        return true;
    Meta m;
    return rowMeta(id, &m);
}

bool Store::isSecret(uint32_t id) const
{
    for (const Secret &s : secrets_)
        if (s.id == id)
            return true;
    return false;
}

bool Store::isPinned(uint32_t id, bool *pinned) const
{
    for (const Secret &s : secrets_) {
        if (s.id == id) {
            *pinned = s.pinned;
            return true;
        }
    }
    Meta m;
    if (!rowMeta(id, &m))
        return false;
    *pinned = m.pinned;
    return true;
}

bool Store::secretView(uint32_t id, const unsigned char **data, std::size_t *len) const
{
    for (const Secret &s : secrets_) {
        if (s.id == id && !s.empty()) {
            *data = s.bytes();
            *len = s.len;
            return true;
        }
    }
    return false;
}

std::optional<uint32_t> Store::frontId() const
{
    std::optional<uint32_t> best;
    int64_t bestCreated = INT64_MIN;
    uint32_t bestId = 0;
    // Served by idx_entries_created: one index probe, not a scan.
    static const char *kFront = "SELECT id, created_ms FROM entries ORDER BY created_ms DESC, id DESC LIMIT 1";
    if (sqlite3_stmt *stmt = cached(kFront)) {
        StmtLease lease(stmt);
        if (sqlite3_step(stmt) == SQLITE_ROW) {
            bestId = static_cast<uint32_t>(sqlite3_column_int64(stmt, 0));
            bestCreated = sqlite3_column_int64(stmt, 1);
            best = bestId;
        }
    }
    for (const Secret &s : secrets_) {
        if (s.createdMs > bestCreated || (s.createdMs == bestCreated && s.id > bestId)) {
            bestCreated = s.createdMs;
            bestId = s.id;
            best = s.id;
        }
    }
    return best;
}

uint64_t Store::secretBytesTotal() const
{
    uint64_t total = 0;
    for (const Secret &s : secrets_)
        total += s.len;
    return total;
}

void Store::wipeSecrets()
{
    for (Secret &s : secrets_)
        s.clear();
    secrets_.clear();
}

// ---------------------------------------------------------------------------
// Blob transfer helpers

bool Store::blobWriteFromPayload(sqlite3_blob *blob, const PayloadIn &p) const
{
    const int want = sqlite3_blob_bytes(blob);
    if (static_cast<uint64_t>(want) != p.size)
        return false;
    if (p.inMem) {
        std::size_t off = 0;
        while (off < p.mem.size()) {
            const std::size_t chunk = std::min<std::size_t>(p.mem.size() - off, 65536);
            if (sqlite3_blob_write(blob, p.mem.data() + off, static_cast<int>(chunk), static_cast<int>(off)) != SQLITE_OK)
                return false;
            off += chunk;
        }
        return true;
    }
    const int fd = ::open(p.path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return false;
    bool ok = true;
    std::size_t off = 0;
    char buf[65536];
    while (off < p.size) {
        const ssize_t n = ::pread(fd, buf, std::min<std::size_t>(sizeof(buf), p.size - off), static_cast<off_t>(off));
        if (n <= 0) {
            ok = false;
            break;
        }
        if (sqlite3_blob_write(blob, buf, static_cast<int>(n), static_cast<int>(off)) != SQLITE_OK) {
            ok = false;
            break;
        }
        off += static_cast<std::size_t>(n);
    }
    ::close(fd);
    return ok;
}

bool Store::insertPayload(uint32_t entryId, const PayloadIn &p) const
{
    sqlite3_stmt *stmt = nullptr;
    if (sqlite3_prepare_v2(db_, "INSERT OR REPLACE INTO payloads(entry_id,mime,data) VALUES(?1,?2,zeroblob(?3))",
                           -1, &stmt, nullptr) != SQLITE_OK)
        return false;
    sqlite3_bind_int64(stmt, 1, static_cast<sqlite3_int64>(entryId));
    sqlite3_bind_text(stmt, 2, p.mime.c_str(), -1, SQLITE_TRANSIENT);
    sqlite3_bind_int64(stmt, 3, static_cast<sqlite3_int64>(p.size));
    const bool ok = sqlite3_step(stmt) == SQLITE_DONE;
    sqlite3_finalize(stmt);
    if (!ok)
        return false;
    sqlite3_blob *blob = nullptr;
    uint64_t rowid = 0;
    if (!payloadRowid(entryId, p.mime, &rowid))
        return false;
    if (sqlite3_blob_open(db_, "main", "payloads", "data", static_cast<sqlite3_int64>(rowid), 1, &blob) != SQLITE_OK)
        return false;
    const bool wrote = blobWriteFromPayload(blob, p);
    sqlite3_blob_close(blob);
    return wrote;
}

bool Store::payloadRowid(uint32_t entryId, const std::string &mime, uint64_t *rowid) const
{
    sqlite3_stmt *stmt = nullptr;
    if (sqlite3_prepare_v2(db_, "SELECT rowid FROM payloads WHERE entry_id=?1 AND mime=?2", -1, &stmt, nullptr) != SQLITE_OK)
        return false;
    sqlite3_bind_int64(stmt, 1, static_cast<sqlite3_int64>(entryId));
    sqlite3_bind_text(stmt, 2, mime.c_str(), -1, SQLITE_TRANSIENT);
    bool ok = sqlite3_step(stmt) == SQLITE_ROW;
    if (ok)
        *rowid = static_cast<uint64_t>(sqlite3_column_int64(stmt, 0));
    sqlite3_finalize(stmt);
    return ok;
}

bool Store::payloadShaHex(uint32_t entryId, const std::string &mime, std::string *hex) const
{
    uint64_t rowid = 0;
    if (!payloadRowid(entryId, mime, &rowid))
        return false;
    sqlite3_blob *blob = nullptr;
    if (sqlite3_blob_open(db_, "main", "payloads", "data", static_cast<sqlite3_int64>(rowid), 0, &blob) != SQLITE_OK)
        return false;
    Sha1 sha;
    char buf[65536];
    int off = 0;
    const int total = sqlite3_blob_bytes(blob);
    while (off < total) {
        const int chunk = std::min<int>(total - off, static_cast<int>(sizeof(buf)));
        if (sqlite3_blob_read(blob, buf, chunk, off) != SQLITE_OK) {
            sqlite3_blob_close(blob);
            return false;
        }
        sha.update(buf, static_cast<std::size_t>(chunk));
        off += chunk;
    }
    sqlite3_blob_close(blob);
    const std::vector<unsigned char> digest = sha.finish();
    *hex = sha1Hex(digest.data(), digest.size());
    return true;
}

bool Store::copyPayloadToFile(uint32_t entryId, const std::string &mime, const std::string &dest,
                              uint64_t *bytesOut) const
{
    uint64_t rowid = 0;
    if (!payloadRowid(entryId, mime, &rowid))
        return false;
    sqlite3_blob *blob = nullptr;
    if (sqlite3_blob_open(db_, "main", "payloads", "data", static_cast<sqlite3_int64>(rowid), 0, &blob) != SQLITE_OK)
        return false;
    const int fd = ::open(dest.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
    if (fd < 0) {
        sqlite3_blob_close(blob);
        return false;
    }
    ::fchmod(fd, 0600);
    char buf[65536];
    int off = 0;
    const int total = sqlite3_blob_bytes(blob);
    bool ok = true;
    while (off < total) {
        const int chunk = std::min<int>(total - off, static_cast<int>(sizeof(buf)));
        if (sqlite3_blob_read(blob, buf, chunk, off) != SQLITE_OK) {
            ok = false;
            break;
        }
        if (!writeAllFd(fd, buf, static_cast<std::size_t>(chunk))) {
            ok = false;
            break;
        }
        off += chunk;
    }
    ::close(fd);
    sqlite3_blob_close(blob);
    if (!ok)
        ::unlink(dest.c_str());
    else if (bytesOut != nullptr)
        *bytesOut = static_cast<uint64_t>(total);
    return ok;
}

void Store::deleteRowFiles(const Meta &m) const
{
    if (m.hasImagePayload)
        ::unlink(previewFileFor(m).c_str());
}

// ---------------------------------------------------------------------------
// Capture classification and insert

namespace {

const PayloadIn *payloadByBase(const std::vector<PayloadIn> &payloads, const std::string &base)
{
    for (const PayloadIn &p : payloads)
        if (mimeBase(p.mime) == base)
            return &p;
    return nullptr;
}

std::string keyByBase(const std::vector<PayloadIn> &payloads, const std::string &base)
{
    for (const PayloadIn &p : payloads)
        if (mimeBase(p.mime) == base)
            return p.mime;
    return "";
}

struct Classified {
    std::string kind;
    std::string mime;
    // Raw/preview sources: a payload index, a literal, or none.
    struct SrcDesc {
        int kind = 0; // 0 none, 1 payload, 2 literal
        int payload = -1;
        std::string literal;
    };
    SrcDesc raw;
    SrcDesc preview;
    std::vector<std::string> filePaths;
    std::string imageFilePath;
    int imagePayload = -1;
    int64_t imageW = 0;
    int64_t imageH = 0;
    std::optional<int64_t> fileSize;
    std::string imageSha;
    int secretPayload = -1;
    std::string secretMime;
    // Payloads to store beside the row, indexes into the input list.
    std::vector<int> secondaryIdx;
};

} // namespace

AddResult Store::addCapture(const std::vector<std::string> &offered,
                            const std::vector<PayloadIn> &payloads, int64_t nowMs)
{
    AddResult result;
    uint64_t totalBytes = 0;
    for (const PayloadIn &p : payloads)
        totalBytes += p.size;
    if (totalBytes > kMaxEntryBytes)
        return result;
    const int64_t now = nowMs != 0 ? nowMs : static_cast<int64_t>(::time(nullptr)) * 1000;

    // --- secret determination ---
    bool secret = false;
    if (const PayloadIn *hint = payloadByBase(payloads, kHintBase)) {
        PayloadView view;
        if (viewPayload(*hint, &view) && trimAscii(std::string(view.text())) == "secret")
            secret = true;
    }
    if (!secret) {
        for (const std::string &mime : offered) {
            if (mimeBase(mime) == kHintBase)
                continue;
            if (isCredentialMime(mime)) {
                secret = true;
                break;
            }
        }
    }

    const PayloadIn *uriP = payloadByBase(payloads, "text/uri-list");
    const PayloadIn *textP = payloadByBase(payloads, "text/plain");
    const PayloadIn *htmlP = payloadByBase(payloads, "text/html");
    const PayloadIn *imageP = nullptr;
    std::string imageMimeKey;
    for (const std::string &mime : offered) {
        if (startsWith(mimeBase(mime), "image/")) {
            if (const PayloadIn *p = payloadByBase(payloads, mimeBase(mime))) {
                imageP = p;
                imageMimeKey = p->mime;
                break;
            }
        }
    }
    auto payloadIndex = [&](const PayloadIn *p) -> int {
        if (p == nullptr)
            return -1;
        return static_cast<int>(p - payloads.data());
    };

    Classified c;
    auto collectOffers = [&](const std::string &primaryKey) {
        c.secondaryIdx.clear();
        for (std::size_t i = 0; i < payloads.size(); i++) {
            const PayloadIn &p = payloads[i];
            const std::string base = mimeBase(p.mime);
            if (base == kHintBase)
                continue;
            if (p.mime == primaryKey)
                continue;
            // Image bytes live in the primary payload row only.
            if (startsWith(base, "image/"))
                continue;
            c.secondaryIdx.push_back(static_cast<int>(i));
        }
    };

    // Views over staged text payloads live for the classification below.
    PayloadView uriView;
    PayloadView textView;
    PayloadView htmlView;

    if (secret) {
        const PayloadIn *secretP = textP;
        std::string secretMime = keyByBase(payloads, "text/plain");
        if (secretP == nullptr) {
            for (const PayloadIn &p : payloads) {
                const std::string base = mimeBase(p.mime);
                if (base == kHintBase || isMarkerMime(p.mime))
                    continue;
                secretP = &p;
                secretMime = p.mime;
                break;
            }
        }
        if (secretP == nullptr || secretP->size == 0)
            return result;
        c.kind = "secret";
        c.mime = secretMime.empty() ? "text/plain" : secretMime;
        c.secretPayload = payloadIndex(secretP);
    } else if (uriP != nullptr) {
        if (!viewPayload(*uriP, &uriView))
            return result;
        const std::string_view uriText = uriView.text();
        const std::vector<std::string> paths = parseUriListPaths(uriText);
        const std::vector<std::string> netUris = extractNetworkUris(uriText);
        const std::string trimmed(trimView(uriText));
        auto fillFromText = [&](const PayloadIn &tp, bool networkOk) -> bool {
            if (!viewPayload(tp, &textView))
                return false;
            const std::string t(textView.text());
            if (t.empty())
                return false;
            const std::string imgPath = textImagePath(t);
            c.mime = keyByBase(payloads, "text/plain");
            if (c.mime.empty())
                c.mime = "text/plain";
            c.raw = {1, payloadIndex(&tp), ""};
            c.preview = {1, payloadIndex(&tp), ""};
            if (!imgPath.empty()) {
                c.kind = "image";
                c.imageFilePath = imgPath;
                c.filePaths = {imgPath};
                c.mime = mimeForImageExt(imgPath);
            } else if (networkOk && isNetworkUri(trimAscii(t))) {
                c.kind = "network";
                c.filePaths = {trimAscii(t)};
                c.preview = {2, -1, trimAscii(t)};
            } else {
                c.kind = isUrlText(t) ? "url" : "text";
            }
            return true;
        };
        if (!paths.empty()) {
            c.mime = "text/uri-list";
            c.raw = {2, -1, trimmed};
            c.filePaths = paths;
            c.preview = {2, -1, paths.size() == 1 ? homeTilde(paths[0]) : ""};
            if (paths.size() == 1) {
                const std::string &p = paths[0];
                if (isImageExtPath(p)) {
                    c.kind = "image";
                    c.imageFilePath = p;
                } else if (isArchiveExtPath(p)) {
                    c.kind = "archive";
                } else if (isDirPath(p)) {
                    c.kind = "folder";
                } else {
                    c.kind = "file";
                    struct stat st {};
                    if (::stat(p.c_str(), &st) == 0 && S_ISREG(st.st_mode))
                        c.fileSize = static_cast<int64_t>(st.st_size);
                }
            } else {
                c.kind = "files";
            }
            collectOffers(keyByBase(payloads, "text/uri-list"));
        } else if (!netUris.empty()) {
            c.kind = "network";
            c.mime = "text/uri-list";
            c.raw = {2, -1, trimmed};
            c.filePaths = netUris;
            c.preview = {2, -1, netUris[0]};
            collectOffers(keyByBase(payloads, "text/uri-list"));
        } else if (textP != nullptr) {
            if (!fillFromText(*textP, true))
                return result;
            collectOffers(keyByBase(payloads, "text/plain"));
        } else if (!trimmed.empty()) {
            c.kind = "text";
            c.mime = "text/uri-list";
            c.raw = {2, -1, trimmed};
            c.preview = {2, -1, trimmed};
            collectOffers(keyByBase(payloads, "text/uri-list"));
        } else {
            return result;
        }
    } else if (imageP != nullptr) {
        c.kind = "image";
        c.mime = imageMimeKey;
        c.imagePayload = payloadIndex(imageP);
        Sha1 sha;
        if (!shaOfPayload(*imageP, &sha))
            return result;
        const std::vector<unsigned char> digest = sha.finish();
        c.imageSha = sha1Hex(digest.data(), digest.size());
        c.fileSize = static_cast<int64_t>(imageP->size);
        // Whole-payload view (mmap for staged files): the sniffer seeks
        // to the frame header wherever it sits.
        PayloadView iv;
        if (viewPayload(*imageP, &iv)) {
            const probe::MemSource src(iv.data, iv.size);
            probe::sniffImage(src, &c.imageW, &c.imageH);
        }
        collectOffers(imageMimeKey);
    } else if (textP != nullptr) {
        if (!viewPayload(*textP, &textView))
            return result;
        const std::string t(textView.text());
        if (t.empty())
            return result;
        const std::string imgPath = textImagePath(t);
        c.mime = keyByBase(payloads, "text/plain");
        if (c.mime.empty())
            c.mime = "text/plain";
        c.raw = {1, payloadIndex(textP), ""};
        c.preview = {1, payloadIndex(textP), ""};
        if (!imgPath.empty()) {
            c.kind = "image";
            c.imageFilePath = imgPath;
            c.filePaths = {imgPath};
            c.mime = mimeForImageExt(imgPath);
        } else {
            const std::string trimmed = trimAscii(t);
            const std::vector<std::string> lines = uriLines(trimmed);
            bool allNetwork = !lines.empty();
            for (const std::string &line : lines)
                if (!isNetworkUri(line))
                    allNetwork = false;
            if (isNetworkUri(trimmed) || allNetwork) {
                c.kind = "network";
                std::vector<std::string> nets = extractNetworkUris(trimmed);
                if (nets.empty())
                    nets = {trimmed};
                c.filePaths = nets;
                c.preview = {2, -1, nets[0]};
            } else if (isUrlText(trimmed)) {
                c.kind = "url";
            } else {
                c.kind = "text";
            }
        }
        collectOffers(keyByBase(payloads, "text/plain"));
    } else if (htmlP != nullptr) {
        if (!viewPayload(*htmlP, &htmlView))
            return result;
        const std::string t(htmlView.text());
        if (t.empty())
            return result;
        c.kind = "text";
        c.mime = keyByBase(payloads, "text/html");
        if (c.mime.empty())
            c.mime = "text/html";
        c.raw = {1, payloadIndex(htmlP), ""};
        c.preview = {1, payloadIndex(htmlP), ""};
        collectOffers(keyByBase(payloads, "text/html"));
    } else {
        return result;
    }
    (void)htmlP;

    // --- identity ---
    Sha1 identitySha;
    auto addMarkerIdentity = [&]() {
        for (const char *markerBase : kMarkerBases) {
            if (const PayloadIn *p = payloadByBase(payloads, markerBase)) {
                identitySha.update(markerBase, std::strlen(markerBase));
                const unsigned char zero = 0;
                identitySha.update(&zero, 1);
                PayloadView mv;
                if (viewPayload(*p, &mv)) {
                    identitySha.update(mv.data, mv.size);
                    identitySha.update(&zero, 1);
                }
            }
        }
    };
    const bool uriFamilyKind = c.kind == "file" || c.kind == "folder" || c.kind == "archive" || c.kind == "files"
        || c.kind == "folders" || c.kind == "network" || (c.kind == "image" && !c.imageFilePath.empty());
    if (c.kind == "secret") {
        const PayloadIn &p = payloads[static_cast<std::size_t>(c.secretPayload)];
        if (!shaOfPayload(p, &identitySha))
            return result;
    } else if (uriFamilyKind) {
        for (std::size_t i = 0; i < c.filePaths.size(); i++) {
            if (i > 0)
                identitySha.update("\n", 1);
            identitySha.update(c.filePaths[i].data(), c.filePaths[i].size());
        }
        addMarkerIdentity();
    } else if (c.kind == "image" && c.imagePayload >= 0) {
        if (!shaOfPayload(payloads[static_cast<std::size_t>(c.imagePayload)], &identitySha))
            return result;
        addMarkerIdentity();
    } else {
        // text / url: raw bytes, from the staged payload or the literal.
        if (c.raw.kind == 2) {
            identitySha.update(c.raw.literal.data(), c.raw.literal.size());
        } else if (c.raw.kind == 1) {
            if (!shaOfPayload(payloads[static_cast<std::size_t>(c.raw.payload)], &identitySha))
                return result;
        }
        addMarkerIdentity();
    }
    const std::vector<unsigned char> identity = identitySha.finish();

    // --- dedupe against live secrets ---
    if (c.kind == "secret") {
        const PayloadIn &p = payloads[static_cast<std::size_t>(c.secretPayload)];
        PayloadView sv;
        if (!viewPayload(p, &sv))
            return result;
        for (Secret &s : secrets_) {
            if (s.empty() || s.len != sv.size)
                continue;
            if (std::memcmp(s.bytes(), sv.data, sv.size) != 0)
                continue;
            result.id = s.id;
            result.kind = "secret";
            result.isNew = false;
            if (!s.pinned) {
                s.createdMs = now;
                revision_++;
                if (!execSql(db_, "BEGIN IMMEDIATE"))
                    return result;
                const bool metaOk = writeMetaTxn();
                execSql(db_, metaOk ? "COMMIT" : "ROLLBACK");
                result.changed = true;
            }
            return result;
        }
        // New secret: memory only.
        Secret fresh;
        fresh.setFrom(sv.data, sv.size);
        fresh.id = nextId_++;
        fresh.createdMs = now;
        fresh.pinned = false;
        fresh.mime = c.mime;
        fresh.identity = identity;
        const uint32_t freshId = fresh.id;
        secrets_.push_back(std::move(fresh));
        revision_++;
        if (!execSql(db_, "BEGIN IMMEDIATE"))
            return result;
        const bool metaOk = writeMetaTxn();
        execSql(db_, metaOk ? "COMMIT" : "ROLLBACK");
        ensureSecretCapacity();
        trimUnpinned();
        if (!isSecret(freshId))
            return result;
        result.id = freshId;
        result.isNew = true;
        result.changed = true;
        result.kind = "secret";
        return result;
    }

    // --- dedupe against database rows ---
    {
        sqlite3_stmt *stmt = nullptr;
        if (sqlite3_prepare_v2(db_, kMetaByIdentity, -1, &stmt, nullptr) == SQLITE_OK) {
            sqlite3_bind_blob(stmt, 1, identity.data(), static_cast<int>(identity.size()), SQLITE_STATIC);
            sqlite3_bind_text(stmt, 2, c.kind.c_str(), -1, SQLITE_STATIC);
            while (sqlite3_step(stmt) == SQLITE_ROW) {
                Meta existing;
                readMetaRow(stmt, &existing);
                if (c.kind == "image" && c.imagePayload >= 0) {
                    if (!existing.fileSize.has_value() || !c.fileSize.has_value() || *existing.fileSize != *c.fileSize)
                        continue;
                }
                sqlite3_finalize(stmt);
                // Merge richer secondary offers into the surviving row.
                bool offersChanged = false;
                if (!execSql(db_, "BEGIN IMMEDIATE"))
                    return result;
                for (int idx : c.secondaryIdx) {
                    const PayloadIn &p = payloads[static_cast<std::size_t>(idx)];
                    std::string oldSha;
                    const bool had = payloadShaHex(existing.id, p.mime, &oldSha);
                    Sha1 psha;
                    shaOfPayload(p, &psha);
                    const std::vector<unsigned char> pd = psha.finish();
                    const std::string newSha = sha1Hex(pd.data(), pd.size());
                    if (!had || oldSha != newSha) {
                        if (!insertPayload(existing.id, p)) {
                            execSql(db_, "ROLLBACK");
                            return result;
                        }
                        offersChanged = true;
                    }
                }
                bool txnOk = true;
                if (!existing.pinned) {
                    sqlite3_stmt *upd = nullptr;
                    if (sqlite3_prepare_v2(db_, "UPDATE entries SET created_ms=?1 WHERE id=?2", -1, &upd, nullptr) == SQLITE_OK) {
                        sqlite3_bind_int64(upd, 1, now);
                        sqlite3_bind_int64(upd, 2, static_cast<sqlite3_int64>(existing.id));
                        txnOk = sqlite3_step(upd) == SQLITE_DONE;
                        sqlite3_finalize(upd);
                    } else {
                        txnOk = false;
                    }
                }
                if (txnOk && (offersChanged || !existing.pinned)) {
                    revision_++;
                    txnOk = writeMetaTxn();
                }
                execSql(db_, txnOk ? "COMMIT" : "ROLLBACK");
                if (!txnOk)
                    return result;
                result.id = existing.id;
                result.kind = c.kind;
                result.isNew = false;
                result.changed = offersChanged || !existing.pinned;
                return result;
            }
            sqlite3_finalize(stmt);
        }
    }

    // --- insert new row ---
    const uint32_t id = nextId_++;
    Meta freshMeta;
    freshMeta.id = id;
    freshMeta.kind = c.kind;
    freshMeta.mime = c.mime;
    freshMeta.filePaths = c.filePaths;
    freshMeta.imageW = c.imageW;
    freshMeta.imageH = c.imageH;
    freshMeta.fileSize = c.fileSize;
    freshMeta.imageSha = c.imageSha;
    freshMeta.hasImagePayload = c.imagePayload >= 0;
    const std::string previewPath = freshMeta.hasImagePayload ? previewFileFor(freshMeta) : std::string();

    // Materialize the preview before the row commits; a failed copy
    // leaves no row and no preview behind.
    std::string previewTmp;
    if (freshMeta.hasImagePayload) {
        const PayloadIn &p = payloads[static_cast<std::size_t>(c.imagePayload)];
        previewTmp = previewPath + ".tmp";
        const int fd = ::open(previewTmp.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0600);
        if (fd < 0)
            return result;
        ::fchmod(fd, 0600);
        bool ok = true;
        if (p.inMem) {
            ok = writeAllFd(fd, p.mem.data(), p.mem.size());
        } else {
            const int src = ::open(p.path.c_str(), O_RDONLY | O_CLOEXEC);
            if (src < 0)
                ok = false;
            char buf[65536];
            ssize_t n;
            while (ok && (n = ::read(src, buf, sizeof(buf))) > 0)
                ok = writeAllFd(fd, buf, static_cast<std::size_t>(n));
            if (src >= 0)
                ::close(src);
        }
        ::close(fd);
        if (!ok) {
            ::unlink(previewTmp.c_str());
            return result;
        }
    }

    if (!execSql(db_, "BEGIN IMMEDIATE")) {
        if (!previewTmp.empty())
            ::unlink(previewTmp.c_str());
        return result;
    }
    bool ok = true;
    {
        // preview/raw are zeroblob placeholders filled by blob writes
        // below, so large text never sits in RAM as a bound copy.
        const char *sql =
            "INSERT INTO entries(id,created_ms,pinned,kind,mime,preview,raw,file_paths_json,"
            "image_w,image_h,file_size,total_size,folders_count,all_folders,git_json,file_meta_json,"
            "image_sha,identity) VALUES(?1,?2,0,?3,?4,zeroblob(?5),zeroblob(?6),?7,?8,?9,?10,NULL,0,0,NULL,NULL,?11,?12)";
        sqlite3_stmt *stmt = nullptr;
        ok = sqlite3_prepare_v2(db_, sql, -1, &stmt, nullptr) == SQLITE_OK;
        if (ok) {
            auto descLen = [&](const Classified::SrcDesc &d) -> uint64_t {
                if (d.kind == 1)
                    return payloads[static_cast<std::size_t>(d.payload)].size;
                if (d.kind == 2)
                    return d.literal.size();
                return 0;
            };
            std::string rawLiteral;
            uint64_t rawLen = 0;
            if (freshMeta.hasImagePayload) {
                rawLiteral = "image:" + previewPath;
                rawLen = rawLiteral.size();
            } else {
                rawLen = descLen(c.raw);
            }
            const uint64_t previewLen = descLen(c.preview);
            sqlite3_bind_int64(stmt, 1, static_cast<sqlite3_int64>(id));
            sqlite3_bind_int64(stmt, 2, now);
            sqlite3_bind_text(stmt, 3, c.kind.c_str(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_text(stmt, 4, c.mime.c_str(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int64(stmt, 5, static_cast<sqlite3_int64>(previewLen));
            sqlite3_bind_int64(stmt, 6, static_cast<sqlite3_int64>(rawLen));
            sqlite3_bind_text(stmt, 7, jsonStringArray(c.filePaths).c_str(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_int64(stmt, 8, c.imageW);
            sqlite3_bind_int64(stmt, 9, c.imageH);
            if (c.fileSize.has_value())
                sqlite3_bind_int64(stmt, 10, *c.fileSize);
            else
                sqlite3_bind_null(stmt, 10);
            if (c.imageSha.empty())
                sqlite3_bind_null(stmt, 11);
            else
                sqlite3_bind_text(stmt, 11, c.imageSha.c_str(), -1, SQLITE_TRANSIENT);
            sqlite3_bind_blob(stmt, 12, identity.data(), static_cast<int>(identity.size()), SQLITE_TRANSIENT);
            ok = sqlite3_step(stmt) == SQLITE_DONE;
            sqlite3_finalize(stmt);

            auto fillTextColumn = [&](const char *column, uint64_t len, const std::string &literal,
                                      int payloadIdx) -> bool {
                if (len == 0)
                    return true;
                sqlite3_blob *blob = nullptr;
                if (sqlite3_blob_open(db_, "main", "entries", column, static_cast<sqlite3_int64>(id), 1, &blob) != SQLITE_OK)
                    return false;
                bool good = true;
                if (payloadIdx >= 0) {
                    const PayloadIn &p = payloads[static_cast<std::size_t>(payloadIdx)];
                    good = blobWriteFromPayload(blob, p);
                } else {
                    std::size_t off = 0;
                    while (good && off < literal.size()) {
                        const std::size_t chunk = std::min<std::size_t>(literal.size() - off, 65536);
                        good = sqlite3_blob_write(blob, literal.data() + off, static_cast<int>(chunk),
                                                  static_cast<int>(off)) == SQLITE_OK;
                        off += chunk;
                    }
                }
                sqlite3_blob_close(blob);
                return good;
            };
            auto fillDesc = [&](const char *column, const Classified::SrcDesc &d) -> bool {
                if (d.kind == 1)
                    return fillTextColumn(column, descLen(d), "", d.payload);
                if (d.kind == 2)
                    return fillTextColumn(column, d.literal.size(), d.literal, -1);
                return true;
            };
            if (ok && freshMeta.hasImagePayload) {
                ok = fillTextColumn("raw", rawLiteral.size(), rawLiteral, -1);
            } else if (ok) {
                ok = fillDesc("raw", c.raw);
                if (ok)
                    ok = fillDesc("preview", c.preview);
            }
        }
    }
    if (ok && c.imagePayload >= 0)
        ok = insertPayload(id, payloads[static_cast<std::size_t>(c.imagePayload)]);
    if (ok) {
        for (int idx : c.secondaryIdx) {
            if (!insertPayload(id, payloads[static_cast<std::size_t>(idx)])) {
                ok = false;
                break;
            }
        }
    }
    if (ok) {
        revision_++;
        ok = writeMetaTxn();
    }
    execSql(db_, ok ? "COMMIT" : "ROLLBACK");
    if (!ok) {
        if (!previewTmp.empty())
            ::unlink(previewTmp.c_str());
        return result;
    }
    if (!previewTmp.empty() && ::rename(previewTmp.c_str(), previewPath.c_str()) != 0) {
        ::unlink(previewTmp.c_str());
        removeEntry(id);
        return result;
    }
    trimUnpinned();
    result.id = id;
    result.isNew = true;
    result.changed = true;
    result.kind = c.kind;
    return result;
}

void Store::trimUnpinned()
{
    while (true) {
        int unpinned = 0;
        sqlite3_stmt *stmt = nullptr;
        if (sqlite3_prepare_v2(db_, "SELECT COUNT(*) FROM entries WHERE pinned=0", -1, &stmt, nullptr) == SQLITE_OK) {
            if (sqlite3_step(stmt) == SQLITE_ROW)
                unpinned = sqlite3_column_int(stmt, 0);
            sqlite3_finalize(stmt);
        }
        for (const Secret &s : secrets_)
            if (!s.pinned)
                unpinned++;
        if (unpinned <= kMaxUnpinned)
            return;
        // Oldest unpinned candidate across both stores.
        uint32_t victim = 0;
        int64_t victimCreated = INT64_MAX;
        uint32_t victimId = UINT32_MAX;
        bool victimSecret = false;
        if (sqlite3_prepare_v2(db_, (std::string(kMetaSelect) + " WHERE e.pinned=0 ORDER BY e.created_ms ASC, e.id ASC LIMIT 1").c_str(), -1, &stmt, nullptr) == SQLITE_OK) {
            if (sqlite3_step(stmt) == SQLITE_ROW) {
                Meta m;
                readMetaRow(stmt, &m);
                victim = m.id;
                victimCreated = m.createdMs;
                victimId = m.id;
                deleteRowFiles(m);
            }
            sqlite3_finalize(stmt);
        }
        for (const Secret &s : secrets_) {
            if (!s.pinned && (s.createdMs < victimCreated || (s.createdMs == victimCreated && s.id < victimId))) {
                victim = s.id;
                victimCreated = s.createdMs;
                victimId = s.id;
                victimSecret = true;
            }
        }
        if (victim == 0 && !victimSecret)
            return;
        if (victimSecret) {
            secrets_.erase(std::remove_if(secrets_.begin(), secrets_.end(),
                                           [victim](const Secret &s) { return s.id == victim; }),
                           secrets_.end());
        } else if (!removeEntry(victim)) {
            return;
        }
    }
}

bool Store::ensureSecretCapacity()
{
    while (secretBytesTotal() > kMaxSecretBytes && !secrets_.empty()) {
        std::size_t oldest = 0;
        for (std::size_t i = 1; i < secrets_.size(); i++) {
            if (secrets_[i].createdMs < secrets_[oldest].createdMs
                || (secrets_[i].createdMs == secrets_[oldest].createdMs && secrets_[i].id < secrets_[oldest].id))
                oldest = i;
        }
        secrets_.erase(secrets_.begin() + static_cast<std::ptrdiff_t>(oldest));
    }
    return true;
}

bool Store::activatePromote(uint32_t id, int64_t nowMs)
{
    if (!canOffer(id))
        return false;
    const int64_t now = nowMs != 0 ? nowMs : static_cast<int64_t>(::time(nullptr)) * 1000;
    for (Secret &s : secrets_) {
        if (s.id != id)
            continue;
        s.createdMs = now;
        revision_++;
        if (!execSql(db_, "BEGIN IMMEDIATE"))
            return false;
        const bool ok = writeMetaTxn();
        execSql(db_, ok ? "COMMIT" : "ROLLBACK");
        return ok;
    }
    if (!execSql(db_, "BEGIN IMMEDIATE"))
        return false;
    sqlite3_stmt *stmt = nullptr;
    bool ok = sqlite3_prepare_v2(db_, "UPDATE entries SET created_ms=?1 WHERE id=?2", -1, &stmt, nullptr) == SQLITE_OK;
    if (ok) {
        sqlite3_bind_int64(stmt, 1, now);
        sqlite3_bind_int64(stmt, 2, static_cast<sqlite3_int64>(id));
        ok = sqlite3_step(stmt) == SQLITE_DONE && sqlite3_changes(db_) > 0;
        sqlite3_finalize(stmt);
    }
    if (ok) {
        revision_++;
        ok = writeMetaTxn();
    }
    execSql(db_, ok ? "COMMIT" : "ROLLBACK");
    return ok;
}

bool Store::setPinned(uint32_t id, bool pinned)
{
    for (Secret &s : secrets_) {
        if (s.id != id)
            continue;
        if (s.pinned == pinned)
            return true;
        s.pinned = pinned;
        revision_++;
        if (!execSql(db_, "BEGIN IMMEDIATE"))
            return false;
        const bool ok = writeMetaTxn();
        execSql(db_, ok ? "COMMIT" : "ROLLBACK");
        return ok;
    }
    Meta m;
    if (!rowMeta(id, &m))
        return false;
    if (m.pinned == pinned)
        return true;
    if (!execSql(db_, "BEGIN IMMEDIATE"))
        return false;
    sqlite3_stmt *stmt = nullptr;
    bool ok = sqlite3_prepare_v2(db_, "UPDATE entries SET pinned=?1 WHERE id=?2", -1, &stmt, nullptr) == SQLITE_OK;
    if (ok) {
        sqlite3_bind_int(stmt, 1, pinned ? 1 : 0);
        sqlite3_bind_int64(stmt, 2, static_cast<sqlite3_int64>(id));
        ok = sqlite3_step(stmt) == SQLITE_DONE;
        sqlite3_finalize(stmt);
    }
    if (ok) {
        revision_++;
        // Unpinning can push the bucket over the cap.
        ok = writeMetaTxn();
    }
    execSql(db_, ok ? "COMMIT" : "ROLLBACK");
    if (ok && !pinned)
        trimUnpinned();
    return ok;
}

bool Store::removeEntry(uint32_t id)
{
    for (std::size_t i = 0; i < secrets_.size(); i++) {
        if (secrets_[i].id != id)
            continue;
        secrets_.erase(secrets_.begin() + static_cast<std::ptrdiff_t>(i));
        revision_++;
        if (!execSql(db_, "BEGIN IMMEDIATE"))
            return false;
        const bool ok = writeMetaTxn();
        execSql(db_, ok ? "COMMIT" : "ROLLBACK");
        return ok;
    }
    Meta m;
    if (!rowMeta(id, &m))
        return false;
    if (!execSql(db_, "BEGIN IMMEDIATE"))
        return false;
    sqlite3_stmt *stmt = nullptr;
    bool ok = sqlite3_prepare_v2(db_, "DELETE FROM entries WHERE id=?1", -1, &stmt, nullptr) == SQLITE_OK;
    if (ok) {
        sqlite3_bind_int64(stmt, 1, static_cast<sqlite3_int64>(id));
        ok = sqlite3_step(stmt) == SQLITE_DONE;
        sqlite3_finalize(stmt);
    }
    if (ok) {
        revision_++;
        ok = writeMetaTxn();
    }
    execSql(db_, ok ? "COMMIT" : "ROLLBACK");
    if (ok)
        deleteRowFiles(m);
    return ok;
}

uint32_t Store::clearBucket(bool pinned)
{
    uint32_t removed = 0;
    std::vector<Meta> victims;
    sqlite3_stmt *stmt = nullptr;
    if (sqlite3_prepare_v2(db_, (std::string(kMetaSelect) + " WHERE e.pinned=?1").c_str(), -1, &stmt, nullptr) == SQLITE_OK) {
        sqlite3_bind_int(stmt, 1, pinned ? 1 : 0);
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            Meta m;
            readMetaRow(stmt, &m);
            victims.push_back(std::move(m));
        }
        sqlite3_finalize(stmt);
    }
    for (const Secret &s : secrets_)
        if (s.pinned == pinned)
            removed++;
    removed += static_cast<uint32_t>(victims.size());
    if (removed == 0)
        return 0;
    if (!execSql(db_, "BEGIN IMMEDIATE"))
        return 0;
    bool ok = sqlite3_prepare_v2(db_, "DELETE FROM entries WHERE pinned=?1", -1, &stmt, nullptr) == SQLITE_OK;
    if (ok) {
        sqlite3_bind_int(stmt, 1, pinned ? 1 : 0);
        ok = sqlite3_step(stmt) == SQLITE_DONE;
        sqlite3_finalize(stmt);
    }
    if (ok) {
        revision_++;
        ok = writeMetaTxn();
    }
    execSql(db_, ok ? "COMMIT" : "ROLLBACK");
    if (!ok)
        return 0;
    secrets_.erase(std::remove_if(secrets_.begin(), secrets_.end(),
                                   [pinned](const Secret &s) { return s.pinned == pinned; }),
                   secrets_.end());
    for (const Meta &m : victims)
        deleteRowFiles(m);
    return removed;
}

bool Store::canOffer(uint32_t id) const
{
    for (const Secret &s : secrets_)
        if (s.id == id)
            return !s.empty();
    Meta m;
    if (!rowMeta(id, &m))
        return false;
    if (m.hasImagePayload)
        return true;
    if (m.kind == "file" || m.kind == "folder" || m.kind == "archive" || m.kind == "files"
        || m.kind == "folders" || m.kind == "network")
        return !m.filePaths.empty();
    if (m.kind == "image")
        return !m.filePaths.empty();
    // text / url: the raw column must be present.
    sqlite3_stmt *stmt = nullptr;
    if (sqlite3_prepare_v2(db_, "SELECT raw IS NOT NULL FROM entries WHERE id=?1", -1, &stmt, nullptr) != SQLITE_OK)
        return false;
    sqlite3_bind_int64(stmt, 1, static_cast<sqlite3_int64>(id));
    bool ok = sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_int(stmt, 0) != 0;
    sqlite3_finalize(stmt);
    return ok;
}

bool Store::offerItems(uint32_t id, std::vector<OfferItem> *items) const
{
    items->clear();
    for (const Secret &s : secrets_) {
        if (s.id != id)
            continue;
        if (s.empty())
            return false;
        OfferItem primary;
        primary.src = OfferItem::SecretBytes;
        primary.entryId = id;
        primary.mime = mimeBase(s.mime) == "text/plain" ? s.mime : "text/plain";
        items->push_back(primary);
        OfferItem hint;
        hint.src = OfferItem::Mem;
        hint.mime = "x-kde-passwordManagerHint";
        hint.mem = "secret";
        items->push_back(hint);
        return true;
    }
    Meta m;
    if (!rowMeta(id, &m))
        return false;
    auto addPayloadItem = [&](const std::string &mime) {
        uint64_t rowid = 0;
        if (mime.empty() || !payloadRowid(id, mime, &rowid))
            return;
        for (const OfferItem &have : *items)
            if (have.mime == mime)
                return;
        OfferItem item;
        item.src = OfferItem::PayloadBlob;
        item.mime = mime;
        item.payloadRowid = rowid;
        items->push_back(item);
    };
    if (m.hasImagePayload) {
        addPayloadItem(m.mime);
    } else if (m.kind == "file" || m.kind == "folder" || m.kind == "archive" || m.kind == "files"
               || m.kind == "folders" || m.kind == "network"
               || (m.kind == "image" && !m.filePaths.empty())) {
        if (m.filePaths.empty())
            return false;
        std::string uris;
        for (std::size_t i = 0; i < m.filePaths.size(); i++) {
            if (i > 0)
                uris.push_back('\n');
            const std::string &p = m.filePaths[i];
            uris += p.find("://") != std::string::npos ? p : toFileUri(p);
        }
        OfferItem item;
        item.src = OfferItem::Mem;
        item.mime = "text/uri-list";
        item.mem = std::move(uris);
        items->push_back(item);
    } else if (m.kind == "text" || m.kind == "url") {
        OfferItem item;
        item.src = OfferItem::RawColumn;
        item.entryId = id;
        item.mime = m.mime.empty() ? "text/plain" : m.mime;
        items->push_back(item);
    } else if (m.kind == "image") {
        return false;
    } else {
        OfferItem item;
        item.src = OfferItem::RawColumn;
        item.entryId = id;
        item.mime = m.mime.empty() ? "text/plain" : m.mime;
        items->push_back(item);
    }
    // Secondary offers (textual payloads and markers).
    {
        sqlite3_stmt *stmt = nullptr;
        if (sqlite3_prepare_v2(db_, "SELECT rowid, mime FROM payloads WHERE entry_id=?1 ORDER BY mime", -1, &stmt, nullptr) == SQLITE_OK) {
            sqlite3_bind_int64(stmt, 1, static_cast<sqlite3_int64>(id));
            while (sqlite3_step(stmt) == SQLITE_ROW) {
                const unsigned char *mimeT = sqlite3_column_text(stmt, 1);
                if (mimeT == nullptr)
                    continue;
                const std::string mime(reinterpret_cast<const char *>(mimeT));
                if (m.hasImagePayload && mime == m.mime)
                    continue;
                bool dup = false;
                for (const OfferItem &have : *items)
                    if (have.mime == mime)
                        dup = true;
                if (dup)
                    continue;
                OfferItem item;
                item.src = OfferItem::PayloadBlob;
                item.mime = mime;
                item.payloadRowid = static_cast<uint64_t>(sqlite3_column_int64(stmt, 0));
                items->push_back(item);
            }
            sqlite3_finalize(stmt);
        }
    }
    return !items->empty();
}

// ---------------------------------------------------------------------------
// Serialization (D-Bus List rows; the shell stream uses streamRows)

namespace {
std::string missingTextFor(std::size_t paths);
} // namespace

void Store::serializeDbRow(uint32_t id, FILE *out, bool *ok) const
{
    // Full row including preview/raw/offers, streamed field by field.
    sqlite3_stmt *stmt = nullptr;
    const char *sql =
        "SELECT e.id,e.created_ms,e.pinned,e.kind,e.mime,e.file_paths_json,e.image_w,e.image_h,"
        "e.file_size,e.image_sha,e.git_json,e.file_meta_json,e.total_size,e.folders_count,"
        "e.all_folders, EXISTS(SELECT 1 FROM payloads p WHERE p.entry_id=e.id AND p.mime=e.mime AND e.kind='image'),"
        " e.folder_count, e.missing FROM entries e WHERE e.id=?1";
    if (sqlite3_prepare_v2(db_, sql, -1, &stmt, nullptr) != SQLITE_OK) {
        *ok = false;
        return;
    }
    sqlite3_bind_int64(stmt, 1, static_cast<sqlite3_int64>(id));
    if (sqlite3_step(stmt) != SQLITE_ROW) {
        sqlite3_finalize(stmt);
        *ok = false;
        return;
    }
    auto colText = [&](int col) -> std::string {
        const unsigned char *t = sqlite3_column_text(stmt, col);
        return t != nullptr ? std::string(reinterpret_cast<const char *>(t),
                                          static_cast<std::size_t>(sqlite3_column_bytes(stmt, col)))
                            : std::string();
    };
    Meta m;
    m.id = id;
    m.createdMs = sqlite3_column_int64(stmt, 1);
    m.pinned = sqlite3_column_int(stmt, 2) != 0;
    m.kind = colText(3);
    m.mime = colText(4);
    parseJsonStringArray(colText(5), &m.filePaths);
    m.imageW = sqlite3_column_int64(stmt, 6);
    m.imageH = sqlite3_column_int64(stmt, 7);
    if (sqlite3_column_type(stmt, 8) != SQLITE_NULL)
        m.fileSize = sqlite3_column_int64(stmt, 8);
    m.imageSha = colText(9);
    const std::string gitJson = colText(10);
    const std::string fileMetaJson = colText(11);
    std::optional<int64_t> totalSize;
    if (sqlite3_column_type(stmt, 12) != SQLITE_NULL)
        totalSize = sqlite3_column_int64(stmt, 12);
    const int64_t foldersCount = sqlite3_column_int64(stmt, 13);
    const bool allFolders = sqlite3_column_int(stmt, 14) != 0;
    m.hasImagePayload = sqlite3_column_int(stmt, 15) != 0;
    std::optional<int64_t> folderCount;
    if (sqlite3_column_type(stmt, 16) != SQLITE_NULL)
        folderCount = sqlite3_column_int64(stmt, 16);
    const bool missing = sqlite3_column_int(stmt, 17) != 0;

    std::string head;
    JsonWriter w;
    w.num("id", static_cast<int64_t>(m.id));
    w.num("ts", m.createdMs);
    w.str("type", m.kind);
    w.str("mime", m.mime);
    w.boolean("pinned", m.pinned);
    w.key("filePaths");
    w.rawValue(jsonStringArray(m.filePaths));
    std::string imageFile;
    std::string imageDataFile;
    if (m.hasImagePayload) {
        imageFile = previewFileFor(m);
        imageDataFile = imageFile;
    } else if (m.kind == "image" && !m.filePaths.empty()) {
        imageFile = m.filePaths[0];
    }
    w.str("imageFile", imageFile);
    w.str("imageDataFile", imageDataFile);
    w.str("imageSha", m.imageSha);
    if (gitJson.empty())
        w.nullVal("git");
    else {
        w.key("git");
        w.rawValue(gitJson);
    }
    if (m.fileSize.has_value())
        w.num("fileSize", *m.fileSize);
    if (fileMetaJson.empty())
        w.nullVal("fileMeta");
    else {
        w.key("fileMeta");
        w.rawValue(fileMetaJson);
    }
    if (totalSize.has_value())
        w.num("totalSize", *totalSize);
    if (folderCount.has_value())
        w.num("folderCount", *folderCount);
    w.num("foldersCount", foldersCount);
    w.boolean("allFolders", allFolders);
    w.num("imageW", m.imageW);
    w.num("imageH", m.imageH);
    w.boolean("missing", missing);
    w.str("missingText", missing ? missingTextFor(m.filePaths.size()) : std::string());
    // preview/raw come from a second statement so the cursor above can
    // stay open without holding this row's pages.
    sqlite3_finalize(stmt);
    std::string preview;
    std::string raw;
    {
        sqlite3_stmt *second = nullptr;
        if (sqlite3_prepare_v2(db_, "SELECT preview, raw FROM entries WHERE id=?1", -1, &second, nullptr) == SQLITE_OK) {
            sqlite3_bind_int64(second, 1, static_cast<sqlite3_int64>(id));
            if (sqlite3_step(second) == SQLITE_ROW) {
                auto textOf = [&](int col) -> std::string {
                    const unsigned char *t = sqlite3_column_text(second, col);
                    return t != nullptr ? std::string(reinterpret_cast<const char *>(t),
                                                      static_cast<std::size_t>(sqlite3_column_bytes(second, col)))
                                        : std::string();
                };
                preview = textOf(0);
                raw = textOf(1);
            }
            sqlite3_finalize(second);
        }
    }
    w.str("preview", preview);
    w.str("raw", raw);
    // Offers: secondary payloads, streamed one row at a time.
    std::string offersHead;
    {
        sqlite3_stmt *ost = nullptr;
        bool anyOffer = false;
        std::string offersBody;
        if (sqlite3_prepare_v2(db_, "SELECT mime, data FROM payloads WHERE entry_id=?1 ORDER BY mime", -1, &ost, nullptr) == SQLITE_OK) {
            sqlite3_bind_int64(ost, 1, static_cast<sqlite3_int64>(id));
            while (sqlite3_step(ost) == SQLITE_ROW) {
                const unsigned char *mimeT = sqlite3_column_text(ost, 0);
                if (mimeT == nullptr)
                    continue;
                const std::string mime(reinterpret_cast<const char *>(mimeT));
                if (m.hasImagePayload && mime == m.mime)
                    continue;
                if (anyOffer)
                    offersBody.push_back(',');
                anyOffer = true;
                offersBody += "{\"mime\":";
                jsonEscapeInto(offersBody, mime.data(), mime.size());
                offersBody += ",\"data\":";
                const void *blob = sqlite3_column_blob(ost, 1);
                const int blobLen = sqlite3_column_bytes(ost, 1);
                jsonEscapeInto(offersBody, blob != nullptr ? static_cast<const char *>(blob) : "",
                               blob != nullptr ? static_cast<std::size_t>(blobLen) : 0);
                offersBody.push_back('}');
            }
            sqlite3_finalize(ost);
        }
        (void)offersHead;
        head = "{" + w.out;
        if (anyOffer) {
            head += ",\"offers\":[" + offersBody + "]";
        }
        head.push_back('}');
    }
    *ok = std::fwrite(head.data(), 1, head.size(), out) == head.size();
}

namespace {

struct PubItem {
    uint32_t id = 0;
    int64_t createdMs = 0;
    bool pinned = false;
    bool secret = false;
};

} // namespace

namespace {

std::string missingTextFor(std::size_t paths)
{
    return paths <= 1 ? std::string("File not found") : std::to_string(paths) + " files not found";
}

// Reads at most `cap` bytes of a text/blob column through the
// incremental blob API: a 30 MiB capture costs one page read here, not
// a full materialization.
std::string readColumnHead(sqlite3 *db, const char *column, uint32_t id, std::size_t cap)
{
    std::string out;
    sqlite3_blob *blob = nullptr;
    if (sqlite3_blob_open(db, "main", "entries", column, static_cast<sqlite3_int64>(id), 0, &blob) != SQLITE_OK) {
        if (blob != nullptr)
            sqlite3_blob_close(blob);
        return out;
    }
    const int total = sqlite3_blob_bytes(blob);
    const std::size_t want = std::min<std::size_t>(static_cast<std::size_t>(total), cap + 4);
    out.resize(want);
    if (want > 0 && sqlite3_blob_read(blob, out.data(), static_cast<int>(want), 0) != SQLITE_OK)
        out.clear();
    sqlite3_blob_close(blob);
    out.resize(utf8Floor(out.data(), out.size(), cap));
    return out;
}

void secretStreamRow(JsonWriter &w, uint32_t id, int64_t createdMs, bool pinned, const std::string &mime)
{
    w.num("id", static_cast<int64_t>(id));
    w.num("ts", createdMs);
    w.str("type", "secret");
    w.str("mime", mime.empty() ? std::string("text/plain") : mime);
    if (pinned)
        w.boolean("pinned", true);
}

} // namespace

void Store::streamRows(std::vector<StreamRow> *out) const
{
    out->clear();
    static const char *kStream =
        "SELECT e.id,e.created_ms,e.pinned,e.kind,e.mime,e.file_paths_json,e.image_w,e.image_h,"
        "e.file_size,e.image_sha,e.git_json,e.file_meta_json,e.total_size,e.folders_count,"
        "e.all_folders,e.folder_count,e.missing,"
        " EXISTS(SELECT 1 FROM payloads p WHERE p.entry_id=e.id AND p.mime=e.mime AND e.kind='image')"
        " FROM entries e ORDER BY e.pinned DESC, e.created_ms DESC, e.id DESC";
    struct Keyed {
        bool pinned;
        int64_t created;
        uint32_t id;
        std::string json;
    };
    std::vector<Keyed> rows;
    if (sqlite3_stmt *stmt = cached(kStream)) {
        StmtLease lease(stmt);
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            auto colText = [&](int col) -> std::string {
                const unsigned char *t = sqlite3_column_text(stmt, col);
                return t != nullptr ? std::string(reinterpret_cast<const char *>(t),
                                                  static_cast<std::size_t>(sqlite3_column_bytes(stmt, col)))
                                    : std::string();
            };
            auto optInt = [&](int col) -> std::optional<int64_t> {
                if (sqlite3_column_type(stmt, col) == SQLITE_NULL)
                    return std::nullopt;
                return sqlite3_column_int64(stmt, col);
            };
            Meta m;
            m.id = static_cast<uint32_t>(sqlite3_column_int64(stmt, 0));
            m.createdMs = sqlite3_column_int64(stmt, 1);
            m.pinned = sqlite3_column_int(stmt, 2) != 0;
            m.kind = colText(3);
            m.mime = colText(4);
            parseJsonStringArray(colText(5), &m.filePaths);
            m.imageW = sqlite3_column_int64(stmt, 6);
            m.imageH = sqlite3_column_int64(stmt, 7);
            m.fileSize = optInt(8);
            m.imageSha = colText(9);
            const std::string gitJson = colText(10);
            const std::string fileMetaJson = colText(11);
            const std::optional<int64_t> totalSize = optInt(12);
            const int64_t foldersCount = sqlite3_column_int64(stmt, 13);
            const bool allFolders = sqlite3_column_int(stmt, 14) != 0;
            const std::optional<int64_t> folderCount = optInt(15);
            const bool missing = sqlite3_column_int(stmt, 16) != 0;
            m.hasImagePayload = sqlite3_column_int(stmt, 17) != 0;

            JsonWriter w;
            w.num("id", static_cast<int64_t>(m.id));
            w.num("ts", m.createdMs);
            w.str("type", m.kind);
            w.str("mime", m.mime);
            if (m.pinned)
                w.boolean("pinned", true);
            if (!m.filePaths.empty()) {
                w.key("filePaths");
                w.rawValue(jsonStringArray(m.filePaths));
            }
            // A stored image has its own preview file. A copied image file is
            // shown from where it is.
            if (m.hasImagePayload) {
                const std::string file = previewFileFor(m);
                w.str("imageFile", file);
                w.str("imageDataFile", file);
            } else if (m.kind == "image" && !m.filePaths.empty()) {
                w.str("imageFile", m.filePaths[0]);
            }
            if (!m.imageSha.empty())
                w.str("imageSha", m.imageSha);
            if (!gitJson.empty()) {
                w.key("git");
                w.rawValue(gitJson);
            }
            if (m.fileSize.has_value())
                w.num("fileSize", *m.fileSize);
            if (!fileMetaJson.empty()) {
                w.key("fileMeta");
                w.rawValue(fileMetaJson);
            }
            if (totalSize.has_value())
                w.num("totalSize", *totalSize);
            if (folderCount.has_value())
                w.num("folderCount", *folderCount);
            if (foldersCount != 0)
                w.num("foldersCount", foldersCount);
            if (allFolders)
                w.boolean("allFolders", true);
            if (m.imageW > 0 && m.imageH > 0) {
                w.num("imageW", m.imageW);
                w.num("imageH", m.imageH);
            }
            if (missing) {
                w.boolean("missing", true);
                w.str("missingText", missingTextFor(m.filePaths.size()));
            }
            // Previews can be large, so only the head is read, and only here.
            if (!m.hasImagePayload) {
                const std::string preview = readColumnHead(db_, "preview", m.id, kStreamPreviewBytes);
                if (!preview.empty())
                    w.str("preview", preview);
            }
            rows.push_back(Keyed{m.pinned, m.createdMs, m.id, w.object()});
        }
    }
    // Secrets live in memory only and never reach the database.
    for (const Secret &s : secrets_) {
        JsonWriter w;
        secretStreamRow(w, s.id, s.createdMs, s.pinned, s.mime);
        rows.push_back(Keyed{s.pinned, s.createdMs, s.id, w.object()});
    }
    std::stable_sort(rows.begin(), rows.end(), [](const Keyed &a, const Keyed &b) {
        if (a.pinned != b.pinned)
            return a.pinned > b.pinned;
        if (a.created != b.created)
            return a.created > b.created;
        return a.id > b.id;
    });
    out->reserve(rows.size());
    for (Keyed &k : rows)
        out->push_back(StreamRow{k.id, std::move(k.json)});
}

namespace {

ProbeTarget targetFromRow(sqlite3_stmt *stmt)
{
    ProbeTarget t;
    t.id = static_cast<uint32_t>(sqlite3_column_int64(stmt, 0));
    const unsigned char *kind = sqlite3_column_text(stmt, 1);
    t.kind = kind != nullptr ? reinterpret_cast<const char *>(kind) : "";
    const unsigned char *paths = sqlite3_column_text(stmt, 2);
    std::vector<std::string> all;
    if (paths != nullptr)
        parseJsonStringArray(reinterpret_cast<const char *>(paths), &all);
    for (std::string &p : all)
        if (!p.empty() && p[0] == '/')
            t.paths.push_back(std::move(p));
    const bool folderCountNull = sqlite3_column_type(stmt, 3) == SQLITE_NULL;
    const bool totalNull = sqlite3_column_type(stmt, 4) == SQLITE_NULL;
    const int64_t imageW = sqlite3_column_int64(stmt, 5);
    const bool hasPayload = sqlite3_column_int(stmt, 6) != 0;
    if (t.paths.size() == 1)
        t.walk = t.kind == "folder" && folderCountNull;
    else
        t.walk = t.paths.size() > 1 && totalNull;
    t.image = t.kind == "image" && !hasPayload && imageW == 0;
    t.git = t.kind == "folder" && t.paths.size() == 1;
    return t;
}

#define CB_TARGET_COLUMNS \
    "SELECT e.id,e.kind,e.file_paths_json,e.folder_count,e.total_size,e.image_w," \
    " EXISTS(SELECT 1 FROM payloads p WHERE p.entry_id=e.id AND p.mime=e.mime AND e.kind='image')" \
    " FROM entries e WHERE e.kind IN ('file','folder','archive','files','folders','image')"

} // namespace

std::vector<ProbeTarget> Store::probeTargets() const
{
    std::vector<ProbeTarget> out;
    static const char *kTargets = CB_TARGET_COLUMNS " ORDER BY e.pinned ASC, e.created_ms DESC";
    if (sqlite3_stmt *stmt = cached(kTargets)) {
        StmtLease lease(stmt);
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            ProbeTarget t = targetFromRow(stmt);
            if (!t.paths.empty())
                out.push_back(std::move(t));
        }
    }
    return out;
}

std::optional<ProbeTarget> Store::probeTarget(uint32_t id) const
{
    static const char *kTarget = CB_TARGET_COLUMNS " AND e.id=?1";
    sqlite3_stmt *stmt = cached(kTarget);
    if (stmt == nullptr)
        return std::nullopt;
    StmtLease lease(stmt);
    sqlite3_bind_int64(stmt, 1, static_cast<sqlite3_int64>(id));
    if (sqlite3_step(stmt) != SQLITE_ROW)
        return std::nullopt;
    ProbeTarget t = targetFromRow(stmt);
    if (t.paths.empty())
        return std::nullopt;
    return t;
}

bool Store::applyAnatomy(uint32_t id, const Anatomy &a)
{
    struct Cols {
        std::string kind;
        std::optional<int64_t> fileSize;
        std::optional<int64_t> totalSize;
        std::optional<int64_t> folderCount;
        int64_t foldersCount = 0;
        bool allFolders = false;
        std::string fileMeta;
        bool missing = false;
        int64_t imageW = 0;
        int64_t imageH = 0;
        bool operator==(const Cols &) const = default;
    };
    static const char *kRead =
        "SELECT kind,file_size,total_size,folder_count,folders_count,all_folders,file_meta_json,missing,"
        "image_w,image_h,file_paths_json FROM entries WHERE id=?1";
    Cols cur;
    std::size_t localPaths = 0;
    {
        sqlite3_stmt *stmt = cached(kRead);
        if (stmt == nullptr)
            return false;
        StmtLease lease(stmt);
        sqlite3_bind_int64(stmt, 1, static_cast<sqlite3_int64>(id));
        if (sqlite3_step(stmt) != SQLITE_ROW)
            return false;
        auto optInt = [&](int col) -> std::optional<int64_t> {
            if (sqlite3_column_type(stmt, col) == SQLITE_NULL)
                return std::nullopt;
            return sqlite3_column_int64(stmt, col);
        };
        const unsigned char *kind = sqlite3_column_text(stmt, 0);
        cur.kind = kind != nullptr ? reinterpret_cast<const char *>(kind) : "";
        cur.fileSize = optInt(1);
        cur.totalSize = optInt(2);
        cur.folderCount = optInt(3);
        cur.foldersCount = sqlite3_column_int64(stmt, 4);
        cur.allFolders = sqlite3_column_int(stmt, 5) != 0;
        const unsigned char *meta = sqlite3_column_text(stmt, 6);
        cur.fileMeta = meta != nullptr ? reinterpret_cast<const char *>(meta) : "";
        cur.missing = sqlite3_column_int(stmt, 7) != 0;
        cur.imageW = sqlite3_column_int64(stmt, 8);
        cur.imageH = sqlite3_column_int64(stmt, 9);
        std::vector<std::string> paths;
        const unsigned char *pj = sqlite3_column_text(stmt, 10);
        if (pj != nullptr)
            parseJsonStringArray(reinterpret_cast<const char *>(pj), &paths);
        for (const std::string &p : paths)
            if (!p.empty() && p[0] == '/')
                localPaths++;
    }
    // A verdict for a path set the row no longer has (it changed while
    // the probe ran) is stale.
    if (localPaths != a.paths || a.paths == 0)
        return false;

    // Same projection the shell's projectFileInfo applied: a single
    // folder is the real verdict and corrects a plain-file guess; a
    // multi-selection keeps its shape and gains the counts.
    Cols next = cur;
    const std::size_t n = a.paths;
    next.missing = a.missing == n;
    if (n == 1) {
        if (a.hasMeta) {
            JsonWriter mw;
            if (a.created > 0)
                mw.num("created", a.created);
            if (a.modified > 0)
                mw.num("modified", a.modified);
            next.fileMeta = mw.object();
        }
        if (a.folders == 1) {
            next.kind = "folder";
            if (a.walked) {
                next.folderCount = a.capped ? std::nullopt : std::optional<int64_t>(static_cast<int64_t>(a.innerFiles));
                next.fileSize = (!a.capped && a.bytes > 0) ? std::optional<int64_t>(static_cast<int64_t>(a.bytes)) : std::nullopt;
            }
        } else if (a.missing == 0) {
            next.fileSize = static_cast<int64_t>(a.bytes);
        }
    } else if (a.missing < n) {
        next.foldersCount = static_cast<int64_t>(a.folders);
        next.allFolders = a.folders == n;
        if (a.walked) {
            next.folderCount = a.capped ? std::nullopt : std::optional<int64_t>(static_cast<int64_t>(a.innerFiles));
            next.totalSize = a.capped ? std::nullopt : std::optional<int64_t>(static_cast<int64_t>(a.bytes));
        }
        if (next.kind != "image" && next.kind != "archive")
            next.kind = "files";
    }
    if (a.imageW > 0 && a.imageH > 0) {
        next.imageW = a.imageW;
        next.imageH = a.imageH;
    }
    if (next == cur)
        return false;

    if (!execSql(db_, "BEGIN IMMEDIATE"))
        return false;
    static const char *kWrite =
        "UPDATE entries SET kind=?1,file_size=?2,total_size=?3,folder_count=?4,folders_count=?5,"
        "all_folders=?6,file_meta_json=?7,missing=?8,image_w=?9,image_h=?10 WHERE id=?11";
    bool ok = false;
    if (sqlite3_stmt *stmt = cached(kWrite)) {
        StmtLease lease(stmt);
        auto bindOpt = [&](int idx, const std::optional<int64_t> &v) {
            if (v.has_value())
                sqlite3_bind_int64(stmt, idx, *v);
            else
                sqlite3_bind_null(stmt, idx);
        };
        sqlite3_bind_text(stmt, 1, next.kind.c_str(), -1, SQLITE_STATIC);
        bindOpt(2, next.fileSize);
        bindOpt(3, next.totalSize);
        bindOpt(4, next.folderCount);
        sqlite3_bind_int64(stmt, 5, next.foldersCount);
        sqlite3_bind_int(stmt, 6, next.allFolders ? 1 : 0);
        if (next.fileMeta.empty())
            sqlite3_bind_null(stmt, 7);
        else
            sqlite3_bind_text(stmt, 7, next.fileMeta.c_str(), -1, SQLITE_STATIC);
        sqlite3_bind_int(stmt, 8, next.missing ? 1 : 0);
        sqlite3_bind_int64(stmt, 9, next.imageW);
        sqlite3_bind_int64(stmt, 10, next.imageH);
        sqlite3_bind_int64(stmt, 11, static_cast<sqlite3_int64>(id));
        ok = sqlite3_step(stmt) == SQLITE_DONE;
    }
    if (ok) {
        revision_++;
        ok = writeMetaTxn();
    }
    execSql(db_, ok ? "COMMIT" : "ROLLBACK");
    return ok;
}

bool Store::applyGit(uint32_t id, const std::string &gitJson)
{
    static const char *kRead = "SELECT git_json FROM entries WHERE id=?1 AND kind='folder'";
    std::string cur;
    {
        sqlite3_stmt *stmt = cached(kRead);
        if (stmt == nullptr)
            return false;
        StmtLease lease(stmt);
        sqlite3_bind_int64(stmt, 1, static_cast<sqlite3_int64>(id));
        if (sqlite3_step(stmt) != SQLITE_ROW)
            return false;
        const unsigned char *t = sqlite3_column_text(stmt, 0);
        cur = t != nullptr ? reinterpret_cast<const char *>(t) : "";
    }
    if (cur == gitJson)
        return false;
    if (!execSql(db_, "BEGIN IMMEDIATE"))
        return false;
    static const char *kWrite = "UPDATE entries SET git_json=?1 WHERE id=?2";
    bool ok = false;
    if (sqlite3_stmt *stmt = cached(kWrite)) {
        StmtLease lease(stmt);
        if (gitJson.empty())
            sqlite3_bind_null(stmt, 1);
        else
            sqlite3_bind_text(stmt, 1, gitJson.c_str(), -1, SQLITE_STATIC);
        sqlite3_bind_int64(stmt, 2, static_cast<sqlite3_int64>(id));
        ok = sqlite3_step(stmt) == SQLITE_DONE;
    }
    if (ok) {
        revision_++;
        ok = writeMetaTxn();
    }
    execSql(db_, ok ? "COMMIT" : "ROLLBACK");
    return ok;
}

std::string Store::listJson(bool pinnedBucket) const
{
    // Reuse the publication writer shape by rendering rows the same
    // way into a string for one bucket.
    std::vector<PubItem> items;
    {
        sqlite3_stmt *stmt = nullptr;
        if (sqlite3_prepare_v2(db_, "SELECT id,created_ms,pinned FROM entries WHERE pinned=?1 ORDER BY created_ms DESC, id DESC", -1, &stmt, nullptr) != SQLITE_OK)
            return "[]";
        sqlite3_bind_int(stmt, 1, pinnedBucket ? 1 : 0);
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            PubItem item;
            item.id = static_cast<uint32_t>(sqlite3_column_int64(stmt, 0));
            item.createdMs = sqlite3_column_int64(stmt, 1);
            item.pinned = pinnedBucket;
            items.push_back(item);
        }
        sqlite3_finalize(stmt);
    }
    for (const Secret &s : secrets_) {
        if (s.pinned != pinnedBucket)
            continue;
        PubItem item;
        item.id = s.id;
        item.createdMs = s.createdMs;
        item.pinned = s.pinned;
        item.secret = true;
        items.push_back(item);
    }
    std::sort(items.begin(), items.end(), [](const PubItem &a, const PubItem &b) {
        if (a.createdMs != b.createdMs)
            return a.createdMs > b.createdMs;
        return a.id > b.id;
    });

    // Render into a temporary file-backed buffer via tmpfile so a
    // bucket holding large text rows stays off the heap.
    std::string out = "[";
    bool first = true;
    for (const PubItem &item : items) {
        if (!first)
            out.push_back(',');
        first = false;
        if (!item.secret) {
            FILE *tmp = std::tmpfile();
            if (tmp == nullptr) {
                out += "{}";
                continue;
            }
            bool ok = true;
            serializeDbRow(item.id, tmp, &ok);
            std::fflush(tmp);
            std::rewind(tmp);
            char buf[65536];
            std::size_t n;
            while ((n = std::fread(buf, 1, sizeof(buf), tmp)) > 0)
                out.append(buf, n);
            std::fclose(tmp);
            continue;
        }
        const Secret *secret = nullptr;
        for (const Secret &s : secrets_)
            if (s.id == item.id)
                secret = &s;
        std::string row = "{";
        JsonWriter w;
        w.num("id", static_cast<int64_t>(item.id));
        w.num("ts", item.createdMs);
        w.str("type", "secret");
        w.str("mime", secret != nullptr ? secret->mime : std::string("text/plain"));
        w.boolean("pinned", item.pinned);
        w.key("filePaths");
        w.rawValue("[]");
        w.str("imageFile", "");
        w.str("imageDataFile", "");
        w.str("imageSha", "");
        w.nullVal("git");
        w.nullVal("fileMeta");
        w.num("foldersCount", 0);
        w.boolean("allFolders", false);
        w.num("imageW", 0);
        w.num("imageH", 0);
        w.boolean("missing", false);
        w.str("missingText", "");
        w.str("preview", "");
        w.str("raw", "");
        row += w.out;
        row.push_back('}');
        out += row;
    }
    out.push_back(']');
    return out;
}

std::string Store::previewPathFor(uint32_t id) const
{
    Meta m;
    if (!rowMeta(id, &m)) {
        for (const Secret &s : secrets_)
            if (s.id == id)
                return "";
        return "";
    }
    if (m.hasImagePayload) {
        const std::string path = previewFileFor(m);
        if (!pathExists(path)) {
            uint64_t bytes = 0;
            if (copyPayloadToFile(id, m.mime, path, &bytes))
                ::chmod(path.c_str(), 0600);
            else
                return "";
        }
        return path;
    }
    if (m.kind == "image" && !m.filePaths.empty() && pathExists(m.filePaths[0]))
        return m.filePaths[0];
    return "";
}

bool Store::compact()
{
    auto pragmaInt = [&](const char *sql) -> int64_t {
        int64_t v = 0;
        if (sqlite3_stmt *stmt = cached(sql)) {
            StmtLease lease(stmt);
            if (sqlite3_step(stmt) == SQLITE_ROW)
                v = sqlite3_column_int64(stmt, 0);
        }
        return v;
    };
    static const char *kFree = "PRAGMA freelist_count";
    static const char *kPages = "PRAGMA page_count";
    static const char *kPageSize = "PRAGMA page_size";
    const int64_t freePages = pragmaInt(kFree);
    if (freePages == 0)
        return false;
    // Keep a little slack for the next capture to reuse; give back the
    // rest once it is worth a write (64 KiB, or a quarter of the file).
    const int64_t pageSize = pragmaInt(kPageSize);
    if (freePages * pageSize < 64 * 1024 && freePages * 4 < pragmaInt(kPages))
        return false;
    return execSql(db_, "PRAGMA incremental_vacuum");
}

void Store::materializePreviews() const
{
    std::set<std::string> expected;
    sqlite3_stmt *stmt = nullptr;
    if (sqlite3_prepare_v2(db_, (std::string(kMetaSelect) + " WHERE e.kind='image'").c_str(), -1, &stmt, nullptr) == SQLITE_OK) {
        while (sqlite3_step(stmt) == SQLITE_ROW) {
            Meta m;
            readMetaRow(stmt, &m);
            if (!m.hasImagePayload)
                continue;
            const std::string path = previewFileFor(m);
            expected.insert(path.substr(path.rfind('/') + 1));
            struct stat st {};
            const bool have = ::stat(path.c_str(), &st) == 0;
            if (!have || (m.fileSize.has_value() && static_cast<int64_t>(st.st_size) != *m.fileSize)) {
                uint64_t bytes = 0;
                if (copyPayloadToFile(m.id, m.mime, path, &bytes))
                    ::chmod(path.c_str(), 0600);
            }
        }
        sqlite3_finalize(stmt);
    }
    // Sweep preview files no live payload-image row owns.
    const std::string dir = previewsDir();
    if (DIR *d = ::opendir(dir.c_str())) {
        struct dirent *ent;
        while ((ent = ::readdir(d)) != nullptr) {
            const std::string name = ent->d_name;
            if (name == "." || name == "..")
                continue;
            if (!expected.count(name))
                ::unlink((dir + "/" + name).c_str());
        }
        ::closedir(d);
    }
}

} // namespace cb
