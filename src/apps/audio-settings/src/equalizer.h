#pragma once

#include <QJsonArray>
#include <QJsonObject>
#include <QString>
#include <QStringList>
#include <QVector>

// The equalizer's authoritative ladder mathematics, preset validation and
// filter-chain configuration, ported from EqualizerModel.js with its
// semantics preserved exactly: the 32-band ISO ladder, half-decibel gain
// snapping, per-band centre/Q retuning with ladder sorting, the hard-clamp
// limiter amplitude and the linear preamp, version-1 preset documents, and
// the PipeWire filter-chain config the resident service starts from.
//
// The JavaScript model remains the presentation vocabulary (labels under the
// plot); every value that reaches a file, a preset or the live node is
// normalized here, once. There is deliberately no second copy of this math.

namespace vb::audio::equalizer {

inline constexpr int defaultCount = 32;
inline constexpr int minCount = 4;
inline constexpr int maxCount = 32;
inline constexpr double lowFrequency = 16.0;
inline constexpr double highFrequency = 20000.0;
inline constexpr double minQ = 0.2;
inline constexpr double maxQ = 10.0;
inline constexpr double minimum = -24.0;
inline constexpr double maximum = 24.0;
inline constexpr double step = 0.5;
inline constexpr double limiterMinimum = -24.0;
inline constexpr double limiterMaximum = 0.0;
inline constexpr int presetVersion = 1;
inline constexpr qsizetype presetMaxNameLength = 64;

struct Ladder {
    QVector<double> bands;
    QVector<double> frequencies;
    QVector<double> qualities;
};

bool isCount(double value);
QVector<double> frequenciesFor(int count);
QVector<double> flatLadder(int count);
QVector<double> autoQualities(int count);
double bandQ(int count);
double clampGain(double value);
double clampPreamp(double value);
double clampLimiter(double value);
double clampFrequency(double value);
double clampQuality(double value);
double preampLinear(double value);
double limiterAmplitude(double value);

QVector<double> normalizeBands(const QJsonArray &value, int requested);
QVector<double> normalizeFrequencies(const QJsonArray &value, int requested);
QVector<double> normalizeQualities(const QJsonArray &value, int requested);
Ladder sortLadder(const QJsonArray &bands, const QJsonArray &frequencies, const QJsonArray &qualities);
Ladder sortLadder(const Ladder &ladder);
bool sameLadder(const Ladder &a, const Ladder &b);
QVector<double> resample(const QJsonArray &gains, int toCount);

struct PresetCurve {
    bool ok = false;
    QString reason;
    double limiter = 0;
    double preamp = 0;
    Ladder ladder;
};

// Validate a whole preset document (version 1). A missing/short array is an
// incomplete document, never padded: half of another topology must not be
// silently repaired into this one.
PresetCurve parsePreset(const QJsonObject &document);
PresetCurve parsePresetText(const QString &text);
QString presetDocument(const Ladder &ladder, double limiter, double preamp);

QString presetId(const QString &value);
QString presetFileName(const QString &value);
QString presetFromFileName(const QString &value);
QStringList normalizeFavorites(const QJsonArray &value);

// The filter-chain config text, byte-compatible with the shape the service
// has always run: two chains (one per channel) of peaking biquads, a hard
// clamp per channel after the biquads, then one linear preamp stage. The
// capture node is the WirePlumber smart filter the shell treats as its tap.
QString chainConfig(const QString &output, const Ladder &ladder, bool enabled,
                    double limiter, double preamp);

// JSON shapes shared with the frontend facade.
QJsonObject ladderJson(const Ladder &ladder);
Ladder ladderFromJson(const QJsonObject &object);

} // namespace vb::audio::equalizer
