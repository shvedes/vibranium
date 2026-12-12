#pragma once

#include "reply.h"

#include <QJsonObject>

// Desktop entry discovery, MIME association resolution and launching through
// GIO/GLib. The module reads the same desktop entry database the system's
// menus use, so installed applications, mimeapps.list overrides and D-Bus
// activation are inherited rather than reimplemented.
//
// Every entry point runs on the Applications lane. The process-lifetime
// snapshot and its file monitors are thread-affine to that lane: the monitors
// are created and pumped on it, and no other lane calls into this class.
class ApplicationService {
public:
    // False when the backend was built without GIO development files.
    static bool available();

    // Installed, user-launchable applications: {"apps": [{id,name,icon}]}.
    static Reply applications();

    // {"paths": [...]} -> {"mimeTypes": [...], "unknown": bool, "apps": [...]}
    // with the applications registered for every selected type.
    static Reply candidates(const QJsonObject &request);

    // {"paths": [...], "appId": "..."} -> launches one application with the
    // files or folders, letting GIO expand the Exec field codes.
    static Reply launch(const QJsonObject &request);
};
