#include "equalizer.h"

#include <QJsonDocument>

#include <algorithm>
#include <cmath>

namespace vb::audio::equalizer {

namespace {

constexpr double isoFrequencies[] = {
    16, 20, 25, 31.5, 40, 50, 63, 80, 100, 125, 160, 200, 250, 315, 400, 500,
    630, 800, 1000, 1250, 1600, 2000, 2500, 3150, 4000, 5000, 6300, 8000,
    10000, 12500, 16000, 20000,
};

int totalFor(int requested, qsizetype storedLength = -1)
{
    if (isCount(requested))
        return requested;
    if (storedLength >= 0 && isCount(double(storedLength)))
        return int(storedLength);
    return defaultCount;
}

double roundedFrequency(double f)
{
    if (f < 100)
        return std::round(f * 10) / 10;
    if (f < 1000)
        return std::round(f);
    return std::round(f / 10) * 10;
}

double snap(double value, double lo, double hi, double quantum, double fallback)
{
    if (!std::isfinite(value))
        return fallback;
    const double bounded = std::clamp(value, lo, hi);
    return std::round(bounded / quantum) * quantum;
}

QVector<double> numbersFrom(const QJsonArray &array)
{
    QVector<double> out;
    out.reserve(array.size());
    for (const QJsonValue &value : array)
        out.push_back(value.toDouble(std::nan("")));
    return out;
}

PresetCurve presetError(const QString &reason)
{
    PresetCurve curve;
    curve.reason = reason;
    return curve;
}

QJsonArray toArray(const QVector<double> &values)
{
    QJsonArray out;
    for (double v : values)
        out.append(v);
    return out;
}

} // namespace

bool isCount(double value)
{
    return std::isfinite(value) && value == std::round(value) && value >= minCount && value <= maxCount;
}

QVector<double> frequenciesFor(int count)
{
    const int total = totalFor(count);
    QVector<double> out;
    if (total == 32) {
        for (double f : isoFrequencies)
            out.append(f);
        return out;
    }
    if (total == 31) {
        for (int i = 1; i < 32; ++i)
            out.append(isoFrequencies[i]);
        return out;
    }
    const double ratio = std::pow(highFrequency / lowFrequency, 1.0 / (total - 1));
    for (int i = 0; i < total; ++i)
        out.append(roundedFrequency(lowFrequency * std::pow(ratio, i)));
    out[0] = lowFrequency;
    out[total - 1] = highFrequency;
    return out;
}

QVector<double> flatLadder(int count)
{
    return QVector<double>(totalFor(count), 0.0);
}

double bandQ(int count)
{
    const int total = totalFor(count);
    if (total < 2)
        return 4.3;
    const double ratio = std::pow(highFrequency / lowFrequency, 1.0 / (total - 1));
    return std::sqrt(ratio) / (ratio - 1);
}

QVector<double> autoQualities(int count)
{
    const int total = totalFor(count);
    const double q = std::round(bandQ(total) * 100) / 100;
    return QVector<double>(total, q);
}

double clampGain(double value)
{
    return snap(value, minimum, maximum, step, 0);
}

double clampPreamp(double value)
{
    return snap(value, minimum, maximum, step, 0);
}

double clampLimiter(double value)
{
    return snap(value, limiterMinimum, limiterMaximum, step, 0);
}

double clampFrequency(double value)
{
    if (!std::isfinite(value))
        return lowFrequency;
    return std::round(std::clamp(value, lowFrequency, highFrequency) * 100) / 100;
}

double clampQuality(double value)
{
    if (!std::isfinite(value))
        return std::round(bandQ(defaultCount) * 100) / 100;
    return std::round(std::clamp(value, minQ, maxQ) * 100) / 100;
}

double preampLinear(double value)
{
    return std::pow(10.0, clampPreamp(value) / 20.0);
}

double limiterAmplitude(double value)
{
    return std::pow(10.0, clampLimiter(value) / 20.0);
}

QVector<double> normalizeBands(const QJsonArray &value, int requested)
{
    const int total = totalFor(requested, value.size());
    QVector<double> out(total, 0.0);
    const qsizetype n = std::min<qsizetype>(total, value.size());
    for (qsizetype i = 0; i < n; ++i)
        out[i] = clampGain(value[i].toDouble(std::nan("")));
    return out;
}

QVector<double> normalizeFrequencies(const QJsonArray &value, int requested)
{
    const int total = totalFor(requested);
    const QVector<double> defaults = frequenciesFor(total);
    if (value.size() != total)
        return defaults;
    QVector<double> out;
    out.reserve(total);
    for (int i = 0; i < total; ++i) {
        const double f = value[i].toDouble(std::nan(""));
        out.append(std::isfinite(f) && f > 0 ? clampFrequency(f) : defaults[i]);
    }
    return out;
}

QVector<double> normalizeQualities(const QJsonArray &value, int requested)
{
    const int total = totalFor(requested);
    const double fallback = std::round(bandQ(total) * 100) / 100;
    QVector<double> out(total, fallback);
    if (value.size() != total)
        return out;
    for (int i = 0; i < total; ++i) {
        const double q = value[i].toDouble(std::nan(""));
        if (std::isfinite(q) && q > 0)
            out[i] = clampQuality(q);
    }
    return out;
}

Ladder sortLadder(const QJsonArray &bandArray, const QJsonArray &frequencyArray, const QJsonArray &qualityArray)
{
    const QVector<double> bands = normalizeBands(bandArray, -1);
    const int total = int(bands.size());
    const QVector<double> freqs = normalizeFrequencies(frequencyArray, total);
    const QVector<double> qualities = normalizeQualities(qualityArray, total);

    QVector<int> order(total);
    for (int i = 0; i < total; ++i)
        order[i] = i;
    std::stable_sort(order.begin(), order.end(), [&](int a, int b) {
        if (freqs[a] != freqs[b])
            return freqs[a] < freqs[b];
        return a < b;
    });

    Ladder out;
    for (int at : order) {
        out.bands.append(bands[at]);
        out.frequencies.append(freqs[at]);
        out.qualities.append(qualities[at]);
    }
    return out;
}

Ladder sortLadder(const Ladder &ladder)
{
    const QJsonArray bands = toArray(ladder.bands);
    const QJsonArray freqs = toArray(ladder.frequencies);
    const QJsonArray quals = toArray(ladder.qualities);
    return sortLadder(bands, freqs, quals);
}

bool sameLadder(const Ladder &aRaw, const Ladder &bRaw)
{
    const Ladder a = sortLadder(aRaw);
    const Ladder b = sortLadder(bRaw);
    if (a.bands.size() != b.bands.size())
        return false;
    for (qsizetype i = 0; i < a.bands.size(); ++i) {
        if (std::abs(a.bands[i] - b.bands[i]) >= 0.001
            || std::abs(a.frequencies[i] - b.frequencies[i]) >= 0.001
            || std::abs(a.qualities[i] - b.qualities[i]) >= 0.001)
            return false;
    }
    return true;
}

QVector<double> resample(const QJsonArray &gains, int toCount)
{
    const int total = totalFor(toCount);
    const QVector<double> source = normalizeBands(gains, defaultCount);
    if (int(source.size()) == total)
        return source;
    QVector<double> out;
    for (int i = 0; i < total; ++i) {
        const double pos = double(i) / double(total - 1) * double(source.size() - 1);
        const int lo = int(std::floor(pos));
        const int hi = std::min(int(source.size()) - 1, lo + 1);
        const double t = pos - lo;
        out.append(clampGain(source[lo] * (1 - t) + source[hi] * t));
    }
    return out;
}

PresetCurve parsePreset(const QJsonObject &document)
{
    if (document.contains(QStringLiteral("version"))) {
        const QJsonValue version = document.value(QStringLiteral("version"));
        if (!version.isDouble() || int(version.toDouble()) != presetVersion
            || version.toDouble() != presetVersion)
            return presetError(QStringLiteral("unsupported version"));
    }
    const QJsonArray bands = document.value(QStringLiteral("bands")).toArray();
    const QJsonArray frequencies = document.value(QStringLiteral("frequencies")).toArray();
    const QJsonArray qualities = document.value(QStringLiteral("qualities")).toArray();
    if (!document.value(QStringLiteral("bands")).isArray())
        return presetError(QStringLiteral("missing bands"));
    if (!document.value(QStringLiteral("frequencies")).isArray())
        return presetError(QStringLiteral("missing frequencies"));
    if (!document.value(QStringLiteral("qualities")).isArray())
        return presetError(QStringLiteral("missing qualities"));
    if (bands.size() != defaultCount || frequencies.size() != defaultCount || qualities.size() != defaultCount)
        return presetError(QStringLiteral("needs exactly %1 bands").arg(defaultCount));

    double limiter = 0;
    if (document.contains(QStringLiteral("limiter"))) {
        const QJsonValue v = document.value(QStringLiteral("limiter"));
        if (!v.isDouble() || !std::isfinite(v.toDouble()) || v.toDouble() < limiterMinimum || v.toDouble() > limiterMaximum)
            return presetError(QStringLiteral("limiter is out of range"));
        limiter = v.toDouble();
    }
    double preamp = 0;
    if (document.contains(QStringLiteral("preamp"))) {
        const QJsonValue v = document.value(QStringLiteral("preamp"));
        if (!v.isDouble() || !std::isfinite(v.toDouble()) || v.toDouble() < minimum || v.toDouble() > maximum)
            return presetError(QStringLiteral("preamp is out of range"));
        preamp = v.toDouble();
    }
    for (int i = 0; i < defaultCount; ++i) {
        const QJsonValue gain = bands[i];
        if (!gain.isDouble() || !std::isfinite(gain.toDouble()) || gain.toDouble() < minimum || gain.toDouble() > maximum)
            return presetError(QStringLiteral("band %1 gain is out of range").arg(i + 1));
        const QJsonValue frequency = frequencies[i];
        if (!frequency.isDouble() || !std::isfinite(frequency.toDouble()) || frequency.toDouble() < lowFrequency || frequency.toDouble() > highFrequency)
            return presetError(QStringLiteral("band %1 frequency is out of range").arg(i + 1));
        const QJsonValue quality = qualities[i];
        if (!quality.isDouble() || !std::isfinite(quality.toDouble()) || quality.toDouble() < minQ || quality.toDouble() > maxQ)
            return presetError(QStringLiteral("band %1 Q is out of range").arg(i + 1));
    }

    PresetCurve curve;
    curve.ok = true;
    curve.limiter = clampLimiter(limiter);
    curve.preamp = clampPreamp(preamp);
    curve.ladder = sortLadder(bands, frequencies, qualities);
    return curve;
}

PresetCurve parsePresetText(const QString &text)
{
    const QJsonDocument doc = QJsonDocument::fromJson(text.toUtf8());
    if (doc.isNull() || !doc.isObject())
        return presetError(QStringLiteral("not valid JSON"));
    return parsePreset(doc.object());
}

QString presetDocument(const Ladder &ladderRaw, double limiter, double preamp)
{
    const Ladder ladder = sortLadder(ladderRaw);
    QJsonObject doc;
    doc.insert(QStringLiteral("version"), presetVersion);
    doc.insert(QStringLiteral("limiter"), clampLimiter(limiter));
    doc.insert(QStringLiteral("preamp"), clampPreamp(preamp));
    doc.insert(QStringLiteral("bands"), toArray(ladder.bands));
    doc.insert(QStringLiteral("frequencies"), toArray(ladder.frequencies));
    doc.insert(QStringLiteral("qualities"), toArray(ladder.qualities));
    return QString::fromUtf8(QJsonDocument(doc).toJson(QJsonDocument::Indented)) + QLatin1Char('\n');
}

QString presetId(const QString &value)
{
    QString name = value.trimmed();
    if (name.endsWith(QStringLiteral(".json"), Qt::CaseInsensitive))
        name = name.left(name.size() - 5).trimmed();
    if (name.isEmpty() || name == QLatin1String(".") || name == QLatin1String("..") || name.startsWith(QLatin1Char('.')))
        return {};
    if (name.size() > presetMaxNameLength)
        return {};
    for (const QChar ch : name) {
        if (ch == QLatin1Char('/') || ch == QLatin1Char('\\') || ch.unicode() < 0x20 || ch.unicode() == 0x7f)
            return {};
    }
    return name;
}

QString presetFileName(const QString &value)
{
    const QString id = presetId(value);
    return id.isEmpty() ? QString{} : id + QStringLiteral(".json");
}

QString presetFromFileName(const QString &value)
{
    if (!value.endsWith(QStringLiteral(".json"), Qt::CaseInsensitive))
        return {};
    return presetId(value.left(value.size() - 5));
}

QStringList normalizeFavorites(const QJsonArray &value)
{
    QStringList out;
    for (const QJsonValue &entry : value) {
        if (!entry.isString())
            continue;
        const QString id = presetId(entry.toString());
        if (!id.isEmpty() && !out.contains(id))
            out.append(id);
    }
    out.sort(Qt::CaseInsensitive);
    // The JavaScript contract sorts with localeCompare; case-insensitive
    // ordering matches for the ASCII stems preset names are in practice.
    return out;
}

QString chainConfig(const QString &output, const Ladder &ladderRaw, bool enabled, double limiter, double preamp)
{
    const Ladder ladder = sortLadder(ladderRaw);
    const int total = int(ladder.bands.size());
    const double ceiling = std::round(limiterAmplitude(limiter) * 1e6) / 1e6;
    const double preampValue = std::round(preampLinear(preamp) * 1e6) / 1e6;

    QStringList nodes;
    QStringList links;
    QStringList inputs;
    QStringList outputs;
    for (int c = 0; c < 2; ++c) {
        const QString side = c == 0 ? QStringLiteral("L") : QStringLiteral("R");
        for (int i = 0; i < total; ++i) {
            nodes.append(QStringLiteral("            { type = builtin name = b%1%2 label = bq_peaking control = { \"Freq\" = %3 \"Q\" = %4 \"Gain\" = %5 } }")
                             .arg(i)
                             .arg(side)
                             .arg(ladder.frequencies[i])
                             .arg(QString::number(ladder.qualities[i], 'f', 2))
                             .arg(QString::number(ladder.bands[i], 'f', 2)));
            if (i > 0)
                links.append(QStringLiteral("            { output = \"b%1%2:Out\" input = \"b%3%2:In\" }")
                                 .arg(i - 1)
                                 .arg(side)
                                 .arg(i));
        }
        nodes.append(QStringLiteral("            { type = builtin name = l%1 label = clamp control = { \"Min\" = %2 \"Max\" = %3 } }")
                         .arg(side)
                         .arg(-ceiling)
                         .arg(ceiling));
        nodes.append(QStringLiteral("            { type = builtin name = p%1 label = linear control = { \"Mult\" = %2 } }")
                         .arg(side)
                         .arg(preampValue));
        if (total > 0)
            links.append(QStringLiteral("            { output = \"b%1%2:Out\" input = \"l%2:In\" }").arg(total - 1).arg(side));
        links.append(QStringLiteral("            { output = \"l%1:Out\" input = \"p%1:In\" }").arg(side));
        inputs.append(QStringLiteral("\"b0%1:In\"").arg(side));
        outputs.append(QStringLiteral("\"p%1:Out\"").arg(side));
    }

    const QByteArray quoted = QJsonDocument(QJsonArray{output}).toJson(QJsonDocument::Compact);
    const QString target = QString::fromUtf8(quoted.mid(1, quoted.size() - 2));
    QStringList lines = {
        QStringLiteral("context.properties = { log.level = 0 }"),
        QStringLiteral("context.spa-libs = {"),
        QStringLiteral("    audio.convert.* = audioconvert/libspa-audioconvert"),
        QStringLiteral("    support.*       = support/libspa-support"),
        QStringLiteral("}"),
        QStringLiteral("context.modules = ["),
        QStringLiteral("    { name = libpipewire-module-rt flags = [ ifexists nofail ] },"),
        QStringLiteral("    { name = libpipewire-module-protocol-native },"),
        QStringLiteral("    { name = libpipewire-module-client-node },"),
        QStringLiteral("    { name = libpipewire-module-adapter },"),
        QStringLiteral("    { name = libpipewire-module-filter-chain"),
        QStringLiteral("      args = {"),
        QStringLiteral("        node.description = \"Vibranium Equalizer\""),
        QStringLiteral("        media.name = \"Vibranium Equalizer\""),
        QStringLiteral("        filter.graph = {"),
        QStringLiteral("          nodes = ["),
        nodes.join(QStringLiteral(",\n")),
        QStringLiteral("          ]"),
        QStringLiteral("          links = ["),
        links.join(QStringLiteral(",\n")),
        QStringLiteral("          ]"),
        QStringLiteral("          inputs = [ ") + inputs.join(QLatin1Char(' ')) + QStringLiteral(" ]"),
        QStringLiteral("          outputs = [ ") + outputs.join(QLatin1Char(' ')) + QStringLiteral(" ]"),
        QStringLiteral("        }"),
        QStringLiteral("        capture.props = {"),
        QStringLiteral("          node.name = \"vibranium_eq\""),
        QStringLiteral("          node.description = \"Vibranium Equalizer\""),
        QStringLiteral("          media.class = Audio/Sink"),
        QStringLiteral("          audio.channels = 2"),
        QStringLiteral("          audio.position = [ FL FR ]"),
        QStringLiteral("          priority.session = -1"),
        QStringLiteral("          filter.smart = true"),
        QStringLiteral("          filter.smart.name = \"vibranium_eq\""),
        QStringLiteral("          filter.smart.targetable = false"),
        QStringLiteral("          filter.smart.target = { node.name = ") + target + QStringLiteral(" }"),
        QStringLiteral("          filter.smart.limiter = true"),
        QStringLiteral("          filter.smart.preamp = true"),
    };
    if (!enabled)
        lines.append(QStringLiteral("          filter.smart.disabled = true"));
    lines.append(QStringLiteral("        }"));
    lines.append(QStringLiteral("        playback.props = {"));
    lines.append(QStringLiteral("          node.name = \"vibranium_eq_output\""));
    lines.append(QStringLiteral("          node.passive = true"));
    lines.append(QStringLiteral("          audio.channels = 2"));
    lines.append(QStringLiteral("          audio.position = [ FL FR ]"));
    lines.append(QStringLiteral("        }"));
    lines.append(QStringLiteral("      }"));
    lines.append(QStringLiteral("    }"));
    lines.append(QStringLiteral("]"));
    lines.append(QString{});
    return lines.join(QLatin1Char('\n'));
}

QJsonObject ladderJson(const Ladder &ladder)
{
    QJsonObject out;
    out.insert(QStringLiteral("bands"), toArray(ladder.bands));
    out.insert(QStringLiteral("frequencies"), toArray(ladder.frequencies));
    out.insert(QStringLiteral("qualities"), toArray(ladder.qualities));
    return out;
}

Ladder ladderFromJson(const QJsonObject &object)
{
    Ladder ladder;
    ladder.bands = numbersFrom(object.value(QStringLiteral("bands")).toArray());
    ladder.frequencies = numbersFrom(object.value(QStringLiteral("frequencies")).toArray());
    ladder.qualities = numbersFrom(object.value(QStringLiteral("qualities")).toArray());
    return sortLadder(ladder);
}

} // namespace vb::audio::equalizer
