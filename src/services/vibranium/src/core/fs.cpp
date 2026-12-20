#include "core/fs.h"

#include "core/hooks.h"

#include <algorithm>
#include <cerrno>
#include <climits>
#include <cstdlib>
#include <dirent.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace vb::fs {
namespace {

bool writeAllFd(int fd, std::string_view bytes)
{
    const char *data = bytes.data();
    std::size_t left = bytes.size();
    while (left > 0) {
        const ssize_t n = ::write(fd, data, left);
        if (n < 0) {
            if (errno == EINTR)
                continue;
            return false;
        }
        if (n == 0)
            return false;
        data += n;
        left -= static_cast<std::size_t>(n);
    }
    return true;
}

std::string tmpName(const std::string &path)
{
    return path + ".tmp." + std::to_string(::getpid());
}

} // namespace

std::string readFile(const std::string &path, bool *existsOut)
{
    struct stat st {};
    const bool present = ::stat(path.c_str(), &st) == 0;
    if (existsOut != nullptr)
        *existsOut = present;
    std::string out;
    if (!present || S_ISDIR(st.st_mode))
        return out;
    const int fd = ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd < 0)
        return out;
    if (S_ISREG(st.st_mode) && st.st_size > 0)
        out.reserve(static_cast<std::size_t>(st.st_size));
    char buf[16384];
    for (;;) {
        const ssize_t n = ::read(fd, buf, sizeof(buf));
        if (n < 0) {
            if (errno == EINTR)
                continue;
            break;
        }
        if (n == 0)
            break;
        out.append(buf, static_cast<std::size_t>(n));
    }
    ::close(fd);
    return out;
}

bool exists(const std::string &path)
{
    struct stat st {};
    return ::stat(path.c_str(), &st) == 0;
}

bool isFile(const std::string &path)
{
    struct stat st {};
    return ::stat(path.c_str(), &st) == 0 && S_ISREG(st.st_mode);
}

bool isDir(const std::string &path)
{
    struct stat st {};
    return ::stat(path.c_str(), &st) == 0 && S_ISDIR(st.st_mode);
}

bool isSymlink(const std::string &path)
{
    struct stat st {};
    return ::lstat(path.c_str(), &st) == 0 && S_ISLNK(st.st_mode);
}

bool existsOrLink(const std::string &path)
{
    struct stat st {};
    return ::lstat(path.c_str(), &st) == 0;
}

long long fileSize(const std::string &path)
{
    struct stat st {};
    if (::stat(path.c_str(), &st) != 0)
        return -1;
    return static_cast<long long>(st.st_size);
}

std::string readLink(const std::string &path)
{
    char buf[PATH_MAX];
    const ssize_t n = ::readlink(path.c_str(), buf, sizeof(buf) - 1);
    if (n <= 0)
        return std::string();
    return std::string(buf, static_cast<std::size_t>(n));
}

std::string symlinkTarget(const std::string &path)
{
    const std::string raw = readLink(path);
    if (raw.empty())
        return std::string();
    if (raw.front() == '/')
        return cleanPath(raw);
    return cleanPath(parentDir(absolute(path)) + "/" + raw);
}

mode_t mode(const std::string &path)
{
    struct stat st {};
    if (::stat(path.c_str(), &st) != 0)
        return 0;
    return st.st_mode & 07777;
}

bool makePath(const std::string &path)
{
    if (path.empty())
        return false;
    if (isDir(path))
        return true;
    const std::string parent = parentDir(path);
    if (!parent.empty() && parent != path && !isDir(parent))
        makePath(parent);
    if (::mkdir(path.c_str(), 0755) == 0)
        return true;
    return isDir(path);
}

bool removeFile(const std::string &path)
{
    if (::unlink(path.c_str()) == 0)
        return true;
    return !existsOrLink(path);
}

bool removeTree(const std::string &path)
{
    struct stat st {};
    if (::lstat(path.c_str(), &st) != 0)
        return true;
    if (!S_ISDIR(st.st_mode))
        return ::unlink(path.c_str()) == 0;
    bool ok = true;
    if (DIR *dir = ::opendir(path.c_str()); dir != nullptr) {
        while (const dirent *entry = ::readdir(dir)) {
            const std::string name = entry->d_name;
            if (name == "." || name == "..")
                continue;
            ok = removeTree(path + "/" + name) && ok;
        }
        ::closedir(dir);
    }
    return ::rmdir(path.c_str()) == 0 && ok;
}

bool removeAny(const std::string &path)
{
    struct stat st {};
    if (::lstat(path.c_str(), &st) != 0)
        return true;
    if (S_ISDIR(st.st_mode))
        return removeTree(path);
    return ::unlink(path.c_str()) == 0;
}

bool setMode(const std::string &path, mode_t bits)
{
    return ::chmod(path.c_str(), bits) == 0;
}

void fsyncDir(const std::string &dir)
{
    const int fd = ::open(dir.c_str(), O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd >= 0) {
        ::fsync(fd);
        ::close(fd);
    }
}

void fsyncFile(const std::string &path)
{
    const int fd = ::open(path.c_str(), O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
        ::fsync(fd);
        ::close(fd);
    }
}

bool writeTmpSibling(const std::string &path, std::string_view bytes, std::string *tmpOut)
{
    if (!makePath(parentDir(absolute(path))))
        return false;
    const std::string tmp = tmpName(path);
    const int fd = ::open(tmp.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0)
        return false;
    const bool ok = writeAllFd(fd, bytes);
    if (ok)
        ::fsync(fd);
    ::close(fd);
    if (!ok) {
        ::unlink(tmp.c_str());
        return false;
    }
    *tmpOut = tmp;
    return true;
}

bool renameOver(const std::string &tmp, const std::string &path)
{
    hooks::renaming(path);
    if (::rename(tmp.c_str(), path.c_str()) != 0)
        return false;
    fsyncDir(parentDir(absolute(path)));
    return true;
}

bool writeAtomic(const std::string &path, std::string_view bytes)
{
    std::string tmp;
    if (!writeTmpSibling(path, bytes, &tmp))
        return false;
    if (!renameOver(tmp, path)) {
        ::unlink(tmp.c_str());
        return false;
    }
    return true;
}

bool copyFileAtomic(const std::string &src, const std::string &dest)
{
    if (!makePath(parentDir(absolute(dest))))
        return false;
    const int in = ::open(src.c_str(), O_RDONLY | O_CLOEXEC);
    if (in < 0)
        return false;
    const std::string tmp = tmpName(dest);
    const int out = ::open(tmp.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (out < 0) {
        ::close(in);
        return false;
    }
    bool ok = true;
    char buf[65536];
    for (;;) {
        const ssize_t n = ::read(in, buf, sizeof(buf));
        if (n < 0) {
            if (errno == EINTR)
                continue;
            ok = false;
            break;
        }
        if (n == 0)
            break;
        if (!writeAllFd(out, std::string_view(buf, static_cast<std::size_t>(n)))) {
            ok = false;
            break;
        }
    }
    if (ok)
        ::fsync(out);
    ::close(out);
    ::close(in);
    if (!ok || !renameOver(tmp, dest)) {
        ::unlink(tmp.c_str());
        return false;
    }
    return true;
}

std::vector<std::string> list(const std::string &dirPath, unsigned filter)
{
    std::vector<std::string> out;
    DIR *dir = ::opendir(dirPath.c_str());
    if (dir == nullptr)
        return out;
    while (const dirent *entry = ::readdir(dir)) {
        const std::string name = entry->d_name;
        if (name == "." || name == "..")
            continue;
        if (name[0] == '.' && (filter & Hidden) == 0)
            continue;
        const std::string full = dirPath + "/" + name;
        struct stat lst {};
        if (::lstat(full.c_str(), &lst) != 0)
            continue;
        if (S_ISLNK(lst.st_mode) && (filter & Links) != 0) {
            out.push_back(name);
            continue;
        }
        struct stat st {};
        if (::stat(full.c_str(), &st) != 0)
            continue;
        if ((S_ISDIR(st.st_mode) && (filter & Dirs) != 0) || (S_ISREG(st.st_mode) && (filter & Files) != 0))
            out.push_back(name);
    }
    ::closedir(dir);
    std::sort(out.begin(), out.end());
    return out;
}

std::string cleanPath(std::string_view path)
{
    if (path.empty())
        return std::string();
    const bool absolutePath = path.front() == '/';
    std::vector<std::string_view> parts;
    std::size_t start = 0;
    while (start <= path.size()) {
        std::size_t slash = path.find('/', start);
        if (slash == std::string_view::npos)
            slash = path.size();
        const std::string_view part = path.substr(start, slash - start);
        if (part.empty() || part == ".") {
            // skip
        } else if (part == "..") {
            if (!parts.empty() && parts.back() != "..")
                parts.pop_back();
            else if (!absolutePath)
                parts.push_back(part);
        } else {
            parts.push_back(part);
        }
        start = slash + 1;
    }
    std::string out = absolutePath ? "/" : "";
    for (std::size_t i = 0; i < parts.size(); i++) {
        if (i > 0)
            out += '/';
        out += parts[i];
    }
    if (out.empty())
        out = absolutePath ? "/" : ".";
    return out;
}

std::string parentDir(std::string_view path)
{
    const std::string clean = cleanPath(path);
    const std::size_t slash = clean.rfind('/');
    if (slash == std::string::npos)
        return ".";
    if (slash == 0)
        return "/";
    return clean.substr(0, slash);
}

std::string fileName(std::string_view path)
{
    std::string_view p = path;
    const std::size_t slash = p.rfind('/');
    return std::string(slash == std::string_view::npos ? p : p.substr(slash + 1));
}

std::string absolute(std::string_view path)
{
    if (!path.empty() && path.front() == '/')
        return cleanPath(path);
    char buf[PATH_MAX];
    const std::string cwd = ::getcwd(buf, sizeof(buf)) != nullptr ? std::string(buf) : std::string("/");
    return cleanPath(cwd + "/" + std::string(path));
}

std::string canonical(const std::string &path)
{
    char *resolved = ::realpath(path.c_str(), nullptr);
    if (resolved == nullptr)
        return std::string();
    std::string out = resolved;
    std::free(resolved);
    return out;
}

bool hasPathPrefix(const std::string &path, const std::string &prefix)
{
    const std::string p = cleanPath(path);
    const std::string pre = cleanPath(prefix);
    return p == pre || (p.size() > pre.size() && p.compare(0, pre.size(), pre) == 0 && p[pre.size()] == '/');
}

std::string join(std::string_view a, std::string_view b)
{
    std::string out(a);
    if (!out.empty() && out.back() != '/')
        out += '/';
    out += b;
    return out;
}

} // namespace vb::fs
