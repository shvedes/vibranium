#pragma once

// SecretStore: a QtDBus client for the freedesktop Secret Service
// (org.freedesktop.secrets), used only for the signed-in session
// cookie (docs/design/yt-music.md). Plain session, no libsecret, no
// new dependency. Secrets are never logged, echoed in errors, or
// written to any file: storage lives entirely in the user's keyring
// service.
//
// When no session bus or no secret service is registered, the store
// reports unavailable == false and every operation is a no-op
// (store fails, load is empty, erase does nothing); callers then run
// session-only. Prompt objects (unlock / confirm dialogs owned by the
// keyring service) are followed by waiting for their Completed signal
// with a bounded timeout.

#include <QByteArray>
#include <QDBusVariant>
#include <QObject>
#include <QString>

#include <optional>

namespace vb::ytmusic {

// Receives a Secret Service prompt's Completed signal (the QtDBus
// connect API needs a QObject slot; there is no functor overload).
// Internal plumbing for SecretStore; not part of its public API.
class SecretPromptWaiter : public QObject {
    Q_OBJECT
public:
    explicit SecretPromptWaiter(QObject *parent = nullptr);

    bool completed() const { return _completed; }
    bool dismissed() const { return _dismissed; }

public slots:
    void onPromptCompleted(bool dismissed, const QDBusVariant &result);

signals:
    void finished();

private:
    bool _completed = false;
    bool _dismissed = true;
};

class SecretStore {
public:
    SecretStore() = default;

    // True when a session bus exists and org.freedesktop.secrets is
    // registered. Probed once and cached for the store's lifetime.
    bool available() const;

    // Stores (or replaces) the single cookie item. False when the
    // service is unavailable, the call fails, or a prompt is
    // dismissed or times out.
    bool store(const QByteArray &secret);

    // Loads the stored cookie, unlocking through the service prompt
    // flow when the item is locked. Empty when unavailable, absent,
    // or the unlock fails.
    std::optional<QByteArray> load();

    // Deletes the stored cookie item. No-op when unavailable or absent.
    void erase();

private:
    bool ensureSession();
    bool ensureCollection();

    QString _sessionPath;
    QString _collectionPath;
    bool _sessionOpen = false;
    mutable bool _availableChecked = false;
    mutable bool _available = false;
};

} // namespace vb::ytmusic
