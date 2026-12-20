#include <vb/cli/shellclient.h>

#include <atomic>
#include <cstdio>
#include <cstring>
#include <string>
#include <sys/socket.h>
#include <sys/un.h>
#include <thread>
#include <unistd.h>

namespace {

int failures = 0;

void check(bool ok, const char *label)
{
    if (!ok) {
        ++failures;
        std::fprintf(stderr, "FAIL: %s\n", label);
    }
}

std::string readLine(int fd)
{
    std::string out;
    char c = 0;
    while (::recv(fd, &c, 1, 0) == 1) {
        if (c == '\n')
            break;
        out.push_back(c);
    }
    return out;
}

void sendLine(int fd, const std::string &line)
{
    const std::string data = line + "\n";
    (void)::send(fd, data.data(), data.size(), 0);
}

} // namespace

int main()
{
    const std::string path = "/tmp/vb-shellclient-test-" + std::to_string(::getpid()) + ".sock";
    ::unlink(path.c_str());

    const int server = ::socket(AF_UNIX, SOCK_STREAM, 0);
    check(server >= 0, "server socket");
    sockaddr_un address{};
    address.sun_family = AF_UNIX;
    std::strncpy(address.sun_path, path.c_str(), sizeof(address.sun_path) - 1);
    check(::bind(server, reinterpret_cast<sockaddr *>(&address), sizeof(address)) == 0, "bind");
    check(::listen(server, 1) == 0, "listen");

    std::atomic<bool> sawHello{false};
    std::atomic<bool> sawRequest{false};
    std::thread worker([&] {
        const int conn = ::accept(server, nullptr, nullptr);
        if (conn < 0)
            return;
        const std::string hello = readLine(conn);
        sawHello = hello.find("\"hello\":1") != std::string::npos;
        sendLine(conn, "{\"hello\":1,\"shell\":\"test-shell\"}");
        const std::string request = readLine(conn);
        sawRequest = request.find("\"id\":1") != std::string::npos
            && request.find("\"kind\":\"call\"") != std::string::npos;
        sendLine(conn, "{\"id\":1,\"progress\":{\"state\":\"pending\"}}");
        sendLine(conn, "v1:{\"id\":1,\"v\":1,\"ok\":true,\"data\":{\"x\":1}}");
        ::close(conn);
    });

    vb::cli::ShellClient client(path);
    std::string error;
    check(client.connect(1000, &error), "connect");
    check(client.hello("test-client", 1000, &error), "hello");
    std::string progress;
    std::string finalReply;
    const std::string request = "v1:{\"v\":1,\"kind\":\"call\",\"argv\":[\"tools\",\"ping\"],\"literalFrom\":null}";
    check(client.request("invoke", request, 1000,
                         [&](std::string_view line) { progress = std::string(line); },
                         &finalReply, &error),
          "request");
    check(sawHello.load(), "server saw hello");
    check(sawRequest.load(), "server saw request");
    check(progress.find("\"progress\"") != std::string::npos, "progress callback");
    check(finalReply.find("\"ok\":true") != std::string::npos, "final reply");
    check(finalReply.find("\"id\":1") != std::string::npos, "final id");
    client.cancel();

    worker.join();
    ::close(server);
    ::unlink(path.c_str());

    if (failures != 0) {
        std::fprintf(stderr, "%d shellclient test(s) failed\n", failures);
        return 1;
    }
    std::printf("shellclient tests passed\n");
    return 0;
}
