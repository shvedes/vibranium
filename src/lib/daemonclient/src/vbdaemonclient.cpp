#include "vb/daemonclient/vbdaemonclient.h"

namespace vb::daemonclient {

VbDaemonClient::VbDaemonClient(QObject *parent)
    : QObject(parent)
{
    connect(&_client, &DaemonClient::revisionChanged, this, &VbDaemonClient::revisionChanged);
    connect(&_client, &DaemonClient::epochChanged, this, &VbDaemonClient::epochChanged);
    connect(&_client, &DaemonClient::settingsChanged, this, &VbDaemonClient::settingsChanged);
    connect(&_client, &DaemonClient::hyprChanged, this, &VbDaemonClient::hyprChanged);
    connect(&_client, &DaemonClient::miscChanged, this, &VbDaemonClient::miscChanged);
    connect(&_client, &DaemonClient::themeChanged, this, &VbDaemonClient::themeChanged);
    connect(&_client, &DaemonClient::wallpaperChanged, this, &VbDaemonClient::wallpaperChanged);
    connect(&_client, &DaemonClient::faultsChanged, this, &VbDaemonClient::faultsChanged);
    connect(&_client, &DaemonClient::availableChanged, this, &VbDaemonClient::availableChanged);
    connect(&_client, &DaemonClient::readyChanged, this, &VbDaemonClient::readyChanged);
    connect(&_client, &DaemonClient::sourceChanged, this, &VbDaemonClient::sourceChanged);
    connect(&_client, &DaemonClient::committed, this, [this](quint64 revision, const QStringList &domains) {
        QVariantList list;
        list.reserve(domains.size());
        for (const QString &domain : domains)
            list.append(domain);
        Q_EMIT committed(revision, list);
    });
    connect(&_client, &DaemonClient::transactFinished, this, &VbDaemonClient::transactFinished);
}

void VbDaemonClient::classBegin()
{
}

void VbDaemonClient::componentComplete()
{
    _completed = true;
    if (_autoConnect)
        start();
}

void VbDaemonClient::setAutoConnect(bool autoConnect)
{
    if (_autoConnect == autoConnect)
        return;
    _autoConnect = autoConnect;
    Q_EMIT autoConnectChanged();
    if (_completed && autoConnect && !_client.isStarted())
        start();
}

void VbDaemonClient::start()
{
    const bool was = _client.isStarted();
    _client.start();
    if (!was && _client.isStarted())
        Q_EMIT startedChanged();
}

void VbDaemonClient::stop()
{
    const bool was = _client.isStarted();
    _client.stop();
    if (was && !_client.isStarted())
        Q_EMIT startedChanged();
}

void VbDaemonClient::refresh()
{
    _client.refresh();
}

void VbDaemonClient::transact(quint64 expectedRevision, const QString &domain,
                              const QString &opsJson)
{
    _client.transact(expectedRevision, domain, opsJson);
}

void VbDaemonClient::setPublicationDir(const QString &dir)
{
    _client.setPublicationDir(dir);
}

} // namespace vb::daemonclient
