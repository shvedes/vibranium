#!/usr/bin/env python3
"""Shared mountinfo/fstab helpers for the private-bus File Manager fakes."""

import contextlib
import fcntl
import json
import os


def escape_mount_field(text):
    out = []
    for byte in str(text).encode("utf-8"):
        if byte in (0x20, 0x09, 0x0A, 0x5C):
            out.append("\\%03o" % byte)
        else:
            out.append(chr(byte))
    return "".join(out)


@contextlib.contextmanager
def locked(path):
    directory = os.path.dirname(path) or "."
    os.makedirs(directory, exist_ok=True)
    lock_path = path + ".lock"
    with open(lock_path, "a+", encoding="utf-8") as lock:
        fcntl.flock(lock.fileno(), fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(lock.fileno(), fcntl.LOCK_UN)


def read_lines(path):
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as stream:
            return [line for line in stream.read().splitlines() if line.strip()]
    except OSError:
        return []


def write_lines(path, lines):
    directory = os.path.dirname(path) or "."
    os.makedirs(directory, exist_ok=True)
    temporary = path + ".tmp.%d" % os.getpid()
    with open(temporary, "w", encoding="utf-8") as stream:
        for line in lines:
            stream.write(line + "\n")
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temporary, path)


def parse_line(line):
    fields = line.split(" ")
    try:
        separator = fields.index("-")
    except ValueError:
        return None
    if separator < 6 or separator + 3 >= len(fields):
        return None
    return {
        "id": fields[0],
        "parent": fields[1],
        "target": fields[4],
        "options": fields[5],
        "fstype": fields[separator + 1],
        "source": fields[separator + 2],
        "super_options": fields[separator + 3],
    }


def add_mount(path, device, target, fstype, options):
    if not path:
        return
    with locked(path):
        lines = read_lines(path)
        kept = []
        next_id = 100
        for line in lines:
            entry = parse_line(line)
            if entry is None:
                continue
            try:
                next_id = max(next_id, int(entry["id"]) + 1)
            except ValueError:
                pass
            if entry["target"] == escape_mount_field(target):
                continue
            if entry["source"] == escape_mount_field(device):
                continue
            kept.append(line)
        super_options = str(options or "rw,relatime").replace("\0", "")
        line = "%d 1 0:0 / %s rw,relatime shared:1 - %s %s %s" % (
            next_id,
            escape_mount_field(target),
            escape_mount_field(fstype),
            escape_mount_field(device),
            escape_mount_field(super_options),
        )
        kept.append(line)
        write_lines(path, kept)


def remove_mount(path, device=None, target=None):
    if not path:
        return []
    escaped_device = escape_mount_field(device) if device else None
    escaped_target = escape_mount_field(target) if target else None
    removed = []
    with locked(path):
        kept = []
        for line in read_lines(path):
            entry = parse_line(line)
            if entry is not None and (
                (escaped_device is not None and entry["source"] == escaped_device)
                or (escaped_target is not None and entry["target"] == escaped_target)
            ):
                removed.append(entry)
            else:
                kept.append(line)
        write_lines(path, kept)
    return removed


def entries(path):
    result = []
    for line in read_lines(path):
        entry = parse_line(line)
        if entry is not None:
            result.append(entry)
    return result


def read_fstab(path):
    try:
        with open(path, "r", encoding="utf-8") as stream:
            data = json.load(stream)
        return data.get("entries", []) if isinstance(data, dict) else []
    except (OSError, ValueError):
        return []


def write_fstab(path, entries_list):
    if not path:
        return
    directory = os.path.dirname(path) or "."
    os.makedirs(directory, exist_ok=True)
    temporary = path + ".tmp.%d" % os.getpid()
    with open(temporary, "w", encoding="utf-8") as stream:
        json.dump({"entries": entries_list}, stream, indent=2, sort_keys=True)
        stream.write("\n")
        stream.flush()
        os.fsync(stream.fileno())
    os.replace(temporary, path)
