#pragma once

#include "backendtypes.h"

#include <QDBusAbstractAdaptor>
#include <QObject>
#include <QString>

#include <functional>

namespace vb::audio {

class Service;

class CoordinatorAdaptor : public QDBusAbstractAdaptor {
    Q_OBJECT
    Q_CLASSINFO("D-Bus Interface", "org.vibranium.Audio1")

public:
    explicit CoordinatorAdaptor(QObject *parent, Service *service);
    ~CoordinatorAdaptor() override = default;

    void onServiceEvent(const AudioEvent &event);
    void setReconcileHandler(std::function<void()> handler) { _reconcile = std::move(handler); }
    void setAttachHandler(std::function<void()> handler) { _attach = std::move(handler); }
    void setDetachHandler(std::function<void()> handler) { _detach = std::move(handler); }

public Q_SLOTS:
    QString GetState();
    void Reconcile();
    QString SetEq(const QString &requestJson);
    QString SetEqEnabled(bool enabled);
    QString SetEqOutput(const QString &name, const QString &label);
    QString RestartEq();
    QString PresetList();
    QString PresetSave(const QString &name);
    QString PresetLoad(const QString &name);
    QString PresetDelete(const QString &name);
    QString PresetImport(const QString &name, const QString &text);
    QString PresetExport(const QString &name);
    void Attach();
    void Detach();

Q_SIGNALS:
    void StateChanged(const QString &state);

private:
    Service *_service = nullptr;
    std::function<void()> _reconcile;
    std::function<void()> _attach;
    std::function<void()> _detach;
};

} // namespace vb::audio
