#pragma once

#include "common.h"
#include "wayland_client.h"

#include <QString>
#include <QStringList>

#include <vector>

namespace vb {

enum class ShellPickStatus {
    Success,
    Cancelled,
    Unavailable,
    Error,
};

struct ShellPickOutcome {
    ShellPickStatus status = ShellPickStatus::Error;
    // Rounded integer rectangle when the reply carried x/y/w/h. Region
    // freeze replies are PNG-pixel coordinates; window replies are
    // output-local logical coordinates.
    bool hasRect = false;
    Rect rect;
    QString address;      // window mode; may be empty
    QString outputName;   // output mode
    QString detail;
};

// Sends `v1:` `call` for `["tools","picker","pick", words...]` over the
// shell socket and classifies the pushed final record. The socket
// path is `$VIBRANIUM_RUNTIME/shell.sock`, else
// `$XDG_RUNTIME_DIR/vibranium/shell.sock`; a missing socket or failed
// connect is Unavailable (the portal-fallback signal). A final
// `ok:true` envelope must carry a settled `{x,y,w,h[,address]}` or
// `{name}` record. `ok:false` maps `cancelled` to Cancelled,
// `unavailable` to Unavailable, `usage`/`unknown-target`/
// `unknown-command`/`invalid-argument` to Error, and other shell-side
// failures (busy, timeout, internal) to Cancelled. The wait is bounded
// by timeoutMs; on timeout the connection is closed, cancelling the
// shell-side picker visit.
ShellPickOutcome runShellPick(const QStringList &words, int timeoutMs);

// Compact JSON array for `--outputs=`, built from live outputs with the
// exact OutputInfo keys. preferredFirst (when given) is placed first,
// then the remaining outputs in registry order: the shell resolves its
// screen by the first entry whose name matches one of its screens, so
// ordering is how the caller chooses the screen. Entries with an empty
// name are skipped (the shell rejects them and identifies screens only
// by name); an empty result is "[]", which the shell reads as primary.
QString shellOutputsJson(const std::vector<OutputInfo *> &outputs,
                          const OutputInfo *preferredFirst);

} // namespace vb
