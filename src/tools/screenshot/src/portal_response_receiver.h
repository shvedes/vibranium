#pragma once

#include <QObject>
#include <QVariantMap>

class PortalResponseReceiver : public QObject {
    Q_OBJECT
public:
    bool received = false;
    uint responseCode = 0;
    QVariantMap results;

public slots:
    void onResponse(uint response, const QVariantMap &responseResults);

signals:
    void done();
};
