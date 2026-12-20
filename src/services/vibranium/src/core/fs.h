#pragma once

// Filesystem primitives with the exact semantics the store's commit
// protocol relies on. Every durable write goes temp sibling -> fsync ->
// rename -> fsync(dir); multi-file transactions prepare all temps first
// and rename them in a caller-fixed order. Listing helpers mirror
// QDir::entryList defaults: hidden entries excluded unless asked,
// symlinks followed for the type test, names sorted bytewise.

#include <string>
#include <string_view>
#include <sys/types.h>
#include <vector>

namespace vb::fs {

// Read a whole file. `exists` reports whether the path names anything
// (stat follows symlinks); a directory exists but reads empty.
std::string readFile(const std::string &path, bool *exists = nullptr);

bool exists(const std::string &path);   // stat succeeds
bool isFile(const std::string &path);   // regular file (follows links)
bool isDir(const std::string &path);    // directory (follows links)
bool isSymlink(const std::string &path); // lstat says link
bool existsOrLink(const std::string &path);
long long fileSize(const std::string &path); // -1 when missing
std::string readLink(const std::string &path); // "" when not a link
// QFile::symLinkTarget: the link target made absolute against the
// link's directory and cleaned (one level, no further resolution).
std::string symlinkTarget(const std::string &path);
mode_t mode(const std::string &path);          // permission bits, 0 when missing

// mkdir -p. True when the directory exists afterwards.
bool makePath(const std::string &path);
// unlink a file or link; true when nothing is left at path.
bool removeFile(const std::string &path);
// rm -rf without changing permissions (QDir::removeRecursively).
bool removeTree(const std::string &path);
// Whatever sits at path: link/file unlinked, directory removed.
bool removeAny(const std::string &path);
bool setMode(const std::string &path, mode_t bits);

void fsyncDir(const std::string &dir);
void fsyncFile(const std::string &path);

// Commit primitives. The tmp sibling is `<path>.tmp.<pid>`; the rename
// fires the test rename hook immediately before rename(2).
bool writeTmpSibling(const std::string &path, std::string_view bytes, std::string *tmpOut);
bool renameOver(const std::string &tmp, const std::string &path);
bool writeAtomic(const std::string &path, std::string_view bytes);
bool copyFileAtomic(const std::string &src, const std::string &dest);

enum Filter : unsigned {
    Files = 1u << 0,
    Dirs = 1u << 1,
    Links = 1u << 2,   // include symlinks regardless of target
    Hidden = 1u << 3,
    AllEntries = Files | Dirs | Links,
};
// Sorted names in dir matching the filter (never "." or "..").
std::vector<std::string> list(const std::string &dir, unsigned filter);

// Path algebra (QDir::cleanPath / QFileInfo equivalents).
std::string cleanPath(std::string_view path);
std::string parentDir(std::string_view path);  // absolute-or-relative dirname
std::string fileName(std::string_view path);   // last segment
std::string absolute(std::string_view path);   // cwd-joined, cleaned
std::string canonical(const std::string &path); // realpath, "" when missing
bool hasPathPrefix(const std::string &path, const std::string &prefix);
std::string join(std::string_view a, std::string_view b);

} // namespace vb::fs
