#include "core/process.h"

#include "core/env.h"

#include <cerrno>
#include <csignal>
#include <fcntl.h>
#include <poll.h>
#include <spawn.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

namespace vb::process {

bool run(const std::vector<std::string> &argv, const Options &options)
{
    if (argv.empty())
        return false;
    int fds[2] = {-1, -1};
    if (options.output != nullptr && ::pipe2(fds, O_CLOEXEC) != 0)
        return false;

    posix_spawn_file_actions_t actions;
    posix_spawn_file_actions_init(&actions);
    posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0);
    if (options.output != nullptr)
        posix_spawn_file_actions_adddup2(&actions, fds[1], 1);
    else
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0);
    posix_spawn_file_actions_addclosefrom_np(&actions, 3);

    posix_spawnattr_t attrs;
    posix_spawnattr_init(&attrs);
    sigset_t none;
    sigemptyset(&none);
    sigset_t defaults;
    sigfillset(&defaults);
    // The child starts with normal signals, whatever this process changed.
    posix_spawnattr_setsigmask(&attrs, &none);
    posix_spawnattr_setsigdefault(&attrs, &defaults);
    posix_spawnattr_setflags(&attrs, POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF);

    std::vector<char *> args;
    args.reserve(argv.size() + 1);
    for (const std::string &arg : argv)
        args.push_back(const_cast<char *>(arg.c_str()));
    args.push_back(nullptr);
    std::vector<char *> envp;
    char **envArray = environ;
    if (options.environment != nullptr) {
        for (const std::string &entry : *options.environment)
            envp.push_back(const_cast<char *>(entry.c_str()));
        envp.push_back(nullptr);
        envArray = envp.data();
    }

    pid_t pid = -1;
    const int rc = ::posix_spawnp(&pid, args[0], &actions, &attrs, args.data(), envArray);
    posix_spawn_file_actions_destroy(&actions);
    posix_spawnattr_destroy(&attrs);
    if (fds[1] >= 0)
        ::close(fds[1]);
    if (rc != 0) {
        if (fds[0] >= 0)
            ::close(fds[0]);
        return false;
    }

    const int64_t deadline = env::nowMs() + options.timeoutMs;
    std::string collected;
    int readFd = fds[0];
    int status = 0;
    bool exited = false;
    for (;;) {
        if (readFd >= 0) {
            const int64_t remain = deadline - env::nowMs();
            if (remain <= 0)
                break;
            pollfd pfd {readFd, POLLIN, 0};
            const int ready = ::poll(&pfd, 1, static_cast<int>(remain));
            if (ready < 0 && errno != EINTR)
                break;
            if (ready > 0) {
                char buf[8192];
                const ssize_t n = ::read(readFd, buf, sizeof(buf));
                if (n > 0) {
                    // Past the cap, keep reading so that the child can finish.
                    if (collected.size() < options.outputCap)
                        collected.append(buf, static_cast<std::size_t>(n));
                    continue;
                }
                if (n < 0 && errno == EINTR)
                    continue;
                ::close(readFd);
                readFd = -1;
            }
            continue;
        }
        const pid_t w = ::waitpid(pid, &status, WNOHANG);
        if (w == pid) {
            exited = true;
            break;
        }
        if (w < 0 && errno != EINTR)
            break;
        if (env::nowMs() >= deadline)
            break;
        env::sleepMs(5);
    }
    if (readFd >= 0)
        ::close(readFd);
    // A grandchild may hold stdout open past the child's own exit.
    if (!exited && ::waitpid(pid, &status, WNOHANG) == pid)
        exited = true;
    if (!exited) {
        ::kill(pid, SIGKILL);
        while (::waitpid(pid, &status, 0) < 0 && errno == EINTR) {
        }
        return false;
    }
    if (options.output != nullptr)
        *options.output = std::move(collected);
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
}

} // namespace vb::process
