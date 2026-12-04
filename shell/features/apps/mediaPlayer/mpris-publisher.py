"""Export the viewer's playback state on the session bus until stdin closes."""

import hashlib
import json
import os
import sys
import time

from gi.repository import Gio, GLib


PATH = "/org/mpris/MediaPlayer2"
ROOT = "org.mpris.MediaPlayer2"
PLAYER = ROOT + ".Player"
PROPERTIES = "org.freedesktop.DBus.Properties"
STATIC = {
    "Identity": ("s", "Media Player"),
    "DesktopEntry": ("s", "media-player"),
    "CanQuit": ("b", False),
    "CanRaise": ("b", False),
    "HasTrackList": ("b", False),
    "SupportedUriSchemes": ("as", []),
    "SupportedMimeTypes": ("as", []),
}
PLAYER_TYPES = {
    "PlaybackStatus": "s",
    "Metadata": "a{sv}",
    "Volume": "d",
    "Position": "x",
    "Rate": "d",
    "MinimumRate": "d",
    "MaximumRate": "d",
    "CanGoNext": "b",
    "CanGoPrevious": "b",
    "CanPlay": "b",
    "CanPause": "b",
    "CanSeek": "b",
    "CanControl": "b",
}
WRITABLE = {"Volume", "Rate"}


def method(name, *arguments):
    args = "".join(f'<arg type="{arg}" direction="in"/>' for arg in arguments)
    return f'<method name="{name}">{args}</method>'


def interface(name, methods, properties, signals=""):
    props = "".join(
        f'<property name="{key}" type="{kind}" access="{"readwrite" if key in WRITABLE else "read"}"/>'
        for key, kind in properties.items()
    )
    return f'<interface name="{name}">{methods}{props}{signals}</interface>'


INTROSPECTION = Gio.DBusNodeInfo.new_for_xml(
    "<node>"
    + interface(ROOT, method("Raise") + method("Quit"), {key: value[0] for key, value in STATIC.items()})
    + interface(
        PLAYER,
        "".join(method(name) for name in ("Next", "Previous", "Pause", "PlayPause", "Stop", "Play"))
        + method("Seek", "x")
        + method("SetPosition", "o", "x")
        + method("OpenUri", "s"),
        PLAYER_TYPES,
        '<signal name="Seeked"><arg type="x"/></signal>',
    )
    + "</node>"
)


def send(action, value=None):
    print(json.dumps({"action": action, "value": value}), flush=True)


class Publisher:
    def __init__(self):
        self.loop = GLib.MainLoop()
        self.bus = Gio.bus_get_sync(Gio.BusType.SESSION)
        self.values = {}
        self.snapshot = None
        self.owner = 0
        self.sample_time = time.monotonic()
        self.source = ""
        self.track_id = PATH + "/TrackList/NoTrack"
        self.length = 0
        self.position = 0
        self.pending = b""
        self.objects = [
            self.bus.register_object(PATH, info, self.invoke, self.get, self.set)
            for info in INTROSPECTION.interfaces
        ]
        GLib.io_add_watch(sys.stdin.fileno(), GLib.PRIORITY_DEFAULT,
                          GLib.IO_IN | GLib.IO_HUP | GLib.IO_ERR, self.read)
        send("ready")

    def read(self, fd, condition):
        if condition & GLib.IO_IN:
            chunk = os.read(fd, 65536)
            if chunk:
                lines = (self.pending + chunk).split(b"\n")
                self.pending = lines.pop()
                for line in lines:
                    self.update(json.loads(line))
                return GLib.SOURCE_CONTINUE
        self.loop.quit()
        return GLib.SOURCE_REMOVE

    def current_position(self):
        position = self.position
        status = self.values.get("PlaybackStatus")
        rate = self.values.get("Rate")
        if status is not None and status.unpack() == "Playing" and rate is not None:
            position += round((time.monotonic() - self.sample_time) * rate.unpack() * 1_000_000)
        return max(0, min(position, self.length) if self.length else position)

    def update(self, snapshot):
        previous_position = self.current_position()
        previous_status = self.values.get("PlaybackStatus")
        source_changed = snapshot.get("source") != self.source
        self.source = str(snapshot.get("source") or "")
        if source_changed:
            self.track_id = PATH + "/track/" + hashlib.sha256(self.source.encode()).hexdigest()
        # A JSON number can arrive as null when the QML side has a NaN clock;
        # keep every D-Bus position and length an unsigned integer.
        self.length = max(0, int(snapshot.get("duration") or 0))
        self.position = max(0, int(snapshot.pop("position", 0) or 0))
        self.sample_time = time.monotonic()
        if self.snapshot != snapshot:
            self.update_properties(snapshot)
            self.snapshot = snapshot
        if not self.owner:
            bus_name = f"{ROOT}.VibraniumMediaPlayer.instance{os.getpid()}"
            self.owner = Gio.bus_own_name_on_connection(
                self.bus, bus_name, Gio.BusNameOwnerFlags.DO_NOT_QUEUE,
                None, lambda *_: self.loop.quit(),
            )
        # Playback samples are corrected silently. A paused position change
        # or a jump past backend clock jitter advances the client's cue.
        paused = previous_status == self.values["PlaybackStatus"] and snapshot["status"] != "Playing"
        threshold = 0 if paused else 500_000
        if not source_changed and abs(self.position - previous_position) > threshold:
            self.bus.emit_signal(None, PATH, PLAYER, "Seeked", GLib.Variant("(x)", (self.position,)))

    def update_properties(self, snapshot):
        metadata = {
            "mpris:trackid": GLib.Variant("o", self.track_id),
            "mpris:length": GLib.Variant("x", self.length),
            "xesam:url": GLib.Variant("s", self.source),
            "xesam:title": GLib.Variant("s", snapshot["title"]),
        }
        if snapshot["artist"]:
            metadata["xesam:artist"] = GLib.Variant("as", [snapshot["artist"]])
        if snapshot["artwork"]:
            metadata["mpris:artUrl"] = GLib.Variant("s", snapshot["artwork"])
        values = {
            "PlaybackStatus": snapshot["status"],
            "Metadata": metadata,
            "Volume": snapshot["volume"],
            "Rate": snapshot["rate"],
            "MinimumRate": snapshot["minRate"],
            "MaximumRate": snapshot["maxRate"],
            "CanGoNext": snapshot["next"],
            "CanGoPrevious": snapshot["previous"],
            "CanPlay": True,
            "CanPause": True,
            "CanSeek": snapshot["seekable"],
            "CanControl": True,
        }
        changed = {}
        for key, value in values.items():
            current = GLib.Variant(PLAYER_TYPES[key], value)
            if self.values.get(key) != current:
                changed[key] = current
        self.values.update(changed)
        if changed:
            self.bus.emit_signal(
                None, PATH, PROPERTIES, "PropertiesChanged",
                GLib.Variant("(sa{sv}as)", (PLAYER, changed, [])),
            )

    def get(self, _bus, _sender, _path, interface_name, name):
        if interface_name == ROOT:
            return GLib.Variant(*STATIC[name])
        if name == "Position":
            return GLib.Variant("x", self.current_position())
        return self.values.get(name)

    def set(self, _bus, _sender, _path, _interface, name, value):
        number = value.unpack()
        if name == "Volume" and number >= 0:
            send("volume", number)
            return True
        if name == "Rate" and self.values["MinimumRate"].unpack() <= number <= self.values["MaximumRate"].unpack():
            send("rate", number)
            return True
        return False

    def invoke(self, _bus, _sender, _path, _interface, name, params, invocation):
        actions = {
            "Next": ("next", "CanGoNext"),
            "Previous": ("previous", "CanGoPrevious"),
            "Pause": ("pause", "CanPause"),
            "PlayPause": ("toggle", "CanPause"),
            "Stop": ("stop", "CanControl"),
            "Play": ("play", "CanPlay"),
        }
        if name in actions:
            action, flag = actions[name]
            if self.values.get(flag, GLib.Variant("b", False)).unpack():
                send(action)
        elif name in ("Seek", "SetPosition") and self.values.get("CanSeek", GLib.Variant("b", False)).unpack():
            if name == "Seek":
                (offset,) = params.unpack()
                target = max(0, self.current_position() + offset)
                if target > self.length and self.values["CanGoNext"].unpack():
                    send("next")
                else:
                    send("seek", min(target, self.length) / 1000)
            else:
                track, target = params.unpack()
                if track == self.track_id and 0 <= target <= self.length:
                    send("seek", target / 1000)
        elif name in ("Raise", "Quit", "OpenUri"):
            invocation.return_dbus_error("org.freedesktop.DBus.Error.NotSupported", name + " is unavailable")
            return
        invocation.return_value(None)


if __name__ == "__main__":
    try:
        Publisher().loop.run()
    except GLib.Error as error:
        print(error.message, file=sys.stderr)
        sys.exit(1)
