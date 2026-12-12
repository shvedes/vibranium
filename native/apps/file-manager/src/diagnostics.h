#pragma once

#include <QJsonArray>
#include <QJsonObject>
#include <QString>
#include <QStringList>

// One dependency or capability row for Settings > Diagnostics. The backend is
// the only writer: the card renders message, details, impact and resolution as
// reported, so a failure never has to be reconstructed from a colour or a
// name. `optional` marks a capability whose absence limits a feature without
// making the whole File Manager degraded.
namespace Diagnostics {

struct Check {
    QString id;
    QString category;
    QString version;
    QString description;
    QString state; // healthy | degraded | missing | blocked
    QString cause; // empty when healthy
    QString message;
    QStringList details;
    QString impact;
    QString resolution;
    bool optional = false;

    QJsonObject json() const
    {
        QJsonArray lines;
        for (const QString &line : details)
            lines.append(line);
        // The compact form older consumers read; derived from the structured
        // fields so the two cannot drift.
        QString detail = message;
        if (state == QLatin1String("healthy") && !version.isEmpty())
            detail = version + QStringLiteral(" · ") + description;
        return {
            {QStringLiteral("name"), id},
            {QStringLiteral("id"), id},
            {QStringLiteral("category"), category},
            {QStringLiteral("description"), description},
            {QStringLiteral("version"), version},
            {QStringLiteral("state"), state},
            {QStringLiteral("cause"), cause},
            {QStringLiteral("message"), message},
            {QStringLiteral("details"), lines},
            {QStringLiteral("impact"), impact},
            {QStringLiteral("resolution"), resolution},
            {QStringLiteral("optional"), optional},
            {QStringLiteral("detail"), detail},
        };
    }
};

} // namespace Diagnostics
