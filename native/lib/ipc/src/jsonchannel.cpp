#include <vb/ipc/jsonchannel.h>

#include <QJsonDocument>

#include <cerrno>
#include <cstring>
#include <fcntl.h>
#include <unistd.h>

namespace vb::ipc {

namespace {

int nonblocking(int fd)
{
    const int flags = ::fcntl(fd, F_GETFL);
    return flags >= 0 && ::fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 ? flags : -1;
}

} // namespace

JsonChannel::JsonChannel()
    : _input(STDIN_FILENO, QSocketNotifier::Read),
      _output(STDOUT_FILENO, QSocketNotifier::Write),
      _inputFlags(nonblocking(STDIN_FILENO)), _outputFlags(nonblocking(STDOUT_FILENO))
{
    _output.setEnabled(false);
    QObject::connect(&_input, &QSocketNotifier::activated, &_input, [this] { readInput(); });
    QObject::connect(&_output, &QSocketNotifier::activated, &_output, [this] { writeOutput(); });
}

JsonChannel::~JsonChannel()
{
    if (_inputFlags >= 0)
        ::fcntl(STDIN_FILENO, F_SETFL, _inputFlags);
    if (_outputFlags >= 0)
        ::fcntl(STDOUT_FILENO, F_SETFL, _outputFlags);
}

bool JsonChannel::valid() const
{
    return _inputFlags >= 0 && _outputFlags >= 0;
}

void JsonChannel::readInput()
{
    char chunk[65536];
    const ssize_t count = ::read(STDIN_FILENO, chunk, sizeof(chunk));
    if (count < 0 && (errno == EAGAIN || errno == EINTR))
        return;
    if (count <= 0) {
        _input.setEnabled(false);
        _inputClosed = true;
        if (count == 0) {
            if (!_partial.isEmpty() && !_discardLine)
                parseLine();
            if (eof)
                eof();
        } else if (disconnected) {
            disconnected();
        }
        return;
    }

    // Only the incomplete frame survives between reads. An oversized line
    // is discarded through its newline, including any subsequent fragments.
    const char *end = chunk + count;
    for (const char *p = chunk; p < end;) {
        const auto *newline = static_cast<const char *>(std::memchr(p, '\n', size_t(end - p)));
        const auto length = (newline ? newline : end) - p;
        if (!_discardLine) {
            if (_partial.size() + length > 8 * 1024 * 1024) {
                _partial.clear();
                _discardLine = true;
                send("{\"event\":\"error\",\"message\":\"Request line is too long\"}\n");
            } else {
                _partial.append(p, length);
            }
        }
        if (!newline)
            break;
        if (!_discardLine)
            parseLine();
        _discardLine = false;
        p = newline + 1;
    }
}

void JsonChannel::parseLine()
{
    QByteArray line = std::move(_partial);
    if (line.isEmpty())
        return;
    const auto doc = QJsonDocument::fromJson(line);
    if (doc.isObject()) {
        if (received)
            received(doc.object(), line.size());
    } else if (!line.trimmed().isEmpty()) {
        send("{\"event\":\"error\",\"message\":\"Malformed request\"}\n");
    }
}

void JsonChannel::send(QByteArray line)
{
    if (_aborted || line.isEmpty())
        return;
    _bytes += line.size();
    _lines.push_back(std::move(line));
    _output.setEnabled(true);
    if (!_blocked && _bytes >= 4 * 1024 * 1024)
        setBlocked(true);
}

void JsonChannel::sendEvent(const QJsonObject &event, EventDelivery delivery, const QString &key)
{
    if (_aborted)
        return;
    if (_blocked && delivery == EventDelivery::DropWhenBlocked)
        return;
    QByteArray line = QJsonDocument(event).toJson(QJsonDocument::Compact) + '\n';
    if (_blocked && delivery == EventDelivery::Latest) {
        _deferredEvents.insert(key, std::move(line));
    } else {
        send(std::move(line));
    }
}

void JsonChannel::setBlocked(bool blocked)
{
    _blocked = blocked;
    _input.setEnabled(!blocked && !_inputClosed);
    if (pressureChanged)
        pressureChanged(blocked);
}

void JsonChannel::writeOutput()
{
    qsizetype budget = 256 * 1024;
    while (budget > 0 && !_lines.empty()) {
        const auto &line = _lines.front();
        const auto count = ::write(STDOUT_FILENO, line.constData() + _offset,
                                   size_t(qMin(budget, line.size() - _offset)));
        if (count < 0 && (errno == EINTR || errno == EAGAIN))
            break;
        if (count <= 0) {
            if (disconnected)
                disconnected();
            else
                abort();
            return;
        }
        _bytes -= count;
        budget -= count;
        _offset += count;
        if (_offset == line.size()) {
            _lines.pop_front();
            _offset = 0;
        }
    }
    _output.setEnabled(!_lines.empty());
    if (_blocked && _bytes < 1024 * 1024) {
        for (auto &line : _deferredEvents)
            send(std::move(line));
        _deferredEvents.clear();
        setBlocked(false);
    }
    if (_closing && _lines.empty() && drained)
        drained();
}

void JsonChannel::finish()
{
    _closing = true;
    if (_lines.empty() && drained)
        drained();
}

void JsonChannel::abort()
{
    _aborted = _inputClosed = true;
    _input.setEnabled(false);
    _output.setEnabled(false);
    _lines.clear();
    _deferredEvents.clear();
}

} // namespace vb::ipc
