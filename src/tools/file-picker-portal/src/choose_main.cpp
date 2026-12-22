#include "vb/cli/cli.h"
#include "vb/portalclient/portalclient.h"

#include <QCoreApplication>
#include <QDBusConnection>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QSocketNotifier>
#include <QTimer>
#include <csignal>
#include <cstdio>
#include <string>
#include <vector>
#include <sys/signalfd.h>
#include <unistd.h>

// vb-portal-choose: a one-shot FileChooser portal client for
// scripts (the zenity --file-selection replacement for the
// wallpaper picker's external file choice, and for any caller that
// needs a path on stdout).
//
// vb-portal-choose [--title T] [--filter LABEL|PAT...]
// [--multiple | --folder | --save --name NAME]
// [--json]
//
// --filter is repeatable; PAT is a glob (*.png) or a MIME pattern
// (image/*), zenity's "label | patterns" shape without the spaces.
// --folder selects a directory, --save a SaveFile target named by
// --name, --multiple allows several open selections. Conflicting
// mode flags are a usage error.
//
// Output: one selected path per line, or with --json a single
// {"response":0,"uris":[...],"paths":[...],"writable":bool} object.
// Exit status: 0 chosen, 1 cancelled (Ctrl-C counts as cancelled),
// 2 usage, 3 portal error, 4 no portal frontend available.

namespace {

// Verbatim --help output. It is printed from here because the shared
// renderer wraps at 80 columns and supplies its own probe/help/version
// lines.
constexpr char kHelpText[] = R"HELP(Usage: vb-portal-choose [OPTIONS]

General purpse file picker.

Options:
      --title TEXT           Dialog title
  -f, --filter LABEL|PAT...  File filter, repeatable; PAT is a glob or MIME pattern
      --multiple             Allow selecting several files
      --folder               Choose a folder instead of a file
      --save                 Choose a save target
      --name NAME            Pre-filled save file name (with --save)
      --json                 Print a JSON result object instead of path lines
      --probe                Print the readyness and exit
  -h, --help                 Display this help and exit
  -V, --version              Display version and exit

Exit status:
  0  a selection was made
  1  the dialog was cancelled
  2  usage error
  3  the portal returned an error
  4  no FileChooser portal frontend is available
)HELP";

const vb::cli::Spec spec = {
    .program = "vb-portal-choose",
    .version = "1.0",
    .description = "General purpse file picker.",
    .synopsis = {},
    .options =
        {
            {0, "title", vb::cli::ArgKind::Required, "TEXT",
             "Dialog title"},
            {'f', "filter", vb::cli::ArgKind::Required, "LABEL|PAT...",
             "File filter, repeatable; PAT is a glob or MIME pattern",
             "", true},
            {0, "multiple", vb::cli::ArgKind::None, "",
             "Allow selecting several files"},
            {0, "folder", vb::cli::ArgKind::None, "",
             "Choose a folder instead of a file"},
            {0, "save", vb::cli::ArgKind::None, "",
             "Choose a save target"},
            {0, "name", vb::cli::ArgKind::Required, "NAME",
             "Pre-filled save file name (with --save)"},
            {0, "json", vb::cli::ArgKind::None, "",
             "Print a JSON result object instead of path lines"},
        },
    .notes = {},
    .exitStatus =
        {
            {0, "a selection was made"},
            {1, "the dialog was cancelled"},
            {2, "usage error"},
            {3, "the portal returned an error"},
            {4, "no FileChooser portal frontend is available"},
        },
    .probe = true,
    .probeProtocol = 1,
    .allowOperands = false,
};

vb::portalclient::Filter parseFilter(const QString &text)
{
    vb::portalclient::Filter filter;
    QString label = text;
    QString patterns = text;
    const int bar = text.indexOf(QLatin1Char('|'));
    if (bar >= 0) {
        label = text.left(bar).trimmed();
        patterns = text.mid(bar + 1);
    } else {
        label = QString();
    }
    filter.name = label;
    const QStringList words = patterns.split(QRegularExpression(QStringLiteral("\\s+")),
                                             Qt::SkipEmptyParts);
    for (const QString &word : words) {
        const bool mime = word.contains(QLatin1Char('/'))
            && !word.startsWith(QLatin1Char('.'))
            && !word.startsWith(QLatin1Char('*'));
        filter.patterns.append({mime ? 1u : 0u, word});
    }
    if (filter.name.isEmpty() && !words.isEmpty())
        filter.name = words.first();
    return filter;
}

QJsonObject resultJson(const vb::portalclient::Result &result)
{
    QJsonObject out;
    out.insert(QStringLiteral("response"), result.response);
    QJsonArray uris;
    for (const QString &uri : result.uris)
        uris.append(uri);
    out.insert(QStringLiteral("uris"), uris);
    QJsonArray paths;
    for (const QString &path : result.paths)
        paths.append(path);
    out.insert(QStringLiteral("paths"), paths);
    out.insert(QStringLiteral("writable"), result.writable);
    if (!result.error.isEmpty())
        out.insert(QStringLiteral("error"), result.error);
    return out;
}

void printResult(const vb::portalclient::Result &result, bool json)
{
    if (json) {
        std::printf("%s\n", QJsonDocument(resultJson(result)).toJson(QJsonDocument::Compact).constData());
        return;
    }
    for (const QString &path : result.paths)
        std::printf("%s\n", qPrintable(path));
}

} // namespace

int main(int argc, char *argv[])
{
    QCoreApplication app(argc, argv);
    app.setApplicationName(QStringLiteral("vb-portal-choose"));

    QStringList rawArgs;
    for (int i = 1; i < argc; i++)
        rawArgs.append(QString::fromLocal8Bit(argv[i]));
    std::vector<std::string> args;
    args.reserve(rawArgs.size());
    for (const QString &rawArg : rawArgs)
        args.push_back(rawArg.toStdString());
    const vb::cli::Outcome outcome = vb::cli::parse(spec, args);
    if (outcome.status == vb::cli::Status::Help) {
        std::fputs(kHelpText, stdout);
        std::fflush(stdout);
        return 0;
    }
    if (const auto terminal = vb::cli::emitIfTerminal(spec, outcome))
        return *terminal;
    const vb::cli::Result &parsed = outcome.result;

    const bool multiple = parsed.present("multiple");
    const bool folder = parsed.present("folder");
    const bool save = parsed.present("save");
    if ((int(multiple) + int(folder) + int(save)) > 1)
        return vb::cli::printUsageError(
            spec, QStringLiteral("--multiple, --folder and --save are mutually exclusive").toStdString());
    if (parsed.present("name") && !save)
        return vb::cli::printUsageError(
            spec, QStringLiteral("--name needs --save").toStdString());

    const bool json = parsed.present("json");

    // Ctrl-C as cancellation: block SIGINT/SIGTERM and watch the fd.
    sigset_t mask;
    sigemptyset(&mask);
    sigaddset(&mask, SIGINT);
    sigaddset(&mask, SIGTERM);
    signal(SIGPIPE, SIG_IGN);
    if (pthread_sigmask(SIG_BLOCK, &mask, nullptr) != 0)
        return 3;
    const int signalFd = signalfd(-1, &mask, SFD_NONBLOCK | SFD_CLOEXEC);
    QSocketNotifier *notifier = signalFd >= 0 ? new QSocketNotifier(signalFd, QSocketNotifier::Read, &app)
                                              : nullptr;
    bool interrupted = false;
    if (notifier != nullptr) {
        QObject::connect(notifier, &QSocketNotifier::activated, &app, [&] {
            interrupted = true;
            QCoreApplication::quit();
        });
    }

    vb::portalclient::FileChooserClient client;

    // Availability gate first: refreshAvailability resolves the
    // frontend name owner + interface asynchronously. No owner (or
    // no FileChooser interface) is exit 4 without opening anything.
    bool availabilityDone = false;
    QObject::connect(&client, &vb::portalclient::FileChooserClient::availableChanged, &app,
                     [&] {
                         if (client.available()) {
                             availabilityDone = true;
                             QCoreApplication::quit();
                         }
                     });
    client.refreshAvailability();
    QTimer availTimer;
    availTimer.setSingleShot(true);
    QObject::connect(&availTimer, &QTimer::timeout, &app, &QCoreApplication::quit);
    availTimer.start(2000);
    QCoreApplication::exec();
    availTimer.stop(); // still pending on the fast path; must not quit the picker wait below
    if (interrupted) {
        vb::portalclient::Result cancelled;
        cancelled.response = 1;
        printResult(cancelled, json);
        return 1;
    }
    if (!availabilityDone && !client.available()) {
        if (json) {
            vb::portalclient::Result unavailable;
            unavailable.response = 2;
            unavailable.error = QStringLiteral("portal-unavailable");
            printResult(unavailable, json);
        } else {
            std::fprintf(stderr, "vb-portal-choose: no FileChooser portal frontend available\n");
        }
        return 4;
    }

    vb::portalclient::Options options;
    options.title = QString::fromStdString(parsed.valueOr("title", ""));
    if (save) {
        options.currentName = QString::fromStdString(parsed.valueOr("name", ""));
    }
    for (const std::string &entry : parsed.values("filter"))
        options.filters.append(parseFilter(QString::fromStdString(entry)));

    const vb::portalclient::Method method = save ? vb::portalclient::Method::SaveFile
        : folder ? vb::portalclient::Method::Folder
        : multiple ? vb::portalclient::Method::OpenMultiple
                   : vb::portalclient::Method::OpenFile;

    bool finished = false;
    vb::portalclient::Result result;
    QObject::connect(&client, &vb::portalclient::FileChooserClient::requestFinished, &app,
                     [&](quint64, const vb::portalclient::Result &value) {
                         result = value;
                         finished = true;
                         QCoreApplication::quit();
                     });
    const quint64 id = client.open(method, options);
    if (id == 0) {
        std::fprintf(stderr, "vb-portal-choose: portal client busy\n");
        return 3;
    }
    QCoreApplication::exec();
    if (interrupted || !finished) {
        // No settled result (signal interrupt or bus loss): report
        // cancellation, never the unfinished result object.
        vb::portalclient::Result cancelled;
        cancelled.response = 1;
        printResult(cancelled, json);
        return 1;
    }
    printResult(result, json);
    if (result.response == 0)
        return 0;
    if (result.response == 1)
        return 1;
    if (result.error == QLatin1String("portal-unavailable"))
        return 4;
    if (!result.error.isEmpty() && !json)
        std::fprintf(stderr, "vb-portal-choose: %s\n", qPrintable(result.error));
    return 3;
}
