#!/usr/bin/env python3
"""Private-bus org.freedesktop.UDisks2 fake for File Manager tests.

Owns org.freedesktop.UDisks2 on the bus named by DBUS_SYSTEM_BUS_ADDRESS.
Exports one USB partition (/dev/fake0, ext4 "Backup", mountable), one USB
LUKS container (/dev/fake1, crypto_LUKS "Vault", unlock passphrase below),
and one removable drive with CanPowerOff. Unlocking creates a cleartext
filesystem (/dev/dm-9) with its own Filesystem interface.

Environment:
  VB_UDISKS2_ROOT             directory under which Mount creates mount points
  VB_UDISKS2_LOG              JSON-lines call log (one object per line)
  VB_UDISKS2_UNLOCK_DELAY_MS  delay Unlock replies (cancel tests)
  VB_UDISKS2_READY            file touched once the bus name is owned
"""

import json
import os
import sys
import time

UNLOCK_PASSPHRASE = "vb-luks-test-passphrase-7f3a9c"

import gi

gi.require_version("Gio", "2.0")
from gi.repository import Gio, GLib

BUS_NAME = "org.freedesktop.UDisks2"
ROOT = "/org/freedesktop/UDisks2"
BLOCK_IFACE = "org.freedesktop.UDisks2.Block"
FS_IFACE = "org.freedesktop.UDisks2.Filesystem"
ENC_IFACE = "org.freedesktop.UDisks2.Encrypted"
DRIVE_IFACE = "org.freedesktop.UDisks2.Drive"
PART_IFACE = "org.freedesktop.UDisks2.Partition"
ATA_IFACE = "org.freedesktop.UDisks2.Drive.Ata"
NVME_IFACE = "org.freedesktop.UDisks2.NVMe.Controller"
OM_IFACE = "org.freedesktop.DBus.ObjectManager"

DRIVE_PATH = f"{ROOT}/drives/UsbDrive0"
SECOND_DRIVE_PATH = f"{ROOT}/drives/SecondDrive0"
FAKE0_PATH = f"{ROOT}/block_devices/fake0"
FAKE1_PATH = f"{ROOT}/block_devices/fake1"
FAKE2_PATH = f"{ROOT}/block_devices/fake2"
CLEAR_PATH = f"{ROOT}/block_devices/dm_2d9"

ROOT_DIR = os.environ.get("VB_UDISKS2_ROOT", "/tmp")
LOG_PATH = os.environ.get("VB_UDISKS2_LOG", "")
UNLOCK_DELAY_MS = int(os.environ.get("VB_UDISKS2_UNLOCK_DELAY_MS", "0"))
READY_PATH = os.environ.get("VB_UDISKS2_READY", "")
MOUNT_GATE = os.environ.get("VB_UDISKS2_MOUNT_GATE", "")
SMART_MODE = os.environ.get("VB_UDISKS2_SMART_MODE", "ata")
SMART_DELAY_MS = int(os.environ.get("VB_UDISKS2_SMART_DELAY_MS", "0"))
ATA_MODES = {"ata", "ata-failing", "ata-missing", "ata-sleeping", "denied", "ata-denied"}
NVME_MODES = {"nvme", "nvme-warning", "nvme-missing", "nvme-denied"}


OM_XML = """
<node>
<interface name="org.freedesktop.DBus.ObjectManager">
  <method name="GetManagedObjects">
    <arg type="a{oa{sa{sv}}}" name="objects" direction="out"/>
  </method>
  <signal name="InterfacesAdded">
    <arg type="o" name="object_path"/>
    <arg type="a{sa{sv}}" name="interfaces_and_properties"/>
  </signal>
  <signal name="InterfacesRemoved">
    <arg type="o" name="object_path"/>
    <arg type="as" name="interfaces"/>
  </signal>
</interface>
</node>
"""

DRIVE_XML = """
<node>
<interface name="org.freedesktop.UDisks2.Drive">
  <method name="PowerOff">
    <arg type="a{sv}" name="options" direction="in"/>
  </method>
</interface>
</node>
"""

ATA_XML = """
<node>
<interface name="org.freedesktop.UDisks2.Drive.Ata">
  <method name="SmartUpdate">
    <arg type="a{sv}" name="options" direction="in"/>
  </method>
  <method name="SmartGetAttributes">
    <arg type="a{sv}" name="options" direction="in"/>
    <arg type="a(ysqiiixia{sv})" name="attributes" direction="out"/>
  </method>
  <property name="SmartSupported" type="b" access="read"/>
  <property name="SmartEnabled" type="b" access="read"/>
  <property name="SmartUpdated" type="t" access="read"/>
  <property name="SmartFailing" type="b" access="read"/>
  <property name="SmartPowerOnSeconds" type="t" access="read"/>
  <property name="SmartTemperature" type="d" access="read"/>
  <property name="SmartNumAttributesFailing" type="i" access="read"/>
  <property name="SmartNumAttributesFailedInThePast" type="i" access="read"/>
  <property name="SmartNumBadSectors" type="x" access="read"/>
  <property name="SmartSelftestStatus" type="s" access="read"/>
  <property name="SmartSelftestPercentRemaining" type="i" access="read"/>
</interface>
</node>
"""

NVME_XML = """
<node>
<interface name="org.freedesktop.UDisks2.NVMe.Controller">
  <method name="SmartUpdate">
    <arg type="a{sv}" name="options" direction="in"/>
  </method>
  <method name="SmartGetAttributes">
    <arg type="a{sv}" name="options" direction="in"/>
    <arg type="a{sv}" name="attributes" direction="out"/>
  </method>
  <property name="SmartUpdated" type="t" access="read"/>
  <property name="SmartCriticalWarning" type="as" access="read"/>
  <property name="SmartPowerOnHours" type="t" access="read"/>
  <property name="SmartTemperature" type="q" access="read"/>
  <property name="SmartSelftestStatus" type="s" access="read"/>
  <property name="SmartSelftestPercentRemaining" type="i" access="read"/>
</interface>
</node>
"""

BLOCK_XML = """
<node>
<interface name="org.freedesktop.UDisks2.Block"/>
</node>
"""

FS_XML = """
<node>
<interface name="org.freedesktop.UDisks2.Filesystem">
  <method name="Mount">
    <arg type="a{sv}" name="options" direction="in"/>
    <arg type="s" name="mount_path" direction="out"/>
  </method>
  <method name="Unmount">
    <arg type="a{sv}" name="options" direction="in"/>
  </method>
</interface>
</node>
"""

ENC_XML = """
<node>
<interface name="org.freedesktop.UDisks2.Encrypted">
  <method name="Unlock">
    <arg type="s" name="passphrase" direction="in"/>
    <arg type="a{sv}" name="options" direction="in"/>
    <arg type="o" name="cleartext_device" direction="out"/>
  </method>
  <method name="Lock">
    <arg type="a{sv}" name="options" direction="in"/>
  </method>
</interface>
</node>
"""

PART_XML = """
<node>
<interface name="org.freedesktop.UDisks2.Partition"/>
</node>
"""


def interface_info(xml):
    return Gio.DBusNodeInfo.new_for_xml(xml).interfaces[0]


def jsonable(value):
    if isinstance(value, GLib.Variant):
        return jsonable(value.unpack())
    if isinstance(value, (bytes, bytearray)):
        return bytes(value).decode("utf-8", "replace").rstrip("\0")
    if isinstance(value, dict):
        return {str(k): jsonable(v) for k, v in value.items()}
    if isinstance(value, (list, tuple)):
        return [jsonable(v) for v in value]
    return value


class UDisks2Fake:
    def __init__(self):
        self.conn = None
        self.loop = None
        self.lock = GLib.Mutex()
        self.registrations = []
        self.mounts = {}
        self.unlocked = False
        self.dm_registration = None
        self.fixed_registration_count = 0
        self.smart_mode = SMART_MODE
        self.ata_updated = 1769000000
        self.nvme_updated = 1769000100
        self.fake0_mount = os.path.join(ROOT_DIR, "mounts", "Backup")
        self.vault_mount = os.path.join(ROOT_DIR, "mounts", "Vault")

    def log(self, method, path, **extra):
        if not LOG_PATH:
            return
        entry = {"method": method, "object": path}
        entry.update(extra)
        with open(LOG_PATH, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(entry, sort_keys=True) + "\n")

    def block_props(self, device, fstype, label, uuid, size, drive=DRIVE_PATH):
        return {
            "Device": GLib.Variant("ay", device.encode() + b"\0"),
            "PreferredDevice": GLib.Variant("ay", device.encode() + b"\0"),
            "IdType": GLib.Variant("s", fstype),
            "IdLabel": GLib.Variant("s", label),
            "IdUUID": GLib.Variant("s", uuid),
            "IdUsage": GLib.Variant("s", "crypto" if fstype == "crypto_LUKS" else "filesystem"),
            "Size": GLib.Variant("t", size),
            "ReadOnly": GLib.Variant("b", False),
            "Drive": GLib.Variant("o", drive),
        }

    def drive_props(self):
        return {
            "Id": GLib.Variant("s", "UsbDrive0"),
            "Model": GLib.Variant("s", "TravelDrive"),
            "Vendor": GLib.Variant("s", "Generic"),
            "Serial": GLib.Variant("s", "SN12345"),
            "Revision": GLib.Variant("s", "1.0"),
            "ConnectionBus": GLib.Variant("s", "usb"),
            "Removable": GLib.Variant("b", True),
            "MediaRemovable": GLib.Variant("b", True),
            "Hotpluggable": GLib.Variant("b", True),
            "Rotational": GLib.Variant("b", False),
            "ReadOnly": GLib.Variant("b", False),
            "Size": GLib.Variant("t", 1000000000),
            "CanPowerOff": GLib.Variant("b", True),
        }

    def ata_props(self):
        props = {
            "SmartSupported": GLib.Variant("b", True),
            "SmartEnabled": GLib.Variant("b", True),
            "SmartUpdated": GLib.Variant("t", self.ata_updated),
            "SmartSelftestStatus": GLib.Variant("s", "success"),
            "SmartSelftestPercentRemaining": GLib.Variant("i", -1),
        }
        if self.smart_mode == "ata-missing":
            props.update({
                "SmartFailing": GLib.Variant("b", False),
                "SmartPowerOnSeconds": GLib.Variant("t", 0),
                "SmartNumAttributesFailing": GLib.Variant("i", 0),
                "SmartNumAttributesFailedInThePast": GLib.Variant("i", 0),
            })
            return props
        if self.smart_mode == "ata-failing":
            props.update({
                "SmartFailing": GLib.Variant("b", True),
                "SmartPowerOnSeconds": GLib.Variant("t", 18014398509481984),
                "SmartTemperature": GLib.Variant("d", 310.15),
                "SmartNumAttributesFailing": GLib.Variant("i", 1),
                "SmartNumAttributesFailedInThePast": GLib.Variant("i", 2),
                "SmartNumBadSectors": GLib.Variant("x", 9007199254740993),
            })
            return props
        props.update({
            "SmartFailing": GLib.Variant("b", False),
            "SmartPowerOnSeconds": GLib.Variant("t", 12345678),
            "SmartTemperature": GLib.Variant("d", 310.15),
            "SmartNumAttributesFailing": GLib.Variant("i", 0),
            "SmartNumAttributesFailedInThePast": GLib.Variant("i", 0),
            "SmartNumBadSectors": GLib.Variant("x", 0),
        })
        return props

    def nvme_props(self):
        missing = self.smart_mode == "nvme-missing"
        warning = self.smart_mode == "nvme-warning"
        return {
            "SmartUpdated": GLib.Variant("t", self.nvme_updated),
            "SmartCriticalWarning": GLib.Variant(
                "as", ["spare"] if warning else []),
            "SmartPowerOnHours": GLib.Variant("t", 0 if missing else 4321),
            "SmartTemperature": GLib.Variant("q", 0 if missing else 311),
            "SmartSelftestStatus": GLib.Variant("s", "success"),
            "SmartSelftestPercentRemaining": GLib.Variant("i", -1),
        }

    def ata_attrs(self):
        if self.smart_mode == "ata-failing":
            return [
                (5, "Reallocated_Sector_Ct", 0x33, 5, 5, 10,
                 9007199254740993, 3, {}),
                (194, "Temperature_Celsius", 0x22, 63, 50, 0,
                 310150, 4, {}),
            ]
        return [
            (5, "Reallocated_Sector_Ct", 0x33, 100, 100, 10, 0, 3, {}),
            (194, "Temperature_Celsius", 0x22, 63, 50, 0,
             310150, 4, {}),
            (197, "Current_Pending_Sector", 0x32, 100, 100, 0, 0, 3, {}),
        ]

    def nvme_attrs(self):
        missing = self.smart_mode == "nvme-missing"
        warning = self.smart_mode == "nvme-warning"
        attrs = {
            "avail_spare": GLib.Variant(
                "y", 5 if warning else 0 if missing else 100),
            "total_data_read": GLib.Variant("t", 22890461184000),
            "total_data_written": GLib.Variant("t", 27723431936000),
            "ctrl_busy_time": GLib.Variant("t", 2682),
            "power_cycles": GLib.Variant("t", 42),
            "unsafe_shutdowns": GLib.Variant("t", 3),
            "media_errors": GLib.Variant(
                "t", 9007199254740993 if warning else 0),
            "num_err_log_entries": GLib.Variant("t", 4),
            "temp_sensors": GLib.Variant("aq", [311, 290]),
            "wctemp": GLib.Variant("q", 353),
            "cctemp": GLib.Variant("q", 363),
            "warning_temp_time": GLib.Variant("u", 0),
            "critical_temp_time": GLib.Variant("u", 0),
        }
        if not missing:
            attrs["spare_thresh"] = GLib.Variant("y", 10)
            attrs["percent_used"] = GLib.Variant("y", 105 if warning else 3)
        return attrs

    def second_drive_props(self):
        return {
            "Id": GLib.Variant("s", "SecondDrive0"),
            "Model": GLib.Variant("s", "OtherDrive"),
            "Vendor": GLib.Variant("s", "Generic"),
            "Serial": GLib.Variant("s", "SN99999"),
            "ConnectionBus": GLib.Variant("s", "usb"),
            "Removable": GLib.Variant("b", True),
            "MediaRemovable": GLib.Variant("b", True),
            "Hotpluggable": GLib.Variant("b", True),
            "Rotational": GLib.Variant("b", False),
            "ReadOnly": GLib.Variant("b", False),
            "Size": GLib.Variant("t", 2000000000),
            "CanPowerOff": GLib.Variant("b", False),
        }

    def mount_points_prop(self, target):
        points = []
        for key, path in self.mounts.items():
            if key == target:
                points.append(path.encode() + b"\0")
        return GLib.Variant("aay", points)

    def managed_objects(self):
        objects = {}
        drive_interfaces = {DRIVE_IFACE: self.drive_props()}
        if self.smart_mode in ATA_MODES or self.smart_mode == "ambiguous":
            drive_interfaces[ATA_IFACE] = self.ata_props()
        elif self.smart_mode in NVME_MODES:
            drive_interfaces[NVME_IFACE] = self.nvme_props()
        objects[DRIVE_PATH] = drive_interfaces
        if self.smart_mode == "ambiguous":
            objects[SECOND_DRIVE_PATH] = {DRIVE_IFACE: self.second_drive_props()}
            objects[FAKE2_PATH] = {
                BLOCK_IFACE: self.block_props(
                    "/dev/fake2", "crypto_LUKS", "OtherVault",
                    "uuid-other", 3000, drive=SECOND_DRIVE_PATH),
                ENC_IFACE: {
                    "CleartextDevice": GLib.Variant("o", CLEAR_PATH),
                    "HintEncryptionType": GLib.Variant("s", "luks"),
                },
            }

        fake0 = {
            BLOCK_IFACE: self.block_props("/dev/fake0", "ext4", "Backup", "uuid-backup", 2000),
            FS_IFACE: {
                "MountPoints": self.mount_points_prop("/dev/fake0"),
                "Size": GLib.Variant("t", 2000),
            },
            PART_IFACE: {
                "Name": GLib.Variant("s", "Backup"),
                "UUID": GLib.Variant("s", "part-backup"),
                "Number": GLib.Variant("u", 1),
                "Size": GLib.Variant("t", 2000),
            },
        }
        objects[FAKE0_PATH] = fake0

        cleartext = ""
        if self.unlocked:
            cleartext = CLEAR_PATH
        fake1 = {
            BLOCK_IFACE: self.block_props("/dev/fake1", "crypto_LUKS", "Vault", "uuid-vault", 3000),
            PART_IFACE: {
                "Name": GLib.Variant("s", "Vault"),
                "UUID": GLib.Variant("s", "part-vault"),
                "Number": GLib.Variant("u", 2),
                "Size": GLib.Variant("t", 3000),
            },
            ENC_IFACE: {
                "CleartextDevice": GLib.Variant("o", cleartext if cleartext else "/"),
                "HintEncryptionType": GLib.Variant("s", "luks"),
            },
        }
        objects[FAKE1_PATH] = fake1

        if self.unlocked:
            clear = {
                BLOCK_IFACE: self.block_props(
                    "/dev/dm-9", "ext4", "Vault", "uuid-vault-clear",
                    3000, drive="/"),
                FS_IFACE: {
                    "MountPoints": self.mount_points_prop("/dev/dm-9"),
                    "Size": GLib.Variant("t", 3000),
                },
            }
            objects[CLEAR_PATH] = clear
        return objects

    def get_managed_objects(self, _conn, _sender, _path, _iface, _method,
                            _params, invocation):
        self.log("GetManagedObjects", ROOT)
        objects = self.managed_objects()
        invocation.return_value(GLib.Variant("(a{oa{sa{sv}}})", (objects,)))

    def register_interface(self, path, xml, handler, getter=None):
        info = interface_info(xml)
        reg = self.conn.register_object(path, info, handler, getter, None)
        if reg == 0:
            raise RuntimeError(f"could not register {path} {info.get_name()}")
        self.registrations.append(reg)

    def find_block(self, path):
        if path == FAKE0_PATH:
            return "/dev/fake0", self.fake0_mount, "Backup"
        if path == CLEAR_PATH:
            return "/dev/dm-9", self.vault_mount, "Vault"
        if path == FAKE1_PATH:
            return "/dev/fake1", self.vault_mount, "Vault"
        return None, None, None

    def on_mount(self, _conn, _sender, object_path, _iface, method, params,
                 invocation):
        self.log(method, object_path, args=jsonable(params))
        device, target, _label = self.find_block(object_path)
        if device is None:
            invocation.return_dbus_error(
                "org.freedesktop.UDisks2.Error.Failed", "unknown block")
            return
        if object_path == FAKE1_PATH:
            invocation.return_dbus_error(
                "org.freedesktop.UDisks2.Error.NotSupported",
                "device is encrypted; unlock it first")
            return
        if MOUNT_GATE and object_path == FAKE0_PATH:
            try:
                with open(MOUNT_GATE, "r", encoding="utf-8") as fh:
                    fh.read(1)
            except OSError:
                pass
        os.makedirs(target, exist_ok=True)
        self.mounts[device] = target
        invocation.return_value(GLib.Variant("(s)", (target,)))

    def on_fs(self, conn, sender, object_path, iface, method, params,
              invocation):
        if method == "Mount":
            self.on_mount(conn, sender, object_path, iface, method, params,
                          invocation)
        else:
            self.on_unmount(conn, sender, object_path, iface, method, params,
                            invocation)

    def on_unmount(self, _conn, _sender, object_path, _iface, method, params,
                   invocation):
        self.log(method, object_path, args=jsonable(params))
        device, _target, _label = self.find_block(object_path)
        if device is not None:
            self.mounts.pop(device, None)
        invocation.return_value(GLib.Variant("()", ()))

    def on_unlock(self, _conn, _sender, object_path, _iface, method, params,
                  invocation):
        values = params.unpack()
        passphrase = values[0] if values else ""
        self.log(method, object_path, accepted=(passphrase == UNLOCK_PASSPHRASE))
        if passphrase != UNLOCK_PASSPHRASE:
            invocation.return_dbus_error(
                "org.freedesktop.UDisks2.Error.Failed", "Wrong passphrase")
            return

        def complete():
            self.unlocked = True
            self.register_cleartext()
            try:
                invocation.return_value(GLib.Variant("(o)", (CLEAR_PATH,)))
            except GLib.Error:
                pass
            return False

        if UNLOCK_DELAY_MS > 0:
            GLib.timeout_add(UNLOCK_DELAY_MS, complete)
        else:
            complete()

    def register_cleartext(self):
        if self.dm_registration is not None:
            return
        self.register_interface(CLEAR_PATH, BLOCK_XML, self.on_ignored)
        self.register_interface(CLEAR_PATH, FS_XML, self.on_fs)
        self.dm_registration = True

    def on_lock(self, _conn, _sender, object_path, _iface, method, params,
                invocation):
        self.log(method, object_path, args=jsonable(params))
        self.unlocked = False
        self.mounts.pop("/dev/dm-9", None)
        if self.dm_registration is not None:
            for reg in self.registrations[self.fixed_registration_count:]:
                try:
                    self.conn.unregister_object(reg)
                except GLib.Error:
                    pass
            # Keep the fixed object registrations only;
            # register_cleartext appended the mapper entries at the end.
            self.registrations = self.registrations[:self.fixed_registration_count]
            self.dm_registration = None
        invocation.return_value(GLib.Variant("()", ()))

    def on_ignored(self, _conn, _sender, _path, _iface, _method, _params,
                   _invocation):
        pass

    def on_power_off(self, _conn, _sender, object_path, _iface, method, params,
                     invocation):
        self.log(method, object_path, args=jsonable(params))
        invocation.return_value(GLib.Variant("()", ()))

    def on_get_property(self, _conn, _sender, object_path, interface_name,
                        property_name):
        if interface_name == ATA_IFACE:
            props = self.ata_props()
        elif interface_name == NVME_IFACE:
            props = self.nvme_props()
        else:
            return None
        if property_name not in props:
            return None
        self.log("GetProperty", object_path, interface=interface_name,
                 property=property_name)
        return props[property_name]

    def schedule(self, callback):
        def run():
            try:
                callback()
            except GLib.Error:
                pass
            return False
        if SMART_DELAY_MS > 0:
            GLib.timeout_add(SMART_DELAY_MS, run)
        else:
            run()

    def on_ata(self, conn, sender, object_path, iface, method, params,
               invocation):
        self.on_smart(conn, sender, object_path, iface, method, params,
                      invocation, "ata")

    def on_nvme(self, conn, sender, object_path, iface, method, params,
                invocation):
        self.on_smart(conn, sender, object_path, iface, method, params,
                      invocation, "nvme")

    def on_smart(self, _conn, _sender, object_path, _iface, method, params,
                 invocation, family):
        values = params.unpack()
        options = values[0] if values else {}
        self.log(method, object_path, family=family, options=jsonable(options))
        mode = self.smart_mode
        if family == "ata" and mode in ("denied", "ata-denied"):
            invocation.return_dbus_error(
                "org.freedesktop.DBus.Error.AccessDenied",
                "Not authorized to read SMART data")
            return
        if family == "nvme" and mode == "nvme-denied" \
                and method == "SmartUpdate":
            invocation.return_dbus_error(
                "org.freedesktop.UDisks2.Error.NotAuthorized",
                "Interactive authentication is required")
            return
        if family == "ata" and mode == "ata-sleeping" \
                and options.get("nowakeup") is True:
            invocation.return_dbus_error(
                "org.freedesktop.UDisks2.Error.WouldWakeup",
                "The drive is sleeping and nowakeup was set")
            return

        if method == "SmartUpdate":
            if family == "nvme":
                self.nvme_updated += 17
            else:
                self.ata_updated += 60
            self.schedule(lambda: invocation.return_value(GLib.Variant("()", ())))
            return

        if family == "ata":
            attrs = self.ata_attrs()
            signature = "(a(ysqiiixia{sv}))"
            self.schedule(lambda: invocation.return_value(
                GLib.Variant(signature, (attrs,))))
        else:
            attrs = self.nvme_attrs()
            self.schedule(lambda: invocation.return_value(
                GLib.Variant("(a{sv})", (attrs,))))

    def on_name_acquired(self, _conn, _name):
        if READY_PATH:
            with open(READY_PATH, "w", encoding="utf-8") as fh:
                fh.write("ready\n")
        print("READY", flush=True)
        if self.loop is not None and os.environ.get("VB_UDISKS2_ONESHOT") == "1":
            pass

    def run(self):
        address = os.environ.get("DBUS_SYSTEM_BUS_ADDRESS", "")
        if not address:
            print("DBUS_SYSTEM_BUS_ADDRESS is required", file=sys.stderr)
            return 2
        self.conn = Gio.DBusConnection.new_for_address_sync(
            address,
            Gio.DBusConnectionFlags.AUTHENTICATION_CLIENT
            | Gio.DBusConnectionFlags.MESSAGE_BUS_CONNECTION,
            None, None)
        if self.conn is None:
            print("could not connect to private system bus", file=sys.stderr)
            return 1

        # Root ObjectManager
        self.register_interface(ROOT, OM_XML, self.get_managed_objects)
        # Drive
        self.register_interface(DRIVE_PATH, DRIVE_XML, self.on_power_off)
        if self.smart_mode in ATA_MODES or self.smart_mode == "ambiguous":
            self.register_interface(DRIVE_PATH, ATA_XML, self.on_ata,
                                    self.on_get_property)
        elif self.smart_mode in NVME_MODES:
            self.register_interface(DRIVE_PATH, NVME_XML, self.on_nvme,
                                    self.on_get_property)
        self.register_interface(DRIVE_PATH, BLOCK_XML, self.on_ignored)
        if self.smart_mode == "ambiguous":
            self.register_interface(SECOND_DRIVE_PATH, DRIVE_XML,
                                    self.on_power_off)
            self.register_interface(FAKE2_PATH, BLOCK_XML, self.on_ignored)
            self.register_interface(FAKE2_PATH, ENC_XML, self.on_ignored)
        # USB partition
        for xml in (BLOCK_XML, FS_XML, PART_XML):
            self.register_interface(FAKE0_PATH, xml,
                                    self.on_fs if xml == FS_XML else self.on_ignored)
        # LUKS container
        self.register_interface(FAKE1_PATH, BLOCK_XML, self.on_ignored)
        self.register_interface(FAKE1_PATH, PART_XML, self.on_ignored)
        self.register_interface(FAKE1_PATH, ENC_XML, self.on_unlock_or_lock)
        self.fixed_registration_count = len(self.registrations)

        self.loop = GLib.MainLoop()
        Gio.bus_own_name_on_connection(
            self.conn, BUS_NAME, Gio.BusNameOwnerFlags.NONE,
            self.on_name_acquired, None)
        self.loop.run()
        return 0

    def on_unlock_or_lock(self, _conn, _sender, object_path, _iface, method,
                          params, invocation):
        if method == "Unlock":
            self.on_unlock(_conn, _sender, object_path, _iface, method, params,
                           invocation)
        else:
            self.on_lock(_conn, _sender, object_path, _iface, method, params,
                         invocation)


if __name__ == "__main__":
    sys.exit(UDisks2Fake().run())
