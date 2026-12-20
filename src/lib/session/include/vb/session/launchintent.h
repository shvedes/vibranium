#pragma once

// One launch request, delivered exactly once. A CLI process that finds a
// running owner sends the intent as a
// single D-Bus call and exits; it creates no QCoreApplication, no GUI, no
// engine and writes no file. The owner receives the same call a desktop
// launcher or `vb-shell app` would send:
//
//   Activate       org.freedesktop.Application.Activate(platform_data)
//   Open           org.freedesktop.Application.Open(uris, platform_data)
//   Toggle         org.vibranium.AppControl1.Toggle()
//   GracefulClose  org.vibranium.AppControl1.GracefulClose()
//   ActivateAction org.freedesktop.Application.ActivateAction(action, parameters, platform_data)
//
// Toggle and GracefulClose are never preceded by Activate: forwarding
// Activate first made a warm `--toggle` show and then immediately hide a
// hidden app, and made `--graceful-close` map the window before closing.

#include <QString>
#include <QStringList>
#include <QVariantList>
#include <QVariantMap>

namespace vb::session {

struct LaunchIntent {
    enum class Verb { Activate, Open, Toggle, GracefulClose, ActivateAction };

    Verb verb = Verb::Activate;
    // Already-encoded URIs (file://, trash:, app schemes). Use
    // uriForArgument() to turn a command-line argument into one.
    QStringList uris;
    // ActivateAction argument: the action name and its parameter list.
    QString action;
    QVariantList parameters;
    // platform_data for Activate/Open/ActivateAction; carries "activation-token".
    QVariantMap platformData;
};

struct ForwardResult {
    enum class Status {
        NoOwner,   // nobody owns the name; nothing was delivered
        Delivered,      // the owner answered the call
        Failed,         // the owner returned an error (delivery may have happened)
        BusUnavailable, // no session bus: run without the session service
    };
    Status status = Status::NoOwner;
    QString reply; // Toggle/GracefulClose outcome string
    QString error; // D-Bus error name and message when Failed
};

// The xdg-activation token handed to this process (XDG_ACTIVATION_TOKEN,
// else DESKTOP_STARTUP_ID) as platform_data. Both variables are removed
// from the environment so children never reuse a consumed token.
QVariantMap takePlatformDataFromEnvironment();

// A command-line argument as an Application.Open URI: absolute or
// relative paths become percent-encoded file:// URIs (the same encoding
// QUrl::fromLocalFile(...).toString(QUrl::FullyEncoded) gives); anything
// with a scheme ("file:", "trash:", "https://...") is passed through.
QString uriForArgument(const QString &argument);

// Deliver `intent` to the current owner of `busName` with auto-start
// disabled, on a private connection that needs no QCoreApplication
// (QtDBus works before the application object exists; measured ~0.5 ms
// per call). NoOwner also covers an owner that disappeared between the
// ownership check and the call (ServiceUnknown/NameHasNoOwner), where no
// delivery happened and the caller may safely start itself.
ForwardResult forwardIntent(const QString &busName, const QString &objectPath,
                            const LaunchIntent &intent, int timeoutMs = 10000);

} // namespace vb::session
