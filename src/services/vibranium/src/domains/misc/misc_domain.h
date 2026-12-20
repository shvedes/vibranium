#pragma once

// Domain 3: the cursor pair and the UI font.
//
// Verbs: misc cursor.get|cursor.set|cursor.apply|font.get|font.observe|
// transact. Publication: {revision, epoch, cursor, cursorPairs, fonts,
// font, fault}. No D-Bus property of its own: misc rides Snapshot and
// the Settings projection.
//
// The durable cursor pair lives in settings.json under misc.cursor;
// the effective pair falls back per field to GTK 3, then GTK 4, then
// Adwaita/24. Cursor scans are lazy and per process: seeded pairs are
// never treated as scanned, so the first query in any process sees
// themes installed after the publication was written. An icon-dir
// rescan that changes the pairs always commits a new revision (the
// shell's publication gate drops same-revision updates).

#include "domains/misc/cursor.h"
#include "domains/misc/fonts.h"
#include "store/domain.h"

namespace vb {

class MiscDomain final : public Domain {
public:
    explicit MiscDomain(Store &store);

    const char *name() const override { return "misc"; }
    void seed() override;
    json::Value body() override;
    const std::string &fault() const override { return fault_; }
    void registerVerbs(VerbTable &table) override;
    void registerTransacts(TransactTable &table) override;
    std::vector<WatchSpec> watches() const override;
    void adopt(AdoptOutcome &outcome) override;

    // {theme, size, source: durable|gtk|fallback}
    json::Value effectiveCursorLocked();
    // {raw, family, pointSize, rank, source, gsettings}
    json::Value effectiveFontLocked();

    Reply transactLocked(uint64_t expectedRevision, const json::Value &opsValue);
    Reply cursorGetLocked(bool rescan);
    Reply cursorApplyLocked();
    Reply fontGetLocked();
    Reply fontObserveLocked(const json::Value &body);

private:
    void ensureCursorScanned();
    void ensureFontsScanned();
    void ensureCursorImported();
    json::Value durableCursor() const;
    json::Value pairsJson() const;
    json::Value facesJson() const;

    std::string fault_;
    bool seeded_ = false;
    std::vector<cursor::ThemeInfo> themes_;
    bool cursorScanned_ = false;
    bool importDone_ = false;
    std::vector<fonts::Face> faces_;
    bool fontsScanned_ = false;
    std::string fontRank0_;
};

} // namespace vb
