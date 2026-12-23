#pragma once

// Streaming SHA-256 (FIPS 180-4), sized for the publication manifest:
// the daemon hashes a handful of small files per commit and needs no
// crypto library for it. Stands in for Qt's QCryptographicHash.

#include <cstdint>
#include <string>
#include <string_view>

namespace vb {

class Sha256 {
public:
    Sha256() { reset(); }
    void reset();
    void update(const void *data, std::size_t len);
    // Returns the 32-byte digest and resets for reuse.
    void finish(unsigned char (&digest)[32]);

private:
    void processBlock(const unsigned char block[64]);
    uint32_t state_[8];
    uint64_t totalBits_ = 0;
    unsigned char block_[64];
    std::size_t blockLen_ = 0;
};

std::string sha256Hex(std::string_view data);

} // namespace vb
