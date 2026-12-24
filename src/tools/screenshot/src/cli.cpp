#include "cli.h"

namespace vb {

namespace {

// The component version: COMPONENT_PROTOCOL from the Makefile, passed as
// VB_SCREENSHOT_VERSION so --version tracks the component declaration.
#ifndef VB_SCREENSHOT_VERSION
#define VB_SCREENSHOT_VERSION 1
#endif
#define VB_STRINGIFY_INNER(x) #x
#define VB_STRINGIFY(x) VB_STRINGIFY_INNER(x)

using vb::cli::ArgKind;
using vb::cli::OptionSpec;
using vb::cli::Spec;

constexpr std::string_view kVersion = VB_STRINGIFY(VB_SCREENSHOT_VERSION);

bool parseSeconds(const std::optional<std::string> &text, bool allowZero, int *out)
{
    if (!text.has_value())
        return false;
    bool ok = false;
    const int seconds = QString::fromStdString(*text).toInt(&ok);
    if (!ok || seconds < 0 || (!allowZero && seconds == 0))
        return false;
    *out = seconds;
    return true;
}

} // namespace

const Spec &screenshotCliSpec()
{
    static const Spec spec = [] {
        Spec s;
        s.program = "vb-core-screenshot";
        s.version = kVersion;
        s.description =
            "Capture a screenshot: a whole output, a rectangle, a window, or every "
            "output, then save and/or copy it to the clipboard. With no capture "
            "option, an interactive region selection is offered (the shell freeze "
            "selection when it lands; until then the portal interactive UI). "
            "--from-stdin delivers a PNG data URL read from stdin instead of "
            "capturing.";
        s.synopsis = {"vb-core-screenshot --probe"};
        s.options = {
            {0, "output", ArgKind::Required, "NAME", "Capture the named output in full.", {}, false},
            {0, "region", ArgKind::Optional, "WxH+X+Y",
             "Capture a rectangle: --region=WxH+X+Y for that fixed rectangle, or bare "
             "--region for interactive selection.", {}, false},
            {0, "window", ArgKind::Optional, "active|pick",
             "Portal window capture: --window=active (the default) or --window=pick. "
             "Bare --window is --window=active.", {}, false},
            {0, "all", ArgKind::None, {},
             "Capture every advertised output. Direct screencopy only; the portal "
             "cannot capture all outputs.", {}, false},
            {'c', "clipboard", ArgKind::None, {},
             "Publish the image on the clipboard. With neither --save nor --no-save, "
             "--clipboard alone writes no file.", {}, false},
            {'a', "annotate", ArgKind::None, {},
             "Annotate in the Media Player over org.vibranium.Annotation1 "
             "before delivery (an unavailable handoff delivers unannotated).",
             {}, false},
            {0, "save", ArgKind::None, {},
             "Write a PNG to the default path "
             "$XDG_PICTURES_DIR/Screenshots/screenshot-<epoch-ms>.png, never "
             "overwriting (PATH.1, PATH.2, ...). This is the default delivery.",
             {}, false},
            {0, "no-save", ArgKind::None, {},
             "Do not write a file. Requires --clipboard.", {}, false},
            {0, "delay", ArgKind::Required, "N", "Wait N seconds before capturing.", {}, false},
            {0, "portal", ArgKind::None, {},
             "Force the portal Screenshot backend instead of direct wlr-screencopy.",
             {}, false},
            {0, "from-stdin", ArgKind::None, {},
             "Read one PNG data URL (or base64 PNG) line from stdin and deliver it "
             "instead of capturing. Used by the shell picker handoff.", {}, false},
            {0, "file-type", ArgKind::Required, "png|jpeg",
             "Write the saved file as PNG (default) or JPEG. The clipboard offer "
             "stays PNG either way.", {}, false},
            {0, "timeout", ArgKind::Required, "SEC",
             "Limit capture, selection, and portal waits, in seconds.", "120", false},
            {0, "json", ArgKind::None, {},
             "On success, print one JSON object to stdout instead of the human lines. "
             "Errors are unchanged.", {}, false},
        };
        s.probe = true;
        s.probeProtocol = 1;
        s.notes = {
            "Direct wlr-screencopy is tried first. The portal is used with --portal, "
            "or as fallback when direct capture is unsupported. The portal cannot "
            "select an output (--output is ignored there) and cannot crop, so a "
            "fixed --region is cropped locally from the portal image.",
            "Clipboard delivery calls Clipboard1.OfferAndSelect with a pipe carrying "
            "the PNG when the clipboard service is present; the service stores the "
            "capture, makes it the current selection and replies with its row id. "
            "For --all, the clipboard receives the first output's image.",
            "An optional-argument value attaches only with '=': write "
            "--region=200x150+40+30, not --region 200x150+40+30.",
            "--from-stdin is delivery-only: it cannot be combined with capture "
            "targets, --portal or --delay. The saved file, clipboard offer, "
            "annotation, and --json output use the same rules as a capture.",
        };
        s.exitStatus = {
            {0, "success"},
            {1, "user cancelled (selection or portal)"},
            {2, "usage error (see the error line), or unsupported capability (no direct "
                "protocol, no portal, window capture)"},
            {3, "capture failure"},
            {4, "encode, save, clipboard, or annotation handoff failure"},
        };
        return s;
    }();
    return spec;
}

bool optionsFromResult(const vb::cli::Result &result, Options *out, QString *errorDetail)
{
    const auto fail = [errorDetail](const QString &detail) {
        *errorDetail = detail;
        return false;
    };

    Options opts;
    opts.clipboard = result.present("clipboard");
    opts.annotate = result.present("annotate");
    opts.wantSave = result.present("save");
    opts.noSave = result.present("no-save");
    opts.portal = result.present("portal");
    opts.fromStdin = result.present("from-stdin");
    opts.json = result.present("json");

    if (result.present("file-type")) {
        const std::string raw = result.value("file-type").value_or("");
        const QString value = QString::fromStdString(raw).trimmed().toLower();
        if (value == QStringLiteral("jpg") || value == QStringLiteral("jpeg"))
            opts.fileType = QStringLiteral("jpeg");
        else if (value == QStringLiteral("png"))
            opts.fileType = QStringLiteral("png");
        else
            return fail(QStringLiteral("--file-type must be 'png' or 'jpeg'"));
    }

    const bool outputGiven = result.present("output");
    const bool regionGiven = result.present("region");
    const bool windowGiven = result.present("window");
    const bool allGiven = result.present("all");

    if (outputGiven) {
        const std::string name = result.value("output").value_or("");
        if (name.empty())
            return fail(QStringLiteral("--output requires a non-empty name"));
        opts.output = QString::fromStdString(name);
    }
    if (regionGiven && result.value("region").has_value()) {
        Rect region;
        QString detail;
        if (!parseRegion(QString::fromStdString(*result.value("region")), &region, &detail))
            return fail(QStringLiteral("--region: %1").arg(detail));
        opts.region = region;
    }
    if (result.present("delay")) {
        if (!parseSeconds(result.value("delay"), true, &opts.delaySec))
            return fail(QStringLiteral("--delay must be a non-negative number of seconds"));
    }
    if (result.present("timeout")) {
        if (!parseSeconds(result.value("timeout"), false, &opts.timeoutSec))
            return fail(QStringLiteral("--timeout must be a positive number of seconds"));
    }

    WindowMode window = WindowMode::Active;
    if (windowGiven && result.value("window").has_value()) {
        const std::string mode = *result.value("window");
        if (mode == "active")
            window = WindowMode::Active;
        else if (mode == "pick")
            window = WindowMode::Pick;
        else
            return fail(QStringLiteral("--window must be 'active' or 'pick'"));
    }
    opts.window = window;

    if (opts.fromStdin) {
        if (outputGiven || regionGiven || windowGiven || allGiven)
            return fail(QStringLiteral("--from-stdin cannot be combined with a capture target"));
        if (opts.portal)
            return fail(QStringLiteral("--from-stdin cannot be combined with --portal"));
        if (result.present("delay"))
            return fail(QStringLiteral("--from-stdin cannot be combined with --delay"));
    }

    if (opts.wantSave && opts.noSave)
        return fail(QStringLiteral("--save and --no-save are mutually exclusive"));
    if (opts.noSave && !opts.clipboard)
        return fail(QStringLiteral("--no-save requires --clipboard (nothing would be delivered)"));

    if (windowGiven && regionGiven)
        return fail(QStringLiteral("--window cannot be combined with --region"));
    if (windowGiven && allGiven)
        return fail(QStringLiteral("--window cannot be combined with --all"));
    if (windowGiven && outputGiven)
        return fail(QStringLiteral("--window cannot be combined with --output"));
    if (allGiven && regionGiven)
        return fail(QStringLiteral("--region cannot be combined with --all"));
    if (allGiven && outputGiven)
        return fail(QStringLiteral("--output cannot be combined with --all"));

    // Capture mode: an explicit capture flag wins; with none (a bare
    // invocation, or delivery flags only) the useful default is the
    // interactive region selection.
    if (windowGiven)
        opts.target = Target::Window;
    else if (allGiven)
        opts.target = Target::All;
    else if (regionGiven || !outputGiven)
        opts.target = Target::Region;
    else
        opts.target = Target::Output;

    *out = opts;
    return true;
}

QString targetName(Target target)
{
    switch (target) {
    case Target::Output:
        return QStringLiteral("output");
    case Target::Region:
        return QStringLiteral("region");
    case Target::Window:
        return QStringLiteral("window");
    case Target::All:
        return QStringLiteral("all");
    }
    return QStringLiteral("region");
}

} // namespace vb
