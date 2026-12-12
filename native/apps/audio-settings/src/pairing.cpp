#include "pairing.h"

#include <QRegularExpression>

#include <algorithm>

namespace vb::audio {

namespace {

const QRegularExpression &channelSuffix()
{
    static const QRegularExpression re(QStringLiteral("_([A-Za-z0-9]{1,4})$"));
    return re;
}

QString trimmed(const QString &s)
{
    return s.trimmed();
}

} // namespace

QString normalizeChannel(const QString &channel)
{
    const QString raw = trimmed(channel);
    if (raw.isEmpty())
        return {};
    // Compact spellings fold the long SPA names onto the short port keys so
    // metadata and the name fallback agree about one channel.
    const QString compact = raw.toLower();
    static const struct {
        const char *longName;
        const char *key;
    } table[] = {
        {"frontleft", "fl"}, {"frontright", "fr"}, {"frontcenter", "fc"},
        {"frontleftcenter", "flc"}, {"frontrightcenter", "frc"},
        {"frontleftwide", "flw"}, {"frontrightwide", "frw"},
        {"frontcenterhigh", "fch"}, {"frontlefthigh", "flh"},
        {"frontrighthigh", "frh"}, {"lowfrequencyeffects", "lfe"},
        {"lowfrequencyeffects2", "lfe2"}, {"lowfrequencyeffectsleft", "lfel"},
        {"lowfrequencyeffectsright", "lfer"}, {"sideleft", "sl"},
        {"sideright", "sr"}, {"rearcenter", "rc"}, {"rearleft", "rl"},
        {"rearright", "rr"}, {"rearleftcenter", "rlc"},
        {"rearrightcenter", "rrc"}, {"topcenter", "tc"},
        {"topfrontcenter", "tfc"}, {"topfrontleft", "tfl"},
        {"topfrontright", "tfr"}, {"topsideleft", "tsl"},
        {"topsideright", "tsr"}, {"toprearcenter", "trc"},
        {"toprearleft", "trl"}, {"toprearright", "trr"},
        {"bottomcenter", "bc"}, {"bottomleftcenter", "blc"},
        {"bottomrightcenter", "brc"}, {"mono", "mono"},
    };
    for (const auto &row : table) {
        if (compact == QLatin1String(row.longName))
            return QLatin1String(row.key);
    }
    return compact;
}

QString channelKeyFor(const PortRef &port)
{
    const QString explicitChannel = normalizeChannel(port.channel);
    if (!explicitChannel.isEmpty())
        return explicitChannel;
    const QRegularExpressionMatch match = channelSuffix().match(trimmed(port.portName));
    if (!match.hasMatch())
        return {};
    return match.captured(1).toLower();
}

Pairing pairPorts(const QVector<PortRef> &outputs, const QVector<PortRef> &inputs)
{
    Pairing result;
    QVector<bool> usedInput(inputs.size(), false);
    const bool solo = outputs.size() == 1 && inputs.size() == 1
        && channelKeyFor(outputs[0]).isEmpty() && channelKeyFor(inputs[0]).isEmpty();

    for (const PortRef &out : outputs) {
        const QString key = channelKeyFor(out);
        if (key.isEmpty()) {
            if (solo) {
                result.pairs.push_back({out, inputs[0]});
                usedInput[0] = true;
                continue;
            }
            PortRefusal refusal;
            refusal.output = out;
            if (inputs.size() == 1) {
                const QString only = channelKeyFor(inputs[0]);
                refusal.reason = !only.isEmpty()
                    ? QStringLiteral("no channel suffix, and the one input port is named _%1")
                          .arg(only.toUpper())
                    : QStringLiteral("no channel suffix, and no named input port to pair it with");
            } else {
                refusal.reason = QStringLiteral("no channel suffix, and no unnumbered input port to pair it with");
            }
            result.refused.push_back(std::move(refusal));
            continue;
        }
        int matched = 0;
        for (qsizetype j = 0; j < inputs.size(); ++j) {
            if (usedInput[j] || channelKeyFor(inputs[j]) != key)
                continue;
            result.pairs.push_back({out, inputs[j]});
            usedInput[j] = true;
            ++matched;
        }
        if (matched == 0) {
            PortRefusal refusal;
            refusal.output = out;
            refusal.reason = QStringLiteral("no input port ending in _%1").arg(key.toUpper());
            result.refused.push_back(std::move(refusal));
        }
    }

    for (qsizetype j = 0; j < inputs.size(); ++j) {
        if (usedInput[j])
            continue;
        PortRefusal refusal;
        refusal.input = inputs[j];
        const QString key = channelKeyFor(inputs[j]);
        refusal.reason = key.isEmpty()
            ? QStringLiteral("no unnumbered output port to pair it with")
            : QStringLiteral("no output port ending in _%1").arg(key.toUpper());
        result.refused.push_back(std::move(refusal));
    }
    return result;
}

bool pairPossible(const QVector<PortRef> &outputs, const QVector<PortRef> &inputs)
{
    if (outputs.isEmpty() || inputs.isEmpty())
        return false;
    if (outputs.size() == 1 && inputs.size() == 1
        && channelKeyFor(outputs[0]).isEmpty() && channelKeyFor(inputs[0]).isEmpty())
        return true;
    QStringList wanted;
    for (const PortRef &out : outputs) {
        const QString key = channelKeyFor(out);
        if (!key.isEmpty())
            wanted.append(key);
    }
    for (const PortRef &in : inputs) {
        const QString key = channelKeyFor(in);
        if (!key.isEmpty() && wanted.contains(key))
            return true;
    }
    return false;
}

} // namespace vb::audio
