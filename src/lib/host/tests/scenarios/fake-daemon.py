#!/usr/bin/env python3
# Minimal org.vibranium.Daemon1 test double for VbHost.setWallpaper:
# Snapshot answers revision 7 and Transact logs the wallpaper ops.

import sys

import dbus
import dbus.mainloop.glib
import dbus.service
from gi.repository import GLib

dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
bus = dbus.SessionBus()
name = dbus.service.BusName("org.vibranium.Daemon", bus)


class FakeDaemon(dbus.service.Object):
    @dbus.service.method("org.vibranium.Daemon1", in_signature="", out_signature="tsa{ss}")
    def Snapshot(self):
        print("FAKEDAEMON snapshot=1", flush=True)
        return (dbus.UInt64(7), "epoch-test", dbus.Dictionary({}, signature="ss"))

    @dbus.service.method("org.vibranium.Daemon1", in_signature="tss", out_signature="ts")
    def Transact(self, expected, domain, ops):
        print(
            f"FAKEDAEMON transact domain={domain} expected={int(expected)} ops={ops}",
            flush=True,
        )
        return (dbus.UInt64(8), "{}")


FakeDaemon(bus, "/org/vibranium/Daemon1")
print("FAKEDAEMON ready", flush=True)
GLib.MainLoop().run()
