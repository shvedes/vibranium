#!/usr/bin/env python3
# Fake org.freedesktop.Notifications service for the host-unit suite.
# Logs every Notify call, returns id 42 and emits ActionInvoked(42,
# "default") shortly after, so the VbHost.notify action route is real.

import sys

import dbus
import dbus.mainloop.glib
import dbus.service
from gi.repository import GLib

dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
bus = dbus.SessionBus()
name = dbus.service.BusName("org.freedesktop.Notifications", bus)


class Notifications(dbus.service.Object):
    @dbus.service.signal("org.freedesktop.Notifications", signature="us")
    def ActionInvoked(self, nid, key):
        pass

    @dbus.service.method(
        "org.freedesktop.Notifications",
        in_signature="susssasa{sv}i",
        out_signature="u",
    )
    def Notify(self, app_name, replaces_id, app_icon, summary, body, actions,
               hints, expire_timeout):
        acts = ",".join(str(a) for a in actions)
        urgency = int(hints.get("urgency", 0))
        print(
            f"FAKENOTIF app={app_name} replace={int(replaces_id)} icon={app_icon} "
            f"summary={summary} body={body} actions={acts} urgency={urgency} "
            f"timeout={int(expire_timeout)}",
            flush=True,
        )
        GLib.timeout_add(150, self.fire, 42)
        return dbus.UInt32(42)

    def fire(self, nid):
        self.ActionInvoked(dbus.UInt32(nid), "default")
        return False


Notifications(bus, "/org/freedesktop/Notifications")
print("FAKENOTIF ready", flush=True)
GLib.MainLoop().run()
