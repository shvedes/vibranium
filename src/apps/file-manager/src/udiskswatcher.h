#pragma once

#include <QDBusMessage>
#include <QObject>

// Watches the UDisks2 ObjectManager for block-device changes and turns them
// into the same devicesChanged event the GIO volume monitor emits.
class UDisksWatcher : public QObject {
    Q_OBJECT
public:
    explicit UDisksWatcher(QObject *parent = nullptr);

public slots:
    void onInterfacesChanged(const QDBusMessage &message);

Q_SIGNALS:
    void changed();
};
