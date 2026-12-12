#pragma once

#include <QString>
#include <QStringList>
#include <QVector>

// Pure port-pairing rules for the graph editor and the monitor route.
//
// This is the native owner of a decision the QML graph used to make while
// composing `pw-link` argv: which output port may be linked to which input
// port. The rule is deliberately conservative and is unchanged from the
// JavaScript model it replaces:
//
//   * A port's channel comes from PipeWire's own `audio.channel` port
//     property when it has one, normalized so "FL" and "FrontLeft" are the
//     same channel. Only when a port carries no usable channel metadata does
//     the trailing `_TOKEN` of its name act as a documented fallback.
//   * Ports pair only on an equal channel key. A port with no channel key
//     pairs only in the unambiguous one-to-one case (exactly one port on
//     each side, neither carrying a key).
//   * Everything else is a named refusal, never a guessed link. The caller
//     shows the refusals and writes nothing for them.
//
// Grouped operations live one level up (the graph service): one visual edge
// may create several native links here, and a partial failure is reported
// per pair with rollback limited to links the failed operation created.

namespace vb::audio {

struct PortRef {
    quint32 nodeId = 0;
    quint32 portId = 0;
    QString nodeName;
    QString portName;
    // PipeWire `audio.channel` property, "" when the port has none.
    QString channel;
};

struct PortPair {
    PortRef output;
    PortRef input;
};

struct PortRefusal {
    PortRef output; // portId 0 when the refusal is about the input side
    PortRef input;  // portId 0 when the refusal is about the output side
    QString reason;
};

struct Pairing {
    QVector<PortPair> pairs;
    QVector<PortRefusal> refused;
};

// The channel key for one port: normalized explicit channel metadata first,
// the trailing name token as fallback. "" when neither says anything.
QString channelKeyFor(const PortRef &port);

// Normalize a PipeWire channel spelling ("FL", "FrontLeft", "Mono", ...) to
// the short key the pairing compares. Unknown spellings fold to their own
// lower-cased text so two identically-spelled exotic channels still meet.
QString normalizeChannel(const QString &channel);

Pairing pairPorts(const QVector<PortRef> &outputs, const QVector<PortRef> &inputs);
bool pairPossible(const QVector<PortRef> &outputs, const QVector<PortRef> &inputs);

} // namespace vb::audio
