#include "shell_pick.h"

#include <vb/cli/shellclient.h>

#include <QDir>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QJsonValue>

#include <algorithm>
#include <climits>
#include <cmath>
#include <functional>
#include <string>

namespace vb {

namespace {

QString shellSocketPath()
{
    QString runtime = qEnvironmentVariable("VIBRANIUM_RUNTIME").trimmed();
    if (runtime.isEmpty()) {
        const QString xdg = qEnvironmentVariable("XDG_RUNTIME_DIR").trimmed();
        if (xdg.isEmpty())
            return {};
        runtime = QDir(xdg).filePath(QStringLiteral("vibranium"));
    }
    if (!QDir::isAbsolutePath(runtime))
        return {};
    return QDir(runtime).filePath(QStringLiteral("shell.sock"));
}

int remainingMs(qint64 deadline)
{
    const qint64 left = deadline - monotonicMs();
    if (left <= 0)
        return 0;
    return left > INT_MAX ? INT_MAX : static_cast<int>(left);
}

QString timeoutDetail(int timeoutMs)
{
    return QStringLiteral("shell pick timed out after %1 s")
        .arg(timeoutMs / 1000.0, 0, 'f', 1);
}

QString errorText(const QJsonObject &error)
{
    const QString message = oneLine(error.value(QStringLiteral("message")).toString().trimmed());
    if (!message.isEmpty())
        return message;
    const QString code = oneLine(error.value(QStringLiteral("code")).toString().trimmed());
    return code.isEmpty() ? QStringLiteral("shell pick failed") : code;
}

bool jsonFiniteNumber(const QJsonObject &object, const QString &key)
{
    const QJsonValue value = object.value(key);
    if (!value.isDouble())
        return false;
    const double number = value.toDouble();
    return std::isfinite(number) && number >= -9.0e15 && number <= 9.0e15;
}

// Rounds a reply rectangle's edges independently (left/top and
// right/bottom), so fractional shell coordinates collapse to a
// deterministic integer rect.
bool replyRect(const QJsonObject &object, Rect *out)
{
    if (!jsonFiniteNumber(object, QStringLiteral("x"))
        || !jsonFiniteNumber(object, QStringLiteral("y"))
        || !jsonFiniteNumber(object, QStringLiteral("w"))
        || !jsonFiniteNumber(object, QStringLiteral("h")))
        return false;
    const double rawX = object.value(QStringLiteral("x")).toDouble();
    const double rawY = object.value(QStringLiteral("y")).toDouble();
    const double rawW = object.value(QStringLiteral("w")).toDouble();
    const double rawH = object.value(QStringLiteral("h")).toDouble();
    const qint64 left = static_cast<qint64>(std::llround(rawX));
    const qint64 top = static_cast<qint64>(std::llround(rawY));
    const qint64 right = static_cast<qint64>(std::llround(rawX + rawW));
    const qint64 bottom = static_cast<qint64>(std::llround(rawY + rawH));
    if (left < 0 || top < 0 || right <= left || bottom <= top || right > INT_MAX
        || bottom > INT_MAX)
        return false;
    *out = Rect{static_cast<int>(left), static_cast<int>(top), static_cast<int>(right - left),
                static_cast<int>(bottom - top)};
    return true;
}

} // namespace

ShellPickOutcome runShellPick(const QStringList &words, int timeoutMs)
{
    ShellPickOutcome outcome;
    const QString socketPath = shellSocketPath();
    if (socketPath.isEmpty()) {
        outcome.status = ShellPickStatus::Unavailable;
        outcome.detail = QStringLiteral(
            "cannot locate the shell socket (VIBRANIUM_RUNTIME/XDG_RUNTIME_DIR is unset or relative)");
        return outcome;
    }

    const qint64 deadline = monotonicMs() + std::max(0, timeoutMs);
    if (remainingMs(deadline) <= 0) {
        outcome.status = ShellPickStatus::Error;
        outcome.detail = timeoutDetail(timeoutMs);
        return outcome;
    }

    vb::cli::ShellClient client(socketPath.toStdString());
    std::string transportError;
    if (!client.connect(remainingMs(deadline), &transportError)) {
        if (transportError == "timeout") {
            outcome.status = ShellPickStatus::Error;
            outcome.detail = timeoutDetail(timeoutMs);
        } else {
            outcome.status = ShellPickStatus::Unavailable;
            outcome.detail = QStringLiteral("cannot connect to the shell socket: %1")
                                 .arg(oneLine(QString::fromStdString(transportError)));
        }
        return outcome;
    }
    if (!client.hello("vb-core-screenshot", remainingMs(deadline), &transportError)) {
        client.cancel();
        outcome.status = ShellPickStatus::Error;
        outcome.detail = transportError == "timeout"
            ? timeoutDetail(timeoutMs)
            : QStringLiteral("shell socket hello failed: %1")
                  .arg(oneLine(QString::fromStdString(transportError)));
        return outcome;
    }

    QJsonArray argv;
    argv.push_back(QStringLiteral("tools"));
    argv.push_back(QStringLiteral("picker"));
    argv.push_back(QStringLiteral("pick"));
    for (const QString &word : words)
        argv.push_back(word);
    QJsonObject request;
    request.insert(QStringLiteral("v"), 1);
    request.insert(QStringLiteral("kind"), QStringLiteral("call"));
    request.insert(QStringLiteral("argv"), argv);
    request.insert(QStringLiteral("literalFrom"), QJsonValue::Null);
    const QString body = QStringLiteral("v1:")
        + QString::fromUtf8(QJsonDocument(request).toJson(QJsonDocument::Compact));

    const std::function<void(std::string_view)> onProgress = [](std::string_view) {};
    std::string finalReply;
    if (!client.request("call", body.toStdString(), remainingMs(deadline), onProgress,
                        &finalReply, &transportError)) {
        // Closing the connection cancels the pending picker visit in the
        // shell; no separate stop call is sent.
        client.cancel();
        outcome.status = ShellPickStatus::Error;
        outcome.detail = transportError == "timeout"
            ? timeoutDetail(timeoutMs)
            : QStringLiteral("shell pick request failed: %1")
                  .arg(oneLine(QString::fromStdString(transportError)));
        return outcome;
    }

    if (finalReply.rfind("v1:", 0) != 0) {
        outcome.status = ShellPickStatus::Error;
        outcome.detail = QStringLiteral("shell pick reply is not a v1 envelope");
        return outcome;
    }
    const QByteArray jsonBytes = QByteArray::fromStdString(finalReply.substr(3));
    const QJsonDocument doc = QJsonDocument::fromJson(jsonBytes);
    if (!doc.isObject()) {
        outcome.status = ShellPickStatus::Error;
        outcome.detail = QStringLiteral("shell pick succeeded but the reply is not a JSON object: %1")
                             .arg(oneLine(QString::fromUtf8(jsonBytes)));
        return outcome;
    }
    const QJsonObject reply = doc.object();
    if (!reply.value(QStringLiteral("ok")).isBool()) {
        outcome.status = ShellPickStatus::Error;
        outcome.detail = QStringLiteral("shell pick reply has no ok verdict");
        return outcome;
    }

    if (!reply.value(QStringLiteral("ok")).toBool()) {
        const QJsonValue errorValue = reply.value(QStringLiteral("error"));
        if (!errorValue.isObject()) {
            outcome.status = ShellPickStatus::Error;
            outcome.detail = QStringLiteral("shell pick failed without an error object");
            return outcome;
        }
        const QJsonObject error = errorValue.toObject();
        const QString code = error.value(QStringLiteral("code")).toString();
        if (code.isEmpty()) {
            outcome.status = ShellPickStatus::Error;
            outcome.detail = QStringLiteral("shell pick error carries no code");
            return outcome;
        }
        const QString detail = errorText(error);
        if (code == QLatin1String("cancelled")) {
            outcome.status = ShellPickStatus::Cancelled;
            outcome.detail = error.value(QStringLiteral("message")).toString().trimmed().isEmpty()
                ? QStringLiteral("shell pick was cancelled")
                : detail;
            return outcome;
        }
        if (code == QLatin1String("unavailable")) {
            outcome.status = ShellPickStatus::Unavailable;
            outcome.detail = error.value(QStringLiteral("message")).toString().trimmed().isEmpty()
                ? QStringLiteral("shell pick unavailable")
                : detail;
            return outcome;
        }
        if (code == QLatin1String("usage") || code == QLatin1String("unknown-target")
            || code == QLatin1String("unknown-command")
            || code == QLatin1String("invalid-argument")) {
            outcome.status = ShellPickStatus::Error;
            outcome.detail = detail;
            return outcome;
        }
        // Other shell-side default failures (busy, timeout, internal) are
        // reported as a cancelled selection, matching the previous CLI exit 1.
        outcome.status = ShellPickStatus::Cancelled;
        outcome.detail = detail;
        return outcome;
    }

    const QJsonValue dataValue = reply.value(QStringLiteral("data"));
    if (!dataValue.isObject()) {
        outcome.status = ShellPickStatus::Error;
        outcome.detail = QStringLiteral("shell pick succeeded but the reply has no record object");
        return outcome;
    }
    const QJsonObject data = dataValue.toObject();
    if (data.value(QStringLiteral("pending")).toBool()) {
        // The socket path settles picks before the final reply, so a
        // pending record is a contract violation, not a state to wait on.
        outcome.status = ShellPickStatus::Error;
        outcome.detail = QStringLiteral("shell pick returned pending instead of a settled record");
        return outcome;
    }
    const QString name = data.value(QStringLiteral("name")).toString();
    if (!name.isEmpty() && !data.contains(QStringLiteral("x"))) {
        outcome.outputName = name;
    } else {
        Rect rect;
        if (!replyRect(data, &rect)) {
            outcome.status = ShellPickStatus::Error;
            outcome.detail = QStringLiteral("shell pick returned an invalid rectangle: %1")
                                 .arg(oneLine(QString::fromUtf8(
                                     QJsonDocument(data).toJson(QJsonDocument::Compact))));
            return outcome;
        }
        outcome.hasRect = true;
        outcome.rect = rect;
        const QJsonValue address = data.value(QStringLiteral("address"));
        if (address.isString())
            outcome.address = address.toString();
    }
    outcome.status = ShellPickStatus::Success;
    return outcome;
}

QString shellOutputsJson(const std::vector<OutputInfo *> &outputs,
                          const OutputInfo *preferredFirst)
{
    QJsonArray array;
    const auto append = [&array](const OutputInfo *output) {
        if (!output || output->name.isEmpty())
            return;
        QJsonObject object;
        object.insert(QStringLiteral("name"), output->name);
        object.insert(QStringLiteral("description"), output->description);
        object.insert(QStringLiteral("make"), output->make);
        object.insert(QStringLiteral("model"), output->model);
        object.insert(QStringLiteral("x"), output->x);
        object.insert(QStringLiteral("y"), output->y);
        object.insert(QStringLiteral("transform"), output->transform);
        object.insert(QStringLiteral("scale"), output->scale);
        object.insert(QStringLiteral("modeWidth"), output->modeWidth);
        object.insert(QStringLiteral("modeHeight"), output->modeHeight);
        array.push_back(object);
    };

    append(preferredFirst);
    for (const OutputInfo *output : outputs) {
        if (output == preferredFirst)
            continue;
        append(output);
    }
    return QString::fromUtf8(QJsonDocument(array).toJson(QJsonDocument::Compact));
}

} // namespace vb
