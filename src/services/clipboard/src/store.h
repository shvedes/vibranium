#pragma once

// Clipboard history store: SQLite owner of history rows, payloads,
// probe verdicts and the shell stream's row serialization. Secrets live
// in memory only and never reach the database or a stream row.

#include "worker.h"

#include <sqlite3.h>

#include <cstdint>
#include <cstdio>
#include <memory>
#include <optional>
#include <string>
#include <vector>

namespace cb {

inline constexpr uint64_t kMaxEntryBytes = 32ull * 1024 * 1024;
inline constexpr int kMaxUnpinned = 20;
inline constexpr int kMaxCaptureTypes = 3;
inline constexpr uint64_t kMaxSecretBytes = 8ull * 1024 * 1024;
inline constexpr int kCaptureDeadlineMs = 2000;
// Text carried by a shell stream row: enough for the preview pane, the
// search hay and the function graph; the full text stays in SQLite and
// on the selection.
inline constexpr std::size_t kStreamPreviewBytes = 16384;

// Incremental SHA-1 over streamed chunks.
class Sha1 {
public:
    Sha1() { reset(); }
    void reset();
    void update(const void *data, std::size_t len);
    // Returns the 20-byte digest and resets for reuse.
    std::vector<unsigned char> finish();

private:
    uint32_t h_[5];
    uint64_t total_ = 0;
    unsigned char block_[64];
    std::size_t blockLen_ = 0;
    void processBlock(const unsigned char *block);
};

std::string sha1Hex(const unsigned char *digest, std::size_t len);
std::string toLowerAscii(const std::string &text);
std::string mimeBase(const std::string &mime);
bool isMarkerMime(const std::string &mime);
bool isCredentialMime(const std::string &mime);

// One staged payload handed to the store. Staged payloads are files
// (streamed from a capture pipe); secret payloads arrive in memory.
struct PayloadIn {
    std::string mime;
    std::string path; // staging file when inMem is false
    std::string mem;  // payload bytes when inMem is true
    bool inMem = false;
    uint64_t size = 0;
};

struct AddResult {
    uint32_t id = 0;
    bool isNew = false;
    bool changed = false;
    std::string kind;
};

// One row of the shell stream, already serialized.
struct StreamRow {
    uint32_t id = 0;
    std::string json;
};

// A row whose local paths the probe worker should look at.
struct ProbeTarget {
    uint32_t id = 0;
    std::string kind;
    std::vector<std::string> paths;
    bool walk = false;  // folder contents never summed yet
    bool image = false; // path image without dimensions
    bool git = false;   // single folder: git card candidate
};

struct OfferItem {
    enum Src { Mem, PayloadBlob, RawColumn, SecretBytes } src = Mem;
    std::string mime;
    std::string mem;             // Src::Mem bytes
    uint64_t payloadRowid = 0;   // Src::PayloadBlob
    uint32_t entryId = 0;        // Src::RawColumn / Src::SecretBytes
};

class Store {
public:
    Store(std::string stateDir, std::string runtimeDir);
    ~Store();
    Store(const Store &) = delete;
    Store &operator=(const Store &) = delete;

    bool open();
    sqlite3 *db() const { return db_; }
    uint32_t revision() const { return revision_; }
    const std::string &stateDir() const { return stateDir_; }
    const std::string &runtimeDir() const { return runtimeDir_; }
    std::string previewsDir() const;

    // Adds one captured selection from staged payloads. Staging files
    // stay owned by the caller (deleted after this returns).
    AddResult addCapture(const std::vector<std::string> &offered,
                         const std::vector<PayloadIn> &payloads, int64_t nowMs);
    bool activatePromote(uint32_t id, int64_t nowMs);
    bool setPinned(uint32_t id, bool pinned);
    bool removeEntry(uint32_t id);
    uint32_t clearBucket(bool pinned);

    bool exists(uint32_t id) const;
    bool isSecret(uint32_t id) const;
    bool isPinned(uint32_t id, bool *pinned) const;
    std::optional<uint32_t> frontId() const;
    bool canOffer(uint32_t id) const;
    bool offerItems(uint32_t id, std::vector<OfferItem> *items) const;
    // Pointer stays valid until the secret is dropped or replaced.
    bool secretView(uint32_t id, const unsigned char **data, std::size_t *len) const;

    std::string listJson(bool pinnedBucket) const;
    // Every row, pinned bucket first then newest first, in the compact
    // stream shape: default-valued fields omitted, no `raw`, no offers,
    // preview capped at kStreamPreviewBytes on a UTF-8 boundary.
    void streamRows(std::vector<StreamRow> *out) const;

    // File-family rows with local absolute paths (all, or one id).
    std::vector<ProbeTarget> probeTargets() const;
    std::optional<ProbeTarget> probeTarget(uint32_t id) const;
    // Probe verdicts into the row. True when a stored value changed
    // (the revision then advanced).
    bool applyAnatomy(uint32_t id, const Anatomy &a);
    bool applyGit(uint32_t id, const std::string &gitJson);
    std::string previewPathFor(uint32_t id) const;
    void materializePreviews() const;
    // Returns free pages to the filesystem (incremental auto-vacuum)
    // once enough of the file is free. Cheap when there is nothing to do.
    bool compact();
    void wipeSecrets();

private:
    struct Secret {
        uint32_t id = 0;
        int64_t createdMs = 0;
        bool pinned = false;
        std::string mime;
        std::vector<unsigned char> identity;
        // mlock'd mapping when available, wiped malloc otherwise.
        void *mapped = nullptr;
        std::size_t mappingLen = 0;
        std::size_t len = 0;
        bool locked = false;
        std::vector<unsigned char> fallback;
        Secret() = default;
        ~Secret() { clear(); }
        Secret(const Secret &) = delete;
        Secret &operator=(const Secret &) = delete;
        Secret(Secret &&o) noexcept { moveFrom(o); }
        Secret &operator=(Secret &&o) noexcept
        {
            if (this != &o) {
                clear();
                moveFrom(o);
            }
            return *this;
        }
        void moveFrom(Secret &o) noexcept;
        void setFrom(const unsigned char *data, std::size_t len);
        void clear();
        const unsigned char *bytes() const
        {
            return mapped != nullptr ? static_cast<const unsigned char *>(mapped) : fallback.data();
        }
        bool empty() const { return len == 0; }
    };

    struct Meta {
        uint32_t id = 0;
        int64_t createdMs = 0;
        bool pinned = false;
        std::string kind;
        std::string mime;
        std::vector<std::string> filePaths;
        int64_t imageW = 0;
        int64_t imageH = 0;
        std::optional<int64_t> fileSize;
        std::string imageSha;
        bool hasImagePayload = false;
        std::vector<unsigned char> identity;
    };

    bool loadMeta(uint32_t *nextId);
    bool migrate();
    // Prepared once, reset on every lease: the hot lookups skip SQL
    // compilation. Keys are the static SQL strings themselves.
    sqlite3_stmt *cached(const char *sql) const;
    bool rowMeta(uint32_t id, Meta *out) const;
    std::string previewFileFor(const Meta &m) const;
    std::string imageExtFor(const std::string &mime) const;
    bool ensureSecretCapacity();
    uint64_t secretBytesTotal() const;
    void trimUnpinned();
    bool writeMetaTxn();
    // Blob helpers; payload source is a staging file or memory bytes.
    bool blobWriteFromPayload(sqlite3_blob *blob, const PayloadIn &p) const;
    bool insertPayload(uint32_t entryId, const PayloadIn &p) const;
    bool payloadShaHex(uint32_t entryId, const std::string &mime, std::string *hex) const;
    bool payloadRowid(uint32_t entryId, const std::string &mime, uint64_t *rowid) const;
    void deleteRowFiles(const Meta &m) const;
    bool copyPayloadToFile(uint32_t entryId, const std::string &mime, const std::string &dest,
                           uint64_t *bytesOut) const;
    static bool readMetaRow(sqlite3_stmt *stmt, Meta *out);
    void serializeDbRow(uint32_t id, FILE *out, bool *ok) const;

    std::string stateDir_;
    std::string runtimeDir_;
    sqlite3 *db_ = nullptr;
    mutable std::vector<std::pair<const char *, sqlite3_stmt *>> stmtCache_;
    uint32_t nextId_ = 1;
    uint32_t revision_ = 0;
    mutable std::vector<Secret> secrets_;
};

} // namespace cb
