#pragma once

#include "common.h"

#include <QString>

#include <vb/cli/cli.h>

#include <optional>

namespace vb {

enum class Target {
    Output, // --output NAME: whole named output
    Region, // --region[=WxH+X+Y]; bare --region interactive; also the
            // no-capture-flag default (bare invocation)
    Window, // --window[=active|pick]
    All,    // --all
};

enum class WindowMode {
    Active,
    Pick,
};

struct Options {
    Target target = Target::Region;
    // Window capture mode; meaningful only for Target::Window.
    WindowMode window = WindowMode::Active;
    std::optional<QString> output;
    // Fixed rectangle iff --region carried a value; nullopt for the
    // interactive region selection.
    std::optional<Rect> region;
    bool wantSave = false;
    bool noSave = false;
    bool clipboard = false;
    bool annotate = false;
    bool portal = false;
    bool fromStdin = false;
    bool json = false;
    int delaySec = 0;
    int timeoutSec = 120;
    // Saved file format: "png" (default) or "jpeg"/"jpg".
    QString fileType = QStringLiteral("png");
};

// The vb-core-screenshot option table and usage layout (house style via
// vb::cli). The Spec is a function-local static: it outlives every
// Result parsed from it.
const vb::cli::Spec &screenshotCliSpec();

// Maps a parsed Result onto Options, validating values and option
// combinations. On failure returns false and sets errorDetail to the
// usage-error detail (without the program prefix); the caller prints it
// through vb::cli::printUsageError, which exits 2.
bool optionsFromResult(const vb::cli::Result &result, Options *out, QString *errorDetail);

// The capture-mode word reported in the --json success object. The
// interactive region selection (including a bare invocation) reports
// "region", preserving the pre-flag JSON vocabulary.
QString targetName(Target target);

} // namespace vb
