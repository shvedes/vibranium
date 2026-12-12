// Native behavioural tests for the audio-settings backend cores: port
// pairing (the conservative rule the graph/monitor writes depend on) and
// the equalizer ladder/preset semantics ported from EqualizerModel.js.

#include "equalizer.h"
#include "pairing.h"

#include <QCoreApplication>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>

#include <cmath>
#include <cstdio>

using namespace vb::audio;
using namespace vb::audio::equalizer;

static int failures = 0;
static int checks = 0;

#define CHECK(cond, msg)                                                                                              \
    do {                                                                                                              \
        ++checks;                                                                                                     \
        if (!(cond)) {                                                                                                \
            ++failures;                                                                                               \
            std::printf("FAIL %s:%d: %s\n", __FILE__, __LINE__, msg);                                                 \
        }                                                                                                             \
    } while (0)

static PortRef port(quint32 node, quint32 id, const QString &name, const QString &channel = {})
{
    PortRef ref;
    ref.nodeId = node;
    ref.portId = id;
    ref.nodeName = QStringLiteral("node%1").arg(node);
    ref.portName = name;
    ref.channel = channel;
    return ref;
}

static QJsonArray arrayOf(const QVector<double> &values)
{
    QJsonArray out;
    for (double v : values)
        out.append(v);
    return out;
}

int main(int argc, char **argv)
{
    QCoreApplication app(argc, argv);

    // --- pairing: stereo suffixes ---
    {
        const Pairing p = pairPorts({port(1, 10, QStringLiteral("output_FL")), port(1, 11, QStringLiteral("output_FR"))},
                                    {port(2, 20, QStringLiteral("playback_FL")), port(2, 21, QStringLiteral("playback_FR"))});
        CHECK(p.pairs.size() == 2 && p.refused.isEmpty(), "stereo suffix pairing");
        CHECK(p.pairs[0].output.portId == 10 && p.pairs[0].input.portId == 20, "FL pairs FL");
        CHECK(p.pairs[1].output.portId == 11 && p.pairs[1].input.portId == 21, "FR pairs FR");
    }
    // --- pairing: explicit channel metadata beats names ---
    {
        const Pairing p = pairPorts({port(1, 10, QStringLiteral("capture_1"), QStringLiteral("FL")),
                                     port(1, 11, QStringLiteral("capture_2"), QStringLiteral("FR"))},
                                    {port(2, 20, QStringLiteral("playback_1"), QStringLiteral("FrontLeft")),
                                     port(2, 21, QStringLiteral("playback_2"), QStringLiteral("FrontRight"))});
        CHECK(p.pairs.size() == 2, "channel metadata pairing across spellings");
    }
    // --- pairing: mono solo with no keys is the unambiguous one-to-one ---
    {
        const Pairing p = pairPorts({port(1, 10, QStringLiteral("output_1"))}, {port(2, 20, QStringLiteral("input_1"))});
        CHECK(p.pairs.size() == 1 && p.refused.isEmpty(), "solo unnumbered pairing");
    }
    // --- pairing: suffix on one side only refuses, never guesses ---
    {
        const Pairing p = pairPorts({port(1, 10, QStringLiteral("output_1"))},
                                    {port(2, 20, QStringLiteral("playback_FL"))});
        CHECK(p.pairs.isEmpty() && p.refused.size() == 2, "one-sided suffix refuses both ports");
    }
    // --- pairing: missing channel refuses that port only ---
    {
        const Pairing p = pairPorts({port(1, 10, QStringLiteral("output_FL")), port(1, 11, QStringLiteral("output_FR"))},
                                    {port(2, 20, QStringLiteral("playback_FL"))});
        CHECK(p.pairs.size() == 1 && p.refused.size() == 1, "partial pairing refuses the unmatched channel");
        CHECK(!p.refused[0].reason.isEmpty(), "refusal names its reason");
    }
    CHECK(pairPossible({port(1, 10, QStringLiteral("output_FL"))}, {port(2, 20, QStringLiteral("playback_FR"))}) == false,
          "pairPossible false for disjoint channels");
    CHECK(channelKeyFor(port(1, 10, QStringLiteral("capture_82"))) == QStringLiteral("82"), "numeric suffix key");

    // --- equalizer: ladder shape ---
    CHECK(frequenciesFor(32).size() == 32 && frequenciesFor(32).first() == 16 && frequenciesFor(32).last() == 20000,
          "ISO ladder endpoints");
    CHECK(frequenciesFor(32)[3] == 31.5, "ISO ladder keeps 31.5");
    CHECK(std::abs(autoQualities(32).first() - 4.34) < 0.01, "auto Q at 32 bands");
    CHECK(flatLadder(32).size() == 32, "flat ladder size");
    CHECK(clampGain(99) == 24 && clampGain(-99) == -24 && clampGain(1.24) == 1.0 && clampGain(1.26) == 1.5,
          "gain snap and clamp");
    CHECK(clampLimiter(3) == 0 && clampLimiter(-30) == -24, "limiter range");
    CHECK(std::abs(preampLinear(0) - 1) < 1e-9 && std::abs(limiterAmplitude(-6) - 0.5011872) < 1e-6,
          "linear conversions");

    // --- equalizer: sorting repairs a shuffled ladder ---
    {
        QJsonArray bands{1.0, 2.0};
        QJsonArray freqs{200.0, 16.0};
        QJsonArray quals{4.3, 4.3};
        // Pad to a valid 32-band document with defaults elsewhere.
        for (int i = 2; i < 32; ++i) {
            bands.append(0.0);
            freqs.append(frequenciesFor(32)[i]);
            quals.append(4.34);
        }
        const Ladder sorted = sortLadder(bands, freqs, quals);
        CHECK(sorted.frequencies.first() == 16 && sorted.bands.first() == 2.0, "sortLadder orders by frequency");
        bool keptWithGain = false;
        for (int i = 0; i < sorted.frequencies.size(); ++i) {
            if (sorted.frequencies[i] == 200 && sorted.bands[i] == 1.0)
                keptWithGain = true;
        }
        CHECK(keptWithGain, "sortLadder keeps the retuned band with its gain");
    }

    // --- equalizer: preset validation (the cases that must refuse) ---
    {
        QJsonObject doc;
        doc.insert(QStringLiteral("version"), 1);
        CHECK(!parsePreset(doc).ok, "preset without bands refuses");
        doc.insert(QStringLiteral("bands"), arrayOf(flatLadder(32)));
        doc.insert(QStringLiteral("frequencies"), arrayOf(frequenciesFor(32)));
        doc.insert(QStringLiteral("qualities"), arrayOf(autoQualities(32)));
        PresetCurve curve = parsePreset(doc);
        CHECK(curve.ok && curve.ladder.bands.size() == 32, "flat preset validates");
        doc.insert(QStringLiteral("version"), 2);
        CHECK(!parsePreset(doc).ok, "unsupported version refuses");
        doc.remove(QStringLiteral("version"));
        QJsonArray bad = arrayOf(flatLadder(32));
        bad[3] = 99.0;
        doc.insert(QStringLiteral("bands"), bad);
        CHECK(!parsePreset(doc).ok, "out-of-range gain refuses");
        QJsonArray shortBands = arrayOf(flatLadder(16));
        doc.insert(QStringLiteral("bands"), shortBands);
        CHECK(!parsePreset(doc).ok, "short bands refuse");
        doc.insert(QStringLiteral("bands"), arrayOf(flatLadder(32)));
        doc.insert(QStringLiteral("limiter"), 2.0);
        CHECK(!parsePreset(doc).ok, "limiter above 0 refuses");
    }

    // --- equalizer: preset round trip is stable ---
    {
        Ladder ladder{flatLadder(32), frequenciesFor(32), autoQualities(32)};
        ladder.bands[5] = 3.5;
        const QString text = presetDocument(ladder, -3.0, 1.5);
        const PresetCurve back = parsePresetText(text);
        CHECK(back.ok, "preset document revalidates");
        CHECK(back.ladder.bands[5] == 3.5 && back.limiter == -3.0 && back.preamp == 1.5, "preset round trip values");
        CHECK(sameLadder(back.ladder, ladder), "sameLadder after round trip");
        const QJsonDocument parsed = QJsonDocument::fromJson(text.toUtf8());
        CHECK(parsed.object().value(QStringLiteral("version")).toInt() == 1, "preset version is 1");
    }

    // --- equalizer: names and favorites ---
    CHECK(presetId(QStringLiteral("  My Preset.json ")) == QStringLiteral("My Preset"), "presetId trims suffix");
    CHECK(presetId(QStringLiteral("../evil")).isEmpty(), "presetId refuses separators");
    CHECK(presetId(QStringLiteral(".hidden")).isEmpty(), "presetId refuses leading dot");
    CHECK(presetFromFileName(QStringLiteral("Rock.json")) == QStringLiteral("Rock"), "presetFromFileName");
    CHECK(presetFromFileName(QStringLiteral("notes.txt")).isEmpty(), "presetFromFileName refuses non-json");
    {
        QJsonArray favs{QStringLiteral("b"), QStringLiteral("A"), QStringLiteral("b"), 3.0};
        const QStringList normalized = normalizeFavorites(favs);
        CHECK(normalized.size() == 2 && normalized[0] == QStringLiteral("A"), "favorites dedupe and sort");
    }

    // --- equalizer: chain config shape ---
    {
        Ladder ladder{flatLadder(32), frequenciesFor(32), autoQualities(32)};
        ladder.bands[0] = 2.0;
        const QString enabled = chainConfig(QStringLiteral("alsa_output.test"), ladder, true, -6.0, 0.0);
        CHECK(enabled.contains(QStringLiteral("name = b0L")) && enabled.contains(QStringLiteral("label = clamp"))
                  && enabled.contains(QStringLiteral("label = linear")),
              "chain config carries biquads, clamp and linear stages");
        CHECK(enabled.contains(QStringLiteral("vibranium_eq")) && enabled.contains(QStringLiteral("alsa_output.test")),
              "chain config names the sink and target");
        CHECK(!enabled.contains(QStringLiteral("filter.smart.disabled")), "enabled chain has no disabled marker");
        const QString disabled = chainConfig(QStringLiteral("alsa_output.test"), ladder, false, 0.0, 0.0);
        CHECK(disabled.contains(QStringLiteral("filter.smart.disabled = true")), "disabled chain bakes the power off");
        CHECK(enabled.contains(QStringLiteral("\"Gain\" = 2.00")), "chain config bakes band gain");
        CHECK(enabled.contains(QStringLiteral("\"Max\" = 0.501187")), "chain config bakes limiter ceiling");
    }

    // --- equalizer: resample keeps the shape ---
    {
        const QVector<double> out = resample(arrayOf(flatLadder(32)), 10);
        CHECK(out.size() == 10, "resample to 10 bands");
    }

    std::printf("%d checks, %d failures\n", checks, failures);
    return failures == 0 ? 0 : 1;
}
