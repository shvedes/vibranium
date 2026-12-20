// vibranium: the single-writer settings daemon, its CLI client and its
// one-shot writer in one binary.
//
//   vibranium --daemon [--shadow]   resident server (exits when idle)
//   vibranium <group> <verb> ...    CLI client (one JSON line, exit code)
//   vibranium --help | --version
//
// --daemon and --shadow are recognized anywhere in argv.

#include "cli/cli.h"
#include "core/env.h"
#include "core/fs.h"
#include "core/lock.h"
#include "core/memory.h"
#include "domains/settings/settings_domain.h"
#include "store/store.h"
#include "transport/server.h"

#include <csignal>
#include <cerrno>
#include <cstdio>
#include <cstring>
#include <fcntl.h>
#include <malloc.h>
#include <string>
#include <unistd.h>
#include <vector>

namespace {

int g_signalWriteFd = -1;

void onSignal(int)
{
    const int saved = errno;
    if (g_signalWriteFd >= 0) {
        const char byte = 1;
        const ssize_t ignored = ::write(g_signalWriteFd, &byte, 1);
        (void)ignored;
    }
    errno = saved;
}

int unrecognizedOption(const std::string &arg)
{
    const char *prog = vb::env::programName().c_str();
    std::fprintf(stderr, "%s: unrecognized option '%s'\n", prog, arg.c_str());
    std::fprintf(stderr, "Try '%s --help' for more information.\n", prog);
    return 2;
}

bool isOption(const std::string &arg)
{
    return arg.size() > 1 && arg[0] == '-';
}

int runDaemon(bool shadow, int signalReadFd)
{
    const vb::Paths paths = vb::resolvePaths(shadow);
    vb::fs::makePath(paths.runtimeDir);
    vb::fs::makePath(paths.pubDir);
    if (!shadow)
        vb::fs::makePath(paths.daemonStateDir);
    vb::fs::makePath(vb::fs::parentDir(paths.settingsFile));

    vb::Store store(paths);
    vb::LockHandle lock;
    const int lockWaitMs =
        static_cast<int>(vb::env::getInt({"VB_VIBRANIUM_LOCK_WAIT_MS"}, 10000));
    if (!lock.acquireWithin(paths.lockFile, lockWaitMs)) {
        vb::env::log("lifetime lock unavailable, exiting");
        return 1;
    }
    store.cleanupStaleTempsLocked();
    // Lazy startup: reconcile and seed every domain from its last
    // publication; no catalog, icon, font or lua work happens here.
    // Without a valid settings publication there is nothing to
    // republish yet; the first operation publishes instead.
    store.startupSeedLocked();
    if (store.settings().hasValues() && !store.publishLocked(false)) {
        vb::env::log("initial publication failed");
        return 1;
    }
    int result = 0;
    {
        vb::Server server(store);
        if (!server.start(signalReadFd)) {
            result = 1;
        } else {
            vb::memory::trimResident();
            vb::env::log("ready");
            server.run();
        }
        server.stop();
    }
    lock.release();
    return result;
}

} // namespace

int main(int argc, char **argv)
{
    // One arena and eager trimming: the resident spends its life idle.
    ::mallopt(M_ARENA_MAX, 1);
    ::mallopt(M_TRIM_THRESHOLD, 64 * 1024);
    ::mallopt(M_MMAP_THRESHOLD, 64 * 1024);

    vb::env::setProgramName(argc > 0 ? argv[0] : nullptr);
    bool daemonMode = false;
    bool shadowMode = false;
    bool jsonMode = false;
    std::vector<std::string> words;
    for (int i = 1; i < argc; i++) {
        const std::string arg = argv[i];
        if (arg == "--daemon")
            daemonMode = true;
        else if (arg == "--shadow")
            shadowMode = true;
        else if (arg == "-j" || arg == "--json")
            jsonMode = true;
        else
            words.push_back(arg);
    }

    ::signal(SIGPIPE, SIG_IGN);
    int signalFds[2] = {-1, -1};
    if (::pipe2(signalFds, O_CLOEXEC | O_NONBLOCK) != 0) {
        vb::env::log("signal pipe failed");
        return 1;
    }
    g_signalWriteFd = signalFds[1];
    std::signal(SIGINT, onSignal);
    std::signal(SIGTERM, onSignal);

    int result = 0;
    if (daemonMode) {
        result = runDaemon(shadowMode, signalFds[0]);
    } else {
        if (!words.empty() && words[0] == "--")
            words.erase(words.begin());
        if (words.empty()) {
            // Barebones: no group, no verb, no flags -- show help like
            // any coreutils tool instead of a JSON usage error.
            vb::cli::printHelp();
        } else if (words[0] == "-h" || words[0] == "--help" || words[0] == "help") {
            vb::cli::printHelp();
        } else if (!words.empty() && words[0] == "--version") {
            std::printf("vibranium 1.0\n");
        } else if (!words.empty() && isOption(words[0])) {
            result = unrecognizedOption(words[0]);
        } else if (words.size() >= 2 && (words[1] == "-h" || words[1] == "--help")) {
            if (!vb::cli::printGroupHelp(words[0]))
                result = vb::cli::Invocation(vb::resolvePaths(shadowMode), {}, jsonMode).invalid("unknown group or verb");
        } else if (words.size() == 1 && vb::cli::printGroupHelp(words[0])) {
            // Bare group: show its help, like bare invocation shows the top level.
        } else if (words.size() >= 2 && isOption(words[1])) {
            result = unrecognizedOption(words[1]);
        } else {
            result = vb::cli::run(words, shadowMode, jsonMode);
        }
    }
    ::close(signalFds[0]);
    ::close(signalFds[1]);
    return result;
}
