#include "core/hooks.h"

#ifdef VB_TEST_HOOKS

#include "core/env.h"
#include "core/fs.h"
#include "core/json.h"

#include <csignal>
#include <cstdio>
#include <fcntl.h>
#include <unistd.h>

namespace vb::hooks {
namespace {

void appendLog(const char *envName, const json::Value &entry)
{
    const std::string path = env::get(envName);
    if (path.empty())
        return;
    const std::string line = json::dump(entry) + "\n";
    const int fd = ::open(path.c_str(), O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC, 0644);
    if (fd < 0)
        return;
    const ssize_t ignored = ::write(fd, line.data(), line.size());
    (void)ignored;
    ::close(fd);
}

json::Value entry(const char *event)
{
    json::Value out = json::Value::object();
    out.set("pid", static_cast<long long>(::getpid()));
    out.set("event", event);
    out.set("t", static_cast<long long>(env::nowMs()));
    return out;
}

} // namespace

void lockAcquired()
{
    appendLog("VB_TEST_HOLDER_LOG", entry("acquire"));
    const std::string pidFile = env::get("VB_TEST_HOLDER_PID_FILE");
    if (!pidFile.empty()) {
        const std::string text = std::to_string(::getpid()) + "\n";
        const int fd = ::open(pidFile.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        if (fd >= 0) {
            const ssize_t ignored = ::write(fd, text.data(), text.size());
            (void)ignored;
            ::close(fd);
        }
    }
}

void lockReleased()
{
    appendLog("VB_TEST_HOLDER_LOG", entry("release"));
    const std::string pidFile = env::get("VB_TEST_HOLDER_PID_FILE");
    if (!pidFile.empty())
        ::unlink(pidFile.c_str());
}

void renaming(const std::string &targetPath)
{
    json::Value out = json::Value::object();
    out.set("pid", static_cast<long long>(::getpid()));
    out.set("file", fs::fileName(targetPath));
    out.set("t", static_cast<long long>(env::nowMs()));
    appendLog("VB_TEST_RENAME_LOG", out);
}

void point(const char *name)
{
    const std::string wanted = env::get("VB_TEST_CRASH_AT");
    if (!wanted.empty() && wanted == name) {
        std::fflush(stderr);
        std::raise(SIGKILL);
        ::_exit(137);
    }
}

} // namespace vb::hooks

#endif
