#pragma once

#include <QByteArray>
#include <QHash>
#include <QJsonObject>
#include <QSocketNotifier>

#include <deque>
#include <functional>

namespace vb::ipc {

// A nonblocking JSON-lines stream. Callbacks run on the Qt event thread.
// Pause input and job admission together while the consumer catches up.
class JsonChannel {
public:
    enum class EventDelivery { Reliable, Latest, DropWhenBlocked };

    JsonChannel();
    ~JsonChannel();

    std::function<void(QJsonObject, qsizetype)> received;
    std::function<void()> eof;
    std::function<void()> disconnected;
    std::function<void(bool)> pressureChanged;
    std::function<void()> drained;

    bool valid() const;
    void send(QByteArray line);
    void sendEvent(const QJsonObject &event, EventDelivery delivery = EventDelivery::Reliable,
                   const QString &key = {});
    void finish();
    void abort();

private:
    QSocketNotifier _input;
    QSocketNotifier _output;
    int _inputFlags;
    int _outputFlags;
    QByteArray _partial;
    std::deque<QByteArray> _lines;
    QHash<QString, QByteArray> _deferredEvents;
    qsizetype _offset = 0;
    qsizetype _bytes = 0;
    bool _discardLine = false;
    bool _inputClosed = false;
    bool _blocked = false;
    bool _closing = false;
    bool _aborted = false;

    void readInput();
    void parseLine();
    void writeOutput();
    void setBlocked(bool blocked);
};

} // namespace vb::ipc
