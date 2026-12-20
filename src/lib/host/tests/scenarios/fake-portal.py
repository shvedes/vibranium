#!/usr/bin/env python3
# Fake org.freedesktop.portal.FileChooser frontend for the host-unit
# suite. Test double only: implements OpenFile/SaveFile/SaveFiles on
# /org/freedesktop/portal/desktop, hands out Request objects whose
# Response signal carries canned results (URIs needing raw-byte
# decode, a current_filter, and choices), and never responds to a
# request titled "hangme" until Close arrives - after which it sends
# a late Response the client must drop. A request titled "vanishme"
# fails the method call itself with ServiceUnknown, the wire error
# portalclient maps to "portal-unavailable" (the mid-open flavour,
# as opposed to the absent-service open-time check). Prints
# FAKEPORTAL lines the suite asserts on.

import sys

import dbus
import dbus.mainloop.glib
import dbus.service
from gi.repository import GLib

dbus.mainloop.glib.DBusGMainLoop(set_as_default=True)
bus = dbus.SessionBus()
name = dbus.service.BusName("org.freedesktop.portal.Desktop", bus)


def unwrap(value):
    # This dbus-python build has no Variant wrapper type: a{sv}
    # values arrive already unwrapped, and out:{sv} marshals from
    # the typed dbus values below (each carries its signature).
    return value


def respond_results():
    return dbus.Dictionary(
        {
            "uris": dbus.Array(
                [
                    "file:///tmp/opencode%20hostlibs3/portal%20space/a%20b.png",
                    "file:///tmp/plain%20file.txt",
                ],
                signature="s",
            ),
            "writable": dbus.Boolean(True),
            "current_filter": dbus.Struct(
                (
                    "Images",
                    dbus.Array(
                        [
                            dbus.Struct((dbus.UInt32(0), "*.png"), signature="us"),
                            dbus.Struct((dbus.UInt32(1), "image/png"), signature="us"),
                        ],
                        signature="(us)",
                    ),
                ),
                signature="sa(us)",
            ),
            "choices": dbus.Dictionary({"fmt": dbus.String("png")}, signature="ss"),
        },
        signature="sv",
    )


class Request(dbus.service.Object):
    def __init__(self, path, hang):
        super().__init__(bus, path)
        self.hang = hang

    @dbus.service.signal("org.freedesktop.portal.Request", signature="ua{sv}")
    def Response(self, code, results):
        pass

    @dbus.service.method(
        "org.freedesktop.portal.Request", in_signature="", out_signature=""
    )
    def Close(self):
        print("FAKEPORTAL close=1", flush=True)
        if self.hang:
            GLib.timeout_add(300, self.late)
        return None

    def late(self):
        self.Response(dbus.UInt32(0), respond_results())
        return False

    def reply(self):
        self.Response(dbus.UInt32(0), respond_results())
        return False


class FileChooser(dbus.service.Object):
    counter = 0

    # dbus-python has no property decorator here; serve the one
    # property the client probes (FileChooser.version) through the
    # standard Properties.Get interface.
    @dbus.service.method(
        "org.freedesktop.DBus.Properties", in_signature="ss", out_signature="v"
    )
    def Get(self, interface, prop):
        if interface == "org.freedesktop.portal.FileChooser" and prop == "version":
            return dbus.UInt32(4)
        raise dbus.exceptions.DBusException(
            "unknown property", name="org.freedesktop.DBus.Properties.UnknownProperty"
        )

    def handle(self, method, parent, title, options, sender):
        FileChooser.counter += 1
        sender_token = str(sender).lstrip(":").replace(".", "_").replace("-", "_")
        path = (
            f"/org/freedesktop/portal/request/{sender_token}/"
            f"fake{FileChooser.counter}"
        )
        title = str(unwrap(title))
        token = options.get("handle_token")
        if title == "Save it" and token:
            path = f"/org/freedesktop/portal/desktop/request/{sender_token}/{token}"
        keys = ",".join(sorted(str(k) for k in options.keys()))
        current_name = str(unwrap(options.get("current_name", "")))
        multiple = unwrap(options.get("multiple", False))
        directory = unwrap(options.get("directory", False))
        filters_desc = "none"
        if "filters" in options:
            try:
                filters = unwrap(options["filters"])
                filters_desc = f"count={len(filters)}"
                if len(filters) > 0:
                    first = filters[0]
                    filters_desc += f" name={unwrap(first[0])} patterns={len(first[1])}"
            except Exception as exc:  # diagnostic only, never fatal
                filters_desc = f"unparsable:{exc}"
        print(
            f"FAKEPORTAL method={method} parent={parent} title={title} "
            f"current_name={current_name} multiple={multiple} "
            f"directory={directory} filters={filters_desc} keys={keys}",
            flush=True,
        )
        if title == "vanishme":
            print("FAKEPORTAL vanish=1", flush=True)
            raise dbus.exceptions.DBusException(
                "service vanished mid-open",
                name="org.freedesktop.DBus.Error.ServiceUnknown",
            )
        req = Request(path, hang=(title == "hangme"))
        if title == "Save it":
            # A Response is allowed to arrive before the method reply.
            req.reply()
        elif not req.hang:
            GLib.timeout_add(150, req.reply)
        return dbus.ObjectPath(path)

    @dbus.service.method(
        "org.freedesktop.portal.FileChooser",
        in_signature="ssa{sv}",
        out_signature="o",
        sender_keyword="sender",
    )
    def OpenFile(self, parent, title, options, sender=None):
        return self.handle("OpenFile", parent, title, options, sender)

    @dbus.service.method(
        "org.freedesktop.portal.FileChooser",
        in_signature="ssa{sv}",
        out_signature="o",
        sender_keyword="sender",
    )
    def SaveFile(self, parent, title, options, sender=None):
        return self.handle("SaveFile", parent, title, options, sender)


    @dbus.service.method(
        "org.freedesktop.portal.FileChooser",
        in_signature="ssa{sv}",
        out_signature="o",
        sender_keyword="sender",
    )
    def SaveFiles(self, parent, title, options, sender=None):
        return self.handle("SaveFiles", parent, title, options, sender)


FileChooser(bus, "/org/freedesktop/portal/desktop")
print("FAKEPORTAL ready", flush=True)
GLib.MainLoop().run()
