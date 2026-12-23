// Probe engine implementation. See probe.h: blocking calls, worker
// thread only.

#include "probe.h"

#include "json.h"

#include <dirent.h>
#include <fcntl.h>
#include <signal.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <time.h>
#include <unistd.h>

#include <algorithm>
#include <cerrno>
#include <cstring>

namespace cb::probe {
namespace {

int64_t monoMs()
{
    struct timespec ts {};
    ::clock_gettime(CLOCK_MONOTONIC, &ts);
    return static_cast<int64_t>(ts.tv_sec) * 1000 + ts.tv_nsec / 1000000;
}

uint32_t be16(const unsigned char *p) { return (static_cast<uint32_t>(p[0]) << 8) | p[1]; }
uint32_t le16(const unsigned char *p) { return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8); }
uint32_t be32(const unsigned char *p)
{
    return (static_cast<uint32_t>(p[0]) << 24) | (static_cast<uint32_t>(p[1]) << 16)
        | (static_cast<uint32_t>(p[2]) << 8) | static_cast<uint32_t>(p[3]);
}
uint32_t le32(const unsigned char *p)
{
    return static_cast<uint32_t>(p[0]) | (static_cast<uint32_t>(p[1]) << 8)
        | (static_cast<uint32_t>(p[2]) << 16) | (static_cast<uint32_t>(p[3]) << 24);
}
uint64_t be64(const unsigned char *p) { return (static_cast<uint64_t>(be32(p)) << 32) | be32(p + 4); }

std::string lowerAscii(std::string s)
{
    for (char &c : s)
        if (c >= 'A' && c <= 'Z')
            c = static_cast<char>(c - 'A' + 'a');
    return s;
}

std::string_view trimView(std::string_view s)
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

std::string leafExtLower(const std::string &path)
{
    const std::size_t slash = path.rfind('/');
    const std::size_t leaf = slash == std::string::npos ? 0 : slash + 1;
    const std::size_t dot = path.rfind('.');
    if (dot == std::string::npos || dot < leaf || dot + 1 >= path.size())
        return "";
    return lowerAscii(path.substr(dot + 1));
}

// Reads a small file whole (configs, gitdir pointers); empty on error.
std::string slurpSmall(const std::string &path, std::size_t cap)
{
    std::string out;
    const int fd = ::open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY);
    if (fd < 0)
        return out;
    struct stat st {};
    if (::fstat(fd, &st) == 0 && S_ISREG(st.st_mode)) {
        char buf[16384];
        ssize_t n;
        while (out.size() < cap && (n = ::read(fd, buf, std::min(sizeof(buf), cap - out.size()))) > 0)
            out.append(buf, static_cast<std::size_t>(n));
    }
    ::close(fd);
    return out;
}

// ISO-BMFF box walk: the largest `ispe` under meta/iprp/ipco.
void scanIsoBoxes(const Source &src, uint64_t off, uint64_t end, int depth, int64_t *w, int64_t *h)
{
    int guard = 0;
    while (off + 8 <= end && guard++ < 512) {
        unsigned char hd[16];
        if (src.read(off, hd, 16) < 8)
            return;
        uint64_t size = be32(hd);
        uint64_t header = 8;
        if (size == 1) {
            if (src.read(off, hd, 16) < 16)
                return;
            size = be64(hd + 8);
            header = 16;
        } else if (size == 0) {
            size = end - off;
        }
        if (size < header || off + size > end)
            return;
        const std::string_view type(reinterpret_cast<const char *>(hd + 4), 4);
        const uint64_t body = off + header;
        if (type == "meta" && depth < 4) {
            scanIsoBoxes(src, body + 4, off + size, depth + 1, w, h); // full box
        } else if ((type == "iprp" || type == "ipco") && depth < 4) {
            scanIsoBoxes(src, body, off + size, depth + 1, w, h);
        } else if (type == "ispe" && size >= header + 12) {
            unsigned char v[12];
            if (src.read(body, v, 12) == 12) {
                const int64_t iw = be32(v + 4);
                const int64_t ih = be32(v + 8);
                if (iw * ih > *w * *h) {
                    *w = iw;
                    *h = ih;
                }
            }
        }
        off += size;
    }
}

bool sniffJpeg(const Source &src, int64_t *w, int64_t *h)
{
    uint64_t off = 2;
    const uint64_t end = src.size();
    for (int guard = 0; guard < 4096 && off + 4 <= end; guard++) {
        unsigned char b[9];
        if (src.read(off, b, 9) < 4)
            return false;
        if (b[0] != 0xFF)
            return false;
        const unsigned marker = b[1];
        if (marker == 0xFF) { // fill byte
            off++;
            continue;
        }
        if (marker == 0x01 || (marker >= 0xD0 && marker <= 0xD8)) {
            off += 2;
            continue;
        }
        if (marker == 0xD9 || marker == 0xDA) // EOI, or scan data before any frame header
            return false;
        if (marker >= 0xC0 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC) {
            if (src.read(off, b, 9) < 9)
                return false;
            *h = be16(b + 5);
            *w = be16(b + 7);
            return *w > 0 && *h > 0;
        }
        const uint32_t segLen = be16(b + 2);
        if (segLen < 2)
            return false;
        off += 2 + segLen;
    }
    return false;
}

bool sniffTiff(const Source &src, const unsigned char *hd, int64_t *w, int64_t *h)
{
    const bool le = hd[0] == 'I';
    auto u16 = [&](const unsigned char *p) { return le ? le16(p) : be16(p); };
    auto u32 = [&](const unsigned char *p) { return le ? le32(p) : be32(p); };
    const uint64_t ifd = u32(hd + 4);
    unsigned char cnt[2];
    if (src.read(ifd, cnt, 2) != 2)
        return false;
    const uint32_t count = std::min<uint32_t>(u16(cnt), 512);
    for (uint32_t i = 0; i < count; i++) {
        unsigned char e[12];
        if (src.read(ifd + 2 + 12ull * i, e, 12) != 12)
            break;
        const uint32_t tag = u16(e);
        const uint32_t type = u16(e + 2);
        const uint32_t value = type == 3 ? u16(e + 8) : u32(e + 8);
        if (tag == 256)
            *w = value;
        else if (tag == 257)
            *h = value;
    }
    return *w > 0 && *h > 0;
}

} // namespace

// ---------------------------------------------------------------------------
// Sources and image sniffing

std::size_t MemSource::read(uint64_t off, void *buf, std::size_t n) const
{
    if (off >= len_)
        return 0;
    const std::size_t take = std::min<std::size_t>(n, len_ - static_cast<std::size_t>(off));
    std::memcpy(buf, data_ + off, take);
    return take;
}

FdSource::FdSource(int fd) : fd_(fd)
{
    struct stat st {};
    if (::fstat(fd, &st) == 0)
        size_ = static_cast<uint64_t>(st.st_size);
}

std::size_t FdSource::read(uint64_t off, void *buf, std::size_t n) const
{
    std::size_t done = 0;
    while (done < n) {
        const ssize_t r = ::pread(fd_, static_cast<char *>(buf) + done, n - done, static_cast<off_t>(off + done));
        if (r < 0 && errno == EINTR)
            continue;
        if (r <= 0)
            break;
        done += static_cast<std::size_t>(r);
    }
    return done;
}

bool sniffImage(const Source &src, int64_t *w, int64_t *h)
{
    *w = 0;
    *h = 0;
    unsigned char hd[32] = {0};
    const std::size_t n = src.read(0, hd, sizeof(hd));
    bool ok = false;
    if (n >= 24 && std::memcmp(hd, "\x89PNG\r\n\x1a\n", 8) == 0) {
        *w = be32(hd + 16);
        *h = be32(hd + 20);
        ok = true;
    } else if (n >= 10 && (std::memcmp(hd, "GIF87a", 6) == 0 || std::memcmp(hd, "GIF89a", 6) == 0)) {
        *w = le16(hd + 6);
        *h = le16(hd + 8);
        ok = true;
    } else if (n >= 26 && hd[0] == 'B' && hd[1] == 'M') {
        if (le32(hd + 14) == 12) {
            *w = le16(hd + 18);
            *h = le16(hd + 20);
        } else {
            *w = static_cast<int32_t>(le32(hd + 18));
            const int32_t sh = static_cast<int32_t>(le32(hd + 22));
            *h = sh < 0 ? -static_cast<int64_t>(sh) : sh;
        }
        ok = true;
    } else if (n >= 30 && std::memcmp(hd, "RIFF", 4) == 0 && std::memcmp(hd + 8, "WEBP", 4) == 0) {
        if (std::memcmp(hd + 12, "VP8X", 4) == 0) {
            *w = static_cast<int64_t>(le32(hd + 24) & 0xFFFFFF) + 1;
            *h = static_cast<int64_t>(le32(hd + 27) & 0xFFFFFF) + 1;
        } else if (std::memcmp(hd + 12, "VP8 ", 4) == 0) {
            *w = static_cast<int64_t>(le16(hd + 26) & 0x3FFF);
            *h = static_cast<int64_t>(le16(hd + 28) & 0x3FFF);
        } else if (std::memcmp(hd + 12, "VP8L", 4) == 0) {
            const uint32_t v = le32(hd + 21);
            *w = static_cast<int64_t>(v & 0x3FFF) + 1;
            *h = static_cast<int64_t>((v >> 14) & 0x3FFF) + 1;
        }
        ok = true;
    } else if (n >= 4 && hd[0] == 0xFF && hd[1] == 0xD8) {
        ok = sniffJpeg(src, w, h);
    } else if (n >= 8 && (std::memcmp(hd, "II*\0", 4) == 0 || std::memcmp(hd, "MM\0*", 4) == 0)) {
        ok = sniffTiff(src, hd, w, h);
    } else if (n >= 12 && std::memcmp(hd + 4, "ftyp", 4) == 0) {
        scanIsoBoxes(src, 0, src.size(), 0, w, h);
        ok = true;
    }
    if (!ok || *w <= 0 || *h <= 0) {
        *w = 0;
        *h = 0;
        return false;
    }
    return true;
}

bool sniffImageFile(const std::string &path, int64_t *w, int64_t *h)
{
    *w = 0;
    *h = 0;
    const int fd = ::open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY);
    if (fd < 0)
        return false;
    struct stat st {};
    bool ok = false;
    if (::fstat(fd, &st) == 0 && S_ISREG(st.st_mode)) {
        FdSource src(fd);
        ok = sniffImage(src, w, h);
    }
    ::close(fd);
    return ok;
}

// ---------------------------------------------------------------------------
// Path facts and the folder walk

PathStat statPath(const std::string &path)
{
    PathStat out;
    struct statx stx {};
    const unsigned mask = STATX_TYPE | STATX_SIZE | STATX_MTIME | STATX_BTIME | STATX_INO;
    if (path.empty() || ::statx(AT_FDCWD, path.c_str(), AT_STATX_SYNC_AS_STAT, mask, &stx) != 0)
        return out;
    out.exists = true;
    out.dir = S_ISDIR(stx.stx_mode);
    out.reg = S_ISREG(stx.stx_mode);
    out.size = static_cast<int64_t>(stx.stx_size);
    out.mtime = stx.stx_mtime.tv_sec;
    out.mtimeNs = static_cast<int64_t>(stx.stx_mtime.tv_sec) * 1000000000 + stx.stx_mtime.tv_nsec;
    out.btime = (stx.stx_mask & STATX_BTIME) != 0 ? stx.stx_btime.tv_sec : 0;
    out.ino = stx.stx_ino;
    out.dev = (static_cast<uint64_t>(stx.stx_dev_major) << 32) | stx.stx_dev_minor;
    return out;
}

TreeWalk::~TreeWalk() { abort(); }

void TreeWalk::abort()
{
    while (!stack_.empty())
        popFrame();
    done_ = true;
}

void TreeWalk::popFrame()
{
    if (stack_.back().fd >= 0)
        ::close(stack_.back().fd);
    stack_.pop_back();
}

bool TreeWalk::begin(const std::string &root)
{
    abort();
    files_ = 0;
    bytes_ = 0;
    activeMs_ = 0;
    capped_ = false;
    bufPos_ = 0;
    bufLen_ = 0;
    const int fd = ::open(root.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0)
        return false;
    struct stat st {};
    if (::fstat(fd, &st) != 0) {
        ::close(fd);
        return false;
    }
    rootDev_ = st.st_dev;
    if (buf_.empty())
        buf_.resize(32768);
    stack_.push_back(Frame{fd, false, {}});
    done_ = false;
    return true;
}

bool TreeWalk::fill(Frame &top)
{
    const long n = ::syscall(SYS_getdents64, top.fd, buf_.data(), buf_.size());
    if (n <= 0) {
        top.listed = true;
        bufPos_ = 0;
        bufLen_ = 0;
        return false;
    }
    bufPos_ = 0;
    bufLen_ = static_cast<std::size_t>(n);
    return true;
}

bool TreeWalk::step(unsigned budget)
{
    if (done_)
        return true;
    struct Dirent64 {
        uint64_t d_ino;
        int64_t d_off;
        unsigned short d_reclen;
        unsigned char d_type;
        char d_name[1]; // NUL-terminated, extends to d_reclen
    };
    const int64_t t0 = monoMs();
    while (budget > 0 && !stack_.empty() && !capped_) {
        Frame &top = stack_.back();
        if (!top.listed) {
            if (bufPos_ >= bufLen_ && !fill(top))
                continue;
            while (bufPos_ < bufLen_ && budget > 0) {
                const auto *d = reinterpret_cast<const Dirent64 *>(buf_.data() + bufPos_);
                bufPos_ += d->d_reclen;
                budget--;
                const char *name = d->d_name;
                if (name[0] == '.' && (name[1] == '\0' || (name[1] == '.' && name[2] == '\0')))
                    continue;
                unsigned char type = d->d_type;
                if (type == DT_UNKNOWN) {
                    struct stat st {};
                    if (::fstatat(top.fd, name, &st, AT_SYMLINK_NOFOLLOW) != 0)
                        continue;
                    type = S_ISREG(st.st_mode) ? DT_REG : S_ISDIR(st.st_mode) ? DT_DIR : DT_LNK;
                }
                if (type == DT_REG) {
                    struct statx stx {};
                    if (::statx(top.fd, name, AT_SYMLINK_NOFOLLOW | AT_STATX_DONT_SYNC, STATX_SIZE, &stx) == 0) {
                        files_++;
                        bytes_ += stx.stx_size;
                        if (files_ > kMaxFiles) {
                            capped_ = true;
                            break;
                        }
                    }
                } else if (type == DT_DIR && static_cast<int>(stack_.size()) < kMaxDepth) {
                    top.pending.emplace_back(name);
                }
            }
            continue;
        }
        if (!top.pending.empty()) {
            const std::string name = std::move(top.pending.back());
            top.pending.pop_back();
            budget--;
            const int fd = ::openat(top.fd, name.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK);
            if (fd < 0)
                continue;
            struct stat st {};
            if (::fstat(fd, &st) != 0 || st.st_dev != rootDev_) {
                ::close(fd);
                continue;
            }
            stack_.push_back(Frame{fd, false, {}}); // invalidates `top`
            continue;
        }
        popFrame();
    }
    activeMs_ += monoMs() - t0;
    if (activeMs_ > kMaxActiveMs)
        capped_ = true;
    if (capped_ || stack_.empty()) {
        abort();
        return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Text head

namespace {

const uint16_t kCp1252High[32] = {
    0x20AC, 0xFFFD, 0x201A, 0x0192, 0x201E, 0x2026, 0x2020, 0x2021, 0x02C6, 0x2030, 0x0160,
    0x2039, 0x0152, 0xFFFD, 0x017D, 0xFFFD, 0xFFFD, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022,
    0x2013, 0x2014, 0x02DC, 0x2122, 0x0161, 0x203A, 0x0153, 0xFFFD, 0x017E, 0x0178,
};

void putUtf8(std::string &out, uint32_t cp)
{
    if (cp < 0x80) {
        out.push_back(static_cast<char>(cp));
    } else if (cp < 0x800) {
        out.push_back(static_cast<char>(0xC0 | (cp >> 6)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp < 0x10000) {
        out.push_back(static_cast<char>(0xE0 | (cp >> 12)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else {
        out.push_back(static_cast<char>(0xF0 | (cp >> 18)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    }
}

bool isBadControl(unsigned char c)
{
    if (c == 0x7f)
        return true;
    if (c >= 0x20)
        return false;
    return !(c == '\t' || c == '\n' || c == '\r' || c == '\f' || c == '\v' || c == '\b' || c == 0x1b);
}

bool hasBinarySignature(const unsigned char *d, std::size_t n)
{
    struct Sig {
        const char *bytes;
        std::size_t len;
    };
    static const Sig sigs[] = {
        {"\x7f" "ELF", 4}, {"PK\x03\x04", 4}, {"PK\x05\x06", 4}, {"PK\x07\x08", 4},
        {"\x1f\x8b", 2}, {"7z\xbc\xaf\x27\x1c", 6}, {"Rar!\x1a\x07", 6}, {"\x28\xb5\x2f\xfd", 4},
        {"%PDF-", 5}, {"\xfd" "7zXZ\0", 6}, {"SQLite format 3\0", 16},
        {"\xd0\xcf\x11\xe0\xa1\xb1\x1a\xe1", 8}, {"\0asm", 4}, {"\x89PNG", 4}, {"GIF8", 4},
        {"\xff\xd8\xff", 3}, {"OggS", 4}, {"fLaC", 4}, {"ID3", 3}, {"\x1a\x45\xdf\xa3", 4},
        {"MSCF", 4}, {"\xca\xfe\xba\xbe", 4}, {"\xcf\xfa\xed\xfe", 4}, {"\xce\xfa\xed\xfe", 4},
        {"!<arch>\n", 8}, {"\x04\x22\x4d\x18", 4},
    };
    for (const Sig &s : sigs)
        if (n >= s.len && std::memcmp(d, s.bytes, s.len) == 0)
            return true;
    if (n >= 4 && d[0] == 'B' && d[1] == 'Z' && d[2] == 'h' && d[3] >= '1' && d[3] <= '9')
        return true;
    if (n >= 12 && std::memcmp(d, "RIFF", 4) == 0)
        return true;
    return false;
}

// Length of the valid UTF-8 prefix; *ok false when an invalid sequence
// starts before the tail a truncation could have cut.
std::size_t utf8ValidPrefix(const unsigned char *d, std::size_t n, bool *ok)
{
    std::size_t i = 0;
    *ok = true;
    while (i < n) {
        const unsigned char c = d[i];
        if (c < 0x80) {
            i++;
            continue;
        }
        std::size_t need = 0;
        uint32_t lo = 0x80;
        uint32_t hi = 0xBF;
        if (c >= 0xC2 && c <= 0xDF) {
            need = 2;
        } else if (c >= 0xE0 && c <= 0xEF) {
            need = 3;
            if (c == 0xE0)
                lo = 0xA0;
            if (c == 0xED)
                hi = 0x9F;
        } else if (c >= 0xF0 && c <= 0xF4) {
            need = 4;
            if (c == 0xF0)
                lo = 0x90;
            if (c == 0xF4)
                hi = 0x8F;
        } else {
            *ok = false;
            return i;
        }
        if (i + need > n)
            return i; // cut by the head cap
        if (d[i + 1] < lo || d[i + 1] > hi) {
            *ok = false;
            return i;
        }
        for (std::size_t k = 2; k < need; k++) {
            if ((d[i + k] & 0xC0) != 0x80) {
                *ok = false;
                return i;
            }
        }
        i += need;
    }
    return i;
}

} // namespace

TextHead classifyText(const unsigned char *d, std::size_t n, bool truncated, std::size_t cap)
{
    TextHead r;
    if (n == 0) {
        r.text = true;
        return r;
    }
    // UTF-16 with a byte-order mark: transcode, then judge the result.
    if (n >= 2 && ((d[0] == 0xFF && d[1] == 0xFE) || (d[0] == 0xFE && d[1] == 0xFF))) {
        const bool le = d[0] == 0xFF;
        std::string utf8;
        utf8.reserve(n);
        std::size_t bad = 0;
        std::size_t units = 0;
        for (std::size_t i = 2; i + 1 < n; i += 2) {
            uint32_t u = le ? le16(d + i) : be16(d + i);
            units++;
            if (u >= 0xD800 && u <= 0xDBFF) {
                if (i + 3 < n) {
                    const uint32_t lo = le ? le16(d + i + 2) : be16(d + i + 2);
                    if (lo >= 0xDC00 && lo <= 0xDFFF) {
                        u = 0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00);
                        i += 2;
                    } else {
                        u = 0xFFFD;
                    }
                } else {
                    break; // pair cut by the cap
                }
            } else if (u >= 0xDC00 && u <= 0xDFFF) {
                u = 0xFFFD;
            }
            if (u == 0 || (u < 0x80 && isBadControl(static_cast<unsigned char>(u))))
                bad++;
            putUtf8(utf8, u);
        }
        if (bad * 100 > units)
            return r;
        r.text = true;
        utf8.resize(utf8Floor(utf8.data(), utf8.size(), cap));
        r.body = std::move(utf8);
        return r;
    }
    if (hasBinarySignature(d, n))
        return r;
    if (std::memchr(d, 0, n) != nullptr)
        return r;
    std::size_t bad = 0;
    for (std::size_t i = 0; i < n; i++)
        if (isBadControl(d[i]))
            bad++;
    if (bad * 100 > n)
        return r;
    std::size_t start = 0;
    if (n >= 3 && d[0] == 0xEF && d[1] == 0xBB && d[2] == 0xBF)
        start = 3;
    bool ok = true;
    const std::size_t valid = start + utf8ValidPrefix(d + start, n - start, &ok);
    // An unfinished sequence is only acceptable where the head cap cut it.
    if (ok && (valid == n || truncated)) {
        r.text = true;
        const std::size_t keep = utf8Floor(reinterpret_cast<const char *>(d + start), valid - start, cap);
        r.body.assign(reinterpret_cast<const char *>(d + start), keep);
        return r;
    }
    // Legacy 8-bit text: Windows-1252 over ISO-8859-1.
    std::string utf8;
    utf8.reserve(n + n / 4);
    for (std::size_t i = 0; i < n; i++) {
        const unsigned char c = d[i];
        if (c < 0x80)
            utf8.push_back(static_cast<char>(c));
        else if (c < 0xA0)
            putUtf8(utf8, kCp1252High[c - 0x80]);
        else
            putUtf8(utf8, c);
    }
    r.text = true;
    utf8.resize(utf8Floor(utf8.data(), utf8.size(), cap));
    r.body = std::move(utf8);
    return r;
}

TextHead textHead(const std::string &path, std::size_t cap)
{
    TextHead r;
    const int fd = ::open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY);
    if (fd < 0)
        return r;
    struct stat st {};
    if (::fstat(fd, &st) != 0 || !S_ISREG(st.st_mode)) {
        ::close(fd);
        return r;
    }
    std::vector<unsigned char> buf(cap);
    std::size_t got = 0;
    while (got < cap) {
        const ssize_t n = ::read(fd, buf.data() + got, cap - got);
        if (n < 0 && errno == EINTR)
            continue;
        if (n <= 0)
            break;
        got += static_cast<std::size_t>(n);
    }
    ::close(fd);
    const bool truncated = static_cast<uint64_t>(st.st_size) > got;
    return classifyText(buf.data(), got, truncated, cap);
}

// ---------------------------------------------------------------------------
// Git

std::optional<GitRepo> discoverGit(const std::string &dirIn)
{
    std::string cur = dirIn;
    while (cur.size() > 1 && cur.back() == '/')
        cur.pop_back();
    if (cur.empty() || cur[0] != '/')
        return std::nullopt;
    struct stat st0 {};
    if (::stat(cur.c_str(), &st0) != 0 || !S_ISDIR(st0.st_mode))
        return std::nullopt;
    for (int guard = 0; guard < 256; guard++) {
        const std::string dotgit = (cur == "/" ? std::string() : cur) + "/.git";
        struct stat st {};
        std::string gitDir;
        if (::stat(dotgit.c_str(), &st) == 0) {
            if (S_ISDIR(st.st_mode)) {
                gitDir = dotgit;
            } else if (S_ISREG(st.st_mode)) {
                const std::string body = slurpSmall(dotgit, 4096);
                const std::string_view line = trimView(std::string_view(body).substr(0, body.find('\n')));
                if (line.substr(0, 7) == "gitdir:") {
                    std::string target(trimView(line.substr(7)));
                    if (!target.empty() && target[0] != '/')
                        target = cur + "/" + target;
                    gitDir = target;
                }
            }
            struct stat hs {};
            if (!gitDir.empty() && ::stat((gitDir + "/HEAD").c_str(), &hs) == 0) {
                GitRepo repo;
                repo.gitDir = gitDir;
                repo.commonDir = gitDir;
                const std::string common(trimView(slurpSmall(gitDir + "/commondir", 4096)));
                if (!common.empty())
                    repo.commonDir = common[0] == '/' ? common : gitDir + "/" + common;
                return repo;
            }
        }
        if (cur == "/")
            break;
        const std::size_t slash = cur.rfind('/');
        const std::string parent = slash == 0 ? "/" : cur.substr(0, slash);
        struct stat ps {};
        if (::stat(parent.c_str(), &ps) != 0 || ps.st_dev != st0.st_dev)
            break;
        cur = parent;
    }
    return std::nullopt;
}

uint64_t gitFingerprint(const GitRepo &repo)
{
    uint64_t h = 1469598103934665603ull;
    auto mix = [&](uint64_t v) {
        for (int i = 0; i < 8; i++) {
            h ^= (v >> (i * 8)) & 0xFF;
            h *= 1099511628211ull;
        }
    };
    const std::string files[] = {
        repo.gitDir + "/HEAD", repo.gitDir + "/index", repo.gitDir + "/logs/HEAD",
        repo.commonDir + "/packed-refs", repo.commonDir + "/FETCH_HEAD", repo.commonDir + "/config",
    };
    for (const std::string &f : files) {
        struct stat st {};
        if (::stat(f.c_str(), &st) == 0) {
            mix(st.st_ino);
            mix(static_cast<uint64_t>(st.st_size));
            mix(static_cast<uint64_t>(st.st_mtim.tv_sec));
            mix(static_cast<uint64_t>(st.st_mtim.tv_nsec));
        } else {
            mix(0xFFFFFFFFull);
        }
    }
    return h;
}

std::string gitOriginUrl(const GitRepo &repo)
{
    const std::string cfg = slurpSmall(repo.commonDir + "/config", 256 * 1024);
    bool inOrigin = false;
    std::string url;
    std::size_t pos = 0;
    while (pos < cfg.size()) {
        std::size_t nl = cfg.find('\n', pos);
        if (nl == std::string::npos)
            nl = cfg.size();
        const std::string_view line = trimView(std::string_view(cfg).substr(pos, nl - pos));
        pos = nl + 1;
        if (line.empty() || line[0] == '#' || line[0] == ';')
            continue;
        if (line[0] == '[') {
            const std::size_t close = line.find(']');
            const std::string_view head = close == std::string_view::npos ? line.substr(1) : line.substr(1, close - 1);
            const std::size_t q = head.find('"');
            if (q != std::string_view::npos) {
                const std::string section = lowerAscii(std::string(trimView(head.substr(0, q))));
                const std::size_t q2 = head.rfind('"');
                const std::string_view sub = q2 > q ? head.substr(q + 1, q2 - q - 1) : std::string_view();
                inOrigin = section == "remote" && sub == "origin";
            } else {
                inOrigin = lowerAscii(std::string(trimView(head))) == "remote.origin";
            }
            continue;
        }
        if (!inOrigin)
            continue;
        const std::size_t eq = line.find('=');
        if (eq == std::string_view::npos)
            continue;
        if (lowerAscii(std::string(trimView(line.substr(0, eq)))) != "url")
            continue;
        const std::string_view raw = trimView(line.substr(eq + 1));
        std::string value;
        bool quoted = false;
        std::size_t next = 0;
        while (next < raw.size()) {
            const char c = raw[next++];
            if (c == '"') {
                quoted = !quoted;
                continue;
            }
            if (!quoted && (c == '#' || c == ';'))
                break;
            if (c == '\\' && next < raw.size()) {
                const char e = raw[next++];
                value.push_back(e == 'n' ? '\n' : e == 't' ? '\t' : e);
                continue;
            }
            value.push_back(c);
        }
        url = std::string(trimView(value)); // `git config --get` reports the last value
    }
    return url;
}

std::string cleanGitRemote(const std::string &urlIn)
{
    std::string u(trimView(urlIn));
    if (u.size() >= 4 && u.compare(u.size() - 4, 4, ".git") == 0)
        u.resize(u.size() - 4);
    if (u.empty())
        return "";
    auto stripSlashes = [](std::string s) {
        while (!s.empty() && s.back() == '/')
            s.pop_back();
        return s;
    };
    const std::size_t scheme = u.find("://");
    if (scheme == std::string::npos) {
        // [user@]host:path
        std::size_t hostStart = 0;
        const std::size_t at = u.find('@');
        const std::size_t colon = u.find(':');
        const std::size_t slash = u.find('/');
        if (at != std::string::npos && (slash == std::string::npos || at < slash) && (colon == std::string::npos || at < colon)) {
            if (at == 0)
                return u;
            hostStart = at + 1;
        }
        const std::size_t c = u.find(':', hostStart);
        if (c == std::string::npos || c == hostStart || c + 1 >= u.size())
            return u;
        const std::string host = u.substr(hostStart, c - hostStart);
        if (host.find_first_of("/@") != std::string::npos)
            return u;
        return stripSlashes(host + "/" + u.substr(c + 1));
    }
    // scheme://[user@]host/path
    if (scheme == 0)
        return u;
    const char f = u[0];
    if (!((f >= 'a' && f <= 'z') || (f >= 'A' && f <= 'Z')))
        return u;
    for (std::size_t i = 1; i < scheme; i++) {
        const char c = u[i];
        const bool okc = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '+' || c == '.' || c == '-';
        if (!okc)
            return u;
    }
    std::size_t hostStart = scheme + 3;
    const std::size_t slash = u.find('/', hostStart);
    if (slash == std::string::npos || slash + 1 >= u.size())
        return u;
    const std::size_t at = u.find('@', hostStart);
    if (at != std::string::npos && at < slash)
        hostStart = at + 1;
    if (slash == hostStart)
        return u;
    return stripSlashes(u.substr(hostStart, slash - hostStart) + "/" + u.substr(slash + 1));
}

std::string gitInfoJson(const GitInfo &g)
{
    JsonWriter w;
    w.str("branch", g.branch);
    w.str("upstream", g.upstream);
    w.num("ahead", g.ahead);
    w.num("behind", g.behind);
    w.boolean("gone", g.gone);
    w.boolean("detached", g.detached);
    w.num("staged", g.staged);
    w.num("unstaged", g.unstaged);
    w.str("chash", g.chash);
    w.str("csubject", g.csubject);
    w.str("cauthor", g.cauthor);
    w.str("cemail", g.cemail);
    w.str("ctime", g.ctime);
    w.str("remote", g.remote);
    return w.object();
}

// ---------------------------------------------------------------------------
// Media

bool isMediaPath(const std::string &path)
{
    static const char *exts[] = {"mp3", "flac", "ogg", "oga", "opus", "wav", "m4a", "aac", "wma",
                                 "mid", "midi", "it", "xm", "mp4", "mkv", "webm", "mov", "avi", "m4v"};
    const std::string e = leafExtLower(path);
    if (e.empty())
        return false;
    for (const char *x : exts)
        if (e == x)
            return true;
    return false;
}

std::string parseMediaInfoJson(std::string_view dump)
{
    struct Section {
        std::string name;
        std::vector<std::pair<std::string, std::string>> kv;
        std::string *find(const std::string &k)
        {
            for (auto &p : kv)
                if (p.first == k)
                    return &p.second;
            return nullptr;
        }
    };
    // The dump has section titles on their own line, then "key : value" lines.
    // Indented lines continue the last value, and a blank line ends a section.
    std::vector<Section> sections;
    int cur = -1;
    std::string lastKey;
    std::size_t pos = 0;
    while (pos <= dump.size()) {
        std::size_t nl = dump.find('\n', pos);
        if (nl == std::string_view::npos)
            nl = dump.size();
        std::string_view l = dump.substr(pos, nl - pos);
        pos = nl + 1;
        while (!l.empty() && (l.back() == ' ' || l.back() == '\t' || l.back() == '\r'))
            l.remove_suffix(1);
        if (l.empty()) {
            cur = -1;
            if (nl == dump.size())
                break;
            continue;
        }
        const std::size_t sep = l.find(" : ");
        if (sep != std::string_view::npos && sep > 0) {
            if (cur < 0)
                continue;
            lastKey = std::string(trimView(l.substr(0, sep)));
            const std::string value(trimView(l.substr(sep + 3)));
            Section &s = sections[static_cast<std::size_t>(cur)];
            if (std::string *have = s.find(lastKey))
                *have = value;
            else
                s.kv.emplace_back(lastKey, value);
            continue;
        }
        if (l[0] == ' ') {
            if (cur >= 0 && !lastKey.empty())
                if (std::string *have = sections[static_cast<std::size_t>(cur)].find(lastKey))
                    *have += " " + std::string(trimView(l));
            continue;
        }
        sections.push_back(Section{std::string(trimView(l)), {}});
        cur = static_cast<int>(sections.size()) - 1;
        lastKey.clear();
        if (nl == dump.size())
            break;
    }
    Section *g = nullptr;
    Section *a = nullptr;
    Section *v = nullptr;
    for (Section &s : sections) {
        if (g == nullptr && s.name == "General")
            g = &s;
        else if (a == nullptr && s.name == "Audio")
            a = &s;
        else if (v == nullptr && s.name == "Video")
            v = &s;
    }
    // Without a duration this is not a media file worth a card.
    if (g == nullptr || g->find("Duration") == nullptr)
        return "";
    auto collapsed = [&](const std::string &k) -> std::string {
        const std::string *s = g->find(k);
        if (s == nullptr)
            return "";
        std::string out;
        bool space = false;
        for (const char c : *s) {
            const bool ws = c == ' ' || c == '\t' || c == '\n' || c == '\r';
            if (ws) {
                space = !out.empty();
                continue;
            }
            if (space)
                out.push_back(' ');
            space = false;
            out.push_back(c);
        }
        return out;
    };
    auto first = [&](std::initializer_list<const char *> keys) -> std::string {
        for (const char *k : keys) {
            std::string s = collapsed(k);
            if (!s.empty())
                return s;
        }
        return "";
    };
    JsonWriter w;
    const std::string track = first({"Track name", "Title", "Movie", "Movie name"});
    if (!track.empty())
        w.str("track", track);
    const std::string artist = first({"Performer", "Artist"});
    if (!artist.empty())
        w.str("artist", artist);
    const std::string album = first({"Album"});
    if (!album.empty())
        w.str("album", album);
    if (const std::string *f = g->find("Format"))
        w.str("format", *f);
    w.str("duration", *g->find("Duration"));
    auto subset = [&](const char *name, Section *s, std::initializer_list<const char *> keys) {
        if (s == nullptr)
            return;
        JsonWriter sw;
        for (const char *k : keys)
            if (const std::string *val = s->find(k))
                sw.str(k, *val);
        w.key(name);
        w.rawValue(sw.object());
    };
    subset("audio", a, {"Format", "Channel(s)", "Sampling rate"});
    subset("video", v, {"Format", "Width", "Height", "Frame rate"});
    return w.object();
}

} // namespace cb::probe
